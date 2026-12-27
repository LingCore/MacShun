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

    @Test func folderHeavyListingsUseOneFoundationBatchWithoutPublishingAPartialPrefix() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<145 {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("folder-\(i)"), withIntermediateDirectories: true)
        }
        var visits = 0
        let fast = LocalDirectoryReader.read(root.path, isCancelled: { false }) { _ in visits += 1 }
        #expect(!fast && visits == 0)
        let all = try #require(FileSearchDirectory.read(root.path, recordStamp: true, isCancelled: { false }))
        #expect(all.entries.count == 145)
        #expect(Set(all.subfolders).count == 145)
        #expect(all.entries.directoryFingerprint == DirectoryStamp(path: root.path)?.hashValue)
        let small = root.appendingPathComponent("folder-0")
        try FileManager.default.createDirectory(at: small.appendingPathComponent("nested"), withIntermediateDirectories: true)
        let row = try #require(FileSearchDirectory.readLocal(small.path, stamp: nil, isCancelled: { false }))
        #expect(row.subfolders == [small.appendingPathComponent("nested").path])
    }

    @Test func largeFolderOnlyDirectoriesStreamAndBufferedVisitsRemainCancellable() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        func create(_ range: Range<Int>) throws {
            for index in range {
                try FileManager.default.createDirectory(at: root.appendingPathComponent("folder-\(index)"), withIntermediateDirectories: true)
            }
        }
        try create(0..<2)
        var visits = 0
        let small = LocalDirectoryReader.read(root.path, isCancelled: { visits > 0 }) { _ in visits += 1 }
        #expect(!small && visits > 0)
        try create(2..<540)
        visits = 0
        let stopped = LocalDirectoryReader.read(root.path, isCancelled: { visits >= 64 }) { _ in visits += 1 }
        #expect(!stopped && visits == 64)
        visits = 0
        let complete = LocalDirectoryReader.read(root.path, isCancelled: { false }) { _ in visits += 1 }
        #expect(complete && visits == 540)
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

    @Test func bulkMetadataHasStatPrecisionAndNeverCrossesFileNames() throws {
        let root = try fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("Folder")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: folder)
        try Data().write(to: root.appendingPathComponent(".DS_Store"))
        for i in 0..<384 {
            let name = i.isMultiple(of: 2) ? "entry-\(i)-资源.json" : "Cafe\u{301}-entry-\(i).txt"
            let file = root.appendingPathComponent(name)
            try Data(repeating: 0x5C, count: (i * 71) % 563).write(to: file)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000.125 + Double(i) / 17)], ofItemAtPath: file.path)
        }
        let entries = try #require(FileSearchDirectory.read(root.path)?.entries)
        let folders = IndexedFolders([root.path: entries])
        var bulk: [Int: FileSearchMetadata] = [:]
        LocalDirectoryReader.fillMetadata(in: root.path, entries: entries, values: &bulk, isCancelled: { false })
        try #require(bulk.count == 384)
        for (index, value) in bulk {
            let name = entries.name(at: index)
            #expect(name.hasPrefix("entry-") || name.contains("-entry-"))
            #expect(value == FileSearchMetadata.read(root.appendingPathComponent(name).path))
        }
        let cache = FileNameCache()
        func compare() throws {
            for (text, order) in [("entry", FileSearchOrder.largest), ("entry", .oldest), ("size:250..500", .relevance)] {
                let search = FileNameSearch(query: .init(text), limit: 70, boosts: [:], preferredFolder: nil,
                                            options: .init(order: order, showsMetadata: true))
                let cached = try #require(search.run(in: folders, cache: cache, isCancelled: { false }))
                let direct = try #require(search.run(in: folders, isCancelled: { false }))
                #expect(cached.results == direct.results)
            }
        }
        try compare()
        let remove = try #require(bulk.keys.min())
        try fm.removeItem(at: root.appendingPathComponent(entries.name(at: remove)))
        try Data(count: 999).write(to: root.appendingPathComponent("different-entry.txt"))
        cache.attributes.invalidate()
        try compare()
        var cancelled: [Int: FileSearchMetadata] = [:]
        LocalDirectoryReader.fillMetadata(in: root.path, entries: entries, values: &cancelled, isCancelled: { true })
        #expect(cancelled.isEmpty)
    }

    @Test func displayMetadataIsOnlyReusedForMatchingVisibleRowsAndExpiresOnChanges() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<20 { try Data(count: i + 1).write(to: root.appendingPathComponent("file-\(i).txt")) }
        let entries = try #require(FileSearchDirectory.read(root.path)?.entries)
        let index = IndexedFolders([root.path: entries])
        let cache = FileNameCache()
        func page(_ count: Int, order: FileSearchOrder = .nameAscending) throws -> [FileSearchResult] {
            let request = FileNameSearch(query: .init("file"), limit: count + 4, boosts: [:], preferredFolder: nil,
                                         options: .init(order: order, showsMetadata: true), visibleLimit: count)
            return try #require(request.run(in: index, cache: cache, isCancelled: { false })).results
        }
        let first = try page(3)
        #expect(first.prefix(3).compactMap { $0.metadata?.size } == [1, 2, 3])
        #expect(first.dropFirst(3).allSatisfy { $0.metadata == nil })
        #expect(cache.attributes.displayedPage().count == 3)
        let next = try page(6)
        #expect(next.prefix(6).compactMap { $0.metadata?.size } == [1, 2, 3, 4, 5, 6])
        #expect(try page(4, order: .nameDescending).prefix(4).compactMap { $0.metadata?.size } == [20, 19, 18, 17])
        try Data(count: 512).write(to: root.appendingPathComponent("file-19.txt"))
        cache.attributes.invalidate()
        #expect(cache.attributes.displayedPage().isEmpty)
        #expect(try page(5, order: .nameDescending).first?.metadata?.size == 512)
        #expect(cache.attributes.displayedPage().count == 5)
        cache.reset()
        #expect(cache.attributes.displayedPage().isEmpty)
    }

    @Test func metadataDoesNotBypassTheFullPathLimit() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var deep = root.path
        while deep.utf8.count < Int(PATH_MAX) - 124 {
            deep += "/" + String(repeating: "a", count: 70)
            try #require(mkdir(deep, 0o700) == 0)
        }
        let fd = open(deep, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(fd >= 0)
        defer { close(fd) }
        let long = String(repeating: "z", count: 190) + ".txt"
        let child = openat(fd, long, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        try #require(child >= 0)
        close(child)
        defer { unlinkat(fd, long, 0) }
        let entries = try #require(FileSearchDirectory.read(deep)?.entries)
        #expect(entries.index(ofName: long) != nil)
        #expect(FileSearchMetadata.read(deep + "/" + long) == nil)
        var values: [Int: FileSearchMetadata] = [:]
        LocalDirectoryReader.fillMetadata(in: deep, entries: entries, values: &values, isCancelled: { false })
        #expect(values.isEmpty)
    }
}
