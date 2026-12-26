// SPDX-License-Identifier: MIT

import AppKit
import ApplicationServices
import ImageIO
import SwiftUI

/// 剪贴板历史：记录、弹出面板、选中后粘贴（C1–C5）。只在主线程上使用。
@MainActor
final class ClipboardController {
    private static let quickPasteKeys = [
        KeyCode.one, KeyCode.two, KeyCode.three, KeyCode.four, KeyCode.five,
        KeyCode.six, KeyCode.seven, KeyCode.eight, KeyCode.nine,
    ]
    private static let panelWidthKey = "clipboard.panelListWidth"
    private static let panelHeightKey = "clipboard.panelHeight"
    private static let panelPosXFracKey = "clipboard.panelPosXFrac"
    private static let panelPosYFracKey = "clipboard.panelPosYFrac"
    private static let rememberPosPromptCountKey = "clipboard.rememberPosPromptCount"

    let store: ClipboardStore
    let sync: ClipboardSyncService
    private let pasteboard: NSPasteboard
    private let watcher: ClipboardWatcher
    private let configStore: ConfigStore
    private lazy var model = makeModel()
    private lazy var panel = makePanel()
    private var modelLoaded = false
    private var panelLoaded = false
    private var keyMonitor: Any?
    private var resizeObserver: NSObjectProtocol?
    private var moveObserver: NSObjectProtocol?
    private var activeAppObserver: NSObjectProtocol?
    private var isProgrammaticMove = false
    private var isRestoringBackup = false
    private var pendingDraggedFractionalOrigin: CGPoint?
    private var offeredRememberThisSession = false
    private var lastExternalPID: pid_t?
    private var pasteTarget: ClipboardPasteTarget?
    private var pendingPaste: UUID?
    private var tiffProvider: LazyTIFFProvider?
    private var fileAction: Task<Void, Never>?
    private var previewOffset: CGFloat?
    private var lastPreviewWasOpen = false
    private var imageEditorPanel: NSPanel?
    private lazy var hoverPreview = ClipboardHoverPreview()
    private var lightboxLoaded = false
    private lazy var lightbox: ClipboardImageLightbox = {
        lightboxLoaded = true
        return ClipboardImageLightbox()
    }()
    private var fileToastLoaded = false
    private lazy var fileToast: SyncFileToastController = makeFileToast()
    private(set) var isRecordingPaused = false
    /// 从本程序的文件搜索框里打开时，选中的条目交给它
    private var host: Host?

