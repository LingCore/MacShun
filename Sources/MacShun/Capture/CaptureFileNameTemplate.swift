// SPDX-License-Identifier: MIT

import CoreGraphics
import Foundation

/// 截图保存文件名模板展开与安全清洗（参考 WinShun `FileNameTemplate.h`，#778）。
/// 支持 `{yyyy}`, `{yy}`, `{MM}`, `{dd}`, `{HH}`, `{mm}`, `{ss}`, `{yyyyMMdd}`, `{HHmmss}`, `{w}`, `{h}`, `{app}`。
/// 可选字段（`{w}`、`{h}`、`{app}`）为空时自动折叠相邻分隔符；非法路径字符统一清洗。
enum CaptureFileNameTemplate {
    static let maxStemLength = 120
    static var defaultTemplate: String { L("截图 {yyyy}-{MM}-{dd} {HH}.{mm}.{ss}") }

    struct Placeholder: Identifiable {
        let token: String
        let label: String
        var id: String { token }
    }

    static var placeholders: [Placeholder] {
        [
            .init(token: "{yyyyMMdd}", label: L("日期")),
            .init(token: "{HHmmss}", label: L("时间")),
            .init(token: "{w}x{h}", label: L("尺寸")),
            .init(token: "{app}", label: L("应用名")),
        ]
    }

    static func formatStem(
        _ format: String,
        date: Date = Date(),
        pixelSize: CGSize = .zero,
        appName: String? = nil,
        fallbackDefault: String? = nil
    ) -> String {
        let trimmed = stripKnownExtension(format.trimmingCharacters(in: .whitespacesAndNewlines))
        let template = trimmed.isEmpty ? (fallbackDefault ?? defaultTemplate) : trimmed

        let cal = Calendar(identifier: .gregorian)
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = comps.year ?? 2000
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0
        let second = comps.second ?? 0

        let yyyy = String(format: "%04d", year)
        let yy = String(format: "%02d", year % 100)
        let MM = String(format: "%02d", month)
        let dd = String(format: "%02d", day)
        let HH = String(format: "%02d", hour)
        let mm = String(format: "%02d", minute)
        let ss = String(format: "%02d", second)

        let width = Int(pixelSize.width.rounded())
        let height = Int(pixelSize.height.rounded())
        let hasSize = width > 0 && height > 0
        let cleanApp = sanitizePart(appName ?? "")

        let chars = Array(template)
        var out = ""
        out.reserveCapacity(chars.count + 24)
        var i = 0

        func collapseOptionalSeparator() {
            if out.isEmpty {
                if i < chars.count && isSeparator(chars[i]) { i += 1 }
            } else if let last = out.last, isSeparator(last),
                      i >= chars.count || isSeparator(chars[i]) {
                out.removeLast()
            }
        }

        while i < chars.count {
            // 尺寸未知时整体折叠 `{w}x{h}` / `{w}×{h}`。
            if !hasSize, matchesLiteral(chars, at: i, "{w}") {
                let afterW = i + 3
                if afterW < chars.count,
                   (chars[afterW] == "x" || chars[afterW] == "X" || chars[afterW] == "×"),
                   matchesLiteral(chars, at: afterW + 1, "{h}") {
                    i = afterW + 4
                    collapseOptionalSeparator()
                    continue
                }
            }

            if chars[i] == "{", let close = chars[(i + 1)...].firstIndex(of: "}"), close > i + 1 {
                let token = String(chars[(i + 1)..<close])
                var matched = true
                var optionalEmpty = false
                var value = ""
                switch token {
                case "yyyy": value = yyyy
                case "yy": value = yy
                case "MM": value = MM
                case "dd": value = dd
                case "HH": value = HH
                case "mm": value = mm
                case "ss": value = ss
                case "yyyyMMdd": value = yyyy + MM + dd
                case "HHmmss": value = HH + mm + ss
                case "w":
                    if hasSize { value = String(width) } else { optionalEmpty = true }
                case "h":
                    if hasSize { value = String(height) } else { optionalEmpty = true }
                case "app":
                    if !cleanApp.isEmpty { value = cleanApp } else { optionalEmpty = true }
                default:
                    matched = false
                }
                if matched {
                    i = close + 1
                    if optionalEmpty {
                        collapseOptionalSeparator()
                    } else {
                        out.append(value)
                    }
                    continue
                }
            }

            out.append(chars[i])
            i += 1
        }

        var clean = sanitizePart(out)
        trimLeadingAndTrailingDotsSpaces(&clean)
        if clean.count > maxStemLength {
            clean = String(clean.prefix(maxStemLength))
            trimLeadingAndTrailingDotsSpaces(&clean)
        }
        if clean.isEmpty {
            return L("截图 %@", "\(yyyy)-\(MM)-\(dd) \(HH).\(mm).\(ss)")
        }
        return clean
    }

    private static func isSeparator(_ ch: Character) -> Bool {
        ch == "_" || ch == "-" || ch == " "
    }

    private static func matchesLiteral(_ chars: [Character], at index: Int, _ literal: String) -> Bool {
        let target = Array(literal)
        guard index + target.count <= chars.count else { return false }
        for offset in 0..<target.count where chars[index + offset] != target[offset] {
            return false
        }
        return true
    }

    private static func stripKnownExtension(_ text: String) -> String {
        let lower = text.lowercased()
        for ext in [".png", ".jpg", ".jpeg", ".bmp", ".tif", ".tiff", ".webp", ".pdf"] {
            if lower.count > ext.count && lower.hasSuffix(ext) {
                return String(text.dropLast(ext.count))
            }
        }
        return text
    }

    private static func sanitizePart(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        let forbidden: Set<Character> = ["<", ">", ":", "\"", "/", "\\", "|", "?", "*"]
        for ch in raw {
            if ch.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
                continue
            }
            out.append(forbidden.contains(ch) ? "_" : ch)
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func trimLeadingAndTrailingDotsSpaces(_ value: inout String) {
        while let first = value.first, first == "." || first.isWhitespace {
            value.removeFirst()
        }
        while let last = value.last, last == "." || last.isWhitespace {
            value.removeLast()
        }
    }
}
