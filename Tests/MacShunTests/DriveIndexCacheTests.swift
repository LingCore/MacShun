// SPDX-License-Identifier: MIT

import CoreServices
import Foundation
import Testing
@testable import MacShun

struct DriveIndexCacheTests {
    @Test @MainActor func quitDoesNotWaitForABlockedIndexQueue() {
        let writer = DispatchQueue(label: "test.blocked-index")
        let release = DispatchSemaphore(value: 0)
        let timedOut = Locked(false)
        writer.async {
            if release.wait(timeout: .now() + 3) == .timedOut { timedOut.set(true) }
        }
        let index = FileIndex(mainRoots: [], indexQueue: writer)
        let start = ContinuousClock.now
        index.prepareForQuit()
        let elapsed = start.duration(to: .now)
        release.signal()
        writer.sync {}
        #expect(!timedOut.get())
        #expect(elapsed < .seconds(1.5))
    }

    @Test func roundTripPreservesEntriesPinyinAndMountRelocation() throws {
        let fm = FileManager.default
        let cacheDir = fm.temporaryDirectory.appendingPathComponent("DriveIndexCacheTest-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: cacheDir) }

        let cache = DriveIndexCache(directory: cacheDir)
        let identity = DriveIdentity(volumeID: "uuid:TEST-VOL-001", fseventsUUID: "FS-UUID-1", bootUUID: "BOOT-1")

        var rootEntries = FolderEntries()
        rootEntries.append(FileEntry(name: "照片备份", isDirectory: true, isPackage: false), mayDescend: true)
        rootEntries.append(FileEntry(name: "README.md", isDirectory: false, isPackage: false), mayDescend: false)
        rootEntries.compact()

        var subEntries = FolderEntries()
        subEntries.append(FileEntry(name: "旅行计划.pdf", isDirectory: false, isPackage: false), mayDescend: false)
        subEntries.compact()

        let original: [String: FolderEntries] = [
            "/Volumes/OldName": rootEntries,
            "/Volumes/OldName/照片备份": subEntries,
        ]

        let saved = cache.save(root: "/Volumes/OldName", identity: identity, eventID: 42_000, folders: original)
        #expect(saved)

        // 模拟重新挂载到不同卷名路径：相对路径存储应能无缝还原到新根路径下。
        let loaded = try #require(cache.load(root: "/Volumes/NewName", identity: identity))
        #expect(loaded.header.volumeID == identity.volumeID)
        #expect(loaded.header.eventID == 42_000)
        #expect(loaded.header.folderCount == 2)
        #expect(loaded.header.fileCount == 3)
        #expect(loaded.folders["/Volumes/NewName"] == rootEntries)
        #expect(loaded.folders["/Volumes/NewName/照片备份"] == subEntries)

        // 确认拼音检索和位图过滤在反序列化后直接可用，无需重算。
        let sub = try #require(loaded.folders["/Volumes/NewName/照片备份"])
        let terms = FileMatcher.terms(of: "lxjh")
        var matched: [String] = []
        sub.forEachMatch(terms, depth: 1) { index, _ in matched.append(sub.name(at: index)) }
        #expect(matched == ["旅行计划.pdf"])
    }

    @Test func compactItemsKeepAliasesAndOnlySaveTheRequestedRoot() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = DriveIndexCache(directory: dir)
        let id = DriveIdentity(volumeID: "example", fseventsUUID: nil, bootUUID: nil)
        let entries = FolderEntries([
            FileEntry(name: "Notes.app", isDirectory: true, isPackage: true, displayName: "备忘录"),
            FileEntry(name: "工具包-V2.TAR.GZ", isDirectory: false, isPackage: false),
            FileEntry(name: "A\u{0308}.txt", isDirectory: false, isPackage: false),
            FileEntry(name: String(repeating: "中", count: 192), isDirectory: false, isPackage: false)
        ])
        let snapshot = IndexedFolders(["/disk": entries, "/disk/sub": FolderEntries(), "/disk-2": entries])
        #expect(MemoryLayout<FolderEntries.Item>.stride == 12)
        #expect(cache.save(root: "/disk", identity: id, eventID: 2, index: snapshot))
        #expect(!cache.save(root: "/disk", identity: id, eventID: 3, index: snapshot, fileLimit: 3))
        let restored = try #require(cache.load(root: "/other", identity: id))
        #expect(restored.header.eventID == 2)
        #expect(restored.header.folderCount == 2 && restored.header.fileCount == 4)
        #expect(restored.folders["/other"] == entries)
        #expect(restored.folders["/other/sub"] != nil)
        #expect(restored.folders["/disk-2"] == nil)
    }

