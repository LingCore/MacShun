// SPDX-License-Identifier: MIT

import Foundation

/// 后台索引与剪贴板存储的防风暴、防写放大状态机。
/// 所有时间均通过参数注入（如 `ProcessInfo.processInfo.systemUptime`），纯值类型，便于确定性单测。

/// FSEvents 目录事件风暴熔断器：在大量构建/包管理写入风暴期间自动拉长防抖窗口，
/// 并折叠同级子目录批量事件，平静后自动恢复默认延迟。
struct EventStormGuard: Equatable {
    struct Telemetry: Equatable {
        var level: Int = 0
        var stormEpisodes: Int = 0
        var collapsedBatches: Int = 0
        var peakPendingCount: Int = 0
        var currentDebounce: TimeInterval = 3.0
    }

    static let baseDebounce: TimeInterval = 3.0
    static let levelDebounces: [TimeInterval] = [3.0, 10.0, 30.0, 90.0]
    static let windowDuration: TimeInterval = 10.0
    static let calmResetDuration: TimeInterval = 120.0
    static let stepDownDuration: TimeInterval = 45.0
    static let defaultCollapseThreshold = 512

    private var windowStart: TimeInterval?
    private(set) var lastEventAt: TimeInterval?
    private var dirEventsInWindow = 0
    private var recursiveEventsInWindow = 0
    private(set) var level = 0
    private(set) var stormEpisodes = 0
    private(set) var collapsedBatches = 0
    private(set) var peakPendingCount = 0

    var currentDebounce: TimeInterval {
        Self.levelDebounces[min(max(0, level), Self.levelDebounces.count - 1)]
    }

    var telemetry: Telemetry {
        Telemetry(
            level: level,
            stormEpisodes: stormEpisodes,
            collapsedBatches: collapsedBatches,
            peakPendingCount: peakPendingCount,
            currentDebounce: currentDebounce
        )
    }

    /// 记录一批目录事件并返回建议的后台防抖延迟。
    @discardableResult
    mutating func record(directoryCount: Int, recursiveCount: Int, pendingTotal: Int, now: TimeInterval) -> TimeInterval {
        peakPendingCount = max(peakPendingCount, pendingTotal)
        if let last = lastEventAt {
            let idle = now - last
            if idle >= Self.calmResetDuration {
                level = 0
                windowStart = now
                dirEventsInWindow = 0
                recursiveEventsInWindow = 0
            } else if idle >= Self.stepDownDuration && level > 0 {
                level -= 1
                windowStart = now
                dirEventsInWindow = 0
                recursiveEventsInWindow = 0
            }
        }
        if let start = windowStart, now - start > Self.windowDuration {
            windowStart = now
            dirEventsInWindow = 0
            recursiveEventsInWindow = 0
        } else if windowStart == nil {
            windowStart = now
        }
        lastEventAt = now
        dirEventsInWindow += max(0, directoryCount)
        recursiveEventsInWindow += max(0, recursiveCount)

        let target: Int
        if dirEventsInWindow >= 1024 || recursiveEventsInWindow >= 8 || pendingTotal >= 1500 {
            target = 3
        } else if dirEventsInWindow >= 256 || recursiveEventsInWindow >= 4 || pendingTotal >= 512 {
            target = 2
        } else if dirEventsInWindow >= 64 || recursiveEventsInWindow >= 2 || pendingTotal >= 128 {
            target = 1
        } else {
            target = 0
        }

        if target > level {
            if level == 0 { stormEpisodes += 1 }
            level = target
        }
        return currentDebounce
    }

    /// 考虑当前静默时间后的有效风暴档位：超过冷静恢复期后立即归零，避免空闲时健康摘要长期误报降级。
    func effectiveLevel(now: TimeInterval) -> Int {
        guard level > 0, let last = lastEventAt else { return level }
        if now - last >= Self.calmResetDuration { return 0 }
        return level
    }

    /// 批次合并执行后，按当前静默时间尝试恢复降级档位。
    mutating func noteFlush(now: TimeInterval) {
        if let start = windowStart, now - start > Self.windowDuration {
            windowStart = nil
            dirEventsInWindow = 0
            recursiveEventsInWindow = 0
        }
        guard level > 0, let last = lastEventAt else { return }
        if now - last >= Self.calmResetDuration {
            level = 0
        } else if now - last >= Self.stepDownDuration, dirEventsInWindow < 16, recursiveEventsInWindow == 0 {
            level -= 1
        }
    }

    mutating func noteCollapsedBatch() {
        collapsedBatches += 1
    }

    mutating func reset() {
        windowStart = nil
        lastEventAt = nil
        dirEventsInWindow = 0
        recursiveEventsInWindow = 0
        level = 0
    }

