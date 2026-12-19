// SPDX-License-Identifier: MIT

import CoreGraphics
import Foundation

/// 快捷键总览与跨模块冲突检测（单一事实源，供设置总览、快捷键录制器和冲突检测页复用）。
enum ShortcutCatalog {
    enum Slot: String, Hashable, CaseIterable {
        case captureImage
        case captureText
        case clipboardOpen
        case clipboardPastePlain

        var title: String {
            switch self {
            case .captureImage: CaptureMode.image.title
            case .captureText: CaptureMode.text.title
            case .clipboardOpen: L("呼出剪贴板历史")
            case .clipboardPastePlain: L("全局纯文本粘贴")
            }
        }

        var tab: SettingsTab {
            switch self {
            case .captureImage, .captureText: .capture
            case .clipboardOpen, .clipboardPastePlain: .clipboard
            }
        }

        var settingsItem: SettingsItem.ID {
            switch self {
            case .captureImage, .captureText: .captureShortcuts
            case .clipboardOpen, .clipboardPastePlain: .clipboardShortcuts
            }
        }
    }

    enum Group: String, CaseIterable, Identifiable {
        case global
        case windowsRemap
        case windowSnap
        case mouse

        var id: String { rawValue }

        var title: String {
            switch self {
            case .global: L("全局功能")
            case .windowsRemap: L("Windows 快捷键")
            case .windowSnap: L("分屏")
            case .mouse: L("鼠标侧键")
            }
        }
    }

    struct Conflict: Identifiable, Equatable {
        enum Severity: Equatable {
            case error
            case warning
        }

        let id: String
        let slot: Slot
        let shortcutTitle: String
        let conflictingTitle: String
        let severity: Severity
        let message: String
        let tab: SettingsTab
        let item: SettingsItem.ID
    }

    struct Entry: Identifiable, Equatable {
        let id: String
        let group: Group
        let title: String
        let keys: String
        let detail: String?
        let enabled: Bool
        let tab: SettingsTab
        let item: SettingsItem.ID
        let conflict: Conflict?
    }

    private struct BuiltInRule {
        let shortcut: WinShortcut
        let title: String
        let isActive: (AppConfig) -> Bool
    }

