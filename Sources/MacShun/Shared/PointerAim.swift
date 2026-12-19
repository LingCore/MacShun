// SPDX-License-Identifier: MIT

import CoreGraphics

/// “菜单/预览安全三角”判定（移植自 Win顺 `PointerAim.h/.cpp`，#713）。
///
/// 当鼠标斜着移向侧边预览浮窗时，会经过列表中其他条目。
/// 若当前指针仍在「几像素前的位置 → 目标区域近侧两角」构成的三角形内，
/// 则视为正在移向目标，暂不把悬停切换成路过的条目。
struct PointerAim {
    /// 容差扩展到目标区域两角之外的像素数。
    static let slop: CGFloat = 6
    /// 保留的历史位置个数（旧到新）。
    private static let maxTrace = 6
    /// 至少回溯这么远作为起点，滤掉手部微小抖动。
    private static let minStep: CGFloat = 5

    private var trace: [CGPoint] = []

    /// 判断 `at` 是否处于从 `from` 移向 `target` 的安全三角内（已经在 `target` 内返回 false）。
    static func towards(from: CGPoint, at: CGPoint, target: CGRect) -> Bool {
        guard !target.isEmpty, !target.isNull else { return false }
        func upright(_ x: CGFloat) -> Bool {
            inTriangle(at, from, CGPoint(x: x, y: target.minY - slop), CGPoint(x: x, y: target.maxY + slop))
        }
        func level(_ y: CGFloat) -> Bool {
            inTriangle(at, from, CGPoint(x: target.minX - slop, y: y), CGPoint(x: target.maxX + slop, y: y))
        }
        if from.x <= target.minX { return upright(target.minX) }
        if from.x >= target.maxX { return upright(target.maxX) }
        if from.y <= target.minY { return level(target.minY) }
        if from.y >= target.maxY { return level(target.maxY) }
        return false
    }

    /// 记录指针到达 `at`（全局坐标），返回它是否正朝 `target` 移动。
    mutating func heading(at: CGPoint, target: CGRect, within: CGRect = .null) -> Bool {
        if trace.last != at {
            trace.append(at)
            if trace.count > Self.maxTrace { trace.removeFirst() }
        }
        guard !target.isEmpty, !target.isNull else { return false }
        for from in trace.reversed() {
            if abs(from.x - at.x) + abs(from.y - at.y) < Self.minStep { continue }
            let insideWithin = within.isNull || within.isEmpty || within.contains(from)
            return insideWithin && Self.towards(from: from, at: at, target: target)
        }
        return false
    }

    mutating func forget() {
        trace.removeAll(keepingCapacity: true)
    }

    private static func inTriangle(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> Bool {
        func cross(_ u: CGPoint, _ v: CGPoint, _ w: CGPoint) -> CGFloat {
            (u.x - w.x) * (v.y - w.y) - (v.x - w.x) * (u.y - w.y)
        }
        let d1 = cross(p, a, b)
        let d2 = cross(p, b, c)
        let d3 = cross(p, c, a)
        let hasNeg = (d1 < 0) || (d2 < 0) || (d3 < 0)
        let hasPos = (d1 > 0) || (d2 > 0) || (d3 > 0)
        return !(hasNeg && hasPos)
    }
}
