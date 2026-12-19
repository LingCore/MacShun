// SPDX-License-Identifier: MIT

import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import MacShun

@Suite("搜索、截图与剪贴板协同优化")
struct SearchCaptureClipboardUpgradeTests {

    private func tempDir(_ prefix: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func solidImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) -> CGImage {
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = r
            pixels[i + 1] = g
            pixels[i + 2] = b
            pixels[i + 3] = a
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
    }

    private func pixelRGBA(_ image: CGImage, x: Int, y: Int) -> (UInt8, UInt8, UInt8, UInt8) {
        var buf = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(
            data: &buf,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return (buf[0], buf[1], buf[2], buf[3])
    }

    // MARK: - 共享基础能力（高亮、安全三角、提示音）

    @Test func textHighlightPrefersWordStartsDiacriticsPinyinAndCenteredSnippets() {
        // 词首与驼峰优先："cheat e" 在 "Cheat Engine" 中高亮 Engine 的 E 而非 Cheat 里的 e；驼峰连写合并为 "CheatE"。
        let spaced = "Cheat Engine Guide"
        #expect(TextHighlight.ranges(in: spaced, terms: ["cheat", "e"]).map { String(spaced[$0]) } == ["Cheat", "E"])
        let camel = "CheatEngine Guide"
        #expect(TextHighlight.ranges(in: camel, terms: ["cheat", "e"]).map { String(camel[$0]) } == ["CheatE"])

        // 变音符号折叠与拼音音节高亮。
        let cafe = "Café Report 合同模板"
        let cafeSpans = TextHighlight.ranges(in: cafe, terms: ["cafe", "ht"], includePinyin: true)
        #expect(cafeSpans.map { String(cafe[$0]) } == ["Café", "合同"])

        // unmatchedTerms 只保留文件名里未命中的词。
        let unmatched = TextHighlight.unmatchedTerms(in: "季度合同.pdf", terms: ["ht", "2026"], includePinyin: true)
        #expect(unmatched == ["2026"])

        // 长文本居中截断（包含超 8192 字符的快速定位路径）。
        let longText = String(repeating: "alpha beta gamma ", count: 600) + "TARGET_NEEDLE_42 trailing text"
        let snippet = TextHighlight.centeredSnippet(longText, terms: ["target_needle_42"])
        #expect(snippet.hasPrefix("…"))
        #expect(snippet.contains("TARGET_NEEDLE_42"))
    }

    @Test func pointerAimDetectsDiagonalMoveTowardCardAndIgnoresVerticalBrowse() {
        let card = CGRect(x: 420, y: 120, width: 280, height: 220)
        var aim = PointerAim()
        let first = aim.heading(at: CGPoint(x: 200, y: 200), target: card)
        #expect(!first)
        // 斜向朝右侧浮窗移动：落在安全三角内。
        let diagonal = aim.heading(at: CGPoint(x: 260, y: 230), target: card)
        #expect(diagonal)
        // 忘记轨迹后改为垂直上下浏览列表：不再锁定悬停。
        aim.forget()
        let resetFirst = aim.heading(at: CGPoint(x: 260, y: 230), target: card)
        let vertical = aim.heading(at: CGPoint(x: 260, y: 310), target: card)
        #expect(!resetFirst)
        #expect(!vertical)
    }

    @Test @MainActor func feedbackSoundSynthesizesValidPCMHeaders() {
        let pop = FeedbackSound.synthesizeSoftPop()
        let shutter = FeedbackSound.synthesizeShutter()
        for wav in [pop, shutter] {
            #expect(wav.count > 44)
            #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
            #expect(String(decoding: wav[8..<12], as: UTF8.self) == "WAVE")
            #expect(wav.dropFirst(44).contains { $0 != 0 })
        }
    }

    // MARK: - 文件搜索（文档提取、引号查询、目录作用域、后缀优先、排除目录）

    @Test func rtfEpubAndLegacyDocExtractorsReadRealStructuredText() throws {
        // RTF：跳过 fonttbl，解码 \uN 与 GBK \'hh，保留段落换行，并安全拦截超大 codepage 参数不溢出崩溃。
        let rtf = #"{\rtf1\ansi\ansicpg5000000000\ansicpg936{\fonttbl{\f0\cpg9000000000 SimSun;}}Hello \u20013?\'ce\'c4\par Second Line}"#
        let rtfText = try #require(DocumentFormatExtractors.extractRTF(Data(rtf.utf8)))
        #expect(rtfText.contains("Hello 中文"))
        #expect(rtfText.contains("Second Line"))
        #expect(!rtfText.contains("SimSun"))

        // Legacy .doc（伪装 RTF / HTML / MHTML）。
        let dir = tempDir("MacShunDocExt")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeRtfDoc = dir.appendingPathComponent("note.doc")
        try Data(rtf.utf8).write(to: fakeRtfDoc)
        #expect(DocumentFormatExtractors.extractLegacyDocument(url: fakeRtfDoc)?.contains("Hello 中文") == true)

        let fakeHtmlDoc = dir.appendingPathComponent("report.wps")
        try Data("<html><body><h1>Quarterly Summary</h1><p>Revenue up 18%</p></body></html>".utf8).write(to: fakeHtmlDoc)
        let htmlDocText = try #require(DocumentFormatExtractors.extractLegacyDocument(url: fakeHtmlDoc))
        #expect(htmlDocText.contains("Quarterly Summary"))
        #expect(htmlDocText.contains("Revenue up 18%"))

        let mhtml = """
        MIME-Version: 1.0
        Content-Type: multipart/related; boundary="BOUND"

        --BOUND
        Content-Type: text/html; charset="utf-8"
        Content-Transfer-Encoding: quoted-printable

        <html><body><p>Budget =E6=8A=A5=E5=91=8A 2026</p></body></html>
        --BOUND--
        """
        let mhtmlDoc = dir.appendingPathComponent("export.doc")
        try Data(mhtml.utf8).write(to: mhtmlDoc)
        #expect(DocumentFormatExtractors.extractLegacyDocument(url: mhtmlDoc)?.contains("Budget 报告 2026") == true)

        // EPUB：用 ditto 打包合法容器 + OPF spine + XHTML 章节。
        let epubRoot = dir.appendingPathComponent("epub-src", isDirectory: true)
        let metaInf = epubRoot.appendingPathComponent("META-INF", isDirectory: true)
        let oebps = epubRoot.appendingPathComponent("OEBPS", isDirectory: true)
        try FileManager.default.createDirectory(at: metaInf, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: oebps, withIntermediateDirectories: true)
        try Data("""
        <?xml version="1.0"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
        </container>
        """.utf8).write(to: metaInf.appendingPathComponent("container.xml"))
        try Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Sample Handbook</dc:title></metadata>
          <manifest>
            <item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine><itemref idref="c1"/><itemref idref="c2"/></spine>
        </package>
        """.utf8).write(to: oebps.appendingPathComponent("content.opf"))
        try Data("<html><body><p>Chapter One Alpha</p></body></html>".utf8).write(to: oebps.appendingPathComponent("ch1.xhtml"))
        try Data("<html><body><p>Chapter Two Beta</p></body></html>".utf8).write(to: oebps.appendingPathComponent("ch2.xhtml"))
        let epubURL = dir.appendingPathComponent("book.epub")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--norsrc", epubRoot.path, epubURL.path]
        try ditto.run()
        ditto.waitUntilExit()
        #expect(ditto.terminationStatus == 0)

        let epubText = try #require(DocumentFormatExtractors.extractEPUB(url: epubURL))
        #expect(epubText.contains("Sample Handbook"))
        #expect(epubText.contains("Chapter One Alpha"))
        #expect(epubText.contains("Chapter Two Beta"))
    }

    @Test func fileSearchSupportsQuotedLiteralsDottedSuffixPriorityScopedPathAndExclusions() throws {
        func makeEntries(_ names: [String]) -> FolderEntries {
            FolderEntries(names.map { FileEntry(name: $0, isDirectory: false, isPackage: false) })
        }

        // 引号保留空格并把 "!draft" 视为字面量而非排除语法。
        let parsed = FileSearchFilters.parseTokens("\"annual report\" \"!draft\"", literal: false)
        #expect(parsed.tokens.map(\.text) == ["annual report", "!draft"])
        #expect(parsed.filters.excluded.isEmpty)
        let quotedFolders = [
            "/tmp": makeEntries(["annual report !draft.txt", "annual_report_!draft.txt"]),
        ]
        let quotedPage = try #require(
            FileNameSearch(query: .init("\"annual report\" \"!draft\""), limit: 20, boosts: [:], preferredFolder: nil)
                .run(in: IndexedFolders(quotedFolders), isCancelled: { false })
        )
        #expect(quotedPage.results.map(\.name) == ["annual report !draft.txt"])

        // 点前缀后缀精准匹配优先于普通子串（#751）。
        let suffixFolders = [
            "/tmp": makeEntries(["my.json.backup.txt", "settings.json"]),
        ]
        let suffixPage = try #require(
            FileNameSearch(query: .init(".json"), limit: 20, boosts: [:], preferredFolder: nil)
                .run(in: IndexedFolders(suffixFolders), isCancelled: { false })
        )
        #expect(suffixPage.results.first?.name == "settings.json")

        // 路径 + 多词递归目录作用域与排除目录。
        let root = tempDir("MacShunSearchScope")
        defer { try? FileManager.default.removeItem(at: root) }
        let projectsDir = root.appendingPathComponent("Projects", isDirectory: true)
        let keptDir = projectsDir.appendingPathComponent("Alpha", isDirectory: true)
        let excludedDir = projectsDir.appendingPathComponent("Ignored", isDirectory: true)
        try FileManager.default.createDirectory(at: keptDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: excludedDir, withIntermediateDirectories: true)
        let keptPath = keptDir.appendingPathComponent("季度报告-2026.md").path
        let ignoredPath = excludedDir.appendingPathComponent("季度报告-2026.md").path

        let indexed = IndexedFolders([
            keptDir.path: makeEntries(["季度报告-2026.md"]),
            excludedDir.path: makeEntries(["季度报告-2026.md"]),
        ])
        let scopedQuery = FileMatcher.Query("\(projectsDir.path) 报告 2026")
        #expect(scopedQuery.scopedDirectory == projectsDir.standardizedFileURL.path)

        let allMatches = try #require(
            FileNameSearch(query: scopedQuery, limit: 20, boosts: [:], preferredFolder: nil, excludedFolders: [])
                .run(in: indexed, isCancelled: { false })
        ).results
        #expect(Set(allMatches.map(\.path)) == Set([keptPath, ignoredPath]))

        let filteredMatches = try #require(
            FileNameSearch(query: scopedQuery, limit: 20, boosts: [:], preferredFolder: nil, excludedFolders: [excludedDir.path])
                .run(in: indexed, isCancelled: { false })
        ).results
        #expect(filteredMatches.map(\.path) == [keptPath])

        // 不允许排除根目录或个人主目录。
        var fsCfg = FileSearchConfig()
        let addedRoot = fsCfg.addExcludedFolder("/")
        let addedHome = fsCfg.addExcludedFolder(NSHomeDirectory())
        let addedSub = fsCfg.addExcludedFolder(excludedDir.path)
        #expect(!addedRoot)
        #expect(!addedHome)
        #expect(addedSub)
    }

    // MARK: - 截图（平滑悬停、文件名模板、独立马赛克缓存、渐宽箭头、样条曲线、圆角渲染）

    @Test func captureHoverMotionAndFilenameTemplateWorkPredictably() {
        // HoverMotion：关闭模式立即贴合；平滑模式快速掠过时延迟提交并弹簧收敛。
        var instant = CaptureHoverMotion()
        _ = instant.setSpeed(.off)
        let r1 = CGRect(x: 10, y: 10, width: 100, height: 80)
        let r2 = CGRect(x: 200, y: 150, width: 320, height: 240)
        _ = instant.setTarget(r1)
        #expect(instant.current == r1)
        _ = instant.setTarget(r2)
        #expect(instant.current == r2)
        #expect(!instant.active)

        var smooth = CaptureHoverMotion()
        _ = smooth.setSpeed(.normal)
        _ = smooth.setTarget(r1, immediate: true)
        #expect(smooth.current == r1)
        _ = smooth.notePointerMove(pointsPerSecond: 1600, dtSeconds: 0.016)
        _ = smooth.setTarget(r2)
        // 快速移动进入过渡保持阶段，不立即跳变。
        #expect(smooth.current == r1)
        for _ in 0..<80 {
            _ = smooth.advance(dtSeconds: 0.016)
        }
        #expect(smooth.current == r2)
        #expect(!smooth.active)

        // FileNameTemplate：完整占位符展开、缺失占位符折叠相邻分隔符、非法路径字符清洗。
        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.year = 2026; comps.month = 4; comps.day = 9
        comps.hour = 15; comps.minute = 7; comps.second = 3
        let fixedDate = comps.date!

        let full = CaptureFileNameTemplate.formatStem(
            "Shot_{yyyyMMdd}_{HHmmss}_{w}x{h}_{app}",
            date: fixedDate,
            pixelSize: CGSize(width: 1920, height: 1080),
            appName: "Code: Editor/Pro"
        )
        #expect(full == "Shot_20260409_150703_1920x1080_Code_ Editor_Pro")

        let collapsed = CaptureFileNameTemplate.formatStem(
            "Shot_{app}_{w}x{h}_{yyyy}",
            date: fixedDate,
            pixelSize: .zero,
            appName: nil
        )
        #expect(collapsed == "Shot_2026")
    }

    @Test func captureImageIsolatesMosaicCacheSeparatesMosaicLevelsAndRendersTaperedAndRounded() throws {
        // 1. 不同会话同尺寸底图拥有独立 id，马赛克缓存互不串味。
        let redImg = CaptureImage(image: solidImage(width: 80, height: 80, r: 220, g: 30, b: 30), size: CGSize(width: 80, height: 80))
        let blueImg = CaptureImage(image: solidImage(width: 80, height: 80, r: 30, g: 60, b: 230), size: CGSize(width: 80, height: 80))
        #expect(redImg.id != blueImg.id)

        let mosaicMark = CaptureMark(
            kind: .mosaic,
            start: CGPoint(x: 10, y: 10),
            end: CGPoint(x: 70, y: 70),
            mosaicStyle: AnnotationMosaicStyle(mode: .pixelate, level: .coarse)
        )
        let redRender = try #require(redImg.render(redImg.bounds, marks: [mosaicMark]))
        let blueRender = try #require(blueImg.render(blueImg.bounds, marks: [mosaicMark]))
        let redPx = pixelRGBA(redRender, x: 40, y: 40)
        let bluePx = pixelRGBA(blueRender, x: 40, y: 40)
        #expect(redPx.0 > 180 && redPx.2 < 80)
        #expect(bluePx.2 > 180 && bluePx.0 < 80)

        // 2. 马赛克像素与模糊档位互不干扰（#667）。
        var mosaicStyle = AnnotationMosaicStyle()
        mosaicStyle.mode = .pixelate
        mosaicStyle.level = .heavy
        mosaicStyle.mode = .blur
        mosaicStyle.level = .fine
        #expect(mosaicStyle.pixelLevel == .heavy)
        #expect(mosaicStyle.blurLevel == .fine)

        // 3. 样条曲线生成多段三次贝塞尔曲线，渐宽箭头可正常渲染，圆角截图使四角透明。
        let splinePts = [CGPoint(x: 10, y: 10), CGPoint(x: 40, y: 65), CGPoint(x: 70, y: 20)]
        let splineSegs = CaptureLineShape.spline(through: splinePts, closed: false)
        #expect(splineSegs.count == 2)
        #expect(splineSegs.first?.start == splinePts.first)
        #expect(splineSegs.last?.end == splinePts.last)

        let taperedArrow = CaptureMark(
            kind: .arrow,
            start: CGPoint(x: 12, y: 40),
            end: CGPoint(x: 68, y: 40),
            stroke: AnnotationStroke(color: .white, width: .medium),
            customLineStyle: AnnotationLineStyle(ends: .end, head: .tapered)
        )
        let arrowRender = try #require(blueImg.render(blueImg.bounds, marks: [taperedArrow], cornerRadius: 16))
        // 圆角裁剪让 (0, 0) 角落像素透明。
        #expect(pixelRGBA(arrowRender, x: 0, y: 0).3 == 0)
        // 箭头主干中部被白色绘制覆盖。
        let midPx = pixelRGBA(arrowRender, x: 52, y: 40)
        #expect(midPx.0 > 200 && midPx.1 > 200 && midPx.2 > 200 && midPx.3 == 255)
    }

    // MARK: - 剪贴板（配置迁移、备份安全、像素上限、精确 @来源、#781 置顶提升、两段 ⌘A、采集增强、翻转设置）

    @Test func clipboardConfigMigratesLegacyClickToPasteAndClampsCustomDays() throws {
        let legacyJSON = #"{"clickToPaste": true, "maxDays": 45}"#
        let migrated = try JSONDecoder().decode(ClipboardConfig.self, from: Data(legacyJSON.utf8))
        #expect(migrated.clickAction == .paste)
        #expect(migrated.clickToPaste)
        #expect(migrated.maxDays == 45)

        let explicitJSON = #"{"clickAction": "preview", "clickToPaste": true, "maxDays": 9999}"#
        let explicit = try JSONDecoder().decode(ClipboardConfig.self, from: Data(explicitJSON.utf8))
        #expect(explicit.clickAction == .preview)
        #expect(!explicit.clickToPaste)
        #expect(explicit.maxDays == 3650)
    }

    @Test func clipboardBackupRejectsManifestTraversalUnknownEntriesAndSymlinks() throws {
        let dir = tempDir("MacShunBackupSec")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. 构造含 history.json 目录穿越（imageFile: "../evil.png"）的恶意 ZIP。
        let badManifestStage = dir.appendingPathComponent("bad-manifest", isDirectory: true)
        try FileManager.default.createDirectory(at: badManifestStage, withIntermediateDirectories: true)
        let evilItem = ClipboardItem(
            id: UUID(), kind: .image, text: nil, extraFiles: [:],
            imageFile: "../outside.png", imageWidth: 10, imageHeight: 10, fileURLs: nil,
            fingerprint: "evil", created: Date(), lastUsed: Date(), pinned: false
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode([evilItem]).write(to: badManifestStage.appendingPathComponent("history.json"))
        let badManifestZip = dir.appendingPathComponent("bad-manifest.zip")
        let p1 = Process()
        p1.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p1.arguments = ["-c", "-k", "--norsrc", badManifestStage.path, badManifestZip.path]
        try p1.run()
        p1.waitUntilExit()

        let targetStore = dir.appendingPathComponent("store", isDirectory: true)
        #expect(throws: ClipboardBackup.BackupError.self) {
            _ = try ClipboardBackup.restoreBackup(from: badManifestZip, to: targetStore)
        }

        // 2. 构造含未知顶层文件的 ZIP：解压前置中央目录校验直接拦截。
        let badEntryStage = dir.appendingPathComponent("bad-entry", isDirectory: true)
        try FileManager.default.createDirectory(at: badEntryStage, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: badEntryStage.appendingPathComponent("history.json"))
        try Data("oops".utf8).write(to: badEntryStage.appendingPathComponent("unexpected.txt"))
        let badEntryZip = dir.appendingPathComponent("bad-entry.zip")
        let p2 = Process()
        p2.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p2.arguments = ["-c", "-k", "--norsrc", badEntryStage.path, badEntryZip.path]
        try p2.run()
        p2.waitUntilExit()

        #expect(throws: ClipboardBackup.BackupError.self) {
            try ClipboardBackup.inspectArchive(at: badEntryZip)
        }

        // 3. 构造含顶层文件名为 "blobs"（非目录）或符号链接的 ZIP：中央目录校验直接拦截。
        let symlinkStage = dir.appendingPathComponent("sym-entry", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkStage, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: symlinkStage.appendingPathComponent("history.json"))
        try FileManager.default.createSymbolicLink(
            atPath: symlinkStage.appendingPathComponent("blobs").path,
            withDestinationPath: "/tmp"
        )
        let symZip = dir.appendingPathComponent("sym-blobs.zip")
        let p3 = Process()
        p3.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p3.arguments = ["-c", "-k", "--norsrc", symlinkStage.path, symZip.path]
        try p3.run()
        p3.waitUntilExit()
        #expect(throws: ClipboardBackup.BackupError.self) {
            try ClipboardBackup.inspectArchive(at: symZip)
        }

        // 4. 超过 4 KB 的 UTF-8 中文文本文件截断读取片段时不应因切在多字节中间产生乱码。
        let longUTF8File = dir.appendingPathComponent("notes.txt")
        let repeatedChinese = String(repeating: "中文预览测试", count: 400) // 7200 bytes > 4096
        try Data(repeatedChinese.utf8).write(to: longUTF8File)
        let fileItem = ClipboardItem(
            id: UUID(), kind: .files, text: nil, extraFiles: [:],
            imageFile: nil, imageWidth: nil, imageHeight: nil, fileURLs: [longUTF8File],
            fingerprint: "long-utf8", created: Date(), lastUsed: Date(), pinned: false
        )
        let snippet = try #require(ClipboardHoverPayload.readTextFileSnippet(for: fileItem))
        #expect(snippet.hasPrefix("中文预览测试中文预览测试"))

        // 5. 图像像素上限检查拦截超大分辨率与整数溢出。
        #expect(ClipboardImage.withinPixelLimit(width: 4000, height: 3000))
        #expect(!ClipboardImage.withinPixelLimit(width: 20_000, height: 20_000))
        #expect(!ClipboardImage.withinPixelLimit(width: Int.max, height: 2))
    }

    @Test @MainActor func clipboardStoreExactSourceSearchPromotedPinsAndRemoteDedup() throws {
        let dir = tempDir("MacShunStoreUpgrade")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ClipboardStore(directory: dir)
        let t0 = Date(timeIntervalSince1970: 1_720_000_000)

        // 1. 精确 @来源匹配：当存在完全匹配“微信”的来源名时，@微信 排除“企业微信”。
        func cap(_ text: String, device: String? = nil, extras: [String: Data] = [:]) -> ClipboardCapture {
            ClipboardCapture(
                kind: .text, text: text, extras: extras,
                fingerprint: ClipboardStore.fingerprint([Data("text".utf8), Data(text.utf8)]),
                sourceDeviceID: device == nil ? nil : "dev-\(device!)",
                sourceDeviceName: device
            )
        }
        store.add(cap("项目方案 A", device: "微信"), maxItems: 50, now: t0)
        store.add(cap("项目方案 B", device: "企业微信"), maxItems: 50, now: t0.addingTimeInterval(1))
        #expect(store.search("@微信 方案").map(\.text) == ["项目方案 A"])
        #expect(store.search("@企业微信 方案").map(\.text) == ["项目方案 B"])

        // 2. 远端纯文本同步命中本机富文本时保留本地 extraFiles。
        var localRich = ClipboardCapture(
            kind: .text, text: "Formatted Note",
            extras: ["public.html": Data("<b>Formatted Note</b>".utf8)],
            fingerprint: ClipboardStore.fingerprint([Data("text".utf8), Data("Formatted Note".utf8)])
        )
        store.add(localRich, maxItems: 50, now: t0.addingTimeInterval(2))
        localRich.extras = [:]
        localRich.sourceDeviceID = "remote-peer"
        localRich.sourceDeviceName = "Office PC"
        store.add(localRich, maxItems: 50, now: t0.addingTimeInterval(3))
        let keptRich = try #require(store.items.first { $0.text == "Formatted Note" })
        #expect(!keptRich.extraFiles.isEmpty)

        // 3. #781 按时间排序时，空查询保持时间序；关键词搜索临时置顶最多 3 条匹配固定项（备注命中优先）。
        for i in 1...4 {
            store.add(cap("部署清单 pin-\(i)"), maxItems: 50, now: t0.addingTimeInterval(Double(10 + i)))
            let item = try #require(store.items.first { $0.text == "部署清单 pin-\(i)" })
            store.togglePin(item.id)
            if i == 1 {
                store.setNote("核心部署清单", for: item.id)
            }
        }
        store.add(cap("部署清单 最新普通记录"), maxItems: 50, now: t0.addingTimeInterval(100))

        let emptyChrono = store.searchResult("", pinnedFirst: false)
        #expect(emptyChrono.promotedPinnedCount == 0)
        #expect(emptyChrono.items.first?.text == "部署清单 最新普通记录")

        let keywordChrono = store.searchResult("部署清单", pinnedFirst: false)
        #expect(keywordChrono.promotedPinnedCount == 3)
        // 第 1 条应为备注命中的 pin-1；紧接着 2 条固定项；第 4 条为最新普通记录；剩余第 4 个固定项留在时间流中。
        #expect(keywordChrono.items[0].text == "部署清单 pin-1")
        #expect(keywordChrono.items[0].pinned && keywordChrono.items[1].pinned && keywordChrono.items[2].pinned)
        #expect(keywordChrono.items[3].text == "部署清单 最新普通记录")
        #expect(keywordChrono.items.count == 5)
        store.saveNow()
    }

    @Test @MainActor func clipboardWatcherCapturesWebCustomBlankTablesAndHTMLOnly() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        // 1. 网页编辑器自定义载荷（#698）。
        let webType = ClipboardWatcher.webCustomPasteboardTypes[0]
        let webItem = NSPasteboardItem()
        webItem.setString("Rich Block", forType: .string)
        webItem.setData(Data([1, 2, 3, 4]), forType: webType)
        board.clearContents()
        #expect(board.writeObjects([webItem]))
        let webCap = try #require(ClipboardWatcher.capture(from: board, recordImages: true))
        #expect(webCap.extras[webType.rawValue] == Data([1, 2, 3, 4]))

        // 2. 空白 HTML 表格（#729）。
        let blankTable = NSPasteboardItem()
        blankTable.setString("\t\t\n\t\t", forType: .string)
        blankTable.setData(Data("<table><tr><td></td><td></td></tr></table>".utf8), forType: .html)
        board.clearContents()
        #expect(board.writeObjects([blankTable]))
        let tableCap = try #require(ClipboardWatcher.capture(from: board, recordImages: true))
        #expect(tableCap.kind == .text)
        #expect(tableCap.extras[NSPasteboard.PasteboardType.html.rawValue] != nil)

        // 3. 仅含 HTML 无纯文本（#711）。
        let htmlOnly = NSPasteboardItem()
        htmlOnly.setData(Data("<p>HTML <strong>Only</strong> Copy</p>".utf8), forType: .html)
        board.clearContents()
        #expect(board.writeObjects([htmlOnly]))
        let htmlCap = try #require(ClipboardWatcher.capture(from: board, recordImages: true))
        #expect(htmlCap.kind == .text)
        #expect(htmlCap.text?.contains("HTML") == true)
        #expect(htmlCap.text?.contains("Only") == true)
    }

    @Test @MainActor func clipboardTwoStageSelectAllAndFlipAbovePlacement() throws {
        let dir = tempDir("MacShunTwoStageA")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ClipboardStore(directory: dir)
        for s in ["One", "Two", "PinnedOne"] {
            store.add(ClipboardCapture(kind: .text, text: s, fingerprint: s), maxItems: 10)
        }
        let pinned = try #require(store.items.first { $0.text == "PinnedOne" })
        store.togglePin(pinned.id)

        let model = ClipboardPanelModel(store: store)
        model.prepareForShow()
        // 第一次 ⌘A：仅选未固定条目。
        model.selectAllVisible()
        #expect(model.batchIDs.count == 2)
        #expect(!model.batchIDs.contains(pinned.id))
        // 第二次 ⌘A：扩展包含固定条目。
        model.selectAllVisible()
        #expect(model.batchIDs.count == 3)
        #expect(model.batchIDs.contains(pinned.id))
        store.saveNow()

        // flipAbove = false：靠近屏幕底部也不向上翻转，并保持完整面板在可见区域内。
        let visible = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let nearBottom = CGRect(x: 200, y: 60, width: 0, height: 20)
        let flipped = ClipboardPanelPlacement(anchor: nearBottom, gap: 12, visibleFrame: visible, flipAbove: true)
        let stayBelow = ClipboardPanelPlacement(anchor: nearBottom, gap: 12, visibleFrame: visible, flipAbove: false)
        #expect(flipped.opensAbove)
        #expect(!stayBelow.opensAbove)
        #expect(visible.insetBy(dx: 8, dy: 8).contains(stayBelow.frame))
    }
}
