// SPDX-License-Identifier: MIT

import AppKit
import SwiftUI
import UniformTypeIdentifiers

private actor ScrollAssembly {
    private var stitcher: ScrollStitcher
    private var lastGrowth = ContinuousClock.now

    func mayBeLoading() -> Bool {
        ContinuousClock.now - lastGrowth < .milliseconds(600) && stitcher.mayBeLoading
    }

    init?(_ sample: ScrollCaptureSource.Sample) {
        guard let stitcher = ScrollStitcher(sample.image, reference: sample.reference) else { return nil }
        self.stitcher = stitcher
    }

    struct Update {
        let progress: ScrollStitcher.Progress
        let shift: Int
        let height: Int
        let thumbnail: CGImage?
        let columns: Range<Int>?
        let loading: Bool
        let cutRevision: Int?
    }

    private var revision = 0
    private var prepared: PinPicture?

    // 只在按下复制且画面已停稳时抢先编码，和最后的取帧窗口并行。
    // 留出末帧改动画布时的写时复制空间，大图和正在加载的页面走常规路径。
    func prepareCopy() {
        guard !Task.isCancelled, !mayBeLoading(),
              stitcher.width <= 20_000_000 / max(1, stitcher.height),
              let image = stitcher.result() else { return }
        prepared = PinPicture(cgImage: image)
    }

    func snapshot(_ progress: ScrollStitcher.Progress = .refreshed) -> Update {
        let moved = progress == .appended || progress == .backtracked
        let update = progress == .refreshed || progress == .appended
        return Update(progress: progress, shift: moved ? stitcher.lastShift : 0, height: stitcher.height,
                      thumbnail: update ? stitcher.thumbnail() : nil, columns: stitcher.bodyColumns,
                      loading: (moved || update) && stitcher.mayBeLoading,
                      cutRevision: stitcher.pastView > 0 ? revision : nil)
    }

    func accept(_ sample: ScrollCaptureSource.Sample) -> Update {
        let progress = stitcher.append(sample.image, reference: sample.reference)
        if progress == .appended { lastGrowth = .now }
        if progress != .unchanged {
            prepared = nil
            revision += 1
        }
        return snapshot(progress)
    }

    func cut(at expected: Int) -> Update? {
        guard revision == expected, stitcher.cutAtView() > 0 else { return nil }
        prepared = nil
        revision += 1
        return snapshot()
    }

    func finish(columns: Range<Int>?) -> PinPicture? {
        if columns == nil, let prepared { return prepared }
        return stitcher.takeResult(columns: columns).map(PinPicture.init(cgImage:))
    }
}

struct ScrollCaptureOverlap {
    private var missedFrames = 0

    var needsBacktrack: Bool { missedFrames >= 3 }

    mutating func recordFrame(_ progress: ScrollStitcher.Progress) {
        missedFrames = progress == .noOverlap ? min(missedFrames + 1, 3) : 0
    }
}

/// 长截图预览窗口：在未进入标注编辑器时直接支持 ⌘C / ⌘S / F3 / E / Esc 快捷键（#752）。
@MainActor
private final class ScrollCapturePreviewPanel: NSPanel {
    var onPreviewKey: ((NSEvent) -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if !(contentView is LongCaptureEditor), onPreviewKey?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if !(contentView is LongCaptureEditor), onPreviewKey?(event) == true { return }
        super.keyDown(with: event)
    }
}

