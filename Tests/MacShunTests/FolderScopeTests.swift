// SPDX-License-Identifier: MIT

import AppKit
import Testing
@testable import MacShun

@Suite("在文件夹及子文件夹中搜索")
struct FolderScopeTests {
    private struct Fixture {
        let base: URL
        let project: URL
        let sibling: URL
        let sub: URL
        let note: URL

        init() throws {
            base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            project = base.appendingPathComponent("Project")
            sibling = base.appendingPathComponent("Project-old")
            sub = project.appendingPathComponent("Specs")
            note = sub.appendingPathComponent("客户/报价.md")
            let fm = FileManager.default
            for dir in [note.deletingLastPathComponent(), sibling, project.appendingPathComponent("Demo.app"),
                        project.appendingPathComponent(".git")] {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            for relative in ["Project/Specs/客户/报价.md", "Project/Specs/客户/报价草稿.md", "Project-old/报价.md",
                             "Project/.git/报价.md", "Project/Demo.app/报价.md", "Project/top.txt"] {
                try Data("quietneedle".utf8).write(to: base.appendingPathComponent(relative))
            }
            try fm.createSymbolicLink(at: project.appendingPathComponent("Alias"), withDestinationURL: sibling)
        }

        func cleanup() { try? FileManager.default.removeItem(at: base) }
    }

    @Test @MainActor func keywordScopesNameAndContentInLauncherAndDialog() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var pins = PinnedSearchFolders(defaults: defaults)
        pins.pin(.init(path: fixture.project.path, name: "Project"))
        try #require((pins.setKeyword("proj", for: fixture.project.path)) == true)
        let content = ContentIndex(directory: fixture.base.appendingPathComponent("db"))
        content.start()
        defer { content.stop(deleteData: true); content.waitUntilIdle() }
        content.sync(files: [fixture.note.path, fixture.sibling.appendingPathComponent("报价.md").path],
                     scopes: [.init(folder: fixture.base.path, recursive: true)])
        content.waitUntilIdle()
        let model = FileSearchModel(index: FileIndex(mainRoots: []), contentIndex: content, pinDefaults: defaults)
        model.searchesContent = true
        model.isShown = true
        for dialog in [false, true] {
            model.prepareForShow(inFileDialog: dialog)
            model.scope = .all
            model.query = "proj"
            try await waitFor { model.results.first?.path == fixture.project.path }
            model.query = "proj "
            try await waitFor { model.results.contains { $0.name == "Specs" } }
            model.query = "proj 报价 !草稿"
            try await waitFor { model.results.map(\.path) == [fixture.note.path] }
            model.query = "proj quietneedle"
            try await waitFor { model.results.map(\.path) == [fixture.note.path] }
            model.query = "proj"
            #expect(model.searchFolder == nil)
        }
        model.isShown = false
    }

