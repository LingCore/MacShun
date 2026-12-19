// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import MacShun

@MainActor
private final class MockInputSourceIndicator: InputSourceIndicatorPresenting {
    var shownSources: [KeyboardInputSource] = []
    var hideCount = 0

    func show(source: KeyboardInputSource) {
        shownSources.append(source)
    }

    func hide() {
        hideCount += 1
    }
}

@MainActor
private final class MockInputSourceSystem: InputSourceSystem {
    var sources: [KeyboardInputSource]
    var activeSourceID: String?
    var secureInput = false
    var frontBundleID: String?
    var selectCalls: [String] = []
    var selectResult = true

    init(
        sources: [KeyboardInputSource] = [
            KeyboardInputSource(id: "com.apple.keylayout.ABC", name: "ABC", isASCIICapable: true, isKeyboardLayout: true),
            KeyboardInputSource(id: "com.apple.inputmethod.SCIM.ITABC", name: "简体拼音", isASCIICapable: false, isKeyboardLayout: false),
            KeyboardInputSource(id: "com.example.ime.wubi", name: "五笔", isASCIICapable: false, isKeyboardLayout: false),
        ],
        activeSourceID: String? = "com.apple.keylayout.ABC",
        frontBundleID: String? = "com.apple.Safari"
    ) {
        self.sources = sources
        self.activeSourceID = activeSourceID
        self.frontBundleID = frontBundleID
    }

    func enabledSources() -> [KeyboardInputSource] {
        sources
    }

    func currentSourceID() -> String? {
        activeSourceID
    }

    @discardableResult
    func selectSource(id: String) -> Bool {
        selectCalls.append(id)
        if selectResult && sources.contains(where: { $0.id == id }) {
            activeSourceID = id
            return true
        }
        return false
    }

    func isSecureInputEnabled() -> Bool {
        secureInput
    }

    func frontmostBundleID() -> String? {
        frontBundleID
    }
}

@Suite("按应用自动切换输入法")
@MainActor
struct InputSourceSwitcherTests {
    private let abc = "com.apple.keylayout.ABC"
    private let pinyin = "com.apple.inputmethod.SCIM.ITABC"
    private let wubi = "com.example.ime.wubi"

    private func makeSwitcher(
        system: MockInputSourceSystem,
        indicator: MockInputSourceIndicator? = nil,
        overlayActive: @escaping () -> Bool = { false },
        verificationDelay: TimeInterval = 0,
        scheduled: (([@MainActor () -> Void]) -> Void)? = nil
    ) -> (InputSourceSwitcher, () -> Void) {
        var queue: [@MainActor () -> Void] = []
        let switcher = InputSourceSwitcher(
            system: system,
            indicator: indicator ?? MockInputSourceIndicator(),
            selfBundleID: "io.github.lingcore.winshun",
            isOverlayActive: overlayActive,
            observeSystemNotifications: false,
            verificationDelay: verificationDelay,
            scheduleAfter: { _, work in
                queue.append(work)
                scheduled?(queue)
            }
        )
        let flush: () -> Void = {
            let pending = queue
            queue.removeAll()
            for work in pending { work() }
        }
        return (switcher, flush)
    }

    @Test func disabledSwitcherNeverSwitches() {
        let system = MockInputSourceSystem(activeSourceID: pinyin, frontBundleID: "com.apple.Terminal")
        let (switcher, _) = makeSwitcher(system: system)

        var cfg = InputSourceConfig()
        cfg.enabled = false
        cfg.setRule(bundleID: "com.apple.Terminal", sourceID: abc, sourceName: "ABC")
        switcher.apply(cfg)

        switcher.handleAppActivation(previousBundleID: "com.apple.Safari", nextBundleID: "com.apple.Terminal")
        #expect(system.selectCalls.isEmpty)
        #expect(system.activeSourceID == pinyin)
    }

