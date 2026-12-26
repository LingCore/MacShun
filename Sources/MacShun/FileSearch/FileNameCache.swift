// SPDX-License-Identifier: MIT

import Foundation

/// 仅在 FileIndex.searchQueue 上访问。保留最近四次全局查询和完整的命中目录集合。
/// 目录集合在排名截断之前采集，不能用前一页的路径代替，否则继续输入会漏掉靠后的文件。
final class FileNameCache {
    struct Key: Equatable {
        let terms: [String]
        let fullName: String
        let filters: FileSearchFilters
        let options: FileSearchOptions
        let boosts: [String: Double]
        let preferred: String?
        let excluded: [String]

        init?(_ search: FileNameSearch) {
            let q = search.query
            guard search.network.isEmpty, search.within == nil, q.isPlainName, q.scopedDirectory == nil,
                  q.directoryInput == nil, q.nameTerms == nil, q.terms.allSatisfy({ $0.pronunciation == nil }),
                  !q.filters.needsMetadata, !search.options.needsMetadata, search.limit <= 2048,
                  q.fullName.bytes.count <= 1024 else { return nil }
            terms = q.terms.map(\.text)
            fullName = q.fullName.text
            filters = q.filters
            options = search.options
            boosts = search.boosts
            preferred = search.preferredFolder
            excluded = search.excludedFolders
        }

        var prefix: String? {
            guard terms.count == 1, filters.isEmpty, terms[0] != ".",
                  terms[0].utf8.allSatisfy({ $0 < 128 }) else { return nil }
            return terms[0]
        }
    }

    struct Entry {
        let key: Key
        let limit: Int
        let rows: [FileSearchResult]
        let directories: Set<String>?
    }

    private var version: IndexedFolders.Version?
    private var entries: [Entry] = []

    func reset() { version = nil; entries.removeAll() }

    func lookup(_ key: Key, limit: Int, in folders: IndexedFolders) -> (rows: [FileSearchResult]?, directories: Set<String>?) {
        if version !== folders.version {
            entries.removeAll()
            version = folders.version
        }
        if let hit = entries.first(where: { $0.key == key && ($0.limit >= limit || $0.rows.count < $0.limit) }) {
            return (Array(hit.rows.prefix(limit)), nil)
        }
        guard let prefix = key.prefix else { return (nil, nil) }
        let dirs = entries.compactMap { entry -> Set<String>? in
            guard entry.key.excluded == key.excluded, let parent = entry.key.prefix, prefix.hasPrefix(parent) else { return nil }
            return entry.directories
        }.min { $0.count < $1.count }
        return (nil, dirs)
    }

    func save(_ entry: Entry) {
        entries.removeAll { $0.key == entry.key }
        if entries.count >= 4 { entries.removeFirst() }
        entries.append(entry)
    }
}
