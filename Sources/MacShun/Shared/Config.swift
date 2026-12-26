// SPDX-License-Identifier: MIT

import Combine
import Foundation

/// 键盘的布局，看紧挨空格键左边的键发出什么（K8）。
enum KeyboardLayoutKind: String, Codable, CaseIterable, Identifiable {
    /// 那个键发出 ⌥：普通模式的 Windows 键盘。Ctrl 键 = control，Win 键 = command，Alt 键 = option。
    case windows
    /// 那个键发出 ⌘：Mac 键盘，或切到 Mac 模式的 Windows 键盘。
    /// 按位置对应：control = Ctrl，option = Win，command（紧挨空格）= Alt。
    case mac

    var id: String { rawValue }
}

struct KeyboardConfig: Codable, Equatable {
    var enabled = true
    var layout: KeyboardLayoutKind = .windows
    /// K1：Ctrl 组合键按 Windows 习惯执行复制、粘贴等操作。
    var ctrlAsCommand = true
    /// K2：Home/End、Ctrl+方向键和 Ctrl+删除键。
    var textNavigation = true
    /// K3：Alt+Tab、Alt+F4、Win+E/D/L/S
    var systemShortcuts = true
    /// K4：Finder 里的剪切移动、F2、Enter、Delete、Backspace
    var finderShortcuts = true
    var captureShortcut: WinShortcut?
    var captureTextShortcut: WinShortcut?
    /// 每把键盘的布局，键是 InputDevice.key。没识别过的键盘用上面的 `layout`。
    var layouts: [String: KeyboardLayoutKind] = [:]
    /// 从按法自动学习键盘的 Win/Mac 模式（见 LayoutInference）
    var autoDetectLayout = true
    /// 用户自己加的“不改写按键”的应用（应用标识）。内置名单见 AppCatalog。
    var excludedApps: [String] = []

    init() {}

    /// 某把键盘用哪种布局：学到过的按记录；苹果键盘一定是 ⌘ 紧挨空格；其他用默认值。
    func layout(for device: InputDevice?) -> KeyboardLayoutKind {
        guard let device else { return layout }
        if let known = layouts[device.key] { return known }
        return device.isApple ? .mac : layout
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = KeyboardConfig()
        enabled = c.value(.enabled, default: d.enabled)
        layout = c.value(.layout, default: d.layout)
        ctrlAsCommand = c.value(.ctrlAsCommand, default: d.ctrlAsCommand)
        textNavigation = c.value(.textNavigation, default: d.textNavigation)
        systemShortcuts = c.value(.systemShortcuts, default: d.systemShortcuts)
        finderShortcuts = c.value(.finderShortcuts, default: d.finderShortcuts)
        captureShortcut = try? c.decodeIfPresent(WinShortcut.self, forKey: .captureShortcut)
        captureTextShortcut = try? c.decodeIfPresent(WinShortcut.self, forKey: .captureTextShortcut)
        layouts = c.value(.layouts, default: d.layouts)
        autoDetectLayout = c.value(.autoDetectLayout, default: d.autoDetectLayout)
        excludedApps = c.value(.excludedApps, default: d.excludedApps)
    }
}

/// 一个鼠标的设置（M1–M3）。
struct MouseDeviceSettings: Codable, Equatable {
    /// M1：指针没有加速
    var linearPointer = true
    /// M1：指针速度，指针移动距离是鼠标移动计数的几倍（只在没有加速时有效）。
    /// nil 表示和“系统设置 → 鼠标 → 跟踪速度”一样。
    var pointerSpeed: Double?
    /// M2：滚轮方向和 Windows 一致
    var windowsScrollDirection = true
    /// M3：滚轮按行滚动，没有滚动加速
    var linearScroll = true
    /// M3：每格滚动的行数，Windows 默认 3 行
    var scrollLines = 3

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MouseDeviceSettings()
        linearPointer = c.value(.linearPointer, default: d.linearPointer)
        pointerSpeed = c.value(.pointerSpeed, default: d.pointerSpeed).map(PointerSpeed.clamp)
        windowsScrollDirection = c.value(.windowsScrollDirection, default: d.windowsScrollDirection)
        linearScroll = c.value(.linearScroll, default: d.linearScroll)
        scrollLines = min(max(c.value(.scrollLines, default: d.scrollLines), 1), 20)
    }
}

