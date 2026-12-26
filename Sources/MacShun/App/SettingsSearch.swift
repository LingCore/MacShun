// SPDX-License-Identifier: MIT

import AppKit
import SwiftUI

/// 设置里能搜到的每一项。标题是界面文字的键（简体中文），显示时翻译；搜索时中文、英文、拼音、
/// 首字母和额外的关键词都能匹配，不管界面是哪种语言。
struct SettingsItem: Identifiable {
    enum ID: String {
        case keyboardEnabled, keyboardMode, ctrlAsCommand, textNavigation, systemShortcuts, finderShortcuts, shortcutOverview
        case inputSourceEnabled, inputSourceIndicator, inputSourceFallback, inputSourceRules
        case captureShortcuts, captureSaveDirectory, captureAutoSave, captureFilenameTemplate, captureIncludeCursor, captureShutterSound, captureHoverAnimation
        case terminal, remoteDesktop, excludedApps
        case fileSearchEnabled, fileSearchOpenMode, fileSearchRepeatShortcut, fileSearchClearOnOpen
        case fileIndex, externalDrives, indexedLocations, fileSearchExcludedFolders, fileContents, imageText
        case mouseEnabled, linearPointer, pointerSpeed, scrollDirection, linearScroll, scrollLines, perMouse
        case sideButtons, ctrlWheelZoom, cursorSize
        case displayScale, refreshRate
        case performanceEnabled, cpuUsage, gpuUsage, memoryUsage, chipTemperature, networkSpeed
        case performanceMenuBarStyle, combinePerformanceProcessors, performanceRefreshInterval
        case windowSnap, dragToSnap, snapAssist
        case clipboardEnabled, clipboardShortcuts, maxItems, clipboardMaxDays, recordImages, clipboardKeepDuplicates, clipboardCopySound
        case clipboardPastePlain, clipboardClickToPaste, clipboardPinnedFirst, clipboardHoverPreview, clipboardRowButtons
        case clipboardOpenAt, clipboardFlipAbove, clipboardKeepPlace, clipboardOpenPinned, clipboardRestorePreview
        case clipboardSyncEnabled, clipboardSyncDevices, clipboardSyncAutoWrite, clipboardSyncFiles, clipboardSyncManualPeers
        case clipboardPrivacy, clipboardExcludedApps, clipboardBackup, showInFinder, clearHistory
        case grantAll, accessibility, inputMonitoring, pasteboardPermission, fullDiskAccess, relaunch, launchAtLogin, language, version
        case menuBarShowAppIcon, menuBarFoldIcons, menuBarAutoHide
        case autoUpdate, tilingConflict, shortcutConflicts, configTransfer, diagnosticsSummary, stats
        case works, feedback
    }

    let id: ID
    let tab: SettingsTab
    /// 界面文字的键
    let title: String
    /// 额外的搜索词：同义词、英文、快捷键，不显示
    let keywords: String
    private let lowerTitles: [String]
    private let titlePinyin: PinyinIndex
    private let lowerKeywords: String
    private let keywordsPinyin: PinyinIndex

    init(id: ID, tab: SettingsTab, title: String, keywords: String) {
        self.id = id
        self.tab = tab
        self.title = title
        self.keywords = keywords
        self.lowerTitles = [title.lowercased(), Self.english(title).lowercased()]
        self.titlePinyin = PinyinIndex(text: title)
        self.lowerKeywords = keywords.lowercased()
        self.keywordsPinyin = PinyinIndex(text: keywords)
    }

    var localizedTitle: String { L(title) }

    /// 匹配程度，越大越靠前；0 表示不匹配。
    func score(_ query: String) -> Int {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return 0 }
        if lowerTitles.contains(where: { $0.hasPrefix(q) }) { return 4 }
        if lowerTitles.contains(where: { $0.contains(q) }) { return 3 }
        let term = PinyinIndex.Query(q)
        if titlePinyin.matches(term) { return 2 }
        if lowerKeywords.contains(q) || keywordsPinyin.matches(term) { return 1 }
        return 0
    }

    /// 英文译文，界面是中文时也要能用英文搜到
    private static let englishBundle = Bundle.main.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:))

    static func english(_ key: String) -> String {
        englishBundle?.localizedString(forKey: key, value: key, table: nil) ?? key
    }
}

