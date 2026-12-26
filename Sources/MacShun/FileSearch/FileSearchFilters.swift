// SPDX-License-Identifier: MIT

import Foundation

/// 文件名和全文共用的过滤条件，只在当前查询中生效。
struct FileSearchFilters: Equatable {
    private(set) var suffixes: [[UInt8]] = []
    private(set) var excluded: [[UInt8]] = []
    private var sizes: [ClosedRange<Int64>] = []
    private var modifiedSince: Double?

    var needsMetadata: Bool { !sizes.isEmpty || modifiedSince != nil }
    var isEmpty: Bool { suffixes.isEmpty && excluded.isEmpty && !needsMetadata }

    struct Token: Equatable {
        let text: String
        let isQuoted: Bool
    }

    /// 按空白拆词，同时保留成对引号内的字面量（跳过内部空格拆分与过滤器解析）。
    /// 未闭合的孤立引号/撇号（如 `James'`）按普通字符保留。
    static func tokenize(_ text: String) -> [Token] {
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
            tokens.append(Token(text: String(text[start..<i]), isQuoted: false))
        }
        return tokens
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
        let hasFilterTrigger = rawTokens.contains { !$0.isQuoted && ($0.text.contains("!") || $0.text.contains("*.") || $0.text.contains(":")) }
        guard hasFilterTrigger else {
            let words = rawTokens.contains(where: \.isQuoted) ? rawTokens.map(\.text).joined(separator: " ") : text
            return (words, rawTokens, filters)
        }
        var kept: [Token] = []
        for token in rawTokens {
            if token.isQuoted {
                kept.append(token)
                continue
            }
            let folded = token.text.precomposedStringWithCanonicalMapping.lowercased()
            if folded.hasPrefix("!"), folded.count > 1 {
                filters.excluded.append(Array(folded.dropFirst().utf8))
                continue
            }
            if folded.hasPrefix("size:"), let size = sizeRange(folded.dropFirst(5)) {
                filters.sizes.append(size)
                continue
            }
            if folded.hasPrefix("dm:"), let since = modificationStart(folded.dropFirst(3)) {
                filters.modifiedSince = max(filters.modifiedSince ?? since, since)
                continue
            }
            let extensions: [Substring]
            if folded.hasPrefix("*.") {
                extensions = [folded.dropFirst(2)]
            } else if folded.hasPrefix("ext:") {
                extensions = folded.dropFirst(4).split(separator: ",", omittingEmptySubsequences: false)
            } else {
                kept.append(token)
                continue
            }
            guard !extensions.isEmpty, extensions.allSatisfy(validExtension) else { kept.append(token); continue }
            for ext in extensions {
                let suffix = Array(("." + ext).utf8)
                if !filters.suffixes.contains(suffix) { filters.suffixes.append(suffix) }
            }
        }
        let words = filters.isEmpty && !rawTokens.contains(where: \.isQuoted) ? text : kept.map(\.text).joined(separator: " ")
        return (words, kept, filters)
    }

    func accepts(_ metadata: FileSearchMetadata?) -> Bool {
        if let modifiedSince, metadata.map({ $0.modified >= modifiedSince }) != true { return false }
        return sizes.isEmpty || metadata?.size.map { size in sizes.allSatisfy { $0.contains(size) } } == true
    }

    private static func sizeRange(_ expression: Substring) -> ClosedRange<Int64>? {
        let comparisons = [">=", "<=", ">", "<", "="]
        let comparison = comparisons.first { expression.hasPrefix($0) } ?? "="
        let value = expression.dropFirst(expression.hasPrefix(comparison) ? comparison.count : 0)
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

    private static func modificationStart(_ expression: Substring) -> Double? {
        let now = Date()
        switch expression {
        case "today": return FileSearchModified.today.since(now)
        case "thisyear": return FileSearchModified.year.since(now)
        default:
            guard expression.last == "d", let days = Int(expression.dropLast()), (1 ... 36_500).contains(days) else { return nil }
            return Calendar.current.date(byAdding: .day, value: -days, to: now)?.timeIntervalSince1970
        }
    }

    private static func validExtension(_ ext: Substring) -> Bool {
        !ext.isEmpty && ext.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && part.allSatisfy { $0.isLetter || $0.isNumber || "_+-".contains($0) }
        }
    }

    func accepts(_ name: UnsafeBufferPointer<UInt8>, display: UnsafeBufferPointer<UInt8>? = nil, isDirectory: Bool) -> Bool {
        if !suffixes.isEmpty {
            guard !isDirectory, suffixes.contains(where: { name.count > $0.count && name.suffix($0.count).elementsEqual($0) })
            else { return false }
        }
        return !excluded.contains { word in
            FileMatcher.find(word, in: name) != nil || display.map { FileMatcher.find(word, in: $0) != nil } == true
        }
    }

    func accepts(fileAt path: String) -> Bool {
        guard !suffixes.isEmpty || !excluded.isEmpty else { return true }
        let name = (path as NSString).lastPathComponent.precomposedStringWithCanonicalMapping.lowercased()
        return Array(name.utf8).withUnsafeBufferPointer { accepts($0, isDirectory: false) }
    }
}
