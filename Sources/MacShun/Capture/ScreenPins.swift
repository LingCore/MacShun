// SPDX-License-Identifier: MIT

import AppKit
import ImageIO
import UniformTypeIdentifiers

/// 保存和复制始终使用原始 PNG；缩放、窗口阴影和透明度只影响屏幕显示。
struct PinPicture {
    let encoded: PreparedPNG
    let cgImage: CGImage
    let pixels: CGSize

    init(cgImage: CGImage) {
        self.cgImage = cgImage
        pixels = CGSize(width: cgImage.width, height: cgImage.height)
        encoded = PreparedPNG(cgImage)
    }

    init?(cgImage: CGImage, png: Data) {
        guard cgImage.width > 0, cgImage.height > 0, !png.isEmpty else { return nil }
        encoded = PreparedPNG(data: png)
        self.cgImage = cgImage
        pixels = CGSize(width: cgImage.width, height: cgImage.height)
    }

    init?(png: Data) {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil),
              cg.width > 0, cg.height > 0 else { return nil }
        encoded = PreparedPNG(data: png)
        self.cgImage = cg
        pixels = CGSize(width: cg.width, height: cg.height)
    }

    @MainActor static func read(_ pasteboard: NSPasteboard) -> PinPicture? {
        if let data = pasteboard.data(forType: .png), let picture = PinPicture(png: data) { return picture }
        guard let cg = readImage(pasteboard), let data = CaptureImage.pngData(cg) else { return nil }
        return PinPicture(cgImage: cg, png: data)
    }

    /// 画布粘贴只需要像素，避免再同步编码一份 PNG。
    @MainActor static func readImage(_ pasteboard: NSPasteboard, maxSide: Int? = nil) -> CGImage? {
        if let maxSide, let type = pasteboard.availableType(from: [.png, .tiff, .init(UTType.jpeg.identifier)]),
           let data = pasteboard.data(forType: type),
           let source = CGImageSourceCreateWithData(data as CFData, nil) {
            return orientedCGImage(from: source, maxSide: maxSide)
        }
        let image: NSImage?
        if pasteboard.types?.contains(.fileURL) == true {
            let options: [NSPasteboard.ReadingOptionKey: Any] = [
                .urlReadingFileURLsOnly: true, .urlReadingContentsConformToTypes: [UTType.image.identifier]
            ]
            guard let url = (pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL])?.first,
                  url.isFileURL else { return nil }
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let cg = orientedCGImage(from: source, maxSide: maxSide) { return cg }
            guard maxSide == nil else { return nil }
            image = NSImage(contentsOf: url)
        } else {
            guard maxSide == nil else { return nil }
            image = NSImage(pasteboard: pasteboard)
        }
        return image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    /// 按 EXIF 方向解码文件图片，避免竖拍照片贴到屏幕后倒转。
    private static func orientedCGImage(from source: CGImageSource, maxSide: Int? = nil) -> CGImage? {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (props?[kCGImagePropertyOrientation] as? UInt32) ?? 1
        let width = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let height = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        if orientation == 1, maxSide == nil { return CGImageSourceCreateImageAtIndex(source, 0, nil) }
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        if let maxSide {
            guard width > 0, height > 0 else { return nil }
            options[kCGImageSourceThumbnailMaxPixelSize] = min(maxSide, max(width, height))
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        if max(width, height) > 0 {
            options[kCGImageSourceThumbnailMaxPixelSize] = max(width, height)
        }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    enum Transform {
        case rotate90CW, flipHorizontal, flipVertical
    }

    /// 顺时针旋转 90° 或水平/垂直翻转贴图，返回新的 PNG 与 CGImage。
    func transformed(_ op: Transform) -> PinPicture? {
        let oldW = cgImage.width
        let oldH = cgImage.height
        let newW = op == .rotate90CW ? oldH : oldW
        let newH = op == .rotate90CW ? oldW : oldH
        let fallbackSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let colorSpace = cgImage.colorSpace.flatMap { space -> CGColorSpace? in
            guard space.model == .rgb, space.supportsOutput, !CGColorSpaceUsesExtendedRange(space) else { return nil }
            return space
        } ?? fallbackSpace
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: nil, width: newW, height: newH, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: colorSpace, bitmapInfo: bitmapInfo)
            ?? CGContext(data: nil, width: newW, height: newH, bitsPerComponent: 8, bytesPerRow: 0,
                         space: fallbackSpace, bitmapInfo: bitmapInfo) else { return nil }
        switch op {
        case .rotate90CW:
            ctx.translateBy(x: 0, y: CGFloat(oldW))
            ctx.rotate(by: -.pi / 2)
        case .flipHorizontal:
            ctx.translateBy(x: CGFloat(oldW), y: 0)
            ctx.scaleBy(x: -1, y: 1)
        case .flipVertical:
            ctx.translateBy(x: 0, y: CGFloat(oldH))
            ctx.scaleBy(x: 1, y: -1)
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: oldW, height: oldH))
        guard let output = ctx.makeImage() else { return nil }
        return PinPicture(cgImage: output)
    }
}

