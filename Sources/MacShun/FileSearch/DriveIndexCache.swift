// SPDX-License-Identifier: MIT

import Compression
import CoreServices
import CryptoKit
import Foundation

/// 外接硬盘的持久化身份，用于判断磁盘缓存是否属于当前挂载的同一块卷，
/// 以及是否可以基于 FSEvents eventID 做重启后的增量追赶。
struct DriveIdentity: Equatable {
    let volumeID: String
    let fseventsUUID: String?
    let bootUUID: String?

    /// 当前系统会话 UUID（每次重启 macOS 变化），缓存一次即可。
    static let currentBootUUID: String? = {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
        let value = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }()

    static func current(for root: String) -> DriveIdentity? {
        guard root.hasPrefix("/Volumes/") else { return nil }
        let url = URL(fileURLWithPath: root, isDirectory: true)
        let keys: Set<URLResourceKey> = [
            .volumeUUIDStringKey, .volumeNameKey, .volumeTotalCapacityKey, .volumeCreationDateKey,
        ]
        let values = try? url.resourceValues(forKeys: keys)

        let volumeID: String
        if let uuid = values?.volumeUUIDString, !uuid.isEmpty {
            volumeID = "uuid:" + uuid
        } else {
            var fs = statfs()
            let fsType: String
            if statfs(root, &fs) == 0 {
                fsType = withUnsafeBytes(of: fs.f_fstypename) {
                    String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
                }
            } else {
                fsType = ""
            }
            let name = values?.volumeName ?? (root as NSString).lastPathComponent
            let capacity = values?.volumeTotalCapacity.map(String.init) ?? ""
            let created = values?.volumeCreationDate.map { String(Int64($0.timeIntervalSince1970)) } ?? ""
            guard !name.isEmpty, (!capacity.isEmpty || !created.isEmpty) else { return nil }
            volumeID = "meta:\(fsType)|\(name)|\(capacity)|\(created)"
        }

        var st = stat()
        let fseventsUUID: String?
        if stat(root, &st) == 0, let cfUUID = FSEventsCopyUUIDForDevice(st.st_dev) {
            fseventsUUID = CFUUIDCreateString(nil, cfUUID) as String
        } else {
            fseventsUUID = nil
        }

        // 缓存内的路径相对收录根。手动收录同卷不同子目录时不能把整盘快照套在子目录下。
        let parts = root.dropFirst("/Volumes/".count).split(separator: "/", maxSplits: 1)
        let scopeID = parts.count == 2 ? volumeID + "\0" + parts[1] : volumeID
        return DriveIdentity(volumeID: scopeID, fseventsUUID: fseventsUUID, bootUUID: currentBootUUID)
    }

    /// 如果上次缓存记录的 FSEvents 状态仍与当前卷连续，则返回可用于历史重放的起始 eventID。
    func resumableEventID(from cached: DriveIndexCache.Header, currentEventID: FSEventStreamEventId) -> FSEventStreamEventId? {
        guard cached.volumeID == volumeID, cached.eventID > 0, cached.eventID <= currentEventID else { return nil }
        if let saved = cached.fseventsUUID, let current = fseventsUUID {
            return saved == current ? cached.eventID : nil
        }
        // 新挂载的卷在初扫快照时 `.fseventsd` 可能尚未分配 fseventsUUID（saved == nil），
        // 或卷本身无持久化 UUID（如 exFAT/NTFS）；只要未出现过不同 fseventsUUID 且仍在同一次系统启动会话内，
        // 宿主级 FSEvents 历史序列依然连续，可安全续接追赶。
        if cached.fseventsUUID == nil, let saved = cached.bootUUID, let current = bootUUID, saved == current {
            return cached.eventID
        }
        return nil
    }
}

