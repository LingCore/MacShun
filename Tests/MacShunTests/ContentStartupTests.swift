// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import MacShun

@Suite("正文索引快速启动")
struct ContentStartupTests {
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
}
