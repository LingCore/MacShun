// SPDX-License-Identifier: MIT

import Foundation

/// 文件名和全文共用的过滤条件，只在当前查询中生效。
struct FileSearchFilters: Equatable {
    struct SuffixSpec: Equatable {
        let bloomMask: UInt64
        let extLength: UInt8
        let extHash: UInt8
    }

    private(set) var suffixes: [[UInt8]] = []
    private(set) var suffixSpecs: [SuffixSpec] = []
    private(set) var excluded: [[UInt8]] = []
    private var sizes: [ClosedRange<Int64>] = []
    private var modified: [Range<Double>] = []
    private(set) var patterns: [FileNamePattern] = []
    private(set) var types = FileTypeKeywords()
    private(set) var fuzzy: [FuzzyNamePattern] = []
    private(set) var requiredFuzzyMask: UInt64 = 0
    private(set) var fitsQueryCache = true

    var needsMetadata: Bool { !sizes.isEmpty || !modified.isEmpty }
    var hasNameConstraint: Bool { !suffixes.isEmpty || patterns.contains { !$0.excluded } || fuzzy.contains { !$0.excluded } }
    var filtersNames: Bool { !suffixes.isEmpty || !excluded.isEmpty || !patterns.isEmpty || !types.isEmpty || !fuzzy.isEmpty }
    var isEmpty: Bool { !filtersNames && !needsMetadata }

    /// 为并发工作线程复制所有内部数组存储，避免扫描期跨核争用共享引用计数。
    func workerCopy() -> Self {
        var copy = self
        copy.suffixes = suffixes.map { $0.withUnsafeBufferPointer { Array($0) } }
        copy.suffixSpecs = suffixSpecs.withUnsafeBufferPointer { Array($0) }
        copy.excluded = excluded.map { $0.withUnsafeBufferPointer { Array($0) } }
        copy.patterns = patterns.map { $0.workerCopy() }
        copy.fuzzy = fuzzy.map { $0.workerCopy() }
        return copy
    }

    @inline(__always)
    func matchesExtBloom(_ bloom: UInt64) -> Bool {
        guard !suffixSpecs.isEmpty else { return true }
        for spec in suffixSpecs where (bloom & spec.bloomMask) == spec.bloomMask {
            return true
        }
        return false
    }

    /// 在接触文件名 bytes 前仅凭 12 字节 Item 中的 extLength/extHash 淘汰不匹配扩展名。
    @inline(__always)
    func quickAcceptsExtension(extLength: UInt8, extHash: UInt8, isDirectory: Bool) -> Bool {
        guard !suffixSpecs.isEmpty else { return true }
        guard !isDirectory else { return false }
        for spec in suffixSpecs {
            if spec.extLength == 0 || (extLength == spec.extLength && extHash == spec.extHash) {
                return true
            }
        }
        return false
    }

    struct Token: Equatable {
        let text: String
        let isQuoted: Bool
    }

    /// 按空白拆词，同时保留成对引号内的字面量（跳过内部空格拆分与过滤器解析）。
    /// 未闭合的孤立引号/撇号（如 `James'`）按普通字符保留。
    static func tokenize(_ text: String, onPipe: ((Range<String.Index>) -> Void)? = nil) -> [Token] {
        let pairs: [Character: Character] = ["\"": "\"", "'": "'", "“": "”", "‘": "’"]
        var tokens: [Token] = []
        var i = text.startIndex
        while i < text.endIndex {
            while i < text.endIndex, text[i].isWhitespace { i = text.index(after: i) }
            guard i < text.endIndex else { break }
            let ch = text[i]
            if let closer = pairs[ch] {
                let contentStart = text.index(after: i)
                if let closeIdx = text[contentStart...].firstIndex(of: closer),
                   closeIdx > contentStart,
                   text.index(after: closeIdx) == text.endIndex || text[text.index(after: closeIdx)].isWhitespace {
                    tokens.append(Token(text: String(text[contentStart..<closeIdx]), isQuoted: true))
                    i = text.index(after: closeIdx)
                    continue
                }
            }
            let start = i
            while i < text.endIndex, !text[i].isWhitespace { i = text.index(after: i) }
            let word = text[start..<i]
            if word == "|" { onPipe?(start..<i) }
            tokens.append(Token(text: String(word), isQuoted: false))
        }
        return tokens
    }

