// SPDX-License-Identifier: MIT

import AppKit

/// 菜单栏图标折叠收纳（类似 Windows 任务栏托盘折叠）。
/// 启用后在菜单栏放置折叠按钮与分隔线；按住 ⌘ 将需要收纳的图标拖到分隔线左侧即可一键隐藏或展开。
/// 仅使用公开 `NSStatusBar` 接口，不请求屏幕录制或辅助功能权限。
@MainActor
final class MenuBarHider: NSObject, ObservableObject {
    static let shared = MenuBarHider()

    static let expandedSeparatorLength: CGFloat = 14
    static let toggleLength: CGFloat = 20
    static let legacyCollapseLength: CGFloat = 10_000

    private static let toggleAutosaveName = "MacShun.MenuBarHider.Toggle"
    private static let separatorAutosaveName = "MacShun.MenuBarHider.Separator"
    private static let spacerAutosaveName = "MacShun.MenuBarHider.Spacer"

    @Published private(set) var isCollapsed = false
    @Published private(set) var orderReversed = false

    var onOpenSettings: ((SettingsTab) -> Void)?

    private var config = MenuBarConfig()
    private var installed = false
    private var toggleItem: NSStatusItem?
    private var separatorItem: NSStatusItem?
    private var spacerItem: NSStatusItem?
    private var autoHideTimer: Timer?
    private var screenObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var transitionGeneration = 0

    override init() {
        super.init()
    }

    // MARK: - 纯几何判定（供单元测试直接覆盖）

    /// 仅当分隔线与折叠按钮在同一屏幕菜单栏且分隔线位于左侧时才允许折叠，防止折叠按钮被自己顶出屏幕。
    static func canCollapse(separatorFrame: NSRect?, toggleFrame: NSRect?) -> Bool {
        guard let sep = separatorFrame, let toggle = toggleFrame,
              sep.width > 0, toggle.width > 0 else {
            return false
        }
        guard abs(sep.minY - toggle.minY) <= 10 else { return false }
        return sep.minX < toggle.minX
    }

    /// 计算单段分隔线折叠宽度。
    /// macOS 26+ 会忽略渲染宽度超过半屏宽度的单个 NSStatusItem（实测渲染宽约 `length + 16`），因此钳位在最小屏幕半宽以内。
    static func collapseLength(screenWidths: [CGFloat], isTahoeOrNewer: Bool) -> CGFloat {
        guard isTahoeOrNewer else { return legacyCollapseLength }
        let minWidth = screenWidths.filter { $0.isFinite && $0 > 0 }.min() ?? 1440
        return max(200, floor(minWidth / 2) - 20)
    }

    /// 验证辅助补位项仍紧贴分隔线左侧，防止用户拖动分隔线后误遮挡位于可见区的其他图标。
    static func isSpacerAdjacent(spacerFrame: NSRect?, separatorFrame: NSRect?) -> Bool {
        guard let spacer = spacerFrame, let sep = separatorFrame,
              spacer.width > 0, sep.width > 0 else {
            return false
        }
        guard abs(spacer.minY - sep.minY) <= 10 else { return false }
        let gap = sep.minX - spacer.maxX
        return gap >= -2 && gap <= 6
    }

