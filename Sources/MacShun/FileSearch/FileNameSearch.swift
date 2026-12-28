// SPDX-License-Identifier: MIT

import Foundation

/// 单层路径直达可在面板关闭后留下本层结果。上级目录失效时，退回全局搜索和关闭
/// 面板必须在同一把锁上决定先后，确保两种时序都能停止全索引遍历。
final class FileNameRequest {
    private enum State { case direct, finishingDirect, searching, cancelled }
    private let state: Locked<State>

    init(direct: Bool) { state = Locked(direct ? .direct : .searching) }

    func cancel() { state.set(.cancelled) }
    func isCancelled() -> Bool { state.get() == .cancelled }

    func closePanel() {
        state.update { current in
            current = current == .direct || current == .finishingDirect ? .finishingDirect : .cancelled
        }
    }

    func beginFallback() -> Bool {
        state.update { current in
            guard current == .direct || current == .searching else { return false }
            current = .searching
            return true
        }
    }
}

/// 在文件名快照上执行查询；显式选择的文件夹也可临时读取未收录的目录项。
struct FileNameSearch {
    private static let directoryLimit = 8192

    enum DirectoryStatus { case listing, unavailable, partial, outsideFolder, offline, indexing }

    struct Page {
        let results: [FileSearchResult]
        var directory: DirectoryStatus? = nil
    }

    let query: FileMatcher.Query
    let limit: Int
    let boosts: [String: Double]
    let preferredFolder: String?
    var within: FileSearchFolder? = nil
    var options: FileSearchOptions = .init()
    var network: [NetworkSearchSnapshot] = []
    /// 用户排除的文件夹（标准路径）。仅在全局搜索时跳过，主动进入或输入具体路径时仍可访问。
    var excludedFolders: [String] = []
    /// 多取一页时，缓存已有足够显示的行就不重新排名。
    var visibleLimit: Int? = nil
    var beginFallback: (() -> Bool)? = nil

    func run(in folders: IndexedFolders, cache: FileNameCache? = nil, isCancelled: () -> Bool) -> Page? {
        let resolvedQuery = query.resolvingScopedDirectory(in: folders)
        let active = resolvedQuery.scopedDirectory == query.scopedDirectory
            ? self
            : Self(query: resolvedQuery, limit: limit, boosts: boosts, preferredFolder: preferredFolder,
                   within: within, options: options, network: network, excludedFolders: excludedFolders)
        guard let exact = active.matchingPage(in: folders, cache: cache, isCancelled: isCancelled) else { return nil }
        guard exact.results.isEmpty, !isCancelled(), let spoken = resolvedQuery.withHomophones() else { return exact }
        let fallback = Self(query: spoken, limit: limit, boosts: boosts, preferredFolder: preferredFolder,
                            within: within, options: options, network: network, excludedFolders: excludedFolders)
        guard let page = fallback.matchingPage(in: folders, isCancelled: isCancelled) else { return nil }
        return Page(results: page.results.map { result in
            var result = result
            result.isHomophone = true
            return result
        }, directory: page.directory)
    }

    private func isExcluded(_ path: String) -> Bool {
        guard !excludedFolders.isEmpty else { return false }
        let scope = query.scopedDirectory ?? within?.path
        return excludedFolders.contains { excluded in
            SearchVolume.contains(path, under: excluded) && scope.map { SearchVolume.contains($0, under: excluded) } != true
        }
    }

    private func matchingPage(in folders: IndexedFolders, cache: FileNameCache? = nil, isCancelled: () -> Bool) -> Page? {
        guard !isCancelled() else { return nil }
        let effectiveWithin: FileSearchFolder?
        if let scoped = query.scopedDirectory {
            if let within {
                guard within.includes(scoped) else { return Page(results: [], directory: .outsideFolder) }
                if scoped != within.path, networkSnapshot(for: scoped) == nil,
                   !within.canBrowse(scoped, in: folders, isCancelled: isCancelled) {
                    return isCancelled() ? nil : Page(results: [], directory: .unavailable)
                }
            }
            effectiveWithin = FileSearchFolder(path: scoped)
        } else {
            effectiveWithin = within
        }
        let scopedNetwork = effectiveWithin.flatMap { networkSnapshot(for: $0.path) }
        if let within = effectiveWithin, scopedNetwork == nil, !within.rootIsAvailable {
            return Page(results: [], directory: .unavailable)
        }
        let since = options.modified.since(Date())
        let words = query.branches.map(FolderSearchWords.init)
        let emptyQuery = query.terms.isEmpty && query.filters.isEmpty && query.directoryInput == nil
            && !options.hasFilters && !options.recursive
        var input = query.directoryInput
        if let within = effectiveWithin, query.scopedDirectory == nil, emptyQuery || query.absolutePath.map({
            $0 == within.path || (scopedNetwork == nil && $0.caseInsensitiveCompare(within.path) == .orderedSame
                && within.canonicalSpelling(of: $0) == within.path)
        }) == true {
            input = .init(folder: within.path, listsChildren: true)
        }
        let boostedFolders: [String: Double] = {
            guard !boosts.isEmpty else { return [:] }
            var result: [String: Double] = [:]
            for (path, boost) in boosts where boost > 0 {
                // 用和 child 完全一致的路径拼写，不能因折叠重复斜杠而低估该目录最高加分。
                guard let slash = path.utf8.lastIndex(of: 0x2F) else { continue }
                let dir = slash == path.utf8.startIndex ? "/" : String(decoding: path.utf8[..<slash], as: UTF8.self)
                if boost > (result[dir] ?? 0) { result[dir] = boost }
            }
            return result
        }()
        if let input {
            let directory = scopedNetwork == nil ? (within?.canonicalSpelling(of: input.folder) ?? input.folder) : input.folder
            let entries: FolderEntries?
            let snapshot = networkSnapshot(for: directory)
            if let snapshot {
                if let within, !within.includes(directory) { return Page(results: [], directory: .outsideFolder) }
                entries = snapshot.folders[directory]
            } else if let within {
                guard within.includes(directory) else { return Page(results: [], directory: .outsideFolder) }
                guard within.canBrowse(directory, in: folders, isCancelled: isCancelled) else { return Page(results: [], directory: .unavailable) }
                entries = within.entries(in: directory, snapshot: folders, isCancelled: isCancelled)
            } else {
                entries = folders[directory] ?? FileSearchDirectory.read(directory, isCancelled: isCancelled)?.entries
            }
            if let entries {
                var best = BestFileResults(limit: limit, byName: input.listsChildren || query.terms.isEmpty, order: options.order)
                if input.listsChildren {
                    for (offset, index) in entries.indices.enumerated() {
                        if offset.isMultiple(of: 512), isCancelled() { return nil }
                        let name = entries.name(at: index)
                        let hit = FileSearchResult(path: Self.child(name, in: directory),
                                                   name: entries.displayName(at: index) ?? name,
                                                   isDirectory: entries.isDirectory(at: index),
                                                   score: entries.isDirectory(at: index) ? 1 : 0,
                                                   canSearchInside: entries.isTraversable(at: index))
                        if let hit = accepted(hit, since: since) { best.add(hit) }
                    }
                } else {
                    match(entries, in: directory, words: words, using: &best, direct: true, since: since,
                          folderMaxBoost: boostedFolders[directory] ?? 0, isCancelled: isCancelled)
                }
                guard !isCancelled() else { return nil }
                guard let rows = finish(&best, preferPath: snapshot == nil && within == nil && !input.listsChildren,
                                        since: since, isCancelled: isCancelled) else { return nil }
                return Page(results: rows, directory: .listing)
            }
            if snapshot != nil { return Page(results: [], directory: .unavailable) }
            if within != nil { return Page(results: [], directory: .unavailable) }
            var isDirectory: ObjCBool = false
            if input.listsChildren || (FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory) && isDirectory.boolValue) {
                var hits: [FileSearchResult] = []
                if !input.listsChildren, let path = query.absolutePath,
                   let hit = FileIndex.existingFile(path, among: &hits).flatMap({ accepted($0, since: since) }) {
                    return Page(results: [hit], directory: .unavailable)
                }
                return Page(results: [], directory: .unavailable)
            }
            // 复制的路径若包含已改名的上级，继续按原来的方式找同名文件。
            if beginFallback?() == false { return Page(results: []) }
        }
        var best = BestFileResults(limit: limit, byName: query.matchesByName, order: options.order)
        if let within = effectiveWithin {
            var pending = [within.path]
            var partial = false
            while let folder = pending.popLast() {
                guard !isCancelled() else { return nil }
                // 主动进入或直接指定排除目录本身时允许浏览；若仅从其上级递归搜索，则跳过排除的子目录。
                if folder != within.path && isExcluded(folder) { continue }
                let entries = scopedNetwork == nil
                    ? within.entries(in: folder, snapshot: folders, isCancelled: isCancelled)
                    : scopedNetwork?.folders[folder]
                guard let entries else {
                    if isCancelled() { return nil }
                    if folder == within.path { return Page(results: [], directory: .unavailable) }
                    partial = true
                    continue
                }
                match(entries, in: folder, words: words, using: &best, direct: false, since: since,
                      folderMaxBoost: boostedFolders[folder] ?? 0, isCancelled: isCancelled)
                guard !isCancelled() else { return nil }
                for i in entries.indices where entries.isTraversable(at: i) {
                    pending.append(Self.child(entries.name(at: i), in: folder))
                }
            }
            guard let rows = finish(&best, preferPath: false, since: since, isCancelled: isCancelled) else { return nil }
            return Page(results: rows, directory: partial ? .partial : nil)
        }
        let key = cache.flatMap { _ in FileNameCache.Key(self) }
        let prior = key.flatMap { cache?.lookup($0, limit: visibleLimit ?? limit, in: folders) }
        let displayCache = options.showsMetadata && key != nil ? cache?.attributes : nil
        displayCache?.prepare(for: folders.version)
        if var rows = prior?.rows {
            if let displayCache, !populateDisplay(&rows, cache: displayCache, isCancelled: isCancelled) { return nil }
            return Page(results: rows)
        }
        // 连续翻页时按倍数扩展已排好序的候选，首屏不增加工作量。只给请求的行读取展示属性。
        let rankedLimit = key != nil && visibleLimit != nil && limit > 181 ? min(2048, limit * 2) : limit
        if rankedLimit > limit { best = BestFileResults(limit: rankedLimit, byName: query.matchesByName, order: options.order) }
        let attributes = network.isEmpty && (options.needsMetadata || query.needsMetadata)
            ? cache.map { AttributeSource(cache: $0.attributes, mounts: SearchVolume.mounted().sorted { $0.path.count > $1.path.count }) } : nil
        attributes?.cache.prepare(for: folders.version)
        let allowed = prior?.directories
        // 缩小到少数目录后，直接按键取候选，避免在几十万个目录中逐个检查 Set。
        let subset = allowed.flatMap { $0.count * 4 < folders.folderCount ? Array($0) : nil }
        let collect = key?.prefix != nil
        // 短词可能命中数十万个目录。超过目录缓存上限时按条目记位，不存路径。
        // 只对无过滤的普通单词启用。主名和显示名各占一位，限制候选表的最大规模。
        let useBits = collect && allowed == nil && folders.folderCount > Self.directoryLimit && folders.fileCount <= 16_777_216
            && options.order == .relevance && !options.hasFilters
        let previous = useBits ? key.flatMap { cache?.candidateBits(for: $0, in: folders) } : nil
        let next = Locked(FileNameCache.CandidateBits())
        let sources = [folders] + network.map(\.folders)
        let totalFiles = sources.reduce(0) { $0 + $1.fileCount }
        // M 系列芯片同时有大核与能效核；单分区粒度动态领取避免慢核在末尾持有大块拖尾，8 路并行兼顾低 CPU 与高吞吐。
        let workers = totalFiles >= 16_384
            ? min(8, ProcessInfo.processInfo.activeProcessorCount) : 1
        let activeScope = query.scopedDirectory ?? within?.path
        let excludedParents: Set<String> = {
            guard !excludedFolders.isEmpty else { return [] }
            var parents = Set<String>()
            for path in excludedFolders where activeScope.map({ SearchVolume.contains($0, under: path) }) != true {
                guard let slash = path.utf8.lastIndex(of: 0x2F) else { continue }
                let dir = slash == path.utf8.startIndex ? "/" : String(decoding: path.utf8[..<slash], as: UTF8.self)
                parents.insert(dir)
            }
            return parents
        }()
        // 本地快照且无需扫描期元数据筛选/排序时，使用 24 字节 POD RawHit 堆零分配收集前 rankedLimit 项。
        let useRawHeap = network.isEmpty && attributes == nil && !options.needsMetadata && !query.needsMetadata && subset == nil
        let partitionCursors = sources.map { _ in Locked(0) }
        let partials = Locked([[FileSearchResult]]())
        let directoryHits = Locked<Set<String>?>(collect ? [] : nil)
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            let workerQuery = workers > 1 ? query.workerCopy(preparePinyin: true) : query
            let matcher = Self(query: workerQuery, limit: limit, boosts: boosts,
                               preferredFolder: preferredFolder, within: within, options: options, network: network,
                               excludedFolders: excludedFolders)
            let workerWords = workers > 1 ? workerQuery.branches.map(FolderSearchWords.init) : words
            // 每个工作线程只访问同一目录一次。先顺序记录，命中太多而放弃目录缓存时不必逐条散列路径。
            var matches: [String] = []