enum PinGeometry {
    /// 以当前鼠标下的图像位置为中心，放大时这一像素留在原处。
    static func scaled(_ frame: CGRect, to size: CGSize, around anchor: CGPoint) -> CGRect {
        let x = anchor.x - (anchor.x - frame.minX) * size.width / frame.width
        let y = anchor.y - (anchor.y - frame.minY) * size.height / frame.height
        return CGRect(origin: CGPoint(x: x.rounded(), y: y.rounded()), size: size)
    }

    static func fit(_ size: CGSize, near mouse: CGPoint, on visible: CGRect) -> CGRect {
        let factor = min(1, visible.width / size.width, visible.height / size.height)
        let width = max(1, (size.width * factor).rounded()), height = max(1, (size.height * factor).rounded())
        return CGRect(x: max(visible.minX, min(mouse.x + 12, visible.maxX - width)),
                      y: max(visible.minY, min(mouse.y - height - 12, visible.maxY - height)),
                      width: width, height: height)
    }
}

@MainActor
final class ScreenPins: NSObject, NSWindowDelegate {
    static let shared = ScreenPins()
    private static let groupsKey = "screenPinGroups"
    private let defaults: UserDefaults
    private(set) var groups: CapturePinGroups

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        groups = defaults.data(forKey: Self.groupsKey).flatMap {
            try? JSONDecoder().decode(CapturePinGroups.self, from: $0)
        } ?? CapturePinGroups()
        super.init()
    }

    func selectGroup(_ id: UUID?) {
        groups.select(id)
        applyGroups()
    }

    func cycleGroup() {
        guard !groups.custom.isEmpty else { return }
        let focused = windows.first { $0.isKeyWindow }
        groups.cycle()
        applyGroups()
        if focused != nil, let next = windows.last(where: { $0.isVisible && !$0.clickThrough }) {
            next.makeKeyAndOrderFront(nil)
        }
    }

    func saveGroup(_ name: String, replacing id: UUID? = nil) -> UUID? {
        guard let saved = groups.save(name: name, replacing: id) else { return nil }
        applyGroups()
        return saved
    }

    func deleteGroup(_ id: UUID) {
        groups.remove(id)
        for panel in windows where panel.groupID == id { panel.groupID = CapturePinGroups.base }
        applyGroups()
    }

    func move(_ panel: ScreenPinPanel, to id: UUID) {
        guard windows.contains(panel), groups.groups.contains(where: { $0.id == id }) else { return }
        panel.groupID = id
        applyGroups()
    }

    private func applyGroups() {
        if let data = try? JSONEncoder().encode(groups) { defaults.set(data, forKey: Self.groupsKey) }
        for panel in windows {
            if groups.isVisible(panel.groupID) {
                if !panel.isVisible {
                    panel.orderFrontRegardless()
                    trackFrame(panel)
                }
            } else if panel.isVisible {
                untrack(panel)
                panel.orderOut(nil)
            }
        }
    }

    private(set) var windows: [ScreenPinPanel] = []
    // 支持 Ctrl+滚轮调透明度时，让鼠标引擎放过发往贴图的滚轮（由主线程维护，避免事件线程调 AppKit）。
    nonisolated static let frames = Locked([Int: CGRect]())
    nonisolated static let hovered = Locked<Set<Int>>([])

    @discardableResult
    func show(_ picture: PinPicture, at selection: CGRect? = nil, pasteboard: NSPasteboard = .general) -> ScreenPinPanel? {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return nil }
        let frame: CGRect
        let natural: CGSize
        if let selection {
            natural = selection.size
            frame = selection
        } else {
            let scale = screen.backingScaleFactor
            natural = CGSize(width: max(1, picture.pixels.width / scale), height: max(1, picture.pixels.height / scale))
            frame = PinGeometry.fit(natural, near: mouse, on: screen.visibleFrame)
        }
        let panel = ScreenPinPanel(picture: picture, frame: frame, natural: natural, pasteboard: pasteboard)
        panel.delegate = self
        panel.groupID = groups.target
        windows.append(panel)
        panel.orderFrontRegardless()
        trackFrame(panel)
        return panel
    }

    func showClipboard() {
        guard let picture = PinPicture.read(.general) else {
            let alert = NSAlert()
            alert.messageText = L("剪贴板里没有可贴出的图片")
            alert.informativeText = L("请先复制图片或访达里的图片文件，或在截图选区里点“贴到屏幕”。")
            NSApp.activate()
            alert.runModal()
            return
        }
        show(picture)
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? ScreenPinPanel else { return }
        untrack(panel)
        windows.removeAll { $0 === panel }
    }

    private func untrack(_ panel: ScreenPinPanel) {
        let number = panel.windowNumber
        Self.frames.update { $0.removeValue(forKey: number) }
        Self.hovered.update { $0.remove(number) }
    }

    private func trackFrame(_ panel: ScreenPinPanel) {
        guard panel.isVisible, groups.isVisible(panel.groupID), windows.contains(where: { $0 === panel }) else { return }
        let number = panel.windowNumber
        Self.frames.update { $0[number] = panel.frame }
        let underMouse = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == number
        Self.hovered.update {
            if underMouse { $0.insert(number) } else { $0.remove(number) }
        }
    }
    func windowDidMove(_ notification: Notification) {
        if let panel = notification.object as? ScreenPinPanel { trackFrame(panel) }
    }
    func windowDidResize(_ notification: Notification) { windowDidMove(notification) }

    var hasClickThroughWindows: Bool {
        windows.contains(where: \.clickThrough)
    }

    func disableAllClickThrough() {
        for panel in windows where panel.clickThrough {
            panel.setClickThrough(false)
        }
    }

    func closeAll() { windows.forEach { $0.close() } }
}

