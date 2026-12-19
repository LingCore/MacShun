// SPDX-License-Identifier: MIT

import Foundation

/// 从搜索框打开过哪些文件：常打开的、最近打开的排在前面，越用越顺手。只存在这台电脑上，关掉文件搜索时清空。
/// 只在主线程上用。
final class OpenHistory {
    private struct Entry: Codable {
        var count: Int
        var last: Date
    }

    private let defaults: UserDefaults?
    private let key = "fileSearch.openHistory"
    private let dialogFoldersKey = "fileSearch.recentDialogFolders"
    private(set) var recentDialogFolders: [String]
    private var entries: [String: Entry]
    /// 最多记这么多个文件，多了去掉最久没打开的
    static let capacity = 300

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        entries = (defaults?.data(forKey: key)).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
        recentDialogFolders = defaults?.stringArray(forKey: dialogFoldersKey) ?? []
    }

    func recordDialogFolder(_ path: String) {
        recentDialogFolders.removeAll { $0 == path }
        recentDialogFolders.insert(path, at: 0)
        recentDialogFolders = Array(recentDialogFolders.prefix(10))
        defaults?.set(recentDialogFolders, forKey: dialogFoldersKey)
    }

    func record(_ path: String, at date: Date = Date()) {
        var entry = entries[path] ?? Entry(count: 0, last: date)
        entry.count += 1
        entry.last = date
        entries[path] = entry
        if entries.count > Self.capacity, let oldest = entries.min(by: { $0.value.last < $1.value.last })?.key {
            entries[oldest] = nil
        }
        save()
    }

    func clear() {
        entries = [:]
        recentDialogFolders = []
        defaults?.removeObject(forKey: key)
        defaults?.removeObject(forKey: dialogFoldersKey)
    }

    func hasOpened(_ path: String) -> Bool {
        entries[path] != nil
    }

    func rename(from oldPath: String, to newPath: String) {
        var changed = false
        if let entry = entries.removeValue(forKey: oldPath) {
            entries[newPath] = entry
            changed = true
        }
        let prefix = oldPath == "/" ? "/" : oldPath + "/"
        var movedChildren: [(String, Entry)] = []
        for (path, entry) in entries where path.hasPrefix(prefix) {
            let suffix = path.dropFirst(oldPath.count)
            movedChildren.append((newPath + suffix, entry))
            entries.removeValue(forKey: path)
            changed = true
        }
        for (path, entry) in movedChildren {
            entries[path] = entry
        }
        var dialogsChanged = false
        recentDialogFolders = recentDialogFolders.map { path in
            if path == oldPath {
                dialogsChanged = true
                return newPath
            }
            if path.hasPrefix(prefix) {
                dialogsChanged = true
                return newPath + String(path.dropFirst(oldPath.count))
            }
            return path
        }
        if changed { save() }
        if dialogsChanged { defaults?.set(recentDialogFolders, forKey: dialogFoldersKey) }
    }

    /// 给搜索结果加的分：打开的次数（最多算 6 次），一周内打开过再加一点。
    /// 最多加 24 分，同一匹配等级里优先常用项；全名精确命中的优先级由文件名搜索单独保证。
    func boosts(now: Date = Date()) -> [String: Double] {
        entries.mapValues { entry in
            Double(min(entry.count, 6)) * 3 + (now.timeIntervalSince(entry.last) < 7 * 86400 ? 6 : 0)
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(entries) { defaults?.set(data, forKey: key) }
    }
}
