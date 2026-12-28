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
        // 对大索引分区取各自的前 limit 项，再按同一排序合并，精确匹配、历史加分和分页顺序一致。
        let workers = sources.contains { $0.fileCount >= 16_384 }
            ? min(8, ProcessInfo.processInfo.activeProcessorCount) : 1
        // 单词查询只扫描本地快照。按需领取分区，避免一个慢线程拖住其余尚未扫描的分区。
        let nextPartition = Locked(0)
        let partials = Locked([[FileSearchResult]]())
        let directoryHits = Locked<Set<String>?>(collect ? [] : nil)
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            let matcher = Self(query: workers > 1 ? query.workerCopy(preparePinyin: useBits) : query, limit: limit, boosts: boosts,
                               preferredFolder: preferredFolder, within: within, options: options, network: network,
                               excludedFolders: excludedFolders)
            var local = BestFileResults(limit: rankedLimit, byName: query.matchesByName, order: options.order)
            // 每个工作线程只访问同一目录一次。先顺序记录，命中太多而放弃目录缓存时不必逐条散列路径。
            var matches: [String] = []
            func visit(_ folder: String, _ entries: FolderEntries) {
                if matcher.isExcluded(folder) { return }
                let matched = matcher.match(entries, in: folder, words: words, using: &local, direct: false, since: since,
                                            folderMaxBoost: boostedFolders[folder] ?? 0, attributes: attributes, isCancelled: isCancelled)
                if collect, matched, matches.count <= Self.directoryLimit { matches.append(folder) }
            }
            for source in sources {
                // 一个超大目录也能占用多核。属性查询按目录复用缓存，保持单个写入者。
                let split = workers > 1 && attributes == nil && !source.largeFolders.isEmpty
                if split {
                    for folder in source.largeFolders {
                        if isCancelled() { return }
                        guard allowed?.contains(folder) != false, !matcher.isExcluded(folder),
                              let entries = source[folder] else { continue }
                        let count = entries.items.count
                        let range = (worker * count / workers)..<((worker + 1) * count / workers)
                        let matched = matcher.match(entries, in: folder, words: words, using: &local, direct: false, since: since,
                                                    folderMaxBoost: boostedFolders[folder] ?? 0, itemRange: range, isCancelled: isCancelled)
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
                if useBits {
                    let term = matcher.query.terms[0]
                    while !isCancelled() {
                        let part = nextPartition.update { current in
                            defer { current += 1 }
                            return current
                        }
                        guard part < source.partitions.count else { break }
                        let partition = source.partitions[part]
                        // 先看目录的掩码，避免为不含汉字或缺少必要字符的目录取路径、查历史加分。
                        let scan = PrefixScan(previous: previous?[part])
                        let values = partition.values
                        var position = 0
                        for (offset, i) in partition.indices.enumerated() {
                            if offset.isMultiple(of: 64), isCancelled() { return }
                            if values[i].count >= IndexedFolders.sliceThreshold {
                                if !split { visit(partition.keys[i], values[i]) }
                                continue
                            }
                            let start = position
                            position += values[i].items.count
                            guard values[i].mightMatch(term) else { continue }
                            let folder = partition.keys[i]
                            if matcher.isExcluded(folder) { continue }
                            scan.offset = start
                            let matched = matcher.matchPrefix(values[i], in: folder, scan: scan, using: &local,
                                                              folderMaxBoost: boostedFolders.isEmpty ? 0 : (boostedFolders[folder] ?? 0),
                                                              isCancelled: isCancelled)
                            if matched, matches.count <= Self.directoryLimit { matches.append(folder) }
                        }
                        next.update { $0[part] = scan.bits }
                    }
                } else {
                    for part in stride(from: worker, to: source.partitions.count, by: workers) {
                        for (offset, pair) in source.partitions[part].enumerated() {
                            if offset.isMultiple(of: 64), isCancelled() { return }
                            if split && pair.value.count >= IndexedFolders.sliceThreshold { continue }
                            if let allowed, !allowed.contains(pair.key) { continue }
                            visit(pair.key, pair.value)
                        }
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

    // 常见的单词补字不需要目录词、属性表或筛选器。评分与排名仍走同一套规则。
    private func matchPrefix(_ entries: FolderEntries, in folder: String, scan: PrefixScan, using best: inout BestFileResults,
                             folderMaxBoost: Double, isCancelled: () -> Bool) -> Bool {
        let term = query.terms[0]
        var matched = false
        let traits = entries.pathTraits
        entries.forEachPrefixMatch(term, depth: traits.depth, previous: scan.previous, offset: scan.offset,
                                   isCancelled: isCancelled) { i, score in
            matched = true
            scan.record(i)
            if let hit = rankedHit(i, score: score, query: query, entries: entries, folder: folder, best: best, direct: false,
                                   folderMaxBoost: folderMaxBoost, activeScopePath: nil, asksForDotName: term.bytes.first == 0x2E,
                                   insideDotFolder: traits.insideDotFolder) {
                best.add(hit)
            }
        }
        return matched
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
        let boost = boosts.isEmpty ? 0 : (boosts[path] ?? 0)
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

    /// 只给本页实际会显示的行读属性。新查询和事件撤销后重新读取，连续翻页的同位同路径
    /// 可复用上一页，避免每次都从第一行开始逐个 lstat。
    private func populateDisplay(_ rows: inout [FileSearchResult], cache: FileAttributeCache, isCancelled: () -> Bool) -> Bool {
        let previous = visibleLimit == nil ? [] : cache.displayedPage()
        let count = max(0, min(rows.count, visibleLimit ?? limit))
        for i in 0..<count {
            if i.isMultiple(of: 32), isCancelled() { return false }
            if previous.indices.contains(i), previous[i].path == rows[i].path, let value = previous[i].metadata {
                rows[i].metadata = value
            } else {
                rows[i].metadata = metadata(for: rows[i].path)
            }
        }
        guard !isCancelled() else { return false }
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
                if index.isMultiple(of: 32), isCancelled() { return nil }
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

    private static func child(_ name: String, in folder: String) -> String {
        folder == "/" ? "/" + name : folder + "/" + name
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