@MainActor
final class ScreenPinPanel: NSPanel {
    fileprivate(set) var groupID = CapturePinGroups.base
    private(set) var picture: PinPicture
    private(set) var naturalSize: CGSize
    let initialZoom: CGFloat
    private let pasteboard: NSPasteboard
    private var savePanel: NSSavePanel?
    private var editorWindow: NSPanel?
    private var editorCloseObserver: NSObjectProtocol?
    private var ocrCancelled: Locked<Bool>?
    private(set) var recognizedText: String?
    var recognizedLink: URL? { recognizedText.flatMap(CaptureLink.parse) }

    func useRecognizedText(_ text: String?) {
        if let text, !text.isEmpty { recognizedText = text }
    }
    private let surface: PinSurface
    private(set) var zoom: CGFloat
    private(set) var clickThrough = false

    /// 限制贴图窗口最大后备存储尺寸，防止大图或长截图放大后超过 GPU 纹理上限或暴涨内存。
    static let maxBackingDimension: CGFloat = 8192
    static let maxBackingPixels: CGFloat = 32_000_000

    init(picture: PinPicture, frame: CGRect, natural: CGSize, pasteboard: NSPasteboard) {
        self.picture = picture
        naturalSize = natural
        let startZoom = natural.width > 0 ? frame.width / natural.width : 1
        initialZoom = startZoom
        zoom = startZoom
        self.pasteboard = pasteboard
        let isTiled = max(picture.cgImage.width, picture.cgImage.height) > Int(Self.maxBackingDimension)
        self.surface = PinSurface(isTiled: isTiled)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        title = L("屏幕贴图")
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        contentView = surface
        surface.setPicture(picture.cgImage)
        setFrame(frame, display: false)
        surface.setAccessibilityLabel(title)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func scale(to requested: CGFloat, around point: CGPoint) {
        // 很长的剪贴板图片初始缩放可能低于 10%，始终允许缩回初始贴合大小。
        let minimum = min(initialZoom, 0.1)
        let scaleFactor = max(1, screen?.backingScaleFactor ?? backingScaleFactor)
        let maxSide = max(naturalSize.width, naturalSize.height)
        let dimCap = maxSide > 0 ? (Self.maxBackingDimension / scaleFactor) / maxSide : 8
        let area = naturalSize.width * naturalSize.height
        let areaCap = area > 0 ? sqrt((Self.maxBackingPixels / (scaleFactor * scaleFactor)) / area) : 8
        let maximum = max(initialZoom, min(8, min(dimCap, areaCap)))
        let value = min(maximum, max(minimum, requested))
        let size = CGSize(width: max(1, (naturalSize.width * value).rounded()), height: max(1, (naturalSize.height * value).rounded()))
        zoom = value
        setFrame(PinGeometry.scaled(frame, to: size, around: point), display: true)
        surface.showPercent(Int((zoom * 100).rounded()), opacity: false)
    }

    func adjustOpacity(_ delta: CGFloat) {
        alphaValue = min(1, max(0.2, alphaValue + delta))
        surface.showPercent(Int((alphaValue * 100).rounded()), opacity: true)
    }

    func copyPicture() {
        if picture.encoded.write(to: pasteboard) != nil {
            surface.showMessage(L("已复制图片"))
        } else {
            NSSound.beep()
        }
    }

    func replacePicture(_ updated: PinPicture, swapDimensions: Bool = false) {
        ocrCancelled?.set(true)
        ocrCancelled = nil
        recognizedText = nil
        picture = updated
        if swapDimensions {
            naturalSize = CGSize(width: naturalSize.height, height: naturalSize.width)
        }
        surface.setPicture(updated.cgImage)
        let center = CGPoint(x: frame.midX, y: frame.midY)
        scale(to: zoom, around: center)
        if isVisible { ScreenPins.frames.update { $0[windowNumber] = frame } }
    }

    func transformPicture(_ op: PinPicture.Transform) {
        guard let updated = picture.transformed(op) else { return }
        replacePicture(updated, swapDimensions: op == .rotate90CW)
        let msg: String
        switch op {
        case .rotate90CW: msg = L("已旋转 90°")
        case .flipHorizontal: msg = L("已水平翻转")
        case .flipVertical: msg = L("已垂直翻转")
        }
        surface.showMessage(msg)
    }

    func setClickThrough(_ enabled: Bool) {
        guard clickThrough != enabled else { return }
        clickThrough = enabled
        ignoresMouseEvents = enabled
        if enabled {
            ScreenPins.hovered.update { $0.remove(windowNumber) }
            if alphaValue > 0.72 { alphaValue = 0.72 }
            surface.showMessage(L("鼠标穿透 · 菜单栏恢复"), duration: 1.8)
        } else {
            if alphaValue < 0.99 { alphaValue = 1 }
            surface.showMessage(L("已恢复贴图交互"), duration: 1.2)
        }
    }

    func showDocument(table: Bool) {
        CaptureTextPanel.show(picture.cgImage, table: table, board: pasteboard)
    }

    func recognizeText() {
        guard ocrCancelled == nil else { return }
        if let recognizedText { copyRecognizedText(recognizedText); return }
        let count = pasteboard.changeCount
        let cancelled = Locked(false)
        ocrCancelled = cancelled
        let cg = picture.cgImage
        surface.showMessage(L("正在识别文字…"), duration: 10)
        Task {
            let text = await Task.detached(priority: .userInitiated) {
                ContentExtractor.recognizeTextInSubprocess(in: cg, isCancelled: { cancelled.get() })
            }.value
            guard !cancelled.get() else { return }
            self.ocrCancelled = nil
            guard !text.isEmpty else {
                self.surface.showMessage(L("选区里没有识别到文字"), duration: 1.4)
                return
            }
            self.recognizedText = text
            guard count == self.pasteboard.changeCount else {
                self.surface.showMessage(L("剪贴板已更改，请重新取字"))
                return
            }
            self.copyRecognizedText(text)
        }
    }

    private func copyRecognizedText(_ text: String) {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        pasteboard.clearContents()
        if pasteboard.writeObjects([item]) {
            surface.showMessage(L("已复制识别的文字"), duration: 1.4)
        } else {
            NSSound.beep()
        }
    }

    func editAnnotations() {
        if let editorWindow {
            editorWindow.makeKeyAndOrderFront(nil)
            return
        }
        let photo = CaptureImage(image: picture.cgImage, size: naturalSize)
        let visible = (screen ?? NSScreen.main)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1200, height: 800)
        let width = min(visible.width - 80, max(540, min(naturalSize.width + 40, visible.width * 0.8)))
        let height = min(visible.height - 80, max(360, min(naturalSize.height + 140, visible.height * 0.8)))
        let origin = CGPoint(
            x: min(max(visible.minX + 20, frame.midX - width / 2), visible.maxX - width - 20),
            y: min(max(visible.minY + 20, frame.midY - height / 2), visible.maxY - height - 20)
        )
        let editorRect = CGRect(origin: origin, size: CGSize(width: width, height: height)).integral
        let panel = NSPanel(contentRect: editorRect, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = L("编辑贴图标注")
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.minSize = CGSize(width: 440, height: 300)
        let editor = LongCaptureEditor(
            photo: photo,
            annotations: CaptureAnnotations(),
            frame: CGRect(origin: .zero, size: editorRect.size),
            position: 0,
            onDone: { [weak self, weak panel] annotations in
                guard let self else { return }
                if !annotations.marks.isEmpty,
                   let rendered = photo.render(photo.bounds, marks: annotations.marks) {
                    let updated = PinPicture(cgImage: rendered)
                    self.replacePicture(updated)
                    self.surface.showMessage(L("已更新贴图标注"))
                }
                panel?.close()
                self.editorWindow = nil
            },
            onBack: { [weak self, weak panel] in
                panel?.close()
                self?.editorWindow = nil
            }
        )
        panel.contentView = editor
        editorWindow = panel
        if let observer = editorCloseObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        editorCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: panel,
            queue: .main
        ) { [weak self, weak panel] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.editorWindow === panel { self.editorWindow = nil }
                if let observer = self.editorCloseObserver {
                    NotificationCenter.default.removeObserver(observer)
                    self.editorCloseObserver = nil
                }
            }
        }
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(editor.canvas)
    }

    func savePicture() {
        if let savePanel { savePanel.makeKeyAndOrderFront(nil); return }
        let panel = NSSavePanel()
        panel.level = .modalPanel
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        let cfg = ConfigStore.shared.config.capture
        let dirPath = cfg.saveDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !dirPath.isEmpty {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: dirPath, isDirectory: &isDir), isDir.boolValue {
                panel.directoryURL = URL(fileURLWithPath: dirPath, isDirectory: true)
            }
        }
        let stem = CaptureFileNameTemplate.formatStem(
            cfg.filenameTemplate,
            pixelSize: picture.pixels,
            fallbackDefault: L("屏幕贴图 {yyyy}-{MM}-{dd} {HH}.{mm}.{ss}")
        )
        panel.nameFieldStringValue = "\(stem).png"
        savePanel = panel
        let previous = NSWorkspace.shared.frontmostApplication
        NSApp.activate()
        panel.begin { [weak self] result in
            guard let self else { return }
            savePanel = nil
            let encoded = picture.encoded
            if result == .OK, let url = panel.url {
                Task {
                    let error: Error? = await Task.detached(priority: .userInitiated) {
                        do {
                            guard let data = encoded.data() else { throw CocoaError(.fileWriteUnknown) }
                            try data.write(to: url, options: .atomic)
                            return nil
                        }
                        catch { return error }
                    }.value
                    if let error {
                        NSAlert(error: error).runModal()
                    }
                    if NSApp.isActive, let previous, previous != .current { previous.activate(options: []) }
                }
                return
            }
            if NSApp.isActive, let previous, previous != .current { previous.activate(options: []) }
        }
    }

    override func close() {
        ocrCancelled?.set(true)
        ocrCancelled = nil
        if let observer = editorCloseObserver {
            NotificationCenter.default.removeObserver(observer)
            editorCloseObserver = nil
        }
        editorWindow?.close()
        editorWindow = nil
        savePanel?.cancel(nil)
        super.close()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handle(event) || super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) {
        if !handle(event) { super.keyDown(with: event) }
    }
    private func handle(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let center = CGPoint(x: frame.midX, y: frame.midY)
        switch (event.keyCode, mods) {
        case (KeyCode.escape, []): close()
        case (KeyCode.c, .control), (KeyCode.c, .command): copyPicture()
        case (KeyCode.c, .shift), (KeyCode.o, []): recognizeText()
        case (KeyCode.o, .command): showDocument(table: false)
        case (KeyCode.t, .command): showDocument(table: true)
        case (KeyCode.g, []): (delegate as? ScreenPins)?.cycleGroup()
        case (KeyCode.e, []): editAnnotations()
        case (KeyCode.r, []): transformPicture(.rotate90CW)
        case (KeyCode.h, []): transformPicture(.flipHorizontal)
        case (KeyCode.v, []): transformPicture(.flipVertical)
        case (KeyCode.t, []): setClickThrough(true)
        case (KeyCode.s, .control), (KeyCode.s, .command): savePicture()
        case (KeyCode.equal, []), (KeyCode.equal, .shift): scale(to: zoom * 1.1, around: center)
        case (KeyCode.minus, []): scale(to: zoom / 1.1, around: center)
        case (KeyCode.zero, []): scale(to: 1, around: center)
        default: return false
        }
        return true
    }
}

