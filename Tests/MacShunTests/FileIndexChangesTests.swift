// SPDX-License-Identifier: MIT

import CoreServices
import Foundation
import Testing
@testable import MacShun

struct FileIndexChangesTests {
    @Test func quickDeliveryIsBoundedWhenBackgroundSavesKeepComing() {
        var pacing = LocalChangePacing()
        for _ in 0..<4 {
            #expect(pacing.delay(visible: false, quiet: false, small: true, stormLevel: 0,
                                 stormDelay: 3, scheduled: false) == 0.05)
        }
        #expect(pacing.delay(visible: false, quiet: false, small: true, stormLevel: 0,
                             stormDelay: 3, scheduled: false) == 3)
        #expect(pacing.delay(visible: false, quiet: false, small: true, stormLevel: 3,
                             stormDelay: 90, scheduled: false) == 90)
        #expect(pacing.delay(visible: true, quiet: false, small: false, stormLevel: 3,
                             stormDelay: 90, scheduled: true) == 0.05)
        #expect(pacing.delay(visible: false, quiet: true, small: true, stormLevel: 3,
                             stormDelay: 90, scheduled: false) == 0.05)
    }

    @Test func localEventsUseTheSameSystemAliasesAsTheIndex() {
        let paths = LocalWatchPaths(["/tmp/Example", "/var/Work", "/Users/Shared"])
        #expect(Set(paths.roots) == ["/private/tmp/Example", "/private/var/Work", "/Users/Shared"])
        #expect(paths.directories(["/private/tmp/Example/A": true, "/private/var/Work": false,
                                   "/Users/Shared": false]) == ["/tmp/Example/A": true, "/var/Work": false, "/Users/Shared": false])
        let both = LocalWatchPaths(["/tmp/Example", "/private/tmp/Example"])
        #expect(both.directories(["/private/tmp/Example": true]) == ["/tmp/Example": true, "/private/tmp/Example": true])
        #expect(LocalWatchPaths(["/various"]).roots == ["/various"])
    }

    @Test func nativeEventsCopyUnicodeNamesAndRecoverAmbiguousDrops() throws {
        let roots = ["/example/one", "/example/two"]
        let name = roots[0] + "/Cafe\u{301}/报告😀.txt"
        var batch = FileIndexChanges()
        let write = UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemModified)
        name.withCString { batch.recordEvent($0, flags: write, roots: roots) }
        let stored = try #require(batch.files.keys.first)
        #expect(stored.utf8.elementsEqual(name.utf8))
        #expect(batch.files[stored] == .contents)
        batch.recordEvent(nil, flags: UInt32(kFSEventStreamEventFlagHistoryDone), roots: roots)
        batch.recordEvent(nil, flags: UInt32(kFSEventStreamEventFlagUnmount | kFSEventStreamEventFlagMustScanSubDirs), roots: roots)
        #expect(batch.directories.isEmpty)
        let dropped = UInt32(kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagMustScanSubDirs)
        "/".withCString { batch.recordEvent($0, flags: dropped, roots: roots) }
        #expect(batch.directories == [roots[0]: true, roots[1]: true])

        var invalid = FileIndexChanges()
        let malformed: [CChar] = [-1, 0]
        malformed.withUnsafeBufferPointer { invalid.recordEvent($0.baseAddress, flags: write, roots: roots) }
        #expect(invalid.directories == batch.directories)
        #expect(invalid.files.isEmpty)
    }

    @Test func mergedEventsKeepStructuralChangesAndRecursiveRescans() {
        let folder = "/Volumes/Example/Work"
        let path = folder + "/draft.txt"
        let write = UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemModified
                           | kFSEventStreamEventFlagItemInodeMetaMod)
        var writes = FileIndexChanges()
        writes.record(path, flags: write)
        writes.record(path, flags: write)
        #expect(writes.files == [path: .contents] && writes.directories.isEmpty)

        var replacement = FileIndexChanges()
        replacement.record(path, flags: write | UInt32(kFSEventStreamEventFlagItemRenamed))
        replacement.record(folder + "/", flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs))
        writes.record(folder, flags: 0)
        for (first, second) in [(writes, replacement), (replacement, writes)] {
            var batch = first
            batch.merge(second)
            #expect(batch.files == [path: .checkName])
            #expect(batch.directories == [folder: true])
        }
    }

    @Test func directoryMovesAndCoarseEventsReconcileTheReportedLocations() {
        let parent = "/Volumes/Example"
        let dir = parent + "/Reports"
        var batch = FileIndexChanges()
        batch.record(dir, flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemRenamed))
        #expect(batch.directories == [dir: false, parent: false])
        batch.record(parent, flags: UInt32(kFSEventStreamEventFlagRootChanged))
        batch.record(parent, flags: 0)
        #expect(batch.directories[parent] == true)
        var coarse = FileIndexChanges()
        coarse.record(dir, flags: 0)
        #expect(coarse.directories == [dir: false] && coarse.files.isEmpty)
        coarse.record(dir + "/item", flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagItemIsFile))
        #expect(coarse.directories == [dir: true] && coarse.files.isEmpty)
    }

    @Test func driveRescanSharesUnchangedBuffersButRechecksSpellingTypesAndRemovals() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("Draft.txt")
        try Data().write(to: file)
        let child = root.appendingPathComponent("part")
        try fm.createDirectory(at: child, withIntermediateDirectories: false)
        let old = try #require(FileSearchDirectory.readDrive(root.path)?.entries)
        let same = try #require(FileSearchDirectory.readDrive(root.path, reusing: old, isCancelled: { false }))
        let shared = old.bytes.withUnsafeBufferPointer { original in
            same.entries.bytes.withUnsafeBufferPointer { $0.baseAddress == original.baseAddress }
        }
        #expect(shared && same.subfolders == [child.path])
        try fm.moveItem(at: file, to: root.appendingPathComponent("draft.txt"))
        try fm.removeItem(at: child)
        try Data().write(to: child)
        let changed = try #require(FileSearchDirectory.readDrive(root.path, reusing: old, isCancelled: { false }))
        #expect(changed.subfolders.isEmpty)
        #expect(changed.entries.index(ofName: "draft.txt") != nil && changed.entries.index(ofName: "Draft.txt") == nil)
        #expect(old.containsFolder(named: "part") && !changed.entries.containsFolder(named: "part"))
        try fm.removeItem(at: child)
        let short = try #require(FileSearchDirectory.readDrive(root.path, reusing: changed.entries, isCancelled: { false }))
        #expect(short.entries.count == 1 && short.entries.index(ofName: "part") == nil)
    }

    @Test @MainActor func rebuildingAnExternalRootReconcilesRemovedSubtreesAndKeepsExplicitLocations() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let old = root.appendingPathComponent("before"), new = root.appendingPathComponent("after")
        let explicit = root.appendingPathComponent(".git/explicit")
        for dir in [old, explicit] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data().write(to: dir.appendingPathComponent("needle.txt"))
        }
        defer { try? fm.removeItem(at: root) }
        let index = FileIndex(mainRoots: [], externalRoots: { [root.path] })
        index.setIndexedLocations([try #require(FileSearchLocation(path: explicit.path, mounts: []))])
        index.start()
        defer { index.stop() }
        func complete() async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while index.isScanningDrives && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(!index.isScanningDrives)
        }
        func matches() async -> Set<String> {
            await withCheckedContinuation { continuation in
                index.search("needle") { continuation.resume(returning: Set($0.map(\.path))) }
            }
        }
        try await complete()
        let kept = explicit.appendingPathComponent("needle.txt").path
        #expect(await matches() == [kept, old.appendingPathComponent("needle.txt").path])
        try fm.moveItem(at: old, to: new)
        try Data().write(to: root.appendingPathComponent("newneedle.md"))
        index.rebuild()
        index.rebuild()  // 取消的那一代不能删掉新一代已经核过的目录。
        try await complete()
        #expect(await matches() == [kept, new.appendingPathComponent("needle.txt").path, root.appendingPathComponent("newneedle.md").path])
    }

    @Test func replacementProbeChecksActualSpellingTypeAndPresence() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let name = "Draft.txt"
        let file = folder.appendingPathComponent(name)
        try Data("original".utf8).write(to: file)
        let entries = try #require(FileSearchDirectory.readDrive(folder.path)?.entries)
        func unchanged(_ name: String) -> Bool {
            FileSearchDirectory.matchesDriveFile(at: folder.appendingPathComponent(name).path, name: name, in: entries)
        }
        try Data("replacement".utf8).write(to: file, options: .atomic)
        #expect(unchanged(name))
        #expect(unchanged("temporary.tmp"))
        try Data().write(to: folder.appendingPathComponent("new.txt"))
        #expect(!unchanged("new.txt"))
        try fm.moveItem(at: file, to: folder.appendingPathComponent("draft.txt"))
        #expect(!unchanged(name))
        #expect(!unchanged("draft.txt"))
        try fm.removeItem(at: folder.appendingPathComponent("draft.txt"))
        #expect(!unchanged(name))
        try fm.createDirectory(at: file, withIntermediateDirectories: false)
        #expect(!unchanged(name))
        try fm.removeItem(at: file)
        try fm.createSymbolicLink(at: file, withDestinationURL: folder.appendingPathComponent("new.txt"))
        #expect(!unchanged(name))
    }

    @Test func unmountEventsDoNotQueueDirectoryDeletion() {
        var batch = FileIndexChanges()
        batch.record("/Volumes/ExternalDisk", flags: UInt32(kFSEventStreamEventFlagUnmount))
        batch.record("/Volumes/ExternalDisk", flags: UInt32(kFSEventStreamEventFlagUnmount | kFSEventStreamEventFlagMustScanSubDirs))
        #expect(batch.isEmpty)
    }
}
