// SPDX-License-Identifier: MIT

import Foundation

struct FileSearchLocation: Codable, Equatable, Identifiable {
    struct Share: Codable, Equatable {
        let server: String
        let name: String
        let subpath: String
    }

    let id: UUID
    let path: String
    let share: Share?

    init(id: UUID, path: String, share: Share?) {
        self.id = id
        self.path = path
        self.share = share
    }

    init?(path: String, mounts: [SearchVolume] = SearchVolume.mounted()) {
        let path = URL(fileURLWithPath: path).standardizedFileURL.path
        guard path != "/", path != "/Volumes" else { return nil }
        id = UUID()
        self.path = path
        if let volume = mounts.filter({ $0.contains(path) }).max(by: { $0.path.count < $1.path.count }), !volume.isLocal {
            guard let host = volume.server, let name = volume.share else { return nil }
            share = Share(server: host, name: name, subpath: String(path.dropFirst(volume.path.count)))
        } else {
            share = nil
        }
    }

    var name: String { (path as NSString).lastPathComponent }

    func matches(_ other: Self) -> Bool {
        if let share { return share == other.share }
        return other.share == nil && path == other.path
    }

    func mountedPath(in mounts: [SearchVolume]) -> String? {
        guard let share else { return path }
        let matches = mounts
            .filter { $0.server == share.server && $0.share == share.name }
            .compactMap { volume -> String? in
                let candidate = URL(fileURLWithPath: volume.path + share.subpath).standardizedFileURL.path
                return volume.contains(candidate) ? candidate : nil
            }.sorted()
        return matches.contains(path) ? path : matches.first
    }
}

enum FileSearchLocationStatus: Equatable {
    case indexing, ready, offline, unavailable

    var title: String {
        switch self {
        case .indexing: L("正在收录")
        case .ready: L("已收录")
        case .offline: L("共享已离线")
        case .unavailable: L("无法读取文件夹")
        }
    }
}

/// Uses the cached mount table so testing availability cannot block on a network share.
struct SearchVolume {
    let path: String
    let isLocal: Bool
    let isAPFS: Bool
    let server: String?
    let share: String?

    init(path: String, isLocal: Bool, smbSource: String? = nil, isAPFS: Bool = false) {
        self.path = path
        self.isLocal = isLocal
        self.isAPFS = isAPFS
        let url = smbSource.flatMap { URLComponents(string: "smb:" + $0) }
        server = url?.host?.lowercased()
        share = url?.path.split(separator: "/").first?.lowercased()
    }

    func contains(_ file: String) -> Bool { Self.contains(file, under: path) }

    static func contains(_ file: String, under root: String) -> Bool {
        file == root || file.hasPrefix(root == "/" ? "/" : root + "/")
    }

    static func coalescesDirectoryEvents(at path: String, mounts: [Self]) -> Bool {
        let volume = mounts.filter { $0.path.hasPrefix("/Volumes/") && $0.contains(path) }
            .max { $0.path.count < $1.path.count }
        return volume?.isLocal == true && volume?.isAPFS == true
    }

    static func mounted() -> [Self] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        var buffer = Array(repeating: statfs(), count: Int(count) + 16)
        let read = buffer.withUnsafeMutableBufferPointer {
            getfsstat($0.baseAddress, Int32($0.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        }
        guard read > 0 else { return [] }
        return buffer.prefix(Int(read)).map { mount in
            let type = decode(mount.f_fstypename)
            return Self(path: decode(mount.f_mntonname), isLocal: mount.f_flags & UInt32(MNT_LOCAL) != 0,
                        smbSource: type == "smbfs" ? decode(mount.f_mntfromname) : nil, isAPFS: type == "apfs")
        }
    }

    private static func decode<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

struct NetworkSearchSnapshot {
    static let metadataMaxAge: TimeInterval = 1800

    let root: String
    let folders: IndexedFolders
    let metadata: [String: FileSearchMetadata]
    let stamps: [String: DirectoryStamp]
    let metadataRefreshedAt: Date

    /// 复用上一轮目录标记未变的目录条目；文件元数据每 30 分钟或显式刷新时重读，避免原地覆盖文件导致大小/修改时间永久陈旧。
    static func read(_ root: String, reusing previous: Self? = nil, cancelled: () -> Bool) -> Self? {
        let reuse = previous?.root == root ? previous : nil
        let now = Date()
        let reuseMetadata = reuse.map { now.timeIntervalSince($0.metadataRefreshedAt) < metadataMaxAge } ?? false
        var pending = [root]
        var folders = IndexedFolders()
        var metadata: [String: FileSearchMetadata] = [:]
        var stamps: [String: DirectoryStamp] = [:]
        while let folder = pending.popLast() {
            guard !cancelled() else { return nil }
            let stamp = DirectoryStamp(path: folder)
            if let reuse, let stamp, reuse.stamps[folder] == stamp, let cachedEntries = reuse.folders[folder] {
                folders[folder] = cachedEntries
                stamps[folder] = stamp
                for index in cachedEntries.indices {
                    guard !cancelled() else { return nil }
                    let name = cachedEntries.name(at: index)
                    let path = folder == "/" ? "/" + name : folder + "/" + name
                    if reuseMetadata, let meta = reuse.metadata[path] {
                        metadata[path] = meta
                    } else {
                        metadata[path] = FileSearchMetadata.read(path)
                    }
                    if cachedEntries.isTraversable(at: index) { pending.append(path) }
                }
                continue
            }
            guard let listing = autoreleasepool(invoking: { FileSearchDirectory.read(folder, recordStamp: true, isCancelled: cancelled) }) else {
                if folder == root { return nil }
                continue
            }
            folders[folder] = listing.entries
            if let stamp { stamps[folder] = stamp }
            pending.append(contentsOf: listing.subfolders)
            for index in listing.entries.indices {
                guard !cancelled() else { return nil }
                let path = folder == "/" ? "/" + listing.entries.name(at: index) : folder + "/" + listing.entries.name(at: index)
                metadata[path] = FileSearchMetadata.read(path)
            }
        }
        let refreshedAt = reuseMetadata ? (reuse?.metadataRefreshedAt ?? now) : now
        return Self(root: root, folders: folders, metadata: metadata, stamps: stamps, metadataRefreshedAt: refreshedAt)
    }
}