            if useRawHeap {
                var rawBest = BestRawHits(
                    limit: rankedLimit,
                    byName: query.matchesByName,
                    order: options.order,
                    needsItemDedup: !query.alternatives.isEmpty || query.nameTerms != nil,
                    folders: folders
                )
                let split = workers > 1 && !folders.largeFolders.isEmpty
                if split {
                    for folder in folders.largeFolders {
                        if isCancelled() { return }
                        guard allowed?.contains(folder) != false, !matcher.isExcluded(folder) else { continue }
                        let part = folder.hashValue & (folders.partitions.count - 1)
                        let partition = folders.partitions[part]
                        guard let folderIdx = partition.paths.firstIndex(of: folder) else { continue }
                        let entries = partition.entries[folderIdx]
                        let count = entries.items.count
                        let range = (worker * count / workers)..<((worker + 1) * count / workers)
                        let matched = matcher.matchRaw(
                            entries, in: folder, part: UInt16(part), folderIndex: UInt32(folderIdx),
                            words: workerWords, using: &rawBest,
                            folderMaxBoost: boostedFolders.isEmpty ? 0 : (boostedFolders[folder] ?? 0),
                            checkChildExclusions: excludedParents.contains(folder),
                            itemRange: range, isCancelled: isCancelled
                        )
                        if collect, matched, matches.count <= Self.directoryLimit { matches.append(folder) }
                    }
                }
                let cursor = partitionCursors[0]
                folders.partitions.withUnsafeBufferPointer { partsBuf in
                    if useBits {
                        let term = matcher.query.terms[0]
                        let asksForDotName = term.bytes.first == 0x2E
                        while !isCancelled() {
                            let part = cursor.update { current in
                                defer { current += 1 }
                                return current
                            }
                            guard part < partsBuf.count else { break }
                            let scan = PrefixScan(previous: previous?[part])
                            var position = 0
                            let folderCount = partsBuf[part].count
                            partsBuf[part].entries.withUnsafeBufferPointer { entriesBuf in
                                partsBuf[part].paths.withUnsafeBufferPointer { pathsBuf in
                                    for folderIdx in 0..<folderCount {
                                        if folderIdx.isMultiple(of: 64), isCancelled() { return }
                                        let itemCount = entriesBuf[folderIdx].items.count
                                        if entriesBuf[folderIdx].count >= IndexedFolders.sliceThreshold {
                                            if !split {
                                                let folder = pathsBuf[folderIdx]
                                                if !matcher.isExcluded(folder) {
                                                    let matched = matcher.matchRaw(
                                                        entriesBuf[folderIdx], in: folder, part: UInt16(part), folderIndex: UInt32(folderIdx),
                                                        words: workerWords, using: &rawBest,
                                                        folderMaxBoost: boostedFolders.isEmpty ? 0 : (boostedFolders[folder] ?? 0),
                                                        checkChildExclusions: !excludedParents.isEmpty && excludedParents.contains(folder),
                                                        itemRange: nil, isCancelled: isCancelled
                                                    )
                                                    if matched, matches.count <= Self.directoryLimit { matches.append(folder) }
                                                }
                                            }
                                            continue
                                        }
                                        let start = position
                                        position += itemCount
                                        guard entriesBuf[folderIdx].mightMatch(term) else { continue }
                                        let folder = pathsBuf[folderIdx]
                                        if matcher.isExcluded(folder) { continue }
                                        scan.offset = start
                                        let matched = matcher.matchPrefixRaw(
                                            entriesBuf[folderIdx], in: folder, part: UInt16(part), folderIndex: UInt32(folderIdx),
                                            scan: scan, using: &rawBest,
                                            folderMaxBoost: boostedFolders.isEmpty ? 0 : (boostedFolders[folder] ?? 0),
                                            checkChildExclusions: !excludedParents.isEmpty && excludedParents.contains(folder),
                                            asksForDotName: asksForDotName,
                                            isCancelled: isCancelled
                                        )
                                        if matched, matches.count <= Self.directoryLimit { matches.append(folder) }
                                    }
                                }
                            }
                            next.update { $0[part] = scan.bits }
                        }
                    } else {
                        let hasExcluded = !excludedFolders.isEmpty
                        let hasExcludedParents = !excludedParents.isEmpty
                        let hasBoosts = !boostedFolders.isEmpty
                        let singleBranch = query.alternatives.isEmpty
                        let canPruneSingleBranch = singleBranch && query.nameTerms == nil
                        let primaryWords = workerWords[0]
                        let noFolderWords = canPruneSingleBranch && primaryWords.isEmpty
                        let matcherTerms = matcher.query.terms
                        let matcherFilters = matcher.query.filters
                        while !isCancelled() {
                            let part = cursor.update { current in
                                defer { current += 1 }
                                return current
                            }
                            guard part < partsBuf.count else { break }
                            let folderCount = partsBuf[part].count
                            partsBuf[part].entries.withUnsafeBufferPointer { entriesBuf in
                                partsBuf[part].paths.withUnsafeBufferPointer { pathsBuf in
                                    for folderIdx in 0..<folderCount {
                                        if folderIdx.isMultiple(of: 64), isCancelled() { return }
                                        if split && entriesBuf[folderIdx].count >= IndexedFolders.sliceThreshold { continue }
                                        var skipFolderWords = false
                                        if singleBranch {
                                            if !entriesBuf[folderIdx].mightMatch(filters: matcherFilters) { continue }
                                            if canPruneSingleBranch && !matcherTerms.isEmpty {
                                                skipFolderWords = noFolderWords || primaryWords.cannotMatchFolder(entriesBuf[folderIdx].pathTraits)
                                                if skipFolderWords {
                                                    var allPossible = true
                                                    for term in matcherTerms where !entriesBuf[folderIdx].mightMatch(term) {
                                                        allPossible = false
                                                        break
                                                    }
                                                    if !allPossible { continue }
                                                }
                                            }
                                        }
                                        let folder = pathsBuf[folderIdx]
                                        if let allowed, !allowed.contains(folder) { continue }
                                        if hasExcluded && matcher.isExcluded(folder) { continue }
                                        let matched = matcher.matchRaw(
                                            entriesBuf[folderIdx], in: folder, part: UInt16(part), folderIndex: UInt32(folderIdx),
                                            words: workerWords, using: &rawBest,
                                            folderMaxBoost: hasBoosts ? (boostedFolders[folder] ?? 0) : 0,
                                            checkChildExclusions: hasExcludedParents && excludedParents.contains(folder),
                                            skipFolderWords: skipFolderWords,
                                            itemRange: nil, isCancelled: isCancelled
                                        )
                                        if collect, matched, matches.count <= Self.directoryLimit { matches.append(folder) }
                                    }
                                }
                            }
                        }
                    }
                }
                let rows = rawBest.materializeSorted()
                partials.update { $0.append(rows) }
                if collect {
                    directoryHits.update { all in
                        guard matches.count <= Self.directoryLimit else { all = nil; return }
                        all?.formUnion(matches)
                        if let count = all?.count, count > Self.directoryLimit { all = nil }
                    }
                }
                return
            }

