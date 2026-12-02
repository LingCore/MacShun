// SPDX-License-Identifier: MIT

import AppKit
import SwiftUI

/// 解析剪贴板中的颜色值文本（HEX / RGB / RGBA / HSL / HSLA），用于列表色块与多格式一键复制。
struct ClipboardColorInfo: Equatable, Hashable {
    struct Notation: Equatable, Hashable, Identifiable {
        let label: String
        let value: String
        var id: String { "\(label):\(value)" }
    }

    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    var isTranslucent: Bool { alpha < 0.999 }

    var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    var opaqueSwiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: 1)
    }

    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    var hexString: String {
        let r = Int((red * 255).rounded())
        let g = Int((green * 255).rounded())
        let b = Int((blue * 255).rounded())
        let a = Int((alpha * 255).rounded())
        if isTranslucent {
            return String(format: "#%02X%02X%02X%02X", r, g, b, a)
        }
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    var rgbString: String {
        let r = Int((red * 255).rounded())
        let g = Int((green * 255).rounded())
        let b = Int((blue * 255).rounded())
        if isTranslucent {
            return "rgba(\(r), \(g), \(b), \(Self.formatAlpha(alpha)))"
        }
        return "rgb(\(r), \(g), \(b))"
    }

    var hslString: String {
        let (h, s, l) = Self.rgbToHSL(r: red, g: green, b: blue)
        let hi = Int(h.rounded())
        let si = Int((s * 100).rounded())
        let li = Int((l * 100).rounded())
        if isTranslucent {
            return "hsla(\(hi), \(si)%, \(li)%, \(Self.formatAlpha(alpha)))"
        }
        return "hsl(\(hi), \(si)%, \(li)%)"
    }

    var argbHexString: String {
        let r = Int((red * 255).rounded())
        let g = Int((green * 255).rounded())
        let b = Int((blue * 255).rounded())
        let a = Int((alpha * 255).rounded())
        return String(format: "#%02X%02X%02X%02X", a, r, g, b)
    }

    var notations: [Notation] {
        var list = [
            Notation(label: "HEX", value: hexString),
            Notation(label: "RGB", value: rgbString),
            Notation(label: "HSL", value: hslString),
        ]
        if isTranslucent {
            list.append(Notation(label: "ARGB", value: argbHexString))
        }
        return list
    }

    /// 识别单条文本是否为颜色值。过长或含换行的文本直接忽略，避免误判普通段落。
    static func parse(_ raw: String) -> ClipboardColorInfo? {
        guard raw.utf8.count <= 64 else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isNewline) else { return nil }
        let cleaned = trimmed.hasSuffix(";") ? String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces) : trimmed
        guard !cleaned.isEmpty else { return nil }

        if cleaned.hasPrefix("#") {
            return parseHex(String(cleaned.dropFirst()))
        }
        let lower = cleaned.lowercased()
        if lower.hasPrefix("rgba(") || lower.hasPrefix("rgb(") {
            return parseRGB(lower)
        }
        if lower.hasPrefix("hsla(") || lower.hasPrefix("hsl(") {
            return parseHSL(lower)
        }
        return nil
    }

    private static func parseHex(_ hex: String) -> ClipboardColorInfo? {
        let chars = Array(hex)
        guard chars.allSatisfy(\.isHexDigit) else { return nil }
        func nibble(_ c: Character) -> Int? { Int(String(c), radix: 16) }
        func byte(_ a: Character, _ b: Character) -> Int? { Int(String([a, b]), radix: 16) }

        switch chars.count {
        case 3:
            guard let r = nibble(chars[0]), let g = nibble(chars[1]), let b = nibble(chars[2]) else { return nil }
            return ClipboardColorInfo(red: Double(r * 17) / 255, green: Double(g * 17) / 255, blue: Double(b * 17) / 255, alpha: 1)
        case 4:
            guard let r = nibble(chars[0]), let g = nibble(chars[1]), let b = nibble(chars[2]), let a = nibble(chars[3]) else { return nil }
            return ClipboardColorInfo(red: Double(r * 17) / 255, green: Double(g * 17) / 255, blue: Double(b * 17) / 255, alpha: Double(a * 17) / 255)
        case 6:
            guard let r = byte(chars[0], chars[1]), let g = byte(chars[2], chars[3]), let b = byte(chars[4], chars[5]) else { return nil }
            return ClipboardColorInfo(red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255, alpha: 1)
        case 8:
            guard let r = byte(chars[0], chars[1]), let g = byte(chars[2], chars[3]), let b = byte(chars[4], chars[5]), let a = byte(chars[6], chars[7]) else { return nil }
            return ClipboardColorInfo(red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255, alpha: Double(a) / 255)
        default:
            return nil
        }
    }

    private static func splitFunctionArgs(_ lower: String, prefix: String) -> [String]? {
        guard lower.hasPrefix(prefix), lower.hasSuffix(")") else { return nil }
        let inner = String(lower.dropFirst(prefix.count).dropLast()).trimmingCharacters(in: .whitespaces)
        guard !inner.isEmpty else { return nil }
        if inner.contains(",") {
            let parts = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            return parts.allSatisfy({ !$0.isEmpty }) ? parts : nil
        }
        // CSS Color 4 空格写法：rgb(255 128 0 / 50%)
        let slashParts = inner.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
        guard slashParts.count <= 2 else { return nil }
        var args = slashParts[0].split(whereSeparator: \.isWhitespace).map(String.init)
        if slashParts.count == 2 {
            let alphaPart = slashParts[1].trimmingCharacters(in: .whitespaces)
            guard !alphaPart.isEmpty else { return nil }
            args.append(alphaPart)
        }
        return args
    }

    private static func parseRGB(_ lower: String) -> ClipboardColorInfo? {
        let prefix = lower.hasPrefix("rgba(") ? "rgba(" : "rgb("
        guard let args = splitFunctionArgs(lower, prefix: prefix), args.count == 3 || args.count == 4 else { return nil }
        func channel(_ s: String) -> Double? {
            if s.hasSuffix("%") {
                guard let v = Double(s.dropLast()), v >= 0, v <= 100 else { return nil }
                return v / 100
            }
            guard let v = Double(s), v >= 0, v <= 255 else { return nil }
            return v / 255
        }
        guard let r = channel(args[0]), let g = channel(args[1]), let b = channel(args[2]) else { return nil }
        let a: Double
        if args.count == 4 {
            guard let parsed = parseAlpha(args[3]) else { return nil }
            a = parsed
        } else {
            a = 1
        }
        return ClipboardColorInfo(red: r, green: g, blue: b, alpha: a)
    }

    private static func parseHSL(_ lower: String) -> ClipboardColorInfo? {
        let prefix = lower.hasPrefix("hsla(") ? "hsla(" : "hsl("
        guard let args = splitFunctionArgs(lower, prefix: prefix), args.count == 3 || args.count == 4 else { return nil }
        let hueStr = args[0].hasSuffix("deg") ? String(args[0].dropLast(3)) : args[0]
        guard let rawH = Double(hueStr), rawH.isFinite else { return nil }
        guard args[1].hasSuffix("%"), let sVal = Double(args[1].dropLast()), sVal >= 0, sVal <= 100,
              args[2].hasSuffix("%"), let lVal = Double(args[2].dropLast()), lVal >= 0, lVal <= 100
        else { return nil }
        let a: Double
        if args.count == 4 {
            guard let parsed = parseAlpha(args[3]) else { return nil }
            a = parsed
        } else {
            a = 1
        }
        var h = rawH.truncatingRemainder(dividingBy: 360)
        if h < 0 { h += 360 }
        let (r, g, b) = hslToRGB(h: h, s: sVal / 100, l: lVal / 100)
        return ClipboardColorInfo(red: r, green: g, blue: b, alpha: a)
    }

    private static func parseAlpha(_ s: String) -> Double? {
        if s.hasSuffix("%") {
            guard let v = Double(s.dropLast()), v >= 0, v <= 100 else { return nil }
            return v / 100
        }
        guard let v = Double(s), v >= 0, v <= 1 else { return nil }
        return v
    }

    private static func formatAlpha(_ alpha: Double) -> String {
        let rounded = (alpha * 100).rounded() / 100
        let text = String(format: "%.2f", rounded)
            .replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\.$", with: "", options: .regularExpression)
        return text
    }

    private static func hslToRGB(h: Double, s: Double, l: Double) -> (Double, Double, Double) {
        let c = (1 - abs(2 * l - 1)) * s
        let x = c * (1 - abs((h / 60).truncatingRemainder(dividingBy: 2) - 1))
        let m = l - c / 2
        let (r1, g1, b1): (Double, Double, Double)
        switch h {
        case ..<60: (r1, g1, b1) = (c, x, 0)
        case ..<120: (r1, g1, b1) = (x, c, 0)
        case ..<180: (r1, g1, b1) = (0, c, x)
        case ..<240: (r1, g1, b1) = (0, x, c)
        case ..<300: (r1, g1, b1) = (x, 0, c)
        default: (r1, g1, b1) = (c, 0, x)
        }
        return (min(max(r1 + m, 0), 1), min(max(g1 + m, 0), 1), min(max(b1 + m, 0), 1))
    }

    private static func rgbToHSL(r: Double, g: Double, b: Double) -> (Double, Double, Double) {
        let maxV = max(r, g, b)
        let minV = min(r, g, b)
        let l = (maxV + minV) / 2
        let d = maxV - minV
        if d < 1e-6 { return (0, 0, l) }
        let s = l > 0.5 ? d / (2 - maxV - minV) : d / (maxV + minV)
        var h: Double
        if maxV == r {
            h = (g - b) / d + (g < b ? 6 : 0)
        } else if maxV == g {
            h = (b - r) / d + 2
        } else {
            h = (r - g) / d + 4
        }
        h *= 60
        return (h, min(max(s, 0), 1), min(max(l, 0), 1))
    }
}

