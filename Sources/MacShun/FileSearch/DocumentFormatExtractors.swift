// SPDX-License-Identifier: MIT

import Foundation

/// 原生 RTF、EPUB 电子书与伪装 `.doc`/`.wps`（RTF / HTML / MHTML / Word 2003 XML）正文提取（移植自 Win顺 `src/extract/`）。
/// 纯 Swift 无 AppKit 依赖，可在任意后台线程安全运行，且严格遵守字节上限防止内存膨胀。
enum DocumentFormatExtractors {
    // MARK: - RTF

    static func looksLikeRTF(_ data: Data) -> Bool {
        var i = data.startIndex
        if data.count >= 3, data[i] == 0xEF, data[data.index(after: i)] == 0xBB, data[data.index(i, offsetBy: 2)] == 0xBF {
            i = data.index(i, offsetBy: 3)
        }
        while i < data.endIndex, Self.isASCIIWhitespace(data[i]) {
            i = data.index(after: i)
        }
        guard data.distance(from: i, to: data.endIndex) >= 5 else { return false }
        let b0 = data[i]
        let b1 = data[data.index(i, offsetBy: 1)]
        let b2 = Self.lowerASCII(data[data.index(i, offsetBy: 2)])
        let b3 = Self.lowerASCII(data[data.index(i, offsetBy: 3)])
        let b4 = Self.lowerASCII(data[data.index(i, offsetBy: 4)])
        return b0 == 0x7B && b1 == 0x5C && b2 == 0x72 && b3 == 0x74 && b4 == 0x66 // {\rtf
    }

