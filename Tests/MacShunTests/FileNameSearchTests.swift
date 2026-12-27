// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import MacShun

@Suite("文件名与目录搜索")
struct FileNameSearchTests {
    private func entries(_ names: [String]) -> FolderEntries {
        FolderEntries(names.map { FileEntry(name: $0, isDirectory: false, isPackage: false) })
    }

    private func search(_ text: String, in folders: [String: FolderEntries] = [:], limit: Int = 60,
                        boosts: [String: Double] = [:], finder: String? = nil) throws -> FileNameSearch.Page {
        try #require(FileNameSearch(query: .init(text), limit: limit, boosts: boosts, preferredFolder: finder)
            .run(in: IndexedFolders(folders), isCancelled: { false }))
    }

    @Test func directoryAndNameRankingMatchFullSortAcrossPages() throws {
        var folders = IndexedFolders()
        for i in 0..<96 {
            folders["/资料/项目\(i)"] = entries((0..<180).map { "item-\(($0 * 37 + i) % 181).pdf" })
        }
        let all = try #require(FileNameSearch(query: .init("item"), limit: folders.fileCount, boosts: [:], preferredFolder: nil)
            .run(in: folders, isCancelled: { false })).results
        let cache = FileNameCache()
        for order: FileSearchOrder in [.folder, .folderDescending, .nameAscending, .nameDescending] {
            let expected = all.sorted(by: order.precedes)
            for count in [61, 301, 421, 661] {
                let request = FileNameSearch(query: .init("item"), limit: count, boosts: [:], preferredFolder: nil,
                                             options: .init(order: order), visibleLimit: count)
                let page = try #require(request.run(in: folders, cache: cache, isCancelled: { false }))
                #expect(page.results == Array(expected.prefix(count)))
            }
        }
    }

    @Test func largeDirectorySlicesNeverTreatDisplayNamesAsFiles() throws {
        var listing = FolderEntries()
        for i in 0..<IndexedFolders.sliceThreshold {
            listing.append(FileEntry(name: "file-\(i)", isDirectory: false, isPackage: false,
                                     displayName: i == 16_383 ? "special-display" : nil))
        }
        var index = IndexedFolders(["/group": listing])
        let search = FileNameSearch(query: .init("special"), limit: 10, boosts: [:], preferredFolder: nil)
        let hits = try #require(search.run(in: index, isCancelled: { false }))
        #expect(hits.results.map(\.path) == ["/group/file-16383"])
        index["/group"] = entries(["special-new"])
        #expect(index.largeFolders.isEmpty)
        #expect(search.run(in: index, isCancelled: { false })?.results.map(\.name) == ["special-new"])
    }

    @Test func attributeCacheDropsInPlaceChangesAndOldSnapshotOffsets() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("a.txt")
        try Data([1]).write(to: file)
        try Data([1, 2]).write(to: root.appendingPathComponent("b.txt"))
        var folders = IndexedFolders([root.path: entries(["a.txt", "b.txt"])])
        let cache = FileNameCache()
        let request = FileNameSearch(query: .init("txt"), limit: 1, boosts: [:], preferredFolder: nil, options: .init(order: .largest))
        func first() throws -> String {
            try #require(request.run(in: folders, cache: cache, isCancelled: { false })?.results.first?.name)
        }
        #expect(try first() == "b.txt")
        #expect(cache.attributes.attributes(in: root.path).count == 2)
        try Data([1, 2, 3]).write(to: file)
        cache.attributes.invalidate()
        #expect(try first() == "a.txt")
        folders[root.path] = entries(["b.txt", "a.txt"])
        #expect(try first() == "a.txt")
        cache.reset()
        #expect(cache.attributes.attributes(in: root.path).isEmpty)
    }

    @Test(arguments: [false, true]) @MainActor func lateContentKeepsTheNavigatedFileAndReturnTarget(expanded: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<60 { try Data().write(to: root.appendingPathComponent("marker-\(i).txt")) }
        let body = root.appendingPathComponent("body.txt")
        try Data("marker in body".utf8).write(to: body)
        let content = ContentIndex(directory: root.appendingPathComponent("db"))
        content.start()
        content.sync(files: [body.path], scopes: [.init(folder: root.path, recursive: true)])
        await content.waitUntilIdleOffMain()
        let model = FileSearchModel(index: FileIndex(mainRoots: []), contentIndex: content)
        defer { model.isShown = false; content.stop(deleteData: false) }
        // 通过正文范围变化控制返回时机，避免依赖机器能在防抖期间跑完文件名查询。
        content.setSearchRoots([root.appendingPathComponent("other").path])
        model.isShown = true
        model.searchesContent = true
        model.scope = .all
        if expanded {
            model.toggleExpanded()
            model.panelOptions = FileSearchOptions(order: .nameAscending)
        }
        model.query = root.path + "/ marker"
        let deadline = ContinuousClock.now + .seconds(5)
        while model.isLoadingResults && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(model.results.count == 60)
        model.move(-1)
        let selected = try #require(model.selectedResult?.path)
        content.setSearchRoots([root.path])
        while !model.results.contains(where: { $0.path == body.path }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.results.count == 61)
        #expect((expanded ? model.results.first : model.results.last)?.path == body.path)
        #expect(model.selectedResult?.path == selected)
        var opened: String?
        model.onAction = { result, _ in opened = result.path }
        model.openSelected(reveal: false)
        #expect(opened == selected)
    }

    @Test @MainActor func emptySearchActionsRetainWordsAndRespectDriveScope() async throws {
        let mounts = Locked([SearchVolume(path: "/Volumes/A", isLocal: true)])
        let index = FileIndex(mainRoots: [], mountedVolumes: mounts.get,
                              externalRoots: { ["/Volumes/A", "/Volumes/B", "/Volumes/C"] }, driveCache: nil)
        index.includeExternalDrives = false
        index.setExcludedFolders(["/Volumes/B"])
        index.setIndexedLocations([.init(id: UUID(), path: "/Volumes/C", share: nil)])
        #expect(await index.unindexedDrives() == ["/Volumes/A"])
        #expect(index.isAvailableDrive("/Volumes/A"))
        mounts.set([])
        #expect(!index.isAvailableDrive("/Volumes/A"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = FileSearchModel(index: index, contentIndex: ContentIndex(directory: root))
        model.isShown = true
        model.query = "sample"
        #expect(model.canChooseSearchFolder)
        model.searchOnce(in: root.path)
        #expect(model.isExpanded && model.filterFolder?.path == root.path)
        model.isShown = false
        #expect(!model.isLoadingResults)
        model.clearPanelFilters()
        #expect(!model.hasPanelFilters && model.query == "sample")
    }

    @Test func mixesWordsFromTheNameAndItsAncestorsInEitherOrder() throws {
        let folders = ["/Documents/春季项目/客户": entries(["报价单.xlsx", "说明.txt"]),
                       "/Documents/秋季项目": entries(["报价单.xlsx"]),
                       "/archive": entries(["春季报价说明.pdf"])]
        let spring = "/Documents/春季项目/客户/报价单.xlsx"
        #expect(try search("春季 报价单", in: folders).results.map(\.path) == [spring])
        #expect(try search("报价单 春季", in: folders).results.map(\.path) == [spring])
        #expect(try search("文稿 春季 bjd", in: folders).results.map(\.path) == [spring])
        #expect(try search("报价单", in: folders).results.count == 2)
        #expect(try search("春季 客户", in: folders).results.isEmpty)
        #expect(try search("春季", in: folders).results.map(\.name) == ["春季报价说明.pdf"])
    }

    @Test func exactNamesPrecedeBoostedPrefixesAndPreferTheFinderFolder() throws {
        let folders = ["/A": entries(["Release Note.md", "Release Note.md.backup", ".config-old", ".config"]),
                       "/B": entries(["Release Note.md"])]
        let boosts = ["/A/Release Note.md": 24.0, "/A/Release Note.md.backup": 24.0, "/A/.config-old": 24.0]
        let hits = try search("release note.MD", in: folders, boosts: boosts, finder: "/B").results
        #expect(hits.map(\.path) == ["/B/Release Note.md", "/A/Release Note.md", "/A/Release Note.md.backup"])
        #expect(try search(".config", in: folders, limit: 1, boosts: boosts).results.first?.name == ".config")
        #expect(try search("release note.md", in: folders, limit: 1, boosts: boosts).results.first?.path == "/A/Release Note.md")
    }

    @Test func finderVisibleAppNamesAndRealApostrophesAreExact() throws {
        let entries = FolderEntries([
            FileEntry(name: "Notes.app", isDirectory: true, isPackage: true),
            FileEntry(name: "Notes", isDirectory: true, isPackage: false),
            FileEntry(name: "James'", isDirectory: false, isPackage: false),
            FileEntry(name: "James", isDirectory: false, isPackage: false),
        ])
        #expect(try search("Notes", in: ["/a": entries]).results.first?.name == "Notes.app")
        #expect(try search("James'", in: ["/a": entries]).results.first?.name == "James'")
    }

    @Test func homophonesUseWholeSyllablesAndOnlyFollowAnEmptyLiteralSearch() throws {
        let folders = ["/project": entries(["年度报告.pdf", "年度报高.txt", "年度报稿.pdf", "年都报搞.png"])]
        let exact = try search("年度报高", in: folders).results
        #expect(exact.map(\.name) == ["年度报高.txt"])
        #expect(exact.allSatisfy { !$0.isHomophone })
        let filtered = try search("年度报高 ext:pdf !稿", in: folders).results
        #expect(filtered.map(\.name) == ["年度报告.pdf"])
        #expect(filtered.allSatisfy { $0.isHomophone })
        #expect(try search("\"年度抱糕\"", in: folders).results.isEmpty)
        #expect(try search("年都报", in: folders).results.map(\.name) == ["年都报搞.png"])
        #expect(try search("年度报卡", in: folders).results.isEmpty)
        #expect(try search("报告", in: ["/project": entries(["报稿.pdf"])]).results.first?.isHomophone == true)
    }

    @Test @MainActor func immediateReturnUsesTheNewQueryAndClosingCancelsIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["first.txt", "second.txt"] { try Data().write(to: root.appendingPathComponent(name)) }

        let index = FileIndex(mainRoots: [])
        let content = ContentIndex(directory: root.appendingPathComponent("unused"))
        let model = FileSearchModel(index: index, contentIndex: content)
        var opened: [String] = []
        model.onAction = { result, _ in opened.append(result.name) }
        model.isShown = true
        func waitForName(_ name: String) async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            while model.results.first?.name != name, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(model.results.first?.name == name)
        }
        model.query = root.path + "/first"
        try await waitForName("first.txt")
        model.query = root.path + "/second"
        model.openSelected(reveal: false)
        try await waitForName("second.txt")
        #expect(opened == ["second.txt"])
        model.query = root.path + "/first"
        model.openSelected(reveal: false)
        model.isShown = false
        try await waitForName("first.txt")
        #expect(opened == ["second.txt"])
    }

    @Test func partitionedSearchKeepsGlobalRankingAndSnapshotIsolation() throws {
        let listing = entries((0..<128).map { "report-\($0).txt" })
        let folders = Dictionary(uniqueKeysWithValues: (0..<130).map { ("/project/\($0)", listing) })
        var live = IndexedFolders(folders)
        let published = live
        live["/project/129"] = nil
        live["/project/0"] = entries(["report.txt"])
        #expect(published.fileCount == 130 * 128)
        #expect(live.fileCount == 128 * 128 + 1)

        let preferred = "/project/129/report-99.txt"
        let request = FileNameSearch(query: .init("report"), limit: 61, boosts: [preferred: 200], preferredFolder: nil)
        // 各目录独立搜索得到全部候选，按最终规则排序，核对跨分区的分页边界。
        let perFolder = FileNameSearch(query: request.query, limit: listing.count, boosts: request.boosts, preferredFolder: nil)
        var all: [FileSearchResult] = []
        for (path, entries) in folders {
            let page = try #require(perFolder.run(in: IndexedFolders([path: entries]), isCancelled: { false }))
            all += page.results
        }
        let expected = all.sorted { BestFileResults.byRelevance($0, $1) }
        let page = try #require(request.run(in: published, isCancelled: { false }))
        #expect(page.results == Array(expected.prefix(request.limit)))
        #expect(page.results.first?.path == preferred)
        #expect(request.run(in: live, isCancelled: { false })?.results.contains { $0.path == preferred } == false)
    }

    @Test func topResultsEqualFullSortAfterDeduplication() {
        let candidates = (0..<239).map { n in
            FileSearchResult(path: "/\(n % 101)", name: "a", isDirectory: false, score: Double(n * 11 % 17))
        }
        let unique = Dictionary(grouping: candidates, by: \.path).values.compactMap { $0.max { $0.score < $1.score } }
        let sorted = unique.sorted { $0.score != $1.score ? $0.score > $1.score : $0.path < $1.path }
        for limit in [0, 1, 2, 60, 300] {
            var best = BestFileResults(limit: limit)
            for row in candidates { best.add(row) }
            #expect(best.sorted() == Array(sorted.prefix(limit)))
        }
    }

    @Test @MainActor func expandedSearchFiltersAndSortsBothSourcesBeforeLoadingPages() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let project = root.appendingPathComponent("project")
        let nested = project.appendingPathComponent("subfolder")
        let neighbor = root.appendingPathComponent("project-other")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try fm.createDirectory(at: neighbor, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let now = Date()
        func write(_ url: URL, text: String, modified: Date) throws -> String {
            try Data(text.utf8).write(to: url)
            try fm.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            return url.path
        }
        let paths = try (0..<75).map { number in
            let name = number % 3 == 1 ? "item" : "marker"
            let folder = number.isMultiple(of: 2) ? nested : project
            return try write(folder.appendingPathComponent("\(name)-\(number).txt"),
                             text: number.isMultiple(of: 3) ? "neutral document" : "marker in body",
                             modified: now.addingTimeInterval(Double(-number - 100) * 60))
        }
        let otherPaths = try [
            write(neighbor.appendingPathComponent("marker-neighbor.txt"), text: "marker in body", modified: now),
            write(project.appendingPathComponent("marker-old.txt"), text: "marker in body", modified: now.addingTimeInterval(-1_000_000)),
            write(project.appendingPathComponent("marker-large.txt"), text: String(repeating: "marker ", count: 160_000), modified: now),
            write(project.appendingPathComponent("marker-code.swift"), text: "marker in body", modified: now),
        ]
        let content = ContentIndex(directory: root.appendingPathComponent("index"))
        content.start()
        do {
            content.sync(files: paths + otherPaths, scopes: [.init(folder: root.path, recursive: true)])
            await content.waitUntilIdleOffMain()

            let model = FileSearchModel(index: FileIndex(mainRoots: []), contentIndex: content)
            model.prepareForShow()
            model.isShown = true
            model.searchesContent = true
            model.scope = .all
            model.query = "marker"
            model.toggleExpanded()
            model.setFilterFolder(project.path)
            model.panelOptions = FileSearchOptions(kind: .documents, modified: .week, size: .underMB, order: .newest)

            func waitForResults(_ count: Int) async throws {
                let deadline = ContinuousClock.now + .seconds(5)
                while (model.isLoadingResults || model.results.count != count), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(model.results.count == count)
                #expect(!model.isLoadingResults)
            }

            try await waitForResults(60)
            #expect(model.results.map(\.path) == Array(paths.prefix(60)))
            #expect(model.hasMoreResults)
            #expect(model.results[1].snippet?.contains("marker") == true)
            model.selection = 45
            model.loadMoreResults()
            try await waitForResults(75)
            #expect(model.results.map(\.path) == paths)
            #expect(!model.hasMoreResults)
            #expect(model.selectedResult?.path == paths[45])

            model.selection = 71
            model.toggleExpanded()
            #expect(!model.isExpanded)
            #expect(model.query == "marker")
            #expect(model.selectedResult?.path == paths[71])
            model.toggleExpanded()
            #expect(model.isExpanded)
            #expect(model.selectedResult?.path == paths[71])
            model.toggleQuickLook()
            #expect(model.isPreviewing)
            model.cancelSearch()
            #expect(model.isExpanded && !model.isPreviewing)
            #expect(model.selectedResult?.path == paths[71])
        } catch {
            content.stop(deleteData: true)
            await content.waitUntilIdleOffMain()
            throw error
        }
        content.stop(deleteData: true)
        await content.waitUntilIdleOffMain()
    }

    @Test func typedMetadataFiltersWorkInNamesAndContents() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let paths = try (0..<3).map { index in
            let url = root.appendingPathComponent("report-\(index).txt")
            let count = index == 0 ? 1 : 250
            try Data(String(repeating: "report ", count: count).utf8).write(to: url)
            if index == 2 {
                try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-800_000)], ofItemAtPath: url.path)
            }
            return url.path
        }
        let listing = try #require(FileSearchDirectory.read(root.path))
        let query = "report ext:txt size:>1kb dm:7d"
        #expect(try search(query, in: [root.path: listing.entries], limit: 1).results.map(\.path) == [paths[1]])

        let content = ContentIndex(directory: root.appendingPathComponent("index"))
        content.start()
        content.sync(files: paths, scopes: [.init(folder: root.path, recursive: true)])
        content.waitUntilIdle()
        defer { content.stop(deleteData: true); content.waitUntilIdle() }
        #expect(content.searchNow(query, limit: 1).map(\.path) == [paths[1]])
        #expect(content.searchNow("report size:>=1750b").count == 2)
        #expect(content.searchNow("report size:<0b").isEmpty)
    }

    @Test func sidebarKindsUnionWhileCustomBoundsNarrowTheResults() throws {
        let old = try JSONDecoder().decode(FileSearchOptions.self, from: Data(#"{"kind":"pdf","modified":"any","size":"any","order":"relevance"}"#.utf8))
        #expect(old.selects(.pdf))
        var options = old
        options.toggle(.images)
        #expect(options.acceptsKind("/Project/sample.pdf", isFolder: false))
        #expect(options.acceptsKind("/Project/sample.jpg", isFolder: false))
        #expect(!options.acceptsKind("/Project/sample.txt", isFolder: false))
        #expect(!options.acceptsKind("/Project", isFolder: true))
        options.size = .custom
        let sizeBounds: FileSearchBounds = try #require(FileSearchRangeKind.size.parse(lower: "1.5", upper: "2"))
        options.sizeBounds = sizeBounds
        options.modified = .custom
        let day = try #require(FileSearchRangeKind.date.parse(lower: "2026-01-05", upper: "2026-01-05"))
        options.dateBounds = day
        let lower = try #require(day.lower)
        let upper = try #require(day.upper)
        let acceptsLower = options.accepts(.init(modified: lower, size: 1_572_864), since: nil)
        let acceptsUpper = options.accepts(.init(modified: upper, size: 2_097_152), since: nil)
        #expect(acceptsLower)
        #expect(acceptsUpper)
        let acceptsFollowingDay = options.accepts(.init(modified: upper.nextUp, size: 2_097_152), since: nil)
        let acceptsUndersizedFile = options.accepts(.init(modified: lower, size: 1_572_863), since: nil)
        #expect(acceptsFollowingDay == false)
        #expect(acceptsUndersizedFile == false)
        // 自定义日期范围回显不能因 nextDown 毫秒舍入而漂移到次日
        #expect(FileSearchRangeKind.date.label(day.lower) == "2026-01-05")
        #expect(FileSearchRangeKind.date.label(day.upper) == "2026-01-05")
        #expect(FileSearchRangeKind.date.parse(lower: "2026-02-30", upper: "") == nil)
        #expect(FileSearchRangeKind.size.parse(lower: "2", upper: "1") == nil)
        #expect(try JSONDecoder().decode(FileSearchOptions.self, from: JSONEncoder().encode(options)) == options)
        // 离开 .custom 后陈旧边界应自动清零，避免影响已保存筛选比对
        var cleared = options
        cleared.modified = .any
        cleared.size = .any
        #expect(cleared.dateBounds == nil && cleared.sizeBounds == nil)
        options.toggle(.folders)
        #expect(options.foldersOnly && !options.selects(.images) && !options.selects(.pdf))
        options.toggle(.folders)
        #expect(options.selects(.any))
    }

    @Test @MainActor func contentPanelRefreshesWhenAnIndexedFileIsEditedInPlace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let note = root.appendingPathComponent("note.txt")
        let content = ContentIndex(directory: root.appendingPathComponent("db"))
        content.start()
        func write(_ text: String) async throws {
            try Data(text.utf8).write(to: note)
            content.sync(files: [note.path], scopes: [.init(folder: root.path, recursive: false)])
            await content.waitUntilIdleOffMain()
        }
        func wait(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(condition())
        }
        do {
            try await write("marker original")
            let model = FileSearchModel(index: FileIndex(mainRoots: []), contentIndex: content)
            model.isShown = true
            model.searchesContent = true
            model.scope = .contents
            model.query = "marker"
            try await wait { model.results.first?.snippet == "marker original" && !model.isLoadingResults }
            try await write("marker edited in place")
            try await wait { model.results.first?.snippet == "marker edited in place" && !model.isLoadingResults }
            try await write("different wording")
            try await wait { model.results.isEmpty && !model.isLoadingResults }
            #expect(content.documentCount == 1)
        } catch {
            content.stop(deleteData: true)
            await content.waitUntilIdleOffMain()
            throw error
        }
        content.stop(deleteData: true)
        await content.waitUntilIdleOffMain()
    }

    @Test @MainActor func returnInAllWaitsForCurrentContentInsteadOfOpeningAnOldHit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("one.txt"), second = root.appendingPathComponent("two.txt")
        try Data("orange fruit".utf8).write(to: first)
        try Data("banana fruit".utf8).write(to: second)
        let content = ContentIndex(directory: root.appendingPathComponent("db"))
        content.start()
        do {
            content.sync(files: [first.path, second.path], scopes: [.init(folder: root.path, recursive: true)])
            await content.waitUntilIdleOffMain()
            let model = FileSearchModel(index: FileIndex(mainRoots: []), contentIndex: content)
            model.isShown = true
            model.searchesContent = true
            model.scope = .all
            var opened: [String] = []
            model.onAction = { result, _ in opened.append(result.name) }
            model.query = "orange"
            let deadline = ContinuousClock.now + .seconds(5)
            while model.results.first?.path != first.path, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(model.results.first?.path == first.path)
            model.query = "banana"
            model.openSelected(reveal: false)
            while opened.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(opened == ["two.txt"])
        } catch {
            content.stop(deleteData: true)
            await content.waitUntilIdleOffMain()
            throw error
        }
        content.stop(deleteData: true)
        await content.waitUntilIdleOffMain()
    }

    @Test func browsesOnlyImmediateChildrenIncludingOutsideTheIndex() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("My Files")
        try fm.createDirectory(at: root.appendingPathComponent("Folder"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root.deletingLastPathComponent()) }
        for name in ["note10.txt", "note2.txt", ".profile", "Folder/note3.txt"] {
            try Data().write(to: root.appendingPathComponent(name))
        }
        let elsewhere = ["/elsewhere": entries(["note-other.txt"])]
        let children = try search(root.path + "/", in: elsewhere)
        #expect(children.directory == .listing)
        #expect(children.results.first?.name == "Folder")
        #expect(children.results.map(\.name).filter { $0.hasPrefix("note") } == ["note2.txt", "note10.txt"])
        #expect(children.results.contains { $0.name == ".profile" })
        let partial = try search(root.path + "/note", in: elsewhere)
        #expect(Set(partial.results.map(\.name)) == ["note2.txt", "note10.txt"])
        #expect(try search(root.absoluteString + "/", in: elsewhere).results == children.results)
        #expect(try search(root.path + "/note2.txt", in: elsewhere).results.first?.path == root.path + "/note2.txt")
        #expect(try search(root.path + "/absent", in: elsewhere).directory == .listing)
        #expect(try search(root.path + "/missing/", in: elsewhere).directory == .unavailable)
    }

    @Test func homeSlashAndRootDescribeDirectoryContents() {
        #expect(FileMatcher.Query("~/").directoryInput?.folder == NSHomeDirectory())
        #expect(FileMatcher.Query("/").directoryInput?.listsChildren == true)
        #expect(FileMatcher.Query("~/Library/con").directoryInput?.folder == NSHomeDirectory() + "/Library")
        #expect(FileMatcher.Query(#"D:\资料\报价"#).directoryInput == nil)
        #expect(FileMatcher.Query("art/gpt/").directoryInput == nil)
    }

    @Test func relativePathsAndFinderSlashKeepTheirFallbacks() throws {
        let folders = ["/Workspace/Art": entries(["Report.pdf", "AC:DC.mp3"]), "/Other": entries(["Report.pdf"])]
        #expect(try search("art/report", in: folders).results.map(\.path) == ["/Workspace/Art/Report.pdf", "/Other/Report.pdf"])
        #expect(try search("AC/DC", in: folders).results.map(\.name) == ["AC:DC.mp3"])
        #expect(try search(#"D:\Art\Report.pdf"#, in: folders).results.first?.path == "/Workspace/Art/Report.pdf")
    }
}

extension ContentIndex {
    /// 供 @MainActor 异步测试使用：把阻塞等待放到后台线程，避免并行测试期间卡住主线程。
    nonisolated func waitUntilIdleOffMain() async {
        nonisolated(unsafe) let target = self
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                target.waitUntilIdle()
                continuation.resume()
            }
        }
    }
}
