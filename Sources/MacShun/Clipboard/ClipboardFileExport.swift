// SPDX-License-Identifier: MIT

import AppKit
import Foundation

/// 剪贴板条目导出为文件与拖出辅助（智能推断扩展名与安全文件名，重名自动追加序号）。
enum ClipboardFileExport {
    enum DetectedTextKind: Equatable {
        case text
        case table
        case web
        case svg
        case xml
        case json
        case shell
        case python
        case link

        var fileExtension: String {
            switch self {
            case .text: "txt"
            case .table: "csv"
            case .web: "html"
            case .svg: "svg"
            case .xml: "xml"
            case .json: "json"
            case .shell: "sh"
            case .python: "py"
            case .link: "webloc"
            }
        }

        var defaultPrefix: String {
            switch self {
            case .text: L("文本")
            case .table: L("表格")
            case .web: L("网页")
            case .svg, .xml, .json: L("数据")
            case .shell, .python: L("脚本")
            case .link: L("链接")
            }
        }
    }

    struct PlannedFile {
        let baseName: String
        let fileExtension: String
        let data: Data?
        let sourceURL: URL?
    }

    struct SaveResult {
        var savedURLs: [URL] = []
        var missingCount = 0
        var failedCount = 0
    }

    /// 检测文本适合导出的文件类型（表格 / 链接 / JSON / HTML / SVG / XML / Shell / Python / 纯文本）。
    static func detectTextKind(_ text: String, isWebLink: Bool = false) -> DetectedTextKind {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .text }
        if isWebLink { return .link }

