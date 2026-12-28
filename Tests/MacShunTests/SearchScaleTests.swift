// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import MacShun

struct SearchScaleTests {
    @Test func broadPrefixRetainsOffscreenNamesAcrossWordAndPartitionBoundaries() throws {
        func file(_ name: String, display: String? = nil) -> FileEntry {
            FileEntry(name: name, isDirectory: false, isPackage: false, displayName: display)
        }
        var index = IndexedFolders()
        let common = FolderEntries([file("report.txt"), file("readme.md"), file("other.csv"), file("日历")])
        for i in 0..<8300 { index["/group/\(i)"] = common }
        var special = FolderEntries((0..<128).map { file("sample-\($0)") })
        special.append(file("alias", display: "report-final"))
        special.append(file("report-final.txt"))
        special.append(file("日报"))
        index["/other"] = special
        index["/excluded"] = FolderEntries([file("report-final")])
        let cache = FileNameCache()
        func compare(_ text: String, excluding: [String] = []) throws -> [String] {
            let request = FileNameSearch(query: .init(text), limit: 3, boosts: [:], preferredFolder: nil,
                                         excludedFolders: excluding)
            let reference = try #require(request.run(in: index, isCancelled: { false }))
            let page = try #require(request.run(in: index, cache: cache, isCancelled: { false }))
            #expect(page.results == reference.results)
            return page.results.map(\.path)
        }
        #expect(try compare("r").count == 3)
        #expect(try compare("rb") == ["/other/日报"])
        #expect(try compare("日").count == 3)
        #expect(try compare("日报") == ["/other/日报"])
        #expect(try compare("rep", excluding: ["/excluded"]).count == 3)
        #expect(try compare("report", excluding: ["/excluded"]).count == 3)
        #expect(try compare("report-final", excluding: ["/excluded"]) == ["/other/alias", "/other/report-final.txt"])
        #expect(try compare("report-final").count == 3)
        index["/other"] = FolderEntries([file("report-new")])
        #expect(try compare("report-new") == ["/other/report-new"])
        cache.reset()
        #expect(try compare("report").count == 3)
    }

    @Test func backspacingReusesOnlyTheRetainedPageOfAnEarlierPrefix() throws {
        let files = (0..<160).map { FileEntry(name: "document-\($0)", isDirectory: false, isPackage: false) }
        var index = IndexedFolders(["/one": FolderEntries(files)])
        let cache = FileNameCache()
        for n in 1...8 {
            let request = FileNameSearch(query: .init(String("document".prefix(n))), limit: 121, boosts: [:], preferredFolder: nil)
            _ = try #require(request.run(in: index, cache: cache, isCancelled: { false }))
        }
        let request = FileNameSearch(query: .init("do"), limit: 121, boosts: [:], preferredFolder: nil)
        let key = try #require(FileNameCache.Key(request))
        let ranked = try #require(request.run(in: index, isCancelled: { false })).results
        #expect(cache.lookup(key, limit: 61, in: index).rows == Array(ranked.prefix(61)))
        #expect(cache.lookup(key, limit: 121, in: index).rows == nil)
        index["/one"] = nil
        #expect(cache.lookup(key, limit: 61, in: index).rows == nil)
    }

    @Test func chineseAndPinyinPrefixesKeepOffsetsAcrossSkippedAndSplitFolders() throws {
        func file(_ name: String, display: String? = nil) -> FileEntry {
            FileEntry(name: name, isDirectory: false, isPackage: false, displayName: display)
        }
        let ordinary = FolderEntries([file("notes"), file("readme", display: "manual")])
        let common = FolderEntries([file("年度计划.pdf"), file("report")])
        var folders = IndexedFolders()
        for i in 0..<8400 {
            folders["/han/\(i)"] = common
            folders["/other/\(i)"] = ordinary
        }
        folders["/label"] = FolderEntries([file("statement", display: "年度报价")])
        folders["/exclude"] = FolderEntries([file("年度报价.pdf")])
        var large = FolderEntries()
        for i in 0..<IndexedFolders.sliceThreshold { large.append(file("part-\(i)")) }
        large.append(file("年度报价.xlsx"))
        folders["/split"] = large
        let cache = FileNameCache()
        for word in ["年度报价", "ndbj", "niandubj", "niandubaojia"] {
            cache.reset()
            for n in 1...word.count {
                let search = FileNameSearch(query: .init(String(word.prefix(n))), limit: 5,
                                            boosts: ["/label/statement": 5], preferredFolder: nil,
                                            excludedFolders: ["/exclude"])
                let ranked = try #require(search.run(in: folders, cache: cache, isCancelled: { false }))
                let full = try #require(search.run(in: folders, isCancelled: { false }))
                #expect(ranked.results == full.results)
                if n == word.count {
                    #expect(Set(ranked.results.map(\.path)) == ["/label/statement", "/split/年度报价.xlsx"])
                }
            }
        }
    }