/// 外接硬盘文件名索引的本地持久化缓存。
/// 采用紧凑二进制 + 分块 LZ4 压缩存储 `FolderEntries`（保留已算好的小写字节、拼音与位图），
/// 启动或重新挂载时可在秒级恢复数百万文件，避免反复全盘扫描外接硬盘。
final class DriveIndexCache {
    struct Header: Codable, Equatable {
        let volumeID: String
        let fseventsUUID: String?
        let bootUUID: String?
        let eventID: UInt64
        let savedAt: TimeInterval
        let folderCount: Int
        let fileCount: Int
    }

    struct Snapshot {
        let header: Header
        var folders: IndexedFolders
    }

    private static let magic: [UInt8] = [0x4D, 0x53, 0x44, 0x58] // "MSDX"
    /// 缓存格式与外接盘扫描规则版本。调整编码或外接盘过滤规则时递增即可让旧缓存自动失效。
    private static let formatVersion: UInt32 = 2
    private static let maxHeaderBytes = 64 * 1024
    private static let chunkSize = 2 * 1024 * 1024
    private static let maxChunkBytes = 16 * 1024 * 1024
    private static let encodedItemSize = 12

    let directory: URL

    static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("MacShun/DriveIndex", isDirectory: true)
    }

    init(directory: URL = DriveIndexCache.defaultDirectory) {
        self.directory = directory
    }

    func cacheURL(for volumeID: String) -> URL {
        let digest = SHA256.hash(data: Data(volumeID.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(hex + ".msidx", isDirectory: false)
    }

    /// 只从缓存读写队列调用，不在主线程或索引写队列查磁盘。
    func storedSize(for volumeID: String) -> Int {
        (try? cacheURL(for: volumeID).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    /// 原子保存单个外接卷的目录快照。路径按相对于 `root` 的形式写入，挂载名变化后仍可复用。
    @discardableResult
    func save(
        root: String,
        identity: DriveIdentity,
        eventID: UInt64,
        folders: [String: FolderEntries],
        isCancelled: () -> Bool = { false }
    ) -> Bool {
        saveSnapshot(root: root, identity: identity, eventID: eventID, folders: folders,
                     fileLimit: nil, isCancelled: isCancelled)
    }

    /// 直接流式写入只读分区。退出时遇到大卷提前放弃，不在索引队列上复制整棵目录树。
    @discardableResult
    func save(root: String, identity: DriveIdentity, eventID: UInt64, index: IndexedFolders,
              fileLimit: Int? = nil, isCancelled: () -> Bool = { false }) -> Bool {
        saveSnapshot(root: root, identity: identity, eventID: eventID, folders: index,
                     fileLimit: fileLimit, isCancelled: isCancelled)
    }

    private func saveSnapshot<S: Sequence>(
        root: String, identity: DriveIdentity, eventID: UInt64, folders: S, fileLimit: Int?, isCancelled: () -> Bool
    ) -> Bool where S.Element == (key: String, value: FolderEntries) {
        guard !isCancelled() else { return false }
        let prefix = root == "/" ? "/" : root + "/"
        var fileCount = 0, folderCount = 0
        for (i, pair) in folders.enumerated() {
            if i.isMultiple(of: 256), isCancelled() { return false }
            guard pair.key == root || pair.key.hasPrefix(prefix) else { continue }
            folderCount += 1
            fileCount += pair.value.count
            if let fileLimit, fileCount > fileLimit { return false }
        }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            Log.app.error("外接盘缓存：无法创建目录：\(error.localizedDescription, privacy: .public)")
            return false
        }

        let targetURL = cacheURL(for: identity.volumeID)
        let tempURL = directory.appendingPathComponent(".\(targetURL.lastPathComponent).tmp.\(UUID().uuidString)", isDirectory: false)
        guard fm.createFile(atPath: tempURL.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let handle = try? FileHandle(forWritingTo: tempURL) else {
            return false
        }

        var succeeded = false
        defer {
            try? handle.close()
            if !succeeded { try? fm.removeItem(at: tempURL) }
        }

        let header = Header(
            volumeID: identity.volumeID,
            fseventsUUID: identity.fseventsUUID,
            bootUUID: identity.bootUUID,
            eventID: eventID,
            savedAt: Date().timeIntervalSince1970,
            folderCount: folderCount,
            fileCount: fileCount
        )
        guard let headerData = try? JSONEncoder().encode(header), headerData.count <= Self.maxHeaderBytes else {
            return false
        }

        var preamble = Data()
        preamble.append(contentsOf: Self.magic)
        preamble.appendLittleEndian(Self.formatVersion)
        preamble.appendLittleEndian(UInt32(headerData.count))
        preamble.append(headerData)

        do {
            try handle.write(contentsOf: preamble)
            var writer = ChunkedWriter(handle: handle, chunkSize: Self.chunkSize)
            var processed = 0
            for (path, entries) in folders {
                if processed.isMultiple(of: 256), isCancelled() { return false }
                processed += 1

                let relative: Substring
                if path == root {
                    relative = ""
                } else if path.hasPrefix(prefix) {
                    relative = path.dropFirst(prefix.count)
                } else {
                    continue
                }

                let fields = entries.serializedFields()
                let relBytes = Array(relative.utf8)
                let recordSize = 4 + relBytes.count + 4 + 8 * 4 + 4 + 4 + fields.bytes.count + 4 + fields.items.count * Self.encodedItemSize
                try writer.ensureSpace(for: recordSize)

                writer.appendUInt32(UInt32(relBytes.count))
                writer.appendBytes(relBytes)
                writer.appendUInt32(UInt32(fields.count))
                writer.appendUInt64(fields.namePairs)
                writer.appendUInt64(fields.literalCharMask)
                writer.appendUInt64(fields.hanNameCharMask)
                writer.appendUInt64(fields.extBloom)
                writer.appendUInt32(fields.hanInitialAndFlag)
                writer.appendUInt32(UInt32(fields.bytes.count))
                // 单个目录也可能大于读端允许的一整块，在字节或记录边界分片。
                if fields.bytes.count > Self.chunkSize {
                    for start in stride(from: 0, to: fields.bytes.count, by: Self.chunkSize) {
                        guard !isCancelled() else { return false }
                        let end = min(fields.bytes.count, start + Self.chunkSize)
                        try writer.ensureSpace(for: end - start)
                        writer.buffer.append(contentsOf: fields.bytes[start..<end])
                    }
                } else { writer.appendBytes(fields.bytes) }
                try writer.ensureSpace(for: 4)
                writer.appendUInt32(UInt32(fields.items.count))
                for (offset, item) in fields.items.enumerated() {
                    if writer.buffer.count + Self.encodedItemSize > Self.chunkSize { try writer.flushChunk() }
                    if offset.isMultiple(of: 4096), isCancelled() { return false }
                    writer.appendUInt32(item.nameStart)
                    writer.appendUInt16(item.nameLength)
                    writer.appendUInt16(item.lowerLength)
                    writer.appendUInt8(item.extLength)
                    writer.appendUInt8(item.extHash)
                    writer.appendUInt8(item.attributes)
                    writer.appendUInt8(item.rankedLength)
                }
            }
            guard !isCancelled() else { return false }
            try writer.finish()
            try handle.close()

            if fm.fileExists(atPath: targetURL.path) {
                _ = try fm.replaceItemAt(targetURL, withItemAt: tempURL)
            } else {
                try fm.moveItem(at: tempURL, to: targetURL)
            }
            succeeded = true
            return true
        } catch {
            Log.app.error("外接盘缓存：写入失败：\(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// 读取并校验指定卷的缓存快照。损坏、版本不匹配或被取消时返回 nil（损坏文件会自动清理）。
    func load(root: String, identity: DriveIdentity, isCancelled: () -> Bool = { false }) -> Snapshot? {
        let url = cacheURL(for: identity.volumeID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        func removeCorrupted() -> Snapshot? {
            try? FileManager.default.removeItem(at: url)
            return nil
        }

        guard let fixed = try? handle.read(upToCount: 12), fixed.count == 12 else { return removeCorrupted() }
        guard fixed.prefix(4).elementsEqual(Self.magic) else { return removeCorrupted() }
        let version = fixed.readUInt32LE(at: 4)
        guard version == Self.formatVersion else { return removeCorrupted() }
        let headerLength = Int(fixed.readUInt32LE(at: 8))
        guard headerLength > 0, headerLength <= Self.maxHeaderBytes,
              let headerData = try? handle.read(upToCount: headerLength), headerData.count == headerLength,
              let header = try? JSONDecoder().decode(Header.self, from: headerData),
              header.volumeID == identity.volumeID, header.folderCount >= 0 else {
            return removeCorrupted()
        }

        var folders = IndexedFolders()
        let prefix = root == "/" ? "/" : root + "/"

        var reader = ChunkedReader(handle: handle, maxChunkBytes: Self.maxChunkBytes)
        do {
            for i in 0 ..< header.folderCount {
                if i.isMultiple(of: 256), isCancelled() { return nil }
                guard let relLen = try reader.readUInt32(), relLen <= Self.maxChunkBytes,
                      let relBytes = try reader.readBytes(Int(relLen)),
                      let count = try reader.readUInt32(),
                      let namePairs = try reader.readUInt64(),
                      let literalCharMask = try reader.readUInt64(),
                      let hanNameCharMask = try reader.readUInt64(),
                      let extBloom = try reader.readUInt64(),
                      let hanInitialAndFlag = try reader.readUInt32(),
                      let bytesLen = try reader.readUInt32(),
                      let rawBytes = try reader.readBytes(Int(bytesLen)),
                      let itemsLen = try reader.readUInt32(), itemsLen >= count, Int(itemsLen) <= 2 * Int(count),
                      Int(count) <= header.fileCount - folders.fileCount else {
                    return removeCorrupted()
                }
                let itemCount = Int(itemsLen)
                var items: [FolderEntries.Item] = []
                items.reserveCapacity(min(itemCount, 65_536))
                var expectedStart = 0
                var expectingDisplay = false
                var names = 0
                while items.count < itemCount {
                    if !items.isEmpty, isCancelled() { return nil }
                    let n = min(4096, itemCount - items.count)
                    guard try reader.ensure(n * Self.encodedItemSize) else { return removeCorrupted() }
                    let rawItems = reader.buffer
                    var offset = reader.position
                    for _ in 0..<n {
                        let nameStart = rawItems.readUInt32LE(at: offset)
                        let nameLength = rawItems.readUInt16LE(at: offset + 4)
                        let lowerLength = rawItems.readUInt16LE(at: offset + 6)
                        let extLength = rawItems[offset + 8]
                        let extHash = rawItems[offset + 9]
                        let attributes = rawItems[offset + 10]
                        let rankedLength = rawItems[offset + 11]
                        offset += Self.encodedItemSize

                        let separate = (attributes & FolderEntries.Item.separateLowerFlag) != 0
                        let flags = attributes & 0x1F
                        let display = flags & FolderEntries.displayNameFlag != 0
                        let hasDisplay = flags & FolderEntries.hasDisplayNameFlag != 0
                        let nextStart = Int(nameStart) + Int(nameLength) + (separate ? Int(lowerLength) : 0)
                        guard Int(nameStart) == expectedStart,
                              separate || nameLength == lowerLength,
                              nextStart <= rawBytes.count,
                              rankedLength <= 80,
                              display == expectingDisplay, !(display && hasDisplay)
                        else { return removeCorrupted() }
                        expectingDisplay = hasDisplay
                        if !display { names += 1 }
                        expectedStart = nextStart
                        items.append(FolderEntries.Item(
                            nameStart: nameStart,
                            nameLength: nameLength,
                            lowerLength: lowerLength,
                            extLength: extLength,
                            extHash: extHash,
                            attributes: attributes,
                            rankedLength: rankedLength
                        ))
                    }
                    reader.position = offset
                }
                guard !expectingDisplay, names == Int(count), expectedStart == rawBytes.count,
                      Self.validRelativePath(relBytes), let relPath = String(bytes: relBytes, encoding: .utf8)
                else { return removeCorrupted() }
                let fullPath = relPath.isEmpty ? root : prefix + relPath
                let entries = FolderEntries(
                    restoring: .init(
                        bytes: rawBytes,
                        items: items,
                        count: Int(count),
                        namePairs: namePairs,
                        literalCharMask: literalCharMask,
                        hanNameCharMask: hanNameCharMask,
                        extBloom: extBloom,
                        hanInitialAndFlag: hanInitialAndFlag
                    )
                )
                folders[fullPath] = entries
            }
            guard !isCancelled() else { return nil }
            guard folders.folderCount == header.folderCount, folders.fileCount == header.fileCount else { return removeCorrupted() }
            return Snapshot(header: header, folders: folders)
        } catch {
            return removeCorrupted()
        }
    }

    /// 只允许目录名序列。按 UTF-8 字节核对分隔符，避免为每一级目录建立子串。
    private static func validRelativePath(_ path: [UInt8]) -> Bool {
        if path.isEmpty { return true }
        var start = 0
        for i in 0...path.count {
            if i < path.count {
                if path[i] == 0 { return false }
                if path[i] != 0x2F { continue }
            }
            if start == i { return false }
            if path[start] == 0x2E && (i == start + 1 || (i == start + 2 && path[start + 1] == 0x2E)) { return false }
            start = i + 1
        }
        return true
    }

    func remove(for volumeID: String) {
        try? FileManager.default.removeItem(at: cacheURL(for: volumeID))
    }

    func clearAll() {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - 分块 LZ4 读写

    private struct ChunkedWriter {
        let handle: FileHandle
        let chunkSize: Int
        var buffer: [UInt8] = []
        var scratch: [UInt8] = []

        init(handle: FileHandle, chunkSize: Int) {
            self.handle = handle
            self.chunkSize = chunkSize
            buffer.reserveCapacity(chunkSize)
        }

        mutating func ensureSpace(for bytes: Int) throws {
            if !buffer.isEmpty && buffer.count + bytes > chunkSize {
                try flushChunk()
            }
        }

        mutating func appendUInt8(_ value: UInt8) { buffer.append(value) }

        mutating func appendUInt16(_ value: UInt16) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { buffer.append(contentsOf: $0) }
        }

        mutating func appendUInt32(_ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { buffer.append(contentsOf: $0) }
        }

        mutating func appendUInt64(_ value: UInt64) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { buffer.append(contentsOf: $0) }
        }

        mutating func appendBytes(_ bytes: [UInt8]) {
            buffer.append(contentsOf: bytes)
        }

        mutating func flushChunk() throws {
            guard !buffer.isEmpty else { return }
            let rawCount = buffer.count
            if scratch.count < rawCount { scratch = [UInt8](repeating: 0, count: rawCount) }
            let encodedCount = buffer.withUnsafeBytes { src -> Int in
                scratch.withUnsafeMutableBytes { dst in
                    compression_encode_buffer(
                        dst.bindMemory(to: UInt8.self).baseAddress!, rawCount,
                        src.bindMemory(to: UInt8.self).baseAddress!, rawCount,
                        nil, COMPRESSION_LZ4
                    )
                }
            }
            var chunkHeader = Data()
            chunkHeader.appendLittleEndian(UInt32(rawCount))
            if encodedCount > 0 && encodedCount < rawCount {
                chunkHeader.append(1) // LZ4
                chunkHeader.appendLittleEndian(UInt32(encodedCount))
                try handle.write(contentsOf: chunkHeader)
                try scratch.withUnsafeBytes { ptr in
                    try handle.write(contentsOf: Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr.baseAddress!), count: encodedCount, deallocator: .none))
                }
            } else {
                chunkHeader.append(0) // raw
                chunkHeader.appendLittleEndian(UInt32(rawCount))
                try handle.write(contentsOf: chunkHeader)
                try buffer.withUnsafeBytes { ptr in
                    try handle.write(contentsOf: Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr.baseAddress!), count: rawCount, deallocator: .none))
                }
            }
            buffer.removeAll(keepingCapacity: true)
        }

        mutating func finish() throws {
            try flushChunk()
            var sentinel = Data()
            sentinel.appendLittleEndian(UInt32(0))
            try handle.write(contentsOf: sentinel)
        }
    }

    private struct ChunkedReader {
        let handle: FileHandle
        let maxChunkBytes: Int
        var buffer: [UInt8] = []
        var position = 0
        var eof = false

        init(handle: FileHandle, maxChunkBytes: Int) {
            self.handle = handle
            self.maxChunkBytes = maxChunkBytes
        }

        mutating func ensure(_ needed: Int) throws -> Bool {
            while buffer.count - position < needed {
                guard !eof else { return false }
                if position > 0 {
                    buffer.removeFirst(position)
                    position = 0
                }
                guard try readNextChunk() else { return false }
            }
            return true
        }

        private mutating func readNextChunk() throws -> Bool {
            guard let lenData = try handle.read(upToCount: 4), lenData.count == 4 else { return false }
            let rawLen = Int(lenData.readUInt32LE(at: 0))
            if rawLen == 0 { eof = true; return false }
            guard rawLen <= maxChunkBytes,
                  let meta = try handle.read(upToCount: 5), meta.count == 5 else { return false }
            let mode = meta[0]
            let storedLen = Int(meta.readUInt32LE(at: 1))
            guard storedLen > 0, storedLen <= maxChunkBytes,
                  let payload = try handle.read(upToCount: storedLen), payload.count == storedLen else { return false }

            if mode == 0 {
                guard storedLen == rawLen else { return false }
                buffer.append(contentsOf: payload)
                return true
            } else if mode == 1 {
                var decoded = [UInt8](repeating: 0, count: rawLen)
                let outLen = payload.withUnsafeBytes { src in
                    decoded.withUnsafeMutableBytes { dst in
                        compression_decode_buffer(
                            dst.bindMemory(to: UInt8.self).baseAddress!, rawLen,
                            src.bindMemory(to: UInt8.self).baseAddress!, storedLen,
                            nil, COMPRESSION_LZ4
                        )
                    }
                }
                guard outLen == rawLen else { return false }
                buffer.append(contentsOf: decoded)
                return true
            } else {
                return false
            }
        }

        mutating func readUInt8() throws -> UInt8? {
            guard try ensure(1) else { return nil }
            let value = buffer[position]
            position += 1
            return value
        }

        mutating func readUInt32() throws -> UInt32? {
            guard try ensure(4) else { return nil }
            let value = buffer.readUInt32LE(at: position)
            position += 4
            return value
        }

        mutating func readUInt64() throws -> UInt64? {
            guard try ensure(8) else { return nil }
            let value = buffer.readUInt64LE(at: position)
            position += 8
            return value
        }

        mutating func readBytes(_ count: Int) throws -> [UInt8]? {
            if count == 0 { return [] }
            if count <= buffer.count - position {
                defer { position += count }
                return Array(buffer[position ..< position + count])
            }
            // 按实际可读数据增长，不能仅凭文件头声明的长度分配。
            var bytes: [UInt8] = []
            while bytes.count < count {
                guard try ensure(1) else { return nil }
                let length = min(count - bytes.count, buffer.count - position)
                bytes.append(contentsOf: buffer[position ..< position + length])
                position += length
            }
            return bytes
        }
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        Swift.withUnsafeMutableBytes(of: &value) { dst in
            copyBytes(to: dst.bindMemory(to: UInt8.self), from: offset ..< offset + 4)
        }
        return UInt32(littleEndian: value)
    }
}

private extension Array where Element == UInt8 {
    func readUInt16LE(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }

    func readUInt64LE(at offset: Int) -> UInt64 {
        UInt64(readUInt32LE(at: offset)) | (UInt64(readUInt32LE(at: offset + 4)) << 32)
    }
}
