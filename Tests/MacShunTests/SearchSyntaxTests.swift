// SPDX-License-Identifier: MIT

import AppKit
import Foundation
import Testing
@testable import MacShun

@Suite("组合文件搜索")
struct SearchSyntaxTests {
    private let index = IndexedFolders([
        "/春季": FolderEntries([
            FileEntry(name: "报告一.PDF", isDirectory: false, isPackage: false),
            FileEntry(name: "小报告.pdf", isDirectory: false, isPackage: false),
            FileEntry(name: "报告草稿.pdf", isDirectory: false, isPackage: false),
            FileEntry(name: "报告👩‍💻.docx", isDirectory: false, isPackage: false),
            FileEntry(name: "总结 2026.md", isDirectory: false, isPackage: false),
            FileEntry(name: "总结 2025.md", isDirectory: false, isPackage: false),
            FileEntry(name: "a | b", isDirectory: false, isPackage: false),
            FileEntry(name: "a?.txt", isDirectory: false, isPackage: false),
            FileEntry(name: "a1.txt", isDirectory: false, isPackage: false),
            FileEntry(name: "Example.app", isDirectory: true, isPackage: true, displayName: "示例"),
            FileEntry(name: "素材", isDirectory: true, isPackage: false),
        ]),
        "/秋季": FolderEntries(["IMG_10.png", "img_3.MOV", "readme.md", "old-README.md", "README.md.bak"].map {
            FileEntry(name: $0, isDirectory: false, isPackage: false)
        }),
    ])

    private func names(_ query: String, cache: FileNameCache? = nil) throws -> Set<String> {
        let search = FileNameSearch(query: .init(query), limit: 60, boosts: [:], preferredFolder: nil)
        let page = try #require(search.run(in: index, cache: cache, isCancelled: { false }))
        let names = page.results.map(\.name)
        #expect(Set(names).count == names.count)
        return Set(names)
    }

    @Test func anchorsAndGlobsMatchNamesAndFinderLabels() throws {
        #expect(try names("^README.md$") == ["readme.md"])
        #expect(try names("README.md$") == ["readme.md", "old-README.md"])
        #expect(try names("^IMG") == ["IMG_10.png", "img_3.MOV"])
        #expect(try names("报告?.*") == ["报告一.PDF", "报告👩‍💻.docx"])
        #expect(try names("报告**.p?f !*草稿*") == ["报告一.PDF"])
        #expect(try names("春季 ^报告 !*.docx") == ["报告一.PDF", "报告草稿.pdf"])
        #expect(try names("*.pdf !^报告") == ["小报告.pdf"])
        #expect(try names("^示例$") == ["示例"])
        let app = IndexedFolders(["/Apps": FolderEntries([FileEntry(name: "Demo.app", isDirectory: true, isPackage: true)])])
        for query in ["^Demo$ :apps", "Demo$ :apps", "!^Demo$ :apps"] {
            let request = FileNameSearch(query: .init(query), limit: 3, boosts: [:], preferredFolder: nil)
            let page = try #require(request.run(in: app, isCancelled: { false }))
            #expect(page.results.count == (query.hasPrefix("!") ? 0 : 1))
        }
        #expect(try names("a?.txt") == ["a?.txt", "a1.txt"])
        #expect(try names("\"a?.txt\"") == ["a?.txt"])
    }

