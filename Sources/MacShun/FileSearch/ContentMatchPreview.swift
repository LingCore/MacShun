// SPDX-License-Identifier: MIT

import AppKit
import SwiftUI

/// 单文档多处正文命中结果（纯值类型，便于后台提取与单元测试）。
struct ContentDocumentMatches: Equatable {
    struct TermCount: Identifiable, Equatable {
        let term: String
        let count: Int
        var id: String { term.lowercased() }
    }

    struct ContextLine: Identifiable, Equatable {
        let lineNumber: Int
        let text: String
        let isMatch: Bool
        var id: Int { lineNumber }
    }

    struct Occurrence: Identifiable, Equatable {
        let index: Int
        let lineNumber: Int
        let previewText: String
        let matchedTerms: [String]
        let contextLines: [ContextLine]
        var id: Int { index }
    }

    let path: String
    let totalMatchLines: Int
    let truncated: Bool
    let termCounts: [TermCount]
    let occurrences: [Occurrence]
}

/// 从已提取的正文文本中抽取所有命中行、每词计数与可控上下文窗口（带大文件与超长单行保护）。
enum ContentMatchExtractor {
    static let maxScannedLines = 40_000
    static let defaultMaxMatches = 120
    static let maxDisplayLineChars = 320
    static let maxContextLineChars = 220

    static func extract(
        path: String,
        text: String,
        terms rawTerms: [String],
        contextRadius: Int = 1,
        maxMatches: Int = defaultMaxMatches
    ) -> ContentDocumentMatches? {
        var terms: [String] = []
        var seenTerms = Set<String>()
        for raw in rawTerms {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seenTerms.insert(key).inserted {
                terms.append(trimmed)
            }
        }
        guard !terms.isEmpty, !text.isEmpty, maxMatches > 0 else { return nil }

        let radius = min(max(contextRadius, 0), 2)
        // 统一拆行（兼容 \r\n、\n、\r），并设置总行数上限防止极端文件耗尽内存。
        var lines: [Substring] = []
        lines.reserveCapacity(min(1024, maxScannedLines))
        var lineStart = text.startIndex
        var cursor = text.startIndex
        var reachedLineCap = false
        while cursor < text.endIndex {
            let ch = text[cursor]
            if ch == "\n" || ch == "\r" || ch == "\r\n" {
                lines.append(text[lineStart..<cursor])
                cursor = text.index(after: cursor)
                lineStart = cursor
                if lines.count >= maxScannedLines {
                    reachedLineCap = true
                    break
                }
            } else {
                cursor = text.index(after: cursor)
            }
        }
        if !reachedLineCap && lineStart <= text.endIndex {
            lines.append(text[lineStart..<text.endIndex])
        }

        var perTermHits = Array(repeating: 0, count: terms.count)
        var occurrences: [ContentDocumentMatches.Occurrence] = []
        var totalMatchLines = 0
        var truncated = reachedLineCap

        for lineIndex in lines.indices {
            let rawLine = String(lines[lineIndex])
            guard !rawLine.isEmpty else { continue }
            var matchedHere: [String] = []
            var earliestMatch: String.Index?

            for (tIdx, term) in terms.enumerated() {
                if let range = rawLine.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) {
                    matchedHere.append(term)
                    perTermHits[tIdx] += countOccurrences(of: term, in: rawLine, cap: 50)
                    if earliestMatch == nil || range.lowerBound < earliestMatch! {
                        earliestMatch = range.lowerBound
                    }
                } else if let alternateStart = ContentIndex.findAcrossWhitespace(term, in: rawLine) {
                    matchedHere.append(term)
                    perTermHits[tIdx] += 1
                    if earliestMatch == nil || alternateStart < earliestMatch! {
                        earliestMatch = alternateStart
                    }
                }
            }

            guard !matchedHere.isEmpty else { continue }
            totalMatchLines += 1
            if occurrences.count >= maxMatches {
                truncated = true
                continue
            }

            let previewText = windowLine(rawLine, around: earliestMatch, maxChars: maxDisplayLineChars)
            var context: [ContentDocumentMatches.ContextLine] = []
            if radius > 0 {
                let lo = max(0, lineIndex - radius)
                let hi = min(lines.count - 1, lineIndex + radius)
                for ctxIdx in lo...hi {
                    if ctxIdx == lineIndex {
                        context.append(.init(lineNumber: ctxIdx + 1, text: previewText, isMatch: true))
                    } else {
                        let ctxRaw = String(lines[ctxIdx]).trimmingCharacters(in: .whitespaces)
                        if !ctxRaw.isEmpty {
                            let bounded = ctxRaw.count > maxContextLineChars
                                ? String(ctxRaw.prefix(maxContextLineChars)) + "…"
                                : ctxRaw
                            context.append(.init(lineNumber: ctxIdx + 1, text: bounded, isMatch: false))
                        }
                    }
                }
            } else {
                context.append(.init(lineNumber: lineIndex + 1, text: previewText, isMatch: true))
            }

            occurrences.append(.init(
                index: occurrences.count,
                lineNumber: lineIndex + 1,
                previewText: previewText,
                matchedTerms: matchedHere,
                contextLines: context
            ))
        }