/// 颜色值色块预览：半透明颜色左侧展示实色、右侧在棋盘格上叠加半透明效果。
struct ClipboardColorSwatch: View {
    let color: ClipboardColorInfo
    var cornerRadius: CGFloat = 6
    var checkerSize: CGFloat = 5

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if color.isTranslucent {
                    HStack(spacing: 0) {
                        color.opaqueSwiftUIColor
                        ZStack {
                            CheckerboardView(cellSize: checkerSize)
                            color.swiftUIColor
                        }
                    }
                } else {
                    color.opaqueSwiftUIColor
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.18), lineWidth: 1)
        }
    }
}

private struct CheckerboardView: View {
    let cellSize: CGFloat

    var body: some View {
        Canvas { context, size in
            let cols = Int(ceil(size.width / cellSize))
            let rows = Int(ceil(size.height / cellSize))
            for row in 0..<rows {
                for col in 0..<cols {
                    let dark = (row + col).isMultiple(of: 2)
                    let rect = CGRect(x: CGFloat(col) * cellSize, y: CGFloat(row) * cellSize, width: cellSize, height: cellSize)
                    context.fill(Path(rect), with: .color(dark ? Color.primary.opacity(0.16) : Color.primary.opacity(0.04)))
                }
            }
        }
    }
}