    @Test func explicitRuleSwitchesAndSkipsRedundantSelect() {
        let system = MockInputSourceSystem(activeSourceID: pinyin, frontBundleID: "com.apple.Terminal")
        let (switcher, _) = makeSwitcher(system: system)

        var cfg = InputSourceConfig()
        cfg.enabled = true
        cfg.setRule(bundleID: "com.apple.Terminal", sourceID: abc, sourceName: "ABC")
        cfg.setRule(bundleID: "com.example.Chat", sourceID: pinyin, sourceName: "简体拼音")
        switcher.apply(cfg)

        // 切入终端：从拼音切到 ABC
        switcher.handleAppActivation(previousBundleID: "com.example.Chat", nextBundleID: "com.apple.Terminal")
        #expect(system.selectCalls == [abc])
        #expect(system.activeSourceID == abc)

        // 再切入同样要求 ABC 的终端（已是 ABC）：不重复调用 selectSource
        system.frontBundleID = "com.apple.Terminal"
        switcher.handleAppActivation(previousBundleID: "com.apple.Safari", nextBundleID: "com.apple.Terminal")
        #expect(system.selectCalls == [abc])

        // 切入聊天应用：切回拼音
        system.frontBundleID = "com.example.Chat"
        switcher.handleAppActivation(previousBundleID: "com.apple.Terminal", nextBundleID: "com.example.Chat")
        #expect(system.selectCalls == [abc, pinyin])
        #expect(system.activeSourceID == pinyin)
    }

    @Test func fallbackModesKeepCurrentAndUseDefault() {
        let system = MockInputSourceSystem(activeSourceID: pinyin, frontBundleID: "com.apple.Notes")
        let (switcher, _) = makeSwitcher(system: system)

        var cfg = InputSourceConfig()
        cfg.enabled = true
        cfg.fallbackMode = .keepCurrent
        cfg.setRule(bundleID: "com.apple.Terminal", sourceID: abc)
        switcher.apply(cfg)

        // keepCurrent 对未配置应用不切换
        switcher.handleAppActivation(previousBundleID: "com.apple.Safari", nextBundleID: "com.apple.Notes")
        #expect(system.selectCalls.isEmpty)

        // useDefault 对未配置应用切到默认输入法，显式规则依然优先
        cfg.fallbackMode = .useDefault
        cfg.defaultSourceID = abc
        cfg.setRule(bundleID: "com.example.Writer", sourceID: wubi)
        switcher.apply(cfg)

        system.frontBundleID = "com.apple.Notes"
        switcher.handleAppActivation(previousBundleID: "com.apple.Safari", nextBundleID: "com.apple.Notes")
        #expect(system.selectCalls == [abc])

        system.frontBundleID = "com.example.Writer"
        switcher.handleAppActivation(previousBundleID: "com.apple.Notes", nextBundleID: "com.example.Writer")
        #expect(system.selectCalls == [abc, wubi])
    }