    private static var isTahoeOrNewer: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26
    }

    // MARK: - 生命周期与配置应用

    func apply(_ newConfig: MenuBarConfig, isInitialLaunch: Bool = false) {
        let wasEnabled = installed
        let previousDelay = config.autoHideDelay
        config = newConfig

        guard newConfig.foldIcons else {
            teardown()
            return
        }

        if !wasEnabled {
            installItems(collapseAfterSettle: isInitialLaunch)
        } else if previousDelay != newConfig.autoHideDelay {
            if !isCollapsed {
                scheduleAutoHideIfNeeded()
            }
        }
    }

    func stop() {
        config.foldIcons = false
        teardown()
    }

    func toggleCollapsed() {
        guard installed else { return }
        if isCollapsed {
            expand()
        } else {
            collapse()
        }
    }

    func collapse() {
        guard installed else { return }
        transitionGeneration += 1
        let gen = transitionGeneration
        cancelAutoHideTimer()
        spacerItem?.isVisible = false
        spacerItem?.length = 1

        guard let sep = separatorItem, let toggle = toggleItem else { return }
        guard Self.canCollapse(separatorFrame: sep.button?.window?.frame, toggleFrame: toggle.button?.window?.frame) else {
            orderReversed = true
            isCollapsed = false
            updateVisuals()
            return
        }

        orderReversed = false
        isCollapsed = true
        let length = currentCollapseLength()
        sep.button?.image = nil
        sep.button?.toolTip = nil
        sep.length = length
        updateVisuals()

        // macOS 26+ 在宽屏且右侧图标较少时，单个半屏分隔线可能尚未顶到应用菜单；
        // 若分隔线依然可见且辅助补位项紧贴其左侧，再展开第二段补齐剩余宽度。
        if Self.isTahoeOrNewer, let spacer = spacerItem {
            expandSecondarySpacerIfNeeded(generation: gen, separator: sep, spacer: spacer)
        }
    }

    private func expandSecondarySpacerIfNeeded(generation gen: Int, separator sep: NSStatusItem, spacer: NSStatusItem) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self, weak sep, weak spacer] in
            guard let self, self.transitionGeneration == gen, self.isCollapsed,
                  let sep, let spacer else { return }
            let sepStillVisible = sep.button?.window?.occlusionState.contains(.visible) == true
            guard sepStillVisible else { return }
            spacer.length = 1
            spacer.isVisible = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self, weak sep, weak spacer] in
                guard let self, self.transitionGeneration == gen, self.isCollapsed,
                      let sep, let spacer else { return }
                if Self.isSpacerAdjacent(spacerFrame: spacer.button?.window?.frame,
                                         separatorFrame: sep.button?.window?.frame) {
                    spacer.length = self.currentCollapseLength()
                } else {
                    spacer.isVisible = false
                }
            }
        }
    }

    func expand() {
        guard installed else { return }
        transitionGeneration += 1
        isCollapsed = false
        orderReversed = false
        spacerItem?.isVisible = false
        spacerItem?.length = 1
        separatorItem?.length = Self.expandedSeparatorLength
        separatorItem?.button?.image = Self.separatorImage
        separatorItem?.button?.toolTip = L("菜单栏折叠分隔线：按住 ⌘ 将要隐藏的图标拖到此线左侧")
        updateVisuals()
        scheduleAutoHideIfNeeded()
    }

    // MARK: - 内部实现

    private func installItems(collapseAfterSettle: Bool) {
        teardown()
        installed = true
        transitionGeneration += 1
        let gen = transitionGeneration

        // 创建顺序决定默认左右排布：先建 toggle（右），再建 separator（左），再建 spacer（最左）。
        let toggle = NSStatusBar.system.statusItem(withLength: Self.toggleLength)
        toggle.autosaveName = Self.toggleAutosaveName
        if let button = toggle.button {
            button.target = self
            button.action = #selector(handleToggleClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imageScaling = .scaleNone
        }
        toggleItem = toggle

        let sep = NSStatusBar.system.statusItem(withLength: Self.expandedSeparatorLength)
        sep.autosaveName = Self.separatorAutosaveName
        if let button = sep.button {
            button.image = Self.separatorImage
            button.imageScaling = .scaleNone
            button.toolTip = L("菜单栏折叠分隔线：按住 ⌘ 将要隐藏的图标拖到此线左侧")
            button.setAccessibilityLabel(L("菜单栏折叠分隔线"))
        }
        separatorItem = sep

        if Self.isTahoeOrNewer {
            let spacer = NSStatusBar.system.statusItem(withLength: 1)
            spacer.autosaveName = Self.spacerAutosaveName
            spacer.button?.title = ""
            spacerItem = spacer
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleScreenChange() }
        }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancelAutoHideTimer() }
        }

        updateVisuals()

        // 等 WindowServer 完成初始排布并记住 autosaveName 位置后，再隐藏辅助补位项，
        // 并在开机/重启自启时自动折叠。首次在设置中开启则保持展开，方便用户直接看到分隔线并拖动图标。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.transitionGeneration == gen, self.installed else { return }
            self.spacerItem?.isVisible = false
            if collapseAfterSettle {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    guard let self, self.transitionGeneration == gen, self.installed else { return }
                    self.collapse()
                }
            }
        }
    }

    private func teardown() {
        transitionGeneration += 1
        cancelAutoHideTimer()
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
            screenObserver = nil
        }
        if let observer = sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            sleepObserver = nil
        }
        if let spacer = spacerItem {
            NSStatusBar.system.removeStatusItem(spacer)
            spacerItem = nil
        }
        if let sep = separatorItem {
            NSStatusBar.system.removeStatusItem(sep)
            separatorItem = nil
        }
        if let toggle = toggleItem {
            NSStatusBar.system.removeStatusItem(toggle)
            toggleItem = nil
        }
        installed = false
        isCollapsed = false
        orderReversed = false
    }

    private func handleScreenChange() {
        guard installed, isCollapsed, let sep = separatorItem else { return }
        transitionGeneration += 1
        let gen = transitionGeneration
        let length = currentCollapseLength()
        spacerItem?.isVisible = false
        spacerItem?.length = 1
        sep.length = length
        if Self.isTahoeOrNewer, let spacer = spacerItem {
            expandSecondarySpacerIfNeeded(generation: gen, separator: sep, spacer: spacer)
        }
    }

    private func currentCollapseLength() -> CGFloat {
        Self.collapseLength(
            screenWidths: NSScreen.screens.map(\.frame.width),
            isTahoeOrNewer: Self.isTahoeOrNewer
        )
    }

    private func updateVisuals() {
        guard let button = toggleItem?.button else { return }
        let symbolName = isCollapsed ? "chevron.left" : "chevron.right"
        let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        image?.isTemplate = true
        button.image = image

        if orderReversed {
            button.toolTip = L("请按住 ⌘ 将分隔线“|”拖到折叠按钮左侧后再折叠")
            button.setAccessibilityLabel(L("菜单栏折叠按钮：需要调整分隔线位置"))
        } else if isCollapsed {
            button.toolTip = L("展开已隐藏的菜单栏图标（右键打开菜单）")
            button.setAccessibilityLabel(L("展开菜单栏图标"))
        } else {
            button.toolTip = L("折叠分隔线左侧的菜单栏图标（右键打开菜单）")
            button.setAccessibilityLabel(L("折叠菜单栏图标"))
        }
    }

    private func scheduleAutoHideIfNeeded() {
        cancelAutoHideTimer()
        let seconds = config.autoHideDelay.rawValue
        guard installed, !isCollapsed, seconds > 0 else { return }
        let timer = Timer(timeInterval: TimeInterval(seconds), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleAutoHideFired() }
        }
        timer.tolerance = min(1, TimeInterval(seconds) * 0.15)
        // 挂在 .common 模式下，菜单跟踪期间也能正常触发并由 handleAutoHideFired 礼貌顺延 2 秒，
        // 避免用户刚松开菜单的瞬间图标立刻被收起。
        RunLoop.main.add(timer, forMode: .common)
        autoHideTimer = timer
    }

    private func handleAutoHideFired() {
        autoHideTimer = nil
        guard installed, !isCollapsed, config.autoHideDelay != .off else { return }
        // 用户正在操作菜单时延后折叠，避免打断菜单点击。
        if RunLoop.main.currentMode == .eventTracking {
            let timer = Timer(timeInterval: 2, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleAutoHideFired() }
            }
            timer.tolerance = 0.5
            RunLoop.main.add(timer, forMode: .common)
            autoHideTimer = timer
            return
        }
        collapse()
    }

    private func cancelAutoHideTimer() {
        autoHideTimer?.invalidate()
        autoHideTimer = nil
    }

    @objc private func handleToggleClick(_ sender: Any?) {
        guard let event = NSApp.currentEvent else {
            toggleCollapsed()
            return
        }
        let isContextClick = event.type == .rightMouseUp
            || (event.type == .leftMouseUp && event.modifierFlags.contains(.control))
        if isContextClick {
            showContextMenu()
        } else {
            toggleCollapsed()
        }
    }

    private func showContextMenu() {
        guard let item = toggleItem else { return }
        let menu = NSMenu()
        let toggleAction = NSMenuItem(
            title: isCollapsed ? L("展开菜单栏图标") : L("折叠菜单栏图标"),
            action: #selector(menuToggleCollapsed),
            keyEquivalent: ""
        )
        toggleAction.target = self
        menu.addItem(toggleAction)
        menu.addItem(.separator())

        let appSettingsAction = NSMenuItem(
            title: L("打开 Mac顺 设置…"),
            action: #selector(menuOpenSettings),
            keyEquivalent: ""
        )
        appSettingsAction.target = self
        menu.addItem(appSettingsAction)

        let quitAction = NSMenuItem(
            title: L("退出 Mac顺"),
            action: #selector(menuQuit),
            keyEquivalent: ""
        )
        quitAction.target = self
        menu.addItem(quitAction)

        // 仅在右键时临时挂载菜单弹出，随后清空，保证左键始终零延迟直接折叠/展开。
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc private func menuToggleCollapsed() { toggleCollapsed() }
    @objc private func menuOpenSettings() { onOpenSettings?(.general) }
    @objc private func menuQuit() { NSApp.terminate(nil) }

    /// 细竖线模板图（1 × 12 pt 居中于 14 × 18 pt），展开时标示隐藏边界。
    private static let separatorImage: NSImage = {
        let size = NSSize(width: 8, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.withAlphaComponent(0.38).setFill()
            NSBezierPath(roundedRect: NSRect(x: 3.5, y: 3, width: 1, height: 12), xRadius: 0.5, yRadius: 0.5).fill()
            return true
        }
        image.isTemplate = true
        return image
    }()
}
