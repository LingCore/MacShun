// SPDX-License-Identifier: MIT

import Foundation

/// 文件搜索的搜索词历史：仅保存在本机，支持空框 `↑` 与 `⌥↑/⌥↓` 回溯并保留未提交草稿。
/// 关掉文件搜索时随 `OpenHistory` 一并清空。只在主线程上使用。
final class SearchQueryHistory {
    static let capacity = 50
    static let maxLength = 512

    struct Navigation: Equatable {
        private(set) var cursor: Int?
        private(set) var draft = ""

        var isActive: Bool { cursor != nil }

        mutating func reset() {
            cursor = nil
            draft = ""
        }

        mutating func stepOlder(currentQuery: String, in items: [String]) -> String? {
            guard !items.isEmpty else { return nil }
            if let current = cursor {
                let next = current + 1
                guard next < items.count else { return nil }
                cursor = next
                return items[next]
            }
            draft = currentQuery
            let normalized = SearchQueryHistory.normalize(currentQuery)
            var next = 0
            if !normalized.isEmpty, items[0] == normalized {
                next = 1
            }
            guard next < items.count else {
                draft = ""
                return nil
            }
            cursor = next
            return items[next]
        }

        mutating func stepNewer(in items: [String]) -> String? {
            guard let current = cursor else { return nil }
            if current > 0 {
                let next = current - 1
                cursor = next
                return items[next]
            }
            let restored = draft
            reset()
            return restored
        }
    }

    private let defaults: UserDefaults?
    private let key = "fileSearch.queryHistory"
    private(set) var items: [String]

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        let raw = defaults?.stringArray(forKey: key) ?? []
        var cleaned: [String] = []
        var seen = Set<String>()
        for entry in raw {
            let norm = Self.normalize(entry)
            if Self.isRecordable(norm), seen.insert(norm).inserted {
                cleaned.append(norm)
                if cleaned.count >= Self.capacity { break }
            }
        }
        items = cleaned
    }

    static func normalize(_ raw: String) -> String {
        raw.split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isRecordable(_ normalized: String) -> Bool {
        guard !normalized.isEmpty, normalized.count <= maxLength else { return false }
        if normalized == "/" || normalized == "~" || normalized == "~/" { return false }
        return true
    }

    @discardableResult
    func record(_ raw: String) -> Bool {
        let query = Self.normalize(raw)
        guard Self.isRecordable(query) else { return false }
        if items.first == query { return false }
        items.removeAll { $0 == query }
        items.insert(query, at: 0)
        if items.count > Self.capacity {
            items = Array(items.prefix(Self.capacity))
        }
        save()
        return true
    }

    func remove(_ query: String) {
        let before = items.count
        items.removeAll { $0 == query }
        if items.count != before { save() }
    }

    func clear() {
        items = []
        defaults?.removeObject(forKey: key)
    }

    private func save() {
        defaults?.set(items, forKey: key)
    }
}
