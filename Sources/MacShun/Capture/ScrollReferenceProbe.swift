// SPDX-License-Identifier: MIT

import ApplicationServices
import Foundation

/// 仅在本次长截图的取帧串行队列上使用。只读元素矩形，不读文本，也不发送滚动事件。
final class ScrollReferenceProbe {
    private let elements: [AXUIElement]
    private let landmarks: ScrollLandmarks
    private var timeouts = 0

    init?(pid: pid_t, area: CGRect, scale: CGFloat) {
        guard pid > 0, pid != getpid(), AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.012)
        let deadline = ProcessInfo.processInfo.systemUptime + 0.075
        var candidates = [AXUIElement]()
        var rects = [CGRect]()
        for (x, y) in [(0.35, 0.30), (0.65, 0.70), (0.50, 0.50)] {
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            var hit: AXUIElement?
            let point = CGPoint(x: area.minX + area.width * x, y: area.minY + area.height * y)
            guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
                  var current = hit else { continue }
            for _ in 0..<16 {
                guard ProcessInfo.processInfo.systemUptime < deadline,
                      !candidates.contains(where: { CFEqual($0, current) }) else { break }
                AXUIElementSetMessagingTimeout(current, 0.004)
                if let rect: CGRect = current.axValue("AXFrame", type: .cgRect), rect.contains(point) {
                    candidates.append(current)
                    rects.append(rect)
                }
                guard let parent = current.axElement(kAXParentAttribute) else { break }
                current = parent
            }
        }
        guard let landmarks = ScrollLandmarks(frames: rects, area: area, scale: scale) else { return nil }
        self.landmarks = landmarks
        elements = landmarks.indices.map { candidates[$0] }
    }

    func read() -> Int? {
        guard timeouts < 3 else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.006
        var frames = [CGRect?]()
        for element in elements {
            let rect: CGRect? = element.axValue("AXFrame", type: .cgRect)
            guard ProcessInfo.processInfo.systemUptime <= deadline else {
                timeouts += 1
                return nil
            }
            frames.append(rect)
        }
        guard let result = landmarks.offset(frames) else {
            timeouts += 1
            return nil
        }
        timeouts = 0
        return result
    }
}