/// 指针速度滑块的档位。系统设置最快是 3 倍，这里放到 8 倍，给低 DPI 的鼠标留余地。
enum PointerSpeed {
    static let steps: [Double] = [0.25, 0.375, 0.5, 0.625, 0.75, 0.875, 1, 1.25, 1.5, 1.75, 2, 2.5, 3, 3.5, 4, 5, 6, 8]

    static func clamp(_ value: Double) -> Double {
        min(max(value, steps[0]), steps[steps.count - 1])
    }

    /// 最接近的档位。
    static func nearestStep(to value: Double) -> Int {
        steps.indices.min { abs(steps[$0] - value) < abs(steps[$1] - value) } ?? 0
    }

    /// 界面上显示的倍数，例如 “1.5 倍”。
    static func describe(_ value: Double) -> String {
        let text = String(format: "%.3f", value)
            .replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\.$", with: "", options: .regularExpression)
        return L("%@ 倍", text)
    }
}

struct MouseConfig: Codable, Equatable {
    var enabled = true
    /// 没有单独设置过的鼠标使用这一组设置。
    var defaults = MouseDeviceSettings()
    /// 按设备单独的设置，键是 InputDevice.key。
    var devices: [String: MouseDeviceSettings] = [:]
    /// M4：侧键（第 4 键后退键、第 5 键前进键）做什么
    var backButton = SideButtonSetting(.back)
    var forwardButton = SideButtonSetting(.forward)
    /// M5：Ctrl+滚轮缩放
    var ctrlWheelZoom = true
    /// M6：光标大小，1 到 4 倍。nil 表示和“系统设置 → 辅助功能 → 显示 → 指针大小”一样。
    var cursorScale: Double?

    func settings(forDevice key: String?) -> MouseDeviceSettings {
        guard let key, let s = devices[key] else { return defaults }
        return s
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MouseConfig()
        enabled = c.value(.enabled, default: d.enabled)
        defaults = c.value(.defaults, default: d.defaults)
        devices = c.value(.devices, default: d.devices)
        backButton = c.value(.backButton, default: d.backButton)
        forwardButton = c.value(.forwardButton, default: d.forwardButton)
        // 以前只有一个“侧键前进、后退”开关，关掉的人两个侧键都不处理
        if !c.contains(.backButton), let legacy = try? decoder.container(keyedBy: LegacyKeys.self),
           (try? legacy.decode(Bool.self, forKey: .sideButtons)) == false {
            backButton = SideButtonSetting(.none)
            forwardButton = SideButtonSetting(.none)
        }
        ctrlWheelZoom = c.value(.ctrlWheelZoom, default: d.ctrlWheelZoom)
        cursorScale = c.value(.cursorScale, default: d.cursorScale).map {
            min(max($0, CursorSizeController.range.lowerBound), CursorSizeController.range.upperBound)
        }
    }

    private enum LegacyKeys: String, CodingKey {
        case sideButtons
    }
}

