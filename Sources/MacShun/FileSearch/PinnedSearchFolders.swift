// SPDX-License-Identifier: MIT

import Foundation

struct PinnedSearchFolder: Codable, Equatable {
    let path: String
    let name: String
    var keyword: String? = nil
}

/// 用户主动固定的目录，与自动记录的打开历史分开保存。
struct PinnedSearchFolders {
    private static let key = "fileSearch.pinnedFolders"
    private let defaults: UserDefaults?
    private(set) var folders: [PinnedSearchFolder]

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        folders = defaults?.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([PinnedSearchFolder].self, from: $0) } ?? []
    }

    func contains(_ path: String) -> Bool { folders.contains { $0.path == path } }

    mutating func pin(_ folder: PinnedSearchFolder) {
        guard !contains(folder.path) else { return }
        folders.append(folder)
        save()
    }

    mutating func unpin(_ path: String) {
        guard let index = folders.firstIndex(where: { $0.path == path }) else { return }
        folders.remove(at: index)
        save()
    }

    mutating func setKeyword(_ raw: String, for path: String) -> Bool {
        let word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let i = folders.firstIndex(where: { $0.path == path }),
              word.count <= 24, word.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
              !folders.contains(where: { $0.path != path && $0.keyword?.lowercased() == word.lowercased() }) else { return false }
        folders[i].keyword = word.isEmpty ? nil : word
        save()
        return true
    }

    func resolve(_ query: String) -> (project: PinnedSearchFolder, rest: String?)? {
        guard !query.isEmpty else { return nil }
        let word = query.prefix { !$0.isWhitespace }
        guard !word.isEmpty, let project = folders.first(where: { $0.keyword?.lowercased() == word.lowercased() }) else { return nil }
        let rest = query.dropFirst(word.count)
        return (project, rest.isEmpty ? nil : String(rest.drop(while: \.isWhitespace)))
    }

    private func save() {
        if let data = try? JSONEncoder().encode(folders) { defaults?.set(data, forKey: Self.key) }
    }
}
