// SPDX-License-Identifier: MIT

import CoreGraphics
import Foundation

/// 截图悬停框平滑过渡与防闪烁状态机（移植自 WinShun `HoverMotion`，#761）：
/// - 穿过元素间隙误触父容器时短暂停留，避免整窗闪烁；
/// - 指针高速滑过或连续跳格时暂缓过渡目标，刹车/停稳后立刻滑向最终落点；
/// - 四条边各自使用解析临界阻尼弹簧（零过冲、帧率无关），停稳后自动停止显示帧驱动。
struct CaptureHoverMotion {
    enum Speed: String, Codable, CaseIterable {
        case off, fast, normal, slow

        var omega: Double {
            switch self {
            case .fast: 60.0
            case .normal: 46.0
            case .slow: 32.0
            case .off: 0.0
            }
        }

        var jumpOmega: Double {
            switch self {
            case .fast: 50.0
            case .normal: 38.0
            case .slow: 26.0
            case .off: 0.0
            }
        }

        var holdSeconds: Double {
            switch self {
            case .fast: 0.065
            case .normal: 0.085
            case .slow: 0.110
            case .off: 0.0
            }
        }

        var cruiseHoldSeconds: Double {
            switch self {
            case .fast: 0.190
            case .normal: 0.260
            case .slow: 0.340
            case .off: 0.0
            }
        }

        var transitHoldSeconds: Double {
            switch self {
            case .fast: 0.065
            case .normal: 0.095
            case .slow: 0.130
            case .off: 0.0
            }
        }

        var stillLandSeconds: Double {
            switch self {
            case .fast: 0.018
            case .normal: 0.024
            case .slow: 0.032
            case .off: 0.0
            }
        }

        var containerLandSeconds: Double {
            switch self {
            case .fast: 0.030
            case .normal: 0.042
            case .slow: 0.055
            case .off: 0.0
            }
        }
    }

    private struct Edge {
        var pos: Double = 0
        var vel: Double = 0
    }

    private enum HoldReason { case none, container, transit }

    private static let transitSpeed: Double = 420.0
    private static let hopSpeed: Double = 200.0
    private static let jumpSpeed: Double = 190.0
    private static let landSpeed: Double = 140.0
    private static let containerMoveSpeed: Double = 80.0
    private static let brakePeakSpeed: Double = 420.0
    private static let brakeCeiling: Double = 260.0
    private static let brakeRatio: Double = 0.35
    private static let hopWindowSec: Double = 0.150
    private static let areaJumpRatio: Double = 2.2
    private static let stopPoints: Double = 0.5
    private static let stopVelocity: Double = 14.0

    private(set) var speed: Speed = .normal
    private(set) var current: CGRect = .zero
    private(set) var committed: CGRect = .zero
    private var lastTarget: CGRect = .zero
    private var pending: CGRect = .zero
    private var edges: [Edge] = Array(repeating: Edge(), count: 4)
    private(set) var holding = false
    private var holdReason: HoldReason = .none
    private var holdElapsed: Double = 0
    private var holdLimit: Double = 0
    private var pointerSpeed: Double = 0
    private var peakSpeed: Double = 0
    private var stillTime: Double = 0
    private var clockSec: Double = 0
    private var hopTimes: [Double] = []
    private var commitOmega: Double = 0
    private var moving = false

    var active: Bool { holding || moving }

    static func isContainerExpansion(from: CGRect, to: CGRect) -> Bool {
        guard !from.isEmpty, !to.isEmpty, from != to else { return false }
        let fromArea = Double(from.width) * Double(from.height)
        let toArea = Double(to.width) * Double(to.height)
        guard toArea >= fromArea * 2.0 else { return false }
        let overlap = from.intersection(to)
        guard !overlap.isNull, !overlap.isEmpty else { return false }
        let overlapArea = Double(overlap.width) * Double(overlap.height)
        return overlapArea >= fromArea * 0.8
    }