struct ClipboardSyncConfig: Codable, Equatable {
    /// 默认关闭，不开启时不初始化任何网络监听或局域网发现。
    var enabled = false
    /// 本机显示名称，留空时使用系统电脑名称。
    var deviceName = ""
    var syncText = true
    var syncImages = true
    var syncFiles = true
    /// 收到其他设备内容后自动写入本机系统剪贴板；关闭时仅加入剪贴板历史。
    var autoWritePasteboard = true
    /// 收到远端文件清单时在屏幕右上角弹出不抢焦点的轻量接收提示。
    var notifyIncomingFiles = true
    /// 开启共享后默认允许局域网或手动地址的设备发起 6 位码配对（仍需手动核对确认，内置频控）。
    var allowPairingRequests = true
    /// 小于等于该体积（MB）的远端文件自动后台预取并写入剪贴板；默认 0 表示仅手动接收。
    var autoDownloadFileLimitMB = 0
    /// 接收文件缓存上限（MB），超限时按最久未使用自动清理。
    var maxCacheMB = 2048
    /// 监听的 TCP 端口（默认 37219；0 表示自动分配）。
    var listenPort: UInt16 = SyncProtocol.defaultTCPPort
    /// 手动添加的对端地址（`IP:端口` 或主机名），便于 Tailscale / 跨网段直连。
    var manualPeers: [String] = []
    /// 按设备 ID 单独覆盖是否自动写入系统剪贴板。
    var deviceAutoWriteOverrides: [String: Bool] = [:]

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ClipboardSyncConfig()
        enabled = c.value(.enabled, default: d.enabled)
        deviceName = c.value(.deviceName, default: d.deviceName)
        syncText = c.value(.syncText, default: d.syncText)
        syncImages = c.value(.syncImages, default: d.syncImages)
        syncFiles = c.value(.syncFiles, default: d.syncFiles)
        autoWritePasteboard = c.value(.autoWritePasteboard, default: d.autoWritePasteboard)
        notifyIncomingFiles = c.value(.notifyIncomingFiles, default: d.notifyIncomingFiles)
        allowPairingRequests = c.value(.allowPairingRequests, default: d.allowPairingRequests)
        autoDownloadFileLimitMB = min(max(c.value(.autoDownloadFileLimitMB, default: d.autoDownloadFileLimitMB), 0), 500)
        maxCacheMB = min(max(c.value(.maxCacheMB, default: d.maxCacheMB), 128), 20_480)
        listenPort = c.value(.listenPort, default: d.listenPort)
        manualPeers = c.value(.manualPeers, default: d.manualPeers)
        deviceAutoWriteOverrides = c.value(.deviceAutoWriteOverrides, default: d.deviceAutoWriteOverrides)
    }
}

enum ClipboardBatchSeparator: String, Codable, CaseIterable {
    case newline, space, comma, tab, none

    var value: String {
        switch self {
        case .newline: "\n"
        case .space: " "
        case .comma: ", "
        case .tab: "\t"
        case .none: ""
        }
    }

    var title: String {
        switch self {
        case .newline: L("换行")
        case .space: L("空格")
        case .comma: L("逗号")
        case .tab: "Tab"
        case .none: L("不分隔")
        }
    }

    var next: Self {
        let all = Self.allCases
        let idx = all.firstIndex(of: self) ?? 0
        return all[(idx + 1) % all.count]
    }
}

enum ClipboardClickAction: String, Codable, CaseIterable {
    case selectOnly, preview, copy, paste

    var title: String {
        switch self {
        case .selectOnly: L("仅选中（双击粘贴）")
        case .preview: L("打开或关闭预览")
        case .copy: L("复制到剪贴板")
        case .paste: L("直接粘贴")
        }
    }
}

enum ClipboardOpenPosition: String, Codable, CaseIterable {
    case caret, pointer, last

    var title: String {
        switch self {
        case .caret: L("跟随输入光标")
        case .pointer: L("跟随鼠标指针")
        case .last: L("记住上次位置")
        }
    }
}

