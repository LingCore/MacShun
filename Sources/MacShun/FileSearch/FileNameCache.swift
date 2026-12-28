// SPDX-License-Identifier: MIT

import Foundation

/// 仅在 FileIndex.searchQueue 上访问。最近四次完整查询之外，只记少量首屏。
/// 目录集合在排名截断之前采集，不能用前一页的路径代替，否则继续输入会漏掉靠后的文件。
final class FileNameCache {
    struct Key: Equatable {
        private struct Branch: Equatable {
            let terms: [String]
            let fullName: String
            let filters: FileSearchFilters

            init(_ q: FileMatcher.Query) {
                terms = q.terms.map(\.text)
                fullName = q.fullName.text
                filters = q.filters
            }
        }
        private let branches: [Branch]
        let options: FileSearchOptions
        let boosts: [String: Double]
        let preferred: String?
        let excluded: [String]

        init?(_ search: FileNameSearch) {
            let q = search.query
            guard search.network.isEmpty, search.within == nil, q.isPlainName, q.scopedDirectory == nil,
                  q.directoryInput == nil, q.nameTerms == nil, !q.needsMetadata,
                  !search.options.needsMetadata, search.limit <= 2048,
                  q.branches.allSatisfy({ $0.filters.fitsQueryCache && $0.fullName.bytes.count <= 1024
                      && $0.terms.allSatisfy { $0.pronunciation == nil } }) else { return nil }
            branches = q.branches.map(Branch.init)
            options = search.options
            boosts = search.boosts
            preferred = search.preferredFolder
            excluded = search.excludedFolders
        }

        /// 仅影响淘汰顺序，不作为候选目录的依据。中文与多个普通词也能合并输入过程。
        func isTypingPrefix(of next: Key) -> Bool {
            guard branches.count == 1, next.branches.count == 1,
                  branches[0].filters.isEmpty, next.branches[0].filters.isEmpty, options == next.options else { return false }
            let earlier = branches[0].fullName.utf8, later = next.branches[0].fullName.utf8
            return !earlier.isEmpty && earlier.count < later.count && later.starts(with: earlier)
        }

        var prefix: String? {
            guard branches.count == 1, let branch = branches.first, branch.filters.isEmpty else { return nil }
            let terms = branch.terms
            guard terms.count == 1, !terms[0].isEmpty, terms[0] != "." else { return nil }
            return terms[0]
        }

        /// 和匹配器一样比较归一化后的字节。组合字符改写了前一个字时，重新搜索。
        func extends(_ earlier: Key) -> Bool {
            guard excluded == earlier.excluded, let parent = earlier.prefix, let current = prefix else { return false }
            return current.utf8.starts(with: parent.utf8)
        }
    }

    struct Entry {
        let key: Key
        let limit: Int
        let rows: [FileSearchResult]
        let directories: Set<String>?
    }

    private static let fullEntries = 4
    private static let firstPage = 61   // 展开的 60 行与判断是否有下一页的额外一行
    private static let keyLimit = 16
    private static let rowBudget = fullEntries * 2048
    private static let prefixLimit = 24

    let attributes = FileAttributeCache()
    private var version: IndexedFolders.Version?
    private var entries: [Entry] = []
    private var prefixPages: [Entry] = []
    // 只留一轮。不可变快照内每个分区的遍历顺序固定，写入任何目录都会分离 version。
    typealias CandidateBits = [Int: [UInt64]]
    private var candidates: (key: Key, bits: CandidateBits)?

    func reset() {
        attributes.invalidate()
        version = nil
        entries.removeAll()
        prefixPages.removeAll()
        candidates = nil
    }

    func candidateBits(for key: Key, in folders: IndexedFolders) -> CandidateBits? {
        guard version === folders.version, let candidates, key.extends(candidates.key) else { return nil }
        return candidates.bits
    }

    func lookup(_ key: Key, limit: Int, in folders: IndexedFolders) -> (rows: [FileSearchResult]?, directories: Set<String>?) {
        if version !== folders.version {
            entries.removeAll()
            prefixPages.removeAll()
            candidates = nil
            version = folders.version
        }
        if let i = entries.lastIndex(where: { $0.key == key && ($0.limit >= limit || $0.rows.count < $0.limit) }) {
            let rows = Array(entries[i].rows.prefix(limit))
            if i != entries.count - 1 { remember(entries.remove(at: i)) }
            return (rows, nil)
        }
        if let entry = prefixPages.last(where: { $0.key == key && ($0.limit >= limit || $0.rows.count < $0.limit) }) {
            return (Array(entry.rows.prefix(limit)), nil)
        }
        guard key.prefix != nil else { return (nil, nil) }
        let dirs = entries.suffix(Self.fullEntries).compactMap { entry -> Set<String>? in
            guard key.extends(entry.key) else { return nil }
            return entry.directories
        }.min { $0.count < $1.count }
        return (nil, dirs)
    }