    @Test func adoptingLargeOrSmallSnapshotsPreservesBothScopesAndOldReaders() {
        for smallFirst in [false, true] {
            let old = FolderEntries([FileEntry(name: "old", isDirectory: false, isPackage: false)])
            let new = FolderEntries([FileEntry(name: "new", isDirectory: false, isPackage: false)])
            var original = IndexedFolders(["/shared": old, "/local": old])
            var incoming = IndexedFolders(["/shared": new, "/added": new])
            if smallFirst { incoming["/more"] = new }
            else { original["/more"] = old }
            let reader = original
            original.adopt(&incoming)
            #expect(original.fileCount == 4 && original.folderCount == 4)
            #expect(original["/local"] == old && original["/shared"] == new && original["/added"] == new)
            #expect(reader["/shared"] == old && reader["/added"] == nil)
            #expect(reader.version !== original.version)
        }
    }

    @Test func unsafeCheckpointDoesNotResetDirtyCountsOrAdvanceTheSaveTime() {
        var gate = DriveCacheSaveGate()
        gate.noteSaved(root: "/disk", now: 100)
        gate.recordDirty(root: "/disk", mutations: DriveCacheSaveGate.mutationThreshold)
        let blocked = gate.evaluateFlush(now: 110) { _ in false }
        #expect(blocked.readyRoots.isEmpty && gate.flushedSaves == 1 && gate.dirtyRootCount == 1)
        #expect(gate.evaluateFlush(now: 111).readyRoots == ["/disk"])
    }

