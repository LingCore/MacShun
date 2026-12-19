// SPDX-License-Identifier: MIT

import AppKit
import SwiftUI

/// 可缩放、可拖拽平移的独立看大图浮窗，跟随剪贴板列表切换实时更新。
@MainActor
final class ClipboardImageLightbox {
    private var panel: NSPanel?
    private var currentURL: URL?
    private var model = LightboxModel()

    var isVisible: Bool { panel?.isVisible == true }

    func show(url: URL, title: String, beside owner: NSPanel) {
        if let panel, panel.isVisible, currentURL == url {
            close()
            return
        }
        currentURL = url
        model.load(url: url, title: title)

        let screen = owner.screen ?? NSScreen.main
        let area = (screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)).insetBy(dx: 16, dy: 16)
        let frame = Self.frame(for: model.naturalSize, beside: owner.frame, in: area)

        if let panel {
            panel.appearance = owner.effectiveAppearance
            panel.setFrame(frame, display: true)
            panel.orderFront(nil)
            return
        }

        let created = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        created.isFloatingPanel = true
        created.level = NSWindow.Level(rawValue: owner.level.rawValue + 1)
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true
        created.isReleasedWhenClosed = false
        created.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        created.appearance = owner.effectiveAppearance
        let host = NSHostingView(rootView: LightboxView(model: model) { [weak self] in self?.close() })
        host.sizingOptions = []
        created.contentView = host
        created.setFrame(frame, display: false)
        owner.addChildWindow(created, ordered: .above)
        created.orderFront(nil)
        panel = created
    }

    func update(url: URL?, title: String?, beside owner: NSPanel) {
        guard isVisible else { return }
        guard let url, let title else {
            close()
            return
        }
        guard url != currentURL else { return }
        currentURL = url
        model.load(url: url, title: title)
        let screen = owner.screen ?? NSScreen.main
        let area = (screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)).insetBy(dx: 16, dy: 16)
        let frame = Self.frame(for: model.naturalSize, beside: owner.frame, in: area)
        panel?.setFrame(frame, display: true)
    }

    func close() {
        currentURL = nil
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            self.panel = nil
        }
    }

    private static func frame(for natural: CGSize, beside owner: CGRect, in area: CGRect) -> CGRect {
        let gap: CGFloat = 10
        let rightRoom = area.maxX - owner.maxX - gap
        let leftRoom = owner.minX - area.minX - gap
        let maxH = min(area.height, 760)
        let aspect = max(natural.width, 1) / max(natural.height, 1)
        let preferredW = min(max(natural.width + 24, 340), min(area.width * 0.72, 920))
        let preferredH = min(max(preferredW / aspect + 46, 260), maxH)

        if rightRoom >= 340 {
            let w = min(preferredW, rightRoom)
            let h = min(max(w / aspect + 46, 260), maxH)
            return WindowPlacement.fittedFrame(CGRect(x: owner.maxX + gap, y: owner.midY - h / 2, width: w, height: h), in: area, centered: false)
        }
        if leftRoom >= 340 {
            let w = min(preferredW, leftRoom)
            let h = min(max(w / aspect + 46, 260), maxH)
            return WindowPlacement.fittedFrame(CGRect(x: owner.minX - gap - w, y: owner.midY - h / 2, width: w, height: h), in: area, centered: false)
        }
        let w = min(preferredW, area.width)
        let h = min(preferredH, area.height)
        return CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h).integral
    }
}

@MainActor
private final class LightboxModel: ObservableObject {
    @Published var image: NSImage?
    @Published var isAnimated = false
    @Published var title = ""
    @Published var zoom: CGFloat = 1
    @Published var offset: CGSize = .zero
    var naturalSize: CGSize = CGSize(width: 480, height: 360)