    @Test func typedPrefixesKeepAllFoldersIncludingLargeOnes() throws {
        var index = IndexedFolders()
        let ordinary = FolderEntries([FileEntry(name: "notes.csv", isDirectory: false, isPackage: false)])
        for i in 0..<512 { index["/unit/\(i)"] = ordinary }
        let matches = FolderEntries([FileEntry(name: "prefix-result.txt", isDirectory: false, isPackage: false)])
        index["/sample/A"] = matches
        index["/sample/B"] = matches
        var large = FolderEntries()
        for i in 0..<IndexedFolders.sliceThreshold {
            large.append(FileEntry(name: "other-\(i)", isDirectory: false, isPackage: false))
        }
        large.append(FileEntry(name: "prefix-result.txt", isDirectory: false, isPackage: false))
        index["/large"] = large
        let cache = FileNameCache()
        for text in ["pre", "prefix", "prefix-r", "prefix-result", "prefix-x", "prefix-"] {
            let request = FileNameSearch(query: .init(text), limit: 3, boosts: [:], preferredFolder: nil)
            let actual = try #require(request.run(in: index, cache: cache, isCancelled: { false }))
            let all = try #require(request.run(in: index, isCancelled: { false }))
            #expect(actual.results == all.results)
            #expect(actual.results.count == (text == "prefix-x" ? 0 : 3))
        }
    }

    @Test func matchingSlicesOfTheSameFolderUseOneCacheSlot() throws {
        let common = FolderEntries([FileEntry(name: "report", isDirectory: false, isPackage: false)])
        var folders = IndexedFolders()
        for i in 0..<8191 { folders["/small/\(i)"] = common }
        var large = FolderEntries()
        for i in 0..<IndexedFolders.sliceThreshold {
            large.append(FileEntry(name: i.isMultiple(of: 2048) ? "report-\(i)" : "other-\(i)",
                                   isDirectory: false, isPackage: false))
        }
        folders["/split"] = large
        let cache = FileNameCache()
        let request = FileNameSearch(query: .init("rep"), limit: 5, boosts: [:], preferredFolder: nil)
        _ = try #require(request.run(in: folders, cache: cache, isCancelled: { false }))
        let key = try #require(FileNameCache.Key(.init(query: .init("repo"), limit: 5, boosts: [:], preferredFolder: nil)))
        let candidates = try #require(cache.lookup(key, limit: 5, in: folders).directories)
        #expect(candidates.count == 8192)
        #expect(candidates.contains("/split"))
    }

