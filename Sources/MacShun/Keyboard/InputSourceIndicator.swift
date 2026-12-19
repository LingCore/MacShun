// SPDX-License-Identifier: MIT

import AppKit

/// 输入法切换轻量浮标的展示接口，便于单元测试校验触发与消隐时机。
@MainActor
protocol InputSourceIndicatorPresenting: AnyObject {
    func show(source: KeyboardInputSource)
    func hide()
}

/// 切换输入法时在屏幕下方短暂闪现的极简胶囊提示。
/// 使用纯 AppKit `NSVisualEffectView`（零 SwiftUI 嵌套裁切伪影），不抢焦点、鼠标穿透、尊重系统“减弱动态效果”，空闲零计时器。
@MainActor
final class InputSourceIndicator: InputSourceIndicatorPresenting {
    static let shared = InputSourceIndicator()

    private static let holdDuration: TimeInterval = 0.65
    private static let fadeOutDuration: TimeInterval = 0.22
    nonisolated private static let bottomOffset: CGFloat = 84
    nonisolated private static let screenInset: CGFloat = 16
    nonisolated static let minWidth: CGFloat = 78
    nonisolated static let maxWidth: CGFloat = 260
    nonisolated static let panelHeight: CGFloat = 34
    nonisolated private static let horizontalPadding: CGFloat = 13
    nonisolated private static let iconSize: CGFloat = 15
    nonisolated private static let iconSpacing: CGFloat = 7

    private var panel: IndicatorPanel?
    private var capsuleView: IndicatorCapsuleView?
    private var hideWorkItem: DispatchWorkItem?
    private var presentationGeneration = 0

    init() {}

    deinit {
        hideWorkItem?.cancel()
    }

    /// 纯几何计算浮标位置：位于当前活跃屏幕可用区域的底部居中（避开程序坞与屏幕边界）。
    nonisolated static func placementFrame(panelSize: NSSize, visibleFrame: CGRect) -> CGRect {
        let clampedWidth = min(max(panelSize.width, minWidth), min(maxWidth, max(minWidth, visibleFrame.width - screenInset * 2)))
        let clampedHeight = min(max(panelSize.height, panelHeight), max(panelHeight, visibleFrame.height - screenInset * 2))
        let x = visibleFrame.midX - clampedWidth / 2
        let minY = visibleFrame.minY + screenInset
        let maxY = max(minY, visibleFrame.maxY - clampedHeight - screenInset)
        let y = min(max(visibleFrame.minY + bottomOffset, minY), maxY)
        let proposed = CGRect(x: round(x), y: round(y), width: ceil(clampedWidth), height: ceil(clampedHeight))
        let safeArea = visibleFrame.insetBy(dx: screenInset, dy: screenInset)
        if safeArea.width >= proposed.width && safeArea.height >= proposed.height {
            return WindowPlacement.fittedFrame(proposed, in: safeArea, centered: false)
        }
        return proposed
    }

    /// 按输入源名称实时测量胶囊理想宽度，避免异步布局读取陈旧 `fittingSize`。
    static func preferredSize(for source: KeyboardInputSource) -> NSSize {
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let textWidth = ceil((source.name as NSString).size(withAttributes: [.font: font]).width)
        let rawWidth = horizontalPadding * 2 + iconSize + iconSpacing + textWidth + 2
        let width = min(max(rawWidth, minWidth), maxWidth)
        return NSSize(width: ceil(width), height: panelHeight)
    }

    func show(source: KeyboardInputSource) {
        presentationGeneration += 1
        let gen = presentationGeneration
        hideWorkItem?.cancel()
        hideWorkItem = nil

        let (panel, capsule) = ensurePanel()
        capsule.update(source: source)

        let preferred = Self.preferredSize(for: source)
        let screen = WindowPlacement.pointerScreen(at: NSEvent.mouseLocation) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = Self.placementFrame(panelSize: preferred, visibleFrame: visible)

        resetAlphaAnimation(on: panel, to: 1)
        panel.setFrame(frame, display: true)
        capsule.frame = NSRect(origin: .zero, size: frame.size)
        capsule.layoutSubtreeIfNeeded()
        panel.invalidateShadow()
        panel.orderFrontRegardless()

        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.fadeOut(expectedGeneration: gen)
            }
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdDuration, execute: work)
    }

    func hide() {
        presentationGeneration += 1
        hideWorkItem?.cancel()
        hideWorkItem = nil
        guard let panel else { return }
        resetAlphaAnimation(on: panel, to: 1)
        panel.orderOut(nil)
    }

    private func resetAlphaAnimation(on panel: NSPanel, to alpha: CGFloat) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            panel.animator().alphaValue = alpha
        }
        panel.alphaValue = alpha
    }

    private func fadeOut(expectedGeneration gen: Int) {
        guard presentationGeneration == gen else { return }
        hideWorkItem = nil
        guard let panel else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.orderOut(nil)
            panel.alphaValue = 1
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.fadeOutDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak panel] in
            MainActor.assumeIsolated {
                guard let self, self.presentationGeneration == gen else { return }
                panel?.orderOut(nil)
                panel?.alphaValue = 1
            }
        })
    }

    private func ensurePanel() -> (IndicatorPanel, IndicatorCapsuleView) {
        if let panel, let capsuleView {
            return (panel, capsuleView)
        }
        let p = IndicatorPanel()
        let capsule = IndicatorCapsuleView(frame: NSRect(x: 0, y: 0, width: 112, height: Self.panelHeight))
        p.contentView = capsule
        self.panel = p
        self.capsuleView = capsule
        return (p, capsule)
    }
}

private final class IndicatorPanel: NSPanel {
    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 112, height: InputSourceIndicator.panelHeight),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class IndicatorCapsuleView: NSVisualEffectView {
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .popover
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = InputSourceIndicator.panelHeight / 2
        layer?.masksToBounds = true
        layer?.borderWidth = 0.75

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.cell?.truncatesLastVisibleLine = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [iconView, label])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 7
        addSubview(stack)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -13),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refreshAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }

    func update(source: KeyboardInputSource) {
        let isASCII = source.isKeyboardLayout && source.isASCIICapable
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: isASCII ? "keyboard" : "globe", accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
        iconView.contentTintColor = isASCII ? .secondaryLabelColor : .controlAccentColor
        label.stringValue = source.name
        refreshAppearanceColors()
    }

    private func refreshAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor
        }
    }
}
