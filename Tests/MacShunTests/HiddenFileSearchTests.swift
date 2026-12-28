// SPDX-License-Identifier: MIT

import AppKit
import Combine
import Foundation
import Testing
@testable import MacShun

@Suite("点号文件搜索")
struct HiddenFileSearchTests {
    private func makeRoot() throws -> URL {
        // FSEvents 使用物理路径；系统临时目录常写作 /var，实际位于 /private/var。
        let base = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(base) }
        let root = URL(fileURLWithPath: String(cString: base)).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func bothScannersKeepDotNamesAndRespectTraversalBoundaries() throws {
        let fm = FileManager.default
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        for name in [".codex", ".git", ".Trashes", "HiddenByFinder", "Example.app"] {
            try fm.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        var flagged = root.appendingPathComponent("HiddenByFinder")
        var attributes = URLResourceValues()
        attributes.isHidden = true
        try flagged.setResourceValues(attributes)
        for name in [".gitignore", ".DS_Store", "._report", ".localized"] {
            try Data().write(to: root.appendingPathComponent(name))
        }
        try fm.createSymbolicLink(at: root.appendingPathComponent(".link"), withDestinationURL: root)

        for read in [FileSearchDirectory.read, FileSearchDirectory.readDrive] {
            let listing = try #require(read(root.path))
            let entries = listing.entries
            #expect(Set(entries.indices.map { entries.name(at: $0) }) == [".codex", ".git", ".gitignore", "Example.app", ".link"])
            #expect(listing.subfolders == [root.appendingPathComponent(".codex").path])
            #expect(entries.containsFolder(named: ".codex"))
            #expect(!entries.containsFolder(named: ".git"))
            #expect(!entries.containsFolder(named: ".link"))
        }
    }

    @Test func coldScanKeepsTheFirstLevelAndMatchesTheSerialTraversal() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let explicit = root.appendingPathComponent("child-8")
        for i in 0..<39 {
            let branch = root.appendingPathComponent("child-\(i)")
            let child = branch.appendingPathComponent(i.isMultiple(of: 3) ? ".hidden" : "nested")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            try Data().write(to: child.appendingPathComponent("sample-\(i).txt"))
        }
        let roots = [root.path, explicit.path, root.path]
        func scan(parallel: Bool) -> [String: FolderEntries] {
            var denied = [String](), result = [String: FolderEntries]()
            FileIndex.scanLocalRoots(roots, denied: &denied, isCancelled: { false }, canReadInParallel: { parallel }) { batch in
                if result.isEmpty { #expect(batch[root.path] != nil && batch.count <= 2) }
                #expect(Set(result.keys).isDisjoint(with: batch.keys))
                result.merge(batch) { original, _ in original }
            }
            #expect(denied.isEmpty)
            #expect(result.count == 79)
            return result
        }
        #expect(scan(parallel: true) == scan(parallel: false))

        let stop = Locked(false)
        let checks = Locked(0)
        var denied = [String](), sent = [String]()
        FileIndex.scanLocalRoots([root.path], denied: &denied, isCancelled: {
            stop.get() && checks.update { $0 += 1; return $0 > 6 }
        }, canReadInParallel: { true }) { batch in
            sent.append(contentsOf: batch.keys)
            stop.set(true)
        }
        #expect(sent == [root.path])
        #expect(denied.isEmpty)
        #expect(checks.get() > 6)
    }

    @Test func cancelledDirectoryWalksDiscardIncompleteListingsAndBatches() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("child"), withIntermediateDirectories: true)