        // 若单行未能匹配，仅在跨空白/跨换行确实能找到关键词（例如硬换行断开的中文短语）时返回真实命中；
        // 绝不对零正命中的文件伪造“第 1 / 1 处命中”。
        if occurrences.isEmpty {
            var earliest: String.Index?
            var matchedTerms: [String] = []
            for term in terms {
                if let idx = ContentIndex.findAcrossWhitespace(term, in: text) {
                    matchedTerms.append(term)
                    if earliest == nil || idx < earliest! { earliest = idx }
                }
            }
            guard let earliest, !matchedTerms.isEmpty else { return nil }
            let lineNumber = text[..<earliest].reduce(1) { $0 + ($1.isNewline ? 1 : 0) }
            let fallbackSnippet = ContentIndex.snippet(in: text, terms: matchedTerms, before: 20, after: 140)
            guard !fallbackSnippet.isEmpty else { return nil }
            let occ = ContentDocumentMatches.Occurrence(
                index: 0,
                lineNumber: lineNumber,
                previewText: fallbackSnippet,
                matchedTerms: matchedTerms,
                contextLines: [.init(lineNumber: lineNumber, text: fallbackSnippet, isMatch: true)]
            )
            return ContentDocumentMatches(
                path: path,
                totalMatchLines: 1,
                truncated: false,
                termCounts: matchedTerms.map { .init(term: $0, count: 1) },
                occurrences: [occ]
            )
        }

        let counts = zip(terms, perTermHits).compactMap { term, count in
            count > 0 ? ContentDocumentMatches.TermCount(term: term, count: count) : nil
        }
        return ContentDocumentMatches(
            path: path,
            totalMatchLines: totalMatchLines,
            truncated: truncated,
            termCounts: counts,
            occurrences: occurrences
        )
    }

    private static func countOccurrences(of needle: String, in haystack: String, cap: Int) -> Int {
        var count = 0
        var searchStart = haystack.startIndex
        while count < cap, searchStart < haystack.endIndex,
              let range = haystack.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: searchStart..<haystack.endIndex) {
            count += 1
            searchStart = range.upperBound
        }
        return max(1, count)
    }

    private static func windowLine(_ line: String, around matchStart: String.Index?, maxChars: Int) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.count <= maxChars { return trimmed }
        guard let matchStart else {
            return String(trimmed.prefix(maxChars)) + "…"
        }
        let lead = 48
        let start = line.index(matchStart, offsetBy: -lead, limitedBy: line.startIndex) ?? line.startIndex
        let end = line.index(start, offsetBy: maxChars, limitedBy: line.endIndex) ?? line.endIndex
        let prefix = start > line.startIndex ? "…" : ""
        let suffix = end < line.endIndex ? "…" : ""
        return prefix + String(line[start..<end]).trimmingCharacters(in: .whitespaces) + suffix
    }
}

/// 展开面板右侧的正文多处命中预览侧栏。
struct ContentMatchInspectorView: View {
    @ObservedObject var model: FileSearchModel
    let result: FileSearchResult

    @Environment(\.colorScheme) private var colorScheme

    private var filteredOccurrences: [ContentDocumentMatches.Occurrence] {
        guard let matches = model.contentMatches, matches.path == result.path else { return [] }
        guard let term = model.contentInspectorTermFilter else { return matches.occurrences }
        return matches.occurrences.filter { occ in
            occ.matchedTerms.contains { $0.caseInsensitiveCompare(term) == .orderedSame }
        }
    }

    private var activeIndex: Int {
        let count = filteredOccurrences.count
        guard count > 0 else { return 0 }
        return min(max(model.contentInspectorMatchIndex, 0), count - 1)
    }