            // 通用路径：含网络快照、元数据过滤/排序，或前缀缩小后的少数目录集合。
            var local = BestFileResults(limit: rankedLimit, byName: query.matchesByName, order: options.order)
            func visit(_ folder: String, _ entries: FolderEntries) {
                if matcher.isExcluded(folder) { return }
                let matched = matcher.match(entries, in: folder, words: workerWords, using: &local, direct: false, since: since,
                                            folderMaxBoost: boostedFolders.isEmpty ? 0 : (boostedFolders[folder] ?? 0),
                                            attributes: attributes, isCancelled: isCancelled)
                if collect, matched, matches.count <= Self.directoryLimit { matches.append(folder) }
            }
            for (sourceIndex, source) in sources.enumerated() {
                // 一个超大目录也能占用多核。属性查询按目录复用缓存，保持单个写入者。
                let split = workers > 1 && attributes == nil && !source.largeFolders.isEmpty
                if split {
                    for folder in source.largeFolders {
                        if isCancelled() { return }
                        guard allowed?.contains(folder) != false, !matcher.isExcluded(folder),
                              let entries = source[folder] else { continue }
                        let count = entries.items.count
                        let range = (worker * count / workers)..<((worker + 1) * count / workers)
                        let matched = matcher.match(entries, in: folder, words: workerWords, using: &local, direct: false, since: since,
                                                    folderMaxBoost: boostedFolders.isEmpty ? 0 : (boostedFolders[folder] ?? 0),
                                                    itemRange: range, isCancelled: isCancelled)
                        if collect, matched, matches.count <= Self.directoryLimit { matches.append(folder) }
                    }
                }
                if let subset {
                    for (offset, i) in stride(from: worker, to: subset.count, by: workers).enumerated() {
                        if offset.isMultiple(of: 64), isCancelled() { return }
                        let path = subset[i]
                        guard let entries = source[path], !split || entries.count < IndexedFolders.sliceThreshold else { continue }
                        visit(path, entries)
                    }
                    continue
                }
                let cursor = partitionCursors[sourceIndex]
                while !isCancelled() {
                    let part = cursor.update { current in
                        defer { current += 1 }
                        return current
                    }
                    guard part < source.partitions.count else { break }
                    let partition = source.partitions[part]
                    let partPaths = partition.paths
                    let partEntries = partition.entries
                    for folderIdx in 0..<partEntries.count {
                        if folderIdx.isMultiple(of: 64), isCancelled() { return }
                        let entries = partEntries[folderIdx]
                        if split && entries.count >= IndexedFolders.sliceThreshold { continue }
                        let folder = partPaths[folderIdx]
                        if let allowed, !allowed.contains(folder) { continue }
                        visit(folder, entries)
                    }
                }
            }
            let rows = local.sorted()
            partials.update { $0.append(rows) }
            if collect {
                directoryHits.update { all in
                    guard matches.count <= Self.directoryLimit else { all = nil; return }
                    // 超大目录可能跨线程命中。合并后再判断唯一目录数，不能按切片重复计数。
                    all?.formUnion(matches)
                    if let count = all?.count, count > Self.directoryLimit { all = nil }
                }
            }
        }
        guard !isCancelled() else { return nil }
        best.mergeSorted(partials.get())
        guard let rows = finish(&best, preferPath: true, since: since, displayCache: displayCache,
                                isCancelled: isCancelled) else { return nil }
        let page = Page(results: rows)
        if let key {
            let hits = directoryHits.get()
            cache?.save(.init(key: key, limit: rankedLimit, rows: page.results, directories: hits),
                        bits: useBits && hits == nil ? next.get() : nil)
        }
        return page.results.count > limit ? Page(results: Array(page.results.prefix(limit))) : page
    }

    /// 每个分区只由一个工作线程扫描。offset 按完整的 items 推进，包含未命中和排除的目录。
    private final class PrefixScan {
        let previous: [UInt64]?
        var bits: [UInt64] = []
        var offset = 0

        init(previous: [UInt64]?) { self.previous = previous }

        func record(_ i: Int) {
            let position = offset + i
            let word = position >> 6
            while bits.count <= word { bits.append(0) }
            bits[word] |= 1 &<< position
        }
    }

    private struct AttributeSource {
        let cache: FileAttributeCache
        let mounts: [SearchVolume]

        func canBatch(_ folder: String) -> Bool {
            guard let mount = mounts.first(where: { $0.contains(folder) }) else { return false }
            return mount.isLocal && mount.isAPFS
        }
    }

    // MARK: - 零分配 RawHit 快速扫描路径

    private func matchPrefixRaw(
        _ entries: FolderEntries, in folder: String, part: UInt16, folderIndex: UInt32,
        scan: PrefixScan, using rawBest: inout BestRawHits, folderMaxBoost: Double,
        checkChildExclusions: Bool, asksForDotName: Bool, isCancelled: () -> Bool
    ) -> Bool {
        let term = query.terms[0]
        var matched = false
        let traits = entries.pathTraits
        let isPreferredFolder = folder == preferredFolder
        let insideDotFolder = traits.insideDotFolder
        let hasKinds = !options.kinds.isEmpty
        entries.bytes.withUnsafeBufferPointer { buffer in
            entries.forEachPrefixMatch(term, depth: traits.depth, previous: scan.previous, offset: scan.offset,
                                       isCancelled: isCancelled) { i, score in
                matched = true
                scan.record(i)
                addRawHit(
                    i, score: score, query: query, entries: entries, buffer: buffer,
                    folder: folder, part: part, folderIndex: folderIndex, rawBest: &rawBest,
                    folderMaxBoost: folderMaxBoost, isPreferredFolder: isPreferredFolder,
                    checkChildExclusions: checkChildExclusions, asksForDotName: asksForDotName,
                    insideDotFolder: insideDotFolder, hasKinds: hasKinds
                )
            }
        }
        return matched
    }

    @discardableResult
    private func matchRaw(
        _ entries: FolderEntries, in folder: String, part: UInt16, folderIndex: UInt32,
        words: [FolderSearchWords], using rawBest: inout BestRawHits, folderMaxBoost: Double,
        checkChildExclusions: Bool, skipFolderWords: Bool = false, itemRange: Range<Int>?, isCancelled: () -> Bool
    ) -> Bool {
        if query.alternatives.isEmpty {
            return matchOneRaw(
                query, entries, in: folder, part: part, folderIndex: folderIndex, words: words[0],
                using: &rawBest, folderMaxBoost: folderMaxBoost, checkChildExclusions: checkChildExclusions,
                skipFolderWords: skipFolderWords, itemRange: itemRange, isCancelled: isCancelled
            )
        }
        var found = false
        for i in query.alternatives.indices {
            if i > 0 && i.isMultiple(of: 4) && isCancelled() { return false }
            if matchOneRaw(
                query.alternatives[i], entries, in: folder, part: part, folderIndex: folderIndex, words: words[i],
                using: &rawBest, folderMaxBoost: folderMaxBoost, checkChildExclusions: checkChildExclusions,
                skipFolderWords: false, itemRange: itemRange, isCancelled: isCancelled
            ) { found = true }
        }
        return found
    }

    private func matchOneRaw(
        _ query: FileMatcher.Query, _ entries: FolderEntries, in folder: String, part: UInt16, folderIndex: UInt32,
        words: FolderSearchWords, using rawBest: inout BestRawHits, folderMaxBoost: Double,
        checkChildExclusions: Bool, skipFolderWords: Bool = false, itemRange: Range<Int>?, isCancelled: () -> Bool
    ) -> Bool {
        if !entries.mightMatch(filters: query.filters) { return false }
        if (skipFolderWords || words.isEmpty), query.nameTerms == nil, !query.terms.isEmpty, !query.terms.allSatisfy(entries.mightMatch) { return false }
        // 目录排序只和当前截止目录比较一次。跳过的目录仍放进前缀缓存的候选超集。
        if options.order.ordersByFolder && !rawBest.couldAcceptFolder(folder) { return true }
        let traits = entries.pathTraits.depth == 0 ? FolderSearchTraits(folder) : entries.pathTraits
        let folderTerms = skipFolderWords ? [] : words.matches(folder, traits: traits)
        if !skipFolderWords && !words.isEmpty && query.nameTerms == nil {
            for (i, term) in query.terms.enumerated() where folderTerms.isEmpty || !folderTerms[i] {
                if !entries.mightMatch(term) { return false }
            }
        }
        var matched = false
        let depth = traits.depth
        var folderBonus: Double? = query.folders.isEmpty ? 0 : nil
        let insideDotFolder = traits.insideDotFolder
        let isPreferredFolder = folder == preferredFolder
        let hasKinds = !options.kinds.isEmpty
        entries.bytes.withUnsafeBufferPointer { buffer in
            entries.forEachMatch(query.terms, depth: depth, folderTerms: folderTerms, filters: query.filters,
                                 allowEmpty: options.hasFilters || options.recursive,
                                 itemRange: itemRange, cancelCheckInterval: 512, isCancelled: isCancelled) { index, score in
                matched = true
                if folderBonus == nil { folderBonus = query.folderBonus(folder) }
                addRawHit(
                    index, score: score + (folderBonus ?? 0), query: query, entries: entries, buffer: buffer,
                    folder: folder, part: part, folderIndex: folderIndex, rawBest: &rawBest,
                    folderMaxBoost: folderMaxBoost, isPreferredFolder: isPreferredFolder,
                    checkChildExclusions: checkChildExclusions, asksForDotName: words.asksForDotName,
                    insideDotFolder: insideDotFolder, hasKinds: hasKinds
                )
            }
            if let alternate = query.nameTerms {
                entries.forEachMatch(alternate, depth: depth, itemRange: itemRange, cancelCheckInterval: 512, isCancelled: isCancelled) { index, score in
                    matched = true
                    addRawHit(
                        index, score: score, query: query, entries: entries, buffer: buffer,
                        folder: folder, part: part, folderIndex: folderIndex, rawBest: &rawBest,
                        folderMaxBoost: folderMaxBoost, isPreferredFolder: isPreferredFolder,
                        checkChildExclusions: checkChildExclusions, asksForDotName: words.asksForDotName,
                        insideDotFolder: insideDotFolder, hasKinds: hasKinds
                    )
                }
            }
        }
        return matched
    }

    @inline(__always)
    private func addRawHit(
        _ i: Int, score: Double, query: FileMatcher.Query, entries: FolderEntries, buffer: UnsafeBufferPointer<UInt8>,
        folder: String, part: UInt16, folderIndex: UInt32, rawBest: inout BestRawHits,
        folderMaxBoost: Double, isPreferredFolder: Bool, checkChildExclusions: Bool,
        asksForDotName: Bool, insideDotFolder: Bool, hasKinds: Bool
    ) {
        let exact = query.isPlainName && entries.hasFullName(query.fullName, at: i, in: buffer)
        let maxScore = score + folderMaxBoost
        if !exact && !rawBest.couldAcceptPartial(maxScore: maxScore, in: folder) { return }

        let item = entries.items[i]
        let nameSlice = UnsafeBufferPointer(rebasing: buffer[Int(item.nameStart)..<Int(item.nameStart) + Int(item.nameLength)])
        if hasKinds && !options.acceptsKindUTF8(nameSlice, extLength: Int(item.extLength), isDirectory: item.isDirectory) { return }

        let displaySlice: UnsafeBufferPointer<UInt8>
        if item.hasDisplayName {
            let d = entries.items[i + 1]
            displaySlice = UnsafeBufferPointer(rebasing: buffer[Int(d.nameStart)..<Int(d.nameStart) + Int(d.nameLength)])
        } else {
            displaySlice = nameSlice
        }
        let rank: UInt8 = exact ? (isPreferredFolder ? 2 : 1) : 0
        if !rawBest.couldAcceptName(displaySlice, maxScore: maxScore, rank: rank) { return }

        var boost = 0.0
        if checkChildExclusions || folderMaxBoost > 0 {
            let name = String(decoding: nameSlice, as: UTF8.self)
            let path = Self.child(name, in: folder)
            if checkChildExclusions && isExcluded(path) { return }
            if folderMaxBoost > 0 { boost = boosts[path] ?? 0 }
        }
        let startsWithDot = item.nameLength > 0 && buffer[Int(item.nameStart)] == 0x2E
        let penalty = !asksForDotName && (insideDotFolder || startsWithDot) ? 8.0 : 0.0
        let finalScore = score - penalty + boost
        let hit = RawHit(
            score: finalScore,
            part: part,
            nameRank: rank,
            flags: (item.isDirectory ? 1 : 0) | (item.isTraversable ? 2 : 0),
            folderIndex: folderIndex,
            itemIndex: UInt32(i)
        )
        rawBest.add(hit, displaySlice: displaySlice)
    }

    // MARK: - 通用匹配路径（目录浏览 / 范围搜索 / 元数据筛选 / 网络卷）

    @discardableResult
    private func match(_ entries: FolderEntries, in folder: String, words: [FolderSearchWords], using best: inout BestFileResults, direct: Bool,
                       since: Double?, folderMaxBoost: Double, itemRange: Range<Int>? = nil,
                       attributes: AttributeSource? = nil, isCancelled: () -> Bool) -> Bool {
        // 目录只遍历一次。各分支独立筛选，沿用同一个排名与路径去重器。
        if query.alternatives.isEmpty {
            return matchOne(query, entries, in: folder, words: words[0], using: &best, direct: direct, since: since,
                            folderMaxBoost: folderMaxBoost, itemRange: itemRange, attributes: attributes, isCancelled: isCancelled)
        }
        var found = false
        for i in query.alternatives.indices {
            if i > 0 && i.isMultiple(of: 4) && isCancelled() { return false }
            if matchOne(query.alternatives[i], entries, in: folder, words: words[i], using: &best, direct: direct, since: since,
                        folderMaxBoost: folderMaxBoost, itemRange: itemRange, attributes: attributes, isCancelled: isCancelled) { found = true }
        }
        return found
    }

    private func rankedHit(_ i: Int, score: Double, query: FileMatcher.Query, entries: FolderEntries, folder: String,
                           best: BestFileResults, direct: Bool, folderMaxBoost: Double, activeScopePath: String?,
                           asksForDotName: Bool, insideDotFolder: Bool) -> FileSearchResult? {
        let exact = (query.isPlainName || direct) && entries.hasFullName(query.fullName, at: i)
        if !exact && !best.couldAcceptPartial(maxScore: score + folderMaxBoost, in: folder) { return nil }
        let name = entries.name(at: i)
        let display = entries.displayName(at: i) ?? name
        if !best.couldAcceptName(display, maxScore: score + folderMaxBoost) { return nil }
        let path = Self.child(name, in: folder)
        // 全局搜索或在其上级目录递归搜索时，跳过排除目录本身及其下级；直接进入或定位该目录时仍可访问。
        if !direct && isExcluded(path) && (activeScopePath == nil || path != activeScopePath) { return nil }
        let penalty = !asksForDotName && (insideDotFolder || name.hasPrefix(".")) ? 8.0 : 0
        let boost = folderMaxBoost == 0 ? 0 : (boosts[path] ?? 0)
        var hit = FileSearchResult(path: path, name: display, isDirectory: entries.isDirectory(at: i),
                                   score: score - penalty + boost, canSearchInside: entries.isTraversable(at: i))
        if exact { hit.nameRank = folder == preferredFolder ? .exactInFinder : .exact }
        if options.order.ordersByFolder { hit.sortFolder = folder }
        return hit
    }

    private func matchOne(_ query: FileMatcher.Query, _ entries: FolderEntries, in folder: String, words: FolderSearchWords,
                          using best: inout BestFileResults, direct: Bool, since: Double?, folderMaxBoost: Double,
                          itemRange: Range<Int>?, attributes: AttributeSource?, isCancelled: () -> Bool) -> Bool {
        var matched = false
        if !entries.mightMatch(filters: query.filters) { return false }
        if words.isEmpty, query.nameTerms == nil, !query.terms.isEmpty, !query.terms.allSatisfy(entries.mightMatch) { return false }
        // 目录排序只和当前截止目录比较一次。跳过的目录仍放进前缀缓存的候选超集。
        if options.order.ordersByFolder && !best.couldAcceptFolder(folder) { return true }
        if attributes != nil && isCancelled() { return false }
        var saved = attributes?.cache.attributes(in: folder) ?? [:]
        let previousCount = saved.count
        var uncached = 0, cancelledDuringRead = false
        // 搜索范围以上的祖先目录不参与混合词匹配或相对路径加分。
        let activeScopePath = query.scopedDirectory ?? within?.path
        let folderWords: String
        if let scope = activeScopePath, !words.isEmpty || !query.folders.isEmpty {
            folderWords = (scope as NSString).lastPathComponent + folder.dropFirst(scope.count)
        } else { folderWords = folder }
        let traits = entries.pathTraits.depth == 0 ? FolderSearchTraits(folder) : entries.pathTraits
        let folderTerms = words.matches(folderWords, traits: traits)
        if !words.isEmpty && query.nameTerms == nil {
            for (i, term) in query.terms.enumerated() where folderTerms.isEmpty || !folderTerms[i] {
                if !entries.mightMatch(term) { return false }
            }
        }
        let depth = traits.depth
        var folderBonus: Double? = direct || query.folders.isEmpty ? 0 : nil
        let insideDotFolder = traits.insideDotFolder
        let needsMetadata = options.needsMetadata || query.filters.needsMetadata
        let acceptsAll = !needsMetadata && options.kinds.isEmpty
        let cancelStep = needsMetadata ? 32 : 512

        func add(_ i: Int, score: Double) {
            matched = true
            guard let hit = rankedHit(i, score: score, query: query, entries: entries, folder: folder, best: best,
                                      direct: direct, folderMaxBoost: folderMaxBoost, activeScopePath: activeScopePath,
                                      asksForDotName: words.asksForDotName, insideDotFolder: insideDotFolder) else { return }
            let path = hit.path
            if acceptsAll { best.add(hit); return }
            let candidate = accepted(hit, filters: query.filters, since: since) {
                guard let attributes else { return metadata(for: path) }
                if cancelledDuringRead { return nil }
                if let cached = saved[i] { return cached }
                uncached += 1
                // 首批命中足够密集才做批量读取。只搜少量名字和超大目录不额外扫盘。
                if uncached == 8, (24...4096).contains(entries.count), i < min(entries.count / 2, 64),
                   attributes.canBatch(folder) {
                    LocalDirectoryReader.fillMetadata(in: folder, entries: entries, values: &saved, isCancelled: isCancelled)
                    if isCancelled() { cancelledDuringRead = true; return nil }
                    if let cached = saved[i] { return cached }
                }
                let value = FileSearchMetadata.read(path)
                if saved.count < FileAttributeCache.capacity { saved[i] = value }
                return value
            }
            if let candidate { best.add(candidate) }
        }
        entries.forEachMatch(query.terms, depth: depth, folderTerms: folderTerms, filters: query.filters,
                             allowEmpty: options.hasFilters || options.recursive,
                             itemRange: itemRange, cancelCheckInterval: cancelStep, isCancelled: isCancelled) { index, score in
            if folderBonus == nil { folderBonus = query.folderBonus(folderWords) }
            add(index, score: score + (folderBonus ?? 0))
        }
        // 访达用 / 显示名字里的 : 。相对路径两种写法都搜，合并时同一路径留较高分。
        if let alternate = query.nameTerms {
            entries.forEachMatch(alternate, depth: depth, itemRange: itemRange, cancelCheckInterval: cancelStep, isCancelled: isCancelled) { add($0, score: $1) }
        }
        if !cancelledDuringRead, saved.count > previousCount { attributes?.cache.store(saved, in: folder) }
        return matched
    }

    private func accepted(_ result: FileSearchResult, since: Double?) -> FileSearchResult? {
        accepted(result, filters: query.filters, since: since) { metadata(for: result.path) }
    }

    private func accepted(_ result: FileSearchResult, filters: FileSearchFilters, since: Double?, read: () -> FileSearchMetadata?) -> FileSearchResult? {
        guard options.acceptsKind(result.path, isFolder: result.isDirectory && !result.path.hasSuffix(".app")) else { return nil }
        if !options.needsMetadata && !filters.needsMetadata { return result }
        var result = result
        result.metadata = read()
        guard options.accepts(result.metadata, since: since), filters.accepts(result.metadata) else { return nil }
        return result
    }

    /// 只给本页实际会显示的行读属性。连续打字或翻页时按路径复用两秒内的元数据缓存，
    /// 即使行位变化也不重复 lstat；每 4 行检查一次取消，快速输入不被慢盘拖住。
    private func populateDisplay(_ rows: inout [FileSearchResult], cache: FileAttributeCache, isCancelled: () -> Bool) -> Bool {
        let previous = visibleLimit == nil ? [] : cache.displayedPage()
        let cachedByPath = cache.snapshotDisplayMetadata()
        var newlyRead: [(String, FileSearchMetadata?)] = []
        let count = max(0, min(rows.count, visibleLimit ?? limit))
        for i in 0..<count {
            if i.isMultiple(of: 4), isCancelled() { return false }
            let path = rows[i].path
            if previous.indices.contains(i), previous[i].path == path, let value = previous[i].metadata {
                rows[i].metadata = value
            } else if let cached = cachedByPath[path] {
                rows[i].metadata = cached
            } else {
                let value = metadata(for: path)
                rows[i].metadata = value
                newlyRead.append((path, value))
            }
        }
        guard !isCancelled() else { return false }
        if !newlyRead.isEmpty { cache.storeDisplayMetadata(newlyRead) }
        cache.rememberPage(rows.prefix(count))
        return true
    }

    private func finish(_ best: inout BestFileResults, preferPath: Bool, since: Double?, displayCache: FileAttributeCache? = nil,
                        isCancelled: () -> Bool) -> [FileSearchResult]? {
        guard !isCancelled() else { return nil }
        var rows = best.sorted()
        if options.order.ordersByFolder { for i in rows.indices { rows[i].sortFolder = nil } }
        if preferPath, let path = query.absolutePath {
            var matches = rows
            if let hit = FileIndex.existingFile(path, among: &matches).flatMap({ accepted($0, since: since) }) {
                matches.insert(hit, at: 0)
                if options.order != .relevance { matches.sort(by: options.order.precedes) }
                rows = Array(matches.prefix(limit))
            }
        }
        if let displayCache {
            guard populateDisplay(&rows, cache: displayCache, isCancelled: isCancelled) else { return nil }
        } else if options.showsMetadata && !options.needsMetadata {
            for index in rows.indices.prefix(visibleLimit ?? limit) {
                if index.isMultiple(of: 4), isCancelled() { return nil }
                if rows[index].metadata == nil { rows[index].metadata = metadata(for: rows[index].path) }
            }
        }
        return isCancelled() ? nil : rows
    }

    private func networkSnapshot(for path: String) -> NetworkSearchSnapshot? {
        network.filter { SearchVolume.contains(path, under: $0.root) }.max { $0.root.count < $1.root.count }
    }

    private func metadata(for path: String) -> FileSearchMetadata? {
        if let snapshot = networkSnapshot(for: path) { return snapshot.metadata[path] }
        return FileSearchMetadata.read(path)
    }

    fileprivate static func child(_ name: String, in folder: String) -> String {
        folder == "/" ? "/" + name : folder + "/" + name
    }
}