@MainActor
private final class PinCloseButton: CaptureHoverButton {
    override func draw(_ dirtyRect: NSRect) {
        let fill = hovered || isHighlighted ? NSColor.systemRed.shadow(withLevel: isHighlighted ? 0.35 : 0.14) : nil
        (fill ?? NSColor.black.withAlphaComponent(0.76)).setFill()
        let face = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
        face.fill()
        NSColor.white.withAlphaComponent(0.28).setStroke()
        face.lineWidth = 1
        face.stroke()
        super.draw(dirtyRect)
    }
}

@MainActor
private final class PinSurface: NSView {
    private var panel: ScreenPinPanel? { window as? ScreenPinPanel }
    private let imageLayer = CALayer()
    private var tiledImage: CGImage?
    private let badge = NSTextField(labelWithString: "")
    private let dismiss = PinCloseButton()
    private var pointerInside = false
    private let isTiled: Bool
    private var lastTiledBoundsSize: CGSize = .zero
    private var hoverArea: NSTrackingArea?
    private var hideBadge: DispatchWorkItem?
    private var resizeAnchor: CGPoint?
    private var startDistance: CGFloat = 1
    private var startZoom: CGFloat = 1

    /// 普通尺寸贴图完全通过子图层 imageLayer.contents 渲染，启用 wantsUpdateLayer 避免 AppKit 为根视图再分配一份冗余透明位图。
    override var wantsUpdateLayer: Bool { !isTiled }

