// SPDX-License-Identifier: MIT

import AppKit
import Combine

/// 追踪本进程内正在占用输入的 NSMenu（状态栏菜单、贴图/搜索右键菜单及子菜单等）。
/// 热键截图先冻结画面保留菜单，再取消菜单跟踪并等事件循环退回默认模式，避免选区窗口被旧菜单吞掉鼠标和 Esc。
@MainActor
final class ActiveMenuTracker {
    private struct WeakMenu {
        weak var value: NSMenu?
    }

    private let notificationCenter: NotificationCenter
    private var notificationMenus: [ObjectIdentifier: WeakMenu] = [:]
    private var delegateMenus: [ObjectIdentifier: WeakMenu] = [:]
    private var waiters: [() -> Void] = []
    private var observers: [NSObjectProtocol] = []

    init(notificationCenter: NotificationCenter = .default, observeNotifications: Bool = true) {
        self.notificationCenter = notificationCenter
        guard observeNotifications else { return }
        observers.append(notificationCenter.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard let menu = note.object as? NSMenu else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.didBeginTracking(menu) }
            } else {
                DispatchQueue.main.async { self?.didBeginTracking(menu) }
            }
        })
        observers.append(notificationCenter.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard let menu = note.object as? NSMenu else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.didEndTracking(menu) }
            } else {
                DispatchQueue.main.async { self?.didEndTracking(menu) }
            }
        })
    }

    deinit {
        observers.forEach(notificationCenter.removeObserver)
    }

    func didBeginTracking(_ menu: NSMenu) {
        notificationMenus[ObjectIdentifier(menu)] = WeakMenu(value: menu)
    }

    func didEndTracking(_ menu: NSMenu) {
        let id = ObjectIdentifier(menu)
        notificationMenus.removeValue(forKey: id)
        delegateMenus.removeValue(forKey: id)
        resumeWaitersIfIdle()
    }

    func noteMenuOpened(_ menu: NSMenu) {
        delegateMenus[ObjectIdentifier(menu)] = WeakMenu(value: menu)
    }

    func noteMenuClosed(_ menu: NSMenu) {
        delegateMenus.removeValue(forKey: ObjectIdentifier(menu))
        resumeWaitersIfIdle()
    }

    var activeMenuCount: Int {
        liveMenus().count
    }

    private func pruneDeadEntries() {
        notificationMenus = notificationMenus.filter { $0.value.value != nil }
        delegateMenus = delegateMenus.filter { $0.value.value != nil }
    }

    private func liveMenus() -> [NSMenu] {
        pruneDeadEntries()
        var seen: Set<ObjectIdentifier> = []
        var result: [NSMenu] = []
        for (id, weakMenu) in notificationMenus {
            if let menu = weakMenu.value, seen.insert(id).inserted { result.append(menu) }
        }
        for (id, weakMenu) in delegateMenus {
            if let menu = weakMenu.value, seen.insert(id).inserted { result.append(menu) }
        }
        return result
    }

    private func resumeWaitersIfIdle() {
        pruneDeadEntries()
        guard notificationMenus.isEmpty, delegateMenus.isEmpty else { return }
        let pending = waiters
        waiters.removeAll()
        for resume in pending { resume() }
    }

    /// 结束当前进程内任何活跃菜单的输入跟踪，并等待主运行循环退回 `.default` 模式。
    /// 内置超时保护，防止个别系统通知缺失导致截图永久卡死。
    func releaseInputForCapture(timeout: TimeInterval = 0.5, defaultModeTimeout: TimeInterval = 0.25) async -> Bool {
        let menus = liveMenus()
        let inTrackingMode = RunLoop.main.currentMode == .eventTracking
        guard !menus.isEmpty || inTrackingMode else { return false }

        let began = ProcessInfo.processInfo.systemUptime
        Log.capture.notice("capture.menuRelease requested menus=\(menus.count, privacy: .public) trackingMode=\(inTrackingMode, privacy: .public)")

        if !menus.isEmpty {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                var resumed = false
                let finish: @MainActor () -> Void = {
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume()
                }
                waiters.append { finish() }
                for menu in menus.reversed() {
                    menu.cancelTrackingWithoutAnimation()
                }
                // 若 cancelTrackingWithoutAnimation 已同步触发结束通知，resumed 已为 true。
                if !resumed {
                    DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                        MainActor.assumeIsolated {
                            guard !resumed else { return }
                            self?.notificationMenus.removeAll()
                            self?.delegateMenus.removeAll()
                            finish()
                        }
                    }
                }
            }
        }

        if RunLoop.main.currentMode != nil {
            await waitForDefaultRunLoopMode(timeout: defaultModeTimeout)
        }

        let elapsedMs = Int((ProcessInfo.processInfo.systemUptime - began) * 1000)
        Log.capture.notice("capture.menuRelease done elapsedMs=\(elapsedMs, privacy: .public) remaining=\(self.activeMenuCount, privacy: .public)")
        return true
    }

    private func waitForDefaultRunLoopMode(timeout: TimeInterval) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var resumed = false
            let finish: @MainActor () -> Void = {
                guard !resumed else { return }
                resumed = true
                continuation.resume()
            }
            let mainLoop = CFRunLoopGetMain()
            CFRunLoopPerformBlock(mainLoop, CFRunLoopMode.defaultMode.rawValue) {
                MainActor.assumeIsolated { finish() }
            }
            CFRunLoopWakeUp(mainLoop)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                MainActor.assumeIsolated { finish() }
            }
        }
    }
}

