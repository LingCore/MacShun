// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import MacShun

@Suite("正文索引快速启动")
struct ContentStartupTests {
    @Test func extractionConcurrencyAccountsForScansAndHeavyDocuments() {
        typealias Job = ContentIndex.PendingDocument
        #expect(Job(kind: .image, size: 4096).batchLimit(ocr: true, lowPower: false) == 1)
        let pdf = Job(kind: .pdf, size: 1024)
        #expect(pdf.batchLimit(ocr: true, lowPower: false) == 1)
        #expect(pdf.batchLimit(ocr: false, lowPower: false) == 2)
        #expect(pdf.batchLimit(ocr: false, lowPower: true) == 1)
        for format in [ContentExtractor.Kind.docx, .xlsx, .pptx, .rtf, .legacyDoc, .epub, .pdf] {
            #expect(Job(kind: format, size: 16 << 20).batchLimit(ocr: false, lowPower: false) == 1)
            #expect(Job(kind: format, size: 8192).batchLimit(ocr: false, lowPower: false) == 2)
        }
        #expect(Job(kind: .text, size: 32 << 20).batchLimit(ocr: true, lowPower: false) == 16)
    }

    @Test func fastNormalizationCoversOnlyStableUTF8() {
        let basic = String(String.UnicodeScalarView((0x4E00...0x9FFF).compactMap(Unicode.Scalar.init)))
        let key = "/example/" + basic + "/A-123.txt"
        #expect(Array(key.utf8).withUnsafeBufferPointer(SearchPathNormalization.knownNFC))
        #expect(key.utf8.elementsEqual(key.precomposedStringWithCanonicalMapping.utf8))
        for other in ["Cafe\u{301}", "テ\u{3099}", "\u{1100}\u{1161}", "\u{212B}", "报告💡", "\u{4DFF}", "\u{A000}"] {
            let path = "/目录/" + other + ".md"
            #expect(!Array(path.utf8).withUnsafeBufferPointer(SearchPathNormalization.knownNFC))
            #expect(SearchPathNormalization.key(path).utf8.elementsEqual(path.precomposedStringWithCanonicalMapping.utf8))
        }
        let invalid: [[UInt8]] = [[0xE4], [0xE9, 0xBE], [0xE6, 0x20, 0xBE], [0xE4, 0xB8, 0xFF]]
        for bytes in invalid { #expect(!bytes.withUnsafeBufferPointer(SearchPathNormalization.knownNFC)) }
    }

    @Test func reopeningCountsSearchableRowsAcrossReplacementsAndTextlessFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let db = root.appendingPathComponent("index")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = ContentIndex(directory: db)
        let paths = ["报告.txt", "テ\u{3099}.txt", "\u{1100}\u{1161}.txt", "Cafe\u{301}.txt"].map { root.appendingPathComponent($0).path }
        for path in paths { try Data("samplemarker".utf8).write(to: URL(fileURLWithPath: path)) }
        index.start()
        defer { index.stop(deleteData: false); index.waitUntilIdle() }
        index.sync(files: paths, scopes: [])
        index.waitUntilIdle()
        try Data("changedmarker text".utf8).write(to: URL(fileURLWithPath: paths[1]))
        index.sync(files: paths.map(\.precomposedStringWithCanonicalMapping), scopes: [])
        index.waitUntilIdle()
        index.stop(deleteData: false)
        index.waitUntilIdle()
        do {
            let sql = try #require(SQLiteDatabase(path: db.appendingPathComponent("content.sqlite").path, create: false))
            try #require(sql.execute("INSERT INTO docs (path, mtime, size) VALUES ('/synthetic/empty.pdf', 1, 1)"))
            #expect(sql.int("SELECT count(*) FROM docs") == 5)
            #expect(sql.int("SELECT count(*) FROM docs WHERE text IS NOT NULL") == 4)
        }
        index.start()
        index.waitUntilIdle()
        #expect(index.documentCountNow == 4)
        #expect(index.searchNow("samplemarker").count == 3)
        #expect(index.searchNow("changedmarker").map(\.path) == [paths[1]])
        index.sync(files: paths.map(\.precomposedStringWithCanonicalMapping), scopes: [])
        index.waitUntilIdle()
        #expect(index.documentCountNow == 4)
    }

    @Test func coalescedDirectoryChecksRespectNewerDeletesAndNestedScopes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let documents = root.appendingPathComponent("files")
        let nested = documents.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = documents.appendingPathComponent("early.txt")
        let last = documents.appendingPathComponent("last.txt")
        let child = nested.appendingPathComponent("child.txt")
        for note in [first, last, child] { try Data("indexmarker".utf8).write(to: note) }
        let index = ContentIndex(directory: root.appendingPathComponent("index"))
        index.start()
        defer { index.stop(deleteData: false); index.waitUntilIdle() }
        index.sync(files: [first.path, child.path], scopes: [])
        index.waitUntilIdle()
        #expect(index.documentCountNow == 2)
        let initial = FolderEntries([.init(name: first.lastPathComponent, isDirectory: false, isPackage: false)])
        let final = FolderEntries([.init(name: last.lastPathComponent, isDirectory: false, isPackage: false)])
        for _ in 0..<50 { index.syncChangedDirectory(documents.path, entries: initial) }
        index.removeMissing(present: [], scopes: [.init(folder: documents.path, recursive: false)])
        index.syncChangedDirectory(documents.path, entries: final)
        index.waitUntilIdle()
        #expect(Set(index.searchNow("indexmarker").map(\.path)) == [last.path, child.path])
        index.syncChangedDirectory(documents.path, entries: final)
        index.removeMissing(present: [], scopes: [.init(folder: documents.path, recursive: true)])
        index.waitUntilIdle()
        #expect(index.documentCountNow == 0)
    }

    @Test @MainActor func repeatedDirectoryEventsCountAPendingEditOnlyOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let files = root.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = files.appendingPathComponent("note.txt")
        try Data("initial marker".utf8).write(to: file)
        let index = ContentIndex(directory: root.appendingPathComponent("index"))
        index.start()
        defer { index.stop(deleteData: false); index.waitUntilIdle() }
        index.sync(files: [file.path], scopes: [])
        index.waitUntilIdle()
        try Data("edited once".utf8).write(to: file)
        for i in 0..<20 { try Data("other".utf8).write(to: files.appendingPathComponent("other-\(i).txt")) }
        let listing = try #require(FileSearchDirectory.read(files.path))
        // 面板显示期间暂缓批量读取，反复核对同一份已排队的修改。
        index.setPanelVisible(true)
        for _ in 0..<5 {
            index.syncChangedDirectory(files.path, entries: listing.entries)
            #expect(index.documentCountNow == 1)
        }
        #expect(index.healthSnapshot().churnCooldownedCount == 0)
    }
}
