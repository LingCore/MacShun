// SPDX-License-Identifier: MIT

import Foundation

/// 剪贴板历史独立 ZIP 备份与还原（包含全部历史、分组、备注、图片和富格式附件）。
enum ClipboardBackup {
    struct Manifest: Codable {
        let version: Int
        let createdAt: Date
        let itemCount: Int
        let groupCount: Int
    }

    struct Summary: Equatable {
        let itemCount: Int
        let groupCount: Int
        let blobCount: Int
    }

    enum BackupError: Error, LocalizedError {
        case invalidArchive
        case unsupportedEntries
        case unreadableHistory
        case ioFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidArchive: L("备份文件无效或已损坏")
            case .unsupportedEntries: L("备份文件包含不受支持的内容")
            case .unreadableHistory: L("无法读取备份里的剪贴板历史")
            case .ioFailed(let detail): detail
            }
        }
    }

    static func defaultFileName(date: Date = Date()) -> String {
        "MacShun-clipboard-\(ClipboardFileExport.timestampString(for: date)).zip"
    }

    /// 将当前剪贴板存储目录打包为 ZIP 备份（先写临时目录再原子替换目标路径）。
    static func exportBackup(from storeDirectory: URL, to destinationZIP: URL, date: Date = Date()) throws -> Summary {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("MacShunBackupExport-\(UUID().uuidString)", isDirectory: true)
        let tempZip = fm.temporaryDirectory.appendingPathComponent("MacShunBackup-\(UUID().uuidString).zip")
        defer {
            try? fm.removeItem(at: staging)
            try? fm.removeItem(at: tempZip)
        }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let historySrc = storeDirectory.appendingPathComponent("history.json")
        var itemCount = 0
        if fm.fileExists(atPath: historySrc.path) {
            let data = try Data(contentsOf: historySrc)
            let items = try decoder.decode([ClipboardItem].self, from: data)
            itemCount = items.count
            try data.write(to: staging.appendingPathComponent("history.json"), options: .atomic)
        } else {
            try Data("[]".utf8).write(to: staging.appendingPathComponent("history.json"), options: .atomic)
        }

        let groupsSrc = storeDirectory.appendingPathComponent("groups.json")
        var groupCount = 0
        if fm.fileExists(atPath: groupsSrc.path) {
            let data = try Data(contentsOf: groupsSrc)
            let groups = try decoder.decode([ClipboardGroup].self, from: data)
            groupCount = groups.count
            try data.write(to: staging.appendingPathComponent("groups.json"), options: .atomic)
        }

        let blobsSrc = storeDirectory.appendingPathComponent("blobs", isDirectory: true)
        var blobCount = 0
        if fm.fileExists(atPath: blobsSrc.path) {
            let blobsDest = staging.appendingPathComponent("blobs", isDirectory: true)
            try fm.createDirectory(at: blobsDest, withIntermediateDirectories: true)
            let files = (try? fm.contentsOfDirectory(atPath: blobsSrc.path)) ?? []
            for name in files where isSafeBlobName(name) {
                let src = blobsSrc.appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: src.path, isDirectory: &isDir), !isDir.boolValue else { continue }
                try fm.copyItem(at: src, to: blobsDest.appendingPathComponent(name))
                blobCount += 1
            }
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifest = Manifest(version: 1, createdAt: date, itemCount: itemCount, groupCount: groupCount)
        try encoder.encode(manifest).write(to: staging.appendingPathComponent("backup.json"), options: .atomic)

        try runDitto(["-c", "-k", "--norsrc", staging.path, tempZip.path])
        if fm.fileExists(atPath: destinationZIP.path) {
            try fm.removeItem(at: destinationZIP)
        }
        try fm.moveItem(at: tempZip, to: destinationZIP)
        return Summary(itemCount: itemCount, groupCount: groupCount, blobCount: blobCount)
    }

    /// 校验并还原 ZIP 备份到剪贴板目录；校验不通过时不触碰原数据。
    static func restoreBackup(from zipURL: URL, to storeDirectory: URL) throws -> Summary {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("MacShunBackupRestore-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        do {
            try runDitto(["-x", "-k", zipURL.path, staging.path])
        } catch {
            throw BackupError.invalidArchive
        }

        // 严格校验解压内容，拒绝符号链接、目录穿越及未知文件。
        let allowedTopLevel: Set<String> = ["history.json", "groups.json", "backup.json", "blobs"]
        let topEntries = try fm.contentsOfDirectory(atPath: staging.path)
        for name in topEntries {
            guard allowedTopLevel.contains(name) else { throw BackupError.unsupportedEntries }
            let url = staging.appendingPathComponent(name)
            let attrs = try fm.attributesOfItem(atPath: url.path)
            if attrs[.type] as? FileAttributeType == .typeSymbolicLink {
                throw BackupError.unsupportedEntries
            }
        }

        let historyURL = staging.appendingPathComponent("history.json")
        guard fm.fileExists(atPath: historyURL.path) else { throw BackupError.unreadableHistory }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let items: [ClipboardItem]
        do {
            items = try decoder.decode([ClipboardItem].self, from: Data(contentsOf: historyURL))
        } catch {
            throw BackupError.unreadableHistory
        }

        var groupCount = 0
        let groupsURL = staging.appendingPathComponent("groups.json")
        if fm.fileExists(atPath: groupsURL.path) {
            do {
                let groups = try decoder.decode([ClipboardGroup].self, from: Data(contentsOf: groupsURL))
                groupCount = groups.count
            } catch {
                throw BackupError.unreadableHistory
            }
        }

        var blobNames: [String] = []
        let blobsStaging = staging.appendingPathComponent("blobs", isDirectory: true)
        if fm.fileExists(atPath: blobsStaging.path) {
            let names = try fm.contentsOfDirectory(atPath: blobsStaging.path)
            for name in names {
                guard isSafeBlobName(name) else { throw BackupError.unsupportedEntries }
                let entryURL = blobsStaging.appendingPathComponent(name)
                let attrs = try fm.attributesOfItem(atPath: entryURL.path)
                let fileType = attrs[.type] as? FileAttributeType
                guard fileType == .typeRegular else { throw BackupError.unsupportedEntries }
                blobNames.append(name)
            }
        }

        // 校验全部通过后再写入目标目录。
        try fm.createDirectory(at: storeDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let targetBlobs = storeDirectory.appendingPathComponent("blobs", isDirectory: true)
        let targetHistory = storeDirectory.appendingPathComponent("history.json")
        let targetGroups = storeDirectory.appendingPathComponent("groups.json")

        let backupOld = fm.temporaryDirectory.appendingPathComponent("MacShunBackupRollback-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: backupOld, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: backupOld) }

        if fm.fileExists(atPath: targetHistory.path) {
            try fm.moveItem(at: targetHistory, to: backupOld.appendingPathComponent("history.json"))
        }
        if fm.fileExists(atPath: targetGroups.path) {
            try fm.moveItem(at: targetGroups, to: backupOld.appendingPathComponent("groups.json"))
        }
        if fm.fileExists(atPath: targetBlobs.path) {
            try fm.moveItem(at: targetBlobs, to: backupOld.appendingPathComponent("blobs"))
        }

        do {
            try fm.copyItem(at: historyURL, to: targetHistory)
            if fm.fileExists(atPath: groupsURL.path) {
                try fm.copyItem(at: groupsURL, to: targetGroups)
            }
            if fm.fileExists(atPath: blobsStaging.path) {
                try fm.copyItem(at: blobsStaging, to: targetBlobs)
            } else {
                try fm.createDirectory(at: targetBlobs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
        } catch {
            // 写回失败则恢复原数据。
            try? fm.removeItem(at: targetHistory)
            try? fm.removeItem(at: targetGroups)
            try? fm.removeItem(at: targetBlobs)
            let oldHistory = backupOld.appendingPathComponent("history.json")
            let oldGroups = backupOld.appendingPathComponent("groups.json")
            let oldBlobs = backupOld.appendingPathComponent("blobs")
            if fm.fileExists(atPath: oldHistory.path) { try? fm.moveItem(at: oldHistory, to: targetHistory) }
            if fm.fileExists(atPath: oldGroups.path) { try? fm.moveItem(at: oldGroups, to: targetGroups) }
            if fm.fileExists(atPath: oldBlobs.path) { try? fm.moveItem(at: oldBlobs, to: targetBlobs) }
            throw BackupError.ioFailed(error.localizedDescription)
        }

        return Summary(itemCount: items.count, groupCount: groupCount, blobCount: blobNames.count)
    }

    private static func isSafeBlobName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains("\\") && name != ".."
    }

    private static func runDitto(_ arguments: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = arguments
        let stderr = Pipe()
        proc.standardError = stderr
        proc.standardOutput = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let msg = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw BackupError.ioFailed(msg.isEmpty ? L("压缩或解压备份失败") : msg)
        }
    }
}