    /// store 不给时用默认目录。不写成默认参数：默认参数不在主线程上下文里求值，不能调用 ClipboardStore()
    init(
        configStore: ConfigStore,
        store: ClipboardStore? = nil,
        pasteboard: NSPasteboard = .general,
        sync: ClipboardSyncService? = nil
    ) {
        let store = store ?? ClipboardStore()
        self.configStore = configStore
        self.store = store
        self.pasteboard = pasteboard
        self.sync = sync ?? ClipboardSyncService(enableDiscovery: !SelfTest.isRequested)
        watcher = ClipboardWatcher(store: store, pasteboard: pasteboard, config: { configStore.config.clipboard })
        watcher.onLocalCapture = { [weak self] capture in
            self?.sync.broadcastLocalCapture(capture)
        }
        self.sync.onRemoteClipboard = { [weak self] event in
            self?.handleRemoteEvent(event)
        }
    }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) }
        if let moveObserver { NotificationCenter.default.removeObserver(moveObserver) }
        if let activeAppObserver { NSWorkspace.shared.notificationCenter.removeObserver(activeAppObserver) }
        fileAction?.cancel()
    }

    /// 切换前台应用前立刻补采一次，避免快速 ⌘C 后立刻 ⌘Tab 把来源应用记成新应用。
    func recordBeforeAppSwitch(from bundleID: String?) {
        watcher.recordPendingChange(sourceApp: bundleID)
    }

    /// 检测到复制/剪切快捷键后短延迟补采一次，保证低频轮询下不漏记快速连续复制。
    func noteCopyShortcut() {
        watcher.scheduleQuickCheck()
    }

    /// 脱敏运行状态快照（不含任何剪贴板正文、附件名、设备名或 IP 地址）。
    func healthSnapshot(config: ClipboardConfig) -> RuntimeDiagnostics.ClipboardHealth {
        store.healthSnapshot(
            enabled: config.enabled,
            recordingPaused: isRecordingPaused,
            watcherStorm: watcher.stormStatus,
            syncEnabled: config.sync.enabled,
            syncPeerCount: sync.connectedPeers.count
        )
    }

    /// 按配置开始或停止记录与跨设备共享。
    func applyConfig() {
        let cfg = configStore.config.clipboard
        store.setKeepDuplicates(cfg.keepDuplicates)
        store.setImageRecognition(enabled: cfg.enabled && cfg.recordImages)
        if modelLoaded {
            syncModelPreferences(from: cfg)
        }
        updateRecording()
        if cfg.enabled {
            store.trim(maxItems: cfg.maxItems, maxDays: cfg.maxDays)
            sync.apply(config: cfg.sync)
        } else {
            hide()
            var disabled = cfg.sync
            disabled.enabled = false
            sync.apply(config: disabled)
        }
    }

    /// 暂停剪贴板监听、跨设备同步与后台存储任务，刷盘后再执行备份还原，防止并发写盘或图像缓存残留。
    func restoreBackup(from zipURL: URL) async throws -> ClipboardBackup.Summary {
        guard !isRestoringBackup else {
            throw ClipboardBackup.BackupError.ioFailed(L("正在还原备份，请稍候"))
        }
        isRestoringBackup = true
        let cfg = configStore.config.clipboard
        let wasRunning = cfg.enabled && !isRecordingPaused
        watcher.stop()
        var disabledSync = cfg.sync
        disabledSync.enabled = false
        sync.apply(config: disabledSync)
        hide()
        store.setBackgroundWorkSuspended(true)
        store.saveNow()
        let dir = store.directory
        defer {
            store.setBackgroundWorkSuspended(false)
            isRestoringBackup = false
            if configStore.config.clipboard.enabled {
                sync.apply(config: configStore.config.clipboard.sync)
            }
            if wasRunning { updateRecording() }
        }
        let summary = try await Task.detached(priority: .userInitiated) {
            try ClipboardBackup.restoreBackup(from: zipURL, to: dir)
        }.value
        store.reloadFromDisk()
        if modelLoaded {
            model.thumbnails.removeAll()
            model.previews.removeAll()
        }
        return summary
    }

    private func syncModelPreferences(from cfg: ClipboardConfig, on target: ClipboardPanelModel? = nil) {
        let m = target ?? model
        m.pastePlainByDefault = cfg.pastePlainByDefault
        m.clickAction = cfg.clickAction
        m.showsRowButtons = cfg.rowButtons
        m.pinnedFirst = cfg.pinnedFirst
        m.keepPlaceOnPaste = cfg.keepPlaceOnPaste
        m.keepDuplicates = cfg.keepDuplicates
        m.batchSeparator = cfg.batchSeparator
        m.defaultOpenFilter = cfg.defaultOpenFilter
    }

    func toggleSyncPause() {
        sync.togglePause()
    }

    func handleWillSleep() {
        sync.handleWillSleep()
    }

    func handleDidWake() {
        sync.handleDidWake()
    }

    func stopSync() {
        if fileToastLoaded { fileToast.hide() }
        sync.stop()
    }

    /// 全局“粘贴为纯文本”快捷键：直接去除当前系统剪贴板的格式并粘贴到前台应用（关闭剪贴板历史时同样可用）。
    func pastePlainTextNow() {
        guard pasteboard.name == .general else { return }
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else {
            NSSound.beep()
            return
        }
        let target = NSWorkspace.shared.frontmostApplication.map { ClipboardPasteTarget(pid: $0.processIdentifier) }
        let pbItem = NSPasteboardItem()
        pbItem.setString(text, forType: .string)
        guard replacePasteboard(with: [pbItem]) else {
            NSSound.beep()
            return
        }
        let count = pasteboard.changeCount
        guard let target, Permissions.accessibility else { return }
        let request = UUID()
        pendingPaste = request
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            Synthetic.afterModifiersReleased {
                guard let self, self.pendingPaste == request else { return }
                self.pendingPaste = nil
                guard self.pasteboard.changeCount == count, target.isCurrent,
                      self.pasteboard.changeCount == count else { return }
                Synthetic.tap(KeyStroke(KeyCode.v, .maskCommand))
            }
        }
    }

    private func makeFileToast() -> SyncFileToastController {
        fileToastLoaded = true
        let toast = SyncFileToastController()
        toast.onReceiveAndCopy = { [weak self] info, onProgress in
            guard let self else { return }
            let urls = try await self.pullWithProgress(info: info, onProgress: onProgress)
            if !urls.isEmpty {
                _ = self.replacePasteboard(with: urls.map { $0 as NSURL })
            }
        }
        toast.onReceiveAndSaveToDownloads = { [weak self] info, onProgress in
            guard let self else { return }
            let urls = try await self.pullWithProgress(info: info, onProgress: onProgress)
            let saved = try await Task.detached(priority: .userInitiated) {
                try SyncCacheManager.copyToDownloads(urls)
            }.value
            if !saved.isEmpty {
                NSWorkspace.shared.activateFileViewerSelecting(saved)
            }
        }
        toast.onCancelTransfer = { [weak self] id in
            self?.sync.cancelTransfer(id)
        }
        return toast
    }

    private func pullWithProgress(info: RemoteFileInfo, onProgress: @escaping (Int) -> Void) async throws -> [URL] {
        let watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard let self, !Task.isCancelled else { break }
                if let prog = self.sync.activeTransfers[info.transferID] {
                    onProgress(prog.percent)
                }
            }
        }
        defer { watch.cancel() }
        return try await sync.pullRemoteFiles(info: info)
    }

    /// 在面板右键或预览里将远端文件（或本地文件）保存到“下载”文件夹并在访达中显示。
    private func saveToDownloads(_ item: ClipboardItem) {
        guard item.kind == .files else { return }
        fileAction?.cancel()
        fileAction = nil
        if item.isPendingRemoteFiles, let remote = item.remoteFiles {
            model.showFeedback(L("正在从 %@ 接收文件…", remote.originDeviceName), autoDismiss: false)
            fileAction = Task { [weak self] in
                guard let self else { return }
                do {
                    let urls = try await self.pullWithProgress(info: remote) { [weak self] percent in
                        self?.model.showFeedback(
                            L("正在从 %@ 接收文件… %ld%%", remote.originDeviceName, percent),
                            autoDismiss: false
                        )
                    }
                    guard !Task.isCancelled else { return }
                    let saved = try await Task.detached(priority: .userInitiated) {
                        try SyncCacheManager.copyToDownloads(urls)
                    }.value
                    guard !Task.isCancelled else { return }
                    self.fileAction = nil
                    self.hide()
                    if !saved.isEmpty {
                        NSWorkspace.shared.activateFileViewerSelecting(saved)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self.fileAction = nil
                    self.model.showFeedback(error.localizedDescription)
                }
            }
            return
        }
        guard let urls = item.fileURLs, !urls.isEmpty else { return }
        fileAction = Task { [weak self] in
            guard let self else { return }
            do {
                let saved = try await Task.detached(priority: .userInitiated) {
                    try SyncCacheManager.copyToDownloads(urls)
                }.value
                guard !Task.isCancelled else { return }
                self.fileAction = nil
                self.hide()
                if !saved.isEmpty {
                    NSWorkspace.shared.activateFileViewerSelecting(saved)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.fileAction = nil
                self.model.showFeedback(error.localizedDescription)
            }
        }
    }

    /// 将选中条目保存为文件（可选合并保存为一个文本文件）。
    private func saveAsFiles(_ items: [ClipboardItem], merged: Bool) {
        guard !items.isEmpty else { return }
        let separator = configStore.config.clipboard.batchSeparator.value
        let planned = ClipboardFileExport.plan(items: items, store: store, merged: merged, separator: separator)
        guard !planned.isEmpty else {
            model.showFeedback(L("没有可保存的内容"))
            return
        }
        let openPanel = NSOpenPanel()
        openPanel.canChooseFiles = false
        openPanel.canChooseDirectories = true
        openPanel.canCreateDirectories = true
        openPanel.allowsMultipleSelection = false
        openPanel.prompt = L("保存到这里")
        openPanel.message = merged ? L("选择合并保存文件的文件夹") : L("选择保存文件的文件夹")
        let wasPinned = model.isWindowPinned
        if !wasPinned { hide() }
        NSApp.activate()
        guard openPanel.runModal() == .OK, let folder = openPanel.url else { return }
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                ClipboardFileExport.write(planned, to: folder)
            }.value
            if !result.savedURLs.isEmpty {
                NSWorkspace.shared.activateFileViewerSelecting(result.savedURLs)
            }
            if let self, self.isVisible {
                if !result.savedURLs.isEmpty {
                    self.model.showFeedback(L("已保存 %ld 个文件", result.savedURLs.count))
                } else {
                    self.model.showFeedback(L("保存文件失败"))
                }
            }
        }
    }

    /// 打开链接 / 在访达中显示文件 / 用预览打开图片。
    private func openExternal(_ item: ClipboardItem) {
        switch item.kind {
        case .text:
            guard item.isWebLink,
                  let raw = item.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let url = URL(string: raw) else { return }
            if !model.isWindowPinned { hide() }
            NSWorkspace.shared.open(url)
        case .files:
            guard !item.isPendingRemoteFiles, let urls = item.fileURLs, !urls.isEmpty else { return }
            let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
            guard !existing.isEmpty else {
                model.showFeedback(L("部分文件已移动、删除或暂不可用"))
                return
            }
            if !model.isWindowPinned { hide() }
            NSWorkspace.shared.activateFileViewerSelecting(existing)
        case .image:
            guard let url = store.imageURL(for: item), FileManager.default.fileExists(atPath: url.path) else { return }
            if !model.isWindowPinned { hide() }
            NSWorkspace.shared.open(url)
        }
    }

    /// 打开剪贴板图片（或单张图片文件）进行二次标注编辑，完成后写入剪贴板并记录到历史。
    private func editImage(_ item: ClipboardItem) {
        let imageURL: URL?
        if item.kind == .image {
            imageURL = store.imageURL(for: item)
        } else if item.isImageFilesOnly, item.fileCount == 1 {
            imageURL = item.fileURLs?.first
        } else {
            imageURL = nil
        }
        guard let url = imageURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              ClipboardImage.withinPixelLimit(source),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            NSSound.beep()
            return
        }
        let scale = (panelLoaded ? panel.screen : NSScreen.main)?.backingScaleFactor ?? 2
        let natural = CGSize(width: max(1, CGFloat(cg.width) / scale), height: max(1, CGFloat(cg.height) / scale))
        let photo = CaptureImage(image: cg, size: natural)
        let screen = (panelLoaded ? panel.screen : NSScreen.main) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1200, height: 800)
        let width = min(visible.width - 80, max(540, min(natural.width + 40, visible.width * 0.82)))
        let height = min(visible.height - 80, max(360, min(natural.height + 140, visible.height * 0.82)))
        let rect = CGRect(x: visible.midX - width / 2, y: visible.midY - height / 2, width: width, height: height).integral

        if !model.isWindowPinned { hide() }
        imageEditorPanel?.close()
        let editorPanel = NSPanel(
            contentRect: rect,
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        editorPanel.title = L("编辑图片标注")
        editorPanel.level = .floating
        editorPanel.isReleasedWhenClosed = false
        editorPanel.minSize = CGSize(width: 440, height: 300)
        let editor = LongCaptureEditor(
            photo: photo,
            annotations: CaptureAnnotations(),
            frame: CGRect(origin: .zero, size: rect.size),
            position: 0,
            onDone: { [weak self, weak editorPanel] annotations in
                guard let self else { return }
                let finalImage = annotations.marks.isEmpty ? cg : (photo.render(photo.bounds, marks: annotations.marks) ?? cg)
                if let png = CaptureImage.pngData(finalImage) {
                    let pbItem = NSPasteboardItem()
                    pbItem.setData(png, forType: .png)
                    let provider = LazyTIFFProvider(png: png)
                    pbItem.setDataProvider(provider, forTypes: [.tiff])
                    _ = self.replacePasteboard(with: [pbItem], tiffProvider: provider)
                    let cfg = self.configStore.config.clipboard
                    if cfg.enabled && cfg.recordImages {
                        let capture = ClipboardCapture(
                            kind: .image,
                            png: png,
                            imageSize: CGSize(width: finalImage.width, height: finalImage.height),
                            fingerprint: ClipboardStore.fingerprint([Data("image".utf8), png]),
                            sourceApp: Bundle.main.bundleIdentifier
                        )
                        self.store.add(capture, maxItems: cfg.maxItems, maxDays: cfg.maxDays, keepDuplicates: cfg.keepDuplicates)
                    }
                }
                editorPanel?.close()
                self.imageEditorPanel = nil
            },
            onBack: { [weak self, weak editorPanel] in
                editorPanel?.close()
                self?.imageEditorPanel = nil
            }
        )
        editor.autoresizingMask = [.width, .height]
        editorPanel.contentView = editor
        imageEditorPanel = editorPanel
        NSApp.activate()
        editorPanel.makeKeyAndOrderFront(nil)
    }

    /// 把文字条目渲染成清晰的悬浮便签图片并贴到屏幕。
    private func floatText(_ item: ClipboardItem) {
        guard item.kind == .text, !item.isMasked, let text = item.text, !text.isEmpty else {
            NSSound.beep()
            return
        }
        guard let picture = Self.renderTextCard(text, appearance: panelLoaded ? panel.effectiveAppearance : NSApp.effectiveAppearance) else {
            NSSound.beep()
            return
        }
        if !model.isWindowPinned { hide() }
        ScreenPins.shared.show(picture)
    }

    private static func renderTextCard(_ rawText: String, appearance: NSAppearance) -> PinPicture? {
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let clipped = String(rawText.prefix(2400))
        let font = NSFont.systemFont(ofSize: 14)
        let textColor: NSColor = isDark ? .white : NSColor(white: 0.1, alpha: 1)
        let bgColor: NSColor = isDark ? NSColor(calibratedWhite: 0.14, alpha: 0.96) : NSColor(calibratedWhite: 0.99, alpha: 0.98)
        let borderColor: NSColor = isDark ? NSColor(white: 1, alpha: 0.14) : NSColor(white: 0, alpha: 0.12)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        paragraph.lineBreakMode = .byWordWrapping
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: paragraph,
        ]
        let attributed = NSAttributedString(string: clipped, attributes: attrs)
        let padding: CGFloat = 18
        let maxTextW: CGFloat = 420
        let maxTextH: CGFloat = 520
        let bounds = attributed.boundingRect(
            with: NSSize(width: maxTextW, height: maxTextH),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let width = min(max(ceil(bounds.width) + padding * 2, 160), maxTextW + padding * 2)
        let height = min(max(ceil(bounds.height) + padding * 2, 64), maxTextH + padding * 2)
        let scale: CGFloat = 2
        let pxW = Int(width * scale)
        let pxH = Int(height * scale)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        bgColor.setFill()
        path.fill()
        borderColor.setStroke()
        path.lineWidth = 1
        path.stroke()
        attributed.draw(in: NSRect(x: padding, y: padding, width: width - padding * 2, height: height - padding * 2))
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = rep.cgImage, let png = CaptureImage.pngData(cg) else { return nil }
        return PinPicture(cgImage: cg, png: png)
    }

    private func floatImage(_ item: ClipboardItem) {
        if item.kind == .image {
            guard let url = store.imageURL(for: item),
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                NSSound.beep()
                return
            }
            let ext = url.pathExtension.lowercased()
            let png = (ext == "png") ? data : ClipboardImage.firstFramePNG(from: data)
            guard let png, let picture = PinPicture(png: png) else {
                NSSound.beep()
                return
            }
            if !model.isWindowPinned { hide() }
            let pin = ScreenPins.shared.show(picture)
            if !item.isMasked && ext == "png" { pin?.useRecognizedText(item.imageText) }
            return
        }
        if item.isImageFilesOnly, let urls = item.fileURLs {
            var shown = 0
            for url in urls.prefix(6) {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
                let picture = PinPicture(cgImage: cg)
                if shown == 0 && !model.isWindowPinned { hide() }
                ScreenPins.shared.show(picture)
                shown += 1
            }
            if shown == 0 { NSSound.beep() }
        }
    }

    private func openLightbox(for item: ClipboardItem) {
        guard panelLoaded, panel.isVisible else { return }
        if item.kind == .image, let url = store.imageURL(for: item) {
            let dims = (item.imageWidth != nil && item.imageHeight != nil)
                ? "\(item.imageWidth!)×\(item.imageHeight!)"
                : ""
            let title = dims.isEmpty ? L("图片") : L("图片 %@", dims)
            lightbox.show(url: url, title: title, beside: panel)
        } else if item.isImageFilesOnly, let url = item.fileURLs?.first, FileManager.default.fileExists(atPath: url.path) {
            lightbox.show(url: url, title: url.lastPathComponent, beside: panel)
        }
    }

    private func syncLightbox(with item: ClipboardItem?) {
        guard lightboxLoaded, lightbox.isVisible, panelLoaded, panel.isVisible else { return }
        guard let item, !item.isMasked else {
            if lightboxLoaded { lightbox.close() }
            return
        }
        if item.kind == .image, let url = store.imageURL(for: item) {
            let dims = (item.imageWidth != nil && item.imageHeight != nil)
                ? "\(item.imageWidth!)×\(item.imageHeight!)"
                : ""
            let title = dims.isEmpty ? L("图片") : L("图片 %@", dims)
            lightbox.update(url: url, title: title, beside: panel)
        } else if item.isImageFilesOnly, let url = item.fileURLs?.first, FileManager.default.fileExists(atPath: url.path) {
            lightbox.update(url: url, title: url.lastPathComponent, beside: panel)
        } else {
            if lightboxLoaded { lightbox.close() }
        }
    }

    /// 将敏感文本（如群组邀请码）写入本机剪贴板，不记入剪贴板历史，也不向其他设备广播。
    func copySensitiveTextLocally(_ text: String) {
        let pbItem = NSPasteboardItem()
        pbItem.setString(text, forType: .string)
        pbItem.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pbItem.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        _ = replacePasteboard(with: [pbItem])
    }

    private func handleRemoteEvent(_ event: RemoteClipboardEvent) {
        let cfg = configStore.config.clipboard
        guard cfg.enabled, !isRestoringBackup else { return }
        switch event {
        case .text(let text, let fingerprint, let deviceID, let deviceName, let platform, let shouldWrite):
            let capture = ClipboardCapture(
                kind: .text,
                text: text,
                fingerprint: fingerprint,
                sourceDeviceID: deviceID,
                sourceDeviceName: deviceName,
                sourcePlatform: platform
            )
            store.add(capture, maxItems: cfg.maxItems, maxDays: cfg.maxDays, keepDuplicates: cfg.keepDuplicates)
            if shouldWrite {
                let pbItem = NSPasteboardItem()
                pbItem.setString(text, forType: .string)
                _ = replacePasteboard(with: [pbItem])
            }

        case .image(let png, let width, let height, let fingerprint, let deviceID, let deviceName, let platform, let shouldWrite):
            let capture = ClipboardCapture(
                kind: .image,
                png: png,
                imageSize: CGSize(width: width, height: height),
                fingerprint: fingerprint,
                sourceDeviceID: deviceID,
                sourceDeviceName: deviceName,
                sourcePlatform: platform
            )
            store.add(capture, maxItems: cfg.maxItems, maxDays: cfg.maxDays, keepDuplicates: cfg.keepDuplicates)
            if shouldWrite {
                let pbItem = NSPasteboardItem()
                pbItem.setData(png, forType: .png)
                let provider = LazyTIFFProvider(png: png)
                pbItem.setDataProvider(provider, forTypes: [.tiff])
                _ = replacePasteboard(with: [pbItem], tiffProvider: provider)
            }

        case .filesManifest(let info, let fingerprint, let platform):
            let capture = ClipboardCapture(
                kind: .files,
                fingerprint: fingerprint,
                sourceDeviceID: info.originDeviceID,
                sourceDeviceName: info.originDeviceName,
                sourcePlatform: platform,
                remoteFiles: info
            )
            store.add(capture, maxItems: cfg.maxItems, maxDays: cfg.maxDays, keepDuplicates: cfg.keepDuplicates)
            if !SelfTest.isRequested && sync.shouldNotifyIncomingFiles(for: info) {
                fileToast.show(info: info, platform: platform)
            }

        case .filesReady(let transferID, let localURLs, _, let shouldWrite):
            store.completeRemoteFiles(transferID: transferID, localURLs: localURLs)
            if shouldWrite, !localURLs.isEmpty {
                _ = replacePasteboard(with: localURLs.map { $0 as NSURL })
            }
        }
    }

    func toggleRecordingPause() {
        guard configStore.config.clipboard.enabled else { return }
        isRecordingPaused.toggle()
        if modelLoaded { model.recordingPaused = isRecordingPaused }
        updateRecording()
    }

    private func updateRecording() {
        if configStore.config.clipboard.enabled && !isRecordingPaused { watcher.start() }
        else { watcher.stop() }
    }

    var isVisible: Bool { panelLoaded && panel.isVisible }
    /// 自测用
    var query: String { model.query }
    var confirmingClear: Bool { model.confirmingClear }
    /// 自测用：“全部清除”按钮上的一点，屏幕坐标（左上角为原点）
    var clearButtonPoint: CGPoint {
        let frame = panel.frame
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let halfHeader = ClipboardPanelView.searchBarHeight / 2
        let y = model.opensAbove ? frame.minY + halfHeader : frame.maxY - halfHeader
        return CGPoint(x: frame.maxX - 16 - 20, y: primaryHeight - y)
    }
    /// 面板里当前显示的条目（自测用）。
    var visibleResults: [ClipboardItem] { model.results }

    /// 从文件搜索框里打开（Win+V）时：面板靠着搜索框，选中的文字直接填进搜索框，Esc 回到搜索框。
    struct Host {
        /// 面板所贴靠的搜索栏（AppKit 坐标）
        let anchor: NSRect
        /// 选中的文字（非文字条目是 nil）
        let insert: (String?) -> Void
        /// 按 Esc 或再按 Win+V 关掉
        let back: () -> Void
        /// 点了别的地方，面板自己关掉
        let resigned: () -> Void
    }

    private func savedPanelSize() -> NSSize {
        guard !SelfTest.isRequested else { return ClipboardPanel.size }
        let defaults = UserDefaults.standard
        let w = defaults.double(forKey: Self.panelWidthKey)
        let h = defaults.double(forKey: Self.panelHeightKey)
        let width = w >= 340 && w <= 640 ? CGFloat(w) : ClipboardPanel.size.width
        let height = h >= 280 && h <= 780 ? CGFloat(h) : ClipboardPanel.size.height
        return NSSize(width: width, height: height)
    }

    private func persistPanelSize(_ size: NSSize) {
        guard !SelfTest.isRequested else { return }
        let listWidth = model.isPreviewOpen ? max(340, size.width - ClipboardPanel.previewWidth) : size.width
        let clampedW = min(max(listWidth, 340), 640)
        let clampedH = min(max(size.height, 280), 780)
        UserDefaults.standard.set(Double(clampedW), forKey: Self.panelWidthKey)
        UserDefaults.standard.set(Double(clampedH), forKey: Self.panelHeightKey)
    }

    func show(in host: Host? = nil, at pointer: CGPoint = NSEvent.mouseLocation) {
        let cfg = configStore.config.clipboard
        guard cfg.enabled else { return }
        pendingPaste = nil
        // 已经开着：放到前面就行，保留正在输入的查询
        if panelLoaded && panel.isVisible {
            panel.allowKey = true
            panel.makeKeyAndOrderFront(nil)
            return
        }
        let frontApp = NSWorkspace.shared.frontmostApplication
        if let pid = frontApp?.processIdentifier, pid != ProcessInfo.processInfo.processIdentifier {
            lastExternalPID = pid
        }
        let target = host == nil
            ? frontApp.map { ClipboardPasteTarget(pid: $0.processIdentifier) }
            : nil
        pasteTarget = target
        let placement = placement(at: pointer, beside: host?.anchor, pasteTarget: target)
        watcher.recordPendingChange()
        syncModelPreferences(from: cfg)
        model.setActive(true)
        let shouldPin = host == nil && cfg.openPinned
        let shouldRestorePreview = cfg.restorePreview && lastPreviewWasOpen
        model.prepareForShow(
            opensAbove: placement.opensAbove,
            restorePreview: shouldRestorePreview,
            wasPreviewOpen: lastPreviewWasOpen,
            openPinned: shouldPin,
            initialTabKey: cfg.defaultOpenFilter
        )
        model.showsQuickPasteNumbers = NSEvent.modifierFlags.contains(.option)
        self.host = host
        previewOffset = nil
        pendingDraggedFractionalOrigin = nil
        offeredRememberThisSession = false
        panel.allowKey = true
        setPanelFrameProgrammatically(placement.frame, display: false)
        FrontAppTracker.shared.clipboardPanelActive.set(true)
        panel.makeKeyAndOrderFront(nil)
        if model.isPreviewOpen {
            resizeForPreview(true)
        }
        installKeyMonitor()
    }

    /// Esc、再按一次 Win+V：关掉；从搜索框打开的回到搜索框
    func close() {
        if modelLoaded { model.isWindowPinned = false }
        let host = self.host
        self.host = nil
        hide()
        host?.back()
    }

    /// 关掉。从搜索框打开的，告诉它面板没了（点了别处、在设置里关掉了剪贴板历史），它自己决定接着用还是一起关
    func hide() {
        fileAction?.cancel()
        fileAction = nil
        let host = self.host
        self.host = nil
        pasteTarget = nil
        removeKeyMonitor()
        FrontAppTracker.shared.clipboardPanelActive.set(false)
        if lightboxLoaded { lightbox.close() }
        if modelLoaded {
            lastPreviewWasOpen = model.isPreviewOpen
            model.rememberCurrentTab()
            model.cancelPendingClick()
            model.canRememberMovedPosition = false
            model.isWindowPinned = false
            model.hoveredID = nil
            hoverPreview.cancel()
        }
        if panelLoaded && panel.isVisible {
            pendingPaste = nil
            model.cancelTextCopy()
            panel.allowKey = true
            panel.endEditing(for: nil)
            panel.orderOut(nil)
            model.setPreviewOpen(false)
        }
        if modelLoaded {
            model.setActive(false)
            model.thumbnails.removeAll()
            model.previews.removeAll()
        }
        host?.resigned()
    }

    /// 把选中的条目放进剪贴板，再模拟 ⌘V 粘贴到原来的应用里。
    func paste(_ item: ClipboardItem) {
        paste(item, usedIDs: [item.id])
    }

    private func paste(_ item: ClipboardItem, usedIDs: [UUID]) {
        if let host {
            guard item.kind == .text, let text = item.text else {
                model.showFeedback(L("文件搜索框只能粘贴文字"))
                return
            }
            self.host = nil
            hide()
            store.markUsed(usedIDs, keepPlace: configStore.config.clipboard.keepPlaceOnPaste)
            host.insert(text)
            return
        }
        prepareWrite(item) { [weak self] in self?.pasteWrittenItems(usedIDs) }
    }

    private func pasteWrittenItems(_ usedIDs: [UUID]) {
        let keepPlace = configStore.config.clipboard.keepPlaceOnPaste
        let count = pasteboard.changeCount
        let pinned = modelLoaded && model.isWindowPinned

        if pinned {
            // 钉住窗口连续粘贴：不关闭面板，短暂将焦点交还目标应用后发送 ⌘V。
            store.markUsed(usedIDs, keepPlace: keepPlace)
            guard pasteboard.name == .general, Permissions.accessibility else { return }
            let targetPID: pid_t? = {
                if let front = NSWorkspace.shared.frontmostApplication,
                   front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                    return front.processIdentifier
                }
                if let saved = pasteTarget?.pid, saved != ProcessInfo.processInfo.processIdentifier {
                    return saved
                }
                return lastExternalPID
            }()
            guard let pid = targetPID,
                  let targetApp = NSRunningApplication(processIdentifier: pid) else { return }
            let request = UUID()
            pendingPaste = request
            hoverPreview.cancel()
            if lightboxLoaded { lightbox.close() }
            FrontAppTracker.shared.clipboardPanelActive.set(false)
            panel.allowKey = false
            panel.endEditing(for: nil)
            if panel.isKeyWindow {
                // 非激活面板成为 key 后，orderOut 会让窗口服务立刻把键盘焦点交回前台应用，再以非 key 浮在最前。
                panel.orderOut(nil)
                panel.orderFront(nil)
            }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
                targetApp.activate()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                Synthetic.afterModifiersReleased {
                    guard let self, self.pendingPaste == request else { return }
                    self.pendingPaste = nil
                    defer { self.panel.allowKey = true }
                    guard self.pasteboard.changeCount == count,
                          NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                          self.pasteboard.changeCount == count else { return }
                    Synthetic.tap(KeyStroke(KeyCode.v, .maskCommand))
                }
            }
            return
        }

        let target = pasteTarget
        hide()
        store.markUsed(usedIDs, keepPlace: keepPlace)
        guard pasteboard.name == .general, let target, Permissions.accessibility else { return }
        let request = UUID()
        pendingPaste = request
        // 等面板消失、原来的窗口重新接收键盘输入，并且用户松开修饰键之后再粘贴。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            Synthetic.afterModifiersReleased {
                guard let self, self.pendingPaste == request else { return }
                self.pendingPaste = nil
                guard self.pasteboard.changeCount == count, target.isCurrent,
                      self.pasteboard.changeCount == count else { return }
                Synthetic.tap(KeyStroke(KeyCode.v, .maskCommand))
            }
        }
    }

    private func copy(_ item: ClipboardItem) {
        prepareWrite(item) { [weak self] in self?.model.showFeedback(L("已复制")) }
    }

    private func copyAndMaybeClose(_ item: ClipboardItem) {
        prepareWrite(item) { [weak self] in
            guard let self else { return }
            if self.modelLoaded && self.model.isWindowPinned {
                self.model.showFeedback(L("已复制"))
            } else {
                self.hide()
            }
        }
    }

    private func copyRawText(_ text: String) {
        let pbItem = NSPasteboardItem()
        pbItem.setString(text, forType: .string)
        if replacePasteboard(with: [pbItem]) {
            model.showFeedback(L("已复制 %@", String(text.prefix(24))))
        } else {
            model.showFeedback(L("未能写入剪贴板"))
        }
    }

    /// 文件引用可能指向慢速磁盘、断开的卷或尚未拉取的远端设备。等待时保留面板和现有剪贴板。
    private func prepareWrite(_ item: ClipboardItem, completed: @escaping () -> Void) {
        fileAction?.cancel()
        fileAction = nil
        guard item.kind == .files else {
            if write(item) { completed() }
            else { model.showFeedback(L("未能写入剪贴板")) }
            return
        }
        if item.isPendingRemoteFiles, let remote = item.remoteFiles {
            let progressMessage = L("正在从 %@ 接收文件…", remote.originDeviceName)
            model.showFeedback(progressMessage, autoDismiss: false)
            fileAction = Task { [weak self] in
                guard let self else { return }
                let progressWatch = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        guard let self, !Task.isCancelled else { break }
                        if let prog = self.sync.activeTransfers[remote.transferID] {
                            self.model.showFeedback(
                                L("正在从 %@ 接收文件… %ld%%", remote.originDeviceName, prog.percent),
                                autoDismiss: false
                            )
                        }
                    }
                }
                defer { progressWatch.cancel() }
                do {
                    let urls = try await self.sync.pullRemoteFiles(info: remote)
                    guard !Task.isCancelled else { return }
                    self.fileAction = nil
                    self.store.completeRemoteFiles(transferID: remote.transferID, localURLs: urls)
                    if !urls.isEmpty, self.replacePasteboard(with: urls.map { $0 as NSURL }) {
                        self.model.clearFeedback()
                        completed()
                    } else {
                        self.model.showFeedback(L("未能写入剪贴板"))
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self.fileAction = nil
                    self.model.showFeedback(error.localizedDescription)
                }
            }
            return
        }
        let urls = item.fileURLs ?? []
        let changeCount = pasteboard.changeCount
        let checkingMessage = L("正在检查文件…")
        model.showFeedback(checkingMessage, autoDismiss: false)
        fileAction = Task { [weak self] in
            let available = await Self.filesAvailable(urls)
            guard let self, !Task.isCancelled else { return }
            fileAction = nil
            guard store.items.contains(where: { $0.id == item.id }) else {
                model.clearFeedbackIf(checkingMessage)
                return
            }
            guard available else { model.showFeedback(L("部分文件已移动、删除或暂不可用")); return }
            guard pasteboard.changeCount == changeCount else {
                model.showFeedback(L("剪贴板已更改，请重试"))
                return
            }
            if replacePasteboard(with: urls.map { $0 as NSURL }) {
                model.clearFeedbackIf(checkingMessage)
                completed()
            } else {
                model.showFeedback(L("未能写入剪贴板"))
            }
        }
    }

    static func filesAvailable(_ urls: [URL]) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            guard !urls.isEmpty else { return false }
            let fm = FileManager.default
            for url in urls {
                if Task.isCancelled { return false }
                guard url.isFileURL, fm.fileExists(atPath: url.path) else { return false }
            }
            return true
        }.value
    }

    /// 写进剪贴板。图片文件丢失等原因写不了时返回 false，这时不能再粘贴，否则会贴出剪贴板里原有的东西。
    private func write(_ item: ClipboardItem) -> Bool {
        let pbItem = NSPasteboardItem()
        var pendingProvider: LazyTIFFProvider?
        switch item.kind {
        case .text:
            pbItem.setString(item.text ?? "", forType: .string)
            for (type, data) in store.extraData(for: item) {
                pbItem.setData(data, forType: NSPasteboard.PasteboardType(type))
            }
        case .image:
            guard let url = store.imageURL(for: item), let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                Log.clipboard.error("找不到图片文件，无法写入剪贴板")
                return false
            }
            let ext = url.pathExtension.lowercased()
            if ext == "gif" {
                pbItem.setData(data, forType: ClipboardWatcher.gifPasteboardType)
                if let png = ClipboardImage.firstFramePNG(from: data) {
                    pbItem.setData(png, forType: .png)
                    let provider = LazyTIFFProvider(png: png)
                    pendingProvider = provider
                    pbItem.setDataProvider(provider, forTypes: [.tiff])
                }
            } else if ext == "tiff" {
                pbItem.setData(data, forType: .tiff)
                if let png = ClipboardImage.png(fromTIFF: data) { pbItem.setData(png, forType: .png) }
            } else {
                pbItem.setData(data, forType: .png)
                // 按需生成 TIFF，避免粘贴高分辨率 PNG 时在主线程同步展开数十 MB 位图。
                let provider = LazyTIFFProvider(png: data)
                pendingProvider = provider
                pbItem.setDataProvider(provider, forTypes: [.tiff])
            }
        case .files:
            return false
        }
        return replacePasteboard(with: [pbItem], tiffProvider: pendingProvider)
    }

    private func replacePasteboard(with objects: [NSPasteboardWriting], tiffProvider newProvider: LazyTIFFProvider? = nil) -> Bool {
        tiffProvider = newProvider
        pasteboard.clearContents()
        guard pasteboard.writeObjects(objects) else {
            tiffProvider = nil
            return false
        }
        watcher.noteOwnWrite()
        return true
    }

    // MARK: - 面板

    private func makeModel() -> ClipboardPanelModel {
        modelLoaded = true
        let model = ClipboardPanelModel(store: store, pasteboard: pasteboard, sync: sync)
        model.recordingPaused = isRecordingPaused
        syncModelPreferences(from: configStore.config.clipboard, on: model)
        model.setActive(false)
        model.onPaste = { [weak self] item in self?.paste(item) }
        model.onPasteBatch = { [weak self] items in self?.pasteBatch(items) }
        model.onPasteFilesBatch = { [weak self] items in self?.pasteFilesBatch(items) }
        model.onCopy = { [weak self] item in self?.copy(item) }
        model.onCopyAndClose = { [weak self] item in self?.copyAndMaybeClose(item) }
        model.onCopyRawText = { [weak self] text in self?.copyRawText(text) }
        model.onSaveToDownloads = { [weak self] item in self?.saveToDownloads(item) }
        model.onSaveFiles = { [weak self] items, merged in self?.saveAsFiles(items, merged: merged) }
        model.onOpenExternal = { [weak self] item in self?.openExternal(item) }
        model.onEditImage = { [weak self] item in self?.editImage(item) }
        model.onOpenLightbox = { [weak self] item in self?.openLightbox(for: item) }
        model.onSelectionChanged = { [weak self] item in self?.syncLightbox(with: item) }
        model.onWindowPinChanged = { [weak self] pinned in
            guard let self else { return }
            if pinned {
                self.hoverPreview.cancel()
            }
        }
        model.onPinnedFirstChanged = { [weak self] value in
            self?.configStore.config.clipboard.pinnedFirst = value
        }
        model.onRememberMovedPosition = { [weak self] in
            self?.commitRememberedPosition()
        }
        model.recordHoverMotion = { [weak self] screenPoint in
            self?.hoverPreview.recordHoverMotion(at: screenPoint)
        }
        model.shouldHoldHover = { [weak self] screenPoint in
            self?.hoverPreview.shouldHoldHover(at: screenPoint) ?? false
        }
        model.onBatchSeparatorChanged = { [weak self] sep in
            self?.configStore.config.clipboard.batchSeparator = sep
        }
        model.onDefaultOpenFilterChanged = { [weak self] key in
            self?.configStore.config.clipboard.defaultOpenFilter = key
        }
        model.onSendToDevice = { [weak self] item, targetDeviceID in
            guard let self else { return }
            self.sync.sendHistoryItem(item, store: self.store, targetDeviceID: targetDeviceID)
            if let targetDeviceID,
               let peer = self.sync.connectedPeers.first(where: { $0.deviceID == targetDeviceID }) {
                self.model.showFeedback(L("已发送到 %@", peer.deviceName))
            } else {
                self.model.showFeedback(L("已发送到所有在线设备"))
            }
        }
        model.onCopiedToPasteboard = { [weak self] in self?.watcher.noteOwnWrite() }
        model.onPreviewChange = { [weak self] open in self?.resizeForPreview(open) }
        model.onHoverChange = { [weak self] id in self?.updateHoverPreview(id) }
        store.onRemoveFiles = { [weak model] urls in
            for url in urls {
                model?.thumbnails.remove(url)
                model?.previews.remove(url)
            }
        }
        model.onFloat = { [weak self] item in self?.floatImage(item) }
        model.onFloatText = { [weak self] item in self?.floatText(item) }
        model.onClose = { [weak self] in self?.close() }
        return model
    }

    func pasteBatch(_ items: [ClipboardItem]) {
        guard var combined = items.first else { return }
        let sep = configStore.config.clipboard.batchSeparator.value
        let parts: [String] = items.compactMap { item in
            if item.kind == .text { return item.text }
            if item.kind == .files, let urls = item.fileURLs, !urls.isEmpty {
                return urls.map(\.path).joined(separator: sep)
            }
            return nil
        }
        guard !parts.isEmpty else { return }
        var remaining = ClipboardWatcher.maxTextBytes - max(0, parts.count - 1) * sep.utf8.count
        for part in parts {
            remaining -= part.utf8.count
            if remaining < 0 {
                model.showFeedback(L("合并内容太长，请减少选择的条目"))
                return
            }
        }
        combined.kind = .text
        combined.text = parts.joined(separator: sep)
        combined.extraFiles = [:]
        paste(combined, usedIDs: items.map(\.id))
    }

    private func pasteFilesBatch(_ items: [ClipboardItem]) {
        let urls = items.flatMap { $0.fileURLs ?? [] }
        guard !urls.isEmpty else { return }
        fileAction?.cancel()
        fileAction = nil
        let usedIDs = items.map(\.id)
        let changeCount = pasteboard.changeCount
        let checkingMessage = L("正在检查文件…")
        model.showFeedback(checkingMessage, autoDismiss: false)
        fileAction = Task { [weak self] in
            let available = await Self.filesAvailable(urls)
            guard let self, !Task.isCancelled else { return }
            self.fileAction = nil
            guard available else { self.model.showFeedback(L("部分文件已移动、删除或暂不可用")); return }
            guard self.pasteboard.changeCount == changeCount else {
                self.model.showFeedback(L("剪贴板已更改，请重试"))
                return
            }
            if self.replacePasteboard(with: urls.map { $0 as NSURL }) {
                self.model.clearFeedbackIf(checkingMessage)
                self.pasteWrittenItems(usedIDs)
            } else {
                self.model.showFeedback(L("未能写入剪贴板"))
            }
        }
    }

    private func makePanel() -> ClipboardPanel {
        panelLoaded = true
        let panel = ClipboardPanel()
        let host = NSHostingView(rootView: ClipboardPanelView(model: model))
        // 面板带隐藏的标题栏（为了圆角和阴影），不给它让位置，否则搜索框上面会空出一条
        host.safeAreaRegions = []
        host.sizingOptions = []
        panel.contentView = host
        panel.onBecomeKey = { [weak self] in
            guard let self, self.panelLoaded, self.panel.isVisible else { return }
            FrontAppTracker.shared.clipboardPanelActive.set(true)
        }
        panel.onResignKey = { [weak self] in
            guard let self else { return }
            FrontAppTracker.shared.clipboardPanelActive.set(false)
            if self.modelLoaded { self.model.cancelPendingPaste() }
            if self.modelLoaded && self.model.isWindowPinned {
                self.hoverPreview.cancel()
                return
            }
            self.hide()
        }
        resizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didEndLiveResizeNotification,
            object: panel,
            queue: .main
        ) { [weak self, weak panel] _ in
            MainActor.assumeIsolated {
                guard let self, let panel, panel.isVisible else { return }
                self.persistPanelSize(panel.frame.size)
            }
        }
        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: panel,
            queue: .main
        ) { [weak self, weak panel] _ in
            MainActor.assumeIsolated {
                guard let self, let panel, panel.isVisible else { return }
                self.handlePanelMoved(panel)
            }
        }
        activeAppObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
                self?.lastExternalPID = app.processIdentifier
            }
        }
        return panel
    }

    /// 面板快捷键在搜索框之前处理，组字时由输入法优先处理。
    private func installKeyMonitor() {
        removeKeyMonitor()
        let events: NSEvent.EventTypeMask = [.keyDown, .flagsChanged, .scrollWheel, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            guard let self else { return event }
            let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if event.type == .flagsChanged, self.panel.isKeyWindow {
                let want = mods.contains(.option)
                if self.model.showsQuickPasteNumbers != want {
                    self.model.showsQuickPasteNumbers = want
                }
            }
            // 允许在悬停预览浮窗中滚动或划词不立刻销毁悬停卡片。
            if event.window !== self.panel {
                if event.type == .keyDown, event.keyCode == KeyCode.escape, self.lightboxLoaded, self.lightbox.isVisible {
                    self.lightbox.close()
                    return nil
                }
                return event
            }
            if event.type != .flagsChanged && !self.hoverPreview.isPointerInside {
                self.hoverPreview.cancel()
            }
            guard event.type == .keyDown else { return event }
            let key = CGKeyCode(event.keyCode)
            if let editor = self.panel.firstResponder as? NSTextView, editor.hasMarkedText() { return event }

            // 悬停预览划词后直接 ⌘C 复制或 Enter 粘贴选中片段。
            if let hoverExcerpt = self.hoverPreview.selectedText, !hoverExcerpt.isEmpty {
                if mods == .command && key == KeyCode.c {
                    if !event.isARepeat {
                        self.copyRawText(hoverExcerpt)
                        self.hoverPreview.cancel()
                    }
                    return nil
                }
                if mods.isEmpty && (key == KeyCode.returnKey || key == KeyCode.keypadEnter) {
                    if !event.isARepeat {
                        self.hoverPreview.cancel()
                        self.model.pasteTextSnippet(hoverExcerpt)
                    }
                    return nil
                }
            }

            if self.lightboxLoaded, self.lightbox.isVisible, key == KeyCode.escape, mods.isEmpty {
                self.lightbox.close()
                return nil
            }
            if self.model.isEditingText {
                if key == KeyCode.escape && mods.isEmpty {
                    self.model.cancelEditText()
                    return nil
                }
                if (key == KeyCode.returnKey || key == KeyCode.keypadEnter) && (mods == .command || mods == .control) {
                    if !event.isARepeat {
                        self.model.saveEditedText(allowDuplicate: self.configStore.config.clipboard.keepDuplicates)
                    }
                    return nil
                }
                return event
            }
            if self.model.isEditingNote {
                if key == KeyCode.escape, mods.isEmpty {
                    self.model.cancelNote()
                    return nil
                }
                return event
            }
            if self.model.isEditingGroup {
                if key == KeyCode.escape, mods.isEmpty {
                    self.model.cancelGroupEditor()
                    return nil
                }
                return event
            }

            if mods == .option, let index = Self.quickPasteKeys.firstIndex(of: key) {
                if !event.isARepeat { self.model.pasteVisibleRow(index + 1) }
                return nil
            }
            if mods.isEmpty, key == KeyCode.returnKey || key == KeyCode.keypadEnter,
               self.panel.firstResponder is ClipboardPreviewTextView, let item = self.model.selectedItem {
                if !event.isARepeat { self.model.pastePreview(item) }
                return nil
            }
            if key == KeyCode.escape, mods.isEmpty {
                self.model.cancel()
                return nil
            }
            if key == KeyCode.y, mods == .command {
                if !event.isARepeat {
                    if self.model.isPreviewOpen { self.model.cancel() }
                    else { self.model.setPreviewOpen(true) }
                }
                return nil
            }
            if key == KeyCode.t, mods == .command || mods == .control {
                if !event.isARepeat { self.model.toggleWindowPin() }
                return nil
            }
            if key == KeyCode.g, mods == .command || mods == .control {
                if !event.isARepeat { self.model.beginFindGroup() }
                return nil
            }
            if key == KeyCode.z, mods == .command, self.model.query.isEmpty, self.store.canUndo {
                if !event.isARepeat { self.model.undoDelete() }
                return nil
            }
            if key == KeyCode.a, mods == .command, self.model.query.isEmpty,
               !(self.panel.firstResponder is ClipboardPreviewTextView) {
                if !event.isARepeat { self.model.selectAllVisible() }
                return nil
            }
            if key == KeyCode.e, mods == .command || mods == .control, let item = self.model.selectedItem {
                if !event.isARepeat {
                    if item.kind == .text && !item.isMasked {
                        self.model.beginEditText(item)
                    } else if item.kind == .image || (item.isImageFilesOnly && item.fileCount == 1) {
                        self.editImage(item)
                    }
                }
                return nil
            }
            if key == KeyCode.s, mods == .command || mods == .control {
                let targets = self.model.activeItemsForAction
                if !targets.isEmpty, !event.isARepeat {
                    self.saveAsFiles(targets, merged: false)
                }
                return nil
            }
            if (key == KeyCode.upArrow || key == KeyCode.downArrow), mods == .shift {
                let delta = key == KeyCode.upArrow ? -1 : 1
                self.model.extendSelection(delta)
                return nil
            }
            if (key == KeyCode.upArrow || key == KeyCode.downArrow), mods == .command,
               self.model.canReorderCurrentList(), let item = self.model.selectedItem {
                if !event.isARepeat {
                    let visualDelta = key == KeyCode.upArrow ? -1 : 1
                    let logicalDelta = self.model.opensAbove ? -visualDelta : visualDelta
                    self.model.moveItemInCurrentList(item, delta: logicalDelta)
                }
                return nil
            }
            if key == KeyCode.space, mods.isEmpty, self.model.isPreviewOpen, self.model.query.isEmpty,
               let item = self.model.selectedItem,
               (item.kind == .image || item.isImageFilesOnly), !item.isMasked {
                if !event.isARepeat { self.openLightbox(for: item) }
                return nil
            }
            if key == KeyCode.c, mods == [.command, .shift] || mods == [.control, .shift],
               let item = self.model.selectedItem {
                if !event.isARepeat { self.model.onCopy(item) }
                return nil
            }
            if (key == KeyCode.returnKey || key == KeyCode.keypadEnter), mods == .shift,
               let item = self.model.selectedItem, item.kind == .text {
                if !event.isARepeat { self.model.pasteAlternate(item) }
                return nil
            }
            if key == KeyCode.f3, mods.isEmpty, let item = self.model.selectedItem {
                if !event.isARepeat {
                    if item.kind == .image || item.isImageFilesOnly {
                        self.floatImage(item)
                    } else if item.kind == .text && !item.isMasked {
                        self.floatText(item)
                    }
                }
                return nil
            }
            if key == KeyCode.p, mods == .command || mods == .control {
                if !event.isARepeat { self.model.togglePinSelected() }
                return nil
            }
            if self.model.handleDeleteShortcut(key, modifiers: mods, isRepeat: event.isARepeat) {
                return nil
            }
            return event
        }
    }

    private func updateHoverPreview(_ id: UUID?) {
        guard configStore.config.clipboard.hoverPreview,
              panelLoaded, panel.isVisible, !model.isPreviewOpen, !model.isModalInputActive else {
            hoverPreview.cancel()
            return
        }
        guard let id else {
            hoverPreview.scheduleDismissIfOutside(owner: panel)
            return
        }
        hoverPreview.schedule(owner: panel) { [weak self] in
            guard let self, self.model.hoveredID == id, !self.model.isPreviewOpen,
                  let item = self.model.results.first(where: { $0.id == id }) else { return nil }
            let snippet = ClipboardHoverPayload.readTextFileSnippet(for: item)
            return ClipboardHoverPayload(
                item: item,
                imageURL: self.store.imageURL(for: item),
                cache: self.model.previews,
                fileTextSnippet: snippet
            )
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    /// 展开预览时优先留住列表的位置。右侧空间不够时向左移动，收起时回到展开前的位置。
    private func resizeForPreview(_ open: Bool) {
        guard panelLoaded, panel.isVisible, let screen = panel.screen else { return }
        let inset = ClipboardPanelPlacement.screenInset
        let area = screen.visibleFrame.insetBy(dx: inset, dy: inset)
        var frame = panel.frame
        let baseWidth = savedPanelSize().width
        let targetExpandedWidth = baseWidth + ClipboardPanel.previewWidth
        if open {
            guard area.width >= ClipboardPanel.expandedWidth else { return }
            frame.size.width = min(targetExpandedWidth, area.width)
            frame = WindowPlacement.fittedFrame(frame, in: area, centered: false)
            previewOffset = panel.frame.minX - frame.minX
        } else {
            if lightboxLoaded { lightbox.close() }
            guard let offset = previewOffset else { return }
            previewOffset = nil
            frame.origin.x += offset
            frame.size.width = min(baseWidth, area.width)
            frame = WindowPlacement.fittedFrame(frame, in: area, centered: false)
        }
        setPanelFrameProgrammatically(frame, display: true)
    }

    private func setPanelFrameProgrammatically(_ frame: CGRect, display: Bool) {
        isProgrammaticMove = true
        panel.setFrame(frame, display: display)
        isProgrammaticMove = false
    }

    private func savedFractionalOrigin() -> CGPoint? {
        guard !SelfTest.isRequested else { return nil }
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: Self.panelPosXFracKey) != nil,
              defaults.object(forKey: Self.panelPosYFracKey) != nil else { return nil }
        let fx = min(max(defaults.double(forKey: Self.panelPosXFracKey), 0), 1)
        let fy = min(max(defaults.double(forKey: Self.panelPosYFracKey), 0), 1)
        return CGPoint(x: fx, y: fy)
    }

    private func persistFractionalOrigin(_ frac: CGPoint) {
        guard !SelfTest.isRequested else { return }
        UserDefaults.standard.set(Double(min(max(frac.x, 0), 1)), forKey: Self.panelPosXFracKey)
        UserDefaults.standard.set(Double(min(max(frac.y, 0), 1)), forKey: Self.panelPosYFracKey)
    }

    private func handlePanelMoved(_ panel: ClipboardPanel) {
        guard !isProgrammaticMove, !SelfTest.isRequested, host == nil, let screen = panel.screen else { return }
        let area = screen.visibleFrame.insetBy(dx: ClipboardPanelPlacement.screenInset, dy: ClipboardPanelPlacement.screenInset)
        let spanX = max(1, area.width - panel.frame.width)
        let spanY = max(1, area.height - panel.frame.height)
        let frac = CGPoint(
            x: min(max((panel.frame.minX - area.minX) / spanX, 0), 1),
            y: min(max((panel.frame.minY - area.minY) / spanY, 0), 1)
        )
        pendingDraggedFractionalOrigin = frac
        if configStore.config.clipboard.openAt == .last {
            persistFractionalOrigin(frac)
            return
        }
        if !offeredRememberThisSession {
            let defaults = UserDefaults.standard
            let shown = defaults.integer(forKey: Self.rememberPosPromptCountKey)
            if shown < 3 {
                offeredRememberThisSession = true
                defaults.set(shown + 1, forKey: Self.rememberPosPromptCountKey)
                model.canRememberMovedPosition = true
            }
        }
    }

    private func commitRememberedPosition() {
        model.canRememberMovedPosition = false
        if let frac = pendingDraggedFractionalOrigin {
            persistFractionalOrigin(frac)
        }
        configStore.config.clipboard.openAt = .last
        model.showFeedback(L("已记住面板位置，下次打开将恢复此处"))
    }

    /// 按设置决定面板打开位置：贴着本程序搜索框、上次记住位置、光标旁或鼠标旁。
    private func placement(at pointer: CGPoint, beside given: NSRect?, pasteTarget: ClipboardPasteTarget?) -> ClipboardPanelPlacement {
        let size = savedPanelSize()
        let cfg = configStore.config.clipboard
        if let given, let hostScreen = WindowPlacement.screen(containing: CGPoint(x: given.midX, y: given.midY)) {
            return .init(anchor: given, gap: 4, visibleFrame: hostScreen.visibleFrame, panelSize: size, flipAbove: true)
        }
        let visible = WindowPlacement.pointerScreen(at: pointer)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        if cfg.openAt == .last, let frac = savedFractionalOrigin() {
            let area = visible.insetBy(dx: ClipboardPanelPlacement.screenInset, dy: ClipboardPanelPlacement.screenInset)
            let width = min(size.width, area.width)
            let height = min(size.height, area.height)
            let x = area.minX + frac.x * max(0, area.width - width)
            let y = area.minY + frac.y * max(0, area.height - height)
            let fitted = WindowPlacement.fittedFrame(CGRect(x: x, y: y, width: width, height: height), in: area, centered: false)
            return ClipboardPanelPlacement(frame: fitted, opensAbove: false)
        }
        if cfg.openAt == .caret {
            let caret: NSRect?
            if let element = pasteTarget?.focusedTextElement {
                caret = CaretLocator.caretRect(in: element)
            } else {
                caret = CaretLocator.caretRect()
            }
            if let caret,
               let screen = WindowPlacement.screen(containing: CGPoint(x: caret.minX, y: caret.midY)),
               caret.height <= screen.visibleFrame.height / 4 {
                return .init(anchor: caret, gap: 12, visibleFrame: screen.visibleFrame, panelSize: size, flipAbove: cfg.flipAbove)
            }
        }
        return .init(anchor: NSRect(origin: pointer, size: .zero), gap: 4, visibleFrame: visible, panelSize: size, flipAbove: cfg.flipAbove)
    }
}

