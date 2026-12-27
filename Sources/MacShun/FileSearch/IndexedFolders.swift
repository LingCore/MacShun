// SPDX-License-Identifier: MIT

import Foundation

/// 发布给查询的值快照。更新一个目录只需复制它所在的分区，各分区也可以独立匹配。
struct IndexedFolders: Sequence {
    typealias Partition = [String: FolderEntries]
    // 分区数是 2 的幂，插入和查找使用同一个哈希掩码。
    // 频繁发布时只复制涉及的分区。分区过大时改一个文件也会复制数万个目录。
    private static let partitionCount = 256
    private(set) var partitions = Array(repeating: Partition(), count: partitionCount)
    // 缓存或读快照持有版本时，任何写入（含同目录内改名）都要分离版本。
    final class Version {}
    private(set) var version = Version()
    let directorySetID = UUID()
    private(set) var pathRevisions = Array(repeating: UInt64(0), count: partitionCount)
    private(set) var fileCount = 0
    static let sliceThreshold = 32_768
    private(set) var largeFolders = Set<String>()

    init(_ folders: Partition = [:]) { merge(folders) }

    subscript(path: String) -> FolderEntries? {
        get { partitions[path.hashValue & (partitions.count - 1)][path] }
        set {
            if !isKnownUniquelyReferenced(&version) { version = Version() }
            let part = path.hashValue & (partitions.count - 1)
            let old: FolderEntries?
            if var newValue {
                newValue.pathTraits = FolderSearchTraits(path)
                old = partitions[part].updateValue(newValue, forKey: path)
            } else {
                old = partitions[part].removeValue(forKey: path)
            }
            if (old == nil) != (newValue == nil) { pathRevisions[part] &+= 1 }
            if (newValue?.count ?? 0) >= Self.sliceThreshold { largeFolders.insert(path) }
            else if (old?.count ?? 0) >= Self.sliceThreshold { largeFolders.remove(path) }
            fileCount += (newValue?.count ?? 0) - (old?.count ?? 0)
        }
    }

    mutating func merge(_ folders: Partition) {
        for (path, entries) in folders { self[path] = entries }
    }

    var folderCount: Int { partitions.reduce(0) { $0 + $1.count } }

    /// 入参是已校验、随后即释放的缓存快照。冲突路径一律使用传入值。
    mutating func adopt(_ incoming: inout Self) {
        if incoming.folderCount > folderCount {
            swap(&self, &incoming)
            for (path, entries) in incoming where self[path] == nil { self[path] = entries }
        } else {
            for (path, entries) in incoming { self[path] = entries }
        }
    }

    func makeIterator() -> FlattenSequence<[Partition]>.Iterator {
        partitions.joined().makeIterator()
    }
}