struct ClipboardConfig: Codable, Equatable {
    var enabled = true
    /// 最多保存多少条（固定与分组内的条目不算在内）。
    var maxItems = 200
    /// 最多保留多少天（0 表示不限；固定与分组内的条目不过期）。
    var maxDays = 0
    var recordImages = true
    /// 开启后每次复制单独成条（0.5 秒内的连续同内容写操作仍自动去抖）。
    var keepDuplicates = false
    /// 记录新复制内容时播放轻柔提示音。
    var copySound = false
    /// 默认以纯文本粘贴（Shift+Enter 反过来保留格式粘贴）。
    var pastePlainByDefault = false
    /// 单击列表条目的行为（默认仅选中，双击粘贴）。
    var clickAction: ClipboardClickAction = .selectOnly
    /// 兼容旧配置字段与调用方。
    var clickToPaste: Bool {
        get { clickAction == .paste }
        set { clickAction = newValue ? .paste : .selectOnly }
    }
    /// 鼠标悬停条目片刻后在侧边显示浮窗预览。
    var hoverPreview = true
    /// 鼠标悬停或选中条目时显示右侧快捷操作按钮。
    var rowButtons = true
    /// 列表是否默认将固定条目置顶；关闭后按时间混排，关键词搜索时仍临时置顶最多 3 条匹配固定项。
    var pinnedFirst = true
    /// 面板打开时的默认位置。
    var openAt: ClipboardOpenPosition = .caret
    /// 底部空间不足时向上展开（搜索栏贴底）；关闭后始终向下展开并贴边避让。
    var flipAbove = true
    /// 从历史粘贴后不将条目移到最前，并在条目上显示已粘贴标记。
    var keepPlaceOnPaste = false
    /// 打开剪贴板面板时默认钉住窗口，方便连续粘贴。
    var openPinned = false
    /// 再次打开剪贴板面板时恢复上次侧边预览状态。
    var restorePreview = false
    /// 自定义呼出剪贴板快捷键（留空时沿用默认 ⌥V / Win+V）。
    var openShortcut: WinShortcut?
    /// 全局纯文本粘贴快捷键（任意应用直接去除当前剪贴板格式并粘贴）。
    var pastePlainShortcut: WinShortcut?
    /// 不记录这些应用复制的内容（bundleID 列表）。
    var excludedApps: [String] = []
    /// 多选文字合并粘贴时的分隔符。
    var batchSeparator: ClipboardBatchSeparator = .newline
    /// 打开面板时默认显示的分类/分组标识（"all" / "text" / "links" / "images" / "files" / "pinned" / "last" / "group:<uuid>"）。
    var defaultOpenFilter = "all"
    var sync = ClipboardSyncConfig()

    private enum LegacyCodingKeys: String, CodingKey {
        case clickToPaste
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ClipboardConfig()
        enabled = c.value(.enabled, default: d.enabled)
        maxItems = min(max(c.value(.maxItems, default: d.maxItems), 10), 1000)
        maxDays = min(max(c.value(.maxDays, default: d.maxDays), 0), 3650)
        recordImages = c.value(.recordImages, default: d.recordImages)
        keepDuplicates = c.value(.keepDuplicates, default: d.keepDuplicates)
        copySound = c.value(.copySound, default: d.copySound)
        pastePlainByDefault = c.value(.pastePlainByDefault, default: d.pastePlainByDefault)
        if let decoded = try? c.decodeIfPresent(ClipboardClickAction.self, forKey: .clickAction) {
            clickAction = decoded
        } else if let legacy = try? decoder.container(keyedBy: LegacyCodingKeys.self),
                  legacy.value(.clickToPaste, default: false) {
            clickAction = .paste
        } else {
            clickAction = d.clickAction
        }
        hoverPreview = c.value(.hoverPreview, default: d.hoverPreview)
        rowButtons = c.value(.rowButtons, default: d.rowButtons)
        pinnedFirst = c.value(.pinnedFirst, default: d.pinnedFirst)
        openAt = c.value(.openAt, default: d.openAt)
        flipAbove = c.value(.flipAbove, default: d.flipAbove)
        keepPlaceOnPaste = c.value(.keepPlaceOnPaste, default: d.keepPlaceOnPaste)
        openPinned = c.value(.openPinned, default: d.openPinned)
        restorePreview = c.value(.restorePreview, default: d.restorePreview)
        openShortcut = try? c.decodeIfPresent(WinShortcut.self, forKey: .openShortcut)
        pastePlainShortcut = try? c.decodeIfPresent(WinShortcut.self, forKey: .pastePlainShortcut)
        excludedApps = c.value(.excludedApps, default: d.excludedApps)
        batchSeparator = c.value(.batchSeparator, default: d.batchSeparator)
        defaultOpenFilter = c.value(.defaultOpenFilter, default: d.defaultOpenFilter)
        sync = c.value(.sync, default: d.sync)
    }
}

enum FileSearchOpenMode: String, Codable, CaseIterable {
    case compact, panel

    var title: String {
        switch self {
        case .compact: L("紧凑搜索栏")
        case .panel: L("展开面板")
        }
    }
}

enum FileSearchRepeatAction: String, Codable, CaseIterable {
    case keep, expandPanel, close

    var title: String {
        switch self {
        case .keep: L("保持打开并聚焦")
        case .expandPanel: L("展开或收起面板")
        case .close: L("关闭搜索")
        }
    }
}