    @Test func fuzzyNamesAreExplicitOrderedAndScopedToEachBranch() throws {
        let files = ["Report.pdf", "rpt", "draft-rpt.md", "rpt-v2.pdf", "Respiratory.png", "Port.pdf", "abc.md", "r-p-p-t.md"]
        let entries = IndexedFolders(["/sample": FolderEntries(files.map {
            FileEntry(name: $0, isDirectory: false, isPackage: false)
        })])
        let cache = FileNameCache()
        func results(_ text: String) throws -> [String] {
            let request = FileNameSearch(query: .init(text), limit: 20, boosts: [:], preferredFolder: nil)
            return try #require(request.run(in: entries, cache: cache, isCancelled: { false })).results.map(\.name)
        }
        #expect(try results("rpt") == ["rpt", "rpt-v2.pdf", "draft-rpt.md"])
        let ordered = try results("fz:rpt")
        #expect(ordered.prefix(3) == ["rpt", "rpt-v2.pdf", "draft-rpt.md"])
        #expect(ordered.contains("Report.pdf") && !ordered.contains("Port.pdf"))
        #expect(try results("FuZzY:RPT") == ordered)
        #expect(try results("fz:rpt ext:pdf") == ["rpt-v2.pdf", "Report.pdf"])
        #expect(try results("!fz:rpt *.pdf") == ["Port.pdf"])
        #expect(try results("fz:rppt") == ["r-p-p-t.md"])
        #expect(try Set(results("fz:rpt *.pdf | ^abc")) == ["Report.pdf", "rpt-v2.pdf", "abc.md"])
        #expect(try results("fz:rpt fz:rt *.png") == ["Respiratory.png"])
        // 跳字匹配完整文件名，末尾 p 可以来自扩展名。
        #expect(try results("fz:rtp *.png") == ["Respiratory.png"])
        #expect(try results("fz:tpr *.png").isEmpty)
        #expect(try results("sample fz:rpt *.pdf").count == 2)
        #expect(try names("fz:示例 :apps") == ["示例"])
        #expect(try names("fz:报稿") == ["报告草稿.pdf"])
        #expect(try names("fz:报👩‍💻") == ["报告👩‍💻.docx"])
        #expect(try names("fz:报👩").isEmpty)
        for text in ["fz:", "fuzzy:", "\"fz:rpt\""] {
            #expect(FileMatcher.Query(text).filters.isEmpty)
        }
    }

    @Test func fuzzyLabelsUseTheExactMatchedCharacters() throws {
        let name = "RePort.pdf"
        let match = try #require(FuzzyNamePattern("fz:rpt", excluded: false))
        #expect(match.ranges(in: name).map { String(name[$0]) } == ["R", "P", "t"])
        #expect(match.ranges(in: "Port.pdf").isEmpty)
        let repeatedWord = "Report.RPT"
        #expect(match.ranges(in: repeatedWord).map { String(repeatedWord[$0]) } == ["R", "P", "T"])
        let negative = try #require(FuzzyNamePattern("fz:rpt", excluded: true))
        #expect(negative.ranges(in: name).isEmpty)
        let text = "A-Cafe\u{301}-文件.txt"
        let accented = try #require(FuzzyNamePattern("fz:é件", excluded: false))
        #expect(accented.ranges(in: text).map { String(text[$0]) } == ["é", "件"])
        let repeated = try #require(FuzzyNamePattern("fz:pp", excluded: false))
        #expect(repeated.ranges(in: "p").isEmpty)
    }

    @Test func fuzzyOverlongTermsAreNeverCachedOrTruncatedToMatches() throws {
        for length in [1_024, Int(UInt16.max) + 1] {
            let text = "fz:" + String(repeating: "a", count: length)
            let request = FileNameSearch(query: .init(text), limit: 60, boosts: [:], preferredFolder: nil)
            #expect(FileNameCache.Key(request) == nil)
            #expect(try names(text).isEmpty)
            #expect(try names("!" + text + " *.png") == ["IMG_10.png"])
        }
    }

    @Test func fuzzyMatchingAndHighlightAgreeAcrossRepeatedPrefixes() throws {
        for token in ["a", "aaa", "aba", "ababa", "aab", "áa", "报a", "1"] {
            let pattern = try #require(FuzzyNamePattern("fz:" + token, excluded: false))
            for name in ["a", "baaa", "aabaaaba", "abababaaba", "abxxababa", "bbaa", "bbaaaab", "报告abc", "áaa", "1️⃣", "A1B"] {
                let low = name.lowercased()
                var expected = low[...]
                let possible = token.allSatisfy { ch in
                    guard let i = expected.firstIndex(of: ch) else { return false }
                    expected = expected[expected.index(after: i)...]
                    return true
                }
                let score = Array(low.utf8).withUnsafeBufferPointer(pattern.score)
                #expect((score != nil) == possible)
                let marks = pattern.ranges(in: name)
                let spelling = marks.map { String(name[$0]) }.joined().lowercased()
                #expect(spelling == (possible ? token : ""))
                if let range = low.range(of: token), possible, let first = marks.first, let last = marks.last {
                    #expect(first.lowerBound..<last.upperBound == range)
                }
            }
        }
    }

