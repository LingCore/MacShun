// SPDX-License-Identifier: MIT

import Foundation

/// 单次截图的自动滚动。正数向文档下方。每发一步都等拼接确认，不积累待发送的滚轮事件。
struct ScrollAutoController {
    enum Action: Equatable { case wait, scroll(Int), stop }

    struct Direction {
        private var accumulated = 0
        private(set) var lastShift = 0

        mutating func record(_ shift: Int) {
            guard shift != 0 else { return }
            accumulated = shift.signum() == accumulated.signum() ? accumulated + shift : shift
            if abs(accumulated) >= 8 {
                lastShift = accumulated
                accumulated = 0
            }
        }
    }

    private let direction: Int
    private let viewport: Int
    private var step: Int
    private var earliest: TimeInterval
    private var feedbackAfter: TimeInterval
    private var sent: TimeInterval?
    private var lost: TimeInterval?
    private var reversed: TimeInterval?
    private var moved = false
    private var usedReverse = false
    private var stopped = false

    init(viewport: Int, lastShift: Int, loading: Bool, now: TimeInterval) {
        self.viewport = viewport
        direction = lastShift <= -8 ? -1 : 1
        step = max(1, viewport / 10)
        feedbackAfter = now
        earliest = now + (loading ? 0.38 : 0.12)
    }

    mutating func observe(_ progress: ScrollStitcher.Progress, shift: Int, loading: Bool,
                          capturedAt: TimeInterval, now: TimeInterval) {
        // 队列中旧帧仍用于拼接，但不代表刚发出的滚轮已生效。
        guard capturedAt >= feedbackAfter else { return }
        switch progress {
        case .noOverlap:
            if lost == nil { lost = now }
            return
        case .limit:
            stopped = true
            return
        case .unchanged, .refreshed:
            guard lost != nil else { return }
            if reversed == nil {
                // 静止动画回到原画面不算滚动成功；保留原有的无响应超时。
                lost = nil
                return
            }
        case .appended, .backtracked:
            if reversed == nil && shift * direction < -3 {
                stopped = true
                return
            }
            if sent != nil && shift * direction > 0 { moved = true }
        }
        if lost != nil || abs(shift) > viewport / 5 {
            step = max(1, step * 3 / 4)
        } else if !usedReverse && !loading && abs(shift) <= viewport / 8 {
            step = min(max(1, viewport / 7), step + max(1, viewport / 100))
        }
        earliest = max(earliest, now + (loading ? 0.32 : reversed != nil ? 0.18 : 0.035))
        sent = nil
        lost = nil
        reversed = nil
    }

    mutating func next(now: TimeInterval) -> Action {
        guard !stopped else { return .stop }
        if let lost {
            if let reversed { return now - reversed >= 0.42 ? .stop : .wait }
            guard now - lost >= 0.32 else { return .wait }
            guard moved, sent != nil, !usedReverse else { return .stop }
            usedReverse = true
            reversed = now
            feedbackAfter = now
            return .scroll(-direction * max(1, step / 2))
        }
        if let sent { return now - sent >= 0.65 ? .stop : .wait }
        guard now >= earliest else { return .wait }
        sent = now
        feedbackAfter = now
        earliest = now + 0.075
        return .scroll(direction * step)
    }
}