extension SettingsItem {
    // keywords: 后面是搜索用的词，不是界面文字
    static let all: [SettingsItem] = [
        .init(id: .keyboardEnabled, tab: .keyboard, title: "快捷键像 Windows",
              keywords: "keyboard 键盘 开关 shortcuts enable"),
        .init(id: .keyboardMode, tab: .keyboard, title: "键盘模式",
              keywords: "win mac 模式 布局 layout type"),
        .init(id: .ctrlAsCommand, tab: .keyboard, title: "Ctrl 组合键",
              keywords: "复制 粘贴 剪切 全选 撤销 重做 保存 查找 ctrl+c ctrl+v ctrl+x ctrl+a ctrl+z ctrl+y ctrl+s ctrl+f copy paste cut select all undo redo save find command"),
        .init(id: .textNavigation, tab: .keyboard, title: "文字光标",
              keywords: "home end 行首 行尾 按词 移动 删除 ctrl+backspace ctrl+delete navigation caret word selection"),
        .init(id: .systemShortcuts, tab: .keyboard, title: "系统快捷键",
              keywords: "alt+tab alt+f4 win+e win+d win+l win+s 切换程序 关闭窗口 显示桌面 锁屏 输入法 switch apps close lock desktop input source"),
        .init(id: .finderShortcuts, tab: .keyboard, title: "Finder",
              keywords: "访达 文件 剪切 移动 重命名 删除 f2 files rename move"),
        .init(id: .inputSourceEnabled, tab: .keyboard, title: "按应用自动切换默认输入法",
              keywords: "输入法 自动切换 中英文 英文 中文 拼音 微信输入法 搜狗 鼠须管 input source pro ime abc keyboard switch per app"),
        .init(id: .inputSourceIndicator, tab: .keyboard, title: "切换时显示输入法浮标",
              keywords: "浮标 提示 胶囊 弹窗 输入法 hud indicator badge toast input source"),
        .init(id: .inputSourceFallback, tab: .keyboard, title: "未设置规则的应用",
              keywords: "默认输入法 记住 上次 输入法 保持 default input source remember last fallback"),
        .init(id: .inputSourceRules, tab: .keyboard, title: "按应用指定默认输入法",
              keywords: "终端 编程 编辑器 聊天 微信 英文 拼音 输入法 规则 app input source rule terminal"),
        .init(id: .shortcutOverview, tab: .keyboard, title: "快捷键总览",
              keywords: "快捷键 热键 一览 汇总 冲突 表 overview hotkeys cheatsheet map conflict"),
        .init(id: .terminal, tab: .keyboard, title: "终端",
              keywords: "terminal iterm shell ctrl+shift+c ctrl+shift+v 中断 interrupt"),
        .init(id: .remoteDesktop, tab: .keyboard, title: "远程桌面、虚拟机",
              keywords: "todesk 向日葵 parallels vmware rdp remote vm"),
        .init(id: .excludedApps, tab: .keyboard, title: "另外不改写按键的应用",
              keywords: "例外 排除 忽略 添加应用 exclude ignore apps"),

        .init(id: .captureShortcuts, tab: .capture, title: "截图快捷键",
              keywords: "截图 截屏 识别屏幕文字 取字 screenshot capture screen text ocr"),
        .init(id: .captureSaveDirectory, tab: .capture, title: "默认保存目录",
              keywords: "截图 保存 文件夹 路径 快速保存 自动保存 screenshot save folder directory"),
        .init(id: .captureAutoSave, tab: .capture, title: "复制或贴图时自动保存",
              keywords: "截图 自动存档 自动保存 长截图 自动保存截图 screenshot pin auto save"),
        .init(id: .captureFilenameTemplate, tab: .capture, title: "文件名格式",
              keywords: "截图 命名 模板 日期 时间 应用 尺寸 filename template format stem yyyyMMdd"),
        .init(id: .captureIncludeCursor, tab: .capture, title: "截图包含鼠标指针",
              keywords: "光标 指针 鼠标 截图 cursor pointer mouse include M"),
        .init(id: .captureShutterSound, tab: .capture, title: "截图提示音",
              keywords: "快门 声音 音效 提示音 shutter sound audio chime"),
        .init(id: .captureHoverAnimation, tab: .capture, title: "悬停识别框平滑过渡",
              keywords: "悬停 动画 弹簧 识别框 平滑 防闪烁 hover animation smooth spring"),

        .init(id: .mouseEnabled, tab: .mouse, title: "鼠标像 Windows",
              keywords: "mouse 鼠标 开关 enable"),
        .init(id: .linearPointer, tab: .mouse, title: "指针不加速",
              keywords: "加速 鼠标加速 精确 acceleration linear precise"),
        .init(id: .pointerSpeed, tab: .mouse, title: "指针速度",
              keywords: "速度 灵敏度 跟踪速度 快 慢 dpi speed sensitivity tracking"),
        .init(id: .scrollDirection, tab: .mouse, title: "滚轮方向和 Windows 一致",
              keywords: "自然滚动 反向 滚轮 natural reverse wheel direction"),
        .init(id: .linearScroll, tab: .mouse, title: "按行滚动",
              keywords: "滚动加速 平滑 滚轮 smooth scroll acceleration wheel"),
        .init(id: .scrollLines, tab: .mouse, title: "每格滚动",
              keywords: "行数 滚动速度 lines notch scroll speed"),
        .init(id: .perMouse, tab: .mouse, title: "按鼠标单独设置",
              keywords: "多个鼠标 每个鼠标 设备 multiple mice device"),
        .init(id: .sideButtons, tab: .mouse, title: "鼠标侧键",
              keywords: "侧键 第4键 第5键 前进 后退 快捷键 自定义 罗技 雷蛇 不处理 back forward side buttons logitech shortcut"),
        .init(id: .ctrlWheelZoom, tab: .mouse, title: "Ctrl+滚轮缩放",
              keywords: "缩放 放大 缩小 zoom"),
        .init(id: .cursorSize, tab: .mouse, title: "光标大小",
              keywords: "指针大小 鼠标指针 光标 箭头 变大 cursor pointer size bigger"),

        .init(id: .fileSearchEnabled, tab: .fileSearch, title: "文件搜索",
              keywords: "everything 系统功能 系统搜索 口语搜索 system features system search 搜索文件 查找 找文件 ctrl 连按 双击 file search find spotlight"),
        .init(id: .fileSearchOpenMode, tab: .fileSearch, title: "默认打开样式",
              keywords: "紧凑 展开 面板 默认 搜索栏 compact panel expanded open mode"),
        .init(id: .fileSearchRepeatShortcut, tab: .fileSearch, title: "打开时再按一次快捷键",
              keywords: "连按 ctrl 展开 收起 关闭 重复 repeat shortcut toggle close expand"),
        .init(id: .fileSearchClearOnOpen, tab: .fileSearch, title: "每次呼出清空搜索框",
              keywords: "清空 保留 上次 关键词 范围 全部 文件 clear query keep remember scope on open"),
        .init(id: .fileIndex, tab: .fileSearch, title: "重新建立索引",
              keywords: "索引 收录 权限 桌面 文稿 下载 index rebuild permission"),

        .init(id: .fileContents, tab: .fileSearch, title: "搜索文件内容",
              keywords: "内容 全文 正文 文字 word excel ppt pdf rtf epub doc wps csv json txt markdown 文档 表格 电子书 content full text"),
        .init(id: .imageText, tab: .fileSearch, title: "认图片里的文字",
              keywords: "图片 截图 照片 识别 文字识别 ocr 扫描 扫描件 image screenshot photo scan"),
        .init(id: .externalDrives, tab: .fileSearch, title: "包括外接硬盘",
              keywords: "硬盘 移动硬盘 u盘 外接 ntfs drive volume external usb"),
        .init(id: .indexedLocations, tab: .fileSearch, title: "添加搜索目录…",
              keywords: "搜索范围 文件夹 共享 网络 NAS SMB search folder location network share"),
        .init(id: .fileSearchExcludedFolders, tab: .fileSearch, title: "不搜索的文件夹",
              keywords: "排除 忽略 屏蔽 文件夹 目录 exclude ignore folder skip"),

        .init(id: .windowSnap, tab: .window, title: "分屏",
              keywords: "窗口 贴靠 半屏 左右 最大化 最小化 win+方向键 win+arrow rectangle snap split tile window"),
        .init(id: .dragToSnap, tab: .window, title: "拖到屏幕边缘分屏",
              keywords: "拖动 边缘 四分之一 aero snap drag edge tile"),
        .init(id: .snapAssist, tab: .window, title: "贴靠助手",
              keywords: "另一半 选择窗口 snap assist"),

        .init(id: .displayScale, tab: .display, title: "显示器缩放",
              keywords: "缩放 分辨率 文字大小 放大 屏幕 显示器 双屏 高分屏 scale scaling resolution text size monitor screen hidpi retina dpi"),
        .init(id: .refreshRate, tab: .display, title: "刷新率",
              keywords: "赫兹 hz 高刷 144 120 60 流畅 帧率 refresh rate fps monitor screen"),

        .init(id: .performanceEnabled, tab: .performance, title: "性能监控",
              keywords: "菜单栏 状态栏 系统 占用 performance monitor stats menu bar status"),
        .init(id: .performanceMenuBarStyle, tab: .performance, title: "菜单栏样式",
              keywords: "性能监控 状态栏 图表 图标 折线 menu bar style chart icon trend"),
        .init(id: .combinePerformanceProcessors, tab: .performance, title: "合并 CPU 和 GPU",
              keywords: "处理器 显卡 节省空间 图表 combine gpu cpu compact"),
        .init(id: .performanceRefreshInterval, tab: .performance, title: "刷新间隔",
              keywords: "性能监控 采样 频率 省电 耗电 电量 2秒 5秒 10秒 refresh interval rate power battery"),
        .init(id: .cpuUsage, tab: .performance, title: "CPU",
              keywords: "处理器 占用 使用率 cpu processor usage load"),
        .init(id: .gpuUsage, tab: .performance, title: "GPU",
              keywords: "显卡 图形 占用 使用率 gpu graphics usage load"),
        .init(id: .memoryUsage, tab: .performance, title: "内存",
              keywords: "ram memory 占用 使用率"),
        .init(id: .chipTemperature, tab: .performance, title: "芯片温度",
              keywords: "电脑 发热 温度 传感器 cpu gpu temperature sensor heat"),
        .init(id: .networkSpeed, tab: .performance, title: "网速",
              keywords: "网络 流量 上传 下载 带宽 实时网速 network speed traffic upload download bandwidth net"),

        .init(id: .clipboardEnabled, tab: .clipboard, title: "剪贴板历史",
              keywords: "win+v option+v ⌥v command+v cmd+v ⌘v clipboard history 历史 粘贴 复制记录"),
        .init(id: .clipboardShortcuts, tab: .clipboard, title: "全局纯文本粘贴",
              keywords: "快捷键 呼出 剪贴板 纯文本 去格式 无格式 shortcut hotkey plain text puretext"),
        .init(id: .maxItems, tab: .clipboard, title: "最多保存",
              keywords: "数量 条数 上限 limit count"),
        .init(id: .clipboardMaxDays, tab: .clipboard, title: "保留时间",
              keywords: "天数 过期 自动清理 期限 days expire retention"),
        .init(id: .recordImages, tab: .clipboard, title: "记录图片",
              keywords: "截图 图片 gif 动图 images screenshots"),
        .init(id: .clipboardKeepDuplicates, tab: .clipboard, title: "保留重复项",
              keywords: "重复 去重 ditto duplicates keep"),
        .init(id: .clipboardCopySound, tab: .clipboard, title: "复制提示音",
              keywords: "声音 音效 提示音 复制 轻响 copy sound audio chime"),
        .init(id: .clipboardPastePlain, tab: .clipboard, title: "默认粘贴为纯文本",
              keywords: "纯文本 去格式 格式 plain text formatting shift enter"),
        .init(id: .clipboardClickToPaste, tab: .clipboard, title: "单击条目",
              keywords: "单击 点击 粘贴 预览 复制 直接粘贴 single click action paste preview copy"),
        .init(id: .clipboardPinnedFirst, tab: .clipboard, title: "固定条目置顶",
              keywords: "固定 置顶 时间排序 排序 pin first chronological order"),
        .init(id: .clipboardHoverPreview, tab: .clipboard, title: "悬停预览",
              keywords: "悬停 浮窗 预览 hover preview tooltip card"),
        .init(id: .clipboardRowButtons, tab: .clipboard, title: "显示行内快捷按钮",
              keywords: "快捷按钮 行内 按钮 悬停 简洁 row buttons inline actions minimal"),
        .init(id: .clipboardOpenAt, tab: .clipboard, title: "面板打开位置",
              keywords: "位置 光标 鼠标 记住 拖拽 open position caret pointer remember last"),
        .init(id: .clipboardFlipAbove, tab: .clipboard, title: "底部空间不足时向上展开",
              keywords: "向上 展开 翻转 搜索栏 顶部 底部 flip above direction"),
        .init(id: .clipboardKeepPlace, tab: .clipboard, title: "粘贴后保持位置",
              keywords: "保持顺序 不置顶 已粘贴 keep place order"),
        .init(id: .clipboardOpenPinned, tab: .clipboard, title: "打开时默认钉住窗口",
              keywords: "钉住 置顶 连续粘贴 pin window always on top"),
        .init(id: .clipboardRestorePreview, tab: .clipboard, title: "再次打开时恢复预览",
              keywords: "预览 记住 展开 preview restore"),
        .init(id: .clipboardSyncEnabled, tab: .clipboard, title: "跨设备剪贴板共享",
              keywords: "同步 共享 多设备 windows winshun macshun 局域网 传文件 sync share cross device lan"),
        .init(id: .clipboardSyncDevices, tab: .clipboard, title: "我的设备",
              keywords: "配对 邀请码 设备 群组 密钥 连接 pair invite code group devices connect"),
        .init(id: .clipboardSyncAutoWrite, tab: .clipboard, title: "收到内容时自动写入系统剪贴板",
              keywords: "自动粘贴 覆盖 剪贴板 历史 auto write pasteboard"),
        .init(id: .clipboardSyncFiles, tab: .clipboard, title: "小文件自动预取",
              keywords: "文件 文件夹 传输 大文件 缓存 预下载 下载 提示 file transfer prefetch cache downloads"),
        .init(id: .clipboardSyncManualPeers, tab: .clipboard, title: "已保存的手动设备地址（Tailscale / 跨网段）",
              keywords: "tailscale zerotier vpn ip 端口 跨网段 manual peer host port"),
        .init(id: .clipboardPrivacy, tab: .clipboard, title: "只保存在这台电脑上",
              keywords: "隐私 本地 联网 账号 密码 privacy local password"),
        .init(id: .clipboardExcludedApps, tab: .clipboard, title: "不记录这些应用复制的内容",
              keywords: "黑名单 排除 忽略 应用 密码 exclude ignore apps blacklist"),
        .init(id: .clipboardBackup, tab: .clipboard, title: "备份与还原",
              keywords: "备份 还原 导出 导入 迁移 zip backup restore export import"),
        .init(id: .showInFinder, tab: .clipboard, title: "在 Finder 中显示",
              keywords: "文件夹 位置 folder location"),
        .init(id: .clearHistory, tab: .clipboard, title: "清空历史…",
              keywords: "删除 清除 clear delete erase"),

        .init(id: .grantAll, tab: .general, title: "一键授权",
              keywords: "权限 授权 permissions grant access"),
        .init(id: .accessibility, tab: .general, title: "辅助功能",
              keywords: "accessibility 设备控制和数据访问 device control 权限 permission"),
        .init(id: .inputMonitoring, tab: .general, title: "输入监控",
              keywords: "input monitoring 权限 permission"),
        .init(id: .pasteboardPermission, tab: .general, title: "读取剪贴板",
              keywords: "粘贴 始终允许 paste always allow 权限 permission"),
        .init(id: .fullDiskAccess, tab: .general, title: "完全磁盘访问权限",
              keywords: "full disk access 指针大小 光标大小 权限 permission"),
        .init(id: .tilingConflict, tab: .general, title: "冲突检测",
              keywords: "冲突 打架 系统 拖动分屏 平铺 窗口 conflict tiling drag snap macos"),
        .init(id: .shortcutConflicts, tab: .general, title: "快捷键冲突检测",
              keywords: "快捷键 热键 重复 冲突 遮挡 shortcut hotkey duplicate conflict"),
        .init(id: .configTransfer, tab: .general, title: "配置导入与导出",
              keywords: "配置 导出配置 导入配置 备份 还原 导出 导入 迁移 json settings export import transfer"),
        .init(id: .diagnosticsSummary, tab: .general, title: "排错摘要",
              keywords: "排错 诊断 日志 健康 状态 脱敏 反馈 diagnostics health troubleshoot summary"),
        .init(id: .relaunch, tab: .general, title: "重新启动 Mac顺",
              keywords: "重启 restart relaunch"),
        .init(id: .launchAtLogin, tab: .general, title: "登录时自动启动",
              keywords: "开机 启动 自启 login startup boot"),
        .init(id: .language, tab: .general, title: "语言",
              keywords: "language english chinese 中文 英文 简体"),
        .init(id: .menuBarShowAppIcon, tab: .general, title: "显示 Mac顺 图标",
              keywords: "菜单栏 状态栏 任务栏 隐藏 图标 隐藏图标 menu bar status icon hide show"),
        .init(id: .menuBarFoldIcons, tab: .general, title: "折叠收纳菜单栏图标",
              keywords: "菜单栏 头顶 任务栏 托盘 隐藏 icon 图标 折叠 收纳 分隔线 hidden bar bartender ice menu bar fold collapse"),
        .init(id: .menuBarAutoHide, tab: .general, title: "展开后自动折叠",
              keywords: "菜单栏 图标 隐藏 自动 折叠 收纳 auto hide collapse menu bar"),
        .init(id: .stats, tab: .general, title: "发送匿名统计",
              keywords: "统计 用户数 隐私 联网 上报 telemetry analytics privacy anonymous statistics"),
        .init(id: .version, tab: .general, title: "检查更新",
              keywords: "版本 version 关于 about 更新 升级 新版本 update upgrade github"),
        .init(id: .autoUpdate, tab: .general, title: "自动检查更新",
              keywords: "更新 升级 新版本 自动 update upgrade automatic github"),

        .init(id: .works, tab: .gleaning, title: "拾穗计划",
              keywords: "作品 开源 作者 lingcore projects author gleaning"),
        .init(id: .feedback, tab: .gleaning, title: "您的建议非常重要",
              keywords: "反馈 建议 官网 联系 意见 feedback suggestion website contact"),
    ]