/// 通过辅助功能接口查询文字光标在屏幕上的位置。
enum CaretLocator {
    /// 返回 AppKit 坐标（原点在主屏幕左下角）。
    static func caretRect() -> NSRect? {
        guard Permissions.accessibility,
              let element = FocusInspector().focusedElement(), FocusInspector.focusKind(of: element) == .text
        else { return nil }
        return caretRect(in: element)
    }

    /// 对已确认为文本输入焦点的元素查询光标位置，避免呼出剪贴板时重复 AX 查询。
    static func caretRect(in element: AXUIElement) -> NSRect? {
        AXUIElementSetMessagingTimeout(element, 0.08)
        guard let primary = NSScreen.screens.first,
              let selected: CFRange = element.axValue(kAXSelectedTextRangeAttribute, type: .cfRange),
              selected.location >= 0, selected.length >= 0, selected.location < Int.max - selected.length
        else { return nil }

        // 选中文本时贴着选区末端。部分应用只返回有长度的文字范围。
        let end = selected.location + selected.length
        let rect: CGRect
        let x: CGFloat
        if let insertion = bounds(of: CFRange(location: end, length: 0), in: element) {
            rect = insertion
            x = insertion.minX
        } else if let next = bounds(of: CFRange(location: end, length: 1), in: element) {
            rect = next
            x = next.minX
        } else if end > 0, let previous = bounds(of: CFRange(location: end - 1, length: 1), in: element) {
            rect = previous
            x = previous.maxX
        } else {
            return nil
        }

        // 辅助功能接口的坐标原点在主屏幕左上角，y 向下。
        return NSRect(x: x, y: primary.frame.maxY - rect.maxY, width: 0, height: rect.height)
    }

    private static func bounds(of range: CFRange, in element: AXUIElement) -> CGRect? {
        var range = range
        guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
        var boundsValue: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXBoundsForRangeParameterizedAttribute as CFString, parameter, &boundsValue
        ) == .success,
            let boundsValue, CFGetTypeID(boundsValue) == AXValueGetTypeID()
        else { return nil }

        var rect = CGRect.zero
        guard AXValueGetValue(boundsValue as! AXValue, .cgRect, &rect),
              rect.minX.isFinite, rect.maxX.isFinite, rect.minY.isFinite, rect.maxY.isFinite, rect.height > 0
        else { return nil }
        return rect
    }
}

/// 仅在目标应用显式请求 TIFF 格式时才从 PNG 展开位图。
private final class LazyTIFFProvider: NSObject, NSPasteboardItemDataProvider {
    private var png: Data?

    init(png: Data) { self.png = png }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard type == .tiff, let png, let tiff = NSImage(data: png)?.tiffRepresentation else { return }
        item.setData(tiff, forType: .tiff)
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) { png = nil }
}