    /// 仅单独成词的竖线表示“或”。带引号的短语和扩展名列表都原样留给各分支解析。
    static func alternatives(_ text: String) -> [String] {
        guard text.contains("|") else { return [] }
        var start = text.startIndex
        var parts: [String] = []
        _ = tokenize(text) { separator in
            parts.append(String(text[start..<separator.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines))
            start = separator.upperBound
        }
        guard !parts.isEmpty else { return [] }
        parts.append(String(text[start...]).trimmingCharacters(in: .whitespacesAndNewlines))
        guard !parts.contains(where: \.isEmpty) else { return [] }
        var seen = Set<String>()
        let distinct = parts.filter { seen.insert($0).inserted }
        // 每个独立条件可能占用一个全文索引游标。超长粘贴退回普通查询，避免同时打开过多游标。
        return distinct.count <= 32 ? distinct : []
    }

    /// 未识别或未写完整的条件保留为普通文字。没有条件时保留原来的空格，供全名精确匹配。
    static func parse(_ text: String, literal: Bool) -> (words: String, filters: Self) {
        let parsed = parseTokens(text, literal: literal)
        return (parsed.words, parsed.filters)
    }

    static func parseTokens(_ text: String, literal: Bool) -> (words: String, tokens: [Token], filters: Self) {
        var filters = Self()
        if literal {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let tokens = trimmed.isEmpty ? [] : [Token(text: trimmed, isQuoted: true)]
            return (text, tokens, filters)
        }
        let rawTokens = tokenize(text)
        let hasFilterTrigger = rawTokens.contains { token in
            !token.isQuoted && (token.text.hasPrefix("!") || token.text.hasPrefix("^") || token.text.hasSuffix("$")
                || token.text.contains("*") || token.text.contains("?") || token.text.contains(":"))
        }
        guard hasFilterTrigger else {
            let words = rawTokens.contains(where: \.isQuoted) ? rawTokens.map(\.text).joined(separator: " ") : text
            return (words, rawTokens, filters)
        }
        filters.fitsQueryCache = text.utf8.count <= 1024
        var kept: [Token] = []
        for token in rawTokens {
            if token.isQuoted {
                kept.append(token)
                continue
            }
            let folded = token.text.precomposedStringWithCanonicalMapping.lowercased()
            let excluded = folded.hasPrefix("!") && folded.count > 1
            let value = excluded ? String(folded.dropFirst()) : folded
            if let pattern = FuzzyNamePattern(value, excluded: excluded) {
                filters.fuzzy.append(pattern)
                filters.requiredFuzzyMask |= pattern.requiredMask
                continue
            }
            if excluded {
                if let pattern = FileNamePattern(value, excluded: true) { filters.patterns.append(pattern) }
                else { filters.excluded.append(Array(value.utf8)) }
                continue
            }
            if folded.hasPrefix("size:"), let size = sizeRange(folded.dropFirst(5)) {
                filters.sizes.append(size)
                continue
            }
            if folded.hasPrefix("dm:"), let range = FileSearchDate.range(folded.dropFirst(3)) {
                filters.modified.append(range)
                continue
            }
            if filters.types.consume(folded) { continue }
            let extensions: [Substring]
            if folded.hasPrefix("*."), validExtension(folded.dropFirst(2)) {
                extensions = [folded.dropFirst(2)]
            } else if folded.hasPrefix("ext:") {
                extensions = folded.dropFirst(4).split(omittingEmptySubsequences: false) { $0 == "," || $0 == "|" }
                guard extensions.allSatisfy(validExtension) else { kept.append(token); continue }
            } else {
                if let pattern = FileNamePattern(folded, excluded: false) { filters.patterns.append(pattern) }
                else { kept.append(token) }
                continue
            }
            for ext in extensions {
                let suffix = Array(("." + ext).utf8)
                if !filters.suffixes.contains(suffix) {
                    filters.suffixes.append(suffix)
                    // 取最后一个点号之后的片段计算目录 bloom 与条目 extHash（兼容 .tar.gz 等多段后缀）。
                    if let lastDot = suffix.lastIndex(of: 0x2E) {
                        let tail = suffix[(lastDot + 1)...]
                        if tail.count > 0 && tail.count <= 255 {
                            let (hash, bloom) = tail.withUnsafeBufferPointer {
                                (FolderEntries.extensionHash($0), FolderEntries.extensionBloom($0))
                            }
                            filters.suffixSpecs.append(SuffixSpec(bloomMask: bloom, extLength: UInt8(tail.count), extHash: hash))
                        } else {
                            filters.suffixSpecs.append(SuffixSpec(bloomMask: 0, extLength: 0, extHash: 0))
                        }
                    }
                }
            }
        }
        let words = filters.isEmpty && !rawTokens.contains(where: \.isQuoted) ? text : kept.map(\.text).joined(separator: " ")
        return (words, kept, filters)
    }

    func accepts(_ metadata: FileSearchMetadata?) -> Bool {
        if !modified.isEmpty {
            guard let metadata, modified.allSatisfy({ $0.contains(metadata.modified) }) else { return false }
        }
        return sizes.isEmpty || metadata?.size.map { size in sizes.allSatisfy { $0.contains(size) } } == true
    }

    private static func sizeRange(_ expression: Substring) -> ClosedRange<Int64>? {
        // 与 Win 顺相同，大小档的上界不包含在内，显式范围的两端则都包含。
        switch expression {
        case "empty": return 0...0
        case "tiny": return 0...10_239
        case "small": return 10_240...102_399
        case "medium": return 102_400...1_048_575
        case "large": return 1_048_576...16_777_215
        case "huge": return 16_777_216...134_217_727
        case "gigantic": return 134_217_728...Int64.max
        default: break
        }
        if let dots = expression.range(of: "..") {
            guard let lower = comparisonRange(expression[..<dots.lowerBound], forced: ">=")?.lowerBound,
                  let upper = comparisonRange(expression[dots.upperBound...], forced: "<=")?.upperBound,
                  lower <= upper else { return nil }
            return lower...upper
        }
        return comparisonRange(expression)
    }

    private static func comparisonRange(_ expression: Substring, forced: String? = nil) -> ClosedRange<Int64>? {
        let comparisons = [">=", "<=", ">", "<", "="]
        let prefix = comparisons.first { expression.hasPrefix($0) }
        guard forced == nil || prefix == nil else { return nil }
        let comparison = forced ?? prefix ?? "="
        let value = expression.dropFirst(prefix?.count ?? 0)
        let units: [(String, Double)] = [("kb", 1_024), ("mb", 1_048_576), ("gb", 1_073_741_824), ("tb", 1_099_511_627_776), ("b", 1)]
        let unit = units.first { value.hasSuffix($0.0) }
        guard let quantity = Double(value.dropLast(unit?.0.count ?? 0)), quantity >= 0 else { return nil }
        let bytes = quantity * (unit?.1 ?? 1)
        guard bytes < Double(Int64.max), bytes.isFinite else { return nil }
        switch comparison {
        case ">=": return Int64(ceil(bytes)) ... Int64.max
        case ">": return Int64(floor(bytes)) + 1 ... Int64.max
        case "<=": return 0 ... Int64(floor(bytes))
        case "<": return bytes > 0 ? 0 ... Int64(ceil(bytes)) - 1 : -1 ... -1
        default: return bytes.rounded(.towardZero) == bytes ? Int64(bytes) ... Int64(bytes) : -1 ... -1
        }
    }

    private static func validExtension(_ ext: Substring) -> Bool {
        !ext.isEmpty && ext.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && part.allSatisfy { $0.isLetter || $0.isNumber || "_+-".contains($0) }
        }
    }