    static func search(_ query: String) -> [SettingsItem] {
        all.map { ($0, $0.score(query)) }
            .filter { $0.1 > 0 }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
    }
}

// MARK: - 跳到某一项

extension View {
    /// 设置里能被搜到的一行：搜索结果点过来时滚到这里，闪一下高亮。
    /// 传 nil 时什么也不做（同一组设置出现在好几处时，只让第一处能被搜到）。
    @ViewBuilder
    func settingsAnchor(_ id: SettingsItem.ID?) -> some View {
        if let id { modifier(SettingsAnchor(id: id)) } else { self }
    }
}

private struct SettingsAnchor: ViewModifier {
    let id: SettingsItem.ID
    @EnvironmentObject private var selection: SettingsSelection

    func body(content: Content) -> some View {
        content
            .id(id)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.accentColor.opacity(selection.highlight == id ? 0.18 : 0))
                    .padding(-6)
                    .animation(.easeOut(duration: 0.3), value: selection.highlight)
            )
    }
}

/// 把设置页的 Form 包起来：搜索结果要求跳到某一项时滚过去。
struct SearchableForm<Content: View>: View {
    @EnvironmentObject private var selection: SettingsSelection
    @ViewBuilder var content: Content

    var body: some View {
        ScrollViewReader { proxy in
            Form { content }
                .onAppear { reveal(proxy) }
                .onChange(of: selection.highlight) { reveal(proxy) }
        }
    }