    static func extractRTF(_ data: Data, maxBytes: Int = ContentExtractor.maxTextBytes) -> String? {
        guard looksLikeRTF(data) else { return nil }
        let bytes = Array(data)
        let count = bytes.count
        var i = 0
        if count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF { i = 3 }
        while i < count, isASCIIWhitespace(bytes[i]) { i += 1 }

        struct State {
            var uc: Int = 1
            var codePage: UInt32 = 0
            var skip = false
            var inFontTbl = false
            var fontID = -1
        }

        let skippedDestinations: Set<String> = [
            "bkmkend", "bkmkstart", "blipuid", "colorschememapping", "colortbl", "datafield", "datastore",
            "fldinst", "fonttbl", "info", "latentstyles", "listoverridetable", "listtable", "mmathpr",
            "nonshppict", "objclass", "objdata", "object", "objname", "pgdsctbl", "pict", "private1",
            "revtbl", "rsidtbl", "rxe", "stylesheet", "tc", "themedata", "xe", "xmlnstbl",
        ]

        var docCodePage: UInt32 = 1252
        var explicitDocCodePage = false
        var defaultFontID = -1
        var fontCodePages: [Int: UInt32] = [:]
        var stack: [State] = []
        stack.reserveCapacity(32)
        var cur = State()
        var pending: [UInt8] = []
        pending.reserveCapacity(256)

        var output = ""
        output.reserveCapacity(min(maxBytes, 16_384))

        func activeCodePage() -> UInt32 {
            if cur.codePage != 0 { return cur.codePage }
            if !explicitDocCodePage, defaultFontID >= 0, let cp = fontCodePages[defaultFontID] {
                return cp
            }
            return docCodePage
        }

        func appendOutput(_ str: String) {
            guard output.utf8.count < maxBytes else { return }
            output += str
        }

        func flushPending() {
            guard !pending.isEmpty else { return }
            defer { pending.removeAll(keepingCapacity: true) }
            guard !cur.skip, output.utf8.count < maxBytes else { return }
            let raw = Data(pending)
            if let decoded = decodeCodePage(raw, codePage: activeCodePage()) {
                appendOutput(decoded)
            }
        }

        func flushPendingIfLarge() {
            guard pending.count >= 4096 else { return }
            // 在 ASCII 字节边界冲刷，避免把多字节 GBK/UTF-8 序列拦腰截断；超过 8192 字节强制冲刷防内存膨胀。
            if pending.count >= 8192 || pending.last.map({ $0 < 0x80 }) == true {
                flushPending()
            }
        }

        var groupJustOpened = false
        var skipAnsiChars = 0

        while i < count, output.utf8.count < maxBytes {
            let ch = bytes[i]
            if ch == 0x7B { // '{'
                flushPending()
                skipAnsiChars = 0
                if stack.count < 256 { stack.append(cur) }
                groupJustOpened = true
                i += 1
                continue
            }
            if ch == 0x7D { // '}'
                flushPending()
                skipAnsiChars = 0
                groupJustOpened = false
                if let prev = stack.popLast() { cur = prev }
                i += 1
                continue
            }
            if ch == 0x0D || ch == 0x0A {
                i += 1
                continue
            }
            if ch != 0x5C { // not '\'
                groupJustOpened = false
                if cur.inFontTbl && ch == 0x3B { // ';'
                    cur.fontID = -1
                    i += 1
                    continue
                }
                if skipAnsiChars > 0 {
                    skipAnsiChars -= 1
                    i += 1
                    continue
                }
                if !cur.skip {
                    pending.append(ch)
                    flushPendingIfLarge()
                }
                i += 1
                continue
            }

            // 反斜杠控制符号或控制字
            i += 1
            guard i < count else { break }
            let next = bytes[i]
            if !isASCIIAlpha(next) {
                i += 1
                if next == 0x27 { // \'hh
                    groupJustOpened = false
                    if i + 1 < count, let hi = hexValue(bytes[i]), let lo = hexValue(bytes[i + 1]) {
                        i += 2
                        if skipAnsiChars > 0 {
                            skipAnsiChars -= 1
                        } else if !cur.skip {
                            pending.append(UInt8((hi << 4) | lo))
                            flushPendingIfLarge()
                        }
                    }
                    continue
                }
                flushPending()
                skipAnsiChars = 0
                if next == 0x2A { // \*
                    if groupJustOpened { cur.skip = true }
                    groupJustOpened = false
                    continue
                }
                groupJustOpened = false
                if cur.skip { continue }
                switch next {
                case 0x5C, 0x7B, 0x7D: appendOutput(String(UnicodeScalar(next)))
                case 0x7E: appendOutput(" ")
                case 0x5F: appendOutput("-")
                case 0x0D, 0x0A: appendOutput("\n")
                default: break
                }
                continue
            }

            let wordStart = i
            while i < count, isASCIIAlpha(bytes[i]) { i += 1 }
            let wordLen = min(i - wordStart, 32)
            var wordBytes: [UInt8] = []
            wordBytes.reserveCapacity(wordLen)
            for k in wordStart ..< (wordStart + wordLen) { wordBytes.append(lowerASCII(bytes[k])) }
            let word = String(decoding: wordBytes, as: UTF8.self)

            var hasParam = false
            var param: Int64 = 0
            if i < count && (bytes[i] == 0x2D || isASCIIDigit(bytes[i])) {
                hasParam = true
                let negative = bytes[i] == 0x2D
                if negative { i += 1 }
                var mag: UInt64 = 0
                while i < count, isASCIIDigit(bytes[i]) {
                    if mag < 1_000_000_000 { mag = mag * 10 + UInt64(bytes[i] - 0x30) }
                    i += 1
                }
                param = negative ? -Int64(mag) : Int64(mag)
            }
            if i < count, bytes[i] == 0x20 { i += 1 }

            if word == "bin" {
                flushPending()
                skipAnsiChars = 0
                groupJustOpened = false
                if hasParam && param > 0 {
                    i += Int(min(UInt64(param), UInt64(count - i)))
                }
                continue
            }

            let wasGroupStart = groupJustOpened
            groupJustOpened = false

            if wasGroupStart && word == "fonttbl" {
                flushPending()
                cur.skip = true
                cur.inFontTbl = true
                cur.fontID = -1
                continue
            }
            if wasGroupStart && skippedDestinations.contains(word) {
                flushPending()
                cur.skip = true
                continue
            }

            if cur.inFontTbl {
                if word == "f", hasParam, (0...65535).contains(param) {
                    cur.fontID = Int(param)
                } else if word == "fcharset", hasParam, (0...65535).contains(param), cur.fontID >= 0 {
                    if let cp = charsetToCodePage(Int(param)) { fontCodePages[cur.fontID] = cp }
                } else if word == "cpg", hasParam, (1...65535).contains(param), cur.fontID >= 0 {
                    fontCodePages[cur.fontID] = UInt32(param)
                }
                continue
            }

            if word == "ansicpg", hasParam, (1...65535).contains(param) {
                flushPending()
                docCodePage = UInt32(param)
                explicitDocCodePage = true
                continue
            }
            if word == "deff", hasParam, (0...65535).contains(param) {
                defaultFontID = Int(param)
                continue
            }
            if word == "mac" { flushPending(); docCodePage = 10000; continue }
            if word == "pc" { flushPending(); docCodePage = 437; continue }
            if word == "pca" { flushPending(); docCodePage = 850; continue }
            if word == "uc", hasParam, param >= 0 {
                cur.uc = Int(min(param, 16))
                continue
            }
            if word == "f", hasParam {
                flushPending()
                cur.codePage = fontCodePages[Int(param)] ?? 0
                continue
            }

            if cur.skip { continue }

            if word == "u", hasParam {
                flushPending()
                let raw = param < 0 ? param + 65_536 : param
                if raw >= 0 && raw <= 0xFFFF, let scalar = Unicode.Scalar(UInt32(raw)) {
                    appendOutput(String(scalar))
                } else if raw > 0xFFFF && raw <= 0x10_FFFF, let scalar = Unicode.Scalar(UInt32(raw)) {
                    appendOutput(String(scalar))
                }
                skipAnsiChars = cur.uc
                continue
            }

            flushPending()
            skipAnsiChars = 0

            switch word {
            case "par", "line", "page", "sect", "row": appendOutput("\n")
            case "tab", "cell": appendOutput("\t")
            case "emdash": appendOutput("—")
            case "endash": appendOutput("–")
            case "lquote": appendOutput("‘")
            case "rquote": appendOutput("’")
            case "ldblquote": appendOutput("“")
            case "rdblquote": appendOutput("”")
            case "bullet": appendOutput("•")
            case "enspace", "emspace", "qmspace": appendOutput(" ")
            default: break
            }
        }

        flushPending()
        return output.contains(where: { !$0.isWhitespace }) ? ContentExtractor.truncated(output, maxBytes: maxBytes) : nil
    }