    @Test func rememberLastRestoresPerAppAndExplicitRuleTakesPriority() {
        let system = MockInputSourceSystem(activeSourceID: abc, frontBundleID: "com.apple.Safari")
        let (switcher, _) = makeSwitcher(system: system)

        var cfg = InputSourceConfig()
        cfg.enabled = true
        cfg.fallbackMode = .rememberLast
        cfg.setRule(bundleID: "com.apple.Terminal", sourceID: abc)
        switcher.apply(cfg)
        // 启动时 Safari 在前台且为 ABC，应自动记下 Safari -> ABC
        #expect(switcher.rememberedSourceID(for: "com.apple.Safari") == abc)

        // 切入未配置应用 Notes（尚未记忆，保持 ABC 并记下）
        system.frontBundleID = "com.apple.Notes"
        switcher.handleAppActivation(previousBundleID: "com.apple.Safari", nextBundleID: "com.apple.Notes")
        #expect(system.selectCalls.isEmpty)
        #expect(switcher.rememberedSourceID(for: "com.apple.Notes") == abc)

        // 用户在 Notes 中手动切到拼音
        system.activeSourceID = pinyin
        switcher.handleInputSourceChanged(pinyin)
        #expect(switcher.rememberedSourceID(for: "com.apple.Notes") == pinyin)

        // 切入有显式规则的 Terminal：切回 ABC
        system.frontBundleID = "com.apple.Terminal"
        switcher.handleAppActivation(previousBundleID: "com.apple.Notes", nextBundleID: "com.apple.Terminal")
        #expect(system.selectCalls == [abc])

        // 用户在 Terminal 内临时切拼音写注释，不应破坏显式规则
        system.activeSourceID = pinyin
        switcher.handleInputSourceChanged(pinyin)
        #expect(switcher.rememberedSourceID(for: "com.apple.Terminal") == nil)

        // 切回 Safari：恢复 Safari 记忆的 ABC
        system.frontBundleID = "com.apple.Safari"
        switcher.handleAppActivation(previousBundleID: "com.apple.Terminal", nextBundleID: "com.apple.Safari")
        #expect(system.selectCalls == [abc, abc])

        // 切回 Notes：恢复 Notes 记忆的拼音
        system.frontBundleID = "com.apple.Notes"
        switcher.handleAppActivation(previousBundleID: "com.apple.Safari", nextBundleID: "com.apple.Notes")
        #expect(system.selectCalls == [abc, abc, pinyin])

        // 再次切回 Terminal：显式规则始终生效，回到 ABC
        system.frontBundleID = "com.apple.Terminal"
        switcher.handleAppActivation(previousBundleID: "com.apple.Notes", nextBundleID: "com.apple.Terminal")
        #expect(system.selectCalls == [abc, abc, pinyin, abc])
    }

    @Test func verificationPassRecoversWhenAppRevertsInputSourceOnActivation() {
        let system = MockInputSourceSystem(activeSourceID: pinyin, frontBundleID: "com.example.Editor")
        let (switcher, flush) = makeSwitcher(system: system, verificationDelay: 0.08)

        var cfg = InputSourceConfig()
        cfg.enabled = true
        cfg.fallbackMode = .rememberLast
        cfg.setRule(bundleID: "com.example.Editor", sourceID: abc)
        switcher.apply(cfg)

        switcher.handleAppActivation(previousBundleID: "com.example.Chat", nextBundleID: "com.example.Editor")
        #expect(system.selectCalls == [abc])
        #expect(system.activeSourceID == abc)

        // 模拟应用 TSM 在激活后 30ms 将输入源回弹到拼音
        system.activeSourceID = pinyin
        switcher.handleInputSourceChanged(pinyin)
        #expect(switcher.rememberedSourceID(for: "com.example.Editor") == nil)

        // 80ms 防回弹校验触发后补切回 ABC
        flush()
        #expect(system.selectCalls == [abc, abc])
        #expect(system.activeSourceID == abc)

        // 若已经稳定且未回弹，校验不产生多余调用
        system.frontBundleID = "com.example.Editor"
        switcher.handleAppActivation(previousBundleID: "com.example.Chat", nextBundleID: "com.example.Editor")
        flush()
        #expect(system.selectCalls == [abc, abc])
    }

    @Test func rapidSwitchAndSleepCancelStaleVerification() {
        let system = MockInputSourceSystem(activeSourceID: pinyin, frontBundleID: "com.apple.Terminal")
        let (switcher, flush) = makeSwitcher(system: system, verificationDelay: 0.08)

        var cfg = InputSourceConfig()
        cfg.enabled = true
        cfg.setRule(bundleID: "com.apple.Terminal", sourceID: abc)
        switcher.apply(cfg)

        // 切入终端触发待校验任务，随后立刻进入睡眠
        switcher.handleAppActivation(previousBundleID: "com.example.Chat", nextBundleID: "com.apple.Terminal")
        #expect(system.selectCalls == [abc])
        system.activeSourceID = pinyin
        switcher.handleWillSleep()
        flush()
        // 睡眠取消校验，不应再次调用 selectSource
        #expect(system.selectCalls == [abc])

        // 再次切入终端，校验前用户立刻切去未配置应用 Notes
        switcher.handleAppActivation(previousBundleID: "com.example.Chat", nextBundleID: "com.apple.Terminal")
        #expect(system.selectCalls == [abc, abc])
        system.frontBundleID = "com.apple.Notes"
        system.activeSourceID = pinyin
        switcher.handleAppActivation(previousBundleID: "com.apple.Terminal", nextBundleID: "com.apple.Notes")
        flush()
        // 旧的终端校验已被代际取消，不干扰 Notes
        #expect(system.selectCalls == [abc, abc])
        #expect(system.activeSourceID == pinyin)
    }