        let lower = trimmed.prefix(128).lowercased()
        if lower.hasPrefix("<!doctype html") || lower.hasPrefix("<html") {
            return .web
        }
        if lower.hasPrefix("<svg") {
            return .svg
        }
        if lower.hasPrefix("<?xml") {
            return .xml
        }
        if lower.hasPrefix("#!") {
            let firstLine = trimmed.split(whereSeparator: \.isNewline).first?.lowercased() ?? ""
            if firstLine.contains("python") { return .python }
            if firstLine.contains("sh") || firstLine.contains("bash") || firstLine.contains("zsh") { return .shell }
        }
        if (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")),
           let data = trimmed.data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: data)) != nil {
            return .json
        }
        if looksLikeTabTable(trimmed) {
            return .table
        }
        return .text
    }

    /// 识别类似 Excel/Numbers 复制的制表符多列多行表格文本。
    static func looksLikeTabTable(_ text: String) -> Bool {
        let lines = text.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard lines.count >= 2 else { return false }
        let firstTabs = lines[0].filter { $0 == "\t" }.count
        guard firstTabs >= 1 else { return false }
        let sample = lines.prefix(10)
        return sample.allSatisfy { $0.filter { $0 == "\t" }.count == firstTabs }
    }

    /// 将制表符表格转为 RFC 4180 CSV（带 UTF-8 BOM，方便 Excel/Numbers 直接打开不乱码）。
    static func csvData(fromTabText text: String) -> Data {
        let rows = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var out = "\u{FEFF}"
        for (rowIdx, row) in rows.enumerated() {
            if rowIdx == rows.count - 1 && row.isEmpty { continue }
            let cells = row.split(separator: "\t", omittingEmptySubsequences: false)
            let escaped = cells.map { cell -> String in
                let s = String(cell)
                if s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r") {
                    return "\"\(s.replacingOccurrences(of: "\"", with: "\"\""))\""
                }
                return s
            }
            out += escaped.joined(separator: ",")
            out += "\r\n"
        }
        return Data(out.utf8)
    }

    /// 生成 macOS 原生 `.webloc` 网址快捷方式内容。
    static func weblocData(for urlString: String) -> Data {
        let plist: [String: Any] = ["URL": urlString.trimmingCharacters(in: .whitespacesAndNewlines)]
        if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
            return data
        }
        return Data(urlString.utf8)
    }

    /// 从 HTML 提取 `<title>`，失败返回 nil。
    static func htmlTitle(in html: String) -> String? {
        guard let openRange = html.range(of: "<title", options: .caseInsensitive),
              let tagEnd = html[openRange.upperBound...].firstIndex(of: ">"),
              let closeRange = html[tagEnd...].range(of: "</title>", options: .caseInsensitive)
        else { return nil }
        let raw = String(html[html.index(after: tagEnd)..<closeRange.lowerBound])
        let decoded = raw
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
        let cleaned = cleanFileName(decoded)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// 清洗非法文件名字符并限制长度。
    static func cleanFileName(_ line: String, maxChars: Int = 40) -> String {
        var stripped = line.trimmingCharacters(in: .whitespacesAndNewlines)
        // 去掉 Markdown 标题/列表前缀
        while let first = stripped.first, first == "#" || first == "-" || first == "*" || first == ">" || first == " " {
            stripped.removeFirst()
        }
        let illegal = CharacterSet(charactersIn: "/:\\*?\"<>|\0").union(.controlCharacters)
        let pieces = stripped.components(separatedBy: illegal)
        let joined = pieces.joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        guard !joined.isEmpty else { return "" }
        if joined.count <= maxChars { return joined }
        return String(joined.prefix(maxChars)).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    }

    static func timestampString(for date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HHmmss"
        return f.string(from: date)
    }

    static func baseName(for text: String, kind: DetectedTextKind, note: String? = nil, date: Date = Date()) -> String {
        if let note, !note.isEmpty {
            let cleaned = cleanFileName(note)
            if !cleaned.isEmpty { return cleaned }
        }
        switch kind {
        case .web:
            if let title = htmlTitle(in: text) { return title }
            return "\(kind.defaultPrefix) \(timestampString(for: date))"
        case .link:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = URL(string: trimmed), let host = url.host, !host.isEmpty {
                let cleaned = cleanFileName(host)
                if !cleaned.isEmpty { return cleaned }
            }
            return "\(kind.defaultPrefix) \(timestampString(for: date))"
        case .text:
            if let firstLine = text.split(whereSeparator: \.isNewline).first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                let cleaned = cleanFileName(String(firstLine))
                if !cleaned.isEmpty { return cleaned }
            }
            return "\(kind.defaultPrefix) \(timestampString(for: date))"
        case .table, .svg, .xml, .json, .shell, .python:
            return "\(kind.defaultPrefix) \(timestampString(for: date))"
        }
    }

    @MainActor
    static func plan(
        items: [ClipboardItem],
        store: ClipboardStore,
        merged: Bool = false,
        separator: String = "\n",
        date: Date = Date()
    ) -> [PlannedFile] {
        if merged {
            let texts = items.compactMap { $0.kind == .text ? $0.text : nil }
            guard !texts.isEmpty else { return [] }
            let combined = texts.joined(separator: separator)
            let kind = detectTextKind(combined)
            let data = kind == .table ? csvData(fromTabText: combined) : Data(combined.utf8)
            return [PlannedFile(
                baseName: baseName(for: combined, kind: kind, note: items.first?.note, date: date),
                fileExtension: kind.fileExtension,
                data: data,
                sourceURL: nil
            )]
        }

        var result: [PlannedFile] = []
        for item in items {
            switch item.kind {
            case .text:
                let text = item.text ?? ""
                let kind = detectTextKind(text, isWebLink: item.isWebLink)
                let data: Data
                switch kind {
                case .table: data = csvData(fromTabText: text)
                case .link: data = weblocData(for: text)
                default: data = Data(text.utf8)
                }
                result.append(PlannedFile(
                    baseName: baseName(for: text, kind: kind, note: item.note, date: date),
                    fileExtension: kind.fileExtension,
                    data: data,
                    sourceURL: nil
                ))
            case .image:
                guard let url = store.imageURL(for: item) else { continue }
                let ext = url.pathExtension.isEmpty ? "png" : url.pathExtension.lowercased()
                let base = item.note.map { cleanFileName($0) }.flatMap { $0.isEmpty ? nil : $0 }
                    ?? "\(L("图片")) \(timestampString(for: item.created))"
                if ext == "tiff", let tiff = try? Data(contentsOf: url, options: .mappedIfSafe),
                   let png = ClipboardImage.png(fromTIFF: tiff) {
                    result.append(PlannedFile(baseName: base, fileExtension: "png", data: png, sourceURL: nil))
                } else {
                    result.append(PlannedFile(baseName: base, fileExtension: ext, data: nil, sourceURL: url))
                }
            case .files:
                for url in item.fileURLs ?? [] {
                    let ext = url.hasDirectoryPath ? "" : url.pathExtension
                    let base = ext.isEmpty ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
                    result.append(PlannedFile(baseName: base, fileExtension: ext, data: nil, sourceURL: url))
                }
            }
        }
        return result
    }

    /// 实际写入目标文件夹（可在后台队列执行），重名自动递增 ` (2)` 不覆盖。
    nonisolated static func write(_ planned: [PlannedFile], to directory: URL) -> SaveResult {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var result = SaveResult()
        for entry in planned {
            if let source = entry.sourceURL, !fm.fileExists(atPath: source.path) {
                result.missingCount += 1
                continue
            }
            let dest = uniqueDestination(in: directory, baseName: entry.baseName, fileExtension: entry.fileExtension)
            do {
                if let data = entry.data {
                    try data.write(to: dest, options: .atomic)
                } else if let source = entry.sourceURL {
                    try fm.copyItem(at: source, to: dest)
                }
                result.savedURLs.append(dest)
            } catch {
                result.failedCount += 1
            }
        }
        return result
    }

    nonisolated static func uniqueDestination(in directory: URL, baseName: String, fileExtension: String) -> URL {
        let fm = FileManager.default
        let safeBase = baseName.isEmpty ? "clipboard" : baseName
        func candidate(_ index: Int) -> URL {
            let name = index == 1 ? safeBase : "\(safeBase) (\(index))"
            let fileName = fileExtension.isEmpty ? name : "\(name).\(fileExtension)"
            return directory.appendingPathComponent(fileName)
        }
        var n = 1
        while fm.fileExists(atPath: candidate(n).path) {
            n += 1
        }
        return candidate(n)
    }

    private static var dragTempDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("MacShunClipboardDrag", isDirectory: true)
    }

    /// 清理历史拖出残留的临时文件。
    static func cleanDragCache() {
        try? FileManager.default.removeItem(at: dragTempDirectory)
    }

    /// 为单条剪贴板条目准备用于拖拽到外部应用的文件 URL。
    @MainActor
    static func prepareDragURL(for item: ClipboardItem, store: ClipboardStore) -> URL? {
        if item.kind == .files, let first = item.fileURLs?.first, FileManager.default.fileExists(atPath: first.path) {
            return first
        }
        let planned = plan(items: [item], store: store)
        guard let first = planned.first else { return nil }
        let batchDir = dragTempDirectory.appendingPathComponent(item.id.uuidString, isDirectory: true)
        let saved = write([first], to: batchDir)
        return saved.savedURLs.first
    }
}