struct FileSearchConfig: Codable, Equatable {
    /// F1：连按两下 Ctrl 呼出文件搜索
    var enabled = true
    /// 用过一次文件搜索之后才在启动时建立索引：第一次扫描“桌面”“文稿”“下载”时系统会询问权限，
    /// 放在用户自己打开文件搜索的时候问，而不是一启动就弹出来。
    var activated = false
    /// 也搜索外接硬盘
    var includeExternalDrives = true
    var indexedLocations: [FileSearchLocation] = []
    /// 不再搜索的文件夹路径（标准路径）。全局搜索和内容索引都会跳过，主动进入或输入具体路径时仍可访问。
    var excludedFolders: [String] = []
    /// 呼出文件搜索时的默认形态（紧凑搜索栏 / 展开面板）。
    var defaultOpenMode: FileSearchOpenMode = .compact
    /// 每次重新呼出文件搜索时清空上次输入；默认关闭，再次呼出保留上次关键词（全选可立即覆盖）、范围与筛选。
    var clearOnOpen = false
    /// 搜索框已经打开时再次连按两下 Ctrl 的动作。
    var repeatShortcutAction: FileSearchRepeatAction = .keep
    /// F2：也按文件内容搜（文本、代码、Word、Excel、PowerPoint、PDF、RTF、EPUB）
    var searchContents = true
    /// 也认图片（截图、照片）和扫描版 PDF 里的文字
    var searchImageText = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = FileSearchConfig()
        enabled = c.value(.enabled, default: d.enabled)
        activated = c.value(.activated, default: d.activated)
        includeExternalDrives = c.value(.includeExternalDrives, default: d.includeExternalDrives)
        indexedLocations = c.value(.indexedLocations, default: d.indexedLocations)
        excludedFolders = c.value(.excludedFolders, default: d.excludedFolders)
        defaultOpenMode = c.value(.defaultOpenMode, default: d.defaultOpenMode)
        clearOnOpen = c.value(.clearOnOpen, default: d.clearOnOpen)
        repeatShortcutAction = c.value(.repeatShortcutAction, default: d.repeatShortcutAction)
        searchContents = c.value(.searchContents, default: d.searchContents)
        searchImageText = c.value(.searchImageText, default: d.searchImageText)
    }

    mutating func addIndexedLocation(_ location: FileSearchLocation) {
        guard !indexedLocations.contains(where: { $0.matches(location) }) else { return }
        indexedLocations.append(location)
    }

    @discardableResult
    mutating func addExcludedFolder(_ path: String) -> Bool {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        guard normalized != "/", normalized != home, !excludedFolders.contains(normalized) else { return false }
        excludedFolders.append(normalized)
        return true
    }

    mutating func removeExcludedFolder(_ path: String) {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        excludedFolders.removeAll { $0 == normalized || $0 == path }
    }
}

struct WindowConfig: Codable, Equatable {
    /// W1：Win+方向键分屏
    var enabled = true
    /// W2：拖到屏幕边缘分屏（系统自带的拖动分屏开着时不生效）
    var dragToSnap = true
    /// W3：分好一半后在另一半列出其他窗口（贴靠助手）
    var snapAssist = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = WindowConfig()
        enabled = c.value(.enabled, default: d.enabled)
        dragToSnap = c.value(.dragToSnap, default: d.dragToSnap)
        snapAssist = c.value(.snapAssist, default: d.snapAssist)
    }
}

struct UpdateConfig: Codable, Equatable {
    /// 定期到 GitHub 看有没有新版本（见 Updater）
    var automatic = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        automatic = c.value(.automatic, default: UpdateConfig().automatic)
    }
}

enum PerformanceMenuBarStyle: String, Codable, CaseIterable {
    case text, icons, trend

    var title: String {
        switch self {
        case .text: L("文字读数")
        case .icons: L("纯图标仪表")
        case .trend: L("折线走势")
        }
    }
}

enum PerformanceRefreshInterval: Int, Codable, CaseIterable {
    case twoSeconds = 2
    case fiveSeconds = 5
    case tenSeconds = 10

    var title: String {
        switch self {
        case .twoSeconds: L("每 2 秒")
        case .fiveSeconds: L("每 5 秒")
        case .tenSeconds: L("每 10 秒")
        }
    }
}

