// SPDX-License-Identifier: MIT

import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum SettingsTab: Hashable, CaseIterable, Identifiable {
    case keyboard, mouse, clipboard, fileSearch, capture, window, display, performance, general
    /// 作者的其他作品，见 Gleaning
    case gleaning

    var id: Self { self }

    /// 侧栏上半部分的设置项，“拾穗”单独放在下面。
    static let settings: [SettingsTab] = [.keyboard, .mouse, .clipboard, .fileSearch, .capture, .window, .display, .performance, .general]

    /// 侧边栏里的名字
    var title: String {
        switch self {
        case .keyboard: L("键盘")
        case .mouse: L("鼠标")
        case .clipboard: L("剪贴板")
        case .fileSearch: L("文件搜索")
        case .capture: L("截图")
        case .window: L("分屏")
        case .display: L("显示器")
        case .performance: L("性能监控")
        case .general: L("通用")
        case .gleaning: Gleaning.title
        }
    }

    /// 页面顶部的标题
    var headline: String {
        switch self {
        case .keyboard: L("快捷键像 Windows")
        case .mouse: L("鼠标像 Windows")
        case .clipboard: L("剪贴板历史")
        case .fileSearch: L("文件搜索")
        case .capture: L("截图与取字")
        case .window: L("分屏像 Windows")
        case .display: L("显示器缩放和刷新率")
        case .performance: L("性能监控")
        case .general: L("通用")
        case .gleaning: Gleaning.title
        }
    }

    var symbol: String {
        switch self {
        case .keyboard: "keyboard"
        case .mouse: "computermouse.fill"
        case .clipboard: "doc.on.clipboard.fill"
        case .fileSearch: "doc.text.magnifyingglass"
        case .capture: "viewfinder"
        case .window: "rectangle.split.2x1.fill"
        case .display: "display"
        case .performance: "gauge.with.dots.needle.50percent"
        case .general: "gearshape.fill"
        case .gleaning: Gleaning.symbol
        }
    }

    var tint: Color {
        switch self {
        case .keyboard: .blue
        case .mouse: .indigo
        case .clipboard: .orange
        case .fileSearch: .green
        case .capture: .pink
        case .window: .purple
        case .display: .teal
        case .performance: .cyan
        case .general: .gray
        case .gleaning: Gleaning.tint
        }
    }
}

final class SettingsWindowController: NSObject, NSWindowDelegate {
    /// 设置窗口的标识。标题会随语言变，找这个窗口时用它
    static let windowID = NSUserInterfaceItemIdentifier("MacShunSettings")

    /// macOS 系统权限弹窗（如本地网络、文件访问）对应的宿主进程，关闭后需把设置窗口带回前台。
    private static let systemPromptHosts: Set<String> = [
        "com.apple.UserNotificationCenter",
        "com.apple.coreservices.uiagent",
        "com.apple.SecurityAgent",
    ]

    private let configStore: ConfigStore
    private let state: AppState
    private let clipboard: ClipboardController
    private let selection = SettingsSelection()
    private var window: NSWindow?
    private var occlusionObserver: NSObjectProtocol?
    private var windowObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var lastResignedKeyAt: Date?
    private var waitingForSystemPrompt = false
    private var keyMonitor: Any?
    var onVisibilityChanged: ((Bool) -> Void)?
    var isVisible: Bool { window?.isVisible == true }

    init(configStore: ConfigStore, state: AppState, clipboard: ClipboardController) {
        self.configStore = configStore
        self.state = state
        self.clipboard = clipboard
        super.init()
    }

    deinit {
        tearDownWindowResources()
    }

    func show(tab: SettingsTab? = nil, at pointer: CGPoint = NSEvent.mouseLocation) {
        state.refreshLoginItem()
        if let tab { selection.tab = tab }
        selection.windowVisible = true
        let screen = WindowPlacement.pointerScreen(at: pointer)
        var center = false
        if window == nil {
            let root = SettingsView(
                configStore: configStore, state: state,
                clipboard: clipboard, selection: selection
            )
            let host = NSHostingController(rootView: root.environmentObject(selection))
            let window = NSWindow(contentViewController: host)
            window.title = L("Mac顺 设置")
            window.identifier = SettingsWindowController.windowID
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.delegate = self
            window.setFrameAutosaveName("SettingsWindow")
            center = !window.setFrameUsingName("SettingsWindow")
            // Resolve the SwiftUI size before positioning the window for its first presentation.
            if center { window.setContentSize(host.view.fittingSize) }
            // 窗口关掉、被挡住或最小化时，“拾穗”页的动画停下来。
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [selection] note in
                guard let window = note.object as? NSWindow else { return }
                let visible = window.occlusionState.contains(.visible)
                if selection.windowVisible != visible { selection.windowVisible = visible }
            }
            installSystemPromptRestoreObservers(for: window)
            self.window = window
            // ⌘F 到侧栏的搜索框（正在录快捷键时不拦截，避免吞掉 Win+F / Alt+F）
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak window] event in
                guard !FrontAppTracker.shared.recordingShortcut.get(),
                      event.window === window, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                      event.charactersIgnoringModifiers == "f", let field = SettingsSearchField.current
                else { return event }
                window?.makeFirstResponder(field)
                return nil
            }
        }
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            WindowPlacement.place(window, on: screen, centered: center)
            Foreground.bring(window)
            onVisibilityChanged?(true)
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        tearDownWindowResources()
        selection.windowVisible = false
        selection.query = ""
        window?.delegate = nil
        window?.contentViewController = nil
        window = nil
        onVisibilityChanged?(false)
    }

    private func installSystemPromptRestoreObservers(for window: NSWindow) {
        let nc = NotificationCenter.default
        windowObservers.append(nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            self?.lastResignedKeyAt = nil
            self?.waitingForSystemPrompt = false
        })
        windowObservers.append(nc.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            self?.lastResignedKeyAt = Date()
        })

        let ws = NSWorkspace.shared.notificationCenter
        // 菜单栏应用（LSUIElement）在系统权限弹窗关闭后，macOS 默认会把焦点交回上一个程序坞应用，
        // 导致设置窗口被盖在后面；识别到系统弹窗关闭后把设置窗口带回前台。
        workspaceObservers.append(ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self, weak window] note in
            guard let self, let window, window.isVisible, !window.isMiniaturized,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let bundleID = app.bundleIdentifier
            else { return }
            if Self.systemPromptHosts.contains(bundleID) {
                let recentlyActive = window.isKeyWindow
                    || self.lastResignedKeyAt.map { Date().timeIntervalSince($0) < 2 } == true
                if recentlyActive {
                    self.waitingForSystemPrompt = true
                }
            } else if self.waitingForSystemPrompt, bundleID != Bundle.main.bundleIdentifier {
                self.waitingForSystemPrompt = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak window] in
                    guard let window, window.isVisible, !window.isMiniaturized else { return }
                    Foreground.bring(window)
                }
            }
        })
        workspaceObservers.append(ws.addObserver(forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main) { [weak self, weak window] note in
            guard let self, let window, self.waitingForSystemPrompt, window.isVisible, !window.isMiniaturized,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let bundleID = app.bundleIdentifier,
                  Self.systemPromptHosts.contains(bundleID)
            else { return }
            self.waitingForSystemPrompt = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak window] in
                guard let window, window.isVisible, !window.isMiniaturized else { return }
                Foreground.bring(window)
            }
        })
    }

    private func tearDownWindowResources() {
        if let observer = occlusionObserver {
            NotificationCenter.default.removeObserver(observer)
            occlusionObserver = nil
        }
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowObservers.removeAll()
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceObservers.removeAll()
        waitingForSystemPrompt = false
        lastResignedKeyAt = nil
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }
}

final class SettingsSelection: ObservableObject {
    @Published var tab: SettingsTab = .keyboard
    /// 设置窗口现在看不看得见
    @Published var windowVisible = true
    /// 侧栏搜索框里的文字；不为空时侧栏显示搜索结果
    @Published var query = ""
    /// 搜索结果里点开的那一项
    @Published var opened: SettingsItem.ID?
    /// 要滚过去并闪一下的那一项
    @Published var highlight: SettingsItem.ID?

    func open(_ item: SettingsItem) {
        opened = item.id
        reveal(item.id, in: item.tab)
    }

    /// 换到那一页，滚到那一项并闪一下
    func reveal(_ id: SettingsItem.ID, in tab: SettingsTab) {
        self.tab = tab
        highlight = id
        // 高亮闪一下就收
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            if self?.highlight == id { self?.highlight = nil }
        }
    }
}

struct SettingsView: View {
    @ObservedObject var configStore: ConfigStore
    @ObservedObject var state: AppState
    let clipboard: ClipboardController
    @ObservedObject var selection: SettingsSelection
    @ObservedObject var tiling = NativeTilingStatus.shared

    @Environment(\.colorScheme) private var colorScheme

    static let sidebarWidth: CGFloat = 210

    /// 在“拾穗”页时，整个窗口（连同侧栏）铺满暖色场景。
    private var warm: Bool { selection.tab == .gleaning }
    private var palette: WarmPalette { .current(colorScheme) }