    @Test func corruptedCacheFileIsRemovedAndReturnsNil() throws {
        let fm = FileManager.default
        let cacheDir = fm.temporaryDirectory.appendingPathComponent("DriveIndexCacheCorrupt-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: cacheDir) }
        try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let cache = DriveIndexCache(directory: cacheDir)
        let identity = DriveIdentity(volumeID: "uuid:CORRUPT-VOL", fseventsUUID: nil, bootUUID: nil)
        let fileURL = cache.cacheURL(for: identity.volumeID)
        try Data("not-a-valid-cache".utf8).write(to: fileURL)

        #expect(cache.load(root: "/Volumes/Bad", identity: identity) == nil)
        #expect(!fm.fileExists(atPath: fileURL.path))
    }

    @Test func resumableEventIDValidatesContinuity() {
        let apfs = DriveIdentity(volumeID: "uuid:A", fseventsUUID: "FS-1", bootUUID: "BOOT-2")
        let matchingHeader = DriveIndexCache.Header(
            volumeID: "uuid:A", fseventsUUID: "FS-1", bootUUID: "BOOT-1",
            eventID: 500, savedAt: 0, folderCount: 1, fileCount: 1
        )
        #expect(apfs.resumableEventID(from: matchingHeader, currentEventID: 600) == 500)
        // eventID 超出当前系统值时视为失效。
        #expect(apfs.resumableEventID(from: matchingHeader, currentEventID: 400) == nil)

        let changedFS = DriveIdentity(volumeID: "uuid:A", fseventsUUID: "FS-2", bootUUID: "BOOT-1")
        #expect(changedFS.resumableEventID(from: matchingHeader, currentEventID: 600) == nil)

        // 无 fseventsUUID（如 exFAT/NTFS）时，同一系统会话（bootUUID 相同）内仍可续接。
        let exfat = DriveIdentity(volumeID: "uuid:B", fseventsUUID: nil, bootUUID: "BOOT-1")
        let exfatHeader = DriveIndexCache.Header(
            volumeID: "uuid:B", fseventsUUID: nil, bootUUID: "BOOT-1",
            eventID: 120, savedAt: 0, folderCount: 1, fileCount: 1
        )
        #expect(exfat.resumableEventID(from: exfatHeader, currentEventID: 200) == 120)
        let rebooted = DriveIdentity(volumeID: "uuid:B", fseventsUUID: nil, bootUUID: "BOOT-2")
        #expect(rebooted.resumableEventID(from: exfatHeader, currentEventID: 200) == nil)

        // 新挂载 APFS 卷在缓存写入时尚未初始化 fseventsUUID，同次系统会话内稍后生成了 UUID 时仍可续接；跨重启则失效。
        let initializedSameBoot = DriveIdentity(volumeID: "uuid:B", fseventsUUID: "FS-NEW", bootUUID: "BOOT-1")
        #expect(initializedSameBoot.resumableEventID(from: exfatHeader, currentEventID: 200) == 120)
        let initializedNextBoot = DriveIdentity(volumeID: "uuid:B", fseventsUUID: "FS-NEW", bootUUID: "BOOT-2")
        #expect(initializedNextBoot.resumableEventID(from: exfatHeader, currentEventID: 200) == nil)
        let differentVolume = DriveIdentity(volumeID: "uuid:OTHER", fseventsUUID: "FS-1", bootUUID: "BOOT-1")
        #expect(differentVolume.resumableEventID(from: matchingHeader, currentEventID: 600) == nil)
    }

    @Test func historyDoneFlagIsIgnoredByFileIndexChanges() {
        var changes = FileIndexChanges()
        changes.record("/Volumes/BigDrive", flags: UInt32(kFSEventStreamEventFlagHistoryDone))
        #expect(changes.isEmpty)
    }

    @Test @MainActor func restartReusesDriveCacheAndExplicitRebuildForcesRescan() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("DriveCacheE2E-\(UUID().uuidString)")
        let driveRoot = base.appendingPathComponent("FakeDrive")
        let cacheDir = base.appendingPathComponent("Cache")
        try fm.createDirectory(at: driveRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let initialFile = driveRoot.appendingPathComponent("archive_2026.mkv")
        try Data().write(to: initialFile)

        let identity = DriveIdentity(volumeID: "uuid:FAKE-22TB", fseventsUUID: nil, bootUUID: nil)
        let cache = DriveIndexCache(directory: cacheDir)

        func waitForDriveReady(_ index: FileIndex) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while (index.isIndexing || index.isScanningDrives) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(!index.isIndexing && !index.isScanningDrives)
        }

        func waitForCacheFile() async throws {
            let url = cache.cacheURL(for: identity.volumeID)
            let deadline = ContinuousClock.now + .seconds(10)
            while !fm.fileExists(atPath: url.path) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(fm.fileExists(atPath: url.path))
        }

        func searchPaths(_ index: FileIndex, _ query: String) async -> Set<String> {
            await withCheckedContinuation { continuation in
                index.search(query) { continuation.resume(returning: Set($0.map(\.path))) }
            }
        }

        // 1. 首次启动：全盘扫描并自动保存磁盘缓存。
        let first = FileIndex(
            mainRoots: [],
            externalRoots: { [driveRoot.path] },
            driveCache: cache,
            driveIdentity: { $0 == driveRoot.path ? identity : nil }
        )
        first.start()
        try await waitForDriveReady(first)
        try await waitForCacheFile()
        #expect(await searchPaths(first, "archive_2026") == [initialFile.path])
        first.stop()

        // 2. 退出后在磁盘上新增一个文件，再模拟重新打开 Mac顺：
        //    应直接从缓存恢复（不重扫磁盘，因此仅包含缓存里的旧文件，不触发耗时的全盘遍历）。
        let addedOffline = driveRoot.appendingPathComponent("offline_added.mkv")
        try Data().write(to: addedOffline)

        let second = FileIndex(
            mainRoots: [],
            externalRoots: { [driveRoot.path] },
            driveCache: cache,
            driveIdentity: { $0 == driveRoot.path ? identity : nil }
        )
        second.start()
        defer { second.stop() }
        try await waitForDriveReady(second)
        #expect(await searchPaths(second, "archive_2026") == [initialFile.path])
        #expect(await searchPaths(second, "offline_added").isEmpty)

        // 3. 点击“重新建立索引”（ignoreDriveCache: true）：强制全盘重扫，拾取新文件。
        second.rebuild(ignoreDriveCache: true)
        try await waitForDriveReady(second)
        #expect(await searchPaths(second, "offline_added") == [addedOffline.path])
    }