/// 24 字节无引用计数候选记录：全索引并行扫描期间零 String / FileSearchResult 分配，仅在最终前 limit 项落地。
private struct RawHit {
    var score: Double
    var part: UInt16
    var nameRank: UInt8
    var flags: UInt8
    var folderIndex: UInt32
    var itemIndex: UInt32

    var isDirectory: Bool { (flags & 1) != 0 }
    var isTraversable: Bool { (flags & 2) != 0 }
}

/// 固定容量最小堆（堆顶 `heap[0]` 为当前保留集合中的最差项），全过程驻留 L1 缓存。
private struct BestRawHits {
    let limit: Int
    let byName: Bool
    let order: FileSearchOrder
    let needsItemDedup: Bool
    let folders: IndexedFolders
    private var heap: [RawHit] = []
    private var heapified = false

    // 堆顶截止信息的懒刷新缓存（仅当堆顶变更时更新，百万级扫描下通常仅变动数十次）。
    private var cutoffDirty = true
    private var cutoffPath: String = ""
    private var cutoffFolder: String = ""
    private var cutoffName: String = ""
    private var cutoffDisplayBytes: [UInt8] = []
    private var cutoffFirstScalar: UInt32 = 0
    private var cutoffFirstString: String = ""
    private var cutoffScore: Double = -.infinity
    private var cutoffRank: UInt8 = 0
    /// ASCII 首字母直接按字节下标索引（零冲突）；汉字首标量用小型字典缓存（唯一首字通常 < 200 个，零哈希抖动）。
    private var asciiFirstOrderCache = [Int8](repeating: Int8.min, count: 128)
    private var hanFirstOrderCache: [UInt32: Int8] = [:]