    func load(url: URL, title: String) {
        self.title = title
        zoom = 1
        offset = .zero
        isAnimated = url.pathExtension.lowercased() == "gif"
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              ClipboardImage.withinPixelLimit(source) else {
            image = nil
            naturalSize = CGSize(width: 400, height: 300)
            return
        }
        if let loaded = NSImage(contentsOf: url) {
            image = loaded
            let rep = loaded.representations.first
            let w = CGFloat(rep?.pixelsWide ?? Int(loaded.size.width))
            let h = CGFloat(rep?.pixelsHigh ?? Int(loaded.size.height))
            let scale = NSScreen.main?.backingScaleFactor ?? 2
            naturalSize = CGSize(width: max(w / scale, 200), height: max(h / scale, 160))
        } else {
            image = nil
            naturalSize = CGSize(width: 400, height: 300)
        }
    }

    func toggleActualSize() {
        if abs(zoom - 1) < 0.05 {
            zoom = 2
        } else {
            zoom = 1
            offset = .zero
        }
    }
}

private struct LightboxView: View {
    @ObservedObject var model: LightboxModel
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if let image = model.image {
                    ZoomableImageSurface(image: image, isAnimated: model.isAnimated, model: model)
                } else {
                    Text(L("图片不可用")).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            Divider().opacity(0.6)
            HStack(spacing: 8) {
                Text(model.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("\(Int((model.zoom * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.chip())
                .help(L("关闭大图"))
                .accessibilityLabel(L("关闭大图"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .background(VisualEffectBackground())
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
        }
    }
}

/// 支持滚轮缩放、双击切换、拖拽平移和 GIF 动图播放的大图画布。
private struct ZoomableImageSurface: NSViewRepresentable {
    let image: NSImage
    let isAnimated: Bool
    @ObservedObject var model: LightboxModel

    func makeNSView(context: Context) -> ZoomableImageContainer {
        let view = ZoomableImageContainer()
        view.onZoomChange = { zoom in model.zoom = zoom }
        return view
    }

    func updateNSView(_ view: ZoomableImageContainer, context: Context) {
        view.configure(image: image, isAnimated: isAnimated, zoom: model.zoom)
    }
}

private final class ZoomableImageContainer: NSView {
    private let imageView = NSImageView()
    private var zoom: CGFloat = 1
    private var pan: CGPoint = .zero
    private var dragStart: CGPoint?
    private var panStart: CGPoint = .zero
    private var lastImage: NSImage?
    var onZoomChange: ((CGFloat) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.animates = true
        addSubview(imageView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(image: NSImage, isAnimated: Bool, zoom: CGFloat) {
        if lastImage !== image {
            lastImage = image
            imageView.image = image
            imageView.animates = isAnimated
            self.zoom = 1
            self.pan = .zero
        } else if abs(self.zoom - zoom) > 0.01 {
            self.zoom = zoom
            if zoom <= 1 { pan = .zero }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let base = bounds.insetBy(dx: 12, dy: 12)
        let w = base.width * zoom
        let h = base.height * zoom
        let maxPanX = max(0, (w - base.width) / 2)
        let maxPanY = max(0, (h - base.height) / 2)
        pan.x = min(max(pan.x, -maxPanX), maxPanX)
        pan.y = min(max(pan.y, -maxPanY), maxPanY)
        imageView.frame = CGRect(
            x: bounds.midX - w / 2 + pan.x,
            y: bounds.midY - h / 2 + pan.y,
            width: max(1, w),
            height: max(1, h)
        )
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY
        guard abs(delta) > 0.01 else { return }
        let step: CGFloat = event.hasPreciseScrollingDeltas ? delta * 0.008 : delta * 0.12
        let next = min(max(zoom * (1 + step), 0.5), 8.0)
        zoom = next
        if zoom <= 1 { pan = .zero }
        onZoomChange?(next)
        needsLayout = true
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            zoom = abs(zoom - 1) < 0.05 ? 2.0 : 1.0
            if zoom <= 1 { pan = .zero }
            onZoomChange?(zoom)
            needsLayout = true
            return
        }
        dragStart = convert(event.locationInWindow, from: nil)
        panStart = pan
    }

    override func mouseDragged(with event: NSEvent) {
        guard zoom > 1, let start = dragStart else { return }
        let cur = convert(event.locationInWindow, from: nil)
        pan = CGPoint(x: panStart.x + cur.x - start.x, y: panStart.y + cur.y - start.y)
        needsLayout = true
    }

    override func mouseUp(with event: NSEvent) {
        dragStart = nil
    }
}