    var body: some View {
        // 不用 NavigationSplitView：它在侧栏和内容之间画一条去不掉的分隔线。
        // 侧栏用半透明材质，和右边的底色自然分开。
        HStack(spacing: 0) {
            sidebar
                .frame(width: Self.sidebarWidth)
                .background {
                    // 在“拾穗”页侧栏不加任何遮罩，直接铺在场景上。
                    if !warm {
                        VisualEffect(material: .sidebar).ignoresSafeArea()
                    }
                }

            page
                .formStyle(.grouped)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background {
            if warm {
                GleaningBackdrop(animating: selection.windowVisible, leadingInset: Self.sidebarWidth).ignoresSafeArea()
            }
        }
        .frame(minWidth: 720, idealWidth: 740, minHeight: 500, idealHeight: 580)
    }

    /// 侧栏自己画：系统侧栏的选中色固定是蓝色，在“拾穗”页要换成暖色。
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            SettingsSearchField(selection: selection, warm: warm) {
                if let first = searchResults.first { selection.open(first) }
            }
            // 去掉系统边框后框会变矮，固定高度，换页时侧栏不跳
            .frame(height: 26)
            .background {
                if warm {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(palette.chip)
                }
            }
            .padding(.bottom, 8)
            if selection.query.trimmingCharacters(in: .whitespaces).isEmpty {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(SettingsTab.settings) { sidebarButton($0) }
                        Spacer().frame(height: 14)
                        sidebarButton(.gleaning)
                    }
                }
                .scrollIndicators(.never)
            } else {
                ScrollView(.vertical) {
                    SettingsSearchResults(selection: selection, results: searchResults, warm: warm, palette: palette) {
                        selection.open($0)
                    }
                }
                .scrollIndicators(.never)
            }
            SidebarVersion(
                updater: Updater.shared,
                ink: warm ? palette.inkSoft : .secondary,
                updateInk: warm ? palette.ink : .accentColor
            ) {
                selection.reveal(.version, in: .general)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    private var searchResults: [SettingsItem] {
        Array(SettingsItem.search(selection.query).prefix(12))
    }

    private func sidebarButton(_ tab: SettingsTab) -> some View {
        let selected = selection.tab == tab
        let ink = warm ? palette.ink : Color.primary
        return Button {
            selection.tab = tab
        } label: {
            HoverReader { hovering in
                SidebarRow(tab: tab, attention: attention(tab))
                    .foregroundStyle(selected ? Color.white : ink)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(selected ? (warm ? AnyShapeStyle(palette.accent.gradient) : AnyShapeStyle(Color.accentColor))
                                  : AnyShapeStyle(ink.opacity(hovering ? 0.07 : 0)))
                    )
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var page: some View {
        switch selection.tab {
        case .keyboard:
            KeyboardSettings(
                config: $configStore.config.keyboard,
                inputSource: $configStore.config.inputSource,
                inputSourceSwitcher: InputSourceSwitcher.shared,
                allConfig: configStore.config,
                state: state
            )
        case .mouse:
            MouseSettings(
                config: $configStore.config.mouse, state: state, mice: state.mice,
                systemSpeed: state.systemPointerSpeed, systemCursorScale: $state.systemCursorScale
            )
        case .clipboard:
            ClipboardSettings(
                config: $configStore.config.clipboard,
                allConfig: configStore.config,
                keyboardShortcuts: configStore.config.keyboard.enabled,
                store: clipboard.store, sync: clipboard.sync, state: state,
                onCopyInviteCode: { clipboard.copySensitiveTextLocally($0) },
                onRestoreBackup: { try await clipboard.restoreBackup(from: $0) }
            )
        case .fileSearch:
            FileSearchSettings(config: $configStore.config.fileSearch, index: FileIndex.shared, contentIndex: ContentIndex.shared)
        case .capture:
            CaptureSettings(
                capture: $configStore.config.capture,
                keyboard: $configStore.config.keyboard,
                allConfig: configStore.config
            )
        case .window:
            WindowSettings(config: $configStore.config.window, tiling: NativeTilingStatus.shared)
        case .display:
            DisplaySettings(model: DisplayScalingModel.shared)
        case .performance:
            PerformanceSettings(
                config: $configStore.config.performance,
                monitor: PerformanceMonitor.shared,
                windowVisible: selection.windowVisible,
                showMenuBarIcon: configStore.config.menuBar.showAppIcon,
                onRestoreMenuBarIcon: { configStore.config.menuBar.showAppIcon = true }
            )
        case .general:
            GeneralSettings(
                configStore: configStore,
                state: state,
                clipboard: clipboard,
                updater: Updater.shared,
                tiling: tiling,
                menuBarHider: MenuBarHider.shared,
                dragToSnap: dragToSnap,
                shortcutConflicts: activeShortcutConflicts
            )
        case .gleaning:
            GleaningPage(windowVisible: selection.windowVisible)
        }
    }

    /// 我们的拖动分屏开着
    private var dragToSnap: Bool {
        configStore.config.window.enabled && configStore.config.window.dragToSnap
    }

    /// 我们的拖动分屏开着，系统自带的也开着
    private var tilingConflict: Bool { dragToSnap && tiling.conflicting }

    private var activeShortcutConflicts: [ShortcutCatalog.Conflict] {
        ShortcutCatalog.conflicts(
            in: configStore.config,
            layout: FrontAppTracker.shared.keyboardLayout.get()
        )
    }

    /// 侧栏上要不要亮橙点，亮的话鼠标停上去显示为什么
    private func attention(_ tab: SettingsTab) -> String? {
        switch tab {
        case .general where !state.allGood: L("需要授权")
        case .general where tilingConflict: L("和系统设置冲突")
        case .general where !activeShortcutConflicts.isEmpty: L("检测到快捷键冲突")
        case .capture where activeShortcutConflicts.contains(where: { $0.tab == .capture }): L("检测到快捷键冲突")
        case .clipboard where configStore.config.clipboard.enabled && state.pasteboardAccess != .allowed: L("需要授权")
        case .clipboard where activeShortcutConflicts.contains(where: { $0.tab == .clipboard }): L("检测到快捷键冲突")
        default: nil
        }
    }
}

/// 侧栏最下面的版本号，有新版本时跟着提示。点一下到“通用”里的更新
private struct SidebarVersion: View {
    @ObservedObject var updater: Updater
    let ink: Color
    let updateInk: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HoverReader { hovering in
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Mac顺 %@", AppVersion.display))
                        .foregroundStyle(ink)
                        .lineLimit(1)
                    if let release = updater.available {
                        Text(L("· 有新版本 %@", release.version))
                            .foregroundStyle(updateInk)
                            .fontWeight(.medium)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(hovering ? 0.07 : 0))
                )
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .help(L("检查更新"))
    }
}

private struct SidebarRow: View {
    let tab: SettingsTab
    let attention: String?

    var body: some View {
        HStack(spacing: 8) {
            if tab == .gleaning {
                // 拾穗计划用作者的会动的标志；进入拾穗计划页时播一遍；不接收点击，点图标照样是选中这一页
                AuthorMark(size: 22)
                    .allowsHitTesting(false)
            } else {
                IconBadge(symbol: tab.symbol, tint: tab.tint, size: 22)
            }
            Text(tab.title)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            if let attention {
                Circle()
                    .fill(Color.orange.gradient)
                    .frame(width: 8, height: 8)
                    .help(attention)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 键盘

private struct KeyboardSettings: View {
    @Binding var config: KeyboardConfig
    @Binding var inputSource: InputSourceConfig
    @ObservedObject var inputSourceSwitcher: InputSourceSwitcher
    let allConfig: AppConfig
    @ObservedObject var state: AppState
    @EnvironmentObject private var selection: SettingsSelection
    @StateObject private var overviewUI = ShortcutOverviewUIState()

    private var activeLayout: KeyboardLayoutKind {
        FrontAppTracker.shared.keyboardLayout.get()
    }

    private var overviewEntries: [ShortcutCatalog.Entry] {
        ShortcutCatalog.entries(for: allConfig, layout: activeLayout)
    }

    private var conflicts: [ShortcutCatalog.Conflict] {
        ShortcutCatalog.conflicts(in: allConfig, layout: activeLayout)
    }

    var body: some View {
        SearchableForm {
            Section {
                SettingsPageHeader(tab: .keyboard, subtitle: L("Ctrl+C 复制，Ctrl+V 粘贴，保留 Windows 操作习惯")) {
                    Toggle("", isOn: $config.enabled).labelsHidden()
                }
                .settingsAnchor(.keyboardEnabled)
            }

            Section {
                if state.keyboards.isEmpty {
                    Text(L("打几个字，用过的键盘就会出现在这里"))
                        .foregroundStyle(.secondary)
                }
                ForEach(state.keyboards) { keyboard in
                    LabeledContent {
                        Picker("", selection: layoutBinding(keyboard)) {
                            Text("Windows").tag(KeyboardLayoutKind.windows)
                            Text("Mac").tag(KeyboardLayoutKind.mac)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    } label: {
                        Label(keyboard.name, systemImage: "keyboard")
                            .lineLimit(1)
                    }
                }
            } header: {
                Text(L("键盘模式")).settingsAnchor(.keyboardMode)
            } footer: {
                Text(L("自动识别，一般不用改。键盘切换 Win/Mac 模式后，Mac顺 会从你按 Alt+Tab、Alt+F4 的方式自动跟上。"))
                    .settingsFooter()
            }
            .disabled(!config.enabled)

            Section(L("改写的按键")) {
                rule(L("Ctrl 组合键"), L("Ctrl+C/V/X/Z/S/A/F 当作 ⌘ 组合键，Ctrl+Y 重做"), $config.ctrlAsCommand).settingsAnchor(.ctrlAsCommand)
                rule(L("文字光标"), L("Home/End 到行首行尾，Ctrl+←/→ 按词移动，Ctrl+Backspace 删词"), $config.textNavigation).settingsAnchor(.textNavigation)
                rule(L("系统快捷键"), L("Alt+Tab、Alt+F4、Win+E/D/L/S、Win+Space 切换输入法"), $config.systemShortcuts).settingsAnchor(.systemShortcuts)
                rule("Finder", L("Ctrl+X 剪切移动文件，F2 重命名，Enter 打开，Delete 删除"), $config.finderShortcuts).settingsAnchor(.finderShortcuts)
            }
            .disabled(!config.enabled)

            InputSourceSettingsSection(
                config: $inputSource,
                switcher: inputSourceSwitcher
            )

            Section {
                if !conflicts.isEmpty {
                    ForEach(conflicts) { conflict in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: conflict.severity == .error ? "exclamationmark.triangle.fill" : "exclamationmark.circle.fill")
                                .foregroundStyle(conflict.severity == .error ? .orange : .yellow)
                                .frame(width: 18)
                            Text(conflict.message)
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button(L("去修改")) {
                                selection.reveal(conflict.item, in: conflict.tab)
                            }
                            .buttonStyle(.hoverLink)
                            .font(.callout)
                            .fixedSize()
                        }
                    }
                }
                DisclosureGroup(isExpanded: $overviewUI.expanded) {
                    ForEach(ShortcutCatalog.Group.allCases) { group in
                        let groupItems = overviewEntries.filter { $0.group == group }
                        if !groupItems.isEmpty {
                            Text(group.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 4)
                            ForEach(groupItems) { entry in
                                shortcutOverviewRow(entry)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        Text(L("查看全部快捷键"))
                        Spacer(minLength: 8)
                        if conflicts.isEmpty {
                            Label(L("无冲突"), systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else {
                            Label(L("%ld 处冲突", conflicts.count), systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            } header: {
                Text(L("快捷键总览")).settingsAnchor(.shortcutOverview)
            } footer: {
                Text(L("集中查看并跳转调整截图、剪贴板、文件搜索、分屏与鼠标侧键快捷键，实时检测重复或遮挡。"))
                    .settingsFooter()
            }
            .onAppear {
                if selection.highlight == .shortcutOverview || !conflicts.isEmpty {
                    overviewUI.expanded = true
                }
            }
            .onChange(of: selection.highlight) { _, target in
                if target == .shortcutOverview { overviewUI.expanded = true }
            }

            Section {
                InfoRow(symbol: "terminal", title: L("终端"), detail: L("Ctrl 组合键保持原样，用 Ctrl+Shift+C/V 复制粘贴"))
                    .settingsAnchor(.terminal)
                InfoRow(symbol: "display.2", title: L("远程桌面、虚拟机"), detail: L("不改写任何按键，例如 ToDesk、向日葵、微软远程桌面、Parallels"))
                    .settingsAnchor(.remoteDesktop)
                ExcludedAppsEditor(bundleIDs: $config.excludedApps)
            } header: {
                Text(L("例外的应用"))
            }
            .disabled(!config.enabled)
        }
    }

    private func shortcutOverviewRow(_ entry: ShortcutCatalog.Entry) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.title)
                        .foregroundStyle(entry.enabled ? .primary : .secondary)
                    if !entry.enabled {
                        Text(L("未开启"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                    if entry.conflict != nil {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .help(entry.conflict?.message ?? "")
                    }
                }
                if let detail = entry.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Text(verbatim: entry.keys)
                .font(.system(.caption, design: .rounded).weight(.medium))
                .foregroundStyle(entry.enabled ? .primary : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.07)))
                .lineLimit(1)
            if entry.tab != .keyboard {
                Button(L("去设置")) {
                    selection.reveal(entry.item, in: entry.tab)
                }
                .buttonStyle(.hoverLink)
                .font(.caption)
                .fixedSize()
            }
        }
        .padding(.vertical, 2)
    }

    private func layoutBinding(_ keyboard: InputDevice) -> Binding<KeyboardLayoutKind> {
        Binding(
            get: { config.layout(for: keyboard) },
            set: { config.layouts[keyboard.key] = $0 }
        )
    }

    private func rule(_ title: String, _ detail: String, _ isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title)
            Text(detail)
        }
    }
}

private final class ShortcutOverviewUIState: ObservableObject {
    @Published var expanded = false
}

private final class InputSourceSectionUIState: ObservableObject {
    @Published var revealedWhileDisabled = false
}

/// 按应用自动切换默认输入法设置块（独立于“快捷键像 Windows”，不需要额外系统权限）。
private struct InputSourceSettingsSection: View {
    @Binding var config: InputSourceConfig
    @ObservedObject var switcher: InputSourceSwitcher
    @EnvironmentObject private var selection: SettingsSelection
    @StateObject private var sectionUI = InputSourceSectionUIState()

    private var showDetails: Bool {
        config.enabled || sectionUI.revealedWhileDisabled
    }

    private var isSubItemHighlighted: Bool {
        selection.highlight == .inputSourceIndicator
            || selection.highlight == .inputSourceFallback
            || selection.highlight == .inputSourceRules
    }

    private var fallbackDetail: String {
        switch config.fallbackMode {
        case .keepCurrent:
            L("切入未单独设置的应用时，保持当前输入法不变")
        case .rememberLast:
            L("自动记住每个应用上次使用的输入法，再次切回时恢复")
        case .useDefault:
            L("切入未单独设置的应用时，统一切换到下面的默认输入法")
        }
    }

    private var fallbackModeBinding: Binding<InputSourceFallbackMode> {
        Binding(
            get: { config.fallbackMode },
            set: { newMode in
                config.fallbackMode = newMode
                if newMode == .useDefault,
                   (config.defaultSourceID ?? "").isEmpty,
                   let fallback = switcher.preferredASCIISource {
                    config.defaultSourceID = fallback.id
                    config.defaultSourceName = fallback.name
                }
            }
        )
    }

    private var defaultSourceBinding: Binding<String?> {
        Binding(
            get: {
                guard let id = config.defaultSourceID, !id.isEmpty else { return nil }
                return id
            },
            set: { newID in
                config.defaultSourceID = newID
                if let newID {
                    config.defaultSourceName = switcher.displayName(for: newID, fallbackName: config.defaultSourceName)
                } else {
                    config.defaultSourceName = ""
                }
            }
        )
    }

    var body: some View {
        Section {
            Toggle(isOn: $config.enabled) {
                Text(L("按应用自动切换默认输入法"))
                Text(L("切到指定应用时自动切换到对应的英文或中文输入法，不需要额外系统权限"))
            }
            .settingsAnchor(.inputSourceEnabled)

            if showDetails {
                Group {
                    if switcher.availableSources.count < 2 {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "info.circle")
                                .foregroundStyle(.orange)
                            Text(L("系统当前可用输入法不足 2 种，请在“系统设置 → 键盘 → 输入法”中添加后再使用。"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button(L("打开键盘设置")) {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .buttonStyle(.hoverLink)
                            .font(.callout)
                            .fixedSize()
                        }
                    }

                    Toggle(isOn: $config.showIndicator) {
                        Text(L("切换时显示输入法浮标"))
                        Text(L("切换输入法时在屏幕下方短暂提示当前输入法，不影响点击和输入"))
                    }
                    .settingsAnchor(.inputSourceIndicator)

                    Picker(selection: fallbackModeBinding) {
                        ForEach(InputSourceFallbackMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    } label: {
                        Text(L("未设置规则的应用"))
                        Text(fallbackDetail)
                    }
                    .pickerStyle(.menu)
                    .settingsAnchor(.inputSourceFallback)

                    if config.fallbackMode == .useDefault {
                        Picker(selection: defaultSourceBinding) {
                            if let savedID = config.defaultSourceID,
                               !savedID.isEmpty,
                               !switcher.isSourceAvailable(savedID) {
                                Text(L("%@（未启用）", switcher.displayName(for: savedID, fallbackName: config.defaultSourceName)))
                                    .tag(Optional(savedID))
                            } else if (config.defaultSourceID ?? "").isEmpty {
                                Text(L("请选择输入法")).tag(String?.none)
                            }
                            ForEach(switcher.availableSources) { source in
                                Text(verbatim: source.name).tag(Optional(source.id))
                            }
                        } label: {
                            Text(L("默认输入法"))
                        }
                        .pickerStyle(.menu)
                    }

                    InputSourceRulesEditor(
                        rules: $config.rules,
                        switcher: switcher
                    )
                }
                .disabled(!config.enabled)
            }
        } header: {
            Text(L("输入法自动切换"))
        } footer: {
            Text(L("仅在切换前台应用时生效，不影响在应用内手动临时切换中英文；密码输入框受系统安全输入保护时会自动跳过。"))
                .settingsFooter()
        }
        .onAppear {
            switcher.refreshSources()
            if isSubItemHighlighted {
                sectionUI.revealedWhileDisabled = true
            }
        }
        .onChange(of: selection.highlight) { _, target in
            if target == .inputSourceIndicator
                || target == .inputSourceFallback
                || target == .inputSourceRules {
                sectionUI.revealedWhileDisabled = true
            }
        }
        .onChange(of: config.enabled) { _, enabled in
            if !enabled {
                sectionUI.revealedWhileDisabled = false
            }
        }
    }
}

private struct InputSourceRulesEditor: View {
    @Binding var rules: [AppInputSourceRule]
    @ObservedObject var switcher: InputSourceSwitcher
    @StateObject private var ui = InputSourceRulesUIState()

    private var availableRunningApps: [InputSourceRulesUIState.RunningApp] {
        let existing = Set(rules.map(\.bundleID))
        return ui.runningApps.filter { !existing.contains($0.bundleID) }
    }

    var body: some View {
        ForEach(rules) { rule in
            HStack(spacing: 10) {
                if let icon = AppInfo.icon(rule.bundleID) {
                    Image(nsImage: icon).resizable().frame(width: 22, height: 22)
                } else {
                    Image(systemName: "app.dashed").frame(width: 22, height: 22).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(AppInfo.name(rule.bundleID))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !switcher.isSourceAvailable(rule.sourceID) {
                        Text(L("该输入法未启用"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                    } else {
                        Text(rule.bundleID)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 10)
                Picker("", selection: sourceBinding(for: rule)) {
                    if !switcher.isSourceAvailable(rule.sourceID) {
                        Text(L("%@（未启用）", switcher.displayName(for: rule.sourceID, fallbackName: rule.sourceName)))
                            .tag(rule.sourceID)
                    }
                    ForEach(switcher.availableSources) { source in
                        Text(verbatim: source.name).tag(source.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(minWidth: 110, maxWidth: 175, alignment: .trailing)
                .accessibilityLabel(L("%@ 默认输入法", AppInfo.name(rule.bundleID)))
                Button {
                    rules.removeAll { $0.bundleID == rule.bundleID }
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.body)
                }
                .buttonStyle(HoverIconStyle(color: .red))
                .help(L("移除"))
                .accessibilityLabel(L("移除"))
            }
            .padding(.vertical, 1)
        }

        HStack(spacing: 10) {
            Text(L("按应用指定默认输入法"))
                .foregroundStyle(rules.isEmpty ? .secondary : .primary)
                .settingsAnchor(.inputSourceRules)
            Spacer(minLength: 8)
            Menu(L("添加应用")) {
                let running = availableRunningApps
                if !running.isEmpty {
                    Section(L("正在运行的应用")) {
                        ForEach(running) { app in
                            Button(app.name) {
                                addRule(bundleID: app.bundleID)
                            }
                        }
                    }
                    Divider()
                }
                Button(L("从“应用程序”选择…"), action: chooseAppsFromPanel)
            }
            .menuStyle(.borderedButton)
            .fixedSize()
        }

        if rules.isEmpty, let ascii = switcher.preferredASCIISource, !ui.installedTerminals.isEmpty {
            HStack(spacing: 10) {
                Text(L("快速开始"))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button(L("将已安装的终端设为 %@", ascii.name)) {
                    for bundleID in ui.installedTerminals {
                        addRule(bundleID: bundleID, preferredSource: ascii)
                    }
                }
                .nativeButtonHover()
                .fixedSize()
            }
        }
    }

    private func sourceBinding(for rule: AppInputSourceRule) -> Binding<String> {
        Binding(
            get: { rules.first(where: { $0.bundleID == rule.bundleID })?.sourceID ?? rule.sourceID },
            set: { newID in
                guard let index = rules.firstIndex(where: { $0.bundleID == rule.bundleID }) else { return }
                rules[index].sourceID = newID
                rules[index].sourceName = switcher.displayName(for: newID, fallbackName: rules[index].sourceName)
            }
        )
    }

    private func addRule(bundleID: String, preferredSource: KeyboardInputSource? = nil) {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !switcher.isIgnored(bundleID: trimmed),
              !rules.contains(where: { $0.bundleID == trimmed }) else {
            return
        }
        guard let target = preferredSource ?? switcher.preferredASCIISource ?? switcher.availableSources.first else {
            return
        }
        rules.append(AppInputSourceRule(bundleID: trimmed, sourceID: target.id, sourceName: target.name))
    }

    private func chooseAppsFromPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if let id = Bundle(url: url)?.bundleIdentifier {
                addRule(bundleID: id)
            }
        }
    }
}

@MainActor
private final class InputSourceRulesUIState: ObservableObject {
    struct RunningApp: Identifiable, Equatable {
        let bundleID: String
        let name: String
        var id: String { bundleID }
    }

    @Published var runningApps: [RunningApp] = []
    @Published var installedTerminals: [String] = []

    private var observers: [NSObjectProtocol] = []

    init() {
        refreshRunningApps()
        refreshInstalledTerminals()
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshRunningApps() }
        })
        observers.append(center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshRunningApps() }
        })
    }

    deinit {
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
    }

    func refreshRunningApps() {
        let selfID = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        let apps: [RunningApp] = NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular,
                  let bundleID = app.bundleIdentifier,
                  bundleID != selfID,
                  !InputSourceSwitcher.systemIgnoredBundleIDs.contains(bundleID),
                  seen.insert(bundleID).inserted else {
                return nil
            }
            let name = app.localizedName?.isEmpty == false ? app.localizedName! : AppInfo.name(bundleID)
            return RunningApp(bundleID: bundleID, name: name)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if apps != runningApps {
            runningApps = apps
        }
    }

    func refreshInstalledTerminals() {
        let terminals = AppCatalog.terminals
            .filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
            .sorted { AppInfo.name($0).localizedStandardCompare(AppInfo.name($1)) == .orderedAscending }
        if terminals != installedTerminals {
            installedTerminals = terminals
        }
    }
}

// MARK: - 截图

private struct CaptureSettings: View {
    @Binding var capture: CaptureConfig
    @Binding var keyboard: KeyboardConfig
    let allConfig: AppConfig

    private var activeLayout: KeyboardLayoutKind {
        FrontAppTracker.shared.keyboardLayout.get()
    }

    var body: some View {
        SearchableForm {
            Section {
                SettingsPageHeader(tab: .capture, subtitle: L("自动框选窗口与控件，支持标注、打码、圆角、长截图、取字与屏幕贴图")) {
                    Button(L("立即截图")) {
                        NotificationCenter.default.post(name: .startScreenCapture, object: CaptureMode.image)
                    }
                    .nativeButtonHover()
                }
            }

            Section {
                captureRow(.image, slot: .captureImage, shortcut: $keyboard.captureShortcut)
                captureRow(.text, slot: .captureText, shortcut: $keyboard.captureTextShortcut)
            } header: {
                Text(L("截图快捷键")).settingsAnchor(.captureShortcuts)
            } footer: {
                Text(L("也可以从菜单栏“快捷操作”直接截图或识别屏幕文字。"))
                    .settingsFooter()
            }

            Section {
                captureSaveDirectoryRow
                Toggle(isOn: $capture.autoSave) {
                    Text(L("复制或贴图时自动保存"))
                    Text(capture.saveDirectory.isEmpty ? L("请先选择默认保存目录") : L("将最终图片存到默认目录，包括长截图。"))
                }
                .settingsAnchor(.captureAutoSave)
                .disabled(capture.saveDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                captureFilenameTemplateRow
            } header: {
                Text(L("保存与命名"))
            } footer: {
                Text(L("设置默认保存目录后，截图内按 ⌘S 将直接静默保存，按 ⇧⌘S 仍可另存为。"))
                    .settingsFooter()
            }

            Section(L("捕获与交互")) {
                Toggle(isOn: $capture.includeCursor) {
                    Text(L("截图包含鼠标指针"))
                    Text(L("截图期间可随时按 M 临时开关，不影响此默认设置"))
                }
                .settingsAnchor(.captureIncludeCursor)
                Toggle(isOn: Binding(
                    get: { capture.shutterSound },
                    set: { enabled in
                        capture.shutterSound = enabled
                        if enabled { FeedbackSound.shared.playShutter() }
                    }
                )) {
                    Text(L("截图提示音"))
                    Text(L("复制或保存截图成功后播放轻快门音"))
                }
                .settingsAnchor(.captureShutterSound)
                Toggle(isOn: $capture.hoverAnimation) {
                    Text(L("悬停识别框平滑过渡"))
                    Text(L("移动鼠标自动框选界面元素时采用平滑弹簧动画，减少快速掠过时的闪烁"))
                }
                .settingsAnchor(.captureHoverAnimation)
            }

            Section(L("截图内常用按键")) {
                captureKeyHint("Space", L("拖动平移选区"))
                captureKeyHint("Shift", L("正方选区，或合并多块区域"))
                captureKeyHint("M", L("本次截图临时开关鼠标指针"))
                captureKeyHint("G", L("截图历史缩略图"))
                captureKeyHint(",  /  .", L("翻看最近历史截图并重新标注"))
                captureKeyHint("?", L("显示或隐藏完整快捷键提示"))
            }
        }
    }

    private func captureKeyHint(_ keys: String, _ title: String) -> some View {
        LabeledContent(title) {
            Text(verbatim: keys)
                .font(.system(.callout, design: .rounded).weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.07)))
        }
    }

    private var captureSaveDirectoryRow: some View {
        LabeledContent(L("默认保存目录")) {
            HStack(spacing: 8) {
                let path = capture.saveDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
                Text(path.isEmpty ? L("每次询问") : URL(fileURLWithPath: path).lastPathComponent)
                    .foregroundStyle(path.isEmpty ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(-1)
                    .help(path.isEmpty ? L("未设置默认目录，按 ⌘S 时弹出保存对话框") : path)
                Button {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.allowsMultipleSelection = false
                    panel.canCreateDirectories = true
                    if !path.isEmpty { panel.directoryURL = URL(fileURLWithPath: path, isDirectory: true) }
                    if panel.runModal() == .OK, let url = panel.url {
                        capture.saveDirectory = url.path
                    }
                } label: {
                    Text(L("选择…"))
                        .font(.callout)
                        .padding(.horizontal, 9)
                        .frame(minHeight: 24)
                }
                .buttonStyle(.chip())
                .fixedSize()
                if !path.isEmpty {
                    Button { capture.autoSave = false; capture.saveDirectory = "" } label: {
                        Image(systemName: "xmark").font(.caption.weight(.medium)).frame(width: 24, height: 24)
                    }
                    .buttonStyle(.chip())
                    .help(L("恢复每次询问"))
                    .accessibilityLabel(L("恢复每次询问"))
                }
            }
        }
        .settingsAnchor(.captureSaveDirectory)
    }

    private var captureFilenameTemplateRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent(L("文件名格式")) {
                HStack(spacing: 6) {
                    TextField(
                        "",
                        text: $capture.filenameTemplate,
                        prompt: Text(CaptureFileNameTemplate.defaultTemplate)
                    )
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 200, maxWidth: 300)
                    if !capture.filenameTemplate.isEmpty {
                        Button { capture.filenameTemplate = "" } label: {
                            Image(systemName: "xmark").font(.caption.weight(.medium)).frame(width: 24, height: 24)
                        }
                        .buttonStyle(.chip())
                        .help(L("恢复默认文件名格式"))
                        .accessibilityLabel(L("恢复默认文件名格式"))
                    }
                }
            }
            WrappingHStack(horizontalSpacing: 6, verticalSpacing: 6) {
                ForEach(CaptureFileNameTemplate.placeholders) { item in
                    Button {
                        let sep = capture.filenameTemplate.isEmpty || capture.filenameTemplate.hasSuffix("_")
                            || capture.filenameTemplate.hasSuffix("-") || capture.filenameTemplate.hasSuffix(" ") ? "" : "_"
                        capture.filenameTemplate += sep + item.token
                    } label: {
                        Text("\(item.label) \(item.token)")
                            .font(.caption)
                            .padding(.horizontal, 8)
                            .frame(minHeight: 22)
                    }
                    .buttonStyle(.chip())
                }
            }
            let sample = CaptureFileNameTemplate.formatStem(
                capture.filenameTemplate,
                pixelSize: CGSize(width: 1920, height: 1080),
                appName: "Finder"
            ) + ".png"
            Text(L("预览：%@", sample))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .settingsAnchor(.captureFilenameTemplate)
    }

    private func captureRow(_ mode: CaptureMode, slot: ShortcutCatalog.Slot, shortcut: Binding<WinShortcut?>) -> some View {
        LabeledContent(mode.title) {
            HStack(spacing: 8) {
                ShortcutRecorder(shortcut: shortcut) { value in
                    ShortcutCatalog.validationMessage(for: value, slot: slot, in: allConfig, layout: activeLayout)
                }
                .fixedSize()
                .nativeButtonHover()
                if shortcut.wrappedValue != nil {
                    Button { shortcut.wrappedValue = nil } label: {
                        Image(systemName: "xmark").font(.caption.weight(.medium)).frame(width: 24, height: 24)
                    }
                    .buttonStyle(.chip())
                    .help(L("清除快捷键"))
                    .accessibilityLabel(L("清除快捷键"))
                }
            }
        }
    }
}

/// 用户自己添加的排除应用列表（键盘不改写 / 剪贴板不记录共用）。
private struct ExcludedAppsEditor: View {
    @Binding var bundleIDs: [String]
    var title: String = L("另外不改写按键的应用")
    var anchor: SettingsItem.ID = .excludedApps

    var body: some View {
        ForEach(bundleIDs, id: \.self) { id in
            HStack(spacing: 10) {
                if let icon = AppInfo.icon(id) {
                    Image(nsImage: icon).resizable().frame(width: 22, height: 22)
                } else {
                    Image(systemName: "app.dashed").frame(width: 22, height: 22).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(AppInfo.name(id)).lineLimit(1)
                    Text(id).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button {
                    bundleIDs.removeAll { $0 == id }
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.body)
                }
                .buttonStyle(HoverIconStyle(color: .red))
                .help(L("移除"))
            }
        }
        HStack {
            Text(title).settingsAnchor(anchor)
                .foregroundStyle(bundleIDs.isEmpty ? .secondary : .primary)
            Spacer()
            Button(L("添加应用…"), action: addApp)
                .nativeButtonHover()
        }
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if let id = Bundle(url: url)?.bundleIdentifier, !bundleIDs.contains(id) {
                bundleIDs.append(id)
            }
        }
    }
}

// MARK: - 鼠标

private struct MouseSettings: View {
    @Binding var config: MouseConfig
    /// 只用来启动授权引导
    let state: AppState
    let mice: [MouseDevice]
    let systemSpeed: Double
    @Binding var systemCursorScale: Double

    var body: some View {
        SearchableForm {
            Section {
                SettingsPageHeader(tab: .mouse, subtitle: L("指针不加速，滚轮方向和手感跟 Windows 一致")) {
                    Toggle("", isOn: $config.enabled).labelsHidden()
                }
                .settingsAnchor(.mouseEnabled)
            }

            Section {
                DeviceSettingsEditor(settings: $config.defaults, systemSpeed: systemSpeed, searchable: true)
            } header: {
                Text(L("指针和滚轮"))
            } footer: {
                Text(L("只影响鼠标，触控板和妙控鼠标不受影响。"))
                    .settingsFooter()
            }
            .disabled(!config.enabled)

            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        Text(L("小")).font(.caption).foregroundStyle(.secondary)
                        Slider(value: cursorScale, in: CursorSizeController.range, step: 0.25)
                            .frame(width: 180)
                        Text(L("大")).font(.caption).foregroundStyle(.secondary)
                    }
                } label: {
                    Text(L("光标大小"))
                    Text(PointerSpeed.describe(cursorScale.wrappedValue))
                }
                .settingsAnchor(.cursorSize)
                if config.cursorScale != nil {
                    HStack(spacing: 6) {
                        Text(L("没有“完全磁盘访问权限”，改不了系统设置，光标只在 Mac顺 运行时变大。授权后重新启动 Mac顺 生效。"))
                            .foregroundStyle(.secondary)
                        Button(L("去授权")) { PermissionGuide.shared.start([.fullDiskAccess], state: state) }
                            .buttonStyle(.hoverLink)
                    }
                    .font(.callout)
                }
            } header: {
                Text(L("光标"))
            } footer: {
                Text(L("就是“系统设置 → 辅助功能 → 显示 → 指针大小”，在哪边改都一样。"))
                    .settingsFooter()
            }

            Section {
                if mice.isEmpty {
                    Text(L("没有检测到鼠标（需要“输入监控”权限）"))
                        .foregroundStyle(.secondary)
                }
                ForEach(mice) { mouse in
                    let custom = config.devices[mouse.key] != nil
                    Toggle(isOn: customBinding(for: mouse)) {
                        Text(mouse.name)
                        Text(custom ? L("单独设置") : L("跟上面的设置一样"))
                    }
                    if custom {
                        DeviceSettingsEditor(settings: binding(for: mouse), systemSpeed: systemSpeed)
                            .padding(.leading, 28)
                    }
                }
            } header: {
                Text(L("按鼠标单独设置")).settingsAnchor(.perMouse)
            } footer: {
                Text(L("接了几个手感不同的鼠标时才需要。"))
                    .settingsFooter()
            }
            .disabled(!config.enabled)

            Section {
                sideButtonRow(L("后侧键（第 4 键）"), setting: $config.backButton)
                    .settingsAnchor(.sideButtons)
                sideButtonRow(L("前侧键（第 5 键）"), setting: $config.forwardButton)
                Toggle(isOn: $config.ctrlWheelZoom) {
                    Text(L("Ctrl+滚轮缩放"))
                    Text(L("在网页、文档、图片里放大缩小"))
                }
                .settingsAnchor(.ctrlWheelZoom)
            } header: {
                Text(L("按键"))
            } footer: {
                Text(L("用罗技、雷蛇等鼠标软件给侧键设了别的功能时，选“不处理”，侧键会原样交给它们。"))
                    .settingsFooter()
            }
            .disabled(!config.enabled)
        }
    }

    /// 一个侧键：选做什么，选“自定义快捷键”时下面录快捷键
    @ViewBuilder
    private func sideButtonRow(_ title: String, setting: Binding<SideButtonSetting>) -> some View {
        Picker(selection: setting.action) {
            ForEach(SideButtonAction.allCases.filter { $0 != .none }) { action in
                Text(action.title).tag(action)
            }
            Divider()
            Text(SideButtonAction.none.title).tag(SideButtonAction.none)
        } label: {
            Text(title)
        }
        if setting.wrappedValue.action == .shortcut {
            HStack {
                Text(L("按下这组键"))
                    .foregroundStyle(.secondary)
                Spacer()
                ShortcutRecorder(shortcut: setting.shortcut)
                    .fixedSize()
                    .nativeButtonHover()
            }
            .padding(.leading, 20)
        }
    }

    /// 直接改系统设置里的指针大小。写不进系统设置时才存在 Mac顺 自己的设置里
    private var cursorScale: Binding<Double> {
        Binding(
            get: { config.cursorScale ?? systemCursorScale },
            set: { scale in
                if CursorSizeController.shared.setSystemScale(scale) {
                    config.cursorScale = nil
                    systemCursorScale = CursorSizeController.shared.systemScale()
                } else {
                    config.cursorScale = scale
                }
            }
        )
    }

    private func customBinding(for mouse: MouseDevice) -> Binding<Bool> {
        Binding(
            get: { config.devices[mouse.key] != nil },
            set: { on in config.devices[mouse.key] = on ? config.defaults : nil }
        )
    }

    private func binding(for mouse: MouseDevice) -> Binding<MouseDeviceSettings> {
        Binding(
            get: { config.devices[mouse.key] ?? config.defaults },
            set: { config.devices[mouse.key] = $0 }
        )
    }
}

private struct DeviceSettingsEditor: View {
    @Binding var settings: MouseDeviceSettings
    let systemSpeed: Double
    /// 默认那一组能被搜索跳到；按鼠标单独设置的几组不能（不然同一项有好几处）
    var searchable = false

    private func anchor(_ id: SettingsItem.ID) -> SettingsItem.ID? { searchable ? id : nil }

    var body: some View {
        Toggle(isOn: $settings.linearPointer) {
            Text(L("指针不加速"))
            Text(L("指针移动多远只看鼠标移动多远，跟快慢无关"))
        }
        .settingsAnchor(anchor(.linearPointer))
        LabeledContent {
            HStack(spacing: 8) {
                Text(L("慢")).font(.caption).foregroundStyle(.secondary)
                Slider(value: speedStep, in: 0...Double(PointerSpeed.steps.count - 1), step: 1)
                    .frame(width: 180)
                Text(L("快")).font(.caption).foregroundStyle(.secondary)
            }
        } label: {
            Text(L("指针速度"))
            HStack(spacing: 6) {
                Text(speedDetail)
                if settings.pointerSpeed != nil {
                    Button(L("恢复成系统的跟踪速度")) { settings.pointerSpeed = nil }
                        .buttonStyle(.hoverLink)
                }
            }
        }
        .disabled(!settings.linearPointer)
        .settingsAnchor(anchor(.pointerSpeed))
        Toggle(isOn: $settings.windowsScrollDirection) {
            Text(L("滚轮方向和 Windows 一致"))
            Text(L("滚轮往下转，内容往上走"))
        }
        .settingsAnchor(anchor(.scrollDirection))
        Toggle(isOn: $settings.linearScroll) {
            Text(L("按行滚动"))
            Text(L("每转一格滚动固定的行数，没有滚动加速"))
        }
        .settingsAnchor(anchor(.linearScroll))
        LabeledContent(L("每格滚动")) {
            HStack(spacing: 8) {
                Text(L("%ld 行", settings.scrollLines))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Stepper("", value: $settings.scrollLines, in: 1...10)
                    .labelsHidden()
            }
        }
        .disabled(!settings.linearScroll)
        .settingsAnchor(anchor(.scrollLines))
    }

    /// 滑块的位置是档位序号，没单独设过速度时停在系统跟踪速度最接近的档位。
    private var speedStep: Binding<Double> {
        Binding(
            get: { Double(PointerSpeed.nearestStep(to: settings.pointerSpeed ?? systemSpeed)) },
            set: { settings.pointerSpeed = PointerSpeed.steps[Int($0.rounded())] }
        )
    }

    private var speedDetail: String {
        guard let speed = settings.pointerSpeed else {
            return L("跟系统的跟踪速度一样（%@）", PointerSpeed.describe(systemSpeed))
        }
        return PointerSpeed.describe(speed)
    }
}

// MARK: - 剪贴板

private struct ClipboardSettings: View {
    private static let retentionPresets = [0, 7, 30, 90]

    @Binding var config: ClipboardConfig
    let allConfig: AppConfig
    let keyboardShortcuts: Bool
    @ObservedObject var store: ClipboardStore
    @ObservedObject var sync: ClipboardSyncService
    @ObservedObject var state: AppState
    let onCopyInviteCode: (String) -> Void
    let onRestoreBackup: (URL) async throws -> ClipboardBackup.Summary
    @StateObject private var ui = ClipboardSettingsUIState()

    private var isCustomRetention: Bool {
        ui.editingCustomDays || !Self.retentionPresets.contains(config.maxDays)
    }

    private var retentionSelection: Binding<Int> {
        Binding(
            get: { isCustomRetention ? -1 : config.maxDays },
            set: { value in
                if value == -1 {
                    ui.editingCustomDays = true
                    if config.maxDays <= 0 { config.maxDays = 14 }
                } else {
                    ui.editingCustomDays = false
                    config.maxDays = value
                }
            }
        )
    }

    private var customDaysValue: Binding<Int> {
        Binding(
            get: { max(1, min(config.maxDays == 0 ? 14 : config.maxDays, 3650)) },
            set: { config.maxDays = max(1, min($0, 3650)) }
        )
    }

    private var copySoundBinding: Binding<Bool> {
        Binding(
            get: { config.copySound },
            set: { enabled in
                config.copySound = enabled
                if enabled { FeedbackSound.shared.playCopy(preview: true) }
            }
        )
    }

    private var openingHint: String {
        guard config.enabled else { return L("开启后，复制的内容会保存在这台 Mac 上。") }
        if let custom = config.openShortcut {
            return L("按 %@ 呼出剪贴板历史。", custom.title)
        }
        if keyboardShortcuts && state.allGood {
            return L("Mac 键盘按 ⌥ Option+V，Windows 键盘按 Win+V。")
        }
        return L("从 Mac顺 菜单栏 › 快捷操作选择“打开剪贴板历史”。")
    }

    var body: some View {
        SearchableForm {
            Section {
                SettingsPageHeader(tab: .clipboard, subtitle: openingHint) {
                    Toggle(L("记录剪贴板历史"), isOn: $config.enabled).labelsHidden()
                }
                .settingsAnchor(.clipboardEnabled)
                if config.enabled && state.pasteboardAccess != .allowed {
                    PasteboardPermissionRow(state: state)
                }
            }

            Section(L("快捷键")) {
                shortcutRow(
                    title: L("呼出剪贴板历史"),
                    detail: config.openShortcut == nil ? L("留空时默认使用 ⌥V（Mac 键盘）或 Win+V（Windows 键盘）") : nil,
                    slot: .clipboardOpen,
                    shortcut: $config.openShortcut
                )
                .disabled(!config.enabled)

                shortcutRow(
                    title: L("全局纯文本粘贴"),
                    detail: L("在任意应用里直接去掉当前剪贴板格式并粘贴，无需打开历史面板"),
                    slot: .clipboardPastePlain,
                    shortcut: $config.pastePlainShortcut
                )
                .settingsAnchor(.clipboardShortcuts)
            }

            Section(L("记录")) {
                Picker(L("最多保存"), selection: $config.maxItems) {
                    ForEach([50, 100, 200, 500, 1000], id: \.self) { Text(L("%ld 条", $0)).tag($0) }
                }
                .settingsAnchor(.maxItems)
                Picker(L("保留时间"), selection: retentionSelection) {
                    Text(L("不限")).tag(0)
                    Text(L("7 天")).tag(7)
                    Text(L("30 天")).tag(30)
                    Text(L("90 天")).tag(90)
                    Text(L("自定义…")).tag(-1)
                }
                .settingsAnchor(.clipboardMaxDays)
                if isCustomRetention {
                    LabeledContent(L("自定义保留天数")) {
                        HStack(spacing: 8) {
                            TextField(L("自定义保留天数"), value: customDaysValue, format: .number)
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 68)
                                .multilineTextAlignment(.trailing)
                                .monospacedDigit()
                            Stepper("", value: customDaysValue, in: 1...3650)
                                .labelsHidden()
                            Text(L("天"))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Toggle(isOn: $config.recordImages) {
                    Text(L("记录图片"))
                    Text(L("保存复制的图片和动图，在本机识别图中文字以便搜索"))
                }
                .settingsAnchor(.recordImages)
                Toggle(isOn: $config.keepDuplicates) {
                    Text(L("保留重复项"))
                    Text(L("每次复制单独记录一条，不再合并到已有条目"))
                }
                .settingsAnchor(.clipboardKeepDuplicates)
                Toggle(isOn: copySoundBinding) {
                    Text(L("复制提示音"))
                    Text(L("新复制的内容记入历史时播放轻柔提示音"))
                }
                .settingsAnchor(.clipboardCopySound)
                LabeledContent(L("已保存")) {
                    let pinned = store.items.filter(\.pinned).count
                    Text(pinned > 0 ? L("%ld 条，其中固定 %ld 条", store.items.count, pinned) : L("%ld 条", store.items.count))
                        .monospacedDigit()
                }
            }
            .disabled(!config.enabled)

            Section(L("粘贴与显示")) {
                Toggle(isOn: $config.pastePlainByDefault) {
                    Text(L("默认粘贴为纯文本"))
                    Text(L("普通粘贴去除字体和格式，Shift+Enter 保留原格式"))
                }
                .settingsAnchor(.clipboardPastePlain)
                Picker(L("单击条目"), selection: $config.clickAction) {
                    ForEach(ClipboardClickAction.allCases, id: \.self) { action in
                        Text(action.title).tag(action)
                    }
                }
                .settingsAnchor(.clipboardClickToPaste)
                Toggle(isOn: $config.pinnedFirst) {
                    Text(L("固定条目置顶"))
                    Text(L("关闭后按最新复制时间混排；搜索关键词时仍会将最多 3 条匹配的固定条目置顶显示"))
                }
                .settingsAnchor(.clipboardPinnedFirst)
                Toggle(isOn: $config.hoverPreview) {
                    Text(L("悬停预览"))
                    Text(L("鼠标停在条目上片刻后在侧边显示浮窗预览，可滚动或划词复制"))
                }
                .settingsAnchor(.clipboardHoverPreview)
                Toggle(isOn: $config.rowButtons) {
                    Text(L("显示行内快捷按钮"))
                    Text(L("关闭后隐藏条目右侧悬停按钮，仍可通过右键菜单和快捷键操作"))
                }
                .settingsAnchor(.clipboardRowButtons)
                Picker(L("面板打开位置"), selection: $config.openAt) {
                    ForEach(ClipboardOpenPosition.allCases, id: \.self) { position in
                        Text(position.title).tag(position)
                    }
                }
                .settingsAnchor(.clipboardOpenAt)
                if config.openAt != .last {
                    Toggle(isOn: $config.flipAbove) {
                        Text(L("底部空间不足时向上展开"))
                        Text(L("关闭后始终向下展开并贴边避让，搜索栏保持在顶部"))
                    }
                    .settingsAnchor(.clipboardFlipAbove)
                }
                Toggle(isOn: $config.keepPlaceOnPaste) {
                    Text(L("粘贴后保持位置"))
                    Text(L("从历史粘贴不再把条目顶到最前，并显示已粘贴标记"))
                }
                .settingsAnchor(.clipboardKeepPlace)
                Toggle(isOn: $config.openPinned) {
                    Text(L("打开时默认钉住窗口"))
                    Text(L("粘贴后不自动收起面板，适合连续填表；按 Esc 关闭"))
                }
                .settingsAnchor(.clipboardOpenPinned)
                Toggle(isOn: $config.restorePreview) {
                    Text(L("再次打开时恢复预览"))
                    Text(L("记住上次关闭面板时是否展开了侧边预览"))
                }
                .settingsAnchor(.clipboardRestorePreview)
            }
            .disabled(!config.enabled)

            ClipboardSyncSettingsSections(
                config: $config.sync,
                sync: sync,
                clipboardEnabled: config.enabled,
                onCopyInviteCode: onCopyInviteCode
            )

            Section {
                InfoRow(
                    symbol: "lock.shield",
                    title: config.sync.enabled ? L("仅在你的设备间端到端加密传输") : L("只保存在这台电脑上"),
                    detail: config.sync.enabled
                        ? L("不经过第三方服务器，不需要账号。密码管理器标记为隐藏的内容永远不会记录或同步。")
                        : L("不联网，不需要账号。密码管理器标记为隐藏的内容与排除应用都不会记录。")
                )
                .settingsAnchor(.clipboardPrivacy)
                ExcludedAppsEditor(
                    bundleIDs: $config.excludedApps,
                    title: L("不记录这些应用复制的内容"),
                    anchor: .clipboardExcludedApps
                )
                .disabled(!config.enabled)

                LabeledContent(L("备份与还原")) {
                    HStack(spacing: 8) {
                        Button(L("导出备份…"), action: exportBackup)
                            .nativeButtonHover()
                        Button(L("还原备份…"), action: restoreBackup)
                            .nativeButtonHover()
                    }
                }
                .settingsAnchor(.clipboardBackup)
                if let message = ui.backupMessage {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Button(L("在 Finder 中显示")) {
                        NSWorkspace.shared.activateFileViewerSelecting([store.directory])
                    }
                    .nativeButtonHover()
                    .settingsAnchor(.showInFinder)
                    Spacer()
                    Button(L("清空历史…"), role: .destructive, action: confirmClear)
                        .nativeButtonHover()
                        .disabled(store.items.allSatisfy(\.isProtected))
                        .settingsAnchor(.clearHistory)
                }
            } header: {
                Text(L("隐私与数据"))
            }
        }
    }

    private func shortcutRow(title: String, detail: String?, slot: ShortcutCatalog.Slot, shortcut: Binding<WinShortcut?>) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                ShortcutRecorder(shortcut: shortcut) { value in
                    ShortcutCatalog.validationMessage(
                        for: value,
                        slot: slot,
                        in: allConfig,
                        layout: FrontAppTracker.shared.keyboardLayout.get()
                    )
                }
                .fixedSize()
                .nativeButtonHover()
                if shortcut.wrappedValue != nil {
                    Button { shortcut.wrappedValue = nil } label: {
                        Image(systemName: "xmark").font(.caption.weight(.medium)).frame(width: 24, height: 24)
                    }
                    .buttonStyle(.chip())
                    .help(L("清除快捷键"))
                    .accessibilityLabel(L("清除快捷键"))
                }
            }
        } label: {
            Text(title)
            if let detail {
                Text(detail)
            }
        }
    }

    private func exportBackup() {
        store.saveNow()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = ClipboardBackup.defaultFileName()
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        let dir = store.directory
        Task {
            do {
                let summary = try await Task.detached(priority: .userInitiated) {
                    try ClipboardBackup.exportBackup(from: dir, to: dest)
                }.value
                ui.show(L("已导出备份（%ld 条记录）", summary.itemCount))
                NSWorkspace.shared.activateFileViewerSelecting([dest])
            } catch {
                ui.show(error.localizedDescription)
            }
        }
    }

    private func restoreBackup() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let src = panel.url else { return }
        let alert = NSAlert()
        alert.messageText = L("还原剪贴板备份？")
        alert.informativeText = L("当前的剪贴板历史和分组将被替换为备份里的内容。如需保留当前历史，请先导出备份。")
        alert.addButton(withTitle: L("还原")).hasDestructiveAction = true
        alert.addButton(withTitle: L("取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            do {
                let summary = try await onRestoreBackup(src)
                ui.show(L("已还原 %ld 条记录", summary.itemCount))
            } catch {
                ui.show(error.localizedDescription)
            }
        }
    }

    private func confirmClear() {
        let alert = NSAlert()
        alert.messageText = L("清空剪贴板历史？")
        alert.informativeText = L("固定和分组里的条目会保留。清空后不能恢复。")
        alert.addButton(withTitle: L("清空")).hasDestructiveAction = true
        alert.addButton(withTitle: L("取消"))
        if alert.runModal() == .alertFirstButtonReturn {
            store.clearUnpinned()
        }
    }
}

