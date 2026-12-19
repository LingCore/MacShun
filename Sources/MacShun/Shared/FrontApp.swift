// SPDX-License-Identifier: MIT

import AppKit
import Carbon

/// 记录当前在前台的应用和当前输入法。
/// 在主线程上更新，事件拦截线程随时可以读。
final class FrontAppTracker {
    static let shared = FrontAppTracker()

    let current = Locked(AppIdentity())
    /// 当前输入源的标识，例如 com.sogou.inputmethod.sogou.pinyin。
    let inputSourceID = Locked<String?>(nil)
    /// 本程序的剪贴板面板是否正在接收键盘输入。面板不会把本程序切到前台，所以要单独记。
    let clipboardPanelActive = Locked(false)
    /// 本程序的文件搜索框是否正在接收键盘输入，同上。
    let fileSearchPanelActive = Locked(false)
    /// 贴靠助手是否正在接收键盘输入，同上。
    let snapAssistActive = Locked(false)
    let captureActive = Locked(false)
    let scrollingCaptureActive = Locked(false)
    /// 设置里正在录快捷键（鼠标侧键）：键盘规则先停一下，录下用户实际按的键
    let recordingShortcut = Locked(false)
    /// 最近一次按键的键盘是哪种布局（Win 键发出 ⌘ 还是 ⌥），鼠标侧键按快捷键时要按它发出修饰键
    let keyboardLayout = Locked(KeyboardLayoutKind.windows)
    /// 切到另一个应用时在主线程回调，传入切换前的前台应用标识（用于快速 Cmd+C → Cmd+Tab 归属来源应用）。
    var onApplicationWillSwitch: ((String?) -> Void)?
    /// 切到另一个应用并更新 `current` 后在主线程回调，传入切换前后的前台应用标识。
    var onApplicationDidActivate: ((String?, String?) -> Void)?
    /// 当前键盘输入源发生变化时在主线程回调。
    var onInputSourceChanged: ((String?) -> Void)?

    private var observers: [NSObjectProtocol] = []

    func start() {
        update(NSWorkspace.shared.frontmostApplication, notifySwitch: false)
        updateInputSource(notify: false)

        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            self?.update(note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, notifySwitch: true)
        })
        // 输入法切换的通知。输入源接口只能在主线程上调用，所以在这里读好存起来。
        observers.append(DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.updateInputSource(notify: true)
        })
    }

    private func update(_ app: NSRunningApplication?, notifySwitch: Bool) {
        let previous = current.get().bundleID
        let next = AppIdentity(bundleID: app?.bundleIdentifier, name: app?.localizedName)
        let changed = notifySwitch && previous != next.bundleID
        if changed {
            onApplicationWillSwitch?(previous)
        }
        current.set(next)
        if changed {
            onApplicationDidActivate?(previous, next.bundleID)
        }
        CaptureClipboard.general.refreshIfNeeded()
    }

    private func updateInputSource(notify: Bool) {
        let id: String?
        if let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
           let pointer = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) {
            id = Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
        } else {
            id = nil
        }
        let previous = inputSourceID.get()
        inputSourceID.set(id)
        if notify && previous != id {
            onInputSourceChanged?(id)
        }
    }
}
