// SPDX-License-Identifier: MIT

import Vision

enum CaptureRedaction {
    static let queue = DispatchQueue(label: "MacShun.CaptureRedaction", qos: .userInitiated)

    private static let contacts: NSRegularExpression = {
        let mailbox = #"(?<![a-z0-9._%+@-])[a-z0-9_%+-]+(?:\.[a-z0-9_%+-]+)*[\p{Zs}]?@[\p{Zs}]?"#
        let label = #"[a-z0-9](?:[a-z0-9-]*[a-z0-9])?"#
        // 快速识别偶尔会在域名的点后插入空格。先匹配连续域名，以免把下一句也框进去。
        let domain = #"(?:(?:\#(label)\.)+[a-z]{2,}|(?:\#(label)\.[\p{Zs}]?)+[a-z]{2,})(?![a-z0-9@-])"#
        let mobile = #"(?<![a-z0-9+@])(?:\+86[\p{Zs}-]*)?1[3-9][0-9][\p{Zs}-]?[0-9]{4}[\p{Zs}-]?[0-9]{4}(?![a-z0-9@])"#
        return try! NSRegularExpression(pattern: "\(mailbox)\(domain)|\(mobile)", options: [.caseInsensitive])
    }()

    static func contactRanges(in line: String) -> [Range<String.Index>] {
        contacts.matches(in: line, range: NSRange(line.startIndex..., in: line))
            .compactMap { Range($0.range, in: line) }
    }

    enum Scope: Codable, Equatable {
        case sensitive, allText, keyword(String)
    }

    private static let identifiers = try! NSRegularExpression(
        pattern: #"(?<![0-9a-z])[1-9][0-9]{5}(?:19|20)[0-9]{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12][0-9]|3[01])[0-9]{3}[0-9x](?![0-9a-z])"#,
        options: .caseInsensitive)
    private static let cards = try! NSRegularExpression(
        pattern: #"(?<![0-9a-z])[34569](?:[ -]?[0-9]){12,18}(?![0-9a-z])"#, options: .caseInsensitive)
    // 也匹配中文标签“密码”“口令”。
    private static let secret = try! NSRegularExpression(
        pattern: #"(?i)(?<![a-z0-9])(?:(?:password|passwd|pwd|secret|token|api[ _-]?key|access[ _-]?key|\u5bc6\u7801|\u53e3\u4ee4)\s*[:=]\s*["']?|bearer\s+)([^\s"',;]{4,})"#)
    private static let address = try! NSRegularExpression(
        pattern: #"(?i)(?<![0-9a-z.])(?:(?:(?:25[0-5]|2[0-4][0-9]|1?[0-9]{1,2})\.){3}(?:25[0-5]|2[0-4][0-9]|1?[0-9]{1,2})|(?:[a-f0-9]{2}[:-]){5}[a-f0-9]{2})(?![0-9a-z.])"#)

    private static func validCard(_ value: Substring) -> Bool {
        let digits = value.compactMap(\.wholeNumberValue)
        guard (13...19).contains(digits.count), Set(digits).count > 1 else { return false }
        var sum = 0
        for (i, digit) in digits.reversed().enumerated() {
            let n = i.isMultiple(of: 2) ? digit : digit * 2
            sum += n > 9 ? n - 9 : n
        }
        return sum.isMultiple(of: 10)
    }

    static func ranges(in line: String, scope: Scope) -> [Range<String.Index>] {
        // 全角 ASCII 到半角是等长映射，保持 Vision 使用的 UTF-16 偏移。
        let text = String(String.UnicodeScalarView(line.unicodeScalars.map {
            (0xff01...0xff5e).contains($0.value) ? UnicodeScalar($0.value - 0xfee0)! : $0
        }))
        let all = NSRange(text.startIndex..., in: text)
        var hits: [NSRange] = []
        switch scope {
        case .allText: return line.isEmpty ? [] : [line.startIndex..<line.endIndex]
        case .keyword(let value):
            guard !value.isEmpty else { return [] }
            var from = line.startIndex
            var found: [Range<String.Index>] = []
            while from < line.endIndex, let next = line.range(of: value, options: [.caseInsensitive, .widthInsensitive], range: from..<line.endIndex) {
                found.append(next)
                from = next.upperBound
            }
            return found
        case .sensitive:
            hits = contactRanges(in: text).map { NSRange($0, in: text) }
            for rule in [identifiers, address] { hits += rule.matches(in: text, range: all).map(\.range) }
            hits += secret.matches(in: text, range: all).map { $0.range(at: 1) }
            for match in cards.matches(in: text, range: all) {
                if let r = Range(match.range, in: text), validCard(text[r]) { hits.append(match.range) }
            }
        }
        var merged: [NSRange] = []
        for range in hits.sorted(by: { $0.location < $1.location }) {
            if let last = merged.last, NSIntersectionRange(last, range).length > 0 {
                merged[merged.count - 1] = NSUnionRange(last, range)
            } else { merged.append(range) }
        }
        return merged.compactMap { Range($0, in: line) }
    }

    /// 返回图片坐标（左下为原点），向外留出余量并对齐实际像素。
    /// 打包版自动通过短命子进程执行，支持取消且不在主进程常驻 Vision 模型。
    static func recognize(in image: CGImage, scope: Scope = .sensitive, isCancelled: @escaping @Sendable () -> Bool = { false }) throws -> [CGRect] {
        try ContentExtractor.recognizeRedactionInSubprocess(in: image, scope: scope, isCancelled: isCancelled)
    }

    static func recognizeInProcess(in image: CGImage, scope: Scope = .sensitive) throws -> [CGRect] {
        try autoreleasepool {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
            request.usesLanguageCorrection = false
            var requests = [request]
            if scope == .sensitive {
                // 快速英文模型保留邮箱内的标点及逐字符框，中文模型补充混合语言行。
                let ascii = VNRecognizeTextRequest()
                ascii.recognitionLevel = .fast
                ascii.recognitionLanguages = ["en-US"]
                ascii.usesLanguageCorrection = false
                requests.insert(ascii, at: 0)
            }
            try VNImageRequestHandler(cgImage: image).perform(requests)
            let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            let boxes = requests.flatMap { $0.results ?? [] }.flatMap { observation -> [CGRect] in
                guard let text = observation.topCandidates(1).first else { return [] }
                return ranges(in: text.string, scope: scope).compactMap { range in
                    let normalized = (try? text.boundingBox(for: range))?.boundingBox ?? observation.boundingBox
                    let box = VNImageRectForNormalizedRect(normalized, image.width, image.height)
                    let margin = max(2, box.height * 0.16)
                    let padded = box.insetBy(dx: -margin, dy: -margin).integral.intersection(bounds)
                    return padded.isEmpty ? nil : padded
                }
            }
            var merged: [CGRect] = []
            for box in boxes {
                if let i = merged.firstIndex(where: { candidate in
                    let common = candidate.intersection(box)
                    return !common.isNull && common.width * common.height >
                        0.5 * min(candidate.width * candidate.height, box.width * box.height)
                }) { merged[i] = merged[i].union(box) }
                else { merged.append(box) }
            }
            return merged
        }
    }
}
