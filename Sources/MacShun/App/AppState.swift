// SPDX-License-Identifier: MIT

import AppKit
import ServiceManagement

/// 设置界面要显示的运行状态。只在主线程上修改。
final class AppState: ObservableObject {
    @Published var accessibilityGranted = Permissions.accessibility
    @Published var inputMonitoringGranted = Permissions.inputMonitoring
    @Published var eventTapRunning = false
    @Published var mice: [MouseDevice] = []
    /// “系统设置 → 鼠标 → 跟踪速度”，指针速度没有单独调过时用它。
    @Published var systemPointerSpeed = 1.0
    /// “系统设置 → 辅助功能 → 显示 → 指针大小”，光标大小没单独调过时用它。
    @Published var systemCursorScale = 1.0
    /// 设置里列出的键盘：这次运行中打过字的，或者以前用过的。
    @Published var keyboards: [InputDevice] = []
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published var pasteboardAccess = PasteboardAccess.status
    /// 可选：有了它才能改系统设置里的指针大小。在系统设置里开关它，要重启 Mac顺 才生效，
    /// 所以只在启动时查一次，和 Mac顺 实际能不能用它一致
    let fullDiskAccessGranted = Permissions.fullDiskAccess
    let launchedAt: TimeInterval = ProcessInfo.processInfo.systemUptime

    var allGood: Bool { accessibilityGranted && inputMonitoringGranted && eventTapRunning }

    func refreshPermissions() {
        let ax = Permissions.accessibility
        let im = Permissions.inputMonitoring
        if ax != accessibilityGranted { accessibilityGranted = ax }
        if im != inputMonitoringGranted { inputMonitoringGranted = im }
        let pb = PasteboardAccess.status
        if pb != pasteboardAccess { pasteboardAccess = pb }
    }

    func refreshLoginItem() {
        let enabled = SMAppService.mainApp.status == .enabled
        if launchAtLogin != enabled { launchAtLogin = enabled }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            Log.app.error("设置开机自启失败：\(error.localizedDescription, privacy: .public)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// 重启后要打开设置窗口时带的参数
    static let showSettingsArgument = "--show-settings"

    /// 重新启动本程序。有时授予“输入监控”权限后要重启才生效；更新装好后也用它打开新版本。
    static func relaunch(showSettings: Bool = false) {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        let args = showSettings ? " --args \(showSettingsArgument)" : ""
        // open 在旧进程退出前只会激活旧实例。等待放在子进程，不能因保存数据耗时就提前打开。
        let command = """
        i=0
        while kill -0 "$1" 2>/dev/null; do
            [ "$i" -lt 450 ] || exit 1
            /bin/sleep 0.2
            i=$((i+1))
        done
        exec /usr/bin/open "$0"\(args)
        """
        task.arguments = ["-c", command, path, "\(getpid())"]
        do {
            try task.run()
        } catch {
            Log.app.error("无法启动重启助手，保留当前进程：\(error.localizedDescription, privacy: .public)")
            return
        }
        NSApp.terminate(nil)
    }
}