@MainActor
final class ScrollingCapture: NSObject, NSWindowDelegate {
    enum Output { case copy, preview }
    private var requested: Output?
    private var clipboardVersion: Int?
    private var waitingForOverlap = false
    private var lastChange = ContinuousClock.now
    private var activeAssembly: ScrollAssembly?
    private var cutRevision: Int?
    private var lastDirection = ScrollAutoController.Direction()
    private var loading = false
    private var auto: ScrollAutoController?
    private var autoTask: Task<Void, Never>?
    private var globalInput: Any?
    private var localInput: Any?
    private var warningDelay: Task<Void, Never>?
    private var retry: (() -> Void)?
    private let region: ScrollCaptureRegion
    private let status: ScrollCaptureStatus
    private let clipboard: CaptureClipboard
    private let filenameTemplate: String
    private let sourceAppName: String?
    private let defaultSaveDirectory: URL?
    private let shutterSound: Bool
    private let onClose: () -> Void
    private let hud: NSPanel
    private let outline: NSPanel
    private var preview: ScrollCapturePreviewPanel?
    private var savePanel: NSSavePanel?
    private var original: CaptureImage?
    private var annotations = CaptureAnnotations()
    private var output: PinPicture?
    private var previewNotice: String?
    private weak var viewport: CaptureImageViewport?
    var onAutomaticSave: ((CGImage, PreparedPNG) -> Void)?
    var onExport: (() -> Void)?
    private var sampling: Task<Void, Never>?
    private var copyTask: Task<Void, Never>?
    private var renderTask: Task<Void, Never>?
    private var renderCancelled: Locked<Bool>?
    private var isSaving = false
    private var source: ScrollCaptureSource?
    private var finishDelay: Task<Void, Never>?
    private var originalApp: NSRunningApplication?

    /// 仍在实时采样阶段（尚未进入可跨桌面移动的预览/标注窗口）。
    var isSampling: Bool { preview == nil }

    init(
        region: ScrollCaptureRegion,
        clipboard: CaptureClipboard,
        filenameTemplate: String = "",
        sourceAppName: String? = nil,
        defaultSaveDirectory: URL? = nil,
        shutterSound: Bool = false,
        onClose: @escaping () -> Void
    ) {
        self.region = region
        self.clipboard = clipboard
        self.filenameTemplate = filenameTemplate
        self.sourceAppName = sourceAppName
        self.defaultSaveDirectory = defaultSaveDirectory
        self.shutterSound = shutterSound
        self.onClose = onClose
        status = ScrollCaptureStatus(height: region.height)
        hud = Self.overlay()
        outline = Self.overlay()
        super.init()
        outline.ignoresMouseEvents = true
        outline.hasShadow = false
        let border = NSView()
        border.wantsLayer = true
        border.layer?.borderWidth = 2
        border.layer?.borderColor = NSColor.systemBlue.cgColor
        outline.contentView = border
        outline.setFrame(region.area.insetBy(dx: -2, dy: -2), display: true)
        hud.title = L("长截图")
        let visible = NSScreen.screens.first(where: { $0.frame == region.screen })?.visibleFrame ?? region.screen
        hud.isMovableByWindowBackground = true
        let width = min(480, visible.width - 12)
        let host = NSHostingView(rootView: ScrollCaptureControls(status: status,
            finish: { [weak self] in self?.requestFinish($0) },
            setTrim: { [weak self] in self?.setTrim($0) },
            setAuto: { [weak self] in self?.setAuto($0) },
            cut: { [weak self] in self?.cutHere() },
            retry: { [weak self] in self?.retry?() }, cancel: { [weak self] in self?.onClose() })
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { [weak self] size in
                self?.placeControls(size: size, in: visible)
            })
        hud.contentView = host
        placeControls(size: host.fittingSize, in: visible)
    }

    private func cutHere() {
        guard status.canFinish, let assembly = activeAssembly, let revision = cutRevision else { return }
        stopAuto()
        status.canCut = false
        Task { [weak self] in
            let result = await assembly.cut(at: revision)
            guard let self, activeAssembly === assembly, requested == nil else { return }
            guard let result else {
                status.canCut = cutRevision != nil
                return
            }
            cutRevision = nil
            status.height = result.height
            status.thumbnail = result.thumbnail
            status.canCut = false
        }
    }

