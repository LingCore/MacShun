// SPDX-License-Identifier: MIT

import AppKit
import Foundation
import SwiftUI

/// 搜索关键词命中定位与高亮（移植自 Win顺 `MarkPlace.h` / `ResultModel.cpp`）。
///
/// - 按词长度降序匹配，避免短词抢占长词的位置；
/// - 优先词首（非字母数字之后、或小写转大写的驼峰边界），例如搜 `"cheat e"` 高亮 `Engine` 的 `E` 而不是 `Cheat` 里的 `e`；
/// - 可选支持拼音音节与首字母高亮（例如搜 `ht` 高亮 `合同`）；
/// - 合并相邻或重叠区间，输出规范化的高亮 `AttributedString`。
enum TextHighlight {
    /// 查找 `terms` 在 `text` 中的高亮区间（字符索引，已排序且合并重叠）。
    static func ranges(
        in text: String,
        terms: [String],
        includePinyin: Bool = false
    ) -> [Range<String.Index>] {
        guard !text.isEmpty else { return [] }
        let cleanTerms = terms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleanTerms.isEmpty else { return [] }

        let chars = Array(text)
        let n = chars.count
        let ordered = cleanTerms.sorted { $0.count > $1.count }
        var marked: [(start: Int, end: Int)] = []
        var pinyinTokens: [String] = []

        for term in ordered {
            if let span = placeToMark(in: chars, word: term, marked: marked) {
                marked.append(span)
            } else if includePinyin {
                pinyinTokens.append(term)
            }
        }

        if includePinyin, !pinyinTokens.isEmpty, chars.contains(where: Pinyin.isHan) {
            let limit = min(n, PinyinIndex.maxIndexedCharacters)
            let prefixChars = Array(chars.prefix(limit))
            let syllables = Pinyin.syllables(of: prefixChars)
            for token in pinyinTokens {
                let compact = token.lowercased().filter { !$0.isWhitespace }
                guard !compact.isEmpty, compact.utf8.allSatisfy({ $0 < 0x80 }) else { continue }
                if let span = pinyinSpan(query: Array(compact), syllables: syllables, chars: prefixChars, marked: marked) {
                    marked.append(span)
                }
            }
        }

        guard !marked.isEmpty else { return [] }
        let merged = mergeSpans(marked)
        // 一次线性扫描把字符偏移映射到 String.Index，避免重复 O(n) 偏移计算。
        var indices: [String.Index] = []
        indices.reserveCapacity(n + 1)
        var cursor = text.startIndex
        indices.append(cursor)
        while cursor < text.endIndex {
            cursor = text.index(after: cursor)
            indices.append(cursor)
        }
        return merged.compactMap { span in
            guard span.start >= 0, span.end <= n, span.start < span.end else { return nil }
            return indices[span.start]..<indices[span.end]
        }
    }