    @Test func temporaryTreeUsesTheSameBoundariesAsTheIndexAndPicksUpRenames() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let area = FileSearchFolder(path: fixture.project.path)
        func search(_ q: String, in snapshot: [String: FolderEntries] = [:]) throws -> FileNameSearch.Page {
            try #require(FileNameSearch(query: .init(q), limit: 60, boosts: [:], preferredFolder: nil, within: area)
                .run(in: IndexedFolders(snapshot), isCancelled: { false }))
        }

        let children = try search("").results
        #expect(try search(fixture.project.path).results == children)
        if (try fixture.sub.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])).volumeSupportsCaseSensitiveNames == false {
            #expect(try search(fixture.project.path.lowercased() + "/sPeCs/客户/报").results.count == 2)
        }
        #expect(children.contains { $0.name == "Specs" && $0.canSearchInside })
        #expect(!children.contains { $0.name == "报价.md" })
        #expect(children.filter { ["Alias", "Demo.app", ".git"].contains($0.name) }.allSatisfy { !$0.canSearchInside })
        let query = "客户 报价 *.md !草稿"
        #expect(try search(query).results.map(\.path) == [fixture.note.path])
        #expect(try search(fixture.project.path + "/Specs/客户/报").results.count == 2)
        #expect(try search(fixture.sibling.path + "/报价.md").directory == .outsideFolder)
        #expect(try search(fixture.project.path + "/Alias/报价.md").results.isEmpty)
        #expect(try search(fixture.project.path + "/.git/报价.md").results.isEmpty)
        #expect(try search(fixture.project.path + "/Demo.app/").results.isEmpty)
        #expect(try search("Project-old 报价").results.isEmpty)

        var indexed: [String: FolderEntries] = [:]
        for dir in [fixture.project, fixture.sub, fixture.note.deletingLastPathComponent(), fixture.sibling] {
            indexed[dir.path] = try #require(FileSearchDirectory.read(dir.path)).entries
        }
        #expect(try search(query, in: indexed).results.map(\.path) == [fixture.note.path])
        try FileManager.default.moveItem(at: fixture.note, to: fixture.note.deletingLastPathComponent().appendingPathComponent("合同.md"))
        #expect(try search(query).results.isEmpty)
        #expect(try search("合同").results.count == 1)
        try FileManager.default.removeItem(at: fixture.project)
        #expect(try search("合同", in: indexed).directory == .unavailable)
    }

    @Test func fullTextRestrictsThePathBeforeTakingTheBestHits() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let index = ContentIndex(directory: fixture.base.appendingPathComponent("db"))
        let siblingNote = fixture.sibling.appendingPathComponent("报价.md")
        try Data(("quietneedle " + String(repeating: "more ", count: 100)).utf8).write(to: fixture.note)
        index.start()
        defer { index.stop(deleteData: true); index.waitUntilIdle() }
        index.sync(files: [siblingNote.path, fixture.note.path, fixture.project.appendingPathComponent("top.txt").path],
                   scopes: [.init(folder: fixture.base.path, recursive: true)])
        index.waitUntilIdle()
        #expect(index.searchNow("quietneedle *.md", limit: 1, within: fixture.project.path).map(\.path) == [fixture.note.path])
        #expect(index.searchNow("quietneedle", within: fixture.sub.path).map(\.path) == [fixture.note.path])
        #expect(index.searchNow("quietneedle *.md !报价", within: fixture.project.path).isEmpty)
        #expect(index.searchNow(fixture.sibling.path + "/quietneedle *.md", within: fixture.project.path).isEmpty)
    }

    @MainActor
    private func waitFor(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(6)
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(), sourceLocation: sourceLocation)
    }

    @Test @MainActor func chosenLocalFolderJoinsNameAndContentIndexesUntilRemoved() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let index = FileIndex(mainRoots: [])
        index.includeExternalDrives = false
        let content = ContentIndex(directory: fixture.base.appendingPathComponent("db"))
        content.start()
        index.setContentIndex(content)
        index.start()
        defer { index.stop(); content.stop(deleteData: true); content.waitUntilIdle() }
        let model = FileSearchModel(index: index, contentIndex: content)
        model.isShown = true
        model.query = "报价"
        model.setFilterFolder(fixture.project.path)
        try await waitFor { model.results.contains { $0.path == fixture.note.path } && model.selectedFolderIsIndexed == false }
        model.setFilterFolder(nil)
        try await waitFor { model.results.isEmpty && !model.isLoadingResults }

        let saved = try #require(index.makeLocation(for: fixture.project.path))
        index.setIndexedLocations([saved])
        try await waitFor { index.locationStatuses[saved.id] == .ready && model.results.contains { $0.path == fixture.note.path } }
        try await waitFor { content.documentCount >= 2 }
        #expect(content.searchNow("quietneedle").contains { $0.path == fixture.note.path })
        #expect(!content.searchNow("quietneedle").contains { $0.path.hasPrefix(fixture.sibling.path + "/") })
        index.setIndexedLocations([])
        try await waitFor { index.locationStatuses[saved.id] == nil && model.results.isEmpty && !model.isLoadingResults }
        try await waitFor { content.documentCount == 0 }
    }

    @Test @MainActor func smbLocationIsScopedAndRecoversAtANewMountPoint() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let initialMount = SearchVolume(path: fixture.project.path, isLocal: false, smbSource: "//account@HOST/Team")
        let mounts = Locked([initialMount])
        let index = FileIndex(mainRoots: [], mountedVolumes: mounts.get)
        index.includeExternalDrives = false
        let location = try #require(index.makeLocation(for: fixture.sub.path))
        #expect(location.share?.server == "host")
        #expect(!String(decoding: try JSONEncoder().encode(location), as: UTF8.self).contains("account"))
        index.setIndexedLocations([location])
        index.start()
        defer { index.stop() }
        let content = ContentIndex(directory: fixture.base.appendingPathComponent("db"))
        content.start()
        index.setContentIndex(content)
        defer { content.stop(deleteData: true); content.waitUntilIdle() }
        let model = FileSearchModel(index: index, contentIndex: content)
        model.isShown = true
        model.query = "报价"
        model.toggleExpanded()
        model.panelOptions.order = .largest
        try await waitFor { index.locationStatuses[location.id] == .ready && model.results.count == 2 }
        #expect(model.results.allSatisfy { $0.path.hasPrefix(fixture.sub.path + "/") })
        #expect(model.results.allSatisfy { $0.metadata?.size != nil })
        #expect(content.searchNow("quietneedle").isEmpty)

        model.setFilterFolder(location.path)
        mounts.set([])
        index.pollNetworkLocations()
        try await waitFor { index.locationStatuses[location.id] == .offline && model.directoryStatus == .offline && model.results.isEmpty }
        let replacement = fixture.base.appendingPathComponent("Mounted Again")
        try FileManager.default.moveItem(at: fixture.project, to: replacement)
        let otherServer = SearchVolume(path: fixture.project.path, isLocal: false, smbSource: "//different/Team")
        let remounted = SearchVolume(path: replacement.path, isLocal: false, smbSource: "//other-account@host/team")
        mounts.set([otherServer, remounted])
        index.pollNetworkLocations()
        try await waitFor { index.locationStatuses[location.id] == .ready && model.results.count == 2 }
        #expect(model.results.allSatisfy { $0.path.hasPrefix(replacement.path + "/") })
        #expect(model.filterFolder?.path == location.path)

        let note = replacement.appendingPathComponent("Specs/客户/报价.md")
        try FileManager.default.moveItem(at: note, to: note.deletingLastPathComponent().appendingPathComponent("合同.md"))
        index.pollNetworkLocations()
        try await waitFor { model.results.count == 1 }
        #expect(model.results.map(\.name) == ["报价草稿.md"])
        model.setFilterFolder(nil)
        index.setIndexedLocations([])
        try await waitFor { index.locationStatuses[location.id] == nil && model.results.isEmpty }
    }

    @Test @MainActor func savedFiltersRestoreProjectAndOptionsWithoutReplacingQuery() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let suite = "MacShunTests.SavedFilters.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let content = ContentIndex(directory: fixture.base.appendingPathComponent("db"))
        let index = FileIndex(mainRoots: [])
        func model() -> FileSearchModel {
            let model = FileSearchModel(index: index, contentIndex: content, pinDefaults: defaults)
            model.isShown = true
            return model
        }
        let first = model()
        first.toggleExpanded()
        first.setFilterFolder(fixture.project.path)
        first.panelOptions = FileSearchOptions(kind: .documents, modified: .week, size: .underMB, order: .newest)
        #expect(first.saveFilters(named: "  Recent Project  "))
        #expect(!first.saveFilters(named: "recent project"))
        let reopened = model()
        reopened.toggleExpanded()
        reopened.query = "报价 ext:md !草稿"
        let saved = try #require(reopened.savedSearches.items.first)
        #expect(saved.name == "Recent Project")
        reopened.applySavedFilters(saved)
        try await waitFor { reopened.results.map(\.path) == [fixture.note.path] }
        #expect(reopened.query == "报价 ext:md !草稿")
        #expect(reopened.panelOptions == first.panelOptions)
        reopened.removeSavedFilters(saved.id)
        #expect(model().savedSearches.items.isEmpty)
    }

    @Test @MainActor func menuKeyboardAndEscapeRestoreEachVisitAndDiscardOldResults() async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let content = ContentIndex(directory: fixture.base.appendingPathComponent("db"))
        content.start()
        defer { content.stop(deleteData: true); content.waitUntilIdle() }
        content.sync(files: [fixture.note.path, fixture.sibling.appendingPathComponent("报价.md").path],
                     scopes: [.init(folder: fixture.base.path, recursive: true)])
        content.waitUntilIdle()
        let model = FileSearchModel(index: FileIndex(mainRoots: []), contentIndex: content)
        model.searchesContent = true
        model.isShown = true
        model.scope = .all
        try FileManager.default.createDirectory(at: fixture.base.appendingPathComponent("Pro"), withIntermediateDirectories: true)
        let original = fixture.base.path + "/Pro"
        model.query = original
        try await waitFor { model.results.contains { $0.path == fixture.project.path } }
        let result = try #require(model.results.first { $0.path == fixture.project.path })
        #expect(model.results.first?.name == "Pro")
        let menu = try #require(model.contextMenu(for: result))
        let action = menu.indexOfItem(withTitle: L("在此文件夹中搜索"))
        try #require(action >= 0)
        menu.performActionForItem(at: action)
        try await waitFor { model.folder?.path == fixture.project.path && model.results.contains { $0.name == "Specs" } }
        #expect(model.query.isEmpty && !model.availableScopes.contains(.system))
        model.query = "蓝牙"
        #expect(model.rows.allSatisfy { $0.file != nil })
        model.scope = .contents
        model.query = "quietneedle"
        try await waitFor { model.results.map(\.path) == [fixture.note.path] && model.results.first?.snippet != nil }
        model.scope = .files
        model.query = "Specs"
        try await waitFor { model.selectedResult?.path == fixture.sub.path }
        let commandF = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: KeyCode.f))
        #expect(model.handleFolderKey(commandF))
        try await waitFor { model.folder?.path == fixture.sub.path && model.results.contains { $0.name == "客户" } }
        model.query = "报价 *.md !草稿"
        try await waitFor { model.results.map(\.path) == [fixture.note.path] }
        model.toggleQuickLook()
        try #require(model.isPreviewing)
        model.cancelSearch()
        #expect(!model.isPreviewing && model.folder?.path == fixture.sub.path)
        model.cancelSearch()
        try await waitFor { model.selectedResult?.path == fixture.sub.path && model.query == "Specs" }
        #expect(model.folder?.path == fixture.project.path)
        model.cancelSearch()
        try await waitFor { model.selectedResult?.path == fixture.project.path && model.query == original }
        #expect(model.folder == nil && model.scope == .all)

        model.searchInside(result)
        model.query = "quietneedle"
        model.scope = .contents
        model.isShown = false
        model.prepareForShow()
        #expect(model.folder == nil && model.query.isEmpty && model.rows.isEmpty)
    }

    @Test @MainActor func pinnedFoldersPersistAndEnterScopedSearchFromHome() async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let suite = "MacShunTests.ProjectFolders.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let index = FileIndex(mainRoots: [])
        let content = ContentIndex(directory: fixture.base.appendingPathComponent("db"))
        func makeModel() -> FileSearchModel {
            let model = FileSearchModel(index: index, contentIndex: content, pinDefaults: defaults)
            model.prepareForShow()
            model.isShown = true
            return model
        }

        let initial = makeModel()
        #expect(initial.rows.isEmpty)
        initial.query = fixture.base.path + "/"
        try await waitFor { initial.results.count == 2 }
        for folder in [fixture.sibling, fixture.project] {
            let result = try #require(initial.results.first { $0.path == folder.path })
            let menu = try #require(initial.contextMenu(for: result))
            let pin = menu.indexOfItem(withTitle: L("固定到常用项目夹"))
            try #require(pin >= 0)
            menu.performActionForItem(at: pin)
            let updated = try #require(initial.contextMenu(for: result))
            #expect(updated.indexOfItem(withTitle: L("取消固定")) >= 0)
        }
        #expect(initial.rows.map(\.id) == [.file(fixture.project.path), .file(fixture.sibling.path)])

        let reopened = makeModel()
        let home = [LauncherRow.ID.project(fixture.sibling.path), .project(fixture.project.path)]
        #expect(reopened.rows.map(\.id) == home)
        reopened.scope = .system
        #expect(!reopened.rows.map(\.id).contains(home[0]))
        reopened.prepareForShow(inFileDialog: true)
        #expect(reopened.rows.map(\.id) == [.dialogFolder(fixture.sibling.path), .dialogFolder(fixture.project.path)])
        reopened.prepareForShow()
        #expect(reopened.rows.map(\.id) == home)

        reopened.move(1)
        reopened.openSelected(reveal: false)
        #expect(reopened.folder?.path == fixture.project.path)
        reopened.query = "报价 *.md !草稿"
        try await waitFor { reopened.results.map(\.path) == [fixture.note.path] }
        reopened.cancelSearch()
        #expect(reopened.folder == nil && reopened.query.isEmpty)
        #expect(reopened.rows.map(\.id) == home && reopened.selectedRow?.id == home[1])

        // 路径暂时不可用时仍然能从首页取消固定。
        try FileManager.default.removeItem(at: fixture.sibling)
        reopened.move(-1)
        reopened.openSelected(reveal: false)
        try await waitFor { reopened.directoryStatus == .unavailable }
        reopened.cancelSearch()
        guard case .project(let project) = reopened.selectedRow else {
            Issue.record("返回首页时应选中原来的项目")
            return
        }
        let projectMenu = try #require(reopened.contextMenu(for: project))
        let unpin = projectMenu.indexOfItem(withTitle: L("取消固定"))
        try #require(unpin >= 0)
        #expect(projectMenu.indexOfItem(withTitle: L("移到废纸篓")) == -1)
        projectMenu.performActionForItem(at: unpin)
        #expect(makeModel().rows.map(\.id) == [home[1]])
    }
}
