// SPDX-License-Identifier: MIT

import AppKit
import Carbon
import Foundation

/// 系统当前已启用且可选中的键盘输入源。
struct KeyboardInputSource: Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let isASCIICapable: Bool
    let isKeyboardLayout: Bool
}

/// 抽象 Carbon TIS 与系统状态读写，便于单元测试在无真机输入源变更下完整验证状态机。
/// 所有实现必须在主线程调用（Carbon Text Input Sources 非线程安全）。
@MainActor
protocol InputSourceSystem {
    func enabledSources() -> [KeyboardInputSource]
    func currentSourceID() -> String?
    @discardableResult func selectSource(id: String) -> Bool
    func isSecureInputEnabled() -> Bool
    func frontmostBundleID() -> String?
}

@MainActor
struct CarbonInputSourceSystem: InputSourceSystem {
    func enabledSources() -> [KeyboardInputSource] {
        let filter: [CFString: Any] = [
            kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource as CFString,
            kTISPropertyInputSourceIsSelectCapable: kCFBooleanTrue as Any,
            kTISPropertyInputSourceIsEnabled: kCFBooleanTrue as Any,
        ]
        guard let rawList = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] else {
            return []
        }
        let containerType = kTISTypeKeyboardInputMethodModeEnabled as String
        let layoutType = kTISTypeKeyboardLayout as String
        var seen = Set<String>()
        var result: [KeyboardInputSource] = []

        for source in rawList {
            guard let id = stringProperty(source, kTISPropertyInputSourceID), !id.isEmpty else { continue }
            let type = stringProperty(source, kTISPropertyInputSourceType) ?? ""
            if type == containerType { continue }
            guard seen.insert(id).inserted else { continue }
            let localized = stringProperty(source, kTISPropertyLocalizedName)
            let name = (localized?.isEmpty == false) ? localized! : id
            let ascii = boolProperty(source, kTISPropertyInputSourceIsASCIICapable)
            result.append(KeyboardInputSource(
                id: id,
                name: name,
                isASCIICapable: ascii,
                isKeyboardLayout: type == layoutType
            ))
        }
        return result
    }

    func currentSourceID() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        return stringProperty(source, kTISPropertyInputSourceID)
    }

    @discardableResult
    func selectSource(id: String) -> Bool {
        let filter: [CFString: Any] = [
            kTISPropertyInputSourceID: id as CFString,
            kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource as CFString,
            kTISPropertyInputSourceIsSelectCapable: kCFBooleanTrue as Any,
            kTISPropertyInputSourceIsEnabled: kCFBooleanTrue as Any,
        ]
        let containerType = kTISTypeKeyboardInputMethodModeEnabled as String
        guard let rawList = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource],
              let target = rawList.first(where: { stringProperty($0, kTISPropertyInputSourceType) != containerType }) else {
            Log.keyboard.warning("未能找到已启用的输入源：\(id, privacy: .public)")
            return false
        }
        let status = TISSelectInputSource(target)
        if status != noErr {
            Log.keyboard.error("切换输入源失败（status=\(status, privacy: .public)）：\(id, privacy: .public)")
            return false
        }
        return true
    }

    func isSecureInputEnabled() -> Bool {
        IsSecureEventInputEnabled()
    }

    func frontmostBundleID() -> String? {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }

    private func stringProperty(_ source: TISInputSource, _ key: CFString) -> String? {
        guard let ptr = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }

    private func boolProperty(_ source: TISInputSource, _ key: CFString) -> Bool {
        guard let ptr = TISGetInputSourceProperty(source, key) else { return false }
        return Unmanaged<CFBoolean>.fromOpaque(ptr).takeUnretainedValue() == kCFBooleanTrue
    }
}

/// 按应用自动切换默认输入法。
/// 仅在主线程调用公开 Carbon TIS 与 NSWorkspace 事件，无需辅助功能或输入监控权限，空闲零唤醒。
@MainActor
final class InputSourceSwitcher: ObservableObject {
    static let shared = InputSourceSwitcher()

    /// 瞬时系统 UI / 权限弹窗 / 锁屏进程：切入时不改动输入法，也不污染应用记忆。
    nonisolated static let systemIgnoredBundleIDs: Set<String> = [
        "com.apple.UserNotificationCenter",
        "com.apple.SecurityAgent",
        "com.apple.coreservices.uiagent",
        "com.apple.loginwindow",
        "com.apple.ScreenSaver.Engine",
        "com.apple.notificationcenterui",
        "com.apple.controlcenter",
    ]