    init(limit: Int, byName: Bool, order: FileSearchOrder, needsItemDedup: Bool, folders: IndexedFolders) {
        self.limit = max(0, limit)
        self.byName = byName
        self.order = order
        self.needsItemDedup = needsItemDedup
        self.folders = folders
        if self.limit > 0 { heap.reserveCapacity(self.limit) }
    }

    @inline(__always)
    mutating func couldAcceptPartial(maxScore: Double, in folder: String) -> Bool {
        guard limit > 0 else { return false }
        guard order == .relevance, heap.count == limit else { return true }
        let top = heap[0]
        if top.nameRank != 0 { return false }
        if maxScore + 1e-9 < top.score { return false }
        if !byName && maxScore == top.score {
            refreshCutoffIfNeeded()
            return folder < cutoffPath
        }
        return true
    }

    @inline(__always)
    mutating func couldAcceptName(_ displayBytes: UnsafeBufferPointer<UInt8>, maxScore: Double, rank: UInt8) -> Bool {
        guard limit > 0 else { return false }
        guard heap.count == limit else { return true }
        let ascending: Bool
        switch order {
        case .nameAscending:
            ascending = true
        case .nameDescending:
            ascending = false
        case .relevance where byName:
            let top = heap[0]
            if rank != top.nameRank { return rank > top.nameRank }
            if maxScore != top.score { return maxScore + 1e-9 >= top.score }
            ascending = true
        default:
            return true
        }
        refreshCutoffIfNeeded()
        // 1. 首字符主权重快速缓存（ASCII 无冲突 O(1) 查表，汉字无抖动字典缓存，在 2ns 内淘汰 99%+ 候选）。
        if cutoffFirstScalar != 0, let candScalar = Self.safeFirstScalar(displayBytes), candScalar != cutoffFirstScalar {
            let ord: Int8
            if candScalar < 128 {
                let idx = Int(candScalar)
                let cached = asciiFirstOrderCache[idx]
                if cached != Int8.min {
                    ord = cached
                } else {
                    let s = String(UnicodeScalar(candScalar)!)
                    let computed: Int8 = FileSearchOrder.primaryOrder(s, cutoffFirstString).map { $0 == .orderedAscending ? -1 : 1 } ?? 0
                    asciiFirstOrderCache[idx] = computed
                    ord = computed
                }
            } else if let cached = hanFirstOrderCache[candScalar] {
                ord = cached
            } else {
                let s = String(UnicodeScalar(candScalar)!)
                let computed: Int8 = FileSearchOrder.primaryOrder(s, cutoffFirstString).map { $0 == .orderedAscending ? -1 : 1 } ?? 0
                hanFirstOrderCache[candScalar] = computed
                ord = computed
            }
            if ord != 0 {
                return ascending ? (ord < 0) : (ord > 0)
            }
        }
        // 2. 同首字符或特殊字符：直接与缓存的 cutoffDisplayBytes 做零分配 UTF-8 自然比较（不触碰共享快照数组）。
        let fastOrder = cutoffDisplayBytes.withUnsafeBufferPointer { slice in
            FileSearchOrder.naturalOrderUTF8(displayBytes, slice)
        }
        if let fastOrder {
            if fastOrder == .orderedSame { return true }
            return ascending ? (fastOrder == .orderedAscending) : (fastOrder == .orderedDescending)
        }
        let candStr = String(decoding: displayBytes, as: UTF8.self)
        if candStr == cutoffName { return true }
        let ord = FileSearchOrder.naturalOrder(candStr, cutoffName)
        return ascending ? (ord != .orderedDescending) : (ord != .orderedAscending)
    }