    @inline(__always)
    private static func hasASCIIUppercase(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        for b in bytes where b >= 0x41 && b <= 0x5A { return true }
        return false
    }

    @inline(__always)
    private static func withFoldedASCII<R>(_ bytes: UnsafeBufferPointer<UInt8>, needsFold: Bool,
                                           _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        guard needsFold && hasASCIIUppercase(bytes) else { return body(bytes) }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: bytes.count) { tmp in
            for i in 0..<bytes.count {
                let b = bytes[i]
                tmp[i] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
            }
            return body(UnsafeBufferPointer(tmp))
        }
    }

    func nameBonus(_ name: UnsafeBufferPointer<UInt8>, display: UnsafeBufferPointer<UInt8>? = nil,
                   isDirectory: Bool, needsASCIIFold: Bool = true, displayNeedsASCIIFold: Bool = true) -> Double? {
        if !suffixes.isEmpty {
            guard !isDirectory, suffixes.contains(where: { name.count > $0.count && FileMatcher.asciiFoldedSuffixEqual(name, suffix: $0) })
            else { return nil }
        }
        if !types.isEmpty && !types.accepts(name, isDirectory: isDirectory) { return nil }
        if !excluded.isEmpty {
            for word in excluded {
                if FileMatcher.findFolded(word, in: name) != nil { return nil }
                if let display, FileMatcher.findFolded(word, in: display) != nil { return nil }
            }
        }
        if patterns.isEmpty && fuzzy.isEmpty { return 0 }
        // 仅含模糊条件时由 FuzzyNamePattern 原地折叠 ASCII 大小写，零额外扫描与临时缓冲拷贝。
        if patterns.isEmpty {
            var bonus = 0.0
            for pattern in fuzzy {
                let nameScore = pattern.score(name, needsASCIIFold: needsASCIIFold) ?? 0
                let dispScore = display.flatMap { pattern.score($0, needsASCIIFold: displayNeedsASCIIFold) } ?? 0
                let score = max(nameScore, dispScore)
                if (score > 0) == pattern.excluded { return nil }
                bonus += score
            }
            return bonus
        }
        return Self.withFoldedASCII(name, needsFold: needsASCIIFold) { foldedName in
            func eval(_ foldedDisplay: UnsafeBufferPointer<UInt8>?) -> Double? {
                for pattern in patterns {
                    let matches = pattern.matches(foldedName) || foldedDisplay.map(pattern.matches) == true
                    if matches == pattern.excluded { return nil }
                }
                var bonus = 0.0
                for pattern in fuzzy {
                    let score = max(pattern.score(foldedName) ?? 0, foldedDisplay.flatMap { pattern.score($0) } ?? 0)
                    if (score > 0) == pattern.excluded { return nil }
                    bonus += score
                }
                return bonus
            }
            if let display {
                return Self.withFoldedASCII(display, needsFold: displayNeedsASCIIFold) { eval($0) }
            }
            return eval(nil)
        }
    }

    /// 或查询的高亮只取当前行适用的名称、类型和属性条件，访达显示名也可命中。
    func accepts(_ result: FileSearchResult) -> Bool {
        guard result.metadata == nil || accepts(result.metadata) else { return false }
        guard filtersNames else { return true }
        let file = (result.path as NSString).lastPathComponent
        let raw = SearchPathNormalization.key(file).lowercased()
        let shown = SearchPathNormalization.key(result.name).lowercased()
        return Array(raw.utf8).withUnsafeBufferPointer { name in
            if shown != raw {
                return Array(shown.utf8).withUnsafeBufferPointer {
                    nameBonus(name, display: $0, isDirectory: result.isDirectory) != nil
                }
            }
            let hasStem = result.isDirectory && !result.canSearchInside && raw.hasSuffix(".app") && name.count > 4
            let label = hasStem ? UnsafeBufferPointer(rebasing: name.dropLast(4)) : nil
            return nameBonus(name, display: label, isDirectory: result.isDirectory) != nil
        }
    }

    func accepts(fileAt path: String) -> Bool {
        guard filtersNames else { return true }
        let name = (path as NSString).lastPathComponent.precomposedStringWithCanonicalMapping.lowercased()
        return Array(name.utf8).withUnsafeBufferPointer { nameBonus($0, isDirectory: false) != nil }
    }
}
