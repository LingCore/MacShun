// SPDX-License-Identifier: MIT

import Foundation

/// 全局配置的安全导入与导出（JSON 格式）。
///
/// - 覆盖键鼠、快捷键、文件搜索排除目录、截图目录/命名模板、分屏、性能监控与剪贴板偏好；
/// - 绝不包含剪贴板历史正文/图片、搜索历史、文件/正文索引、跨设备同步密钥或局域网对端地址；
/// - 自动把 `$HOME` 前缀折叠为 `~` 并在导入时展开到本机个人目录，便于不同 Mac 间平滑迁移。
enum ConfigTransfer {
    static let appIdentifier = "MacShun"
    static let kindIdentifier = "config"
    static let formatVersion = 1
    static let maxImportBytes = 2 * 1024 * 1024

    struct Document: Codable, Equatable {
        let app: String
        let kind: String
        let formatVersion: Int
        let appVersion: String
        let exportedAt: Date
        let config: AppConfig
    }

    struct ImportPreview: Equatable {
        let appVersion: String
        let exportedAt: Date
        let customShortcutCount: Int
        let excludedFolderCount: Int
        let excludedAppCount: Int
        let hasCaptureTemplate: Bool
    }

    enum TransferError: LocalizedError, Equatable {
        case fileTooLarge
        case clipboardBackupInstead
        case invalidFormat
        case unsupportedVersion(Int)

        var errorDescription: String? {
            switch self {
            case .fileTooLarge:
                L("配置文件过大，已取消导入")
            case .clipboardBackupInstead:
                L("这是剪贴板历史备份，请在“剪贴板 → 备份与还原”中还原")
            case .invalidFormat:
                L("配置文件格式无效或已损坏")
            case .unsupportedVersion(let version):
                L("配置文件版本（v%ld）高于当前 Mac顺，请先更新后再导入", version)
            }
        }
    }

    static func defaultFileName(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return L("Mac顺配置-%@.json", formatter.string(from: now))
    }