    private func reveal(_ proxy: ScrollViewProxy) {
        guard let id = selection.highlight else { return }
        // 页面刚换过来时布局还没完成，等一下再滚
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(id, anchor: .center) }
        }
    }
}

// MARK: - 搜索框

/// 系统的搜索框：带放大镜和清除按钮。回车打开第一个结果，Esc 清空。
struct SettingsSearchField: NSViewRepresentable {
    @ObservedObject var selection: SettingsSelection
    /// 在“拾穗”页：不画系统的边框和底色，由外面铺一层跟场景同色调的底
    var warm = false
    let onSubmit: () -> Void

    /// ⌘F 时让它获得焦点
    static weak var current: NSSearchField?

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = L("搜索设置")
        field.delegate = context.coordinator
        field.sendsSearchStringImmediately = true
        field.focusRingType = .none
        field.controlSize = .large
        Self.current = field
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        let programmatic = selection.query != context.coordinator.lastSyncedText
        if programmatic {
            context.coordinator.lastSyncedText = selection.query
        }
        context.coordinator.isApplyingQuery = true
        field.applySearchQuery(selection.query, force: programmatic)
        context.coordinator.isApplyingQuery = false
        if field.isBezeled == warm {
            field.isBezeled = !warm
            field.drawsBackground = !warm
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: SettingsSearchField
        var lastSyncedText: String
        var isApplyingQuery = false

        init(_ parent: SettingsSearchField) {
            self.parent = parent
            self.lastSyncedText = parent.selection.query
        }

        func controlTextDidChange(_ note: Notification) {
            guard let field = note.object as? NSSearchField else { return }
            syncFromField(field)
        }

        func searchFieldDidEndSearching(_ sender: NSSearchField) {
            syncFromField(sender)
        }

        private func syncFromField(_ field: NSSearchField) {
            guard !isApplyingQuery, let query = field.committedSearchQuery else { return }
            lastSyncedText = query
            guard query != parent.selection.query else { return }
            parent.selection.query = query
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.selection.query = ""
                return false
            default:
                return false
            }
        }
    }
}

/// 侧栏里的搜索结果。
struct SettingsSearchResults: View {
    @ObservedObject var selection: SettingsSelection
    let results: [SettingsItem]
    let warm: Bool
    let palette: WarmPalette
    let open: (SettingsItem) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if results.isEmpty {
                Text(L("没有找到相关设置"))
                    .font(.callout)
                    .foregroundStyle(warm ? palette.inkSoft : Color.secondary)
                    .padding(.horizontal, 8)
                    .padding(.top, 6)
            }
            ForEach(results) { item in
                let selected = selection.opened == item.id
                let ink = warm ? palette.ink : Color.primary
                Button { open(item) } label: {
                    HoverReader { hovering in
                        HStack(spacing: 8) {
                            IconBadge(symbol: item.tab.symbol, tint: item.tab.tint, size: 18)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(item.localizedTitle)
                                    .lineLimit(1)
                                Text(item.tab.title)
                                    .font(.caption)
                                    .opacity(0.7)
                            }
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(selected ? Color.white : ink)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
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
        }
    }
}