enum MenuBarAutoHideDelay: Int, Codable, CaseIterable {
    case off = 0
    case fiveSeconds = 5
    case tenSeconds = 10
    case fifteenSeconds = 15
    case thirtySeconds = 30

    var title: String {
        switch self {
        case .off: L("关闭")
        case .fiveSeconds: L("5 秒后")
        case .tenSeconds: L("10 秒后")
        case .fifteenSeconds: L("15 秒后")
        case .thirtySeconds: L("30 秒后")
        }
    }
}

struct MenuBarConfig: Codable, Equatable {
    /// 是否在菜单栏显示 Mac顺 图标（隐藏后可再次打开 Mac顺 应用以进入设置）。
    var showAppIcon = true
    /// 是否在菜单栏启用图标折叠收纳（类似 Windows 任务栏托盘折叠）。
    var foldIcons = false
    /// 展开已收纳的菜单栏图标后是否自动重新折叠。
    var autoHideDelay: MenuBarAutoHideDelay = .tenSeconds

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MenuBarConfig()
        showAppIcon = c.value(.showAppIcon, default: d.showAppIcon)
        foldIcons = c.value(.foldIcons, default: d.foldIcons)
        autoHideDelay = c.value(.autoHideDelay, default: d.autoHideDelay)
    }
}

struct PerformanceConfig: Codable, Equatable {
    /// 仅包含影响菜单栏渲染外观的配置项（不含刷新间隔），避免调整采样周期时触发多余重绘。
    struct VisualSignature: Equatable {
        let enabled: Bool
        let cpu: Bool
        let gpu: Bool
        let memory: Bool
        let temperature: Bool
        let network: Bool
        let menuBarStyle: PerformanceMenuBarStyle
        let combineProcessors: Bool
    }

    var enabled = true
    var cpu = true
    var gpu = false
    var memory = true
    var temperature = false
    var network = false
    var menuBarStyle: PerformanceMenuBarStyle = .text
    var combineProcessors = true
    var refreshInterval: PerformanceRefreshInterval = .fiveSeconds

    var visualSignature: VisualSignature {
        VisualSignature(
            enabled: enabled,
            cpu: cpu,
            gpu: gpu,
            memory: memory,
            temperature: temperature,
            network: network,
            menuBarStyle: menuBarStyle,
            combineProcessors: combineProcessors
        )
    }

    var metrics: [PerformanceMetric] {
        PerformanceMetric.allCases.filter { metric in
            switch metric {
            case .cpu: cpu
            case .gpu: gpu
            case .memory: memory
            case .temperature: temperature
            case .network: network
            }
        }
    }

    var isActive: Bool { enabled && !metrics.isEmpty }
    var canCombineProcessors: Bool { menuBarStyle != .text && cpu && gpu }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = PerformanceConfig()
        enabled = c.value(.enabled, default: d.enabled)
        cpu = c.value(.cpu, default: d.cpu)
        gpu = c.value(.gpu, default: d.gpu)
        memory = c.value(.memory, default: d.memory)
        temperature = c.value(.temperature, default: d.temperature)
        network = c.value(.network, default: d.network)
        menuBarStyle = c.value(.menuBarStyle, default: d.menuBarStyle)
        combineProcessors = c.value(.combineProcessors, default: d.combineProcessors)
        refreshInterval = c.value(.refreshInterval, default: d.refreshInterval)
    }
}

struct CaptureConfig: Codable, Equatable {
    /// 截图默认保存目录（留空时 ⌘S 打开“另存为”对话框；设置后 ⌘S 静默保存，⇧⌘S 另存为）。
    var saveDirectory = ""
    /// 保存文件名模板（留空使用默认“截图 {yyyy}-{MM}-{dd} {HH}.{mm}.{ss}”）。
    var filenameTemplate = ""
    /// 截图默认包含鼠标指针（截图期间可按 M 临时开关而不改动此设置）。
    var includeCursor = false
    var autoSave = false
    /// 截图复制或保存成功时播放轻微快门音。
    var shutterSound = false
    /// 悬停自动识别框的平滑弹簧过渡动画。
    var hoverAnimation = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CaptureConfig()
        saveDirectory = c.value(.saveDirectory, default: d.saveDirectory)
        filenameTemplate = c.value(.filenameTemplate, default: d.filenameTemplate)
        autoSave = c.value(.autoSave, default: d.autoSave)
        includeCursor = c.value(.includeCursor, default: d.includeCursor)
        shutterSound = c.value(.shutterSound, default: d.shutterSound)
        hoverAnimation = c.value(.hoverAnimation, default: d.hoverAnimation)
    }
}