    @inline(__always)
    mutating func couldAcceptFolder(_ folder: String) -> Bool {
        guard limit > 0 else { return false }
        guard heap.count == limit else { return true }
        refreshCutoffIfNeeded()
        if folder == cutoffFolder { return true }
        let cmp = FileSearchOrder.naturalOrder(folder, cutoffFolder)
        return order == .folder ? cmp != .orderedDescending : cmp != .orderedAscending
    }

    mutating func add(_ hit: RawHit, displaySlice: UnsafeBufferPointer<UInt8>) {
        guard limit > 0 else { return }
        if needsItemDedup {
            for idx in 0..<heap.count {
                let existing = heap[idx]
                if existing.itemIndex == hit.itemIndex && existing.folderIndex == hit.folderIndex && existing.part == hit.part {
                    if isBetter(hit, existing) {
                        heap[idx] = hit
                        if heapified {
                            siftDown(from: idx)
                            siftUp(from: idx)
                            if idx == 0 { cutoffDirty = true }
                        }
                    }
                    return
                }
            }
        }
        if heap.count < limit {
            heap.append(hit)
            if heap.count == limit {
                buildMinHeap()
                heapified = true
                cutoffDirty = true
            }
            return
        }
        if !isBetter(hit, heap[0]) { return }
        heap[0] = hit
        siftDown(from: 0)
        cutoffDirty = true
    }

    mutating func materializeSorted() -> [FileSearchResult] {
        guard !heap.isEmpty else { return [] }
        let includeSortFolder = order.ordersByFolder
        var results: [FileSearchResult] = []
        results.reserveCapacity(heap.count)
        for hit in heap {
            let partition = folders.partitions[Int(hit.part)]
            let folder = partition.paths[Int(hit.folderIndex)]
            let entries = partition.entries[Int(hit.folderIndex)]
            let i = Int(hit.itemIndex)
            let name = entries.name(at: i)
            let display = entries.displayName(at: i) ?? name
            var res = FileSearchResult(
                path: FileNameSearch.child(name, in: folder),
                name: display,
                isDirectory: hit.isDirectory,
                score: hit.score,
                canSearchInside: hit.isTraversable
            )
            if hit.nameRank == 2 { res.nameRank = .exactInFinder }
            else if hit.nameRank == 1 { res.nameRank = .exact }
            if includeSortFolder { res.sortFolder = folder }
            results.append(res)
        }
        if order != .relevance {
            results.sort(by: order.precedes)
        } else {
            let byName = self.byName
            results.sort { BestFileResults.byRelevance($0, $1, byName: byName) }
        }
        return results
    }