    private nonisolated static func runHdiutil(_ args: [String], ignoreFailure: Bool = false) async throws {
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                process.arguments = args
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    process.waitUntilExit()
                    continuation.resume(returning: process.terminationStatus)
                } catch {
                    if ignoreFailure { continuation.resume(returning: -1) }
                    else { continuation.resume(throwing: error) }
                }
            }
        }
        if !ignoreFailure {
            try #require(status == 0)
        }
    }

    @Test @MainActor func realMountedVolumeReusesCacheAndCatchesUpViaFSEvents() async throws {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("RealVolVerify-\(UUID().uuidString)")
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        let imagePath = workDir.appendingPathComponent("test.sparseimage").path
        let volName = "MSVerify\(UUID().uuidString.prefix(8))"
        let mountPath = "/Volumes/\(volName)"
        let cacheDir = workDir.appendingPathComponent("Cache")

        var attached = false
        func cleanup() async {
            if attached {
                _ = try? await Self.runHdiutil(["detach", "-force", mountPath], ignoreFailure: true)
            }
            try? fm.removeItem(at: workDir)
        }

        do {
            try await Self.runHdiutil(["create", "-size", "20m", "-fs", "APFS", "-volname", volName, "-type", "SPARSE", imagePath])
            try await Self.runHdiutil(["attach", imagePath])
            attached = true

            let identity = try #require(DriveIdentity.current(for: mountPath))
            #expect(identity.volumeID.hasPrefix("uuid:"))
            #expect(identity.bootUUID != nil)

            let keptFile = mountPath + "/kept_photo.jpg"
            let deletedFile = mountPath + "/to_delete.txt"
            try Data("a".utf8).write(to: URL(fileURLWithPath: keptFile))
            try Data("b".utf8).write(to: URL(fileURLWithPath: deletedFile))

            let cache = DriveIndexCache(directory: cacheDir)

            func waitForReady(_ index: FileIndex) async throws {
                let deadline = ContinuousClock.now + .seconds(15)
                while (index.isIndexing || index.isScanningDrives) && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                try #require(!index.isIndexing && !index.isScanningDrives)
            }

            func searchPaths(_ index: FileIndex, _ query: String) async -> Set<String> {
                await withCheckedContinuation { continuation in
                    index.search(query) { continuation.resume(returning: Set($0.map(\.path))) }
                }
            }

            // 1. 首次启动：扫描真实挂载卷并落盘缓存。
            let first = FileIndex(mainRoots: [], externalRoots: { [mountPath] }, driveCache: cache)
            first.start()
            do {
                defer { first.stop() }
                try await waitForReady(first)
                let cacheURL = cache.cacheURL(for: identity.volumeID)
                let cacheDeadline = ContinuousClock.now + .seconds(10)
                while !fm.fileExists(atPath: cacheURL.path) && ContinuousClock.now < cacheDeadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                try #require(fm.fileExists(atPath: cacheURL.path))
                #expect(await searchPaths(first, "kept_photo") == [keptFile])
                #expect(await searchPaths(first, "to_delete") == [deletedFile])
            }

            // 2. 模拟退出期间在真实卷上新增和删除文件。
            let currentIdentity = try #require(DriveIdentity.current(for: mountPath))
            let savedSnapshot = try #require(cache.load(root: mountPath, identity: currentIdentity))
            #expect(savedSnapshot.header.eventID > 0)
            #expect(currentIdentity.resumableEventID(from: savedSnapshot.header, currentEventID: FSEventsGetCurrentEventId()) != nil)

            let createdFile = mountPath + "/created_while_quit.txt"
            try Data("new".utf8).write(to: URL(fileURLWithPath: createdFile))
            try fm.removeItem(atPath: deletedFile)
            try await Task.sleep(for: .milliseconds(300))

            // 3. 重新启动：从缓存恢复，并通过真实 FSEvents 历史重放自动同步期间的增删。
            let local = workDir.appendingPathComponent("Local").resolvingSymlinksInPath()
            try fm.createDirectory(at: local, withIntermediateDirectories: true)
            let driveQueue = DispatchQueue(label: "test.drive-rescan")
            let second = FileIndex(mainRoots: [local.path], externalRoots: { [mountPath] }, driveQueue: driveQueue, driveCache: cache)
            second.start()
            defer { second.stop() }
            try await waitForReady(second)

            let catchupDeadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < catchupDeadline {
                let added = await searchPaths(second, "created_while_quit")
                let removed = await searchPaths(second, "to_delete")
                if added == [createdFile] && removed.isEmpty { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(await searchPaths(second, "kept_photo") == [keptFile])
            #expect(await searchPaths(second, "created_while_quit") == [createdFile])
            #expect(await searchPaths(second, "to_delete").isEmpty)

            // 4. 模拟外接盘核对被慢盘阻塞。本地更新必须能发布，扫描中的外接盘变化也不能丢。
            let sub = URL(fileURLWithPath: mountPath).appendingPathComponent("Sub")
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            let subIdentity = try #require(DriveIdentity.current(for: sub.path))
            #expect(subIdentity.volumeID != currentIdentity.volumeID)
            let added = sub.appendingPathComponent("arrived_during_recheck.txt")
            let fresh = local.appendingPathComponent("local_while_busy.txt")
            do {
                driveQueue.suspend()
                defer { driveQueue.resume() }
                second.refresh(folder: mountPath, recursive: true)
                let startDeadline = ContinuousClock.now + .seconds(3)
                while !second.isScanningDrives && ContinuousClock.now < startDeadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(second.isScanningDrives)
                try Data().write(to: added)
                try Data().write(to: fresh)
                second.refresh(folder: sub.path)
                second.refresh(folder: local.path)
                let localDeadline = ContinuousClock.now + .seconds(3)
                while ContinuousClock.now < localDeadline {
                    if await searchPaths(second, "local_while_busy") == [fresh.path] { break }
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(await searchPaths(second, "local_while_busy") == [fresh.path])
                #expect(second.isScanningDrives)
            }
            try await waitForReady(second)
            #expect(await searchPaths(second, "arrived_during_recheck") == [added.path])

            // 5. 断点失效、此后再无写入的子目录也能补齐，保存时不能继续沿用失效断点。
            let quiet = FileIndex(mainRoots: [], externalRoots: { [sub.path] }, driveCache: cache)
            try #require(cache.save(root: sub.path, identity: subIdentity, eventID: 0, folders: [sub.path: FolderEntries()]))
            quiet.start()
            defer { quiet.stop() }
            try await waitForReady(quiet)
            #expect(await searchPaths(quiet, "arrived_during_recheck") == [added.path])
            quiet.prepareForQuit()
            let repaired = try #require(cache.load(root: sub.path, identity: subIdentity))
            #expect(repaired.header.eventID > 0)
            #expect(repaired.folders[sub.path]?.index(ofName: added.lastPathComponent) != nil)

            // 6. APFS 目录通知要覆盖不改变目录时间的原地写入，以及跨目录移动和删除。
            let volume = try #require(SearchVolume.mounted().first { $0.path == mountPath })
            #expect(volume.isLocal && volume.isAPFS)
            let content = ContentIndex(directory: workDir.appendingPathComponent("Content"))
            content.start()
            quiet.setContentIndex(content)
            defer { quiet.setContentIndex(nil); content.stop(deleteData: true); content.waitUntilIdle() }
            func waitForText(_ term: String, in expected: URL?) async throws {
                let deadline = ContinuousClock.now + .seconds(8)
                let paths = expected.map { [$0.path] } ?? []
                while ContinuousClock.now < deadline {
                    if content.documentCountNow == paths.count && content.searchNow(term).map(\.path) == paths { return }
                    try await Task.sleep(for: .milliseconds(40))
                }
                #expect(content.documentCountNow == paths.count)
                #expect(content.searchNow(term).map(\.path) == paths)
            }
            let note = sub.appendingPathComponent("event-note.txt")
            try Data("initialmarker".utf8).write(to: note)
            try await waitForText("initialmarker", in: note)
            try Data("secondmarker in place".utf8).write(to: note)
            try await waitForText("secondmarker", in: note)
            try Data("finalmarker atomic".utf8).write(to: note, options: .atomic)
            try await waitForText("finalmarker", in: note)
            let nested = sub.appendingPathComponent("nested")
            try fm.createDirectory(at: nested, withIntermediateDirectories: true)
            let moved = nested.appendingPathComponent("moved-note.txt")
            try fm.moveItem(at: note, to: moved)
            try await waitForText("finalmarker", in: moved)
            #expect(await searchPaths(quiet, "moved-note") == [moved.path])
            #expect(await searchPaths(quiet, "event-note").isEmpty)
            try fm.removeItem(at: moved)
            try await waitForText("finalmarker", in: nil)
            #expect(await searchPaths(quiet, "moved-note").isEmpty)
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }
}