    /// 返回 `terms` 中没有在 `text` 里直接（或按拼音）命中的词，供路径列只高亮缺失词。
    static func unmatchedTerms(
        in text: String,
        terms: [String],
        includePinyin: Bool = true
    ) -> [String] {
        guard !terms.isEmpty else { return [] }
        let chars = Array(text)
        let hasHan = includePinyin && chars.contains(where: Pinyin.isHan)
        let prefixChars = hasHan ? Array(chars.prefix(PinyinIndex.maxIndexedCharacters)) : []
        let syllables = hasHan ? Pinyin.syllables(of: prefixChars) : []
        return terms.filter { term in
            let clean = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return false }
            if placeToMark(in: chars, word: clean, marked: []) != nil { return false }
            if hasHan {
                let compact = clean.lowercased().filter { !$0.isWhitespace }
                if !compact.isEmpty, compact.utf8.allSatisfy({ $0 < 0x80 }),
                   pinyinSpan(query: Array(compact), syllables: syllables, chars: prefixChars, marked: []) != nil {
                    return false
                }
            }
            return true
        }
    }

    /// 深浅主题自适应的高亮色：从系统强调色派生，保留用户的系统强调色与对比度设置，同时在深色模式与选中行保持清晰可读。
    static func highlightColor(for colorScheme: ColorScheme, selected: Bool = false) -> Color {
        guard colorScheme == .dark || selected else { return .accentColor }
        let appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        var resolved = NSColor.controlAccentColor
        appearance?.performAsCurrentDrawingAppearance {
            resolved = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? NSColor.controlAccentColor
        }
        if colorScheme == .dark {
            let lift: CGFloat = selected ? 0.42 : 0.26
            return Color(nsColor: resolved.blended(withFraction: lift, of: .white) ?? resolved)
        }
        return Color(nsColor: resolved.blended(withFraction: 0.22, of: .black) ?? resolved)
    }

    /// 构造高亮后的 `AttributedString`。
    static func attributed(
        _ value: String,
        terms: [String],
        fontSize: CGFloat,
        highlightColor: Color = .accentColor,
        weight: Font.Weight = .semibold,
        includePinyin: Bool = false
    ) -> AttributedString {
        attributed(value, spans: ranges(in: value, terms: terms, includePinyin: includePinyin),
                   fontSize: fontSize, highlightColor: highlightColor, weight: weight)
    }

    static func attributed(
        _ value: String,
        spans: [Range<String.Index>],
        fontSize: CGFloat,
        highlightColor: Color,
        weight: Font.Weight = .semibold
    ) -> AttributedString {
        var result = AttributedString(value)
        guard !spans.isEmpty else { return result }
        for span in spans {
            guard let lower = AttributedString.Index(span.lowerBound, within: result),
                  let upper = AttributedString.Index(span.upperBound, within: result),
                  lower < upper else { continue }
            result[lower..<upper].foregroundColor = highlightColor
            result[lower..<upper].font = .system(size: fontSize, weight: weight)
        }
        return result
    }

    /// 将长文本压缩为单行并在首个关键词命中靠后时居中截断，前加 `…`。
    static func centeredSnippet(
        _ raw: String,
        terms: [String],
        maxLength: Int = 240,
        leadIn: Int = 24,
        includePinyin: Bool = false
    ) -> String {
        snippet(raw, terms: terms, maxLength: maxLength, leadIn: leadIn, includePinyin: includePinyin).text
    }

    /// 未截断时复用定位摘要得到的高亮范围。裁切或插入省略号后索引不再有效，需要按新文本计算。
    static func snippet(
        _ raw: String, terms: [String], maxLength: Int, leadIn: Int, includePinyin: Bool
    ) -> (text: String, spans: [Range<String.Index>]?) {
        guard !raw.isEmpty else { return ("", []) }
        // 超长文本先在原文定位首个词面命中并截取局部窗口，避免对数百 KB 正文整体做字符拆解。
        let working: String
        var alreadyTrimmedHead = false
        if raw.utf16.count > 8192 {
            let clean = terms
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .sorted { $0.count > $1.count }
            var earliest: String.Index?
            for term in clean {
                if let range = raw.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) {
                    if earliest == nil || range.lowerBound < earliest! {
                        earliest = range.lowerBound
                    }
                }
            }
            if let hit = earliest {
                let start = raw.index(hit, offsetBy: -max(leadIn * 2, 64), limitedBy: raw.startIndex) ?? raw.startIndex
                alreadyTrimmedHead = start > raw.startIndex
                let end = raw.index(start, offsetBy: maxLength * 2 + 128, limitedBy: raw.endIndex) ?? raw.endIndex
                working = String(raw[start..<end])
            } else {
                working = String(raw.prefix(4096))
            }
        } else {
            working = raw
        }
        let singleLine = working.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !singleLine.isEmpty else { return ("", []) }
        let spans = ranges(in: singleLine, terms: terms, includePinyin: includePinyin)
        guard let first = spans.first,
              singleLine.distance(from: singleLine.startIndex, to: first.lowerBound) > leadIn + 12 else {
            if !alreadyTrimmedHead && singleLine.count <= maxLength { return (singleLine, spans) }
            let prefix = String(singleLine.prefix(maxLength))
            return (alreadyTrimmedHead ? "…" + prefix : prefix, nil)
        }
        let start = singleLine.index(first.lowerBound, offsetBy: -leadIn, limitedBy: singleLine.startIndex) ?? singleLine.startIndex
        let slice = singleLine[start...]
        return ("…" + String(slice.prefix(maxLength)), nil)
    }

    // MARK: - 核心定位算法（MarkPlace）

    private static func placeToMark(
        in chars: [Character],
        word: String,
        marked: [(start: Int, end: Int)]
    ) -> (start: Int, end: Int)? {
        let foldedWord = Array(foldCharString(word))
        let wLen = foldedWord.count
        guard wLen > 0, wLen <= chars.count else { return nil }

        let folded = chars.map { foldSingle($0) }
        let maxFurther = 16
        var first: (Int, Int)?
        var free: (Int, Int)?
        var further = 0

        let lastStart = chars.count - wLen
        var at = 0
        while at <= lastStart && further <= maxFurther {
            var matched = true
            for k in 0..<wLen where folded[at + k] != foldedWord[k] {
                matched = false
                break
            }
            if matched {
                let candidate = (at, at + wLen)
                if first == nil { first = candidate }
                let taken = marked.contains { candidate.0 < $0.end && $0.start < candidate.1 }
                if !taken {
                    if isWordStart(chars, at: at) {
                        return candidate
                    }
                    if free == nil { free = candidate }
                    further += 1
                }
            }
            at += 1
        }
        return free ?? first
    }

    private static func isWordStart(_ chars: [Character], at index: Int) -> Bool {
        if index == 0 { return true }
        let prev = chars[index - 1]
        if !prev.isLetter && !prev.isNumber { return true }
        let curr = chars[index]
        if curr.isUppercase && prev.isLowercase { return true }
        return false
    }

    private static func foldSingle(_ ch: Character) -> Character {
        if let ascii = ch.asciiValue {
            if ascii >= 65 && ascii <= 90 {
                return Character(UnicodeScalar(ascii + 32))
            }
            return ch
        }
        let s = String(ch).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        return s.first ?? ch
    }

    private static func foldCharString(_ text: String) -> String {
        if text.utf8.allSatisfy({ $0 < 0x80 }) {
            return text.lowercased()
        }
        return text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// 在 `syllables` 中找到最早且优先不与 `marked` 重叠的拼音连续字区间。
    private static func pinyinSpan(
        query: [Character],
        syllables: [String],
        chars: [Character],
        marked: [(start: Int, end: Int)]
    ) -> (start: Int, end: Int)? {
        let qLen = query.count
        guard qLen > 0, !syllables.isEmpty else { return nil }
        let sylChars = syllables.map { Array($0) }
        var fallback: (Int, Int)?
        var failed = Set<Int>()

        for start in 0..<sylChars.count {
            if chars[start].isWhitespace { continue }
            guard let end = matchPinyinFrom(start: start, qIndex: 0, query: query, sylChars: sylChars, chars: chars, failed: &failed) else {
                continue
            }
            let candidate = (start, end)
            if fallback == nil { fallback = candidate }
            let taken = marked.contains { candidate.0 < $0.end && $0.start < candidate.1 }
            if !taken { return candidate }
        }
        return fallback
    }

    private static func matchPinyinFrom(
        start: Int,
        qIndex: Int,
        query: [Character],
        sylChars: [[Character]],
        chars: [Character],
        failed: inout Set<Int>
    ) -> Int? {
        if qIndex == query.count { return start }
        let key = (start << 16) | qIndex
        if failed.contains(key) { return nil }
        var pos = start
        while pos < chars.count && chars[pos].isWhitespace { pos += 1 }
        guard pos < sylChars.count else { failed.insert(key); return nil }
        let syl = sylChars[pos]
        guard !syl.isEmpty else { failed.insert(key); return nil }
        var matched = 0
        while matched < syl.count && qIndex + matched < query.count {
            let q = query[qIndex + matched]
            let s = syl[matched]
            guard q == s || (s == "v" && q == "u") else { break }
            matched += 1
        }
        guard matched > 0 else { failed.insert(key); return nil }
        // 优先消耗更多音节字母，尽量用最少字符匹配完整拼音。
        for take in stride(from: matched, through: 1, by: -1) {
            if let end = matchPinyinFrom(start: pos + 1, qIndex: qIndex + take, query: query, sylChars: sylChars, chars: chars, failed: &failed) {
                return end
            }
        }
        failed.insert(key)
        return nil
    }

    private static func mergeSpans(_ spans: [(start: Int, end: Int)]) -> [(start: Int, end: Int)] {
        let sorted = spans.sorted { a, b in a.start != b.start ? a.start < b.start : a.end < b.end }
        var merged: [(start: Int, end: Int)] = []
        merged.reserveCapacity(sorted.count)
        for span in sorted {
            if let last = merged.last, span.start <= last.end {
                merged[merged.count - 1].end = max(last.end, span.end)
            } else {
                merged.append(span)
            }
        }
        return merged
    }
}