enum InputSourceFallbackMode: String, Codable, CaseIterable, Identifiable {
    /// 未设置规则的应用保持当前输入法不动。
    case keepCurrent
    /// 记住每个未设置规则的应用上次使用的输入法，再次切回时自动恢复。
    case rememberLast
    /// 未设置规则的应用一律切到指定的默认输入法。
    case useDefault

    var id: String { rawValue }

    var title: String {
        switch self {
        case .keepCurrent: L("保持当前")
        case .rememberLast: L("记住各应用上次")
        case .useDefault: L("切到默认输入法")
        }
    }
}

struct AppInputSourceRule: Codable, Equatable, Identifiable {
    /// 应用的 Bundle ID（如 com.apple.Terminal）。
    var bundleID: String
    /// 目标输入源 ID（如 com.apple.keylayout.ABC）。
    var sourceID: String
    /// 添加或更新时的输入源显示名快照，输入法被停用或移除时用于界面友好显示。
    var sourceName: String = ""

    var id: String { bundleID }

    init(bundleID: String, sourceID: String, sourceName: String = "") {
        self.bundleID = bundleID
        self.sourceID = sourceID
        self.sourceName = sourceName
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bundleID = c.value(.bundleID, default: "")
        sourceID = c.value(.sourceID, default: "")
        sourceName = c.value(.sourceName, default: "")
    }
}

struct InputSourceConfig: Codable, Equatable {
    /// 是否启用按应用自动切换默认输入法（独立于“快捷键像 Windows”，不需要额外系统权限）。
    var enabled = false
    /// 切换输入法时在屏幕下方短暂显示轻量胶囊提示。
    var showIndicator = true
    /// 未单独配置规则的应用如何处理。
    var fallbackMode: InputSourceFallbackMode = .keepCurrent
    /// `fallbackMode == .useDefault` 时使用的目标输入源 ID。
    var defaultSourceID: String?
    /// `defaultSourceID` 的显示名快照。
    var defaultSourceName: String = ""
    /// 按应用指定的默认输入法列表（保留用户添加顺序，bundleID 唯一）。
    var rules: [AppInputSourceRule] = []

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = InputSourceConfig()
        enabled = c.value(.enabled, default: d.enabled)
        showIndicator = c.value(.showIndicator, default: d.showIndicator)
        fallbackMode = c.value(.fallbackMode, default: d.fallbackMode)
        if let rawDefault = try? c.decodeIfPresent(String.self, forKey: .defaultSourceID) {
            let trimmed = rawDefault.trimmingCharacters(in: .whitespacesAndNewlines)
            defaultSourceID = trimmed.isEmpty ? nil : trimmed
        } else {
            defaultSourceID = d.defaultSourceID
        }
        let trimmedDefaultName = c.value(.defaultSourceName, default: d.defaultSourceName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        defaultSourceName = defaultSourceID == nil ? "" : trimmedDefaultName
        rules = Self.normalizedRules(c.value(.rules, default: d.rules))
    }

    func rule(for bundleID: String) -> AppInputSourceRule? {
        rules.first { $0.bundleID == bundleID }
    }

    mutating func setRule(bundleID: String, sourceID: String, sourceName: String = "") {
        let bid = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let sid = sourceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bid.isEmpty, !sid.isEmpty else { return }
        if let index = rules.firstIndex(where: { $0.bundleID == bid }) {
            let sourceChanged = rules[index].sourceID != sid
            rules[index].sourceID = sid
            if !trimmedName.isEmpty {
                rules[index].sourceName = trimmedName
            } else if sourceChanged {
                rules[index].sourceName = ""
            }
        } else {
            rules.append(AppInputSourceRule(bundleID: bid, sourceID: sid, sourceName: trimmedName))
        }
    }