    @Test func finishedPrefixesKeepSmallPagesWithoutTruncatingLaterRequests() throws {
        let files = (0..<150).map { FileEntry(name: "report-\($0).txt", isDirectory: false, isPackage: false) }
        var index = IndexedFolders(["/one": FolderEntries(files)])
        let cache = FileNameCache()
        func request(_ text: String, _ limit: Int) -> FileNameSearch {
            FileNameSearch(query: .init(text), limit: limit, boosts: [:], preferredFolder: nil)
        }
        func cached(_ text: String, _ limit: Int) throws -> [FileSearchResult] {
            try #require(request(text, limit).run(in: index, cache: cache, isCancelled: { false })).results
        }
        let first = try cached("report", 121)
        let key = try #require(FileNameCache.Key(request("report", 61)))
        for word in ["image", "project", "archive", "年度 计划书"] {
            for n in 1...word.count { _ = try cached(String(word.prefix(n)), 61) }
        }
        // 长页已降为首屏，扩展到第二页时必须重新收集，不能复用丢失了目录集合的截断页。
        #expect(cache.lookup(key, limit: 121, in: index).rows == nil)
        #expect(cache.lookup(key, limit: 61, in: index).rows == Array(first.prefix(61)))
        let more = try cached("report", 150)
        #expect(more.count == 150)
        #expect(Array(more.prefix(121)) == first)
        // 每个键都不是下一项的前缀，准确地填满 16 个位置。
        for i in 0..<15 { _ = try cached("other-\(i)", 61) }
        let nextOldest = try #require(FileNameCache.Key(request("other-0", 61)))
        #expect(cache.lookup(key, limit: 61, in: index).rows?.count == 61)
        _ = try cached("other-15", 61)
        #expect(cache.lookup(nextOldest, limit: 61, in: index).rows == nil)
        #expect(cache.lookup(key, limit: 61, in: index).rows?.count == 61)
        for i in 16..<32 { _ = try cached("other-\(i)", 61) }
        #expect(cache.lookup(key, limit: 61, in: index).rows == nil)
        _ = try cached("report", 61)
        index["/one"] = nil
        #expect(try cached("report", 61).isEmpty)
    }

    @Test func recentSearchesRespectTheOriginalTotalRowBudget() throws {
        let index = IndexedFolders()
        let cache = FileNameCache()
        func key(_ i: Int) throws -> FileNameCache.Key {
            try #require(FileNameCache.Key(.init(query: .init("number-\(i)"), limit: 2048, boosts: [:], preferredFolder: nil)))
        }
        let old = try key(0)
        _ = cache.lookup(old, limit: 1, in: index)
        let rows = Array(repeating: FileSearchResult(path: "/a", name: "a", isDirectory: false, score: 1), count: 2048)
        for i in 0...4 { cache.save(.init(key: try key(i), limit: 2048, rows: rows, directories: ["/"])) }
        #expect(cache.lookup(old, limit: 1, in: index).rows == nil)
        for i in 1...4 {
            let active = try key(i)
            #expect(cache.lookup(active, limit: 2048, in: index).rows?.count == 2048)
        }
        cache.reset()
        #expect(cache.lookup(try key(4), limit: 1, in: index).rows == nil)
    }