    /// 当待处理目录数量超过阈值时折叠冗余子路径：
    /// 1) 已被递归父目录覆盖的子路径直接合并；
    /// 2) 仍超阈值时，把同一较深父目录（深度 >= 3，避免折叠根目录或用户主目录）下 >= 4 个脏子目录折叠为一次父目录递归扫描。
    static func collapsePending(
        _ changes: [String: Bool],
        threshold: Int = defaultCollapseThreshold
    ) -> (collapsed: [String: Bool], didCollapse: Bool) {
        guard changes.count > threshold else { return (changes, false) }

        // 第一步：去掉已经被递归父目录覆盖的子目录。
        let recursiveParents = changes.compactMap { $0.value ? $0.key : nil }.sorted { $0.count < $1.count }
        var pruned: [String: Bool] = [:]
        pruned.reserveCapacity(changes.count)
        for (path, recursive) in changes {
            let coveredByParent = recursiveParents.contains { parent in
                parent != path && (parent == "/" ? path.hasPrefix("/") : path.hasPrefix(parent + "/"))
            }
            if !coveredByParent {
                pruned[path] = recursive
            }
        }
        if pruned.count <= threshold {
            return (pruned, pruned.count < changes.count)
        }

        // 第二步：把同一深层父目录下大量零散子目录合并为父目录递归更新（保护深度 < 3 的浅层目录）。
        var childrenByParent: [String: [String]] = [:]
        for path in pruned.keys {
            let parent = (path as NSString).deletingLastPathComponent
            let depth = parent.split(separator: "/").count
            guard depth >= 3 else { continue }
            childrenByParent[parent, default: []].append(path)
        }
        var collapsed = pruned
        var didCollapse = pruned.count < changes.count
        for (parent, children) in childrenByParent where children.count >= 4 {
            for child in children { collapsed.removeValue(forKey: child) }
            collapsed[parent] = true
            didCollapse = true
        }
        return (collapsed, didCollapse)
    }
}

/// 外接硬盘磁盘缓存防写放大门控：
/// 少量零星改动不必每 60 秒整卷重写多 MB 缓存文件（重启仍可凭上次缓存 + FSEvents eventID 增量追赶），
/// 达到变更阈值或距上次落盘超过最小间隔时再刷盘。
struct DriveCacheSaveGate: Equatable {
    struct Entry: Equatable {
        var mutationsSinceSave: Int = 0
        var lastSaveAt: TimeInterval?
        var journaledLargeVolume = false
    }

    static let mutationThreshold = 50
    static let minRewriteInterval: TimeInterval = 600.0
    static let largeCacheBytes = 16 * 1024 * 1024
    static let largeCacheInterval: TimeInterval = 30 * 60
    static let quietDebounce: TimeInterval = 60.0

    private var entries: [String: Entry] = [:]
    private(set) var flushedSaves = 0
    private(set) var deferredSaves = 0

    var dirtyRootCount: Int {
        entries.values.filter { $0.mutationsSinceSave > 0 }.count
    }

    /// 可补追日志的大卷限制整份快照的写入频率。记录的是上次成功落盘时间，
    /// 不清除正在写入期间新到的变动。断点失效或小盘仍沿用原来的快速刷新策略。
    mutating func noteJournaledCache(root: String, bytes: Int, savedAt: TimeInterval) {
        var entry = entries[root] ?? Entry()
        entry.journaledLargeVolume = bytes >= Self.largeCacheBytes
        if entry.journaledLargeVolume { entry.lastSaveAt = savedAt }
        entries[root] = entry
    }

    func defersQuitSave(root: String, now: TimeInterval) -> Bool {
        guard let entry = entries[root], entry.journaledLargeVolume, let saved = entry.lastSaveAt else { return false }
        return now - saved < Self.largeCacheInterval
    }

    mutating func noteSaved(root: String, now: TimeInterval) {
        entries[root] = Entry(mutationsSinceSave: 0, lastSaveAt: now)
        flushedSaves += 1
    }

    mutating func recordDirty(root: String, mutations: Int = 1) {
        var entry = entries[root] ?? Entry()
        entry.mutationsSinceSave += max(1, mutations)
        entries[root] = entry
    }

    mutating func remove(root: String) {
        entries.removeValue(forKey: root)
    }

    mutating func reset() {
        entries.removeAll()
    }

    /// 决策哪些脏盘此刻应刷盘、哪些应继续推迟，以及最早需要再次唤醒的等待秒数。
    mutating func evaluateFlush(now: TimeInterval, eligible: (String) -> Bool = { _ in true })
        -> (readyRoots: [String], nextRetryDelay: TimeInterval?) {
        var ready: [String] = []
        var earliestRetry: TimeInterval?

        for (root, entry) in entries where entry.mutationsSinceSave > 0 {
            // 没有安全断点或仍在补扫，保留累计变更。下一次通知或补扫完成会重新安排写盘。
            guard eligible(root) else { continue }
            let interval = entry.journaledLargeVolume ? Self.largeCacheInterval : Self.minRewriteInterval
            let canFlush: Bool
            if !entry.journaledLargeVolume && entry.mutationsSinceSave >= Self.mutationThreshold {
                canFlush = true
            } else if let last = entry.lastSaveAt {
                let elapsed = now - last
                if elapsed >= interval {
                    canFlush = true
                } else {
                    canFlush = false
                    let remaining = max(1.0, interval - elapsed)
                    earliestRetry = earliestRetry.map { min($0, remaining) } ?? remaining
                }
            } else {
                canFlush = true
            }

            if canFlush {
                ready.append(root)
                entries[root] = Entry(mutationsSinceSave: 0, lastSaveAt: now, journaledLargeVolume: entry.journaledLargeVolume)
                flushedSaves += 1
            } else {
                deferredSaves += 1
            }
        }
        return (ready.sorted(), earliestRetry)
    }
}