        // 允许取出第一个目录，在读取目录项时取消。
        let checks = Locked(0)
        func cancelled() -> Bool { checks.update { $0 += 1; return $0 > 1 } }
        var listings: [String: FolderEntries] = [:], denied: [String] = []
        FileIndex.scanTree(root.path, into: &listings, denied: &denied, isCancelled: cancelled)
        #expect(listings.isEmpty && denied.isEmpty)
        checks.set(0)
        let published = Locked(false)
        FileIndex.scanTreesInParallel([root.path], threads: 1, isCancelled: cancelled) { _ in published.set(true) }
        #expect(!published.get())
    }

    @MainActor
    private func waitFor(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition(), sourceLocation: sourceLocation)
    }

    @Test @MainActor func liveChangesReplaceAnEmptyQueryWithoutReopeningThePanel() async throws {
        let fm = FileManager.default
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let inbox = root.appendingPathComponent("Work/Inbox")
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        let index = FileIndex(mainRoots: [root.path], externalRoots: { [] }, recentFolders: [], driveCache: nil)
        let model = FileSearchModel(index: index, contentIndex: ContentIndex(directory: root.appendingPathComponent("unused")))
        index.start()
        defer { model.isShown = false; index.stop() }
        try await waitFor { !index.isIndexing && index.fileCount == 2 }
        model.isShown = true
        model.query = "draft"
        try await waitFor { !model.isLoadingResults && model.rows.isEmpty }
        let file = inbox.appendingPathComponent("draft-1.txt")
        try Data("one".utf8).write(to: file, options: .atomic)
        try await waitFor { model.results.map(\.path) == [file.path] }

        // 行已消失时不会保证收到移出事件。原悬停位置不能永久挡住下一次更新。
        model.hoveredPath = inbox.path
        let renamed = inbox.appendingPathComponent("draft-2.txt")
        try fm.moveItem(at: file, to: renamed)
        try await waitFor { model.results.map(\.path) == [renamed.path] }
        try fm.removeItem(at: renamed)
        try await waitFor { model.rows.isEmpty && !model.isLoadingResults }
        let child = inbox.appendingPathComponent("Archive")
        try fm.createDirectory(at: child, withIntermediateDirectories: false)
        let nested = child.appendingPathComponent("draft-3.txt")
        try Data("three".utf8).write(to: nested)
        try await waitFor { model.results.map(\.path) == [nested.path] }
    }

    @Test @MainActor func pendingInputKeepsTheVisibleRowsHighlightUntilResultsArrive() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("report.txt")
        try Data().write(to: file)
        let index = FileIndex(mainRoots: [root.path], externalRoots: { [] }, recentFolders: [], driveCache: nil)
        let model = FileSearchModel(index: index, contentIndex: ContentIndex(directory: root.appendingPathComponent("unused")))
        index.start()
        defer { model.isShown = false; index.stop() }
        try await waitFor { !index.isIndexing && index.fileCount == 1 }
        model.isShown = true
        model.query = "rep"
        try await waitFor { model.results.first?.path == file.path && !model.isLoadingResults }
        let row = try #require(model.results.first)
        func highlights() -> [String] { model.nameHighlightRanges(for: row).map { String(row.name[$0]) } }
        #expect(highlights() == ["rep"])
        model.query = "repo"
        model.query = "report"
        #expect(model.waitingForNames && highlights() == ["rep"])
        try await waitFor { !model.isLoadingResults }
        #expect(highlights() == ["report"])
    }

    @Test @MainActor func shorteningCombinedQueryDoesNotFlashEmptyOrOpenTheOldDocument() async throws {
        _ = NSApplication.shared  // 点击路径读取当前修饰键，单独运行本套件时也要先初始化 AppKit。
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("old.txt")
        let destination = root.appendingPathComponent("zebra.txt")
        try Data("invoice".utf8).write(to: source)
        try Data("other".utf8).write(to: destination)
        let index = FileIndex(mainRoots: [root.path], externalRoots: { [] }, recentFolders: [], driveCache: nil)
        let content = ContentIndex(directory: root.appendingPathComponent("db"))
        content.start()
        content.sync(files: [source.path], scopes: [])
        await content.waitUntilIdleOffMain()
        let model = FileSearchModel(index: index, contentIndex: content)
        index.start()
        defer { model.isShown = false; index.stop(); content.stop(deleteData: true) }
        try await waitFor { !index.isIndexing }
        model.searchesContent = true
        model.isShown = true
        model.scope = .all
        model.query = "invoice"
        try await waitFor { !model.isLoadingResults && model.results.first?.snippet != nil }
        var opened: [String] = []
        model.onAction = { result, _ in opened.append(result.path) }
        let previous = try #require(model.results.first)
        model.query = "z"
        #expect(model.waitingForNames && model.results.first?.path == source.path)
        #expect(model.showingPreviousResults)
        model.beginRenameSelected()
        #expect(!model.isRenaming)
        #expect(model.contextMenu(for: previous) == nil)
        #expect(model.numberedResult(.init(position: 0, path: source.path)) == nil)
        #expect(model.dragItem(for: previous).registeredTypeIdentifiers.isEmpty)
        model.tapped(.copy, on: previous)
        model.openSelected(clicked: previous)
        model.openSelected(reveal: false)
        #expect(opened.isEmpty)
        try await waitFor { !model.isLoadingResults && model.results.first?.path == destination.path }
        #expect(!model.showingPreviousResults)
        #expect(opened == [destination.path])
    }

    @Test @MainActor func returningToAnEmptyQueryCannotOpenAnInterveningKeyword() async throws {
        let suite = "MacShunTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var pins = PinnedSearchFolders(defaults: defaults)
        pins.pin(.init(path: "/Example/Notes", name: "Notes", keyword: "brief"))
        let index = FileIndex(mainRoots: [], externalRoots: { [] }, recentFolders: [], driveCache: nil)
        let content = ContentIndex(directory: FileManager.default.temporaryDirectory.appendingPathComponent(suite))
        let model = FileSearchModel(index: index, contentIndex: content, pinDefaults: defaults)
        model.isShown = true
        defer { model.isShown = false }
        model.query = "missing"
        try await waitFor { !model.isLoadingResults && model.rows.isEmpty }
        var opened: [String] = []
        model.onAction = { result, _ in opened.append(result.path) }
        model.query = "brief"
        try #require(model.selectedResult?.path == "/Example/Notes")
        model.query = "missing"
        #expect(model.showingPreviousResults)
        model.openSelected(reveal: false)
        try await waitFor { !model.isLoadingResults && model.rows.isEmpty }
        #expect(opened.isEmpty)
        model.query = "brief"
        model.query = "missing"
        #expect(model.waitingForNames)
        model.isShown = false
        #expect(model.rows.isEmpty)
    }

    @Test @MainActor func slowNameSearchStillReleasesTheNewContentAndUsesTheFinalReturnTarget() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let note = files.appendingPathComponent("note.txt")
        let report = files.appendingPathComponent("report.txt")
        try Data("report".utf8).write(to: note)
        try Data().write(to: report)
        let content = ContentIndex(directory: root.appendingPathComponent("db"))
        content.start()
        content.sync(files: [note.path], scopes: [])
        await content.waitUntilIdleOffMain()

        // 只挡住搜索队列核对访达目录的步骤，正文仍可独立返回。
        let hold = Locked(false)
        let resume = DispatchSemaphore(value: 0)
        let index = FileIndex(mainRoots: [files.path], mountedVolumes: {
            if !Thread.isMainThread && hold.get() { _ = resume.wait(timeout: .now() + 5) }
            return []
        }, externalRoots: { [] }, recentFolders: [], driveCache: nil)
        let model = FileSearchModel(index: index, contentIndex: content)
        index.start()
        defer {
            hold.set(false)
            resume.signal()
            model.isShown = false
            index.stop()
            content.stop(deleteData: true)
        }
        try await waitFor { !index.isIndexing }
        model.isShown = true
        model.searchesContent = true
        model.scope = .all
        model.finderFolder = .init(path: files.path, title: "files")
        model.query = "rep"
        try await waitFor { !model.isLoadingResults && model.results.count == 2 }
        try await Task.sleep(for: .milliseconds(100))
        hold.set(true)
        model.query = "repo"
        var opened: [String] = []
        model.onAction = { file, _ in opened.append(file.path) }
        model.openSelected(reveal: false)
        try await waitFor { !model.showingPreviousResults && model.results.first?.path == note.path }
        #expect(model.waitingForNames && opened.isEmpty)
        hold.set(false)
        resume.signal()
        try await waitFor { !model.isLoadingResults && model.results.first?.path == report.path }
        #expect(opened == [report.path])
    }

    @Test @MainActor func typingUsesPublishedNamesWhileIndexUpdatesAreBlocked() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("年度文档.txt")
        try Data().write(to: file)
        let writer = DispatchQueue(label: "FileSearchTests.index")
        let index = FileIndex(mainRoots: [root.path], indexQueue: writer)
        index.includeExternalDrives = false
        index.start()
        defer { index.stop() }
        try await waitFor { !index.isIndexing && index.fileCount == 1 }

        writer.suspend()
        defer { writer.resume() }
        let model = FileSearchModel(index: index, contentIndex: ContentIndex(directory: root.appendingPathComponent("unused")))
        model.isShown = true
        model.query = "年度"
        model.query = "ndwd"
        try await waitFor { !model.isLoadingResults && model.results.first?.path == file.path }
        model.query = "没有匹配文件"
        try await waitFor { !model.isLoadingResults && model.results.isEmpty }

        index.stop()
        model.query = "年度"
        try await waitFor { !model.isLoadingResults && model.results.isEmpty }
    }

    @Test @MainActor func firstQueryUpdatesAsLocalFoldersAreDiscovered() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("项目")
        let archived = project.appendingPathComponent("交付/春季归档校样")
        let hidden = root.appendingPathComponent(".往期/冬季归档校样")
        for url in [archived, hidden] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        // 显式收录的子目录也是个人目录的后代，扫描与计数都只应发生一次。
        let index = FileIndex(mainRoots: [root.path, project.path], recentFolders: [])
        index.includeExternalDrives = false
        let model = FileSearchModel(index: index, contentIndex: ContentIndex(directory: root.appendingPathComponent("unused")))
        model.isShown = true
        model.query = "归档校样"
        var counts: [Int] = []
        let updates = index.$fileCount.sink { counts.append($0) }
        defer { updates.cancel(); index.stop() }
        index.start()
        try await waitFor { !index.isIndexing && Set(model.results.map(\.path)) == [archived.path, hidden.path] }
        #expect(counts.contains(3))
        #expect(index.fileCount == 5)
    }

    @Test func previewKeepsNewerListingsAndRespectsTraversalBoundaries() throws {
        let fm = FileManager.default
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let original = try #require(FileSearchDirectory.read(root.path))
        let preview = LocalScanPreview(roots: [root.path], folders: IndexedFolders([root.path: original.entries]))
        let work = root.appendingPathComponent("work")
        let hidden = work.appendingPathComponent(".notes")
        let blocked = [".git", "Package.app", "alias"].map { work.appendingPathComponent($0) }
        for path in [hidden, blocked[0], blocked[1]] {
            try fm.createDirectory(at: path, withIntermediateDirectories: true)
            try Data().write(to: path.appendingPathComponent("note.txt"))
        }
        try fm.createSymbolicLink(at: blocked[2], withDestinationURL: hidden)
        // 子层通知先到、上层通知后到，之后还有迟到的初扫批次。
        preview.enqueue(work.path)
        preview.enqueue(root.path)
        for path in blocked { preview.enqueue(path.path) }
        while let request = preview.next() {
            _ = preview.accept(request, listing: request.read { false })
        }
        preview.merge([root.path: original.entries])
        #expect(preview.folders[root.path]?.containsFolder(named: "work") == true)
        #expect(preview.folders[hidden.path]?.index(ofName: "note.txt") != nil)
        for path in blocked { #expect(preview.folders[path.path] == nil) }
        #expect(!FileIndex.indexesContents(in: hidden.path))
    }

    @Test func coalescedChangesCoverUnseenDescendantsAndIgnoreLateDeletedBatches() throws {
        let fm = FileManager.default
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let preview = LocalScanPreview(roots: [root.path], folders: IndexedFolders())
        func drain() {
            while let request = preview.next() {
                _ = preview.accept(request, listing: request.read { false })
            }
        }
        let parent = root.appendingPathComponent("project")
        let child = parent.appendingPathComponent(".config")
        try fm.createDirectory(at: child, withIntermediateDirectories: true)
        let stale = try #require(FileSearchDirectory.read(child.path))
        preview.enqueue(root.path)
        drain()
        #expect(preview.folders[child.path] != nil)
        try Data().write(to: child.appendingPathComponent("new.txt"))
        preview.enqueue(root.path, recursive: true)
        preview.enqueue(root.path)
        drain()
        #expect(preview.folders[child.path]?.index(ofName: "new.txt") != nil)
        let oldRoot = try #require(FileSearchDirectory.read(root.path))
        let late = LocalScanPreview(roots: [root.path], folders: IndexedFolders([root.path: oldRoot.entries]))
        try fm.removeItem(at: parent)
        late.enqueue(root.path)
        let request = try #require(late.next())
        _ = late.accept(request, listing: request.read { false })
        late.merge([child.path: stale.entries])
        #expect(late.folders[child.path] == nil)
        for changed in [root, parent] {
            let cold = LocalScanPreview(roots: [root.path], folders: IndexedFolders())
            cold.enqueue(changed.path)
            let read = try #require(cold.next())
            _ = cold.accept(read, listing: read.read { false })
            cold.merge([child.path: stale.entries])
            #expect(cold.folders[child.path] == nil)
        }
    }

    @Test @MainActor func coldStartCanFindChangesBeforeAnyScanBatchAndAfterReopening() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let scanner = DispatchQueue(label: "FileSearchTests.coldStart")
        scanner.suspend()
        defer { scanner.resume() }
        let index = FileIndex(mainRoots: [root.path], recentFolders: [], scanQueue: scanner)
        index.includeExternalDrives = false
        index.start()
        defer { index.stop() }
        let model = FileSearchModel(index: index, contentIndex: ContentIndex(directory: root.appendingPathComponent("unused")))
        let parent = root.appendingPathComponent("new/ordinary")
        let item = parent.appendingPathComponent(".profile-data")
        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true)
        index.refresh(folder: parent.path)
        model.isShown = true
        defer { model.isShown = false }
        model.query = item.lastPathComponent
        try await waitFor { model.results.first?.path == item.path }
        #expect(index.isIndexing)
        model.isShown = false
        try FileManager.default.removeItem(at: item)
        index.refresh(folder: parent.path)
        model.isShown = true
        try await waitFor { model.results.isEmpty && !model.isLoadingResults }
        #expect(index.isIndexing)
    }

    @Test @MainActor func changedBranchesRemainSearchableWhileTheScanIsBlocked() async throws {
        let fm = FileManager.default
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let watched = root.appendingPathComponent("workspace/archive")
        try fm.createDirectory(at: watched, withIntermediateDirectories: true)
        let scanner = DispatchQueue(label: "FileSearchTests.blockedScan")
        let index = FileIndex(mainRoots: [root.path], recentFolders: [], scanQueue: scanner)
        index.includeExternalDrives = false
        index.start()
        defer { index.stop() }
        try await waitFor { !index.isIndexing }
        let model = FileSearchModel(index: index, contentIndex: ContentIndex(directory: root.appendingPathComponent("unused")))
        model.isShown = true
        defer { model.isShown = false }
        scanner.suspend()
        var blocked = true
        defer { if blocked { scanner.resume() } }
        index.rebuild()
        model.query = ".new-folder"
        try await waitFor { !model.isLoadingResults && model.results.isEmpty }
        // 只报告上层目录，模拟合并后的文件事件。整个分支都在扫描经过父目录后才出现。
        let project = watched.appendingPathComponent("project")
        let hidden = project.appendingPathComponent(".new-folder")
        let file = hidden.appendingPathComponent("draft.txt")
        try fm.createDirectory(at: hidden, withIntermediateDirectories: true)
        try Data().write(to: file)
        index.refresh(folder: watched.path)
        try await waitFor { model.results.first?.path == hidden.path }
        #expect(index.isIndexing && model.results.first?.isDirectory == true)
        model.query = "draft.txt"
        try await waitFor { model.results.first?.path == file.path }
        let moved = watched.appendingPathComponent("renamed")
        try fm.moveItem(at: project, to: moved)
        index.refresh(folder: watched.path)
        let current = moved.appendingPathComponent(".new-folder/draft.txt")
        try await waitFor { model.results.map(\.path) == [current.path] }
        try fm.removeItem(at: moved)
        index.refresh(folder: watched.path)
        try await waitFor { model.results.isEmpty }
        scanner.resume()
        blocked = false
        try await waitFor { !index.isIndexing }
        #expect(index.fileCount == 2)
    }

    @Test @MainActor func newlyCreatedAndRenamedDesktopItemsAppearBeforeTheIndexQueueRuns() async throws {
        let fm = FileManager.default
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let desktop = root.appendingPathComponent("Desktop")
        let archive = root.appendingPathComponent("Archive")
        let name = "新建示例资料"
        let existing = archive.appendingPathComponent(name)
        for path in [desktop, existing] { try fm.createDirectory(at: path, withIntermediateDirectories: true) }

        let writer = DispatchQueue(label: "FileSearchTests.freshDesktop")
        let index = FileIndex(mainRoots: [root.path], recentFolders: [desktop.path], indexQueue: writer)
        index.includeExternalDrives = false
        index.start()
        defer { index.stop() }
        try await waitFor { !index.isIndexing && index.fileCount == 3 }

        func results(_ query: String) async -> [FileSearchResult] {
            await withCheckedContinuation { continuation in
                index.search(query) { continuation.resume(returning: $0) }
            }
        }

        let content = ContentIndex(directory: root.appendingPathComponent("unused"))
        let model = FileSearchModel(index: index, contentIndex: content)
        model.isShown = true
        // 模拟刚建完就搜，索引还没收到或处理文件事件。别处已经有同名文件夹。
        do {
            writer.suspend()
            defer { writer.resume() }
            let fresh = desktop.appendingPathComponent(name)
            try fm.createDirectory(at: fresh, withIntermediateDirectories: false)
            let first = await results(name)
            #expect(Set(first.map(\.path)) == [existing.path, fresh.path])
            #expect(first.filter { !$0.isDirectory }.isEmpty)
            #expect(index.fileCount == 3)

            let renamed = desktop.appendingPathComponent("改名后的独立目录")
            try fm.moveItem(at: fresh, to: renamed)
            #expect(await results(name).map(\.path) == [existing.path])
            #expect(await results(renamed.lastPathComponent).map(\.path) == [renamed.path])
            model.query = renamed.lastPathComponent
            try await waitFor { model.results.first?.path == renamed.path }
            try fm.removeItem(at: renamed)
            #expect(await results(renamed.lastPathComponent).isEmpty)
        }

        // 创建和删除都发生在事件合并窗口内，索引数量没变，面板也应清除已消失的结果。
        try await waitFor { model.results.isEmpty }
        #expect(index.fileCount == 3)

        // 搜索词已输入时，系统通知也应使空结果自动更新。
        let arrivesLater = desktop.appendingPathComponent("查询期间新建", isDirectory: true)
        model.query = arrivesLater.lastPathComponent
        try await waitFor { !model.isLoadingResults && model.results.isEmpty }
        try fm.createDirectory(at: arrivesLater, withIntermediateDirectories: false)
        try await waitFor { model.results.first?.path == arrivesLater.path }
    }

    @Test @MainActor func finderFolderSuppliesFreshChildrenAlongsideGlobalMatches() async throws {
        let fm = FileManager.default
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let project = root.appendingPathComponent("项目/制作/交付")
        let archive = root.appendingPathComponent("归档")
        let name = "校样资料"
        let newName = "签收记录"
        let oldCopy = archive.appendingPathComponent(name)
        let newCopy = archive.appendingPathComponent(newName)
        let previouslyIndexed = project.appendingPathComponent("装订原稿")
        let left = project.appendingPathComponent("样品")
        let right = archive.appendingPathComponent("样品")
        for folder in [previouslyIndexed, oldCopy, newCopy, left, right] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let writer = DispatchQueue(label: "FileSearchTests.finderFolder")
        let index = FileIndex(mainRoots: [root.path], recentFolders: [], indexQueue: writer)
        index.includeExternalDrives = false
        index.start()
        defer { index.stop() }
        try await waitFor { !index.isIndexing && index.fileCount == 9 }

        func paths(_ query: String, finder: URL? = nil, title: String? = nil) async -> [String] {
            await withCheckedContinuation { continuation in
                index.searchPage(.init(query), preferredFolder: finder?.path, finderTitle: title) {
                    continuation.resume(returning: $0.results.map(\.path))
                }
            }
        }
        writer.suspend()
        defer { writer.resume() }
        let fresh = project.appendingPathComponent(name)
        try fm.createDirectory(at: fresh, withIntermediateDirectories: false)
        #expect(await paths(name, finder: project) == [fresh.path, oldCopy.path])
        #expect(await paths(name, title: project.lastPathComponent) == [fresh.path, oldCopy.path])

        let renamed = project.appendingPathComponent(newName)
        try fm.moveItem(at: fresh, to: renamed)
        #expect(await paths(newName, finder: project) == [renamed.path, newCopy.path])
        #expect(await paths(name, finder: project) == [oldCopy.path])

        let final = project.appendingPathComponent("最终印样")
        try fm.moveItem(at: previouslyIndexed, to: final)
        #expect(await paths(previouslyIndexed.lastPathComponent, finder: project).isEmpty)
        #expect(await paths(final.lastPathComponent, finder: project) == [final.path])

        // 切到另一个访达窗口，直接读取的位置也随之切换。
        let other = archive.appendingPathComponent("窗口切换后新增")
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        #expect(await paths(other.lastPathComponent, finder: archive) == [other.path])

        // 两个窗口标题相同时，两处的变化都能看到；访达给出了确切路径时，优先该窗口。
        for parent in [left, right] {
            try fm.createDirectory(at: parent.appendingPathComponent("色卡"), withIntermediateDirectories: false)
        }
        let colors = await paths("色卡", title: "样品")
        #expect(Set(colors) == [left.path + "/色卡", right.path + "/色卡"])
        #expect(await paths("色卡", finder: left, title: "样品") == [left.path + "/色卡"])

        // 父项目也是新建的。访达提供实际路径时，只核对这层，仍遵守索引的包、链接和缓存边界。
        let newParent = project.appendingPathComponent("新项目/二期")
        let newChild = newParent.appendingPathComponent("封存清单")
        try fm.createDirectory(at: newChild, withIntermediateDirectories: true)
        #expect(await paths(newChild.lastPathComponent, finder: newParent) == [newChild.path])
        let hiddenCache = project.appendingPathComponent(".git/objects")
        try fm.createDirectory(at: hiddenCache.appendingPathComponent("仓库内部文件"), withIntermediateDirectories: true)
        #expect(await paths("仓库内部文件", finder: hiddenCache).isEmpty)
        let link = project.appendingPathComponent("替身目录")
        try fm.createSymbolicLink(at: link, withDestinationURL: newParent)
        #expect(await paths(newChild.lastPathComponent, finder: link).isEmpty)
    }

    @Test @MainActor func ambiguousFinderTitleReflectsChangesBeforeIndexNotifications() async throws {
        let fm = FileManager.default
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let folders = (0..<12).map { root.appendingPathComponent("项目\($0)/交付") }
        let archive = root.appendingPathComponent("归档/封面初稿")
        for dir in folders + [archive] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let old = folders[9].appendingPathComponent("装订样本")
        try fm.createDirectory(at: old, withIntermediateDirectories: false)
        let writer = DispatchQueue(label: "FileSearchTests.ambiguousFinder")
        let index = FileIndex(mainRoots: [root.path], recentFolders: [], indexQueue: writer)
        index.includeExternalDrives = false
        index.start()
        defer { index.stop() }
        try await waitFor { !index.isIndexing && index.fileCount == 27 }
        func paths(_ query: String) async -> Set<String> {
            await withCheckedContinuation { done in
                index.searchPage(.init(query), finderTitle: "交付") { done.resume(returning: Set($0.results.map(\.path))) }
            }
        }
        let fresh = folders[2].appendingPathComponent(archive.lastPathComponent)
        do {
            writer.suspend()
            defer { writer.resume() }
            try fm.createDirectory(at: fresh, withIntermediateDirectories: false)
            #expect(await paths("封面") == [archive.path, fresh.path])
            let renamed = old.deletingLastPathComponent().appendingPathComponent("装订定稿")
            try fm.moveItem(at: old, to: renamed)
            #expect(await paths("装订样本").isEmpty)
            #expect(await paths("装订定稿") == [renamed.path])
            try fm.removeItem(at: fresh)
            #expect(await paths("封面初稿") == [archive.path])
        }

        // 目录集合变化后，同一个标题的下一次查询也必须核对新加入的目录。
        let extra = root.appendingPathComponent("追加项目/交付")
        try fm.createDirectory(at: extra, withIntermediateDirectories: true)
        index.refresh(folder: root.path)
        writer.sync {}
        writer.suspend()
        defer { writer.resume() }
        let final = extra.appendingPathComponent("定版确认")
        try fm.createDirectory(at: final, withIntermediateDirectories: false)
        #expect(await paths("定版确认") == [final.path])
    }

    @Test @MainActor func searchPanelFindsHiddenNamesWithoutReadingTheirContents() async throws {
        let fm = FileManager.default
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let files = root.appendingPathComponent("files")
        let config = files.appendingPathComponent(".codex")
        for directory in [config, files.appendingPathComponent(".codex-backup"), files.appendingPathComponent("work")] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let hiddenNote = config.appendingPathComponent("note.txt")
        let visibleNote = files.appendingPathComponent("work/note.txt")
        for file in [hiddenNote, visibleNote, files.appendingPathComponent(".private.txt")] {
            try "uniquetestmarker".write(to: file, atomically: true, encoding: .utf8)
        }
        let index = FileIndex(mainRoots: [files.path])
        index.includeExternalDrives = false
        let content = ContentIndex(directory: root.appendingPathComponent("index"))
        content.start()
        index.setContentIndex(content)
        index.start()
        func cleanup() async {
            index.stop()
            content.stop(deleteData: true)
            await content.waitUntilIdleOffMain()
        }

        do {
            let model = FileSearchModel(index: index, contentIndex: content)
            model.isShown = true
            model.query = ".codex"
            try await waitFor { model.results.first?.path == config.path }
            #expect(model.results.first?.isDirectory == true)
            #expect(model.results.first?.name == ".codex")
            #expect(model.results.count == 2)
            // 面板发起新查询时，独立调用方仍能收到自己那一次的结果。
            var directHit: String?
            index.search(".codex") { directHit = $0.first?.path }
            model.query = ".private.txt"
            try await waitFor { model.results.first?.name == ".private.txt" && directHit == config.path }
            model.query = "note.txt"
            try await waitFor { model.results.map(\.path) == [visibleNote.path, hiddenNote.path] }
            model.query = ".codex/note.txt"
            try await waitFor { model.results.first?.path == hiddenNote.path }
            model.query = "."
            try await waitFor { model.results.count == 3 && model.results.allSatisfy { $0.name.hasPrefix(".") } }

            await content.waitUntilIdleOffMain()
            #expect(content.searchNow("uniquetestmarker").map(\.path) == [visibleNote.path])

            // 关键词不变、条目总数也不变。改名应刷新已打开的面板。
            model.query = ".private.txt"
            try await waitFor { model.results.first?.name == ".private.txt" }
            try fm.moveItem(at: files.appendingPathComponent(".private.txt"), to: files.appendingPathComponent(".renamed.txt"))
            try await waitFor { model.results.isEmpty }
            model.query = ".renamed.txt"
            try await waitFor { model.results.first?.name == ".renamed.txt" }
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }
}