    private func setAuto(_ enabled: Bool) {
        stopAuto()
        guard enabled, status.canAuto, status.canFinish, !waitingForOverlap, let scroll = source?.scrollBy else { return }
        guard Permissions.accessibility, CGPreflightPostEventAccess() else {
            status.message = L("自动滚动需要辅助功能权限，仍可手动滚动。")
            return
        }
        let inputs: NSEvent.EventTypeMask = [.scrollWheel, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                            .keyDown, .flagsChanged, .leftMouseDragged, .rightMouseDragged]
        globalInput = NSEvent.addGlobalMonitorForEvents(matching: inputs.union(.mouseMoved)) { [weak self] event in
            if event.type == .scrollWheel, let cg = event.cgEvent, Synthetic.isSynthetic(cg) { return }
            self?.stopAuto()
        }
        // 控制条本身的按钮各自处理点击，避免按下开关时先关后开。
        localInput = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown, .leftMouseDragged]) { [weak self] event in
            self?.stopAuto()
            return event
        }
        guard globalInput != nil, localInput != nil else { stopAuto(); return }
        auto = ScrollAutoController(viewport: region.height, lastShift: lastDirection.lastShift, loading: loading,
                                    now: ProcessInfo.processInfo.systemUptime)
        status.isAuto = true
        status.message = L("正在自动滚动，移动鼠标或手动滚动即可停止。")
        let pointer = NSEvent.mouseLocation
        autoTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
                guard let self, let action = auto?.next(now: ProcessInfo.processInfo.systemUptime) else { return }
                switch action {
                case .wait: continue
                case .scroll(let pixels):
                    // 鼠标在控制条内部移动不会进入全局监听，发送前也要核对。
                    if NSEvent.mouseLocation == pointer, scroll(pixels) { continue }
                case .stop: break
                }
                stopAuto()
                return
            }
        }
    }

    private func stopAuto() {
        autoTask?.cancel()
        autoTask = nil
        auto = nil
        if let globalInput { NSEvent.removeMonitor(globalInput) }
        if let localInput { NSEvent.removeMonitor(localInput) }
        globalInput = nil
        localInput = nil
        guard status.isAuto else { return }
        status.isAuto = false
        if !waitingForOverlap, requested == nil { status.message = L("自动滚动已停止，可手动滚动或复制。") }
    }

    private func setTrim(_ enabled: Bool) {
        status.trimSidebars = enabled
        var rect = region.area
        if enabled, let columns = status.bodyColumns {
            let scale = rect.width / CGFloat(region.width)
            rect.origin.x += CGFloat(columns.lowerBound) * scale
            rect.size.width = CGFloat(columns.count) * scale
        }
        outline.setFrame(rect.insetBy(dx: -2, dy: -2), display: true)
    }

    private func placeControls(size: CGSize, in visible: CGRect) {
        guard size.width > 0, size.height > 0 else { return }
        let x = max(visible.minX + 6, min(region.area.maxX - size.width, visible.maxX - size.width - 6))
        let yBelow = region.area.minY - size.height - 8
        let y = yBelow >= visible.minY + 6 ? yBelow : min(region.area.maxY + 8, visible.maxY - size.height - 6)
        // 控制条可拖离正文，提示换行时保留用户选择的位置。
        let origin = hud.isVisible ? CGPoint(
            x: min(max(hud.frame.minX, visible.minX), visible.maxX - size.width),
            y: min(max(hud.frame.maxY - size.height, visible.minY), visible.maxY - size.height)
        ) : CGPoint(x: x, y: y)
        let frame = CGRect(origin: origin, size: size).integral
        if hud.frame != frame { hud.setFrame(frame, display: true) }
    }

    private static func overlay() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return panel
    }

    func start(makeSource: @escaping ScrollCaptureSource.Factory) {
        retry = { [weak self] in self?.start(makeSource: makeSource) }
        stopAuto()
        lastDirection = ScrollAutoController.Direction()
        waitingForOverlap = false
        status.canRetry = false
        status.height = region.height
        status.thumbnail = nil
        status.bodyColumns = nil
        setTrim(false)
        status.needsBacktrack = false
        status.message = L("正在准备长截图…")
        FrontAppTracker.shared.scrollingCaptureActive.set(true)
        outline.orderFrontRegardless()
        hud.orderFrontRegardless()
        let excluded = Set([CGWindowID(hud.windowNumber), CGWindowID(outline.windowNumber)])
        sampling = Task {
            var assembly: ScrollAssembly?
            var overlap = ScrollCaptureOverlap()
            var notice: String?
            let guide = L("在蓝框内上下滚动，结束后点“复制”。")
            do {
                let startedSource = try await makeSource(region, excluded)
                if Task.isCancelled { startedSource.stop(); return }
                source = startedSource
                for try await frame in startedSource.frames {
                    try Task.checkCancellation()
                    guard let current = assembly else {
                        assembly = await Task.detached(priority: .userInitiated) { ScrollAssembly(frame) }.value
                        try Task.checkCancellation()
                        guard let assembly else { throw ScrollCaptureError.noImage }
                        let initial = await assembly.snapshot()
                        try Task.checkCancellation()
                        lastChange = .now
                        activeAssembly = assembly
                        status.thumbnail = initial.thumbnail
                        loading = initial.loading
                        status.canAuto = startedSource.scrollBy != nil
                        status.message = guide
                        status.canFinish = true
                        continue
                    }
                    let update = await current.accept(frame)
                    try Task.checkCancellation()
                    let progress = update.progress, height = update.height, columns = update.columns
                    if activeAssembly === current, requested == nil {
                        lastDirection.record(update.shift)
                        if progress != .unchanged { loading = update.loading }
                        cutRevision = update.cutRevision
                        if status.canCut != (cutRevision != nil) { status.canCut = cutRevision != nil }
                        let available = progress != .noOverlap && startedSource.scrollBy != nil
                        if status.canAuto != available { status.canAuto = available }
                        auto?.observe(progress, shift: update.shift, loading: loading,
                                      capturedAt: frame.capturedAt, now: ProcessInfo.processInfo.systemUptime)
                    }
                    if progress != .unchanged { lastChange = .now }
                    overlap.recordFrame(progress)
                    waitingForOverlap = progress == .noOverlap
                    if status.height != height { status.height = height }
                    if let thumbnail = update.thumbnail { status.thumbnail = thumbnail }
                    // 勾选后冻结蓝框边界，最后到达的帧不能改变已确认的导出区域。
                    if requested == nil, !status.trimSidebars, status.bodyColumns != columns {
                        status.bodyColumns = columns
                    }
                    if progress == .limit {
                        notice = L("已达到长图尺寸上限，可复制已截部分。")
                        break
                    }
                    if progress == .noOverlap {
                        notice = L("只保留了上次接上的部分。")
                        if requested == nil { warnIfNeeded(overlap) }
                    } else {
                        let reconnected = notice != nil
                        notice = nil
                        clearWarning()
                        let message = status.isAuto ? L("正在自动滚动，移动鼠标或手动滚动即可停止。")
                            : progress == .backtracked ? L("这里已截过，继续滚动可向两端扩展。") : guide
                        if requested == nil, progress != .unchanged || reconnected, status.message != message {
                            status.message = message
                        }
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                if assembly == nil { fail(error); return }
                notice = L("取屏已停止：%@", error.localizedDescription)
            }
            guard !Task.isCancelled else { return }
            stopSource()
            guard let assembly else { fail(ScrollCaptureError.noImage); return }
            status.canFinish = false
            status.message = L("正在生成长图…")
            let columns = status.trimSidebars ? status.bodyColumns : nil
            status.bodyColumns = nil
            let result = await assembly.finish(columns: columns)
            guard !Task.isCancelled else { return }
            guard let result else { fail(ScrollCaptureError.noImage); return }
            output = result
            previewNotice = notice
            // 失去重叠或取屏异常时，先说明结果不完整，避免无提示覆盖剪贴板。
            if requested == .preview || (requested == .copy && notice == nil) {
                export()
            } else {
                offerResult(notice ?? L("取屏已停止，可复制已截部分。"))
            }
        }
    }

    private func clearWarning() {
        warningDelay?.cancel()
        warningDelay = nil
        if status.needsBacktrack { status.needsBacktrack = false }
    }

    private func warnIfNeeded(_ overlap: ScrollCaptureOverlap) {
        guard !status.needsBacktrack else { return }
        if overlap.needsBacktrack {
            let message = L("正在等待画面加载，自动接续中…")
            if status.message != message { status.message = message }
        }
        guard warningDelay == nil else { return }
        // 图片解码期间可能连续输出很多占位帧。按时间而非帧数决定何时提示回滚。
        warningDelay = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            self?.showWarning()
        }
    }

    private func showWarning() {
        status.needsBacktrack = true
        status.message = L("没接上，请往回滚一点，接上后再继续。")
    }

    func requestFinish(_ action: Output = .copy) {
        guard status.canFinish else { return }
        stopAuto()
        status.canFinish = false
        requested = action
        clipboardVersion = action == .copy ? clipboard.pasteboard.changeCount : nil
        if output != nil { export(); return }
        clearWarning()
        status.message = L("正在生成长图…")
        // 保留点击完成时仍在输出的帧。停止供帧后，消费循环会处理完已缓存的帧。
        let began = ContinuousClock.now
        let settled = began - lastChange >= .milliseconds(120)
        let drain = Duration.milliseconds(settled ? 70 : 120)
        let encodeEarly = settled && action == .copy && !status.trimSidebars && !waitingForOverlap
        finishDelay = Task { [weak self] in
            // 已静止的画面也留两帧给合成器。滚动中则等到最后一次变化后安静 70ms，
            // 最多排空 220ms。失配或占位图单独保留原来的 700ms 加载预算。
            if encodeEarly { await self?.activeAssembly?.prepareCopy() }
            var awaitingRepaint = false
            var delay = max(.zero, (began + drain) - ContinuousClock.now)
            while !Task.isCancelled {
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, let assembly = self.activeAssembly else { return }
                let loading = await assembly.mayBeLoading()
                guard !Task.isCancelled, self.activeAssembly === assembly else { return }
                let now = ContinuousClock.now
                let elapsed = now - began
                delay = .milliseconds(35)
                if self.waitingForOverlap || loading {
                    if !awaitingRepaint {
                        self.status.message = L("正在等待画面加载，自动接续中…")
                        awaitingRepaint = true
                    }
                    if elapsed < .milliseconds(700) { continue }
                } else {
                    let quiet = now - self.lastChange
                    let limit = Duration.milliseconds(awaitingRepaint ? 700 : 220)
                    if elapsed < limit && quiet < .milliseconds(70) { continue }
                }
                self.stopSource()
                return
            }
        }
    }

    private func offerResult(_ message: String) {
        requested = nil
        status.message = message
        status.needsBacktrack = true
        status.canFinish = true
    }

    private func export() {
        guard let output, let requested else { return }
        switch requested {
        case .preview:
            present(output.cgImage)
        case .copy:
            guard clipboardVersion == clipboard.pasteboard.changeCount else {
                offerResult(L("剪贴板有新内容。再次点复制可替换。"))
                return
            }
            copyOutput()
        }
    }

    private func stopSource() {
        stopAuto()
        cutRevision = nil
        status.canCut = false
        status.canAuto = false
        activeAssembly = nil
        clearWarning()
        finishDelay?.cancel()
        finishDelay = nil
        source?.stop()
        source = nil
    }

    private func present(_ image: CGImage) {
        FrontAppTracker.shared.scrollingCaptureActive.set(false)
        hud.orderOut(nil)
        outline.orderOut(nil)
        let visible = NSScreen.screens.first(where: { $0.frame == region.screen })?.visibleFrame ?? region.screen
        let size = CGSize(width: min(660, visible.width - 20), height: min(680, visible.height - 48))
        let frame = CGRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2,
                           width: size.width, height: size.height)
        let panel = ScrollCapturePreviewPanel(contentRect: frame, styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = L("长截图预览")
        panel.contentMinSize = CGSize(width: min(size.width, 460), height: min(size.height, 220))
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.delegate = self
        panel.onPreviewKey = { [weak self] event in self?.handlePreviewKey(event) ?? false }
        preview = panel
        let scale = region.source.width / CGFloat(region.width)
        original = CaptureImage(image: image, size: CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale))
        showOutput()
        panel.setContentSize(size)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
    }

    private func handlePreviewKey(_ event: NSEvent) -> Bool {
        guard savePanel == nil, !isSaving else { return false }
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch (event.keyCode, mods) {
        case (KeyCode.c, .command), (KeyCode.c, .control), (KeyCode.returnKey, []), (KeyCode.keypadEnter, []):
            copyOutput()
            return true
        case (KeyCode.s, .command), (KeyCode.s, .control):
            if let png = output?.encoded { save(png) }
            return true
        case (KeyCode.f3, []):
            pinOutput()
            return true
        case (KeyCode.e, []):
            edit()
            return true
        case (KeyCode.escape, []):
            onClose()
            return true
        default:
            return false
        }
    }

    private func copyOutput() {
        guard !isSaving, copyTask == nil, let output else { return }
        let count = clipboard.pasteboard.changeCount
        // 长图可能接近像素上限。预览可立即操作，但编码成功前保留原剪贴板及可重试的画面。
        if output.encoded.isComplete {
            commitCopy(output, count: count)
            return
        }
        copyTask = Task { [weak self] in
            _ = await Task.detached(priority: .userInitiated) { output.encoded.data() != nil }.value
            guard let self, !Task.isCancelled else { return }
            self.copyTask = nil
            self.commitCopy(output, count: count)
        }
    }

    private func commitCopy(_ output: PinPicture, count: Int) {
        guard self.output?.encoded === output.encoded, !isSaving else { return }
        guard clipboard.pasteboard.changeCount == count else {
            if preview == nil { offerResult(L("剪贴板有新内容。再次点复制可替换。")) }
            else { NSSound.beep() }
            return
        }
        guard output.encoded.data() != nil else {
            self.output = PinPicture(cgImage: output.cgImage)
            if preview == nil { offerResult(L("复制失败，请重试或从预览保存。")) }
            else { NSSound.beep() }
            return
        }
        if clipboard.copy(output.encoded) {
            if shutterSound { FeedbackSound.shared.playShutter() }
            onAutomaticSave?(output.cgImage, output.encoded)
            onExport?()
            onClose()
        } else if preview == nil {
            offerResult(L("复制失败，请重试或从预览保存。"))
        } else {
            NSSound.beep()
        }
    }

    private func pinOutput() {
        guard !isSaving, let picture = output else { return }
        if ScreenPins.shared.show(picture, pasteboard: clipboard.pasteboard) != nil {
            onAutomaticSave?(picture.cgImage, picture.encoded)
            onExport?()
            onClose()
        }
    }

    private func showOutput(position: CGFloat = 0) {
        guard let preview, let output else { return }
        preview.title = L("长截图预览")
        preview.contentView = NSHostingView(rootView: ScrollCapturePreview(image: output.cgImage, message: previewNotice,
            position: position, attach: { [weak self] in self?.viewport = $0 },
            edit: { [weak self] in self?.edit() }, copy: { [weak self] in self?.copyOutput() },
            save: { [weak self] in
                if let self, let png = self.output?.encoded { save(png) }
            }, pin: { [weak self] in self?.pinOutput() }))
    }

    private func edit() {
        copyTask?.cancel()
        copyTask = nil
        guard !isSaving, let preview, let original, let frame = preview.contentView?.bounds else { return }
        let editor = LongCaptureEditor(photo: original, annotations: annotations, frame: frame, position: viewport?.position ?? 0,
            onDone: { [weak self] in self?.apply($0) }, onBack: { [weak self] in
                guard let self, let editor = self.preview?.contentView as? LongCaptureEditor else { return }
                showOutput(position: editor.scroller.position)
            })
        preview.title = L("标注长截图")
        preview.contentView = editor
        preview.makeFirstResponder(editor.canvas)
    }

    private func apply(_ changes: CaptureAnnotations) {
        guard let original, let preview, let editor = preview.contentView as? LongCaptureEditor else { return }
        if changes.marks == annotations.marks {
            annotations = changes
            showOutput(position: editor.scroller.position)
            return
        }
        editor.setRendering(true)
        renderCancelled?.set(true)
        renderTask?.cancel()
        let cancelled = Locked(false)
        renderCancelled = cancelled
        renderTask = Task {
            let rendered = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard !cancelled.get(),
                      let image = original.render(original.bounds, marks: changes.marks),
                      !cancelled.get() else { return nil }
                return image
            }.value
            guard !cancelled.get(), !Task.isCancelled, self.preview === preview, preview.contentView === editor else { return }
            renderTask = nil
            renderCancelled = nil
            guard let rendered else {
                editor.setRendering(false)
                _ = await NSAlert(error: ScrollCaptureError.noImage).beginSheetModal(for: preview)
                return
            }
            output = PinPicture(cgImage: rendered)
            annotations = changes
            showOutput(position: editor.scroller.position)
        }
    }

    private func save(_ png: PreparedPNG) {
        copyTask?.cancel()
        copyTask = nil
        guard let preview, savePanel == nil, !isSaving else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        if let directory = defaultSaveDirectory {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue {
                panel.directoryURL = directory
            }
        }
        let pxSize = output?.pixels ?? .zero
        let stem = CaptureFileNameTemplate.formatStem(
            filenameTemplate,
            pixelSize: pxSize,
            appName: sourceAppName,
            fallbackDefault: L("长截图 {yyyy}-{MM}-{dd} {HH}.{mm}.{ss}")
        )
        panel.nameFieldStringValue = "\(stem).png"
        savePanel = panel
        if let front = NSWorkspace.shared.frontmostApplication, front != .current {
            originalApp = front
        }
        NSApp.activate()
        panel.beginSheetModal(for: preview) { [weak self] response in
            guard let self, savePanel === panel else { return }
            savePanel = nil
            guard response == .OK, let url = panel.url else { return }
            isSaving = true
            let playsShutter = shutterSound
            Task {
                let error: Error? = await Task.detached(priority: .userInitiated) {
                    do {
                        guard let data = png.data() else { throw ScrollCaptureError.noImage }
                        try data.write(to: url, options: .atomic)
                        return nil
                    }
                    catch { return error }
                }.value
                self.isSaving = false
                guard self.preview === preview else { return }
                if let error {
                    _ = await NSAlert(error: error).beginSheetModal(for: preview)
                    return
                }
                if playsShutter { FeedbackSound.shared.playShutter() }
                self.onExport?()
                self.onClose()
            }
        }
    }

    private func fail(_ error: Error) {
        stopSource()
        requested = nil
        status.canFinish = false
        status.needsBacktrack = true
        status.canRetry = true
        FrontAppTracker.shared.scrollingCaptureActive.set(false)
        status.message = error.localizedDescription
    }

    func windowWillClose(_ notification: Notification) { onClose() }

    func close() {
        FrontAppTracker.shared.scrollingCaptureActive.set(false)
        isSaving = false
        retry = nil
        copyTask?.cancel()
        copyTask = nil
        sampling?.cancel()
        sampling = nil
        renderCancelled?.set(true)
        renderCancelled = nil
        renderTask?.cancel()
        renderTask = nil
        stopSource()
        let save = savePanel
        savePanel = nil
        save?.cancel(nil)
        preview?.delegate = nil
        preview?.close()
        preview = nil
        original = nil
        output = nil
        hud.orderOut(nil)
        outline.orderOut(nil)
        if NSApp.isActive, let originalApp, originalApp != .current { originalApp.activate(options: []) }
        originalApp = nil
    }
}
