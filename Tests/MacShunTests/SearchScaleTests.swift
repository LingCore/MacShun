// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import MacShun

struct SearchScaleTests {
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
            }
        }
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
