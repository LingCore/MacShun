// SPDX-License-Identifier: MIT

import Darwin
import Foundation

/// 运行态脱敏排错摘要。
/// 严格只采集计数、状态布尔值、字节大小、耗时与扩展名分类，
/// 绝不包含任何文件路径、文件名、搜索词、剪贴板正文、局域网 IP 或设备名。
enum RuntimeDiagnostics {
    struct FileIndexHealth: Equatable {
        var fileCount: Int = 0
        var folderCount: Int = 0
        var externalDriveCount: Int = 0
        var networkLocationCount: Int = 0
        var isIndexing: Bool = false
        var isScanningDrives: Bool = false
        var deniedFolderCount: Int = 0
        var excludedFolderCount: Int = 0
        var stormLevel: Int = 0
        var stormEpisodes: Int = 0
        var collapsedBatches: Int = 0
        var peakPendingChanges: Int = 0
        var pendingLocalCount: Int = 0
        var driveCacheFlushedSaves: Int = 0
        var driveCacheDeferredSaves: Int = 0
        var pendingDriveDirtyCount: Int = 0
    }

    struct ContentIndexHealth: Equatable {
        var enabled: Bool = false
        var documentCount: Int = 0
        var pendingCount: Int = 0
        var diskSizeBytes: Int64 = 0
        var churnCooldownedCount: Int = 0
        var consecutiveWriteFailures: Int = 0
        var totalWriteFailures: Int = 0
        var reclaimCount: Int = 0
        var thermalDeferred: Bool = false
        var thermalPauseCount: Int = 0
        var lowPowerThrottled: Bool = false
        var slowReadCount: Int = 0
        var maxReadDurationMs: Int = 0
        /// 仅按清洗后的扩展名统计慢读次数（例如 `"pdf": 2`），不含任何路径或文件名。
        var slowExtensions: [String: Int] = [:]
    }

    struct ClipboardHealth: Equatable {
        var enabled: Bool = false
        var itemCount: Int = 0
        var groupCount: Int = 0
        var pinnedCount: Int = 0
        var pendingOCRCount: Int = 0
        var pendingTIFFCount: Int = 0
        var recordingPaused: Bool = false
        var watcherStormActive: Bool = false
        var watcherStormEpisodes: Int = 0
        var watcherThrottledChanges: Int = 0
        var saveCount: Int = 0
        var coalescedSaveRequests: Int = 0
        var lastManifestBytes: Int = 0
        var consecutiveSaveFailures: Int = 0
        var totalSaveFailures: Int = 0
        var currentSaveDelaySeconds: TimeInterval = 0.6
        var syncEnabled: Bool = false
        var syncPeerCount: Int = 0
    }

    struct Snapshot: Equatable {
        var generatedAt: Date
        var appVersion: String
        var osVersion: String
        var architecture: String
        var uptimeSeconds: TimeInterval
        var residentMemoryBytes: UInt64
        var thermalState: String
        var lowPowerMode: Bool
        var accessibilityGranted: Bool
        var inputMonitoringGranted: Bool
        var pasteboardStatus: String
        var fullDiskAccessGranted: Bool
        var eventTapRunning: Bool
        var nativeTilingConflict: Bool
        var shortcutConflictCount: Int
        var keyboardCount: Int
        var mouseCount: Int
        var fileIndex: FileIndexHealth
        var contentIndex: ContentIndexHealth
        var clipboard: ClipboardHealth

        /// 是否存在正在生效的自保护降级或异常退避状态。
        var isDegraded: Bool {
            fileIndex.stormLevel > 0
                || contentIndex.consecutiveWriteFailures > 0
                || contentIndex.thermalDeferred
                || clipboard.watcherStormActive
                || clipboard.consecutiveSaveFailures > 0
        }

        /// 供界面显示的简洁降级原因列表（已本地化，不含任何隐私内容）。
        var degradedReasons: [String] {
            var reasons: [String] = []
            if fileIndex.stormLevel > 0 {
                reasons.append(L("文件变化风暴降频（档位 %ld）", fileIndex.stormLevel))
            }
            if contentIndex.thermalDeferred {
                reasons.append(L("高热状态下已暂缓正文索引"))
            }
            if contentIndex.consecutiveWriteFailures > 0 {
                reasons.append(L("内容索引写入退避（连续失败 %ld 次）", contentIndex.consecutiveWriteFailures))
            }
            if clipboard.watcherStormActive {
                reasons.append(L("剪贴板高频写入合并保护中"))
            }
            if clipboard.consecutiveSaveFailures > 0 {
                reasons.append(L("剪贴板存盘退避（连续失败 %ld 次）", clipboard.consecutiveSaveFailures))
            }
            return reasons
        }
    }