/// 剪贴板高频写入风暴保护：脚本/远程同步循环在短时间内反复覆盖系统剪贴板时，
/// 自动合并风暴期中间帧并在静默后补采最终稳定内容，避免阻塞主线程与制造大量历史垃圾。
struct ClipboardStormGuard: Equatable {
    enum Decision: Equatable {
        case captureNow
        case deferForSettle(TimeInterval)
    }

    static let windowDuration: TimeInterval = 5.0
    static let burstThreshold = 15
    static let settleDelay: TimeInterval = 1.5

    private var timestamps: [TimeInterval] = []
    private(set) var isStormActive = false
    private(set) var stormEpisodes = 0
    private(set) var throttledChanges = 0

    mutating func recordChange(now: TimeInterval) -> Decision {
        timestamps.removeAll { now - $0 > Self.windowDuration }
        timestamps.append(now)

        if isStormActive {
            throttledChanges += 1
            return .deferForSettle(Self.settleDelay)
        }
        if timestamps.count >= Self.burstThreshold {
            isStormActive = true
            stormEpisodes += 1
            throttledChanges += 1
            return .deferForSettle(Self.settleDelay)
        }
        return .captureNow
    }

    /// 静默补偿定时器触发后解除风暴模式并清空已沉淀窗口，避免随后单次正常复制再次误触风暴保护。
    mutating func finishSettle(now: TimeInterval) {
        timestamps.removeAll()
        isStormActive = false
    }

    mutating func reset() {
        timestamps.removeAll()
        isStormActive = false
    }
}

/// 剪贴板清单自适应落盘合并器：
/// 常规单次复制 0.6s 落盘；高频突发或清单较大（>= 1 MiB）时拉宽合并窗口抑制写放大；
/// 连续写盘失败时按指数退避重试，避免磁盘满/只读目录导致死循环刷日志。
struct AdaptiveSaveCoalescer: Equatable {
    static let normalDelay: TimeInterval = 0.6
    static let elevatedDelay: TimeInterval = 2.5
    static let heavyDelay: TimeInterval = 6.0
    static let burstWindow: TimeInterval = 10.0
    static let largeManifestBytes = 1_048_576
    static let failureBackoffDelays: [TimeInterval] = [2, 8, 30, 120, 300]

    private var requestTimestamps: [TimeInterval] = []
    private(set) var saveCount = 0
    private(set) var coalescedRequests = 0
    private(set) var lastManifestBytes = 0
    private(set) var consecutiveFailures = 0
    private(set) var totalFailures = 0
    private(set) var lastScheduledDelay: TimeInterval = normalDelay

    /// 返回此次保存请求的防抖延迟（秒）。
    mutating func nextDelay(now: TimeInterval) -> TimeInterval {
        requestTimestamps.removeAll { now - $0 > Self.burstWindow }
        requestTimestamps.append(now)

        if consecutiveFailures > 0 {
            let idx = min(consecutiveFailures - 1, Self.failureBackoffDelays.count - 1)
            lastScheduledDelay = Self.failureBackoffDelays[idx]
            return lastScheduledDelay
        }
        let burst = requestTimestamps.count
        let large = lastManifestBytes >= Self.largeManifestBytes
        if burst >= 15 || (burst >= 6 && large) {
            lastScheduledDelay = Self.heavyDelay
        } else if burst >= 6 || large {
            lastScheduledDelay = Self.elevatedDelay
        } else {
            lastScheduledDelay = Self.normalDelay
        }
        return lastScheduledDelay
    }

    mutating func noteCoalescedRequest(now: TimeInterval) {
        requestTimestamps.removeAll { now - $0 > Self.burstWindow }
        requestTimestamps.append(now)
        coalescedRequests += 1
    }

    mutating func recordSuccess(bytesWritten: Int) {
        saveCount += 1
        lastManifestBytes = max(0, bytesWritten)
        consecutiveFailures = 0
    }

    mutating func recordFailure() -> TimeInterval {
        consecutiveFailures = min(consecutiveFailures + 1, Self.failureBackoffDelays.count)
        totalFailures += 1
        let idx = min(consecutiveFailures - 1, Self.failureBackoffDelays.count - 1)
        lastScheduledDelay = Self.failureBackoffDelays[idx]
        return lastScheduledDelay
    }
}