    private mutating func refreshCutoffIfNeeded() {
        guard cutoffDirty, !heap.isEmpty else { return }
        cutoffDirty = false
        let top = heap[0]
        let partition = folders.partitions[Int(top.part)]
        let folder = partition.paths[Int(top.folderIndex)]
        cutoffFolder = folder
        let entries = partition.entries[Int(top.folderIndex)]
        let i = Int(top.itemIndex)
        if order == .relevance && !byName {
            let name = entries.name(at: i)
            cutoffPath = FileNameSearch.child(name, in: folder)
            return
        }
        if order == .nameAscending || order == .nameDescending || (order == .relevance && byName) {
            let dispIdx = entries.items[i].hasDisplayName ? i + 1 : i
            let dispItem = entries.items[dispIdx]
            let start = Int(dispItem.nameStart)
            let end = start + Int(dispItem.nameLength)
            cutoffDisplayBytes = Array(entries.bytes[start..<end])
            let newFirst = cutoffDisplayBytes.withUnsafeBufferPointer { Self.safeFirstScalar($0) ?? 0 }
            cutoffName = String(decoding: cutoffDisplayBytes, as: UTF8.self)
            if newFirst != cutoffFirstScalar {
                // 单调传递性：升序时堆顶截止只会越来越小，原本严格大于旧截止的字符（ord == 1）必然仍大于新截止；
                // 降序时堆顶截止只会越来越大，原本严格小于旧截止的字符（ord == -1）必然仍小于新截止。
                // 仅在纯名称排序（非 relevance+byName 跨分档变化）下保留已淘汰项，避免重复调用 ICU。
                let monotonicReject: Int8?
                if cutoffFirstScalar != 0 && (order == .nameAscending || (order == .relevance && byName && top.score == cutoffScore && top.nameRank == cutoffRank)) {
                    monotonicReject = 1
                } else if cutoffFirstScalar != 0 && order == .nameDescending {
                    monotonicReject = -1
                } else {
                    monotonicReject = nil
                }
                cutoffFirstScalar = newFirst
                cutoffFirstString = newFirst != 0 ? String(UnicodeScalar(newFirst)!) : ""
                if let keep = monotonicReject {
                    for k in 0..<128 where asciiFirstOrderCache[k] != keep { asciiFirstOrderCache[k] = Int8.min }
                    hanFirstOrderCache = hanFirstOrderCache.filter { $0.value == keep }
                } else {
                    for k in 0..<128 { asciiFirstOrderCache[k] = Int8.min }
                    hanFirstOrderCache.removeAll(keepingCapacity: true)
                }
            }
            cutoffScore = top.score
            cutoffRank = top.nameRank
        }
    }

    /// 提取可用于主排序权重缓存的首标量（折叠后的 ASCII 字母或 BMP 汉字，且其后不跟组合字符）。
    @inline(__always)
    private static func safeFirstScalar(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt32? {
        let count = bytes.count
        guard count > 0 else { return nil }
        let b0 = bytes[0]
        if b0 < 0x80 {
            guard FileSearchOrder.standardLatinASCIIOrder else { return nil }
            let lb = (b0 >= 0x41 && b0 <= 0x5A) ? (b0 | 0x20) : b0
            guard lb >= 0x61 && lb <= 0x7A else { return nil }
            if count > 1 {
                let next = bytes[1]
                guard next < 0x80 || (next >= 0xE4 && next <= 0xE9) else { return nil }
            }
            return UInt32(lb)
        }
        if (b0 >= 0xE4 && b0 <= 0xE9) && count >= 3 {
            let sc = (UInt32(b0 & 0x0F) << 12) | (UInt32(bytes[1] & 0x3F) << 6) | UInt32(bytes[2] & 0x3F)
            guard sc >= 0x4E00 && sc <= 0x9FFF else { return nil }
            if count > 3 {
                let next = bytes[3]
                guard next < 0x80 || (next >= 0xE4 && next <= 0xE9) else { return nil }
            }
            return sc
        }
        return nil
    }

    private mutating func buildMinHeap() {
        var i = heap.count / 2 - 1
        while i >= 0 {
            siftDown(from: i)
            i -= 1
        }
    }

    private mutating func siftDown(from start: Int) {
        let count = heap.count
        var parent = start
        while true {
            let left = parent * 2 + 1
            if left >= count { break }
            let right = left + 1
            var worst = left
            // 最小堆中“更差”的浮向堆顶，即 !isBetter(child, other)
            if right < count && isBetter(heap[left], heap[right]) {
                worst = right
            }
            if isBetter(heap[parent], heap[worst]) {
                heap.swapAt(parent, worst)
                parent = worst
            } else {
                break
            }
        }
    }

    private mutating func siftUp(from start: Int) {
        var child = start
        while child > 0 {
            let parent = (child - 1) / 2
            if isBetter(heap[parent], heap[child]) {
                heap.swapAt(parent, child)
                child = parent
            } else {
                break
            }
        }
    }

    /// 返回 `lhs` 是否比 `rhs` 排得更靠前（与 `BestFileResults.precedes` 严格一致）。
    private func isBetter(_ lhs: RawHit, _ rhs: RawHit) -> Bool {
        switch order {
        case .relevance:
            if lhs.nameRank != rhs.nameRank { return lhs.nameRank > rhs.nameRank }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if byName {
                let cmp = compareDisplayName(lhs, rhs)
                if cmp != .orderedSame { return cmp == .orderedAscending }
            }
            return comparePathLess(lhs, rhs)
        case .nameAscending:
            let cmp = compareDisplayName(lhs, rhs)
            return cmp == .orderedSame ? comparePathLess(lhs, rhs) : cmp == .orderedAscending
        case .nameDescending:
            let cmp = compareDisplayName(rhs, lhs)
            return cmp == .orderedSame ? comparePathLess(lhs, rhs) : cmp == .orderedAscending
        case .folder, .folderDescending:
            let fa = folders.partitions[Int(lhs.part)].paths[Int(lhs.folderIndex)]
            let fb = folders.partitions[Int(rhs.part)].paths[Int(rhs.folderIndex)]
            if fa == fb { return comparePathLess(lhs, rhs) }
            let cmp = order == .folder ? FileSearchOrder.naturalOrder(fa, fb) : FileSearchOrder.naturalOrder(fb, fa)
            return cmp == .orderedSame ? comparePathLess(lhs, rhs) : cmp == .orderedAscending
        default:
            return comparePathLess(lhs, rhs)
        }
    }

    private func compareDisplayName(_ a: RawHit, _ b: RawHit) -> ComparisonResult {
        let ea = folders.partitions[Int(a.part)].entries[Int(a.folderIndex)]
        let eb = folders.partitions[Int(b.part)].entries[Int(b.folderIndex)]
        let ia = Int(a.itemIndex), ib = Int(b.itemIndex)
        let da = ea.items[ia].hasDisplayName ? ia + 1 : ia
        let db = eb.items[ib].hasDisplayName ? ib + 1 : ib
        let itemA = ea.items[da], itemB = eb.items[db]
        let fast = ea.bytes.withUnsafeBufferPointer { bufA in
            eb.bytes.withUnsafeBufferPointer { bufB -> ComparisonResult? in
                let sa = UnsafeBufferPointer(rebasing: bufA[Int(itemA.nameStart)..<Int(itemA.nameStart) + Int(itemA.nameLength)])
                let sb = UnsafeBufferPointer(rebasing: bufB[Int(itemB.nameStart)..<Int(itemB.nameStart) + Int(itemB.nameLength)])
                return FileSearchOrder.naturalOrderUTF8(sa, sb)
            }
        }
        if let fast { return fast }
        let nameA = ea.name(at: da)
        let nameB = eb.name(at: db)
        if nameA == nameB { return .orderedSame }
        return FileSearchOrder.naturalOrder(nameA, nameB)
    }

    /// 零分配比较两个候选的完整路径（纯 ASCII 路径逐段直比 UTF-8，含非 ASCII 时退回 String.< 保持精确一致）。
    private func comparePathLess(_ a: RawHit, _ b: RawHit) -> Bool {
        let pa = folders.partitions[Int(a.part)]
        let pb = folders.partitions[Int(b.part)]
        let fa = pa.paths[Int(a.folderIndex)]
        let fb = pb.paths[Int(b.folderIndex)]
        let ea = pa.entries[Int(a.folderIndex)]
        let eb = pb.entries[Int(b.folderIndex)]
        let itemA = ea.items[Int(a.itemIndex)]
        let itemB = eb.items[Int(b.itemIndex)]

        if ea.pathTraits.isASCII && eb.pathTraits.isASCII && itemA.isASCII && itemB.isASCII {
            let fast = fa.utf8.withContiguousStorageIfAvailable { faBuf in
                fb.utf8.withContiguousStorageIfAvailable { fbBuf in
                    ea.bytes.withUnsafeBufferPointer { eaBuf in
                        eb.bytes.withUnsafeBufferPointer { ebBuf -> Bool in
                            let na = UnsafeBufferPointer(rebasing: eaBuf[Int(itemA.nameStart)..<Int(itemA.nameStart) + Int(itemA.nameLength)])
                            let nb = UnsafeBufferPointer(rebasing: ebBuf[Int(itemB.nameStart)..<Int(itemB.nameStart) + Int(itemB.nameLength)])
                            return Self.compareChildPathUTF8(folderA: faBuf, nameA: na, folderB: fbBuf, nameB: nb)
                        }
                    }
                }
            }
            if let result = fast ?? nil { return result }
        }
        let pathA = FileNameSearch.child(ea.name(at: Int(a.itemIndex)), in: fa)
        let pathB = FileNameSearch.child(eb.name(at: Int(b.itemIndex)), in: fb)
        return pathA < pathB
    }

    private static func compareChildPathUTF8(
        folderA: UnsafeBufferPointer<UInt8>, nameA: UnsafeBufferPointer<UInt8>,
        folderB: UnsafeBufferPointer<UInt8>, nameB: UnsafeBufferPointer<UInt8>
    ) -> Bool {
        let slashA = !(folderA.count == 1 && folderA[0] == 0x2F)
        let slashB = !(folderB.count == 1 && folderB[0] == 0x2F)
        let lenA = folderA.count + (slashA ? 1 : 0) + nameA.count
        let lenB = folderB.count + (slashB ? 1 : 0) + nameB.count
        let limit = min(lenA, lenB)
        let fA = folderA.count, fB = folderB.count
        let sA = fA + (slashA ? 1 : 0), sB = fB + (slashB ? 1 : 0)
        for idx in 0..<limit {
            let ba: UInt8 = idx < fA ? folderA[idx] : (slashA && idx == fA ? 0x2F : nameA[idx - sA])
            let bb: UInt8 = idx < fB ? folderB[idx] : (slashB && idx == fB ? 0x2F : nameB[idx - sB])
            if ba != bb { return ba < bb }
        }
        return lenA < lenB
    }
}

/// 最多暂存两倍显示条数的候选。每积满一批就按最终顺序去重截断，之后分数低的直接丢弃。
struct BestFileResults {
    let limit: Int
    let byName: Bool
    let order: FileSearchOrder
    private var rows: [FileSearchResult] = []
    private var cutoff: FileSearchResult?