    static func areaRatio(_ a: CGRect, _ b: CGRect) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 1.0 }
        let aa = max(1.0, Double(a.width) * Double(a.height))
        let ab = max(1.0, Double(b.width) * Double(b.height))
        return aa >= ab ? (aa / ab) : (ab / aa)
    }

    @discardableResult
    mutating func setSpeed(_ next: Speed) -> Bool {
        guard speed != next else { return false }
        speed = next
        if speed == .off { return snapToLatest() }
        return false
    }

    @discardableResult
    mutating func notePointerMove(pointsPerSecond: Double, dtSeconds: Double = 0) -> Bool {
        if !active && dtSeconds > 0 && dtSeconds.isFinite {
            clockSec += min(dtSeconds, 1.0)
        }
        let v = pointsPerSecond.isFinite ? min(max(pointsPerSecond, 0), 20_000) : 0
        pointerSpeed = v
        if dtSeconds > 0 && dtSeconds.isFinite {
            peakSpeed = max(peakSpeed * exp(-min(dtSeconds, 1.0) / 0.12), v)
        } else {
            peakSpeed = max(peakSpeed, v)
        }
        stillTime = 0
        if holding && holdReason == .transit && isBraking {
            return commitPending()
        }
        return false
    }

    @discardableResult
    mutating func reset() -> Bool {
        let was = !current.isEmpty || !committed.isEmpty || holding || moving
        current = .zero
        committed = .zero
        lastTarget = .zero
        pending = .zero
        edges = Array(repeating: Edge(), count: 4)
        holding = false
        holdReason = .none
        holdElapsed = 0
        holdLimit = 0
        pointerSpeed = 0
        peakSpeed = 0
        stillTime = 0
        clockSec = 0
        hopTimes.removeAll(keepingCapacity: true)
        commitOmega = 0
        moving = false
        return was
    }

    @discardableResult
    mutating func snapToLatest() -> Bool {
        let goal = holding ? pending : committed
        if goal.isEmpty { return reset() }
        return snapTo(goal)
    }

    @discardableResult
    mutating func setTarget(_ target: CGRect?, immediate: Bool = false) -> Bool {
        guard let target, !target.isEmpty else { return reset() }
        if speed == .off || committed.isEmpty {
            return snapTo(target)
        }
        let container = Self.isContainerExpansion(from: committed, to: target)
        if target != lastTarget {
            lastTarget = target
            if !container { recordHop() }
        }
        if target == committed {
            let hadHold = holding
            clearHold()
            return hadHold
        }
        if !immediate {
            let ratio = Self.areaRatio(committed, target)
            let rapidHop = recentHops >= 2 && pointerSpeed >= Self.hopSpeed
            let braking = isBraking
            var limit = 0.0
            var reason: HoldReason = .none
            if container {
                limit = pointerSpeed >= Self.containerMoveSpeed ? speed.cruiseHoldSeconds : speed.holdSeconds
                reason = .container
            } else if !braking && pointerSpeed >= Self.transitSpeed {
                limit = speed.cruiseHoldSeconds
                reason = .transit
            } else if !braking && (rapidHop || (ratio >= Self.areaJumpRatio && pointerSpeed >= Self.jumpSpeed)) {
                limit = speed.transitHoldSeconds
                reason = .transit
            }
            if limit > 0 {
                let changed = !holding || pending != target || holdReason != reason
                if changed || reason == .transit { holdElapsed = 0 }
                holding = true
                holdReason = reason
                holdLimit = limit
                pending = target
                return changed
            }
        }
        clearHold()
        return commit(target)
    }

    @discardableResult
    mutating func advance(dtSeconds: Double) -> Bool {
        guard active, dtSeconds > 0, dtSeconds.isFinite else { return false }
        if speed == .off { return snapToLatest() }

        var changed = false
        var remaining = min(dtSeconds, 0.2)
        clockSec += remaining
        stillTime += remaining
        if pointerSpeed > 0 {
            pointerSpeed *= exp(-remaining / 0.025)
            if pointerSpeed < 1 { pointerSpeed = 0 }
        }
        if peakSpeed > 0 {
            peakSpeed *= exp(-remaining / 0.12)
            if peakSpeed < 1 { peakSpeed = 0 }
        }
        if holding {
            let landed = (holdReason == .transit && (stillTime >= speed.stillLandSeconds || isBraking))
                || (holdReason == .container && stillTime >= speed.containerLandSeconds)
            let limit = holdLimit > 0 ? holdLimit : speed.holdSeconds
            let need = landed ? 0 : max(0, limit - holdElapsed)
            if remaining < need {
                holdElapsed += remaining
                remaining = 0
            } else {
                remaining -= need
                changed = commitPending() || changed
            }
        }
        if moving && remaining > 0 {
            let omega = commitOmega > 0 ? commitOmega : speed.omega
            let decay = exp(-omega * remaining)
            let goal = Self.edgesOf(committed)
            var settled = true
            for i in 0..<4 {
                let d = edges[i].pos - goal[i]
                let v = edges[i].vel
                let c = v + omega * d
                let nextD = (d + c * remaining) * decay
                let nextV = (v - omega * c * remaining) * decay
                edges[i].pos = goal[i] + nextD
                edges[i].vel = nextV
                if abs(nextD) >= Self.stopPoints || abs(nextV) >= Self.stopVelocity {
                    settled = false
                }
            }
            if settled {
                for i in 0..<4 {
                    edges[i] = Edge(pos: goal[i], vel: 0)
                }
                moving = false
                current = committed
                changed = true
            } else {
                let next = roundedCurrent()
                if next != current {
                    current = next
                    changed = true
                }
            }
        }
        return changed
    }

    private var isBraking: Bool {
        pointerSpeed < Self.landSpeed
            || (peakSpeed >= Self.brakePeakSpeed && pointerSpeed < peakSpeed * Self.brakeRatio && pointerSpeed < Self.brakeCeiling)
    }

    private mutating func recordHop() {
        hopTimes.removeAll { clockSec - $0 > Self.hopWindowSec }
        if hopTimes.count >= 6 { hopTimes.removeFirst() }
        hopTimes.append(clockSec)
    }

    private var recentHops: Int {
        hopTimes.reduce(0) { $0 + (clockSec - $1 <= Self.hopWindowSec ? 1 : 0) }
    }

    private mutating func clearHold() {
        holding = false
        holdReason = .none
        pending = .zero
        holdElapsed = 0
        holdLimit = 0
    }

    private mutating func commitPending() -> Bool {
        let target = pending
        clearHold()
        return commit(target)
    }

    private static func edgesOf(_ rect: CGRect) -> [Double] {
        [Double(rect.minX), Double(rect.minY), Double(rect.maxX), Double(rect.maxY)]
    }

    private func roundedCurrent() -> CGRect {
        let left = edges[0].pos.rounded()
        let bottom = edges[1].pos.rounded()
        let right = edges[2].pos.rounded()
        let top = edges[3].pos.rounded()
        return CGRect(x: left, y: bottom, width: max(1, right - left), height: max(1, top - bottom))
    }

    private mutating func snapTo(_ target: CGRect) -> Bool {
        let was = current != target || committed != target || holding || moving
        let goal = Self.edgesOf(target)
        for i in 0..<4 { edges[i] = Edge(pos: goal[i], vel: 0) }
        current = target
        committed = target
        lastTarget = target
        clearHold()
        commitOmega = speed.omega
        moving = false
        return was
    }

    private mutating func commit(_ target: CGRect) -> Bool {
        let was = committed != target || !moving
        let from = current.isEmpty ? committed : current
        commitOmega = Self.areaRatio(from, target) >= Self.areaJumpRatio ? speed.jumpOmega : speed.omega
        committed = target
        let goal = Self.edgesOf(target)
        var shouldMove = false
        for i in 0..<4 {
            if abs(edges[i].pos - goal[i]) >= Self.stopPoints || abs(edges[i].vel) >= Self.stopVelocity {
                shouldMove = true
            }
        }
        moving = shouldMove
        if !shouldMove {
            for i in 0..<4 { edges[i] = Edge(pos: goal[i], vel: 0) }
            current = target
        }
        return was
    }
}