    init(isTiled: Bool = false) {
        self.isTiled = isTiled
        super.init(frame: .zero)
        wantsLayer = true
        imageLayer.contentsGravity = .resize
        imageLayer.zPosition = -1
        imageLayer.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]
        layer?.addSublayer(imageLayer)
        badge.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        badge.textColor = .white
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 5
        badge.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.8).cgColor
        badge.isHidden = true
        addSubview(badge)
        // 图像本身可深可浅，关闭按钮的对比度要独立于系统主题。
        dismiss.isBordered = false
        dismiss.contentTintColor = .white
        dismiss.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: L("关闭贴图"))
        dismiss.imagePosition = .imageOnly
        dismiss.toolTip = L("关闭贴图")
        dismiss.setAccessibilityLabel(L("关闭贴图"))
        dismiss.target = self
        dismiss.action = #selector(closePin)
        dismiss.isHidden = true
        addSubview(dismiss)
        toolTip = L("拖动贴图；滚轮缩放，Ctrl 加滚轮调透明度。右键查看更多操作。")
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setPicture(_ cgImage: CGImage) {
        // 超过单张 GPU 纹理安全边长（例如 30,000px 长截图）时不直接塞进 CALayer.contents，改按脏区裁剪绘制。
        if max(cgImage.width, cgImage.height) > Int(ScreenPinPanel.maxBackingDimension) {
            tiledImage = cgImage
            imageLayer.contents = nil
            needsDisplay = true
        } else {
            tiledImage = nil
            imageLayer.contents = cgImage
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let cgImage = tiledImage, !bounds.isEmpty, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let area = dirtyRect.intersection(bounds)
        guard !area.isEmpty else { return }
        let sx = CGFloat(cgImage.width) / bounds.width
        let sy = CGFloat(cgImage.height) / bounds.height
        let left = floor(area.minX * sx)
        let right = ceil(area.maxX * sx)
        let top = floor((bounds.height - area.maxY) * sy)
        let bottom = ceil((bounds.height - area.minY) * sy)
        let pixels = CGRect(x: left, y: top, width: right - left, height: bottom - top)
            .intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        guard !pixels.isEmpty, let tile = cgImage.cropping(to: pixels) else { return }
        let target = CGRect(x: pixels.minX / sx, y: bounds.height - pixels.maxY / sy,
                            width: pixels.width / sx, height: pixels.height / sy)
        ctx.interpolationQuality = .high
        ctx.draw(tile, in: target)
    }

    func showPercent(_ value: Int, opacity: Bool) {
        showMessage(opacity ? L("透明度 %ld%%", value) : String(value) + "%", duration: 0.8)
    }

    func showMessage(_ text: String, duration: TimeInterval = 1.0) {
        badge.stringValue = text
        badge.isHidden = false
        needsLayout = true
        hideBadge?.cancel()
        let hide = DispatchWorkItem { [weak self] in self?.badge.isHidden = true }
        hideBadge = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: hide)
    }

    @objc private func closePin() { panel?.close() }

    override func layout() {
        super.layout()
        imageLayer.frame = bounds
        if tiledImage != nil, bounds.size != lastTiledBoundsSize {
            lastTiledBoundsSize = bounds.size
            needsDisplay = true
        }
        dismiss.frame = CGRect(x: max(0, bounds.maxX - 34), y: max(0, bounds.maxY - 34), width: 24, height: 24)
        dismiss.isHidden = !pointerInside || bounds.width < 70 || bounds.height < 52
        if !badge.isHidden {
            let size = badge.intrinsicContentSize
            let width = min(max(0, bounds.width - 12), size.width + 10)
            let height = min(max(0, bounds.height - 6), size.height + 2)
            let below = !dismiss.isHidden && width + 12 > dismiss.frame.minX
            badge.frame = CGRect(x: 6, y: below ? 4 : max(0, bounds.maxY - height - 8), width: width, height: height)
        }
    }

    override func updateTrackingAreas() {
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
        super.updateTrackingAreas()
    }
    override func mouseEntered(with event: NSEvent) {
        pointerInside = true
        if let panel, panel.isVisible { ScreenPins.hovered.update { $0.insert(panel.windowNumber) } }
        needsLayout = true
    }
    override func mouseExited(with event: NSEvent) {
        pointerInside = false
        if let number = panel?.windowNumber { ScreenPins.hovered.update { $0.remove(number) } }
        needsLayout = true
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, let number = panel?.windowNumber {
            ScreenPins.hovered.update { $0.remove(number) }
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === badge ? self : hit
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let panel else { return }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(self)
        let mouse = panel.convertPoint(toScreen: event.locationInWindow)
        if event.clickCount == 2 {
            resizeAnchor = nil
            panel.scale(to: 1, around: mouse)
            return
        }
        let p = convert(event.locationInWindow, from: nil)
        let grip = min(8, min(bounds.width, bounds.height) / 4)
        let left = p.x < grip, bottom = p.y < grip
        if (left || p.x > bounds.width - grip) && (bottom || p.y > bounds.height - grip) {
            let anchor = CGPoint(x: left ? panel.frame.maxX : panel.frame.minX, y: bottom ? panel.frame.maxY : panel.frame.minY)
            resizeAnchor = anchor
            startZoom = panel.zoom
            startDistance = max(1, hypot(mouse.x - anchor.x, mouse.y - anchor.y))
        } else {
            resizeAnchor = nil
            panel.performDrag(with: event)
        }
    }
    override func mouseDragged(with event: NSEvent) {
        guard let panel, let anchor = resizeAnchor else { return }
        let p = panel.convertPoint(toScreen: event.locationInWindow)
        panel.scale(to: startZoom * hypot(p.x - anchor.x, p.y - anchor.y) / startDistance, around: anchor)
    }
    override func mouseUp(with event: NSEvent) { resizeAnchor = nil }

    override func scrollWheel(with event: NSEvent) {
        guard let panel, event.scrollingDeltaY != 0, event.momentumPhase.isEmpty else { return }
        var steps = event.scrollingDeltaY
        if event.isDirectionInvertedFromDevice { steps = -steps }
        steps = event.hasPreciseScrollingDeltas ? min(2, max(-2, steps / 14)) : (steps > 0 ? 1 : -1)
        if event.modifierFlags.contains(.control) { panel.adjustOpacity(steps * 0.05) }
        else { panel.scale(to: panel.zoom * pow(1.1, steps), around: panel.convertPoint(toScreen: event.locationInWindow)) }
    }
    override func magnify(with event: NSEvent) {
        guard let panel else { return }
        panel.scale(to: panel.zoom * (1 + event.magnification), around: panel.convertPoint(toScreen: event.locationInWindow))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let panel else { return nil }
        let menu = NSMenu()
        menu.addItem(ActionMenuItem(L("复制图片"), symbol: "doc.on.doc") { panel.copyPicture() })
        menu.addItem(ActionMenuItem(L("识别文字"), symbol: "doc.text.viewfinder") { panel.recognizeText() })
        menu.addItem(ActionMenuItem(L("查看识别结果…"), symbol: "text.viewfinder") { panel.showDocument(table: false) })
        menu.addItem(ActionMenuItem(L("识别表格…"), symbol: "tablecells") { panel.showDocument(table: true) })
        if let url = panel.recognizedLink {
            let entry = ActionMenuItem(L("打开网址"), symbol: "safari") { NSWorkspace.shared.open(url) }
            entry.toolTip = url.absoluteString
            menu.addItem(entry)
        }
        menu.addItem(ActionMenuItem(L("编辑标注…"), symbol: "pencil.tip.crop.circle") { panel.editAnnotations() })
        menu.addItem(ActionMenuItem(L("保存 PNG…"), symbol: "square.and.arrow.down") { panel.savePicture() })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(L("顺时针旋转 90°"), symbol: "rotate.right") { panel.transformPicture(.rotate90CW) })
        menu.addItem(ActionMenuItem(L("水平翻转"), symbol: "arrow.left.and.right.righttriangle.left.righttriangle.right") { panel.transformPicture(.flipHorizontal) })
        menu.addItem(ActionMenuItem(L("垂直翻转"), symbol: "arrow.up.and.down.righttriangle.up.righttriangle.down") { panel.transformPicture(.flipVertical) })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(L("鼠标穿透（T）"), symbol: "hand.tap") { panel.setClickThrough(true) })
        menu.addItem(ActionMenuItem(L("恢复原始大小")) { panel.scale(to: 1, around: CGPoint(x: panel.frame.midX, y: panel.frame.midY)) })
        menu.addItem(ActionMenuItem(L("恢复不透明")) { panel.adjustOpacity(1) })
        menu.addItem(.separator())
        if let owner = panel.delegate as? ScreenPins { menu.addItem(owner.groupMenu(for: panel)) }
        menu.addItem(ActionMenuItem(L("关闭贴图"), symbol: "xmark") { panel.close() })
        return menu
    }
}