    @Test func secureInputSkipsSwitchingAndMemoryMutation() {
        let system = MockInputSourceSystem(activeSourceID: pinyin, frontBundleID: "com.apple.Notes")
        let (switcher, _) = makeSwitcher(system: system)

        var cfg = InputSourceConfig()
        cfg.enabled = true
        cfg.fallbackMode = .rememberLast
        cfg.setRule(bundleID: "com.apple.Terminal", sourceID: abc)
        switcher.apply(cfg)
        #expect(switcher.rememberedSourceID(for: "com.apple.Notes") == pinyin)

        // 密码框安全输入生效时，不覆盖记忆，也不在切换应用时硬切输入法
        system.secureInput = true
        system.activeSourceID = abc
        switcher.handleInputSourceChanged(abc)
        #expect(switcher.rememberedSourceID(for: "com.apple.Notes") == pinyin)

        system.frontBundleID = "com.apple.Terminal"
        system.activeSourceID = pinyin
        switcher.handleAppActivation(previousBundleID: "com.apple.Notes", nextBundleID: "com.apple.Terminal")
        #expect(system.selectCalls.isEmpty)
    }

    @Test func ignoresSelfSystemAgentsAndMacShunOverlays() {
        var overlay = false
        let system = MockInputSourceSystem(activeSourceID: pinyin, frontBundleID: "com.apple.Notes")
        let (switcher, _) = makeSwitcher(system: system, overlayActive: { overlay })

        var cfg = InputSourceConfig()
        cfg.enabled = true
        cfg.fallbackMode = .rememberLast
        cfg.setRule(bundleID: "com.apple.Terminal", sourceID: abc)
        switcher.apply(cfg)
        #expect(switcher.rememberedSourceID(for: "com.apple.Notes") == pinyin)

        // 在 Mac顺 的文件搜索/剪贴板浮窗里切英文，不应改写底层应用 Notes 的记忆
        overlay = true
        system.activeSourceID = abc
        switcher.handleInputSourceChanged(abc)
        #expect(switcher.rememberedSourceID(for: "com.apple.Notes") == pinyin)
        overlay = false

        // 切入 Mac顺 设置窗口与系统弹窗：不切换输入法，不记入记忆
        system.frontBundleID = "io.github.lingcore.winshun"
        switcher.handleAppActivation(previousBundleID: "com.apple.Notes", nextBundleID: "io.github.lingcore.winshun")
        switcher.handleInputSourceChanged(abc)
        #expect(switcher.rememberedSourceID(for: "io.github.lingcore.winshun") == nil)
        #expect(system.selectCalls.isEmpty)

        system.frontBundleID = "com.apple.SecurityAgent"
        switcher.handleAppActivation(previousBundleID: "io.github.lingcore.winshun", nextBundleID: "com.apple.SecurityAgent")
        #expect(system.selectCalls.isEmpty)

        // 从 Mac顺 设置窗口切回 Notes：仍按 Notes 记忆恢复拼音
        system.frontBundleID = "com.apple.Notes"
        system.activeSourceID = abc
        switcher.handleAppActivation(previousBundleID: "io.github.lingcore.winshun", nextBundleID: "com.apple.Notes")
        #expect(system.selectCalls == [pinyin])
    }