/// 菜单栏图标和菜单。
final class StatusMenu: NSObject, NSMenuDelegate, NSViewToolTipOwner {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let configStore: ConfigStore
    private let state: AppState
    private let clipboard: ClipboardController
    private let openSettings: () -> Void
    private let openPerformance: () -> Void
    private let performance = PerformanceMonitor.shared
    private weak var dashboard: PerformanceDashboardHost?
    private let activeMenus: ActiveMenuTracker?
    private var performanceConfig = PerformanceConfig()
    private var showAppIcon = true
    private let openClipboard: () -> Void
    private let capture: (CaptureMode) -> Void
    private var subscriptions: Set<AnyCancellable> = []

    private struct LayoutKey: Equatable {
        let active: Bool
        let visual: PerformanceConfig.VisualSignature
    }

    private struct ImageKey: Equatable {
        let active: Bool
        let needsAttention: Bool
        let visual: PerformanceMenuBarImage.VisualKey?
    }

    private struct AccessibilityKey: Equatable {
        let allGood: Bool
        let values: [String]
    }

    private var lastLayoutKey: LayoutKey?
    private var lastImageKey: ImageKey?
    private var lastAllGood: Bool?
    private var lastAccessibilityKey: AccessibilityKey?
    private var toolTipTag: NSView.ToolTipTag?
    private var screenObserver: NSObjectProtocol?