    private static let builtInRules: [BuiltInRule] = [
        .init(shortcut: WinShortcut(keyCode: KeyCode.e, modifiers: .win), title: L("打开访达"), isActive: { $0.keyboard.enabled && $0.keyboard.systemShortcuts }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.d, modifiers: .win), title: L("显示桌面"), isActive: { $0.keyboard.enabled && $0.keyboard.systemShortcuts }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.l, modifiers: .win), title: L("锁屏"), isActive: { $0.keyboard.enabled && $0.keyboard.systemShortcuts }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.s, modifiers: .win), title: L("聚焦搜索"), isActive: { $0.keyboard.enabled && $0.keyboard.systemShortcuts }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.space, modifiers: .win), title: L("切换输入法"), isActive: { $0.keyboard.enabled && $0.keyboard.systemShortcuts }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.tab, modifiers: .alt), title: L("切换应用"), isActive: { $0.keyboard.enabled && $0.keyboard.systemShortcuts }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.f4, modifiers: .alt), title: L("关闭应用"), isActive: { $0.keyboard.enabled && $0.keyboard.systemShortcuts }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.leftArrow, modifiers: .win), title: L("向左分屏"), isActive: { $0.window.enabled }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.rightArrow, modifiers: .win), title: L("向右分屏"), isActive: { $0.window.enabled }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.upArrow, modifiers: .win), title: L("窗口最大化"), isActive: { $0.window.enabled }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.downArrow, modifiers: .win), title: L("恢复或最小化窗口"), isActive: { $0.window.enabled }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.leftArrow, modifiers: [.win, .shift]), title: L("移到左侧屏幕"), isActive: { $0.window.enabled }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.rightArrow, modifiers: [.win, .shift]), title: L("移到右侧屏幕"), isActive: { $0.window.enabled }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.upArrow, modifiers: [.win, .shift]), title: L("纵向拉满屏幕"), isActive: { $0.window.enabled }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.c, modifiers: .ctrl), title: L("复制"), isActive: { $0.keyboard.enabled && $0.keyboard.ctrlAsCommand }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.v, modifiers: .ctrl), title: L("粘贴"), isActive: { $0.keyboard.enabled && $0.keyboard.ctrlAsCommand }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.x, modifiers: .ctrl), title: L("剪切"), isActive: { $0.keyboard.enabled && $0.keyboard.ctrlAsCommand }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.z, modifiers: .ctrl), title: L("撤销"), isActive: { $0.keyboard.enabled && $0.keyboard.ctrlAsCommand }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.y, modifiers: .ctrl), title: L("重做"), isActive: { $0.keyboard.enabled && $0.keyboard.ctrlAsCommand }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.s, modifiers: .ctrl), title: L("保存"), isActive: { $0.keyboard.enabled && $0.keyboard.ctrlAsCommand }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.a, modifiers: .ctrl), title: L("全选"), isActive: { $0.keyboard.enabled && $0.keyboard.ctrlAsCommand }),
        .init(shortcut: WinShortcut(keyCode: KeyCode.f, modifiers: .ctrl), title: L("查找"), isActive: { $0.keyboard.enabled && $0.keyboard.ctrlAsCommand }),
    ]

    private static let defaultClipboardShortcut = WinShortcut(keyCode: KeyCode.v, modifiers: .win)

    private static func configuredShortcut(for slot: Slot, in config: AppConfig) -> (shortcut: WinShortcut?, enabled: Bool) {
        switch slot {
        case .captureImage: (config.keyboard.captureShortcut, true)
        case .captureText: (config.keyboard.captureTextShortcut, true)
        case .clipboardOpen: (config.clipboard.openShortcut, config.clipboard.enabled)
        case .clipboardPastePlain: (config.clipboard.pastePlainShortcut, true)
        }
    }

    /// 录制某一项快捷键时的即时校验（含合法性与跨模块冲突检测）。
    static func validationMessage(
        for candidate: WinShortcut,
        slot: Slot,
        in config: AppConfig,
        layout: KeyboardLayoutKind
    ) -> String? {
        switch slot {
        case .captureImage, .captureText:
            if !candidate.canStartCapture(layout: layout) {
                return L("请使用带修饰键的组合或功能键，并避开系统和聊天截图快捷键。")
            }
        case .clipboardOpen, .clipboardPastePlain:
            if !candidate.canBeGlobalHotkey(layout: layout) {
                return L("请使用带修饰键的组合或功能键。")
            }
        }

        for other in Slot.allCases where other != slot {
            let entry = configuredShortcut(for: other, in: config)
            if entry.enabled, entry.shortcut == candidate {
                return L("与“%@”的快捷键相同，请换一组快捷键。", other.title)
            }
        }

        if slot != .clipboardOpen,
           config.clipboard.enabled,
           config.clipboard.openShortcut == nil,
           config.keyboard.enabled,
           candidate == defaultClipboardShortcut {
            return L("与“%@”的默认快捷键相同，请换一组快捷键。", Slot.clipboardOpen.title)
        }

        if let builtIn = builtInRules.first(where: { $0.isActive(config) && $0.shortcut == candidate }) {
            return L("与已开启的“%@”快捷键冲突，请换一组快捷键。", builtIn.title)
        }
        return nil
    }

    /// 巡检当前配置中所有生效快捷键的潜在冲突（例如先录快捷键后又启用了冲突功能，或导入了外部配置）。
    static func conflicts(in config: AppConfig, layout: KeyboardLayoutKind) -> [Conflict] {
        var result: [Conflict] = []
        var seenPairs = Set<String>()
        var claimedBy: [(slot: Slot, shortcut: WinShortcut)] = []

        for slot in Slot.allCases {
            let entry = configuredShortcut(for: slot, in: config)
            guard entry.enabled, let shortcut = entry.shortcut else { continue }

            let isCapture = slot == .captureImage || slot == .captureText
            let valid = isCapture ? shortcut.canStartCapture(layout: layout) : shortcut.canBeGlobalHotkey(layout: layout)
            if !valid {
                result.append(Conflict(
                    id: "invalid:\(slot.rawValue)",
                    slot: slot,
                    shortcutTitle: shortcut.title,
                    conflictingTitle: L("系统保留快捷键"),
                    severity: .error,
                    message: L("“%@”的快捷键 %@ 不可用或与系统截图键冲突，请重新录制。", slot.title, shortcut.title),
                    tab: slot.tab,
                    item: slot.settingsItem
                ))
                continue
            }

            if let prior = claimedBy.first(where: { $0.shortcut == shortcut }) {
                let pairKey = "\(prior.slot.rawValue):\(slot.rawValue)"
                if seenPairs.insert(pairKey).inserted {
                    result.append(Conflict(
                        id: "dup:\(pairKey)",
                        slot: slot,
                        shortcutTitle: shortcut.title,
                        conflictingTitle: prior.slot.title,
                        severity: .error,
                        message: L("“%@”与“%@”共用了 %@，后者不会触发。", prior.slot.title, slot.title, shortcut.title),
                        tab: slot.tab,
                        item: slot.settingsItem
                    ))
                }
            } else {
                claimedBy.append((slot, shortcut))
            }

            if slot != .clipboardOpen,
               config.clipboard.enabled,
               config.clipboard.openShortcut == nil,
               config.keyboard.enabled,
               shortcut == defaultClipboardShortcut {
                result.append(Conflict(
                    id: "defaultClipboard:\(slot.rawValue)",
                    slot: slot,
                    shortcutTitle: shortcut.title,
                    conflictingTitle: Slot.clipboardOpen.title,
                    severity: .error,
                    message: L("“%@”的 %@ 会覆盖默认的剪贴板历史快捷键。", slot.title, shortcut.title),
                    tab: slot.tab,
                    item: slot.settingsItem
                ))
                continue
            }

            if let builtIn = builtInRules.first(where: { $0.isActive(config) && $0.shortcut == shortcut }) {
                result.append(Conflict(
                    id: "builtin:\(slot.rawValue):\(builtIn.shortcut.title)",
                    slot: slot,
                    shortcutTitle: shortcut.title,
                    conflictingTitle: builtIn.title,
                    severity: .warning,
                    message: L("“%@”的 %@ 会优先触发，遮挡“%@”。", slot.title, shortcut.title, builtIn.title),
                    tab: slot.tab,
                    item: slot.settingsItem
                ))
                continue
            }

            if shortcut.winModifiers.isEmpty,
               shortcut.keyCode == KeyCode.f2,
               config.keyboard.enabled && config.keyboard.finderShortcuts {
                result.append(Conflict(
                    id: "f2:\(slot.rawValue)",
                    slot: slot,
                    shortcutTitle: shortcut.title,
                    conflictingTitle: L("Finder 重命名"),
                    severity: .warning,
                    message: L("“%@”使用了 F2，会在 Finder 中优先触发并遮挡重命名。", slot.title),
                    tab: slot.tab,
                    item: slot.settingsItem
                ))
            }
        }
        return result
    }

    /// 面向「键盘 → 快捷键总览」的完整只读清单。
    static func entries(for config: AppConfig, layout: KeyboardLayoutKind) -> [Entry] {
        let allConflicts = conflicts(in: config, layout: layout)
        func conflict(for slot: Slot) -> Conflict? {
            allConflicts.first { $0.slot == slot }
        }

        let defaultClipboardKeys = layout == .mac ? "⌥ Option + V" : "Win + V"
        var list: [Entry] = [
            Entry(
                id: "global.fileSearch",
                group: .global,
                title: L("文件搜索"),
                keys: L("连按两下 Ctrl"),
                detail: L("在任意应用搜索文件、正文与系统功能"),
                enabled: config.fileSearch.enabled,
                tab: .fileSearch,
                item: .fileSearchEnabled,
                conflict: nil
            ),
            Entry(
                id: "global.clipboardOpen",
                group: .global,
                title: Slot.clipboardOpen.title,
                keys: config.clipboard.openShortcut?.title ?? defaultClipboardKeys,
                detail: config.clipboard.openShortcut == nil ? L("默认快捷键") : L("自定义快捷键"),
                enabled: config.clipboard.enabled && (config.clipboard.openShortcut != nil || config.keyboard.enabled),
                tab: .clipboard,
                item: .clipboardShortcuts,
                conflict: conflict(for: .clipboardOpen)
            ),
            Entry(
                id: "global.clipboardPastePlain",
                group: .global,
                title: Slot.clipboardPastePlain.title,
                keys: config.clipboard.pastePlainShortcut?.title ?? L("未设置"),
                detail: L("去掉当前剪贴板格式直接粘贴"),
                enabled: config.clipboard.pastePlainShortcut != nil,
                tab: .clipboard,
                item: .clipboardShortcuts,
                conflict: conflict(for: .clipboardPastePlain)
            ),
            Entry(
                id: "global.captureImage",
                group: .global,
                title: Slot.captureImage.title,
                keys: config.keyboard.captureShortcut?.title ?? L("未设置"),
                detail: L("框选截图、标注、贴图或长截图"),
                enabled: config.keyboard.captureShortcut != nil,
                tab: .capture,
                item: .captureShortcuts,
                conflict: conflict(for: .captureImage)
            ),
            Entry(
                id: "global.captureText",
                group: .global,
                title: Slot.captureText.title,
                keys: config.keyboard.captureTextShortcut?.title ?? L("未设置"),
                detail: L("框选屏幕区域直接识别并复制文字"),
                enabled: config.keyboard.captureTextShortcut != nil,
                tab: .capture,
                item: .captureShortcuts,
                conflict: conflict(for: .captureText)
            ),
            Entry(
                id: "remap.ctrl",
                group: .windowsRemap,
                title: L("Ctrl 组合键"),
                keys: "Ctrl + C / V / X / Z / Y / S / A / F",
                detail: L("映射为 ⌘ 组合键，终端用 Ctrl+Shift+C/V"),
                enabled: config.keyboard.enabled && config.keyboard.ctrlAsCommand,
                tab: .keyboard,
                item: .ctrlAsCommand,
                conflict: nil
            ),
            Entry(
                id: "remap.navigation",
                group: .windowsRemap,
                title: L("文字光标"),
                keys: "Home / End · Ctrl + ← / → / Backspace",
                detail: L("行首行尾跳转与按词移动/删除"),
                enabled: config.keyboard.enabled && config.keyboard.textNavigation,
                tab: .keyboard,
                item: .textNavigation,
                conflict: nil
            ),
            Entry(
                id: "remap.system",
                group: .windowsRemap,
                title: L("系统快捷键"),
                keys: "Alt+Tab/F4 · Win+E/D/L/S/Space",
                detail: L("切换应用、退出、访达、桌面、锁屏与输入法"),
                enabled: config.keyboard.enabled && config.keyboard.systemShortcuts,
                tab: .keyboard,
                item: .systemShortcuts,
                conflict: nil
            ),
            Entry(
                id: "remap.finder",
                group: .windowsRemap,
                title: "Finder",
                keys: "Ctrl + X/V · F2 · Enter · Delete",
                detail: L("剪切移动、重命名、打开与移到废纸篓"),
                enabled: config.keyboard.enabled && config.keyboard.finderShortcuts,
                tab: .keyboard,
                item: .finderShortcuts,
                conflict: nil
            ),
            Entry(
                id: "window.snap",
                group: .windowSnap,
                title: L("窗口分屏与跨屏"),
                keys: "Win+←→↑↓ · Win+Shift+←→↑",
                detail: L("左右半屏、四分之一、最大化与移到隔壁屏幕"),
                enabled: config.window.enabled,
                tab: .window,
                item: .windowSnap,
                conflict: nil
            ),
        ]

        let mouseEnabled = config.mouse.enabled
        list.append(Entry(
            id: "mouse.back",
            group: .mouse,
            title: L("后侧键（第 4 键）"),
            keys: sideButtonKeys(config.mouse.backButton),
            detail: nil,
            enabled: mouseEnabled && config.mouse.backButton.action != .none,
            tab: .mouse,
            item: .sideButtons,
            conflict: nil
        ))
        list.append(Entry(
            id: "mouse.forward",
            group: .mouse,
            title: L("前侧键（第 5 键）"),
            keys: sideButtonKeys(config.mouse.forwardButton),
            detail: nil,
            enabled: mouseEnabled && config.mouse.forwardButton.action != .none,
            tab: .mouse,
            item: .sideButtons,
            conflict: nil
        ))
        return list
    }

    private static func sideButtonKeys(_ setting: SideButtonSetting) -> String {
        if setting.action == .shortcut {
            return setting.shortcut?.title ?? L("未设置")
        }
        return setting.action.title
    }
}
