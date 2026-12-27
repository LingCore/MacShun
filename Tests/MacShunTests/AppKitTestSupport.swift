// SPDX-License-Identifier: MIT

import AppKit
import Testing

extension NSButton {
    /// 测试宿主由 Swift 并发运行时驱动主循环。可见按钮的 performClick 会为按下动画
    /// 调用 nextEvent，可能让宿主在异步测试完成前退出。直接走控件的状态切换和 target-action。
    @MainActor
    func sendTestClick(sourceLocation: SourceLocation = #_sourceLocation) throws {
        try #require(isEnabled, sourceLocation: sourceLocation)
        let selector = try #require(action, sourceLocation: sourceLocation)
        setNextState()
        let sent = sendAction(selector, to: target)
        try #require(sent, sourceLocation: sourceLocation)
    }
}
