// SPDX-License-Identifier: MIT

import AppKit
import Combine

/// 复用列表行上已有的右键菜单视图。只在按住 ⌥ 时观察滚动、计算可见行和绘制数字。
@MainActor
final class FileSearchQuickOpen {
    struct Row: Equatable {
        let position: Int
        let path: String
    }

    private static let keys = [
        KeyCode.one, KeyCode.two, KeyCode.three, KeyCode.four, KeyCode.five,
        KeyCode.six, KeyCode.seven, KeyCode.eight, KeyCode.nine,
    ]
    private weak var host: NSView?
    private weak var model: FileSearchModel?
    private var observers = Set<AnyCancellable>()
    private var badges: [NumberBadge] = []
    private var scheduled = false
    private(set) var targets: [Row] = []

    func show(in view: NSView, model: FileSearchModel) {
        guard model.canNumberFiles else { hide(); return }
        if host === view, self.model === model { refresh(); return }
        hide()
        host = view
        self.model = model
        model.objectWillChange.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &observers)
        let center = NotificationCenter.default
        center.publisher(for: NSView.boundsDidChangeNotification)
            .sink { [weak self] event in
                guard let self, let clip = event.object as? NSClipView, clip.window === self.host?.window else { return }
                self.scheduleRefresh()
            }.store(in: &observers)
        center.publisher(for: NSWindow.didResizeNotification, object: view.window)
            .sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &observers)
        // 菜单跟踪期间可能收不到松开 ⌥ 的本地事件。
        center.publisher(for: NSMenu.didBeginTrackingNotification)
            .sink { [weak self] _ in self?.hide() }.store(in: &observers)
        refresh()
    }

    func hide() {
        observers.removeAll()
        badges.forEach { $0.removeFromSuperview() }
        badges.removeAll()
        targets.removeAll()
        host = nil
        model = nil
    }

    private func scheduleRefresh() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.scheduled = false
            self?.refresh()
        }
    }

    private func visible(in host: NSView, model: FileSearchModel) -> [(Row, NSView)] {
        var rows: [(Row, NSView)] = []
        func visit(_ view: NSView) {
            guard !view.isHidden else { return }
            if let menu = view as? ContextMenuArea.MenuView {
                guard let row = menu.quickRow, !view.bounds.isEmpty,
                      view.visibleRect.intersection(view.bounds).height + 0.5 >= view.bounds.height,
                      model.numberedResult(row) != nil else { return }
                rows.append((row, view))
                return
            }
            for child in view.subviews { visit(child) }
        }
        visit(host)
        return Array(rows.sorted { $0.0.position < $1.0.position }.prefix(Self.keys.count))
    }

    private func refresh() {
        guard let host, let model, model.canNumberFiles else { hide(); return }
        host.layoutSubtreeIfNeeded()
        let rows = visible(in: host, model: model)
        targets = rows.map(\.0)
        while badges.count > rows.count { badges.removeLast().removeFromSuperview() }
        for (index, pair) in rows.enumerated() {
            if index == badges.count { badges.append(NumberBadge(number: index + 1)) }
            let badge = badges[index], view = pair.1
            if badge.superview !== view {
                badge.removeFromSuperview()
                view.addSubview(badge)
            }
            let size = FileSearchRowStyle.iconSize(expanded: model.isExpanded) + 2
            badge.frame = NSRect(x: FileSearchRowStyle.inset - 1, y: floor(view.bounds.midY - size / 2), width: size, height: size)
        }
    }

    func handle(_ event: NSEvent, in view: NSView, model: FileSearchModel) -> Bool {
        guard event.type == .keyDown, event.modifierFlags.intersection([.command, .option, .control, .shift]) == .option,
              let index = Self.keys.firstIndex(of: event.keyCode), model.canNumberFiles else { return false }
        guard !event.isARepeat else { return true }
        let rows = visible(in: view, model: model)
        guard rows.indices.contains(index) else { return !rows.isEmpty || !targets.isEmpty }
        let target = rows[index].0
        // 按键和列表刷新可能处于同一帧，旧数字与实际行不一致时只更新提示，避免打开另一项。
        guard host === view, self.model === model, targets.indices.contains(index), targets[index] == target,
              badges.indices.contains(index), badges[index].superview === rows[index].1 else {
            show(in: view, model: model)
            return true
        }
        guard let file = model.numberedResult(target) else { return true }
        hide()
        model.selectRow(at: target.position)
        model.openSelected(clicked: file)
        return true
    }

    private final class NumberBadge: NSView {
        private let number: String

        init(number: Int) {
            self.number = String(number)
            super.init(frame: .zero)
            setAccessibilityElement(false)
        }

        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.labelColor.withAlphaComponent(1).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .semibold),
                .foregroundColor: NSColor.textBackgroundColor,
            ]
            let size = number.size(withAttributes: attributes)
            number.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attributes)
        }
    }
}