    @Test func boundDirectoryFactsFollowReusedEntriesAndRespectAliasBoundaries() throws {
        let listing = FolderEntries([FileEntry(name: "Quote-001.pdf", isDirectory: false, isPackage: false)])
        var index = IndexedFolders(["/Home/DeskTop": listing, "/Home/DesktopOld": listing, "/A/Cafe\u{301}": listing])
        index["/Home/.Backup"] = index["/Home/DeskTop"]
        func paths(_ text: String) throws -> [String] {
            try #require(FileNameSearch(query: .init(text), limit: 10, boosts: [:], preferredFolder: nil)
                .run(in: index, isCancelled: { false })).results.map(\.path)
        }
        #expect(try paths("桌面 quote") == ["/Home/DeskTop/Quote-001.pdf"])
        #expect(try paths("DESKT quote").count == 2)
        #expect(try paths("café quote") == ["/A/Café/Quote-001.pdf"])
        #expect(try paths("quote").last == "/Home/.Backup/Quote-001.pdf")
        #expect(try paths("backup *.pdf") == ["/Home/.Backup/Quote-001.pdf"])
    }

    @Test func directoryScoreBoundPreservesInputSpellingWhenHistoryBreaksATie() throws {
        let path = "/folder//sub"
        let target = "before-report.txt"
        let names = (0..<8).map { "report-\($0).txt" } + [target]
        let index = IndexedFolders([path: FolderEntries(names.map { FileEntry(name: $0, isDirectory: false, isPackage: false) })])
        let request = FileNameSearch(query: .init("report"), limit: 1, boosts: [path + "/" + target: 40], preferredFolder: nil)
        let page = try #require(request.run(in: index, isCancelled: { false }))
        #expect(page.results.first?.name == target)
    }

    @Test func numberedNamesUseTheSameOrderAsFinder() {
        let starts = ["photo-", "IMG_", "A03-", "资料", "图纸-", "é", "🙂", "٣", "1.", ""]
        let numbers = ["0", "01", "1", "02", "2", "10", "003", "009", "999", "12345678901234567890", "179", "49", "9911"]
        let endings = ["", ".pdf", "-10", "9", "Q", "版", "٣"]
        for start in starts {
            let names = numbers.enumerated().map { i, n in start + n + endings[i % endings.count] }
            for a in names {
                for b in names {
                    #expect(FileSearchOrder.naturalOrder(a, b) == a.localizedStandardCompare(b))
                }
            }
        }
    }

    @Test func reachableSyllablesMatchReferenceAtBitBoundaries() {
        let sequences = [["nian", "du", "bao", "jia", "a", "b"], ["lv", "se", "li", "zhuang"],
                         ["zhang", "zhan", "zhong", "zhi", "zhu"], Array(repeating: "aa", count: 70)]
        let terms = ["ndbj", "niandubj", "nbj", "bjiab", "luse", "lvsl", "zhzhz", "zhangzanz",
                     String(repeating: "a", count: 63), String(repeating: "a", count: 64),
                     String(repeating: "a", count: 65), String(repeating: "a", count: 63) + "x"]
        for syllables in sequences {
            let bytes = Array(syllables.joined(separator: "\0").utf8)
            let chars = syllables.map(Array.init)
            for term in terms {
                let reference = PinyinIndex.syllableMatch(Array(term), chars)
                let actual = bytes.withUnsafeBufferPointer { PinyinIndex.syllableMatch(Array(term.utf8), encoded: $0) }
                #expect(actual == reference)
                let compiled = PinyinIndex.SyllablePattern(Array(term.utf8))
                if let compiled {
                    #expect(bytes.withUnsafeBufferPointer { compiled.matches($0) } == reference)
                } else {
                    #expect(term.utf8.count > 64)
                }
            }
        }
    }

    @Test func compiledPinyinDoesNotBridgeAnUnknownSyllableOrSkipLetters() throws {
        let encoded: [UInt8] = Array("nian\0du\0".utf8) + [0xff, 0] + Array("lv\0se\0a\0b".utf8)
        for term in ["n", "nd", "niand", "lu", "lv", "lsab", "lseab", "luseab", "ab", "nls", "nida", "dl", "le", "lb", "xx"] {
            let word = Array(term.utf8)
            let pattern = try #require(PinyinIndex.SyllablePattern(word))
            let expected = encoded.withUnsafeBufferPointer { PinyinIndex.syllableMatch(word, encoded: $0) }
            #expect(encoded.withUnsafeBufferPointer { pattern.matches($0) } == expected)
        }
        #expect(PinyinIndex.SyllablePattern([]) == nil)
        #expect(PinyinIndex.SyllablePattern(Array("报价".utf8)) == nil)
    }

    @Test func largeDurableCacheDefersBurstRewritesWithoutLosingChanges() {
        var gate = DriveCacheSaveGate()
        let root = "/example"
        gate.noteJournaledCache(root: root, bytes: DriveCacheSaveGate.largeCacheBytes, savedAt: 0)
        for minute in 1..<30 {
            gate.recordDirty(root: root, mutations: 200)
            let early = gate.evaluateFlush(now: Double(minute * 60))
            #expect(early.readyRoots.isEmpty)
            #expect(early.nextRetryDelay == Double((30 - minute) * 60))
        }
        #expect(gate.defersQuitSave(root: root, now: 1700))
        #expect(!gate.defersQuitSave(root: root, now: 1800))
        #expect(!gate.defersQuitSave(root: "/another", now: 1700))
        #expect(gate.evaluateFlush(now: 1800).readyRoots == [root])
        gate.recordDirty(root: root, mutations: 80)
        gate.noteJournaledCache(root: root, bytes: DriveCacheSaveGate.largeCacheBytes, savedAt: 1802)
        #expect(gate.dirtyRootCount == 1)
        #expect(gate.evaluateFlush(now: 1860).readyRoots.isEmpty)
        #expect(gate.evaluateFlush(now: 3602).readyRoots == [root])
    }
}