    init(limit: Int, byName: Bool = false, order: FileSearchOrder = .relevance) {
        self.limit = max(0, limit)
        self.byName = byName
        self.order = order
    }

    /// 在解码路径、查表或读元数据前快速排除不可能进入前 limit 的非精确匹配。
    func couldAcceptPartial(maxScore: Double, in folder: String) -> Bool {
        guard order == .relevance, let cutoff else { return true }
        if cutoff.nameRank != .partial { return false }
        // 同分按完整路径排序。连父目录本身都已排在截止路径之后，子项就不用再拼路径。
        if !byName && maxScore == cutoff.score { return folder < cutoff.path }
        return maxScore + 1e-9 >= cutoff.score
    }

    /// 在构造完整路径和查元数据之前淘汰已经排在当前页之后的文件名。
    func couldAcceptName(_ name: String, maxScore: Double) -> Bool {
        guard let cutoff else { return true }
        switch order {
        case .nameAscending: break
        case .nameDescending:
            return name == cutoff.name || FileSearchOrder.naturalOrder(name, cutoff.name) != .orderedAscending
        case .relevance where byName && maxScore == cutoff.score: break
        default: return true
        }
        return name == cutoff.name || FileSearchOrder.naturalOrder(name, cutoff.name) != .orderedDescending
    }

    func couldAcceptFolder(_ folder: String) -> Bool {
        guard let bound = cutoff?.sortFolder else { return true }
        let comparison = FileSearchOrder.naturalOrder(folder, bound)
        return order == .folder ? comparison != .orderedDescending : comparison != .orderedAscending
    }

    /// 检查给定候选是否有资格进入前 limit（用于在昂贵的磁盘检查前剪枝）。
    func couldAccept(_ hit: FileSearchResult) -> Bool {
        guard limit > 0 else { return false }
        if let cutoff, !precedes(hit, cutoff) { return false }
        return true
    }

    mutating func add(_ hit: FileSearchResult) {
        guard limit > 0 else { return }
        if let cutoff, !precedes(hit, cutoff) { return }
        merged = false
        rows.append(hit)
        if rows.count - limit >= limit {
            if byName || order != .relevance { selectTopCandidates() }
            else { trim() }
        }
    }

    // 自然排序比较代价很高。中途只选出前 limit 个，最后再排好序。
    // 单个目录可能同时来自多个来源，遇到重复路径时回到按排名去重的通用逻辑。
    private mutating func selectTopCandidates() {
        var seen = Set<String>()
        for row in rows where !seen.insert(row.path).inserted { trim(); return }
        var lo = 0, hi = rows.count - 1
        let target = limit - 1
        for _ in 0..<16 {
            let pivot = rows[(lo + hi) / 2]
            var left = lo, right = hi
            while left <= right {
                while precedes(rows[left], pivot) { left += 1 }
                while precedes(pivot, rows[right]) { right -= 1 }
                if left <= right {
                    rows.swapAt(left, right)
                    left += 1
                    right -= 1
                }
            }
            if target <= right { hi = right }
            else if target >= left { lo = left }
            else {
                rows.removeLast(rows.count - limit)
                cutoff = rows[target]
                return
            }
        }
        trim()
    }

    // 每个分区已经排好序。逐对归并只比较前 limit 项，避免在最后一个线程重复排序。
    mutating func mergeSorted(_ parts: [[FileSearchResult]]) {
        var runs = parts.filter { !$0.isEmpty }
        while runs.count > 1 {
            var next: [[FileSearchResult]] = []
            for i in stride(from: 0, to: runs.count, by: 2) {
                guard i + 1 < runs.count else { next.append(runs[i]); break }
                let a = runs[i], b = runs[i + 1]
                var x = 0, y = 0
                var paths = Set<String>()
                var combined: [FileSearchResult] = []
                combined.reserveCapacity(min(limit, a.count + b.count))
                while combined.count < limit && (x < a.count || y < b.count) {
                    let row: FileSearchResult
                    if y == b.count || (x < a.count && precedes(a[x], b[y])) {
                        row = a[x]; x += 1
                    } else {
                        row = b[y]; y += 1
                    }
                    if paths.insert(row.path).inserted { combined.append(row) }
                }
                next.append(combined)
            }
            runs = next
        }
        rows = runs.first ?? []
        merged = true
    }

    private var merged = false

    mutating func sorted() -> [FileSearchResult] {
        if !merged { trim() }
        return rows
    }

    private mutating func trim() {
        let order = precedes
        rows.sort(by: order)
        var paths = Set<String>()
        var kept: [FileSearchResult] = []
        kept.reserveCapacity(min(limit, rows.count))
        for row in rows where paths.insert(row.path).inserted {
            kept.append(row)
            if kept.count == limit { break }
        }
        rows = kept
        if rows.count == limit { cutoff = rows.last }
    }

    private func precedes(_ lhs: FileSearchResult, _ rhs: FileSearchResult) -> Bool {
        if order != .relevance { return order.precedes(lhs, rhs) }
        return Self.byRelevance(lhs, rhs, byName: byName)
    }

    static func byRelevance(_ lhs: FileSearchResult, _ rhs: FileSearchResult, byName: Bool = false) -> Bool {
        if lhs.nameRank != rhs.nameRank { return lhs.nameRank.rawValue > rhs.nameRank.rawValue }
        if lhs.score != rhs.score { return lhs.score > rhs.score }
        if byName && lhs.name != rhs.name {
            let order = FileSearchOrder.naturalOrder(lhs.name, rhs.name)
            if order != .orderedSame { return order == .orderedAscending }
        }
        return lhs.path < rhs.path
    }
}