    func save(_ entry: Entry, bits: CandidateBits? = nil) {
        if let bits { candidates = (entry.key, bits) }
        entries.removeAll { $0.key == entry.key }
        prefixPages.removeAll { $0.key == entry.key }
        remember(entry)
    }

    /// 连续打字时，短前缀也可能在下一键到来前完成。不能让它们立即挤掉常用的完整词。
    /// 旧页放弃目录集合并同步缩小 limit，避免把截断的首屏误当作完整结果。
    private func remember(_ entry: Entry) {
        if entries.count >= Self.fullEntries {
            let i = entries.count - Self.fullEntries
            let older = entries[i]
            let limit = min(older.limit, Self.firstPage)
            if older.key.isTypingPrefix(of: entries[i + 1].key) {
                // 回删和重复输入可直接取前缀首屏。它们不挤占完整词的位置，也不用于继续筛选。
                entries.remove(at: i)
                prefixPages.append(Entry(key: older.key, limit: limit, rows: Array(older.rows.prefix(limit)), directories: nil))
            } else if older.directories != nil || older.limit > Self.firstPage {
                entries[i] = Entry(key: older.key, limit: limit, rows: Array(older.rows.prefix(limit)), directories: nil)
            }
        }
        entries.append(entry)
        var total = entries.reduce(0) { $0 + $1.rows.count }
        while entries.count > Self.keyLimit || total > Self.rowBudget {
            total -= entries.removeFirst().rows.count
        }
        total += prefixPages.reduce(0) { $0 + $1.rows.count }
        while prefixPages.count > Self.prefixLimit || total > Self.rowBudget {
            total -= prefixPages.removeFirst().rows.count
        }
    }
}

/// 全局本地属性排序和筛选按需填充。快照内的项下标稳定，不重复存储完整路径。
/// 文件原地改写不一定改变名称快照，因此另由事件撤销，且从首次读取起最多复用两秒。
final class FileAttributeCache {
    static let capacity = 65_536
    private static let displayMetadataCapacity = 512
    private struct State {
        let version: IndexedFolders.Version
        let expires: ContinuousClock.Instant
        var count = 0
        var folders: [String: [Int: FileSearchMetadata]] = [:]
        // 列表续页只复用上次已经显示的那段，和查询缓存共享数组存储。
        var displayed: ArraySlice<FileSearchResult> = []
        // 按路径缓存最近展示行的 lstat 结果（含 nil），连续补字同行换位不再重复 lstat。
        var displayByPath: [String: FileSearchMetadata?] = [:]
    }

    private let state = Locked<State?>(nil)

    func invalidate() { state.set(nil) }

    func prepare(for version: IndexedFolders.Version) {
        state.update { current in
            if let current, current.version === version, current.expires > .now { return }
            current = State(version: version, expires: .now + .seconds(2))
        }
    }

    func displayedPage() -> ArraySlice<FileSearchResult> {
        state.withLock { current in
            guard let current, current.expires > .now else { return [] }
            return current.displayed
        }
    }

    func rememberPage(_ rows: ArraySlice<FileSearchResult>) {
        state.update { $0?.displayed = rows }
    }

    /// 批量快照读取展示行元数据缓存，避免在主循环里逐行加锁。
    func snapshotDisplayMetadata() -> [String: FileSearchMetadata?] {
        state.withLock { current in
            guard let current, current.expires > .now else { return [:] }
            return current.displayByPath
        }
    }

    func storeDisplayMetadata(_ entries: [(String, FileSearchMetadata?)]) {
        guard !entries.isEmpty else { return }
        state.update { current in
            guard current != nil else { return }
            if (current!.displayByPath.count + entries.count) > Self.displayMetadataCapacity {
                current!.displayByPath.removeAll(keepingCapacity: true)
            }
            for (path, value) in entries {
                current!.displayByPath[path] = value
            }
        }
    }

    func attributes(in folder: String) -> [Int: FileSearchMetadata] {
        state.withLock { $0?.folders[folder] ?? [:] }
    }

    func store(_ values: [Int: FileSearchMetadata], in folder: String) {
        state.update { current in
            guard let count = current?.count else { return }
            let next = count + values.count - (current?.folders[folder]?.count ?? 0)
            guard next <= Self.capacity else { return }
            current?.folders[folder] = values
            current?.count = next
        }
    }
}