    @Test func typeKeywordsAndExtensionLists() throws {
        #expect(try names(":pictures,videos") == ["IMG_10.png", "img_3.MOV"])
        #expect(try names(":图片") == ["IMG_10.png"])
        #expect(try names(":folder") == ["素材"])
        #expect(try names(":apps") == ["示例"])
        #expect(try names("folder:") == ["素材"])
        #expect(try names(":file").contains("素材") == false)
        #expect(try names("ext:png|mov") == ["IMG_10.png", "img_3.MOV"])
        #expect(try names(":pdf !草稿") == ["报告一.PDF", "小报告.pdf"])
        // 冒号在 macOS 路径组件里是有效字符，不能把带冒号的通配符误判成类型指令。
        #expect(FileMatcher.Query("*.X:").filters.patterns.count == 1)
        for literal in ["ext:png|", "*.", ":pictures,", ":unknown", "size:5mb..1mb", "dm:2025-02-29", "^", "$"] {
            let q = FileMatcher.Query(literal)
            #expect(q.filters.isEmpty)
            #expect(q.contentText == literal)
        }
    }

    @Test func orHasLowerPrecedenceThanSpacesAndChecksTheWholeCacheKey() throws {
        let cache = FileNameCache()
        #expect(try names("报告 *.pdf !草稿 | 总结 2026", cache: cache) == ["报告一.PDF", "小报告.pdf", "总结 2026.md"])
        #expect(try names("报告 *.pdf !草稿 | :apps", cache: cache) == ["报告一.PDF", "小报告.pdf", "示例"])
        #expect(try names("报告 *.pdf !草稿", cache: cache) == ["报告一.PDF", "小报告.pdf"])
        #expect(try names("^报告 | 报告?.*") == ["报告一.PDF", "报告草稿.pdf", "报告👩‍💻.docx"])
        #expect(try names("\"a | b\" | ^README.md$") == ["a | b", "readme.md"])
        #expect(FileMatcher.Query("a | | b").alternatives.isEmpty)
        #expect(FileMatcher.Query("alpha | beta | alpha").branches.count == 2)
        #expect(FileMatcher.Query((0...32).map(String.init).joined(separator: " | ")).alternatives.isEmpty)
        #expect(FileMatcher.Query("foo|bar").alternatives.isEmpty)
        #expect(FileMatcher.Query("file:///tmp/foo%20%7C%20bar").alternatives.isEmpty)
        #expect(FileMatcher.Query("目录/*.pdf").filters.suffixes.count == 1)
    }

    @Test func explicitSizeRangesAndNamedBucketsHavePreciseBounds() {
        func accepts(_ expression: String, _ size: Int64?) -> Bool {
            FileMatcher.Query("size:" + expression).filters.accepts(.init(modified: 0, size: size))
        }
        #expect(accepts("empty", 0))
        #expect(!accepts("empty", nil))
        #expect(accepts("1.5kb..2kb", 1536))
        #expect(accepts("1.5kb..2kb", 2048))
        #expect(!accepts("1.5kb..2kb", 2049))
        #expect(!accepts("1.5kb..2kb", 1535))
        #expect(!accepts("tiny", 10240))
        #expect(accepts("small", 10240))
        #expect(!accepts("large", 16_777_216))
        #expect(accepts("huge", 16_777_216))
        #expect(accepts("gigantic", Int64.max))
    }

