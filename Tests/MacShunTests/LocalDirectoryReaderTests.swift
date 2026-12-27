// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import Testing
@testable import MacShun

@Suite("本地目录批量读取")
struct LocalDirectoryReaderTests {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func bulkAndFoundationPreserveNamesFlagsAndTraversal() throws {
        let root = try fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        for name in ["Example.app", "Book.pages", "Projects", "node_modules", ".hidden", "a:b", "目录", ".DS_Store"] {
            try fm.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        for name in ["Résumé.txt", "cafe\u{301}.md", "🤝🏻.png", "._archive", ".gitignore", ".localized",
                     "folder.app.zip", "leading space.txt", "a:b.txt", "marked", "FinderInfo", String(repeating: "界", count: 120)] {
            try Data().write(to: root.appendingPathComponent(name))
        }
        try fm.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: root.appendingPathComponent("Projects"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("missing"), withDestinationURL: root.appendingPathComponent("unknown"))
        var marked = root.appendingPathComponent("marked")
        var attributes = URLResourceValues()
        attributes.isHidden = true
        try marked.setResourceValues(attributes)
        var finder = [UInt8](repeating: 0, count: 32)
        finder[8] = 0x40
        let info = root.appendingPathComponent("FinderInfo")
        try #require(finder.withUnsafeBytes { setxattr(info.path, "com.apple.FinderInfo", $0.baseAddress, $0.count, 0, 0) } == 0)
        let stamp = try #require(DirectoryStamp(path: root.path))
        let native = try #require(FileSearchDirectory.readLocal(root.path, stamp: stamp, isCancelled: { false }))
        let reference = try #require(FileSearchDirectory.readUsingFoundation(root.path, stamp: stamp, isCancelled: { false }))
        func sortedEntries(_ list: FileSearchDirectory) -> [[UInt8]] {
            let entries = list.entries
            return entries.indices.map { i in
                Array(entries.name(at: i).utf8) + [0, entries.items[i].flags] + Array((entries.displayName(at: i) ?? "").utf8)
            }.sorted { $0.lexicographicallyPrecedes($1) }
        }
        #expect(sortedEntries(native) == sortedEntries(reference))
        #expect(Set(native.subfolders) == Set(reference.subfolders))
        #expect(native.entries.directoryFingerprint == stamp.hashValue)
        #expect(!native.entries.containsFolder(named: "Example.app"))
        #expect(!native.entries.containsFolder(named: "node_modules"))
        #expect(!native.entries.containsFolder(named: "alias"))
        #expect(FileSearchDirectory.read(root.appendingPathComponent("alias").path) == nil)
        #expect(native.entries.index(ofName: "marked") == nil)
    }

    @Test func multiBatchReadDiscardsPartialResultsAndReleasesTheDirectory() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<900 { try Data().write(to: root.appendingPathComponent("file-\(i).txt")) }
        var count = 0
        let stopped = LocalDirectoryReader.read(root.path, isCancelled: { count >= 280 }) { _ in count += 1 }
        #expect(!stopped && count >= 280 && count < 900)
        var checks = 0
        let partial = FileSearchDirectory.read(root.path, isCancelled: {
            checks += 1
            return checks > 3
        })
        #expect(partial == nil)
        var ordinary = 0
        let ok = LocalDirectoryReader.read(root.path, isCancelled: { false }) {
            if $0.plainFile { ordinary += 1 }
        }
        #expect(ok && ordinary == 900)
        let complete = try #require(FileSearchDirectory.read(root.path))
        #expect(complete.entries.count == 900)
        #expect(complete.subfolders.isEmpty)
    }
}
