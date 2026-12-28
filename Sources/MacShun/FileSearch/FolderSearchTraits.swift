// SPDX-License-Identifier: MIT

import Foundation

/// 一次收录、多次搜索。4 字节放在 FolderEntries 已有的对齐空间内，不另外保存小写路径。
struct FolderSearchTraits {
    private let bits: UInt32
    private static let hidden: UInt32 = 1 << 4
    private static let unicode: UInt32 = 1 << 5

    init() { bits = 0 }

    init(_ path: String) {
        var mask: UInt32 = 0
        var levels: UInt32 = 0
        var slash = false
        for byte in path.utf8 {
            if byte == 0x2F { levels += 1 }
            if slash && byte == 0x2E { mask |= Self.hidden }
            if byte >= 0x80 { mask |= Self.unicode }
            let letter = (byte | 0x20) &- 0x61
            if letter < 26 { mask |= 1 << (6 + UInt32(letter)) }
            slash = byte == 0x2F
        }
        // 现有排名对深度的扣分在第 12 层封顶。
        bits = mask | min(12, levels)
    }

    var depth: Int { Int(bits & 15) }
    var insideDotFolder: Bool { bits & Self.hidden != 0 }
    var isASCII: Bool { bits & Self.unicode == 0 }
    var letters: UInt32 { bits >> 6 }
}

/// 目录词仅在“目录 + 文件名”混合查询中使用。别名及字符掩码每次查询只准备一次。
struct FolderSearchWords {
    private struct Word {
        let text: String
        let ascii: [UInt8]?
        let letters: UInt32
        let alias: String?
        let aliasBytes: [UInt8]?

        init(_ term: FileMatcher.Term) {
            text = term.text
            ascii = term.isASCII ? term.bytes : nil
            letters = UInt32(truncatingIfNeeded: term.asciiCharMask) & 0x03ff_ffff
            alias = FileMatcher.folderAliases[term.text]
            aliasBytes = alias.map { Array($0.utf8) }
        }
    }

    private let words: [Word]
    let asksForDotName: Bool
    var isEmpty: Bool { words.isEmpty }

    /// 零分配快速判断：仅凭 8 字节 `FolderSearchTraits` 即可排除此目录时，避免在热循环中触碰路径 String 或复制目录条目。
    @inline(__always)
    func cannotMatchFolder(_ traits: FolderSearchTraits) -> Bool {
        guard !words.isEmpty else { return true }
        guard traits.isASCII && traits.depth > 0 else { return false }
        let mask = traits.letters
        for word in words {
            if word.alias != nil { return false }
            if word.ascii != nil && (word.letters & mask) == word.letters { return false }
        }
        return true
    }

    init(_ query: FileMatcher.Query) {
        words = query.usesFolderWords ? query.terms.map(Word.init) : []
        asksForDotName = query.terms.contains { $0.bytes.first == 0x2E }
            || query.folders.contains { forms in forms.contains { $0.hasPrefix(".") } }
    }

    /// 全未命中与“不启用目录词”语义相同。只有首个词命中后才分配数组。
    func matches(_ path: String, traits: FolderSearchTraits) -> [Bool] {
        if words.isEmpty { return [] }
        var result: [Bool] = []
        if traits.isASCII {
            let mask = traits.letters
            guard words.contains(where: { $0.alias != nil || ($0.ascii != nil && $0.letters & mask == $0.letters) }) else { return [] }
            if let matches = path.utf8.withContiguousStorageIfAvailable({ bytes in
                for (i, word) in words.enumerated() {
                    let direct = word.letters & mask == word.letters && word.ascii.map { Self.contains($0, in: bytes, component: false) } == true
                    if direct || word.aliasBytes.map({ Self.contains($0, in: bytes, component: true) }) == true {
                        if result.isEmpty { result = [Bool](repeating: false, count: words.count) }
                        result[i] = true
                    }
                }
                return result
            }) { return matches }
        }
        let folded = FolderEntries.matchForm(path, isASCII: traits.isASCII)
        for (i, word) in words.enumerated() {
            if folded.contains(word.text) || word.alias.map({ folded.split(separator: "/").contains(Substring($0)) }) == true {
                if result.isEmpty { result = [Bool](repeating: false, count: words.count) }
                result[i] = true
            }
        }
        return result
    }

    /// 已经确认整个路径是 ASCII，逐字节折叠大小写。访达别名只匹配完整的目录名。
    private static func contains(_ term: [UInt8], in path: UnsafeBufferPointer<UInt8>, component: Bool) -> Bool {
        guard !term.isEmpty, path.count >= term.count else { return term.isEmpty }
        for start in 0...(path.count - term.count) {
            if component && start > 0 && path[start - 1] != 0x2F { continue }
            var i = 0
            while i < term.count {
                let c = path[start + i]
                guard (c >= 65 && c <= 90 ? c + 32 : c) == term[i] else { break }
                i += 1
            }
            if i == term.count, !component || start + i == path.count || path[start + i] == 0x2F { return true }
        }
        return false
    }
}