@MainActor
private final class ClipboardSettingsUIState: ObservableObject {
    @Published var backupMessage: String?
    @Published var editingCustomDays = false
    private var clearTask: Task<Void, Never>?

    func show(_ message: String) {
        clearTask?.cancel()
        backupMessage = message
        clearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled, self.backupMessage == message else { return }
            self.backupMessage = nil
        }
    }
}

// MARK: - 文件搜索

private struct FileSearchSettings: View {
    @Binding var config: FileSearchConfig
    @ObservedObject var index: FileIndex
    @ObservedObject var contentIndex: ContentIndex

    var body: some View {
        SearchableForm {
            Section {
                SettingsPageHeader(tab: .fileSearch, subtitle: L("连按两下 Ctrl 搜文件或系统功能。试试“耳机连不上”或“谁在占内存”。")) {
                    Toggle("", isOn: $config.enabled).labelsHidden()
                }
                .settingsAnchor(.fileSearchEnabled)
            }

            Section(L("使用")) {
                LabeledContent(L("呼出")) {
                    HStack(spacing: 10) {
                        Text(L("连按两下 Ctrl")).foregroundStyle(.secondary)
                        Button(L("现在试试")) {
                            NotificationCenter.default.post(name: .openFileSearch, object: nil)
                        }
                        .nativeButtonHover()
                    }
                }
                Picker(L("默认打开样式"), selection: $config.defaultOpenMode) {
                    ForEach(FileSearchOpenMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .settingsAnchor(.fileSearchOpenMode)
                Picker(L("打开时再按一次快捷键"), selection: $config.repeatShortcutAction) {
                    ForEach(FileSearchRepeatAction.allCases, id: \.self) { action in
                        Text(action.title).tag(action)
                    }
                }
                .settingsAnchor(.fileSearchRepeatShortcut)
                Toggle(isOn: $config.clearOnOpen) {
                    Text(L("每次呼出清空搜索框"))
                    Text(L("默认关闭：再次呼出会保留上次关键词（自动全选，直接打字即覆盖）、搜索范围与筛选条件"))
                }
                .settingsAnchor(.fileSearchClearOnOpen)
                InfoRow(
                    symbol: "keyboard",
                    title: L("Enter 打开，Ctrl+Enter 在访达中显示"),
                    detail: L("“项目 报价”或“~/Desktop 报告”可组合路径与关键词，引号可精确匹配空格。选中文件夹按 ⌘F 可搜索其中所有层级。")
                )
                InfoRow(
                    symbol: "line.3.horizontal.decrease",
                    title: L("按文件类型和名称筛选"),
                    detail: L("输入“报价 *.pdf !草稿”可筛出 PDF 并排除名称含“草稿”的项目。按 ⌘Y 快速查看选中项。")
                )
            }
            .disabled(!config.enabled)

            Section {
                LabeledContent(L("已收录")) {
                    HStack(spacing: 8) {
                        if index.isIndexing || index.isScanningDrives { ProgressView().controlSize(.small) }
                        Text(indexSummary).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                .settingsAnchor(.fileIndex)
                if !index.deniedFolders.isEmpty {
                    HStack(alignment: .firstTextBaseline) {
                        InfoRow(
                            symbol: "exclamationmark.triangle",
                            title: L("搜不到“%@”里的文件", index.deniedFolders.joined(separator: L("、"))),
                            detail: L("系统询问时选了“不允许”。到“隐私与安全性 → 文件与文件夹”里给 Mac顺 打开，再重新建立索引。")
                        )
                        Spacer()
                        Button(L("打开系统设置")) {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .nativeButtonHover()
                    }
                }
                HStack {
                    Spacer()
                    Button(L("重新建立索引")) { index.rebuild(ignoreDriveCache: true); index.pollNetworkLocations(forceRefresh: true) }
                        .nativeButtonHover()
                        .disabled(index.isIndexing || !config.activated)
                }
            } header: {
                Text(L("索引"))
            }
            .disabled(!config.enabled)

            Section {
                Toggle(isOn: $config.searchContents) {
                    Text(L("搜索文件内容"))
                    Text(L("文本、代码、配置、字幕，以及 Word、Excel、PowerPoint、PDF、RTF、EPUB 里的文字"))
                }
                .settingsAnchor(.fileContents)
                if config.searchContents {
                    Toggle(isOn: $config.searchImageText) {
                        Text(L("认图片里的文字"))
                        Text(L("截图、照片和扫描版 PDF 里的字也能搜到，在后台慢慢认，第一次要一会儿"))
                    }
                    .settingsAnchor(.imageText)
                    LabeledContent(L("已读取")) {
                        HStack(spacing: 8) {
                            if config.activated && contentIndex.pendingCount > 0 { ProgressView().controlSize(.small) }
                            Text(contentSummary).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    InfoRow(
                        symbol: "lock",
                        title: L("内容索引只保存在这台电脑上"),
                        detail: L("每个文件最多收录前 512 KB 文字，PDF 只读前 100 页；太大的文件、缓存文件夹和 iCloud 里还没下载的文件不读。关掉后索引会删除。")
                    )
                }
            } header: {
                Text(L("文件内容"))
            } footer: {
                Text(L("选“全部”或“内容”时，输入至少两个汉字或三个字母即可搜文件内容。按 Tab 切换搜索范围。"))
                    .settingsFooter()
            }
            .disabled(!config.enabled)

            Section {
                InfoRow(
                    symbol: "folder",
                    title: L("个人文件夹和应用程序"),
                    detail: L("点号开头的文件和文件夹只搜名称。外接硬盘索引会缓存到本地以免重启重扫，跳过个人资源库和应用包内部。")
                )
                Toggle(isOn: $config.includeExternalDrives) {
                    Text(L("包括外接硬盘"))
                    Text(L("在后台慢慢扫描，不影响搜索。不收录 Windows 的系统文件夹。"))
                }
                .settingsAnchor(.externalDrives)
                ForEach(config.indexedLocations) { location in
                    locationRow(location)
                }
                HStack {
                    Button(L("添加搜索目录…"), action: addLocation).nativeButtonHover()
                    Spacer()
                }
                .settingsAnchor(.indexedLocations)
            } header: {
                Text(L("搜索范围"))
            } footer: {
                Text(L("共享请先在访达连接。添加后可按文件名搜索，断开时会标记为离线。"))
                    .settingsFooter()
            }
            .disabled(!config.enabled)

            Section {
                if config.excludedFolders.isEmpty {
                    InfoRow(
                        symbol: "eye.slash",
                        title: L("暂无不搜索的文件夹"),
                        detail: L("在搜索结果上右键可选择“不再搜索此文件夹”或“不再搜索所在文件夹”，也可在这里手动添加。")
                    )
                } else {
                    ForEach(config.excludedFolders, id: \.self) { path in
                        excludedFolderRow(path)
                    }
                }
                HStack {
                    Button(L("添加排除目录…"), action: addExcludedFolder).nativeButtonHover()
                    Spacer()
                }
                .settingsAnchor(.fileSearchExcludedFolders)
            } header: {
                Text(L("不搜索的文件夹"))
            } footer: {
                Text(L("排除的文件夹不会出现在全局搜索结果和正文索引中；直接输入路径或主动进入该目录仍可浏览。"))
                    .settingsFooter()
            }
            .disabled(!config.enabled)
        }
    }

    private func excludedFolderRow(_ path: String) -> some View {
        let name = (path as NSString).lastPathComponent
        return HStack(spacing: 10) {
            Image(systemName: "eye.slash")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).lineLimit(1)
                Text((path as NSString).abbreviatingWithTildeInPath)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            }
            .help(path)
            Spacer(minLength: 8)
            Button {
                config.removeExcludedFolder(path)
            } label: {
                Image(systemName: "minus.circle").frame(width: 24, height: 22)
            }
            .buttonStyle(.chip())
            .accessibilityLabel(L("恢复搜索“%@”", name))
            .help(L("恢复搜索“%@”", name))
        }
    }

    private func addExcludedFolder() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.canCreateDirectories = false
        picker.prompt = L("排除此文件夹")
        guard picker.runModal() == .OK, let url = picker.url else { return }
        config.addExcludedFolder(url.path)
    }

    private func locationRow(_ location: FileSearchLocation) -> some View {
        let path = index.activePath(for: location)
        return HStack(spacing: 10) {
            Image(systemName: location.share == nil ? "folder" : "network")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(location.name).lineLimit(1)
                Text((path as NSString).abbreviatingWithTildeInPath)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            }
            .help(path)
            Spacer(minLength: 8)
            Text(index.locationStatuses[location.id]?.title ?? L("等待收录"))
                .font(.caption).foregroundStyle(.secondary)
            Button {
                config.indexedLocations.removeAll { $0.id == location.id }
            } label: {
                Image(systemName: "minus.circle").frame(width: 24, height: 22)
            }
            .buttonStyle(.chip())
            .accessibilityLabel(L("从搜索范围移除“%@”", location.name))
            .help(L("从搜索范围移除“%@”", location.name))
        }
    }

    private func addLocation() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.canCreateDirectories = false
        picker.prompt = L("选择文件夹")
        guard picker.runModal() == .OK, let url = picker.url else { return }
        guard let location = index.makeLocation(for: url.path) else {
            let alert = NSAlert()
            alert.messageText = L("请选择本机文件夹或已挂载的 SMB 共享")
            alert.addButton(withTitle: L("好"))
            alert.runModal()
            return
        }
        config.addIndexedLocation(location)
    }

    private var indexSummary: String {
        if index.isIndexing { return L("正在建立索引…") }
        if !config.activated || index.lastIndexed == nil { return L("第一次呼出时开始建立") }
        let count = L("%ld 个文件和文件夹", index.fileCount)
        return index.isScanningDrives ? L("%@，正在扫描外接硬盘…", count) : count
    }

    private var contentSummary: String {
        if !config.activated { return L("第一次呼出时开始读取") }
        let size = ByteCountFormatter.string(fromByteCount: contentIndex.diskSize, countStyle: .file)
        if contentIndex.pendingCount > 0 {
            return L("%ld 个文件，还有 %ld 个在读…", contentIndex.documentCount, contentIndex.pendingCount)
        }
        return L("%ld 个文件，占用 %@", contentIndex.documentCount, size)
    }
}

extension Notification.Name {
    /// 设置里点“现在试试”，打开文件搜索
    static let openFileSearch = Notification.Name("MacShun.openFileSearch")
    /// 设置里点“立即截图”，启动截图或取字
    static let startScreenCapture = Notification.Name("MacShun.startScreenCapture")
}

// MARK: - 分屏

/// 系统自带的拖动分屏开没开。设置页打开时、Mac顺 回到前台时刷新（用户可能刚在系统设置里改过）。
final class NativeTilingStatus: ObservableObject {
    static let shared = NativeTilingStatus()
    @Published private(set) var conflicting = NativeTiling.dragTilingEnabled

    private init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.refresh() }
    }