    private static func charsetToCodePage(_ charset: Int) -> UInt32? {
        switch charset {
        case 0: 1252
        case 77: 10000
        case 128: 932
        case 129: 949
        case 130: 1361
        case 134: 936
        case 136: 950
        case 161: 1253
        case 162: 1254
        case 163: 1258
        case 177: 1255
        case 178: 1256
        case 186: 1257
        case 204: 1251
        case 222: 874
        case 238: 1250
        default: nil
        }
    }

    private static func decodeCodePage(_ data: Data, codePage: UInt32) -> String? {
        if codePage == 65001, let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        let cfEnc: CFStringEncoding = switch codePage {
        case 936: CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        case 950: CFStringEncoding(CFStringEncodings.big5.rawValue)
        case 932: CFStringEncoding(CFStringEncodings.shiftJIS.rawValue)
        case 949: CFStringEncoding(CFStringEncodings.EUC_KR.rawValue)
        case 10000: CFStringEncoding(CFStringBuiltInEncodings.macRoman.rawValue)
        default: CFStringConvertWindowsCodepageToEncoding(codePage)
        }
        if cfEnc != kCFStringEncodingInvalidId {
            let nsEnc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEnc))
            if let s = String(data: data, encoding: nsEnc) { return s }
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252)
    }

    // MARK: - EPUB

    static func extractEPUB(url: URL, maxBytes: Int = ContentExtractor.maxTextBytes) -> String? {
        guard let zip = ZipReader(url: url) else { return nil }
        guard let containerData = zip.read("META-INF/container.xml"),
              let opfPath = parseContainerOPF(containerData),
              let opfData = readZipCaseInsensitive(zip, path: opfPath)
        else { return nil }

        let package = parseOPF(opfData, opfPath: opfPath)
        guard !package.manifest.isEmpty else { return nil }

        var byID: [String: OPFItem] = [:]
        for item in package.manifest { byID[item.id] = item }
        var pages: [OPFItem] = []
        for id in package.spine {
            if let item = byID[id], item.isPage { pages.append(item) }
        }
        if pages.isEmpty {
            pages = package.manifest.filter(\.isPage)
        }

        let scrambled = parseEncryptedPaths(zip)
        let readablePages = pages.filter { !scrambled.contains(normalizeZipPath($0.path).lowercased()) }
        if !pages.isEmpty && readablePages.isEmpty { return nil }

        var parts: [String] = []
        var totalBytes = 0
        var unzippedBytes = 0
        if !package.title.isEmpty {
            parts.append(package.title)
            totalBytes += package.title.utf8.count
        }
        for author in package.authors where !author.isEmpty {
            parts.append(author)
            totalBytes += author.utf8.count
        }

        for page in readablePages {
            guard totalBytes < maxBytes, unzippedBytes < ContentExtractor.maxUnzippedBytes else { break }
            guard let raw = readZipCaseInsensitive(zip, path: page.path), !looksScrambled(raw) else { continue }
            unzippedBytes += raw.count
            guard let html = ContentExtractor.decodeText(raw) else { continue }
            let text = ContentExtractor.htmlText(html).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            parts.append(text)
            totalBytes += text.utf8.count
        }
        guard !parts.isEmpty else { return nil }
        return ContentExtractor.truncated(parts.joined(separator: "\n"), maxBytes: maxBytes)
    }

    private struct OPFItem {
        let id: String
        let path: String
        let mediaType: String
        var isPage: Bool {
            let mt = mediaType.lowercased()
            return mt == "application/xhtml+xml" || mt == "text/html"
        }
    }

    private struct OPFPackage {
        var title = ""
        var authors: [String] = []
        var manifest: [OPFItem] = []
        var spine: [String] = []
    }

    private static func parseContainerOPF(_ data: Data) -> String? {
        final class Delegate: NSObject, XMLParserDelegate {
            var fullPath: String?
            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                        qualifiedName: String?, attributes: [String: String] = [:]) {
                if DocumentFormatExtractors.localName(elementName) == "rootfile", let path = attributes["full-path"], !path.isEmpty {
                    fullPath = DocumentFormatExtractors.normalizeZipPath(DocumentFormatExtractors.decodeHref(path))
                    parser.abortParsing()
                }
            }
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        parser.parse()
        return delegate.fullPath
    }

    private static func parseOPF(_ data: Data, opfPath: String) -> OPFPackage {
        final class Delegate: NSObject, XMLParserDelegate {
            let baseDir: String
            var package = OPFPackage()
            var inMetadata = false
            var field: String?
            var buffer = ""

            init(opfPath: String) {
                let dir = (opfPath as NSString).deletingLastPathComponent
                self.baseDir = dir == "." ? "" : dir
            }

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                        qualifiedName: String?, attributes: [String: String] = [:]) {
                let name = DocumentFormatExtractors.localName(elementName)
                if name == "metadata" {
                    inMetadata = true
                } else if inMetadata && (name == "title" || name == "creator") {
                    field = name
                    buffer = ""
                } else if name == "item", package.manifest.count < 50_000,
                          let id = attributes["id"], let href = attributes["href"] {
                    let resolved = DocumentFormatExtractors.resolveRelativeZipPath(
                        baseDir: baseDir,
                        href: DocumentFormatExtractors.decodeHref(href)
                    )
                    package.manifest.append(OPFItem(id: id, path: resolved, mediaType: attributes["media-type"] ?? ""))
                } else if name == "itemref", package.spine.count < 50_000, let idref = attributes["idref"] {
                    package.spine.append(idref)
                }
            }

            func parser(_ parser: XMLParser, foundCharacters string: String) {
                guard field != nil, buffer.utf8.count < 4096 else { return }
                buffer += string
            }

            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
                let name = DocumentFormatExtractors.localName(elementName)
                if name == "metadata" {
                    inMetadata = false
                } else if field == "title", name == "title" {
                    let clean = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    if package.title.isEmpty && !clean.isEmpty { package.title = clean }
                    field = nil
                } else if field == "creator", name == "creator" {
                    let clean = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty && package.authors.count < 16 { package.authors.append(clean) }
                    field = nil
                }
            }
        }
        let delegate = Delegate(opfPath: opfPath)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        parser.parse()
        return delegate.package
    }

    private static func parseEncryptedPaths(_ zip: ZipReader) -> Set<String> {
        guard let data = readZipCaseInsensitive(zip, path: "META-INF/encryption.xml") else { return [] }
        final class Delegate: NSObject, XMLParserDelegate {
            var paths = Set<String>()
            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                        qualifiedName: String?, attributes: [String: String] = [:]) {
                if DocumentFormatExtractors.localName(elementName) == "CipherReference",
                   let uri = attributes["URI"], !uri.isEmpty {
                    paths.insert(DocumentFormatExtractors.normalizeZipPath(DocumentFormatExtractors.decodeHref(uri)).lowercased())
                }
            }
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        parser.parse()
        return delegate.paths
    }

    private static func readZipCaseInsensitive(_ zip: ZipReader, path: String) -> Data? {
        if let direct = zip.read(path) { return direct }
        let target = normalizeZipPath(path).lowercased()
        guard let entry = zip.entries.first(where: { normalizeZipPath($0.name).lowercased() == target }) else { return nil }
        return zip.read(entry)
    }

    private static func decodeHref(_ href: String) -> String {
        let stripped = href.split(maxSplits: 1, whereSeparator: { $0 == "#" || $0 == "?" }).first.map(String.init) ?? href
        return stripped.removingPercentEncoding ?? stripped
    }

    private static func resolveRelativeZipPath(baseDir: String, href: String) -> String {
        let combined = baseDir.isEmpty || href.hasPrefix("/") ? href : baseDir + "/" + href
        return normalizeZipPath(combined)
    }

    private static func normalizeZipPath(_ path: String) -> String {
        var stack: [Substring] = []
        for part in path.replacingOccurrences(of: "\\", with: "/").split(separator: "/") {
            if part == "." || part.isEmpty { continue }
            if part == ".." { _ = stack.popLast() } else { stack.append(part) }
        }
        return stack.joined(separator: "/")
    }

    private static func localName(_ qualified: String) -> String {
        if let colon = qualified.lastIndex(of: ":") { return String(qualified[qualified.index(after: colon)...]) }
        return qualified
    }

    private static func looksScrambled(_ data: Data) -> Bool {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return false }
        return data.prefix(4096).contains(0)
    }

    // MARK: - 伪装 .doc / .wps（ZIP / RTF / MHTML / HTML / Word 2003 XML）

    static func extractLegacyDocument(url: URL, maxBytes: Int = ContentExtractor.maxTextBytes) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url),
              let head = try? handle.read(upToCount: 4096), !head.isEmpty
        else { return nil }
        try? handle.close()

        // 1. 实为 DOCX（ZIP）
        if head.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
            return ZipReader(url: url).flatMap { zip in
                zip.read("word/document.xml").flatMap {
                    ContentExtractor.xmlText($0, text: ["w:t"], breaks: ["w:p"], tabs: ["w:tab"])
                }
            }
        }

        // 2. 实为 RTF（限定读取上限，防止异常超大文件或 TOCTOU 膨胀）
        if looksLikeRTF(head) {
            guard let data = try? readPrefix(url: url, limit: Int(ContentExtractor.Kind.rtf.maxFileSize)) else { return nil }
            return extractRTF(data, maxBytes: maxBytes)
        }

        // 3. 文本类伪装：MHTML / HTML / Word 2003 XML
        guard let data = try? readPrefix(url: url, limit: maxBytes * 4),
              let decoded = ContentExtractor.decodeText(data, truncated: true) else { return nil }
        let probe = decoded.prefix(2048).lowercased()
        if probe.contains("mime-version:") && probe.contains("multipart/") {
            return extractMHTML(decoded, maxBytes: maxBytes)
        }
        if probe.contains("<?xml") && (probe.contains("worddocument") || probe.contains("schemas.microsoft.com/office/word")) {
            return ContentExtractor.xmlText(Data(decoded.utf8), text: ["w:t", "t"], breaks: ["w:p", "p"], tabs: ["w:tab"])
                .map { ContentExtractor.truncated($0, maxBytes: maxBytes) }
        }
        if probe.contains("<html") || probe.contains("<!doctype") || probe.contains("<body") || probe.contains("<table") {
            let text = ContentExtractor.htmlText(decoded)
            return text.contains(where: { !$0.isWhitespace }) ? ContentExtractor.truncated(text, maxBytes: maxBytes) : nil
        }
        return nil
    }

    private static func readPrefix(url: URL, limit: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return (try handle.read(upToCount: limit)) ?? Data()
    }

    /// 轻量解析 OA / Word 导出的 MHTML 单文件网页文档，解码 quoted-printable / base64 HTML 正文部分。
    static func extractMHTML(_ raw: String, maxBytes: Int = ContentExtractor.maxTextBytes) -> String? {
        guard let boundaryRange = raw.range(of: #"boundary\s*=\s*"?([^"\r\n;]+)"?"#, options: [.regularExpression, .caseInsensitive]) else {
            return nil
        }
        let headerMatch = String(raw[boundaryRange])
        guard let eq = headerMatch.firstIndex(of: "=") else { return nil }
        let boundary = headerMatch[headerMatch.index(after: eq)...]
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"")))
        guard !boundary.isEmpty else { return nil }

        let delimiter = "--" + boundary
        let parts = raw.components(separatedBy: delimiter)
        var collected: [String] = []
        var used = 0
        for part in parts.dropFirst() {
            if part.hasPrefix("--") { break }
            guard let split = part.range(of: "\r\n\r\n") ?? part.range(of: "\n\n") else { continue }
            let headers = part[..<split.lowerBound].lowercased()
            guard headers.contains("text/html") || headers.contains("text/plain") else { continue }
            let body = String(part[split.upperBound...])
            let decoded: String
            if headers.contains("quoted-printable") {
                decoded = decodeQuotedPrintable(body)
            } else if headers.contains("base64") {
                let compact = body.filter { !$0.isWhitespace && !$0.isNewline }
                if let bin = Data(base64Encoded: compact), let text = ContentExtractor.decodeText(bin) {
                    decoded = text
                } else {
                    continue
                }
            } else {
                decoded = body
            }
            let plain = headers.contains("text/html") ? ContentExtractor.htmlText(decoded) : decoded
            let trimmed = plain.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            collected.append(trimmed)
            used += trimmed.utf8.count
            if used >= maxBytes { break }
        }
        guard !collected.isEmpty else { return nil }
        return ContentExtractor.truncated(collected.joined(separator: "\n"), maxBytes: maxBytes)
    }

    private static func decodeQuotedPrintable(_ input: String) -> String {
        let bytes = Array(input.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x3D { // '='
                if i + 1 < bytes.count && bytes[i + 1] == 0x0A {
                    i += 2; continue
                }
                if i + 2 < bytes.count && bytes[i + 1] == 0x0D && bytes[i + 2] == 0x0A {
                    i += 3; continue
                }
                if i + 2 < bytes.count, let hi = hexValue(bytes[i + 1]), let lo = hexValue(bytes[i + 2]) {
                    out.append(UInt8((hi << 4) | lo))
                    i += 3; continue
                }
            }
            out.append(bytes[i])
            i += 1
        }
        return ContentExtractor.decodeText(Data(out)) ?? String(decoding: out, as: UTF8.self)
    }

    // MARK: - ASCII 辅助

    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0A
    }

    private static func lowerASCII(_ b: UInt8) -> UInt8 {
        (0x41...0x5A).contains(b) ? b + 32 : b
    }

    private static func isASCIIAlpha(_ b: UInt8) -> Bool {
        (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b)
    }

    private static func isASCIIDigit(_ b: UInt8) -> Bool {
        (0x30...0x39).contains(b)
    }

    private static func hexValue(_ b: UInt8) -> Int? {
        switch b {
        case 0x30...0x39: Int(b - 0x30)
        case 0x61...0x66: Int(b - 0x61 + 10)
        case 0x41...0x46: Int(b - 0x41 + 10)
        default: nil
        }
    }
}