    @Test func missingSourceSkipsGracefullyAndRecoversWhenEnabled() {
        let missingID = "com.example.ime.uninstalled"
        let system = MockInputSourceSystem(activeSourceID: abc, frontBundleID: "com.example.App")
        let (switcher, _) = makeSwitcher(system: system)

        var cfg = InputSourceConfig()
        cfg.enabled = true
        cfg.setRule(bundleID: "com.example.App", sourceID: missingID, sourceName: "已卸载输入法")
        switcher.apply(cfg)

        switcher.handleAppActivation(previousBundleID: "com.apple.Safari", nextBundleID: "com.example.App")
        #expect(system.selectCalls.isEmpty)
        #expect(switcher.displayName(for: missingID, fallbackName: "已卸载输入法") == "已卸载输入法")

        // 后续在系统设置中重新启用了该输入源后，自动刷新并生效
        system.sources.append(KeyboardInputSource(id: missingID, name: "恢复的输入法", isASCIICapable: false, isKeyboardLayout: false))
        switcher.handleAppActivation(previousBundleID: "com.apple.Safari", nextBundleID: "com.example.App")
        #expect(system.selectCalls == [missingID])
        #expect(switcher.displayName(for: missingID, fallbackName: "已卸载输入法") == "恢复的输入法")
    }

    @Test func rememberedSourcesRespectsCapacityLimit() {
        let system = MockInputSourceSystem(activeSourceID: abc, frontBundleID: nil)
        let (switcher, _) = makeSwitcher(system: system)

        var cfg = InputSourceConfig()
        cfg.enabled = true
        cfg.fallbackMode = .rememberLast
        switcher.apply(cfg)

        let total = InputSourceSwitcher.maxRememberedApps + 25
        for i in 0..<total {
            let bundleID = "com.example.app.\(i)"
            system.frontBundleID = bundleID
            system.activeSourceID = (i % 2 == 0) ? abc : pinyin
            switcher.handleInputSourceChanged(system.activeSourceID)
        }

        // 最早的 25 个应用已被淘汰，最新的保留
        #expect(switcher.rememberedSourceID(for: "com.example.app.0") == nil)
        #expect(switcher.rememberedSourceID(for: "com.example.app.24") == nil)
        #expect(switcher.rememberedSourceID(for: "com.example.app.\(total - 1)") != nil)
    }