    #if DEBUG
    /// 截图用：假装系统的拖动分屏开着或关着
    static var preview: Bool?
    #endif

    func refresh() {
        var value = NativeTiling.dragTilingEnabled
        #if DEBUG
        if let preview = Self.preview { value = preview }
        #endif
        if value != conflicting { conflicting = value }
    }

    func disable() {
        NativeTiling.disableDragTiling()
        refresh()
    }
}

private struct WindowSettings: View {
    @Binding var config: WindowConfig
    @ObservedObject var tiling: NativeTilingStatus
    @EnvironmentObject private var selection: SettingsSelection

    var body: some View {
        SearchableForm {
            Section {
                SettingsPageHeader(tab: .window, subtitle: L("Win+方向键分屏，拖到屏幕边缘分屏，分好一半后帮你挑另一半")) {
                    Toggle("", isOn: $config.enabled).labelsHidden()
                }
                .settingsAnchor(.windowSnap)
            }

            Section(L("快捷键")) {
                shortcut("Win + ←  /  →", L("分到左半边、右半边"), L("再按一次移到隔壁屏幕，按反方向恢复原来的大小"))
                shortcut("Win + ↑", L("最大化"), L("分在半边时，变成上面的四分之一"))
                shortcut("Win + ↓", L("恢复、最小化"), L("分在半边时，变成下面的四分之一"))
                shortcut("Win + Shift + ←  /  →", L("移到另一块屏幕"), L("分好的照样分好，没分的放在差不多的位置"))
                shortcut("Win + Shift + ↑", L("拉到和屏幕一样高"), L("宽度和左右位置不变"))
            }
            .disabled(!config.enabled)

            Section {
                Toggle(isOn: $config.dragToSnap) {
                    Text(L("拖到屏幕边缘分屏"))
                    Text(L("拖到左右边分到半边，拖到上边最大化，拖到四个角分到四分之一；拖动分着屏的窗口，会恢复原来的大小"))
                    Text(L("多屏之间可直接拖动；在两屏交界附近停一下，出现预览后松开即可分屏"))
                }
                .settingsAnchor(.dragToSnap)
                if config.dragToSnap && tiling.conflicting {
                    // 详细说明和处理办法在“通用”里，和其他要处理的事放在一起
                    HStack(alignment: .firstTextBaseline) {
                        Label(L("系统自带的拖动分屏也开着"), systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Spacer()
                        Button(L("去“通用”里处理")) { selection.reveal(.tilingConflict, in: .general) }
                            .buttonStyle(.hoverLink)
                    }
                }
                Toggle(isOn: $config.snapAssist) {
                    Text(L("贴靠助手"))
                    Text(L("分好一半后，在另一半列出其他窗口，点一个就放进去；也可以用方向键和 Enter 选，Esc 跳过"))
                }
                .settingsAnchor(.snapAssist)
            } header: {
                Text(L("拖动和贴靠"))
            }
            .disabled(!config.enabled)
        }
        .onAppear { tiling.refresh() }
    }

    private func shortcut(_ keys: String, _ title: String, _ detail: String) -> some View {
        LabeledContent {
            Text(verbatim: keys)
                .font(.system(.callout, design: .rounded).weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.07)))
        } label: {
            Text(title)
            Text(detail)
        }
    }
}