    private var highlightTerms: [String] {
        if let term = model.contentInspectorTermFilter { return [term] }
        return model.contentHighlightTerms(for: result)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.6)
            bodyContent
            Divider().opacity(0.6)
            footer
        }
        .background(Color.primary.opacity(0.02))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(result.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Button {
                    model.dismissContentInspector()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.chip())
                .help(L("隐藏正文命中预览"))
                .accessibilityLabel(L("隐藏正文命中预览"))
            }

            HStack(spacing: 6) {
                let count = filteredOccurrences.count
                if model.loadingContentMatches {
                    ProgressView().controlSize(.mini)
                    Text(L("正在定位正文命中…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let matches = model.contentMatches, matches.path == result.path, count > 0 {
                    let showTruncatedTotal = matches.truncated && model.contentInspectorTermFilter == nil
                    Text(showTruncatedTotal
                         ? L("第 %ld / %ld+ 处命中", activeIndex + 1, matches.totalMatchLines)
                         : L("第 %ld / %ld 处命中", activeIndex + 1, count))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(L("暂无正文命中"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if filteredOccurrences.count > 1 {
                    navButton("chevron.up", help: L("上一处命中（⇧F3）")) { model.stepContentMatch(-1) }
                    navButton("chevron.down", help: L("下一处命中（F3）")) { model.stepContentMatch(1) }
                }
                contextButton
            }

            if let matches = model.contentMatches, matches.path == result.path, matches.termCounts.count > 1 {
                WrappingHStack(horizontalSpacing: 5, verticalSpacing: 5) {
                    ForEach(matches.termCounts) { item in
                        let selected = model.contentInspectorTermFilter?.caseInsensitiveCompare(item.term) == .orderedSame
                        Button {
                            model.toggleContentInspectorTerm(item.term)
                        } label: {
                            Text("\(item.term) · \(item.count)")
                                .font(.caption2.monospacedDigit())
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .padding(.horizontal, 7)
                                .frame(minHeight: 20)
                                .foregroundStyle(selected ? .white : .secondary)
                                .background(
                                    Capsule().fill(selected ? Color.accentColor : Color.primary.opacity(0.08))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private var contextButton: some View {
        Button {
            model.cycleContentContextRadius()
        } label: {
            Text(L("上下文 %ld 行", model.contentContextRadius))
                .font(.caption2.monospacedDigit())
                .padding(.horizontal, 7)
                .frame(minHeight: 21)
        }
        .buttonStyle(.chip())
        .help(L("切换每处命中前后显示的上下文行数"))
        .fixedSize()
    }

    private func navButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 22, height: 21)
        }
        .buttonStyle(.chip())
        .help(help)
        .accessibilityLabel(help)
    }

    @ViewBuilder
    private var bodyContent: some View {
        if model.loadingContentMatches && filteredOccurrences.isEmpty {
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L("正在读取正文命中…"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredOccurrences.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "text.magnifyingglass")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(.tertiary)
                Text(model.contentHighlightTerms.isEmpty
                     ? L("输入关键词即可在此查看正文多处命中")
                     : L("此文件未收录匹配的正文片段"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                Button {
                    model.toggleQuickLook()
                } label: {
                    Text(L("使用快速查看预览"))
                        .font(.caption)
                        .padding(.horizontal, 9)
                        .frame(minHeight: 24)
                }
                .buttonStyle(.chip())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(filteredOccurrences.enumerated()), id: \.element.id) { idx, occ in
                            occurrenceCard(occ, isActive: idx == activeIndex) {
                                model.contentInspectorMatchIndex = idx
                            }
                            .id(occ.id)
                        }
                    }
                    .padding(10)
                }
                .onChange(of: activeIndex) { _, next in
                    guard filteredOccurrences.indices.contains(next) else { return }
                    withAnimation(.easeOut(duration: 0.14)) {
                        proxy.scrollTo(filteredOccurrences[next].id, anchor: .center)
                    }
                }
            }
        }
    }

    private func occurrenceCard(_ occ: ContentDocumentMatches.Occurrence, isActive: Bool, onSelect: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(L("第 %ld 行", occ.lineNumber))
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(isActive ? TextHighlight.highlightColor(for: colorScheme, selected: true) : .secondary)
                Spacer(minLength: 4)
                Button {
                    let snippet = occ.contextLines.map(\.text).joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(snippet, forType: .string)
                    model.showStatusNotice(L("已复制命中段落"))
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10))
                        .frame(width: 20, height: 18)
                }
                .buttonStyle(.chip())
                .help(L("复制此段"))
                .accessibilityLabel(L("复制此段"))
            }
            VStack(alignment: .leading, spacing: 2) {
                ForEach(occ.contextLines) { line in
                    if line.isMatch {
                        Text(TextHighlight.attributed(
                            line.text,
                            terms: highlightTerms,
                            fontSize: 12,
                            highlightColor: TextHighlight.highlightColor(for: colorScheme, selected: isActive),
                            weight: .semibold,
                            includePinyin: false
                        ))
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(line.text)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isActive ? Color.accentColor.opacity(0.11) : Color.primary.opacity(0.045))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(isActive ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08), lineWidth: isActive ? 1 : 0.5)
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            model.openSelected(clicked: result)
        }
        .simultaneousGesture(TapGesture().onEnded(onSelect))
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text(((result.path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
                .help(result.path)
            Spacer(minLength: 4)
            Button {
                model.toggleQuickLook()
            } label: {
                Text(L("快速查看"))
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 22)
            }
            .buttonStyle(.chip())
            .fixedSize()
            Button {
                model.openSelected(clicked: result)
            } label: {
                Text(L("打开"))
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .frame(minHeight: 22)
            }
            .buttonStyle(.chip())
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }
}