    @Test func configCodableBackwardCompatibilityAndTransferRoundTrip() throws {
        // 旧版配置缺少 inputSource 字段时，安全回退为关闭状态
        let legacyJSON = Data(#"{"keyboard":{"enabled":true}}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(AppConfig.self, from: legacyJSON)
        #expect(decodedLegacy.inputSource.enabled == false)
        #expect(decodedLegacy.inputSource.fallbackMode == .keepCurrent)
        #expect(decodedLegacy.inputSource.rules.isEmpty)

        // 含重复与空白的规则解码时自动清洗去重
        let dirtyJSON = Data("""
        {
          "enabled": true,
          "fallbackMode": "useDefault",
          "defaultSourceID": "  com.apple.keylayout.ABC  ",
          "defaultSourceName": "ABC",
          "rules": [
            {"bundleID": "com.apple.Terminal", "sourceID": "com.apple.keylayout.ABC", "sourceName": "ABC"},
            {"bundleID": " com.apple.Terminal ", "sourceID": "com.apple.inputmethod.SCIM.ITABC"},
            {"bundleID": "  ", "sourceID": "com.apple.keylayout.ABC"},
            {"bundleID": "com.example.Chat", "sourceID": "com.apple.inputmethod.SCIM.ITABC", "sourceName": "简体拼音"}
          ]
        }
        """.utf8)
        let cleaned = try JSONDecoder().decode(InputSourceConfig.self, from: dirtyJSON)
        #expect(cleaned.enabled == true)
        #expect(cleaned.fallbackMode == .useDefault)
        #expect(cleaned.defaultSourceID == abc)
        #expect(cleaned.rules.count == 2)
        #expect(cleaned.rule(for: "com.apple.Terminal")?.sourceID == abc)
        #expect(cleaned.rule(for: "com.example.Chat")?.sourceID == pinyin)

        // 全局配置导入导出保留并清洗按应用输入法规则
        var original = AppConfig()
        original.inputSource = cleaned
        let exported = try ConfigTransfer.exportData(from: original)
        let doc = try ConfigTransfer.decode(data: exported)
        let merged = ConfigTransfer.mergedConfig(importing: doc.config, into: AppConfig())
        #expect(merged.inputSource == cleaned)

        // 空白 defaultSourceID 应连带清空 defaultSourceName；setRule 更新规则时避免保留旧输入法名
        var dirtyDefault = InputSourceConfig()
        dirtyDefault.defaultSourceID = "   "
        dirtyDefault.defaultSourceName = "残留名称"
        dirtyDefault.setRule(bundleID: "com.apple.Terminal", sourceID: abc, sourceName: "ABC")
        dirtyDefault.setRule(bundleID: "com.apple.Terminal", sourceID: pinyin)
        let normalized = InputSourceConfig.normalized(dirtyDefault)
        #expect(normalized.defaultSourceID == nil)
        #expect(normalized.defaultSourceName == "")
        #expect(normalized.rule(for: "com.apple.Terminal")?.sourceID == pinyin)
        #expect(normalized.rule(for: "com.apple.Terminal")?.sourceName == "")
    }

    @Test func cjkToCjkSwitchStepsThroughASCIIKeyboardLayout() {
        let system = MockInputSourceSystem(activeSourceID: pinyin, frontBundleID: "com.example.Writer")
        let (switcher, _) = makeSwitcher(system: system)

        var cfg = InputSourceConfig()
        cfg.enabled = true
        cfg.setRule(bundleID: "com.example.Writer", sourceID: wubi, sourceName: "五笔")
        switcher.apply(cfg)

        // 两个非键盘布局的 CJK 输入法之间直切，先经过 ABC 键盘布局过渡再切五笔
        switcher.handleAppActivation(previousBundleID: "com.example.Chat", nextBundleID: "com.example.Writer")
        #expect(system.selectCalls == [abc, wubi])
        #expect(system.activeSourceID == wubi)
    }

    @Test func selectFailureAndSecureInputBeforeVerifyAreHandledCleanly() {
        // selectSource 失败（无校验窗口）不应遗留卡住的 pendingSwitch
        let system = MockInputSourceSystem(activeSourceID: pinyin, frontBundleID: "com.apple.Notes")
        system.selectResult = false
        let (switcherNoVerify, _) = makeSwitcher(system: system, verificationDelay: 0)

        var cfg = InputSourceConfig()
        cfg.enabled = true
        cfg.fallbackMode = .rememberLast
        cfg.setRule(bundleID: "com.apple.Terminal", sourceID: abc)
        switcherNoVerify.apply(cfg)

        system.frontBundleID = "com.apple.Terminal"
        switcherNoVerify.handleAppActivation(previousBundleID: "com.apple.Notes", nextBundleID: "com.apple.Terminal")
        #expect(system.selectCalls == [abc])
        #expect(system.activeSourceID == pinyin)

        // 校验触发前系统进入密码安全输入：校验阶段应自动放弃补切
        let systemVerify = MockInputSourceSystem(activeSourceID: pinyin, frontBundleID: "com.apple.Terminal")
        let (switcherVerify, flush) = makeSwitcher(system: systemVerify, verificationDelay: 0.08)
        switcherVerify.apply(cfg)

        switcherVerify.handleAppActivation(previousBundleID: "com.apple.Notes", nextBundleID: "com.apple.Terminal")
        #expect(systemVerify.selectCalls == [abc])
        systemVerify.activeSourceID = pinyin
        systemVerify.secureInput = true
        flush()
        #expect(systemVerify.selectCalls == [abc])
    }

    @Test func postVerifyRetryAbsorbsOwnNotificationAndTracksSubsequentManualSwitch() {
        let system = MockInputSourceSystem(activeSourceID: abc, frontBundleID: "com.apple.Notes")
        let (switcher, flush) = makeSwitcher(system: system, verificationDelay: 0.08)

        var cfg = InputSourceConfig()
        cfg.enabled = true
        cfg.fallbackMode = .rememberLast
        switcher.apply(cfg)

        // 在 Notes 手动切到拼音并切去 Safari
        system.activeSourceID = pinyin
        switcher.handleInputSourceChanged(pinyin)
        #expect(switcher.rememberedSourceID(for: "com.apple.Notes") == pinyin)

        system.frontBundleID = "com.apple.Safari"
        system.activeSourceID = abc
        switcher.handleAppActivation(previousBundleID: "com.apple.Notes", nextBundleID: "com.apple.Safari")
        flush()

        // 切回 Notes：先切拼音，假设 TSM 30ms 回弹回 ABC，80ms 校验补切回拼音
        system.frontBundleID = "com.apple.Notes"
        switcher.handleAppActivation(previousBundleID: "com.apple.Safari", nextBundleID: "com.apple.Notes")
        system.activeSourceID = abc
        switcher.handleInputSourceChanged(abc)
        flush()
        #expect(system.activeSourceID == pinyin)

        // 即使补切通知被系统合并/丢弃，随后用户手动切到五笔依然能被正确记录
        system.activeSourceID = wubi
        switcher.handleInputSourceChanged(wubi)
        #expect(switcher.rememberedSourceID(for: "com.apple.Notes") == wubi)
    }

    @Test func modeChangeDisableLRURecencyLayoutPriorityAndOverlayActivationGuard() {
        var overlay = false
        let sources = [
            KeyboardInputSource(id: "com.example.ascii.ime", name: "ASCII IME", isASCIICapable: true, isKeyboardLayout: false),
            KeyboardInputSource(id: "com.apple.keylayout.British", name: "British", isASCIICapable: true, isKeyboardLayout: true),
            KeyboardInputSource(id: pinyin, name: "简体拼音", isASCIICapable: false, isKeyboardLayout: false),
        ]
        let system = MockInputSourceSystem(sources: sources, activeSourceID: pinyin, frontBundleID: "com.apple.Notes")
        let (switcher, _) = makeSwitcher(system: system, overlayActive: { overlay })

        // preferredASCIISource 应优先选择 ASCII 键盘布局，而不是 ASCII IME
        #expect(switcher.preferredASCIIKeyboardLayout?.id == "com.apple.keylayout.British")
        #expect(switcher.preferredASCIISource?.id == "com.apple.keylayout.British")

        var cfg = InputSourceConfig()
        cfg.enabled = true
        cfg.fallbackMode = .rememberLast
        switcher.apply(cfg)
        #expect(switcher.rememberedSourceID(for: "com.apple.Notes") == pinyin)

        // 浮窗激活期间切应用，不应将浮窗状态写入未记忆应用的记忆表
        overlay = true
        system.frontBundleID = "com.apple.Preview"
        system.activeSourceID = "com.apple.keylayout.British"
        switcher.handleAppActivation(previousBundleID: "com.apple.TextEdit", nextBundleID: "com.apple.Preview")
        #expect(switcher.rememberedSourceID(for: "com.apple.TextEdit") == nil)
        #expect(switcher.rememberedSourceID(for: "com.apple.Preview") == nil)
        overlay = false

        // LRU 刷新：先写 app.0，再写入 maxRememberedApps-1 个其他应用，最后再碰一次 app.0，再写新应用应淘汰 app.1 而保留 app.0
        cfg.fallbackMode = .keepCurrent
        switcher.apply(cfg)
        // 切换出 rememberLast 应清空记忆表
        #expect(switcher.rememberedSourceID(for: "com.apple.Notes") == nil)

        cfg.fallbackMode = .rememberLast
        system.frontBundleID = nil
        switcher.apply(cfg)
        for i in 0..<InputSourceSwitcher.maxRememberedApps {
            system.frontBundleID = "com.example.lru.\(i)"
            switcher.handleInputSourceChanged(pinyin)
        }
        // 重新访问 app.0 刷新其最近使用顺序
        system.frontBundleID = "com.example.lru.0"
        switcher.handleInputSourceChanged("com.apple.keylayout.British")
        // 插入一个新应用触发淘汰：应淘汰最早未访问的 app.1，保留 app.0
        system.frontBundleID = "com.example.lru.new"
        switcher.handleInputSourceChanged(pinyin)
        #expect(switcher.rememberedSourceID(for: "com.example.lru.0") == "com.apple.keylayout.British")
        #expect(switcher.rememberedSourceID(for: "com.example.lru.1") == nil)

        // 关闭开关也应清空记忆表
        cfg.enabled = false
        switcher.apply(cfg)
        #expect(switcher.rememberedSourceID(for: "com.example.lru.0") == nil)
    }

    @Test func indicatorFollowsRealSwitchesRespectsToggleAndHidesOnSleepOrDisable() {
        var overlay = false
        let system = MockInputSourceSystem(activeSourceID: pinyin, frontBundleID: "com.apple.Terminal")
        let indicator = MockInputSourceIndicator()
        let (switcher, flush) = makeSwitcher(
            system: system,
            indicator: indicator,
            overlayActive: { overlay },
            verificationDelay: 0.08
        )

        var cfg = InputSourceConfig()
        cfg.enabled = true
        cfg.showIndicator = true
        cfg.setRule(bundleID: "com.apple.Terminal", sourceID: abc, sourceName: "ABC")
        switcher.apply(cfg)

        // 自动切换：展示一次 ABC，随后的系统回执通知不应重复弹出
        switcher.handleAppActivation(previousBundleID: "com.example.Chat", nextBundleID: "com.apple.Terminal")
        switcher.handleInputSourceChanged(abc)
        flush()
        #expect(indicator.shownSources.map(\.id) == [abc])

        // 目标已是当前输入源：不重复弹浮标
        switcher.handleAppActivation(previousBundleID: "com.apple.Safari", nextBundleID: "com.apple.Terminal")
        flush()
        #expect(indicator.shownSources.map(\.id) == [abc])

        // 应用内手动切到拼音：弹出一次拼音浮标
        system.activeSourceID = pinyin
        switcher.handleInputSourceChanged(pinyin)
        #expect(indicator.shownSources.map(\.id) == [abc, pinyin])

        // 密码安全输入或浮窗激活期间不弹浮标
        system.secureInput = true
        system.activeSourceID = abc
        switcher.handleInputSourceChanged(abc)
        system.secureInput = false
        overlay = true
        system.activeSourceID = wubi
        switcher.handleInputSourceChanged(wubi)
        overlay = false
        #expect(indicator.shownSources.map(\.id) == [abc, pinyin])

        // 关闭浮标开关或睡眠时立即隐藏且不再弹出
        cfg.showIndicator = false
        switcher.apply(cfg)
        #expect(indicator.hideCount >= 1)
        system.activeSourceID = abc
        switcher.handleInputSourceChanged(abc)
        #expect(indicator.shownSources.map(\.id) == [abc, pinyin])

        let hidesBeforeSleep = indicator.hideCount
        switcher.handleWillSleep()
        #expect(indicator.hideCount == hidesBeforeSleep + 1)
    }

    @Test func indicatorPlacementCentersNearBottomAndClampsInsideVisibleFrame() {
        let standard = InputSourceIndicator.placementFrame(
            panelSize: NSSize(width: 120, height: 34),
            visibleFrame: CGRect(x: 0, y: 70, width: 1440, height: 805)
        )
        #expect(standard.width == 120)
        #expect(standard.height == 34)
        #expect(abs(standard.midX - 720) <= 1)
        #expect(standard.minY == 154)

        // 副屏负坐标且超长名称时应钳位在安全边距和最大宽度内
        let secondary = InputSourceIndicator.placementFrame(
            panelSize: NSSize(width: 420, height: 34),
            visibleFrame: CGRect(x: -1920, y: 0, width: 1920, height: 1055)
        )
        #expect(secondary.width <= 260)
        #expect(secondary.minX >= -1920 + 16)
        #expect(secondary.maxX <= -16)

        // 极矮屏幕区域不越界
        let tiny = InputSourceIndicator.placementFrame(
            panelSize: NSSize(width: 120, height: 34),
            visibleFrame: CGRect(x: 0, y: 0, width: 300, height: 90)
        )
        #expect(tiny.minY >= 16)
        #expect(tiny.maxY <= 90 - 16)
    }
}