// MARK: - 显示器

private struct DisplaySettings: View {
    @ObservedObject var model: DisplayScalingModel

    var body: some View {
        SearchableForm {
            Section {
                SettingsPageHeader(tab: .display, subtitle: L("每块屏幕单独设置缩放和刷新率，缩放像 Windows 那样按百分比选"))
            }

            if model.displays.isEmpty {
                Section {
                    Text(L("没有找到显示器")).foregroundStyle(.secondary)
                }
            }

            ForEach(Array(model.displays.enumerated()), id: \.element.id) { position, display in
                Section {
                    Picker(selection: selection(for: display)) {
                        if display.currentOption == nil {
                            Text(L("现在：看起来像 %@（不清晰）", Self.size(display.current.width, display.current.height)))
                                .tag(String?.none)
                        }
                        ForEach(display.options) { option in
                            Text(L("%ld%%（看起来像 %@）", option.percent, Self.size(option.mode.width, option.mode.height)))
                                .tag(Optional(option.id))
                        }
                    } label: {
                        Text(L("缩放"))
                        Text(L("越大，文字和图标越大"))
                    }
                    .settingsAnchor(position == 0 ? .displayScale : nil)
                    if display.refreshOptions.count > 1 {
                        Picker(selection: refreshSelection(for: display)) {
                            if display.currentRefresh == nil {
                                Text(verbatim: display.current.refreshRate > 0 ? DisplayScaling.label(forRefresh: display.current.refreshRate) : "—")
                                    .tag(String?.none)
                            }
                            ForEach(display.refreshOptions) { option in
                                Text(verbatim: option.label).tag(Optional(option.id))
                            }
                        } label: {
                            Text(L("刷新率"))
                            Text(L("越高，画面和鼠标越流畅"))
                        }
                        // 主显示器可能没有刷新率可选（例如内建屏幕），搜索时跳到第一个能选的
                        .settingsAnchor(position == model.displays.firstIndex(where: { $0.refreshOptions.count > 1 }) ? .refreshRate : nil)
                    }
                    LabeledContent(L("屏幕分辨率")) {
                        Group {
                            if display.refreshOptions.count == 1, let only = display.refreshOptions.first {
                                // 只有一个刷新率，不给选，顺便写在这里
                                Text(L("%@，%@", Self.size(display.nativeWidth, display.nativeHeight), only.label))
                            } else {
                                Text(verbatim: Self.size(display.nativeWidth, display.nativeHeight))
                            }
                        }
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    }
                } header: {
                    Text(display.isMain ? L("%@（主显示器）", display.name) : display.name)
                } footer: {
                    if display.isNonRetinaLimited {
                        Text(L("这块屏幕不是高分屏，macOS 只给它 100% 和 200% 两个清晰的档位，其他档位文字会发虚，所以没有列出。"))
                            .settingsFooter()
                    }
                }
            }

            Section {
                InfoRow(
                    symbol: "info.circle",
                    title: L("和系统设置里改分辨率、刷新率一样"),
                    detail: L("只列出文字清晰的档位。改动会一直保留，退出 Mac顺 也不会恢复。")
                )
            }
        }
        .onAppear { model.refresh() }
    }