    static func thermalStateLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    static func residentMemoryBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? info.resident_size : 0
    }

    static func architectureLabel() -> String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    /// 清洗慢读文件扩展名：仅保留小写字母数字（<= 12 字符），防止任意路径片段混入摘要。
    static func sanitizedExtension(forPath path: String) -> String {
        let raw = ((path as NSString).pathExtension).lowercased()
        let cleaned = raw.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        guard !cleaned.isEmpty else { return "none" }
        return String(cleaned.prefix(12))
    }

    @MainActor
    static func capture(
        config: AppConfig,
        state: AppState,
        tilingConflicting: Bool,
        shortcutConflictCount: Int,
        fileIndex: FileIndex = .shared,
        contentIndex: ContentIndex = .shared,
        clipboard: ClipboardController? = nil
    ) -> Snapshot {
        let info = ProcessInfo.processInfo
        let uptime = max(0, info.systemUptime - state.launchedAt)
        var fileHealth = fileIndex.healthSnapshot()
        fileHealth.excludedFolderCount = config.fileSearch.excludedFolders.count

        var contentHealth = contentIndex.healthSnapshot()
        contentHealth.enabled = config.fileSearch.enabled && config.fileSearch.searchContents

        let clipboardHealth = clipboard?.healthSnapshot(config: config.clipboard) ?? ClipboardHealth(
            enabled: config.clipboard.enabled,
            syncEnabled: config.clipboard.sync.enabled
        )

        let pasteboardLabel: String
        switch state.pasteboardAccess {
        case .allowed: pasteboardLabel = "allowed"
        case .needsSetup: pasteboardLabel = "needs_setup"
        case .denied: pasteboardLabel = "denied"
        }

        return Snapshot(
            generatedAt: Date(),
            appVersion: AppVersion.display,
            osVersion: info.operatingSystemVersionString,
            architecture: architectureLabel(),
            uptimeSeconds: uptime,
            residentMemoryBytes: residentMemoryBytes(),
            thermalState: thermalStateLabel(info.thermalState),
            lowPowerMode: info.isLowPowerModeEnabled,
            accessibilityGranted: state.accessibilityGranted,
            inputMonitoringGranted: state.inputMonitoringGranted,
            pasteboardStatus: pasteboardLabel,
            fullDiskAccessGranted: state.fullDiskAccessGranted,
            eventTapRunning: state.eventTapRunning,
            nativeTilingConflict: config.window.enabled && config.window.dragToSnap && tilingConflicting,
            shortcutConflictCount: shortcutConflictCount,
            keyboardCount: state.keyboards.count,
            mouseCount: state.mice.count,
            fileIndex: fileHealth,
            contentIndex: contentHealth,
            clipboard: clipboardHealth
        )
    }

    static func defaultFileName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "MacShun-Diagnostics-\(formatter.string(from: date)).txt"
    }

    static func formatReport(_ snapshot: Snapshot) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        let rssMB = Double(snapshot.residentMemoryBytes) / 1_048_576.0
        let contentMB = Double(snapshot.contentIndex.diskSizeBytes) / 1_048_576.0
        let manifestKB = Double(snapshot.clipboard.lastManifestBytes) / 1024.0
        let uptimeMin = Int(snapshot.uptimeSeconds / 60.0)

        var lines: [String] = [
            "# MacShun Sanitized Diagnostics Summary",
            "# Privacy Notice: Contains counts, timings, sizes, and states only.",
            "# Zero file paths, filenames, search queries, clipboard contents, device names, or IP addresses.",
            "",
            "[System]",
            "generated_at: \(iso.string(from: snapshot.generatedAt))",
            "app_version: \(snapshot.appVersion)",
            "os_version: \(snapshot.osVersion)",
            "arch: \(snapshot.architecture)",
            "uptime_minutes: \(uptimeMin)",
            String(format: "rss_mb: %.1f", rssMB),
            "thermal_state: \(snapshot.thermalState)",
            "low_power_mode: \(snapshot.lowPowerMode)",
            "degraded: \(snapshot.isDegraded)",
            "",
            "[Permissions & Input]",
            "accessibility: \(snapshot.accessibilityGranted)",
            "input_monitoring: \(snapshot.inputMonitoringGranted)",
            "pasteboard_access: \(snapshot.pasteboardStatus)",
            "full_disk_access: \(snapshot.fullDiskAccessGranted)",
            "event_tap_running: \(snapshot.eventTapRunning)",
            "native_tiling_conflict: \(snapshot.nativeTilingConflict)",
            "shortcut_conflicts: \(snapshot.shortcutConflictCount)",
            "keyboards_known: \(snapshot.keyboardCount)",
            "mice_connected: \(snapshot.mouseCount)",
            "",
            "[FileIndex]",
            "files: \(snapshot.fileIndex.fileCount)",
            "folders: \(snapshot.fileIndex.folderCount)",
            "external_drives: \(snapshot.fileIndex.externalDriveCount)",
            "network_locations: \(snapshot.fileIndex.networkLocationCount)",
            "is_indexing: \(snapshot.fileIndex.isIndexing)",
            "is_scanning_drives: \(snapshot.fileIndex.isScanningDrives)",
            "denied_folders: \(snapshot.fileIndex.deniedFolderCount)",
            "excluded_folders: \(snapshot.fileIndex.excludedFolderCount)",
            "storm_level: \(snapshot.fileIndex.stormLevel)",
            "storm_episodes: \(snapshot.fileIndex.stormEpisodes)",
            "collapsed_batches: \(snapshot.fileIndex.collapsedBatches)",
            "peak_pending_changes: \(snapshot.fileIndex.peakPendingChanges)",
            "pending_local_dirs: \(snapshot.fileIndex.pendingLocalCount)",
            "drive_cache_flushes: \(snapshot.fileIndex.driveCacheFlushedSaves)",
            "drive_cache_deferred: \(snapshot.fileIndex.driveCacheDeferredSaves)",
            "drive_cache_dirty_roots: \(snapshot.fileIndex.pendingDriveDirtyCount)",
            "",
            "[ContentIndex]",
            "enabled: \(snapshot.contentIndex.enabled)",
            "documents: \(snapshot.contentIndex.documentCount)",
            "pending: \(snapshot.contentIndex.pendingCount)",
            String(format: "disk_mb: %.2f", contentMB),
            "churn_cooldowned: \(snapshot.contentIndex.churnCooldownedCount)",
            "consecutive_write_failures: \(snapshot.contentIndex.consecutiveWriteFailures)",
            "total_write_failures: \(snapshot.contentIndex.totalWriteFailures)",
            "reclaims: \(snapshot.contentIndex.reclaimCount)",
            "thermal_deferred: \(snapshot.contentIndex.thermalDeferred)",
            "thermal_pauses: \(snapshot.contentIndex.thermalPauseCount)",
            "low_power_throttled: \(snapshot.contentIndex.lowPowerThrottled)",
            "slow_reads: \(snapshot.contentIndex.slowReadCount)",
            "max_read_ms: \(snapshot.contentIndex.maxReadDurationMs)",
        ]

        if !snapshot.contentIndex.slowExtensions.isEmpty {
            let extSummary = snapshot.contentIndex.slowExtensions
                .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
                .prefix(8)
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: ", ")
            lines.append("slow_read_extensions: \(extSummary)")
        }

        lines.append(contentsOf: [
            "",
            "[Clipboard]",
            "enabled: \(snapshot.clipboard.enabled)",
            "items: \(snapshot.clipboard.itemCount)",
            "groups: \(snapshot.clipboard.groupCount)",
            "pinned: \(snapshot.clipboard.pinnedCount)",
            "pending_ocr: \(snapshot.clipboard.pendingOCRCount)",
            "pending_tiff_archive: \(snapshot.clipboard.pendingTIFFCount)",
            "recording_paused: \(snapshot.clipboard.recordingPaused)",
            "watcher_storm_active: \(snapshot.clipboard.watcherStormActive)",
            "watcher_storm_episodes: \(snapshot.clipboard.watcherStormEpisodes)",
            "watcher_throttled_changes: \(snapshot.clipboard.watcherThrottledChanges)",
            "manifest_saves: \(snapshot.clipboard.saveCount)",
            "manifest_coalesced: \(snapshot.clipboard.coalescedSaveRequests)",
            String(format: "manifest_kb: %.1f", manifestKB),
            "consecutive_save_failures: \(snapshot.clipboard.consecutiveSaveFailures)",
            "total_save_failures: \(snapshot.clipboard.totalSaveFailures)",
            String(format: "save_delay_sec: %.1f", snapshot.clipboard.currentSaveDelaySeconds),
            "sync_enabled: \(snapshot.clipboard.syncEnabled)",
            "sync_peer_count: \(snapshot.clipboard.syncPeerCount)",
        ])

        return lines.joined(separator: "\n") + "\n"
    }
}
