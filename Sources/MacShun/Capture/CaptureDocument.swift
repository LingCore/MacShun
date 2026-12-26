// SPDX-License-Identifier: MIT

import Vision

struct CaptureTable: Codable, Equatable {
    struct Span: Codable, Equatable {
        let row: Int
        let column: Int
        let height: Int
        let width: Int
    }
    let rows: [[String]]
    var spans: [Span] = []

    func export(selected: IndexSet = []) -> (text: String, html: String) {
        var lines: [String] = []
        var html = "<html><head><meta charset=\"utf-8\"></head><body><table>"
        var occupied = Set<Int>()
        var joins: [Int: String] = [:]
        let count = rows.first?.count ?? 0
        for span in spans where selected.isEmpty || selected.contains(integersIn: span.row..<(span.row + span.height)) {
            for r in span.row..<(span.row + span.height) {
                for c in span.column..<(span.column + span.width) where r != span.row || c != span.column {
                    occupied.insert(r * count + c)
                }
            }
            joins[span.row * count + span.column] = " rowspan=\"\(span.height)\" colspan=\"\(span.width)\""
        }
        for (i, row) in rows.enumerated() where selected.isEmpty || selected.contains(i) {
            html += "<tr>"
            var fields: [String] = []
            for (j, value) in row.enumerated() {
                let field = value.components(separatedBy: .newlines.union(.init(charactersIn: "\t"))).joined(separator: " ")
                // 来自图片的公式外观字符串只作为文本粘贴。
                let first = field.trimmingCharacters(in: .whitespaces).first
                let formula = first.map { "=+-@".contains($0) } == true && Double(field) == nil
                fields.append(formula ? "'" + field : field)
                let index = i * count + j
                if occupied.contains(index) { continue }
                let safe = field.replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
                html += "<td\(joins[index] ?? "") style=\"mso-number-format:'\\@'\">\(formula ? "&#39;" : "")\(safe)</td>"
            }
            lines.append(fields.joined(separator: "\t"))
            html += "</tr>"
        }
        return (lines.joined(separator: "\n"), html + "</table></body></html>")
    }

    struct Piece {
        let text: String
        let box: CGRect
    }

    /// 无框表格按同一行的垂直重叠和跨行重复的列起点分组。单行、散文不拆成表格。
    static func aligned(_ pieces: [Piece]) -> CaptureTable? {
        guard (4...4096).contains(pieces.count) else { return nil }
        var lines: [[Piece]] = []
        for piece in pieces.sorted(by: { $0.box.midY > $1.box.midY }) {
            if let last = lines.last?.first, abs(last.box.midY - piece.box.midY) < max(last.box.height, piece.box.height) * 0.52 {
                lines[lines.count - 1].append(piece)
            } else { lines.append([piece]) }
        }
        let candidates = lines.filter { $0.count >= 2 }.map { $0.sorted { $0.box.minX < $1.box.minX } }
        guard candidates.count >= 2 else { return nil }
        let tolerance = pieces.map { $0.box.height }.sorted()[pieces.count / 2] * 1.35
        var columns: [(x: CGFloat, hits: Int)] = []
        for line in candidates {
            var used = Set<Int>()
            for part in line {
                if let i = columns.indices.first(where: { abs(columns[$0].x - part.box.minX) <= tolerance }) {
                    if used.insert(i).inserted { columns[i].hits += 1 }
                } else {
                    guard columns.count < 128 else { return nil }
                    used.insert(columns.count)
                    columns.append((part.box.minX, 1))
                }
            }
        }
        let anchors = columns.filter { $0.hits >= 2 }.map(\.x).sorted()
        guard anchors.count >= 2, anchors.count * lines.count <= 32768 else { return nil }
        var result: [[String]] = []
        for line in lines {
            var row = Array(repeating: "", count: anchors.count)
            for part in line.sorted(by: { $0.box.minX < $1.box.minX }) {
                guard let index = anchors.lastIndex(where: { $0 <= part.box.minX + tolerance }) else { continue }
                row[index] += (row[index].isEmpty ? "" : " ") + part.text
            }
            if row.contains(where: { !$0.isEmpty }) { result.append(row) }
        }
        guard result.filter({ $0.filter { !$0.isEmpty }.count >= 2 }).count >= 2 else { return nil }
        return CaptureTable(rows: result)
    }
}

struct CaptureDocument: Codable {
    let text: String
    let tables: [CaptureTable]

    static func recognize(_ image: CGImage, detectStructure: Bool = true) async throws -> CaptureDocument {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), detectStructure {
            var request = RecognizeDocumentsRequest()
            request.barcodeDetectionOptions.enabled = false
            request.textRecognitionOptions.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"].map { Locale.Language(identifier: $0) }
            if let documents = try? await request.perform(on: image), !documents.isEmpty {
                let tables = documents.flatMap { $0.document.tables }.prefix(16).compactMap { table -> CaptureTable? in
                    let h = table.rows.count, w = table.columns.count
                    guard h >= 2, (2...128).contains(w), h <= 32768 / w else { return nil }
                    var spans: [CaptureTable.Span] = []
                    var rows = Array(repeating: Array(repeating: "", count: w), count: h)
                    for r in 0..<h {
                        for c in 0..<w {
                            guard let cell = table.cell(row: r, col: c),
                                  cell.rowRange.lowerBound == r, cell.columnRange.lowerBound == c,
                                  cell.rowRange.upperBound < h, cell.columnRange.upperBound < w else { continue }
                            rows[r][c] = cell.content.text.transcript
                            if cell.rowRange.count > 1 || cell.columnRange.count > 1 {
                                spans.append(.init(row: r, column: c, height: cell.rowRange.count, width: cell.columnRange.count))
                            }
                        }
                    }
                    guard rows.filter({ $0.filter { !$0.isEmpty }.count > 1 }).count >= 2 else { return nil }
                    return CaptureTable(rows: rows, spans: spans)
                }
                if !tables.isEmpty {
                    let text = documents.map { $0.document.text.transcript }.joined(separator: "\n")
                    return CaptureDocument(text: text.isEmpty ? tables.map { $0.export().text }.joined(separator: "\n") : text, tables: tables)
                }
                let pieces = documents.flatMap { $0.document.text.lines }.compactMap { line -> CaptureTable.Piece? in
                    guard let value = line.topCandidates(1).first?.string else { return nil }
                    return .init(text: value, box: line.boundingBox.cgRect)
                }
                let text = documents.map { $0.document.text.transcript }.joined(separator: "\n")
                if !text.isEmpty {
                    return CaptureDocument(text: text, tables: CaptureTable.aligned(pieces).map { [$0] } ?? [])
                }
            }
        }
        #endif
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: image).perform([request])
        let pieces = (request.results ?? []).compactMap { line -> CaptureTable.Piece? in
            guard let value = line.topCandidates(1).first?.string else { return nil }
            return .init(text: value, box: line.boundingBox)
        }
        return CaptureDocument(text: pieces.map(\.text).joined(separator: "\n"),
                               tables: CaptureTable.aligned(pieces).map { [$0] } ?? [])
    }
}