    /// 分辨率不加千位分隔符：1920 × 1080
    private static func size(_ width: Int, _ height: Int) -> String { "\(width) × \(height)" }

    private func selection(for display: DisplayInfo) -> Binding<String?> {
        Binding(
            get: { display.currentOption?.id },
            set: { id in
                guard let option = display.options.first(where: { $0.id == id }) else { return }
                model.select(option, for: display)
            }
        )
    }

    private func refreshSelection(for display: DisplayInfo) -> Binding<String?> {
        Binding(
            get: { display.currentRefresh?.id },
            set: { id in
                guard let option = display.refreshOptions.first(where: { $0.id == id }) else { return }
                model.select(option, for: display)
            }
        )
    }
}

// MARK: - 通用

private struct GeneralSettings: View {
    @ObservedObject var configStore: ConfigStore
    @ObservedObject var state: AppState
    let clipboard: ClipboardController
    @ObservedObject var updater: Updater
    @ObservedObject var tiling: NativeTilingStatus
    @ObservedObject var menuBarHider: MenuBarHider
    /// 我们的拖动分屏开着
    let dragToSnap: Bool
    let shortcutConflicts: [ShortcutCatalog.Conflict]
    @EnvironmentObject private var selection: SettingsSelection
    @StateObject private var ui = GeneralSettingsUIState()
    @AppStorage(InstallReport.enabledKey) private var sendStats = true