    /// 记住各应用上次输入法的内存上限（按最近使用淘汰，防止长期运行无限增长）。
    nonisolated static let maxRememberedApps = 200

    /// 切换应用后做一次防回弹校验的延迟：部分 Electron / Chromium 应用在激活后约 20–60ms 才会恢复 TSM 文档上下文。
    nonisolated static let defaultVerificationDelay: TimeInterval = 0.08

    @Published private(set) var availableSources: [KeyboardInputSource] = []

    private struct PendingSwitch {
        let bundleID: String
        let sourceID: String
        let generation: Int
        var verifying: Bool
    }

    private let system: any InputSourceSystem
    private let indicator: any InputSourceIndicatorPresenting
    private let selfBundleID: String
    private let isOverlayActive: () -> Bool
    private let verificationDelay: TimeInterval
    private let scheduleAfter: (TimeInterval, @escaping @MainActor () -> Void) -> Void

    private var config = InputSourceConfig()
    private var switchGeneration = 0
    private var pendingSwitch: PendingSwitch?
    private var rememberedSources: [String: String] = [:]
    private var rememberedOrder: [String] = []
    private var enabledSourcesObserver: NSObjectProtocol?

    init(
        system: (any InputSourceSystem)? = nil,
        indicator: (any InputSourceIndicatorPresenting)? = nil,
        selfBundleID: String = Bundle.main.bundleIdentifier ?? "io.github.lingcore.winshun",
        isOverlayActive: @escaping () -> Bool = {
            FrontAppTracker.shared.clipboardPanelActive.get()
                || FrontAppTracker.shared.fileSearchPanelActive.get()
                || FrontAppTracker.shared.captureActive.get()
                || FrontAppTracker.shared.scrollingCaptureActive.get()
                || FrontAppTracker.shared.snapAssistActive.get()
                || FrontAppTracker.shared.recordingShortcut.get()
        },
        observeSystemNotifications: Bool = true,
        verificationDelay: TimeInterval = InputSourceSwitcher.defaultVerificationDelay,
        scheduleAfter: ((TimeInterval, @escaping @MainActor () -> Void) -> Void)? = nil
    ) {
        self.system = system ?? CarbonInputSourceSystem()
        self.indicator = indicator ?? InputSourceIndicator.shared
        self.selfBundleID = selfBundleID
        self.isOverlayActive = isOverlayActive
        self.verificationDelay = verificationDelay
        self.scheduleAfter = scheduleAfter ?? { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MainActor.assumeIsolated { work() }
            }
        }
        refreshSources()
        if observeSystemNotifications {
            enabledSourcesObserver = DistributedNotificationCenter.default().addObserver(
                forName: NSNotification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshSources() }
            }
        }
    }

    deinit {
        if let observer = enabledSourcesObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
    }

    // MARK: - 公开状态与界面辅助

    /// 优先选择系统启用的 ASCII 键盘布局（如 ABC / U.S.），避免误选仅支持 ASCII 的第三方输入法。
    var preferredASCIIKeyboardLayout: KeyboardInputSource? {
        availableSources.first { $0.id == "com.apple.keylayout.ABC" && $0.isKeyboardLayout }
            ?? availableSources.first { $0.id == "com.apple.keylayout.US" && $0.isKeyboardLayout }
            ?? availableSources.first { $0.isKeyboardLayout && $0.isASCIICapable }
    }

    var preferredASCIISource: KeyboardInputSource? {
        preferredASCIIKeyboardLayout
            ?? availableSources.first { $0.isASCIICapable }
            ?? availableSources.first
    }

    func displayName(for sourceID: String, fallbackName: String = "") -> String {
        if let match = availableSources.first(where: { $0.id == sourceID }) {
            return match.name
        }
        return fallbackName.isEmpty ? sourceID : fallbackName
    }

    func isSourceAvailable(_ sourceID: String) -> Bool {
        availableSources.contains { $0.id == sourceID }
    }

    func rememberedSourceID(for bundleID: String) -> String? {
        rememberedSources[bundleID]
    }

    func refreshSources() {
        let sources = system.enabledSources()
        if sources != availableSources {
            availableSources = sources
        }
    }

    // MARK: - 配置与生命周期

    func apply(_ newConfig: InputSourceConfig) {
        let wasEnabled = config.enabled
        let previousFallback = config.fallbackMode
        config = newConfig

        if !newConfig.enabled {
            cancelPendingSwitch()
            clearRememberedSources()
            indicator.hide()
            return
        }

        if !newConfig.showIndicator {
            indicator.hide()
        }

        if previousFallback == .rememberLast && newConfig.fallbackMode != .rememberLast {
            clearRememberedSources()
        }

        if !wasEnabled || availableSources.isEmpty {
            refreshSources()
        }

        if newConfig.fallbackMode == .rememberLast,
           (!wasEnabled || previousFallback != .rememberLast) {
            seedFrontmostIfNeeded()
        }
    }

    func handleWillSleep() {
        cancelPendingSwitch()
        indicator.hide()
    }

    func stop() {
        config.enabled = false
        cancelPendingSwitch()
        clearRememberedSources()
        indicator.hide()
        if let observer = enabledSourcesObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            enabledSourcesObserver = nil
        }
    }

    // MARK: - 事件驱动切换

    /// 切换到另一个前台应用时由 `FrontAppTracker` 在主线程调用。
    func handleAppActivation(previousBundleID: String?, nextBundleID: String?) {
        guard config.enabled else { return }
        let currentBefore = system.currentSourceID()
        let secureInput = system.isSecureInputEnabled()
        let overlayActive = isOverlayActive()

        // 若离开的应用尚未记录过记忆输入法，在触发新应用切换或进入系统弹窗前先记下离开时的输入源。
        if config.fallbackMode == .rememberLast,
           !overlayActive,
           !secureInput,
           let prev = previousBundleID,
           !prev.isEmpty,
           !isIgnored(bundleID: prev),
           config.rule(for: prev) == nil,
           rememberedSources[prev] == nil,
           let currentBefore {
            recordRemembered(bundleID: prev, sourceID: currentBefore)
        }

        guard let next = nextBundleID, !next.isEmpty, !isIgnored(bundleID: next) else {
            cancelPendingSwitch()
            return
        }

        guard let target = resolveTargetSourceID(for: next) else {
            cancelPendingSwitch()
            if config.fallbackMode == .rememberLast,
               !overlayActive,
               !secureInput,
               rememberedSources[next] == nil,
               let currentBefore {
                recordRemembered(bundleID: next, sourceID: currentBefore)
            }
            return
        }

        guard !secureInput else {
            cancelPendingSwitch()
            return
        }

        if !isSourceAvailable(target) {
            refreshSources()
            guard isSourceAvailable(target) else {
                cancelPendingSwitch()
                return
            }
        }

        switchGeneration += 1
        let gen = switchGeneration
        let willVerify = verificationDelay > 0
        let needsSwitch = currentBefore != target

        if needsSwitch || willVerify {
            pendingSwitch = PendingSwitch(bundleID: next, sourceID: target, generation: gen, verifying: willVerify)
        } else {
            pendingSwitch = nil
        }

        if needsSwitch {
            let switched = performSelectSource(targetID: target, fromSourceID: currentBefore)
            if switched {
                presentIndicatorIfEnabled(for: target)
            } else if !willVerify {
                pendingSwitch = nil
            }
        }

        if willVerify {
            scheduleAfter(verificationDelay) { [weak self] in
                self?.verifySwitch(expectedGeneration: gen, bundleID: next, targetSourceID: target)
            }
        }
    }

    /// 系统选中键盘输入源变化时由 `FrontAppTracker` 在主线程调用。
    func handleInputSourceChanged(_ sourceID: String?) {
        guard config.enabled else { return }
        guard let newID = sourceID ?? system.currentSourceID() else { return }

        if let pending = pendingSwitch, pending.generation == switchGeneration {
            if newID == pending.sourceID {
                if !pending.verifying {
                    pendingSwitch = nil
                }
                return
            }
            if pending.verifying {
                // 仍在激活稳定窗口内，通常是应用 TSM 恢复旧文档输入源；交由校验回调兜底，不污染记忆。
                return
            }
            // 已稳定后的手动切换：清除程序切换标记并正常记录。
            pendingSwitch = nil
        }

        let secureInput = system.isSecureInputEnabled()
        let overlayActive = isOverlayActive()
        if !secureInput && !overlayActive {
            presentIndicatorIfEnabled(for: newID)
        }

        guard config.fallbackMode == .rememberLast,
              !overlayActive,
              !secureInput,
              let front = system.frontmostBundleID(),
              !front.isEmpty,
              !isIgnored(bundleID: front),
              config.rule(for: front) == nil else {
            return
        }
        recordRemembered(bundleID: front, sourceID: newID)
    }

    // MARK: - 内部策略与记忆管理

    func resolveTargetSourceID(for bundleID: String) -> String? {
        if let explicit = config.rule(for: bundleID)?.sourceID, !explicit.isEmpty {
            return explicit
        }
        switch config.fallbackMode {
        case .keepCurrent:
            return nil
        case .rememberLast:
            return rememberedSources[bundleID]
        case .useDefault:
            guard let id = config.defaultSourceID, !id.isEmpty else { return nil }
            return id
        }
    }

    func isIgnored(bundleID: String) -> Bool {
        bundleID == selfBundleID || Self.systemIgnoredBundleIDs.contains(bundleID)
    }

    /// 在两个非键盘布局的 CJK/第三方输入法之间直切时，先经 ASCII 键盘布局过渡再切目标输入法，
    /// 规避 macOS HIToolbox 偶发的 IMKit 会话未卸载/未挂接（假切换）问题。
    @discardableResult
    private func performSelectSource(targetID: String, fromSourceID: String?) -> Bool {
        if let fromID = fromSourceID,
           fromID != targetID,
           let fromSource = availableSources.first(where: { $0.id == fromID }),
           let targetSource = availableSources.first(where: { $0.id == targetID }),
           !fromSource.isKeyboardLayout,
           !targetSource.isKeyboardLayout,
           let asciiLayout = preferredASCIIKeyboardLayout,
           asciiLayout.id != targetID {
            _ = system.selectSource(id: asciiLayout.id)
        }
        return system.selectSource(id: targetID)
    }

    private func verifySwitch(expectedGeneration gen: Int, bundleID: String, targetSourceID target: String) {
        guard config.enabled,
              switchGeneration == gen,
              pendingSwitch?.generation == gen else {
            return
        }
        pendingSwitch?.verifying = false

        guard system.frontmostBundleID() == bundleID,
              !system.isSecureInputEnabled() else {
            pendingSwitch = nil
            return
        }

        let actual = system.currentSourceID()
        if actual != target {
            if performSelectSource(targetID: target, fromSourceID: actual) {
                presentIndicatorIfEnabled(for: target)
            } else {
                pendingSwitch = nil
            }
            // 若成功补切，保留 pendingSwitch(verifying: false) 吸收本次补切产生的异步通知。
        } else {
            pendingSwitch = nil
        }
    }

    private func presentIndicatorIfEnabled(for sourceID: String) {
        guard config.enabled, config.showIndicator else { return }
        if let source = availableSources.first(where: { $0.id == sourceID }) {
            indicator.show(source: source)
            return
        }
        refreshSources()
        if let source = availableSources.first(where: { $0.id == sourceID }) {
            indicator.show(source: source)
        }
    }

    private func seedFrontmostIfNeeded() {
        guard !isOverlayActive(),
              !system.isSecureInputEnabled(),
              let front = system.frontmostBundleID(),
              !front.isEmpty,
              !isIgnored(bundleID: front),
              config.rule(for: front) == nil,
              let current = system.currentSourceID() else {
            return
        }
        recordRemembered(bundleID: front, sourceID: current)
    }

    private func recordRemembered(bundleID: String, sourceID: String) {
        rememberedSources[bundleID] = sourceID
        if let existing = rememberedOrder.firstIndex(of: bundleID) {
            rememberedOrder.remove(at: existing)
        }
        rememberedOrder.append(bundleID)
        while rememberedOrder.count > Self.maxRememberedApps {
            let evicted = rememberedOrder.removeFirst()
            rememberedSources.removeValue(forKey: evicted)
        }
    }

    private func cancelPendingSwitch() {
        switchGeneration += 1
        pendingSwitch = nil
    }

    private func clearRememberedSources() {
        rememberedSources.removeAll()
        rememberedOrder.removeAll()
    }
}
