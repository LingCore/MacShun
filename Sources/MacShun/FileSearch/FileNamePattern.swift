// SPDX-License-Identifier: MIT

import Foundation

/// 只匹配文件名和访达显示名。模式在解析查询时准备，不将用户输入拼进正则表达式。
struct FileNamePattern: Equatable {
    private enum Mode { case prefix, suffix, exact, contains, glob }
    private let mode: Mode
    private var bytes: [UInt8]
    private var characters: [Character]?
    private let head: Int
    private let tail: Int
    let excluded: Bool
    let highlights: [String]

    func workerCopy() -> Self {
        var copy = self
        copy.bytes = bytes.withUnsafeBufferPointer { Array($0) }
        copy.characters = characters?.withUnsafeBufferPointer { Array($0) }
        return copy
    }

    init?(_ token: String, excluded: Bool) {
        let anchoredStart = token.hasPrefix("^")
        let anchoredEnd = token.hasSuffix("$")
        let text = token.dropFirst(anchoredStart ? 1 : 0).dropLast(anchoredEnd ? 1 : 0)
        guard !text.isEmpty, text != "*." else { return nil }
        let pattern = Array(text.utf8)
        let wildcard: (UInt8) -> Bool = { $0 == 42 || $0 == 63 }
        if let start = pattern.firstIndex(where: wildcard), let end = pattern.lastIndex(where: wildcard) {
            head = start
            tail = pattern.count - end - 1
            if start == 0, end == pattern.count - 1, pattern.count > 2,
               pattern[start] == 42, pattern[end] == 42,
               !pattern[1..<end].contains(where: wildcard) {
                mode = .contains
                bytes = Array(pattern[1..<end])
            } else {
                mode = .glob
                bytes = pattern
            }
            characters = pattern.contains(63) ? Array(text) : nil
        } else {
            guard anchoredStart || anchoredEnd else { return nil }
            mode = anchoredStart && anchoredEnd ? .exact : anchoredStart ? .prefix : .suffix
            head = 0
            tail = 0
            bytes = pattern
            characters = nil
        }
        self.excluded = excluded
        highlights = excluded ? [] : text.split { $0 == "*" || $0 == "?" }.map(String.init)
    }

    func matches(_ name: UnsafeBufferPointer<UInt8>) -> Bool {
        switch mode {
        case .prefix: return name.starts(with: bytes)
        case .suffix: return name.count >= bytes.count && name.suffix(bytes.count).elementsEqual(bytes)
        case .exact: return name.elementsEqual(bytes)
        case .contains: return FileMatcher.find(bytes, in: name) != nil
        case .glob:
            guard name.count >= head + tail,
                  head == 0 || name.starts(with: bytes.prefix(head)),
                  tail == 0 || name.suffix(tail).elementsEqual(bytes.suffix(tail)) else { return false }
            // 中文、组合字符和表情也只算一个问号。纯 ASCII 和不含问号的模式直接走字节。
            if let characters, !name.allSatisfy({ $0 < 128 }) {
                let input = Array(String(decoding: name, as: UTF8.self))
                return input.withUnsafeBufferPointer { Self.glob($0, pattern: characters, star: "*", single: "?") }
            }
            return Self.glob(name, pattern: bytes, star: 42, single: 63)
        }
    }

    private static func glob<T: Equatable>(_ name: UnsafeBufferPointer<T>, pattern: [T], star: T, single: T) -> Bool {
        var i = 0, j = 0, lastStar = -1, consumed = 0
        while i < name.count {
            if j < pattern.count && pattern[j] == star {
                lastStar = j
                consumed = i
                j += 1
            } else if j < pattern.count && (pattern[j] == single || pattern[j] == name[i]) {
                i += 1
                j += 1
            } else if lastStar >= 0 {
                consumed += 1
                i = consumed
                j = lastStar + 1
            } else { return false }
        }
        while j < pattern.count && pattern[j] == star { j += 1 }
        return j == pattern.count
    }
}

/// 复用面板的文件类型定义；同一查询里用逗号并列的类型取并集。
struct FileTypeKeywords: Equatable {
    private var files = false
    private var folders = false
    private var apps = false
    private var suffixes = Set<UInt64>()
    private var longSuffixes = Set<String>()

    var isEmpty: Bool { !files && !apps && !folders && suffixes.isEmpty && longSuffixes.isEmpty }
    var acceptsDocuments: Bool { isEmpty || files || !suffixes.isEmpty || !longSuffixes.isEmpty }

    // 文件名及内置扩展名不含 NUL。常见扩展名可完整打包到 8 字节，不需要逐条分配字符串。
    private mutating func include(_ kind: FileSearchKind) {
        for ext in kind.extensions {
            if ext.utf8.count <= 8 { suffixes.insert(ext.utf8.reduce(0) { ($0 << 8) | UInt64($1) }) }
            else { longSuffixes.insert(ext) }
        }
    }

    mutating func consume(_ text: String) -> Bool {
        guard text.hasPrefix(":") || text.hasSuffix(":") else { return false }
        let names = text.hasPrefix(":") ? text.dropFirst() : text.dropLast()
        var next = self
        for name in names.split(separator: ",", omittingEmptySubsequences: false) {
            let word = String(name)
            switch Self.aliases[word] ?? word {
            case "file", "files": next.files = true
            case "folder", "folders": next.folders = true
            case "app", "apps": next.apps = true
            case "documents", "docs": next.include(.documents)
            case "pdf": next.include(.pdf)
            case "pictures", "images": next.include(.images)
            case "video", "videos": next.include(.video)
            case "audio": next.include(.audio)
            case "archives": next.include(.archives)
            case "code": next.include(.code)
            default: return false
            }
        }
        self = next
        return true
    }

    func accepts(_ name: UnsafeBufferPointer<UInt8>, isDirectory: Bool) -> Bool {
        if isDirectory {
            if name.count > 4 && FileMatcher.asciiFoldedSuffixEqual(name, suffix: FileMatcher.appSuffixBytes) {
                return apps || files
            }
            return folders
        }
        if files { return true }
        if suffixes.isEmpty && longSuffixes.isEmpty { return false }
        guard let dot = name.lastIndex(of: 46), dot > 0, dot < name.count - 1 else { return false }
        let extStart = dot + 1
        let extLen = name.count - extStart
        if extLen <= 8 {
            var packed: UInt64 = 0
            for i in extStart..<name.count {
                let b = name[i]
                let lb = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                packed = (packed << 8) | UInt64(lb)
            }
            return suffixes.contains(packed)
        }
        guard !longSuffixes.isEmpty else { return false }
        var lower = [UInt8](repeating: 0, count: extLen)
        for i in 0..<extLen {
            let b = name[extStart + i]
            lower[i] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
        }
        return longSuffixes.contains(String(decoding: lower, as: UTF8.self))
    }
}