    init(configStore: ConfigStore, state: AppState, clipboard: ClipboardController,
         activeMenus: ActiveMenuTracker? = nil, openSettings: @escaping () -> Void,
         openPerformance: @escaping () -> Void, openClipboard: @escaping () -> Void,
         capture: @escaping (CaptureMode) -> Void) {
        self.configStore = configStore
        self.state = state
        self.clipboard = clipboard
        self.activeMenus = activeMenus
        self.openSettings = openSettings
        self.openPerformance = openPerformance
        self.openClipboard = openClipboard
        self.capture = capture
        self.performanceConfig = configStore.config.performance
        self.showAppIcon = configStore.config.menuBar.showAppIcon
        super.init()

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        item.button?.imageScaling = .scaleNone
        item.isVisible = showAppIcon

        configStore.$config
            .map { (perf: $0.performance, showIcon: $0.menuBar.showAppIcon) }
            .removeDuplicates { $0.perf == $1.perf && $0.showIcon == $1.showIcon }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] update in
                guard let self else { return }
                let visibilityChanged = self.showAppIcon != update.showIcon
                self.performanceConfig = update.perf
                self.showAppIcon = update.showIcon
                self.item.isVisible = update.showIcon
                self.applyPerformanceMonitoring()
                if update.showIcon {
                    if visibilityChanged {
                        self.lastLayoutKey = nil
                        self.lastImageKey = nil
                    }
                    self.updateIcon()
                }
            }
            .store(in: &subscriptions)
        performance.$snapshot
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] snapshot in
                self?.dashboard?.update(snapshot)
                self?.updateIcon()
            }
            .store(in: &subscriptions)

        Publishers.Merge3(
            state.$accessibilityGranted.removeDuplicates(),
            state.$inputMonitoringGranted.removeDuplicates(),
            state.$eventTapRunning.removeDuplicates()
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in self?.updateIcon() }
        .store(in: &subscriptions)

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.lastLayoutKey = nil
            self.lastImageKey = nil
            self.updateIcon()
        }
    }

    deinit {
        if let tag = toolTipTag { item.button?.removeToolTip(tag) }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        let name = state.allGood ? L("Mac顺") : L("Mac顺：需要授权")
        let values = performanceConfig.isActive
            ? performanceConfig.metrics.map { "\($0.title)：\(performance.snapshot.text($0))" }
            : []
        return ([name] + values).joined(separator: "\n")
    }

    private func refreshToolTipRegion(on button: NSStatusBarButton) {
        if let tag = toolTipTag { button.removeToolTip(tag) }
        toolTipTag = button.addToolTip(button.bounds, owner: self, userData: nil)
    }

    private func applyPerformanceMonitoring() {
        var effective = performanceConfig
        if !showAppIcon { effective.enabled = false }
        performance.apply(effective)
    }

    private func updateIcon() {
        guard showAppIcon, let button = item.button else { return }
        let active = performanceConfig.isActive
        let needsAttention = !state.allGood
        let effectiveConfig = active ? performanceConfig : PerformanceConfig()
        let layoutKey = LayoutKey(active: active, visual: effectiveConfig.visualSignature)
        let visual = active
            ? PerformanceMenuBarImage.visualKey(
                snapshot: performance.snapshot, history: performance.history,
                configuration: performanceConfig, needsAttention: needsAttention
            )
            : nil
        let imageKey = ImageKey(active: active, needsAttention: needsAttention, visual: visual)
        let layoutChanged = layoutKey != lastLayoutKey

        if layoutChanged || imageKey != lastImageKey {
            lastImageKey = imageKey
            let image = active
                ? PerformanceMenuBarImage.make(snapshot: performance.snapshot, history: performance.history,
                                               configuration: performanceConfig, needsAttention: needsAttention)
                : BrandMark.menuBarImage(needsAttention: needsAttention)
            if layoutChanged {
                lastLayoutKey = layoutKey
                if active {
                    // 配置变化时先按系统默认边距量一次实际宽度，再锁定为固定宽度，避免后续每次刷新都触发 AutoLayout 和状态栏几何 IPC。
                    item.length = NSStatusItem.variableLength
                    button.image = image
                    let measured = button.frame.width
                    item.length = ceil(measured >= image.size.width ? measured : image.size.width + 16)
                } else {
                    item.length = NSStatusItem.squareLength
                    button.image = image
                }
                refreshToolTipRegion(on: button)
            } else {
                button.image = image
            }
        }

        if lastAllGood != state.allGood {
            lastAllGood = state.allGood
            button.setAccessibilityLabel(state.allGood ? L("Mac顺") : L("Mac顺：需要授权"))
        }
        // 悬停提示改由 NSViewToolTipOwner 按需生成，避免每 2 秒无悬停时频繁重建提示与追踪区域；
        // 无障碍读数仅在配置变更或开启旁白时同步更新。
        if layoutChanged || NSWorkspace.shared.isVoiceOverEnabled {
            let values = active ? performanceConfig.metrics.map { "\($0.title)：\(performance.snapshot.text($0))" } : []
            let accessibilityKey = AccessibilityKey(allGood: state.allGood, values: values)
            if accessibilityKey != lastAccessibilityKey {
                lastAccessibilityKey = accessibilityKey
                button.setAccessibilityValue(values.joined(separator: ", "))
            }
        }
    }

    @MainActor func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let cfg = configStore.config

        if cfg.performance.enabled {
            let host = PerformanceDashboardHost(snapshot: performance.snapshot)
            let readings = NSMenuItem()
            readings.view = host
            menu.addItem(readings)
            dashboard = host
        }
        menu.addItem(action(L("性能监控设置…"), #selector(showPerformance), symbol: "gauge.with.dots.needle.50percent"))
        menu.addItem(.separator())

        let updater = Updater.shared
        if let release = updater.available, !updater.isSkipped(release) {
            menu.addItem(action(L("更新到 Mac顺 %@…", release.version), #selector(showUpdate), symbol: "arrow.down.circle.fill"))
            menu.addItem(.separator())
        }

        if !state.allGood {
            menu.addItem(action(L("需要授权才能工作…"), #selector(showSettings), symbol: "exclamationmark.triangle.fill"))
            menu.addItem(.separator())
        } else if cfg.clipboard.enabled && state.pasteboardAccess != .allowed {
            menu.addItem(action(L("剪贴板历史需要授权…"), #selector(showSettings), symbol: "exclamationmark.triangle.fill"))
            menu.addItem(.separator())
        }

        menu.addItem(.sectionHeader(title: L("Mac顺 %@", AppVersion.display)))
        menu.addItem(toggle(L("快捷键像 Windows"), cfg.keyboard.enabled, #selector(toggleKeyboard), symbol: "keyboard"))
        menu.addItem(toggle(L("鼠标像 Windows"), cfg.mouse.enabled, #selector(toggleMouse), symbol: "computermouse"))
        menu.addItem(toggle(L("记录剪贴板历史"), cfg.clipboard.enabled, #selector(toggleClipboard), symbol: "doc.on.clipboard"))
        menu.addItem(.separator())

        let quickActions = NSMenu(title: L("快捷操作"))
        quickActions.autoenablesItems = false
        let history = action(L("打开剪贴板历史"), #selector(showClipboard), symbol: "clock.arrow.circlepath")
        history.isEnabled = cfg.clipboard.enabled
        quickActions.addItem(history)
        if cfg.clipboard.enabled {
            let paused = clipboard.isRecordingPaused
            quickActions.addItem(action(paused ? L("恢复剪贴板记录") : L("暂停剪贴板记录"),
                                        #selector(toggleClipboardPause), symbol: paused ? "play.circle" : "pause.circle"))
            if cfg.clipboard.sync.enabled {
                let syncPaused = clipboard.sync.isPaused
                let count = clipboard.sync.connectedPeers.count
                let syncTitle = syncPaused
                    ? L("恢复剪贴板共享")
                    : (count > 0 ? L("暂停剪贴板共享（已连接 %ld 台）", count) : L("暂停剪贴板共享"))
                quickActions.addItem(action(syncTitle,
                                            #selector(toggleClipboardSyncPause),
                                            symbol: syncPaused ? "play.circle" : "arrow.triangle.2.circlepath.circle"))
            }
        }
        quickActions.addItem(.separator())
        quickActions.addItem(action(CaptureMode.image.title, #selector(startCapture), symbol: "viewfinder"))
        quickActions.addItem(action(CaptureMode.text.title, #selector(readText), symbol: "text.viewfinder"))
        quickActions.addItem(action(L("贴出剪贴板图片"), #selector(pinClipboard), symbol: "macwindow.on.rectangle"))

        let quickActionsItem = NSMenuItem(title: L("快捷操作"), action: nil, keyEquivalent: "")
        quickActionsItem.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil)
        quickActionsItem.submenu = quickActions
        menu.addItem(quickActionsItem)

        if !ScreenPins.shared.windows.isEmpty || !ScreenPins.shared.groups.custom.isEmpty {
            menu.addItem(ScreenPins.shared.groupMenu())
        }
        if ScreenPins.shared.hasClickThroughWindows {
            menu.addItem(action(L("恢复贴图交互"), #selector(restorePinInteraction), symbol: "hand.raised"))
        }
        if !ScreenPins.shared.windows.isEmpty {
            menu.addItem(action(L("关闭全部贴图"), #selector(closePins), symbol: "xmark.rectangle"))
        }
        menu.addItem(action(L("设置…"), #selector(showSettings), key: ",", symbol: "gearshape"))
        menu.addItem(action(L("检查更新…"), #selector(checkForUpdates), symbol: "arrow.triangle.2.circlepath"))
        menu.addItem(.separator())
        menu.addItem(action(L("退出 Mac顺"), #selector(quit), key: "q", symbol: "power"))
    }

    @MainActor func menuWillOpen(_ menu: NSMenu) {
        activeMenus?.noteMenuOpened(menu)
        performance.setMenuVisible(true)
    }

    @MainActor func menuDidClose(_ menu: NSMenu) {
        dashboard = nil
        performance.setMenuVisible(false)
        activeMenus?.noteMenuClosed(menu)
    }

    private func toggle(_ title: String, _ on: Bool, _ selector: Selector, symbol: String) -> NSMenuItem {
        let item = action(title, selector, symbol: symbol)
        item.state = on ? .on : .off
        return item
    }

    private func action(_ title: String, _ selector: Selector, key: String = "", symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        if let symbol {
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        return item
    }

    @objc private func toggleKeyboard() { configStore.config.keyboard.enabled.toggle() }
    @objc private func toggleMouse() { configStore.config.mouse.enabled.toggle() }
    @objc private func toggleClipboard() { configStore.config.clipboard.enabled.toggle() }
    @MainActor @objc private func toggleClipboardPause() { clipboard.toggleRecordingPause() }
    @MainActor @objc private func toggleClipboardSyncPause() { clipboard.toggleSyncPause() }
    @objc private func startCapture() { capture(.image) }
    @MainActor @objc private func pinClipboard() { ScreenPins.shared.showClipboard() }
    @MainActor @objc private func restorePinInteraction() { ScreenPins.shared.disableAllClickThrough() }
    @MainActor @objc private func closePins() { ScreenPins.shared.closeAll() }
    @objc private func readText() { capture(.text) }
    @objc private func showClipboard() { openClipboard() }
    @objc private func showSettings() { openSettings() }
    @objc private func showPerformance() { openPerformance() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func showUpdate() { UpdateWindowController.shared.show(activate: true) }

    @objc private func checkForUpdates() {
        // 用户主动点“检查更新…”时总是重新查一次，避免停留在旧的 available 提示上错过更新版本
        if Updater.shared.activity == .none { Updater.shared.check(manual: true) }
        UpdateWindowController.shared.show(activate: true)
    }
}