    /// 还没授权的几项，按页面上的顺序
    private var missingPermissions: [PermissionKind] {
        PermissionKind.required.filter { !$0.isGranted(state) }
    }

    var body: some View {
        SearchableForm {
            Section {
                SettingsPageHeader(
                    tab: .general,
                    subtitle: state.allGood ? L("已经授权，Mac顺 正在工作") : L("还需要授权，Mac顺 才能工作")
                ) {
                    if missingPermissions.isEmpty {
                        Image(systemName: state.allGood ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .font(.title2)
                            .foregroundStyle(state.allGood ? .green : .orange)
                    } else {
                        // 一项一项带着用户去“系统设置”里打开，每开好一项自动进入下一项
                        Button(L("一键授权")) {
                            PermissionGuide.shared.start(missingPermissions, state: state)
                        }
                        .buttonStyle(.borderedProminent)
                        .nativeButtonHover()
                    }
                }
                .settingsAnchor(.grantAll)
            }

            Section {
                PermissionRow(
                    symbol: "accessibility",
                    // 和“系统设置”里的名字一致：macOS 27 起叫“设备控制和数据访问”
                    title: PermissionKind.accessibility.paneTitle,
                    detail: L("改写按键、粘贴、找到文字光标的位置"),
                    granted: state.accessibilityGranted,
                    request: { PermissionGuide.shared.start([.accessibility], state: state) }
                )
                .settingsAnchor(.accessibility)
                PermissionRow(
                    symbol: "keyboard",
                    title: L("输入监控"),
                    detail: PermissionKind.accessibilityCoversInputMonitoring
                        ? L("识别是哪个鼠标、哪把键盘在输入，随“%@”一起开启", PermissionKind.accessibility.paneTitle)
                        : L("识别是哪个鼠标、哪把键盘在输入"),
                    granted: state.inputMonitoringGranted,
                    // macOS 27：开了辅助功能就只差重启
                    actionTitle: PermissionKind.accessibilityCoversInputMonitoring && state.accessibilityGranted
                        ? L("重启生效") : L("去授权"),
                    request: { PermissionGuide.shared.start([.inputMonitoring], state: state) }
                )
                .settingsAnchor(.inputMonitoring)
                PasteboardPermissionRow(state: state)
                    .settingsAnchor(.pasteboardPermission)
                PermissionRow(
                    symbol: "internaldrive",
                    title: PermissionKind.fullDiskAccess.paneTitle,
                    detail: L("可选。把光标大小直接改进系统设置，授权后重新启动 Mac顺 生效"),
                    granted: state.fullDiskAccessGranted,
                    request: { PermissionGuide.shared.start([.fullDiskAccess], state: state) }
                )
                .settingsAnchor(.fullDiskAccess)
                if state.accessibilityGranted && !state.eventTapRunning {
                    Label(L("已经授权但还没生效，请重新启动 Mac顺。"), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            } header: {
                Text(L("权限"))
            } footer: {
                HStack(alignment: .firstTextBaseline) {
                    Text(L("在“系统设置 → 隐私与安全性”里打开 Mac顺 的开关，一般马上生效。"))
                        .settingsFooter()
                    Spacer()
                    Button(L("重新启动 Mac顺")) { AppState.relaunch() }
                        .buttonStyle(.hoverLink)
                        .font(.caption)
                        .settingsAnchor(.relaunch)
                }
            }

            Section {
                TilingConflictRow(tiling: tiling, dragToSnap: dragToSnap)
                    .settingsAnchor(.tilingConflict)
                ShortcutConflictRow(conflicts: shortcutConflicts) { tab, item in
                    selection.reveal(item, in: tab)
                }
                .settingsAnchor(.shortcutConflicts)
            } header: {
                Text(L("冲突检测"))
            }

            Section {
                LabeledContent(L("配置导入与导出")) {
                    HStack(spacing: 8) {
                        Button(L("导出配置…"), action: exportConfig)
                            .nativeButtonHover()
                        Button(L("导入配置…"), action: importConfig)
                            .nativeButtonHover()
                    }
                }
                .settingsAnchor(.configTransfer)

                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent {
                        HStack(spacing: 8) {
                            Button(L("复制摘要"), action: copyDiagnostics)
                                .nativeButtonHover()
                            Button(L("导出摘要…"), action: exportDiagnostics)
                                .nativeButtonHover()
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("脱敏排错摘要"))
                            Text(ui.degradedReasons.isEmpty
                                 ? L("后台运行正常 · 仅含计数与状态，不含路径、剪贴板正文和网络地址")
                                 : L("当前已触发后台自保护：%@", ui.degradedReasons.joined(separator: L("、"))))
                                .font(.callout)
                                .foregroundStyle(ui.degradedReasons.isEmpty ? Color.secondary : Color.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .settingsAnchor(.diagnosticsSummary)

                if let message = ui.transferMessage {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text(L("配置与排错"))
            } footer: {
                Text(L("导出覆盖键鼠、快捷键、搜索排除目录、截图模板、分屏、性能监控与剪贴板偏好，不含剪贴板历史正文、搜索记录和同步密钥。"))
                    .settingsFooter()
            }

            Section {
                Toggle(L("登录时自动启动"), isOn: Binding(
                    get: { state.launchAtLogin },
                    set: { state.setLaunchAtLogin($0) }
                ))
                .settingsAnchor(.launchAtLogin)
                Picker(L("语言"), selection: Binding(
                    get: { AppLanguage.current },
                    set: { language in
                        guard language != AppLanguage.current else { return }
                        language.apply()
                        AppState.relaunch(showSettings: true)
                    }
                )) {
                    ForEach(AppLanguage.allCases) { Text($0.title).tag($0) }
                }
                .settingsAnchor(.language)
            } footer: {
                Text(L("切换语言后 Mac顺 会自动重启。"))
                    .settingsFooter()
            }

            Section {
                Toggle(isOn: $configStore.config.menuBar.showAppIcon) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("显示 Mac顺 图标"))
                        Text(L("隐藏后可从“应用程序”或聚焦搜索再次打开 Mac顺 进入设置"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .settingsAnchor(.menuBarShowAppIcon)

                Toggle(isOn: $configStore.config.menuBar.foldIcons) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("折叠收纳菜单栏图标"))
                        Text(L("在菜单栏加入分隔线与折叠按钮；按住 ⌘ 将图标拖到分隔线左侧，点击按钮即可隐藏或展开"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .settingsAnchor(.menuBarFoldIcons)

                if configStore.config.menuBar.foldIcons {
                    Picker(L("展开后自动折叠"), selection: $configStore.config.menuBar.autoHideDelay) {
                        ForEach(MenuBarAutoHideDelay.allCases, id: \.self) { delay in
                            Text(delay.title).tag(delay)
                        }
                    }
                    .pickerStyle(.menu)
                    .settingsAnchor(.menuBarAutoHide)

                    LabeledContent(L("当前收纳状态")) {
                        Button(menuBarHider.isCollapsed ? L("展开图标") : L("立即折叠")) {
                            menuBarHider.toggleCollapsed()
                        }
                        .nativeButtonHover()
                    }

                    if menuBarHider.orderReversed {
                        Label(L("分隔线当前在折叠按钮右侧，请按住 ⌘ 将“|”拖到左侧后再折叠。"), systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                }
            } header: {
                Text(L("菜单栏"))
            } footer: {
                Text(L("右键折叠按钮可随时打开设置或退出。退出 Mac顺 时会自动恢复所有被折叠的菜单栏图标。"))
                    .settingsFooter()
            }

            Section {
                Toggle(L("发送匿名统计"), isOn: $sendStats)
                    .settingsAnchor(.stats)
            } footer: {
                Text(L("每天最多一次，只发送随机化的电脑标识（不可还原）、版本号、系统版本和芯片架构，用于统计用户数；不含文件、剪贴板或任何个人信息。"))
                    .settingsFooter()
            }

            Section {
                UpdateRow(updater: updater)
                    .settingsAnchor(.version)
                Toggle(L("自动检查更新"), isOn: $configStore.config.update.automatic)
                    .settingsAnchor(.autoUpdate)
            } header: {
                Text(L("更新"))
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("检查更新连接拾穗发布服务；下载安装包时经由加速镜像或 GitHub，安装前都会核对 SHA-256 和签名。不上传剪贴板、文件或其他个人内容。"))
                        .settingsFooter()
                    Text(L("Windows 是微软公司的商标，Mac 是苹果公司的商标。本程序与微软、苹果没有任何关联。"))
                        .settingsFooter()
                }
            }
        }
        .onAppear {
            tiling.refresh()
            refreshDiagnosticsStatus()
        }
    }

    private func captureDiagnosticsSnapshot() -> RuntimeDiagnostics.Snapshot {
        RuntimeDiagnostics.capture(
            config: configStore.config,
            state: state,
            tilingConflicting: tiling.conflicting,
            shortcutConflictCount: shortcutConflicts.count,
            clipboard: clipboard
        )
    }

    private func refreshDiagnosticsStatus() {
        ui.degradedReasons = captureDiagnosticsSnapshot().degradedReasons
    }

    private func copyDiagnostics() {
        let snapshot = captureDiagnosticsSnapshot()
        ui.degradedReasons = snapshot.degradedReasons
        let report = RuntimeDiagnostics.formatReport(snapshot)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        ui.show(L("已复制脱敏排错摘要"))
    }

    private func exportDiagnostics() {
        let snapshot = captureDiagnosticsSnapshot()
        ui.degradedReasons = snapshot.degradedReasons
        let report = RuntimeDiagnostics.formatReport(snapshot)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = RuntimeDiagnostics.defaultFileName()
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            try Data(report.utf8).write(to: dest, options: .atomic)
            ui.show(L("已导出脱敏排错摘要"))
            NSWorkspace.shared.activateFileViewerSelecting([dest])
        } catch {
            ui.show(error.localizedDescription)
        }
    }

    private func exportConfig() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = ConfigTransfer.defaultFileName()
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        let snapshot = configStore.config
        Task {
            do {
                let data = try await Task.detached(priority: .userInitiated) {
                    try ConfigTransfer.exportData(from: snapshot)
                }.value
                try data.write(to: dest, options: .atomic)
                ui.show(L("已导出配置文件"))
                NSWorkspace.shared.activateFileViewerSelecting([dest])
            } catch {
                ui.show(error.localizedDescription)
            }
        }
    }

    private func importConfig() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let src = panel.url else { return }
        let document: ConfigTransfer.Document
        do {
            document = try ConfigTransfer.load(from: src)
        } catch {
            ui.show(error.localizedDescription)
            return
        }
        let preview = ConfigTransfer.preview(of: document)
        let alert = NSAlert()
        alert.messageText = L("导入 Mac顺 配置？")
        alert.informativeText = L("将应用来自 Mac顺 %@ 的全局设置（含 %ld 组自定义快捷键、%ld 个排除目录、%ld 个排除应用）。剪贴板历史与跨设备配对信息不会受到影响。",
                                  preview.appVersion, preview.customShortcutCount, preview.excludedFolderCount, preview.excludedAppCount)
        alert.addButton(withTitle: L("导入"))
        alert.addButton(withTitle: L("取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        configStore.config = ConfigTransfer.mergedConfig(importing: document.config, into: configStore.config)
        ui.show(L("已导入并应用配置"))
    }
}

@MainActor
private final class GeneralSettingsUIState: ObservableObject {
    @Published var transferMessage: String?
    @Published var degradedReasons: [String] = []
    private var clearTask: Task<Void, Never>?

    func show(_ message: String) {
        clearTask?.cancel()
        transferMessage = message
        clearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled, self.transferMessage == message else { return }
            self.transferMessage = nil
        }
    }
}

/// 跨模块快捷键冲突巡检行：与系统分屏冲突行保持一致视觉语言。
private struct ShortcutConflictRow: View {
    let conflicts: [ShortcutCatalog.Conflict]
    let openSettings: (SettingsTab, SettingsItem.ID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "keyboard")
                    .font(.system(size: 15))
                    .foregroundStyle(conflicts.isEmpty ? Color.secondary : Color.orange)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("快捷键冲突检测"))
                    Text(conflicts.isEmpty
                         ? L("当前已设置的快捷键之间没有重复或遮挡")
                         : L("发现 %ld 处快捷键冲突或遮挡，建议调整以免快捷键失效", conflicts.count))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                if conflicts.isEmpty {
                    Label(L("没有冲突"), systemImage: "checkmark.circle.fill")
                        .labelStyle(.titleAndIcon)
                        .foregroundStyle(.green)
                        .font(.callout)
                } else {
                    Button(L("查看总览")) {
                        openSettings(.keyboard, .shortcutOverview)
                    }
                    .buttonStyle(.borderedProminent)
                    .nativeButtonHover()
                    .controlSize(.small)
                }
            }
            if !conflicts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(conflicts) { conflict in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Text(conflict.message)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button(L("去修改")) {
                                openSettings(conflict.tab, conflict.item)
                            }
                            .buttonStyle(.hoverLink)
                            .font(.callout)
                            .fixedSize()
                        }
                    }
                }
                .padding(.leading, 34)
            }
        }
    }
}