    mutating func removeRule(for bundleID: String) {
        rules.removeAll { $0.bundleID == bundleID }
    }

    static func normalized(_ config: InputSourceConfig) -> InputSourceConfig {
        var copy = config
        if let rawDefault = copy.defaultSourceID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDefault.isEmpty {
            copy.defaultSourceID = rawDefault
            copy.defaultSourceName = copy.defaultSourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            copy.defaultSourceID = nil
            copy.defaultSourceName = ""
        }
        copy.rules = normalizedRules(copy.rules)
        return copy
    }

    static func normalizedRules(_ raw: [AppInputSourceRule]) -> [AppInputSourceRule] {
        var seen = Set<String>()
        var result: [AppInputSourceRule] = []
        for item in raw {
            let bid = item.bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            let sid = item.sourceID.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = item.sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bid.isEmpty, !sid.isEmpty, seen.insert(bid).inserted else { continue }
            result.append(AppInputSourceRule(bundleID: bid, sourceID: sid, sourceName: name))
        }
        return result
    }
}

struct AppConfig: Codable, Equatable {
    var keyboard = KeyboardConfig()
    var inputSource = InputSourceConfig()
    var mouse = MouseConfig()
    var clipboard = ClipboardConfig()
    var fileSearch = FileSearchConfig()
    var capture = CaptureConfig()
    var window = WindowConfig()
    var update = UpdateConfig()
    var performance = PerformanceConfig()
    var menuBar = MenuBarConfig()

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keyboard = c.value(.keyboard, default: KeyboardConfig())
        inputSource = c.value(.inputSource, default: InputSourceConfig())
        mouse = c.value(.mouse, default: MouseConfig())
        clipboard = c.value(.clipboard, default: ClipboardConfig())
        fileSearch = c.value(.fileSearch, default: FileSearchConfig())
        capture = c.value(.capture, default: CaptureConfig())
        window = c.value(.window, default: WindowConfig())
        update = c.value(.update, default: UpdateConfig())
        performance = c.value(.performance, default: PerformanceConfig())
        menuBar = c.value(.menuBar, default: MenuBarConfig())
    }
}

extension KeyedDecodingContainer {
    /// 读不到或格式不对时使用默认值。以后增加新的设置项时，旧的配置文件仍然能读。
    func value<T: Decodable>(_ key: Key, default fallback: T) -> T {
        (try? decodeIfPresent(T.self, forKey: key)) ?? fallback
    }
}

/// 配置的读写。界面在主线程上修改 `config`；事件拦截线程通过 `snapshot` 读取。
final class ConfigStore: ObservableObject {
    static let shared = ConfigStore()

    private static let defaultsKey = "config.v1"
    private static let clearOnOpenDefaultMigrationKey = "fileSearch.clearOnOpenDefaultV2"

    /// 给事件拦截线程读的副本。
    let snapshot: Locked<AppConfig>

    @Published var config: AppConfig {
        didSet {
            guard config != oldValue else { return }
            snapshot.set(config)
            save()
        }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard, migrateDefaults: Bool? = nil) {
        self.defaults = defaults
        let existingData = defaults.data(forKey: Self.defaultsKey)
        var loaded = AppConfig()
        if let existingData {
            do {
                loaded = try JSONDecoder().decode(AppConfig.self, from: existingData)
            } catch {
                Log.app.error("配置读取失败，使用默认值：\(error.localizedDescription, privacy: .public)")
            }
        }
        let shouldMigrate = migrateDefaults ?? (defaults === UserDefaults.standard)
        var migrated = false
        if shouldMigrate && !defaults.bool(forKey: Self.clearOnOpenDefaultMigrationKey) {
            defaults.set(true, forKey: Self.clearOnOpenDefaultMigrationKey)
            if existingData != nil && loaded.fileSearch.clearOnOpen {
                loaded.fileSearch.clearOnOpen = false
                migrated = true
            }
        }
        config = loaded
        snapshot = Locked(loaded)
        if migrated { save() }
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(config)
            defaults.set(data, forKey: Self.defaultsKey)
        } catch {
            Log.app.error("配置保存失败：\(error.localizedDescription, privacy: .public)")
        }
    }
}