    /// 导出当前配置为脱敏、可跨机迁移的 JSON 数据。
    static func exportData(
        from config: AppConfig,
        homeDirectory: String = NSHomeDirectory(),
        now: Date = Date(),
        appVersion: String = AppVersion.display
    ) throws -> Data {
        let portable = sanitizedForExport(config, homeDirectory: homeDirectory)
        let document = Document(
            app: appIdentifier,
            kind: kindIdentifier,
            formatVersion: formatVersion,
            appVersion: appVersion,
            exportedAt: now,
            config: portable
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(document)
    }

    /// 解析并校验导入文件，拒绝剪贴板 ZIP 备份、超大文件与不支持的新格式。
    static func decode(data: Data) throws -> Document {
        guard data.count <= maxImportBytes else { throw TransferError.fileTooLarge }
        // ZIP 文件魔数（PK）：常见误操作是把剪贴板历史备份导入到全局配置入口。
        if data.count >= 2, data[data.startIndex] == 0x50, data[data.index(after: data.startIndex)] == 0x4B {
            throw TransferError.clipboardBackupInstead
        }
        guard let rawObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TransferError.invalidFormat
        }
        if let kind = rawObject["kind"] as? String, kind == "clipboard" {
            throw TransferError.clipboardBackupInstead
        }
        guard let app = rawObject["app"] as? String, app == appIdentifier,
              let kind = rawObject["kind"] as? String, kind == kindIdentifier,
              let version = rawObject["formatVersion"] as? Int else {
            throw TransferError.invalidFormat
        }
        guard version >= 1 else { throw TransferError.invalidFormat }
        guard version <= formatVersion else { throw TransferError.unsupportedVersion(version) }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(Document.self, from: data)
        } catch {
            throw TransferError.invalidFormat
        }
    }

    /// 从磁盘文件安全读取并解析配置（读取前先检查文件体积，避免加载大文件占满内存）。
    static func load(from url: URL) throws -> Document {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile != false else { throw TransferError.invalidFormat }
        if let size = values.fileSize, size > maxImportBytes {
            throw TransferError.fileTooLarge
        }
        let data = try Data(contentsOf: url)
        return try decode(data: data)
    }

    /// 将导入配置合并到当前配置：展开 `~` 路径、过滤非法排除目录，并保留本机激活状态与局域网同步配对信息。
    static func mergedConfig(
        importing imported: AppConfig,
        into current: AppConfig,
        homeDirectory: String = NSHomeDirectory()
    ) -> AppConfig {
        var result = imported

        // 截图默认保存目录：展开 `~` 并要求合法绝对路径，避免相对路径解析到应用工作目录
        let rawSave = imported.capture.saveDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if rawSave.isEmpty {
            result.capture.saveDirectory = ""
        } else {
            let expandedSave = expandHome(rawSave, homeDirectory: homeDirectory)
            result.capture.saveDirectory = expandedSave.hasPrefix("/")
                ? URL(fileURLWithPath: expandedSave).standardizedFileURL.path
                : ""
        }

        // 导入的路径可能指向共享目录，不能借配置导入自动开启截图落盘。
        result.capture.autoSave = current.capture.autoSave && !result.capture.saveDirectory.isEmpty
            && result.capture.saveDirectory == current.capture.saveDirectory && imported.capture.autoSave

        // 文件搜索：保留本机是否已首次激活，展开排除目录并按规则去重过滤非绝对路径、`/` 与 `$HOME`
        result.fileSearch.activated = current.fileSearch.activated
        let normalizedHome = URL(fileURLWithPath: homeDirectory).standardizedFileURL.path
        var cleanedExcluded: [String] = []
        var seenExcluded = Set<String>()
        for raw in imported.fileSearch.excludedFolders {
            let expanded = expandHome(raw.trimmingCharacters(in: .whitespacesAndNewlines), homeDirectory: homeDirectory)
            guard expanded.hasPrefix("/") else { continue }
            let normalized = URL(fileURLWithPath: expanded).standardizedFileURL.path
            guard normalized != "/", normalized != normalizedHome, seenExcluded.insert(normalized).inserted else { continue }
            cleanedExcluded.append(normalized)
        }
        result.fileSearch.excludedFolders = cleanedExcluded

        // 本机已添加的额外索引目录（含 SMB 共享）保留本机状态，并合并导入中安全有效的本地目录。
        var mergedLocations = current.fileSearch.indexedLocations
        var usedLocationIDs = Set(mergedLocations.map(\.id))
        for loc in imported.fileSearch.indexedLocations where loc.share == nil {
            let expandedPath = expandHome(loc.path.trimmingCharacters(in: .whitespacesAndNewlines), homeDirectory: homeDirectory)
            guard expandedPath.hasPrefix("/") else { continue }
            let normalized = URL(fileURLWithPath: expandedPath).standardizedFileURL.path
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: normalized, isDirectory: &isDir), isDir.boolValue else { continue }
            // 复用 FileSearchLocation(path:) 统一拦截 `/`、`/Volumes` 及网络共享卷，避免绕过目录边界校验。
            guard let validated = FileSearchLocation(path: normalized), validated.share == nil else { continue }
            let finalID = usedLocationIDs.insert(loc.id).inserted ? loc.id : validated.id
            let candidate = FileSearchLocation(id: finalID, path: validated.path, share: nil)
            if !mergedLocations.contains(where: { $0.matches(candidate) }) {
                mergedLocations.append(candidate)
            }
        }
        result.fileSearch.indexedLocations = mergedLocations

        // 保留本机硬件绑定的每设备键盘布局与每鼠标设置（避免外设名称泄露或覆盖目标机器配置）。
        result.keyboard.layouts = current.keyboard.layouts
        result.mouse.devices = current.mouse.devices

        // 剪贴板跨设备同步：只应用通用内容偏好，保留本机的开关、本机名、手动 IP 列表与单设备覆盖。
        result.clipboard.sync.enabled = current.clipboard.sync.enabled
        result.clipboard.sync.deviceName = current.clipboard.sync.deviceName
        result.clipboard.sync.manualPeers = current.clipboard.sync.manualPeers
        result.clipboard.sync.deviceAutoWriteOverrides = current.clipboard.sync.deviceAutoWriteOverrides

        // 剪贴板默认打开标签若是跨机失效的分组 UUID，自动回退到 "all"
        if result.clipboard.defaultOpenFilter.hasPrefix("group:") {
            result.clipboard.defaultOpenFilter = "all"
        }

        // 去重排除应用列表与按应用输入法规则
        result.keyboard.excludedApps = uniqueStrings(imported.keyboard.excludedApps)
        result.clipboard.excludedApps = uniqueStrings(imported.clipboard.excludedApps)
        result.inputSource = InputSourceConfig.normalized(imported.inputSource)
        return result
    }

    static func preview(of document: Document) -> ImportPreview {
        let cfg = document.config
        let customShortcuts = [
            cfg.keyboard.captureShortcut,
            cfg.keyboard.captureTextShortcut,
            cfg.clipboard.openShortcut,
            cfg.clipboard.pastePlainShortcut,
            cfg.mouse.backButton.action == .shortcut ? cfg.mouse.backButton.shortcut : nil,
            cfg.mouse.forwardButton.action == .shortcut ? cfg.mouse.forwardButton.shortcut : nil,
        ].compactMap { $0 }.count
        return ImportPreview(
            appVersion: document.appVersion,
            exportedAt: document.exportedAt,
            customShortcutCount: customShortcuts,
            excludedFolderCount: cfg.fileSearch.excludedFolders.count,
            excludedAppCount: Set(cfg.keyboard.excludedApps + cfg.clipboard.excludedApps).count,
            hasCaptureTemplate: !cfg.capture.filenameTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )
    }

    static func sanitizedForExport(_ config: AppConfig, homeDirectory: String = NSHomeDirectory()) -> AppConfig {
        var copy = config
        let rawSave = copy.capture.saveDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.capture.saveDirectory = rawSave.isEmpty ? "" : abbreviateHome(rawSave, homeDirectory: homeDirectory)
        copy.fileSearch.activated = false
        copy.fileSearch.excludedFolders = copy.fileSearch.excludedFolders.map { abbreviateHome($0, homeDirectory: homeDirectory) }
        // 仅导出本地额外目录（折叠 ~），不导出可能包含内网主机名或共享名的 SMB 路径。
        copy.fileSearch.indexedLocations = copy.fileSearch.indexedLocations.compactMap { loc in
            guard loc.share == nil else { return nil }
            return FileSearchLocation(id: loc.id, path: abbreviateHome(loc.path, homeDirectory: homeDirectory), share: nil)
        }
        // 不导出本机蓝牙/USB 外设名称（常含机主真实姓名）及机器绑定设备偏好；保留通用默认值。
        copy.keyboard.layouts = [:]
        copy.mouse.devices = [:]
        // 不导出本机名称、局域网/Tailscale 手动地址、设备 ID 覆盖或默认启用跨设备监听。
        copy.clipboard.sync.enabled = false
        copy.clipboard.sync.deviceName = ""
        copy.clipboard.sync.manualPeers = []
        copy.clipboard.sync.deviceAutoWriteOverrides = [:]
        if copy.clipboard.defaultOpenFilter.hasPrefix("group:") {
            copy.clipboard.defaultOpenFilter = "all"
        }
        copy.keyboard.excludedApps = uniqueStrings(copy.keyboard.excludedApps)
        copy.clipboard.excludedApps = uniqueStrings(copy.clipboard.excludedApps)
        copy.inputSource = InputSourceConfig.normalized(copy.inputSource)
        return copy
    }

    static func abbreviateHome(_ path: String, homeDirectory: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "~" || trimmed.hasPrefix("~/") { return trimmed }
        guard trimmed.hasPrefix("/") else { return trimmed }
        let home = URL(fileURLWithPath: homeDirectory).standardizedFileURL.path
        let normalized = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        if normalized == home { return "~" }
        if normalized.hasPrefix(home + "/") {
            return "~" + normalized.dropFirst(home.count)
        }
        return normalized
    }

    static func expandHome(_ path: String, homeDirectory: String) -> String {
        let home = URL(fileURLWithPath: homeDirectory).standardizedFileURL.path
        if path == "~" { return home }
        if path.hasPrefix("~/") {
            return home + String(path.dropFirst())
        }
        return path
    }

    private static func uniqueStrings(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