/// 版本号、检查结果和“检查更新”按钮。有新版本时按钮变成“更新到 x.y.z”，打开“软件更新”窗口
private struct UpdateRow: View {
    @ObservedObject var updater: Updater

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("版本 %@", AppVersion.display))
                status
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if updater.activity == .checking {
                ProgressView()
                    .controlSize(.small)
            } else if let release = updater.available {
                Button(L("更新到 %@", release.version)) { UpdateWindowController.shared.show(activate: true) }
                    .buttonStyle(.borderedProminent)
                    .nativeButtonHover()
                    .controlSize(.small)
            } else {
                Button(L("检查更新")) { updater.check(manual: true) }
                    .nativeButtonHover()
                    .controlSize(.small)
                    .disabled(updater.activity != .none)
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        if updater.activity == .checking {
            Text(L("正在检查更新…")).foregroundStyle(.secondary)
        } else if case .downloading = updater.activity {
            Text(L("正在下载新版本…")).foregroundStyle(.secondary)
        } else if updater.activity == .installing {
            Text(L("正在安装新版本…")).foregroundStyle(.secondary)
        } else if let release = updater.available {
            Text(L("有新版本 %@", release.version)).foregroundStyle(.tint)
        } else if let problem = updater.problem {
            Text(problem).foregroundStyle(.orange)
        } else if let date = updater.lastChecked {
            Text(L("已是最新版本 · %@检查", Self.relative(date))).foregroundStyle(.secondary)
        }
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = AppLanguage.uiLocale
        formatter.dateTimeStyle = .named
        return formatter
    }()

    /// “3 分钟前”“昨天”。一分钟内说“刚刚”
    private static func relative(_ date: Date) -> String {
        if Date().timeIntervalSince(date) < 60 { return L("刚刚") }
        return relativeFormatter.localizedString(for: date, relativeTo: Date())
    }
}

private struct PasteboardPermissionRow: View {
    @ObservedObject var state: AppState
    private var status: PasteboardAccess.Status { state.pasteboardAccess }

    var body: some View {
        PermissionRow(
            symbol: "doc.on.clipboard",
            title: L("读取剪贴板"),
            detail: status == .denied
                ? L("已被拒绝。请在“粘贴”设置里把 Mac顺 改成“始终允许”")
                : L("记录剪贴板历史，复制时不再每次弹出询问"),
            granted: status == .allowed,
            request: { PermissionGuide.shared.start([.pasteboard], state: state) }
        )
    }
}

private struct PermissionRow: View {
    let symbol: String
    let title: String
    let detail: String
    let granted: Bool
    var actionTitle = L("去授权")
    let request: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15))
                .foregroundStyle(granted ? Color.secondary : Color.orange)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if granted {
                Label(L("已授权"), systemImage: "checkmark.circle.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(.green)
                    .font(.callout)
            } else {
                Button(actionTitle, action: request)
                    .buttonStyle(.borderedProminent)
                    .nativeButtonHover()
                    .controlSize(.small)
            }
        }
    }
}

/// 系统自带的拖动分屏和我们的有没有冲突。样子和权限那几行一样：没问题打勾，有问题给按钮
private struct TilingConflictRow: View {
    @ObservedObject var tiling: NativeTilingStatus
    let dragToSnap: Bool

    private var conflicting: Bool { dragToSnap && tiling.conflicting }

    private var detail: String {
        if conflicting {
            L("和 Mac顺 的“拖到屏幕边缘分屏”会打架：现在拖动时用的是系统的，不会弹出贴靠助手。关掉系统的就好，Win+方向键不受影响。")
        } else if tiling.conflicting {
            L("系统的开着，Mac顺 的“拖到屏幕边缘分屏”没开，拖动时用系统的")
        } else {
            L("系统的已经关掉，拖到屏幕边缘时用 Mac顺 的")
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "rectangle.split.2x1")
                .font(.system(size: 15))
                .foregroundStyle(conflicting ? Color.orange : Color.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("系统自带的拖动分屏"))
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if conflicting {
                VStack(alignment: .trailing, spacing: 6) {
                    Button(L("关掉系统的")) { tiling.disable() }
                        .buttonStyle(.borderedProminent)
                        .nativeButtonHover()
                        .controlSize(.small)
                    Button(L("打开系统设置")) { NativeTiling.openSystemSettings() }
                        .buttonStyle(.hoverLink)
                        .font(.callout)
                }
            } else {
                Label(L("没有冲突"), systemImage: "checkmark.circle.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(.green)
                    .font(.callout)
            }
        }
    }
}
