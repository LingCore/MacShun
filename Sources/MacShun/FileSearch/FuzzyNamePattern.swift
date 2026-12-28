// SPDX-License-Identifier: MIT

import Foundation

/// 显式的 fz: / fuzzy:。按原名或访达显示名顺序跳字，不改变普通词的拼音与包含匹配。
struct FuzzyNamePattern: Equatable {
    let excluded: Bool
    let requiredMask: UInt64
    private var bytes: [UInt8]
    private var characters: [Character]
    private let ascii: Bool
    private var prefixLengths: [UInt16]

    init?(_ token: String, excluded: Bool) {
        let word: Substring
        if token.hasPrefix("fz:") { word = token.dropFirst(3) }
        else if token.hasPrefix("fuzzy:") { word = token.dropFirst(6) }
        else { return nil }
        guard !word.isEmpty else { return nil }
        self.excluded = excluded
        // 索引中名字的字节长度是 UInt16。超长词保持“永不匹配”，避免截断成另一个查询。
        guard word.utf8.count <= Int(UInt16.max) else {
            bytes = []
            characters = []
            prefixLengths = []
            ascii = true
            requiredMask = excluded ? 0 : .max
            return
        }
        bytes = Array(word.utf8)
        characters = Array(word)
        ascii = bytes.count == characters.count
        requiredMask = excluded ? 0 : FolderEntries.charMask(bytes)

        // 连续命中用 KMP。查询只建一次前缀表，扫描名字时无需再分配。ASCII 字符与字节一一对应。
        var lengths = [UInt16](repeating: 0, count: characters.count)
        var matched = 0
        for i in characters.indices.dropFirst() {
            while matched > 0, characters[i] != characters[matched] { matched = Int(lengths[matched - 1]) }
            if characters[i] == characters[matched] { matched += 1 }
            lengths[i] = UInt16(matched)
        }
        prefixLengths = lengths
    }

    func workerCopy() -> Self {
        var copy = self
        copy.bytes = bytes.withUnsafeBufferPointer { Array($0) }
        copy.characters = characters.withUnsafeBufferPointer { Array($0) }
        copy.prefixLengths = prefixLengths.withUnsafeBufferPointer { Array($0) }
        return copy
    }

    func score(_ name: UnsafeBufferPointer<UInt8>) -> Double? {
        score(name, needsASCIIFold: false)
    }

    func score(_ name: UnsafeBufferPointer<UInt8>, needsASCIIFold: Bool) -> Double? {
        guard !bytes.isEmpty, name.count >= bytes.count else { return nil }
        if ascii {
            // 字节顺序都对不上时也不可能匹配字符。在线折 ASCII 大小写，跳过额外预扫描与临时拷贝；
            // 只对极少数真正命中的混合名称复核组合字符。
            let result = needsASCIIFold
                ? matchASCIIFolded(name)
                : match(name, pattern: bytes, mark: { _ in })
            guard let result else { return nil }
            if name.allSatisfy({ $0 < 128 }) { return result }
        } else {
            let b0 = bytes[0]
            if needsASCIIFold && b0 >= 0x61 && b0 <= 0x7A {
                if !name.contains(b0) && !name.contains(b0 ^ 0x20) { return nil }
            } else if !name.contains(b0) {
                return nil
            }
        }
        let decoded = String(decoding: name, as: UTF8.self)
        let input = Array(needsASCIIFold ? decoded.lowercased() : decoded)
        return input.withUnsafeBufferPointer { match($0, pattern: characters, mark: { _ in }) }
    }

    @inline(__always)
    private func matchASCIIFolded(_ name: UnsafeBufferPointer<UInt8>) -> Double? {
        let pCount = bytes.count
        guard name.count >= pCount else { return nil }
        var matched = 0
        var target = bytes[0]
        for end in 0..<name.count {
            let raw = name[end]
            let b = (raw >= 0x41 && raw <= 0x5A) ? (raw | 0x20) : raw
            guard b == target else { continue }
            matched += 1
            if matched < pCount {
                target = bytes[matched]
                continue
            }
            let earliest = end + 1 - pCount
            var run = 0
            for i in earliest..<name.count {
                let r = name[i]
                let lb = (r >= 0x41 && r <= 0x5A) ? (r | 0x20) : r
                while run > 0, lb != bytes[run] { run = Int(prefixLengths[run - 1]) }
                if lb == bytes[run] { run += 1 }
                if run == pCount {
                    let start = i + 1 - run
                    if name.count == run { return 28 }
                    return start == 0 ? 24 : 20
                }
            }
            for start in stride(from: end, through: 0, by: -1) {
                let r = name[start]
                let lb = (r >= 0x41 && r <= 0x5A) ? (r | 0x20) : r
                guard lb == bytes[matched - 1] else { continue }
                matched -= 1
                if matched == 0 {
                    let span = end - start + 1
                    return 14 * Double(pCount) / Double(span) + 4 / Double(start + 1)
                }
            }
        }
        return nil
    }

    /// 在实际显示的原文上取范围。归一化后字符数改变时放弃标记，不能拿折叠后的索引切原文。
    func ranges(in name: String) -> [Range<String.Index>] {
        guard !excluded, !bytes.isEmpty else { return [] }
        let folded = Array(SearchPathNormalization.key(name).lowercased())
        var indices = Array(name.indices)
        guard folded.count == indices.count else { return [] }
        indices.append(name.endIndex)
        var found: [Range<String.Index>] = []
        let score = folded.withUnsafeBufferPointer { input in
            match(input, pattern: characters) { i in found.append(indices[i]..<indices[i + 1]) }
        }
        return score == nil ? [] : found.reversed()
    }

    /// 向前找最早结束的位置。优先连续命中，否则从结束处反向收紧，不构建长度乘积的评分表。
    /// 直接、连续的匹配优先，其余按间距与起点加分。搜索和高亮使用相同的位置。
    private func match<T: Equatable>(_ name: UnsafeBufferPointer<T>, pattern: [T],
                                     mark: (Int) -> Void) -> Double? {
        guard name.count >= pattern.count else { return nil }
        var matched = 0
        for end in name.indices where name[end] == pattern[matched] {
            matched += 1
            guard matched == pattern.count else { continue }
            // 连续命中最早只能在这里结束。名字前面即使也有零散的字母，仍高亮后面的完整词。
            let earliest = end + 1 - pattern.count
            var run = 0
            for i in earliest..<name.count {
                while run > 0, name[i] != pattern[run] { run = Int(prefixLengths[run - 1]) }
                if name[i] == pattern[run] { run += 1 }
                if run == pattern.count {
                    let start = i + 1 - run
                    for index in (start...i).reversed() { mark(index) }
                    if name.count == run { return 28 }
                    return start == 0 ? 24 : 20
                }
            }
            for start in stride(from: end, through: 0, by: -1) where name[start] == pattern[matched - 1] {
                mark(start)
                matched -= 1
                guard matched == 0 else { continue }
                let span = end - start + 1
                return 14 * Double(pattern.count) / Double(span) + 4 / Double(start + 1)
            }
        }
        return nil
    }
}