    @Test func localDatesRespectLeapDaysAndDaylightSavingTime() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let now = try #require(calendar.date(from: DateComponents(year: 2024, month: 3, day: 10, hour: 14)))
        func range(_ text: Substring) throws -> Range<Double> {
            try #require(FileSearchDate.range(text, now: now, calendar: calendar))
        }
        let today = try range("today")
        #expect(today.upperBound - today.lowerBound == 23 * 3600)
        #expect(try range("yesterday").upperBound == today.lowerBound)
        #expect(try range("2024-02-29").upperBound == range("2024-03").lowerBound)
        #expect(try range("2024-02..2024-03").upperBound == range("2024-04").lowerBound)
        #expect(try range(">2024-03-09").lowerBound == today.lowerBound)
        #expect(try range("<=2024-03-10").upperBound == today.upperBound)
        #expect(try range("2w").lowerBound == range("14d").lowerBound)
        #expect(FileSearchDate.range("2024-04..2024-01") == nil)
        #expect(FileSearchDate.range("9999999999999999999d") == nil)
    }

    @Test func namesAndContentsApplyEachBranchInsideTheSameFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sub = root.appendingPathComponent("examples")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files: [(URL, String)] = [
            (sub.appendingPathComponent("alpha.txt"), "annual report"),
            (sub.appendingPathComponent("beta.md"), "annual new report"),
            (sub.appendingPathComponent("gamma.txt"), "spring notes"),
            (sub.appendingPathComponent("delta.md"), "spring forecast"),
            (root.appendingPathComponent("outside.txt"), "annual report"),
        ]
        for (url, text) in files { try Data(text.utf8).write(to: url) }
        let content = ContentIndex(directory: root.appendingPathComponent("index"))
        content.start()
        defer { content.stop(deleteData: true); content.waitUntilIdle() }
        content.sync(files: files.map { $0.0.path }, scopes: [.init(folder: root.path, recursive: true)])
        content.waitUntilIdle()
        func results(_ query: String, order: FileSearchOrder = .nameAscending) -> [String] {
            content.searchNow(sub.path + "/ " + query, options: .init(order: order)).map { ($0.path as NSString).lastPathComponent }
        }
        #expect(results("annual | spring") == ["alpha.txt", "beta.md", "delta.md", "gamma.txt"])
        #expect(results("annual fz:alp | spring fz:dlt") == ["alpha.txt", "delta.md"])
        #expect(results("annual !fz:bt") == ["alpha.txt"])
        #expect(results("annual ext:txt | spring *.md") == ["alpha.txt", "delta.md"])
        #expect(results("annual :folder | spring ^gam") == ["gamma.txt"])
        #expect(results("annual | annual *.txt", order: .relevance).count == 2)
        #expect(results("\"annual report\"") == ["alpha.txt"])
        #expect(results("annual report") == ["alpha.txt", "beta.md"])
        #expect(results("annual \"x\"").isEmpty)
        #expect(results("annual *.txt | annual *.md | spring *.md") == ["alpha.txt", "beta.md", "delta.md"])
        #expect(results("annual *.txt | spring *.md", order: .relevance).count == 2)
        #expect(content.searchNow(sub.path + "/ annual *.txt | spring *.md", limit: 1).count == 1)
        #expect(content.searchNow(root.path + "/ annual | spring", within: sub.path).isEmpty)
        let q = FileMatcher.Query(sub.path + "/ alpha size:13 | beta size:1 | delta")
        let search = FileNameSearch(query: q, limit: 10, boosts: [:], preferredFolder: nil, options: .init(order: .nameAscending))
        let page = try #require(search.run(in: IndexedFolders(), isCancelled: { false }))
        #expect(page.results.map(\.name) == ["alpha.txt", "delta.md"])
    }

    @Test @MainActor func syntaxMenuAppendsToTheInputAndKeepsScope() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = FileSearchModel(index: FileIndex(mainRoots: []), contentIndex: ContentIndex(directory: root))
        var menus = 0
        model.onShowSyntaxMenu = { menus += 1 }
        func press() throws -> Bool {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                      timestamp: 0, windowNumber: 0, context: nil, characters: "/",
                                                      charactersIgnoringModifiers: "/", isARepeat: false, keyCode: KeyCode.slash))
            return model.handlePanelKey(event)
        }
        model.query = "invoice "
        #expect(try press())
        #expect(menus == 1)
        let menu = model.syntaxMenu()
        let jump = try #require(menu.items.first { $0.title.hasPrefix("fz:") })
        #expect(NSApplication.shared.sendAction(try #require(jump.action), to: jump.target, from: jump))
        #expect(model.query == "invoice fz:rpt")
        let label = "Report.pdf"
        let ordinary = FileSearchResult(path: "/sample/" + label, name: label, isDirectory: false, score: 0)
        #expect(model.nameHighlightRanges(for: ordinary).map { String(label[$0]) } == ["R", "p", "t"])
        model.query = "fz:rpt *.md | *.pdf"
        #expect(model.nameHighlightRanges(for: ordinary).isEmpty)
        model.query = "port fz:rpt"
        var fromContent = ordinary
        fromContent.snippet = "sample port"
        #expect(model.nameHighlightRanges(for: fromContent).map { String(label[$0]) } == ["R", "p", "t"])
        model.query = "invoice "
        let item = try #require(menu.items.first { $0.title.hasPrefix("ext:") })
        #expect(NSApplication.shared.sendAction(try #require(item.action), to: item.target, from: item))
        #expect(model.query == "invoice ext:pdf,docx")
        model.searchesContent = true
        model.scope = .contents
        model.query = "a | invoice *.pdf"
        #expect(!model.needsLongerQuery && model.canSearchCurrentContent)
        #expect(model.nameHighlightTerms == ["a", "invoice"])
        #expect(model.contentHighlightTerms == ["a", "invoice"])
        #expect(!model.syntaxMenu().items.contains { $0.title.hasPrefix(":folder") })
        model.query = "\"annual report\" *.txt | summer *.md"
        let selected = FileSearchResult(path: "/examples/test.txt", name: "test.txt", isDirectory: false, score: 0)
        #expect(model.contentHighlightTerms(for: selected) == ["annual report"])
        model.query = "invoice :folder"
        #expect(!model.canSearchCurrentContent)
        model.scope = .system
        #expect(try !press())
    }

    @Test @MainActor func hidingCancelsGlobalQueriesAndClearsStaleRows() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = FileSearchModel(index: FileIndex(mainRoots: []), contentIndex: ContentIndex(directory: root))
        model.isShown = true
        model.showPreview(query: "alpha", results: [.init(path: "/examples/alpha", name: "alpha", isDirectory: false, score: 1)])
        model.query = "size:empty | dm:today"
        #expect(model.waitingForNames)
        model.isShown = false
        #expect(!model.isLoadingResults)
        #expect(model.rows.isEmpty)
    }

    @Test func scopedAlternativesStayInsideAndOnlyLiftTheChosenExclusion() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let chosen = root.appendingPathComponent("chosen")
        let hidden = chosen.appendingPathComponent("hidden")
        let other = root.appendingPathComponent("other")
        let nested = other.appendingPathComponent("nested")
        let link = chosen.appendingPathComponent("link")
        try fm.createDirectory(at: hidden, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: other)
        for folder in [chosen, hidden, nested] { try Data().write(to: folder.appendingPathComponent("note.txt")) }
        func search(_ text: String) throws -> FileNameSearch.Page {
            let request = FileNameSearch(query: .init(text), limit: 10, boosts: [:], preferredFolder: nil,
                                         within: FileSearchFolder(path: chosen.path), excludedFolders: [chosen.path, hidden.path])
            return try #require(request.run(in: IndexedFolders(), isCancelled: { false }))
        }
        let ordinary = try search("note | other")
        #expect(ordinary.results.map(\.path) == [chosen.appendingPathComponent("note.txt").path])
        let beyond = try search(link.path + "/nested/ note | other")
        #expect(beyond.results.isEmpty && beyond.directory == .unavailable)
        let stale = IndexedFolders([
            chosen.path: FolderEntries([FileEntry(name: "link", isDirectory: true, isPackage: false)]),
            link.path: FolderEntries([FileEntry(name: "nested", isDirectory: true, isPackage: false)]),
        ])
        let request = FileNameSearch(query: .init(link.path + "/nested/ note | other"), limit: 10,
                                     boosts: [:], preferredFolder: nil, within: FileSearchFolder(path: chosen.path))
        let page = try #require(request.run(in: stale, isCancelled: { false }))
        #expect(page.directory == .unavailable && page.results.isEmpty)
        let outside = try search(nested.path + "/ note | other")
        #expect(outside.results.isEmpty && outside.directory == .outsideFolder)
    }

    @Test func phraseSnippetsAndInspectorFollowTheActualMatch() throws {
        let source = String(repeating: "annual news\n", count: 128) + "ANNUAL\n   report"
        let terms = ["annual report"]
        let snippet = ContentIndex.snippet(in: source, terms: terms)
        #expect(snippet == "ANNUAL report")
        let matches = try #require(ContentMatchExtractor.extract(path: "/example.txt", text: source, terms: terms))
        #expect(matches.occurrences.map(\.lineNumber) == [129])
        #expect(ContentIndex.findAcrossWhitespace("annual report", in: "annualreport") == nil)
    }

    @Test func closingAPastedPathNeverStartsOrContinuesTheGlobalFallback() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let query = FileMatcher.Query(missing.path + "/readme")
        let closed = FileNameRequest(direct: true)
        let search = FileNameSearch(query: query, limit: 5, boosts: [:], preferredFolder: nil, beginFallback: closed.beginFallback)
        closed.closePanel()
        let page = try #require(search.run(in: index, isCancelled: closed.isCancelled))
        #expect(page.results.isEmpty)
        let open = FileNameRequest(direct: true)
        let normal = FileNameSearch(query: query, limit: 5, boosts: [:], preferredFolder: nil, beginFallback: open.beginFallback)
        #expect(normal.run(in: index, isCancelled: open.isCancelled)?.results.isEmpty == false)
        open.closePanel()
        #expect(open.isCancelled())
    }
}
