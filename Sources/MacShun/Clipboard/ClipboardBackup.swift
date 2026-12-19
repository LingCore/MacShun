// SPDX-License-Identifier: MIT

import Foundation

/// 剪贴板历史独立 ZIP 备份与还原（包含全部历史、分组、备注、图片和富格式附件）。
enum ClipboardBackup {
    static let maxArchiveEntries = 20_000
    static let maxArchiveUncompressedBytes: Int64 = 2 * 1024 * 1024 * 1024
    private static let allowedTopLevel: Set<String> = ["history.json", "groups.json", "backup.json", "blobs"]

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

    /// 将当前剪贴板存储目录打包为 ZIP 备份（同卷临时文件 + 原子替换，不破坏已有目标文件）。
    static func exportBackup(from storeDirectory: URL, to destinationZIP: URL, date: Date = Date()) throws -> Summary {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("MacShunBackupExport-\(UUID().uuidString)", isDirectory: true)
        let destParent = destinationZIP.deletingLastPathComponent()
        let tempZipBase = fm.isWritableFile(atPath: destParent.path) ? destParent : fm.temporaryDirectory
        let tempZip = tempZipBase.appendingPathComponent(".MacShunBackup-\(UUID().uuidString).zip")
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
            _ = try fm.replaceItemAt(destinationZIP, withItemAt: tempZip, backupItemName: nil, options: [])
        } else {
            try fm.moveItem(at: tempZip, to: destinationZIP)
        }
        return Summary(itemCount: itemCount, groupCount: groupCount, blobCount: blobCount)
    }

    /// 校验并还原 ZIP 备份到剪贴板目录；解压前先检查压缩包条目与总大小，校验不通过时不触碰原数据。
    static func restoreBackup(from zipURL: URL, to storeDirectory: URL) throws -> Summary {
        // 1. 解压前检查 ZIP 中央目录：拦截 ZIP 炸弹、符号链接、目录穿越及非法路径。
        try inspectArchive(at: zipURL)

        let fm = FileManager.default
        try fm.createDirectory(at: storeDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let parentDir = storeDirectory.deletingLastPathComponent()
        let workBase = fm.isWritableFile(atPath: parentDir.path) ? parentDir : fm.temporaryDirectory
        let staging = workBase.appendingPathComponent(".MacShunBackupRestore-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        do {
            try runDitto(["-x", "-k", zipURL.path, staging.path])
        } catch {
            throw BackupError.invalidArchive
        }

        // 2. 严格校验解压内容，拒绝符号链接、目录穿越及未知文件。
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

        // 3. 校验 history.json 中引用的每个附件文件名，防止清单级目录穿越（如 "../../secret"）。
        for item in items {
            if let imageFile = item.imageFile, !isSafeBlobName(imageFile) {
                throw BackupError.unsupportedEntries
            }
            for extraFile in item.extraFiles.values where !isSafeBlobName(extraFile) {
                throw BackupError.unsupportedEntries
            }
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

        // 4. 校验全部通过后再同卷原子切换目录内容，失败时无损回滚；仅在切换或完整回滚成功后清理备份目录。
        let targetBlobs = storeDirectory.appendingPathComponent("blobs", isDirectory: true)
        let targetHistory = storeDirectory.appendingPathComponent("history.json")
        let targetGroups = storeDirectory.appendingPathComponent("groups.json")

        let backupOld = workBase.appendingPathComponent(".MacShunBackupRollback-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: backupOld, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let oldHistory = backupOld.appendingPathComponent("history.json")
        let oldGroups = backupOld.appendingPathComponent("groups.json")
        let oldBlobs = backupOld.appendingPathComponent("blobs")
        var movedHistory = false
        var movedGroups = false
        var movedBlobs = false

        do {
            if fm.fileExists(atPath: targetHistory.path) {
                try fm.moveItem(at: targetHistory, to: oldHistory)
                movedHistory = true
            }
            if fm.fileExists(atPath: targetGroups.path) {
                try fm.moveItem(at: targetGroups, to: oldGroups)
                movedGroups = true
            }
            if fm.fileExists(atPath: targetBlobs.path) {
                try fm.moveItem(at: targetBlobs, to: oldBlobs)
                movedBlobs = true
            }

            try fm.moveItem(at: historyURL, to: targetHistory)
            if fm.fileExists(atPath: groupsURL.path) {
                try fm.moveItem(at: groupsURL, to: targetGroups)
            }
            if fm.fileExists(atPath: blobsStaging.path) {
                try fm.moveItem(at: blobsStaging, to: targetBlobs)
            } else {
                try fm.createDirectory(at: targetBlobs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            try? fm.removeItem(at: backupOld)
        } catch {
            // 任一步骤失败都立即回滚所有已移走的原始数据；若回滚期间仍有失败，保留 backupOld 避免用户数据永久丢失。
            var rollbackComplete = true
            if movedHistory {
                try? fm.removeItem(at: targetHistory)
                do { try fm.moveItem(at: oldHistory, to: targetHistory) } catch { rollbackComplete = false }
            }
            if movedGroups {
                try? fm.removeItem(at: targetGroups)
                do { try fm.moveItem(at: oldGroups, to: targetGroups) } catch { rollbackComplete = false }
            }
            if movedBlobs {
                try? fm.removeItem(at: targetBlobs)
                do { try fm.moveItem(at: oldBlobs, to: targetBlobs) } catch { rollbackComplete = false }
            }
            if rollbackComplete {
                try? fm.removeItem(at: backupOld)
            }
            throw BackupError.ioFailed(error.localizedDescription)
        }

        return Summary(itemCount: items.count, groupCount: groupCount, blobCount: blobNames.count)
    }

    static func isSafeBlobName(_ name: String) -> Bool {
        !name.isEmpty
            && !name.hasPrefix(".")
            && !name.contains("/")
            && !name.contains("\\")
            && !name.contains("\0")
            && name != ".."
    }

    /// 解压前读取 ZIP 中央目录，限制条目数与解压总字节数，拦截目录穿越、非法顶层项与符号链接。
    static func inspectArchive(at zipURL: URL) throws {
        guard let handle = try? FileHandle(forReadingFrom: zipURL) else {
            throw BackupError.invalidArchive
        }
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        guard fileSize >= 22 else { throw BackupError.invalidArchive }

        let tailLen = min(fileSize, 65_557)
        let tailStart = fileSize - tailLen
        try handle.seek(toOffset: tailStart)
        guard let tail = try handle.read(upToCount: Int(tailLen)), tail.count >= 22 else {
            throw BackupError.invalidArchive
        }

        // 查找 End of Central Directory (0x06054b50)
        var eocdLocal = -1
        let maxStart = tail.count - 22
        var i = maxStart
        while i >= 0 {
            if readU32(tail, at: i) == 0x0605_4b50 {
                let commentLen = Int(readU16(tail, at: i + 20))
                if i + 22 + commentLen == tail.count {
                    eocdLocal = i
                    break
                }
            }
            i -= 1
        }
        guard eocdLocal >= 0 else { throw BackupError.invalidArchive }

        var entryCount = UInt64(readU16(tail, at: eocdLocal + 10))
        var cdSize = UInt64(readU32(tail, at: eocdLocal + 12))
        var cdOffset = UInt64(readU32(tail, at: eocdLocal + 16))

        // 若存在 ZIP64 EOCD Locator (0x07064b50)，读取 64 位目录参数（先防减法/加法溢出）。
        if eocdLocal >= 20, readU32(tail, at: eocdLocal - 20) == 0x0706_4b50 {
            let zip64Offset = readU64(tail, at: eocdLocal - 12)
            guard zip64Offset <= fileSize, fileSize - zip64Offset >= 56 else { throw BackupError.invalidArchive }
            try handle.seek(toOffset: zip64Offset)
            guard let z64 = try handle.read(upToCount: 56), z64.count == 56,
                  readU32(z64, at: 0) == 0x0606_4b50 else {
                throw BackupError.invalidArchive
            }
            entryCount = readU64(z64, at: 32)
            cdSize = readU64(z64, at: 40)
            cdOffset = readU64(z64, at: 48)
        }

        guard entryCount <= UInt64(maxArchiveEntries) else {
            throw BackupError.unsupportedEntries
        }
        guard cdSize <= 64 * 1024 * 1024, cdOffset <= fileSize, cdSize <= fileSize - cdOffset else {
            throw BackupError.invalidArchive
        }

        try handle.seek(toOffset: cdOffset)
        guard let cd = try handle.read(upToCount: Int(cdSize)), UInt64(cd.count) == cdSize else {
            throw BackupError.invalidArchive
        }

        var cursor = 0
        var seenEntries = 0
        var totalUncompressed: Int64 = 0

        while cursor < cd.count {
            guard cursor + 46 <= cd.count, readU32(cd, at: cursor) == 0x0201_4b50 else {
                throw BackupError.invalidArchive
            }
            seenEntries += 1
            guard seenEntries <= maxArchiveEntries else { throw BackupError.unsupportedEntries }

            let versionMadeBy = readU16(cd, at: cursor + 4)
            let compSize32 = readU32(cd, at: cursor + 20)
            let uncompSize32 = readU32(cd, at: cursor + 24)
            let nameLen = Int(readU16(cd, at: cursor + 28))
            let extraLen = Int(readU16(cd, at: cursor + 30))
            let commentLen = Int(readU16(cd, at: cursor + 32))
            let extAttrs = readU32(cd, at: cursor + 38)
            let headerEnd = cursor + 46 + nameLen + extraLen + commentLen
            guard headerEnd <= cd.count else { throw BackupError.invalidArchive }

            // 拒绝任何非普通文件/非目录的 Unix/macOS 文件类型（涵盖 host OS = 3 UNIX、19 Darwin 及任意非零模式位，彻底拦截符号链接/设备/管道）。
            let hostOS = versionMadeBy >> 8
            let unixType = (extAttrs >> 16) & 0o170000
            if unixType != 0 {
                guard unixType == 0o100000 || unixType == 0o040000 else {
                    throw BackupError.unsupportedEntries
                }
            } else if hostOS == 3 || hostOS == 19 {
                // UNIX/Darwin 宿主下如果设置了非普通/非目录位已在上方拦截；此处保持兼容 0 模式条目。
            }

            // 计算解压后大小（兼容 ZIP64 扩展字段 0x0001）。
            var entryUncompressed: UInt64 = UInt64(uncompSize32)
            if uncompSize32 == 0xFFFF_FFFF {
                guard let z64Uncomp = parseZip64UncompressedSize(
                    in: cd,
                    extraStart: cursor + 46 + nameLen,
                    extraLength: extraLen,
                    needUncompressed: true,
                    needCompressed: compSize32 == 0xFFFF_FFFF
                ) else {
                    throw BackupError.invalidArchive
                }
                entryUncompressed = z64Uncomp
            }
            guard entryUncompressed <= UInt64(maxArchiveUncompressedBytes) else {
                throw BackupError.unsupportedEntries
            }
            let (nextTotal, overflow) = totalUncompressed.addingReportingOverflow(Int64(entryUncompressed))
            guard !overflow, nextTotal <= maxArchiveUncompressedBytes else {
                throw BackupError.unsupportedEntries
            }
            totalUncompressed = nextTotal

            // 校验条目相对路径：禁止绝对路径、反斜杠、空字节、`..` 以及白名单外路径。
            let nameData = cd[(cursor + 46)..<(cursor + 46 + nameLen)]
            guard let rawName = String(data: nameData, encoding: .utf8),
                  !rawName.isEmpty,
                  !rawName.hasPrefix("/"),
                  !rawName.contains("\\"),
                  !rawName.contains("\0") else {
                throw BackupError.unsupportedEntries
            }
            let isDirectory = rawName.hasSuffix("/")
            let trimmed = isDirectory ? String(rawName.dropLast()) : rawName
            let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard !parts.isEmpty, !parts.contains(""), !parts.contains("."), !parts.contains("..") else {
                throw BackupError.unsupportedEntries
            }
            if parts.count == 1 {
                guard allowedTopLevel.contains(parts[0]) else { throw BackupError.unsupportedEntries }
                if parts[0] == "blobs" {
                    // 顶层 "blobs" 只能是目录条目，绝不允许以非目录（或伪装符号链接）形式出现。
                    guard isDirectory else { throw BackupError.unsupportedEntries }
                } else if isDirectory || unixType == 0o040000 {
                    throw BackupError.unsupportedEntries
                }
            } else if parts.count == 2 {
                guard parts[0] == "blobs", !isDirectory, unixType != 0o040000, isSafeBlobName(parts[1]) else {
                    throw BackupError.unsupportedEntries
                }
            } else {
                throw BackupError.unsupportedEntries
            }

            cursor = headerEnd
        }
    }

    private static func parseZip64UncompressedSize(
        in data: Data,
        extraStart: Int,
        extraLength: Int,
        needUncompressed: Bool,
        needCompressed: Bool
    ) -> UInt64? {
        _ = needCompressed
        var pos = extraStart
        let end = extraStart + extraLength
        while pos + 4 <= end {
            let headerID = readU16(data, at: pos)
            let fieldSize = Int(readU16(data, at: pos + 2))
            pos += 4
            guard pos + fieldSize <= end else { return nil }
            if headerID == 0x0001, needUncompressed, fieldSize >= 8 {
                return readU64(data, at: pos)
            }
            pos += fieldSize
        }
        return nil
    }

    private static func readU16(_ data: Data, at offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        return UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
    }

    private static func readU32(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }

    private static func readU64(_ data: Data, at offset: Int) -> UInt64 {
        let lo = UInt64(readU32(data, at: offset))
        let hi = UInt64(readU32(data, at: offset + 4))
        return lo | (hi << 32)
    }

    private static func runDitto(_ arguments: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = arguments
        let stderr = Pipe()
        proc.standardError = stderr
        proc.standardOutput = FileHandle.nullDevice
        try proc.run()
        // 先排空 stderr 管道再 waitUntilExit，避免子进程写出超过 64 KB 错误信息时阻塞死锁。
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let msg = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw BackupError.ioFailed(msg.isEmpty ? L("压缩或解压备份失败") : msg)
        }
    }
}
