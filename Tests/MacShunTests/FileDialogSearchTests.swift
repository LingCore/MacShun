// SPDX-License-Identifier: MIT

import AppKit
import Testing
@testable import MacShun

@Suite("打开和存储面板中前往文件夹")
@MainActor
struct FileDialogSearchTests {
    @Test func jumpsToTheDirectoryAndTreatsPackagesAsFiles() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("项目 资料", isDirectory: true)
        let file = folder.appendingPathComponent("报价.txt")
        let package = folder.appendingPathComponent("Sample.app", isDirectory: true)
        try fm.createDirectory(at: package, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data().write(to: file)
        #expect(FileDialogTarget.folder(for: folder)?.standardizedFileURL.path == folder.standardizedFileURL.path)
        #expect(FileDialogTarget.folder(for: file)?.standardizedFileURL.path == folder.standardizedFileURL.path)
        #expect(FileDialogTarget.folder(for: package)?.standardizedFileURL.path == folder.standardizedFileURL.path)
        #expect(FileDialogTarget.folder(for: folder, requiresDirectory: true)?.standardizedFileURL.path == folder.standardizedFileURL.path)
        #expect(FileDialogTarget.folder(for: file, requiresDirectory: true) == nil)
        #expect(FileDialogTarget.folder(for: package, requiresDirectory: true) == nil)
        try fm.removeItem(at: file)
        #expect(FileDialogTarget.folder(for: URL(fileURLWithPath: file.path)) == nil)
    }

    @Test func emptyDialogPrioritizesFinderDeduplicatesAndRoutesReturn() throws {
        let suite = "MacShun.DialogSuggestions." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var pins = PinnedSearchFolders(defaults: defaults)
        pins.pin(.init(path: "/Projects/Current", name: "Current"))
        pins.pin(.init(path: "/Projects/Pinned", name: "Pinned"))
        let history = OpenHistory(defaults: defaults)
        for path in ["/Projects/Recent", "/Projects/Pinned", "/Projects/Current"] { history.recordDialogFolder(path) }
        let model = FileSearchModel(index: FileIndex(mainRoots: []), contentIndex: ContentIndex(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)), pinDefaults: defaults)
        model.history = OpenHistory(defaults: defaults)
        model.prepareForShow(inFileDialog: true, dialogFinderFolder: .init(path: "/Projects/Current/", title: "Current"))
        model.isShown = true
        let paths = ["/Projects/Current", "/Projects/Pinned", "/Projects/Recent"]
        #expect(model.rows.map(\.id) == paths.map(LauncherRow.ID.dialogFolder))
        let sources = model.rows.compactMap { row -> DialogFolderSource? in
            guard case .dialogFolder(_, let source) = row else { return nil }
            return source
        }
        #expect(sources == [.finder, .pinned, .recent])
        var jumped: [String] = []
        model.onDialogFolder = { jumped.append($0.path) }
        model.openSelected(reveal: false)
        model.move(1)
        model.openSelected(reveal: false)
        #expect(jumped == Array(paths.prefix(2)) && model.folder == nil)
        model.query = "Another"
        #expect(!model.rows.contains { paths.map(LauncherRow.ID.dialogFolder).contains($0.id) })
        model.query = ""
        #expect(model.rows.map(\.id) == paths.map(LauncherRow.ID.dialogFolder))
        model.prepareForShow(inFileDialog: true, dialogFinderFolder: .init(path: nil, title: "最近使用"))
        #expect(model.rows.first?.id == .dialogFolder(paths[0]))
        model.prepareForShow(inFileDialog: true, dialogFinderFolder: .init(path: nil, title: "Current", windowID: 42))
        var requestedWindow: CGWindowID?
        model.onFinderWindow = { requestedWindow = $0 }
        model.openSelected(reveal: false)
        #expect(requestedWindow == 42)
        model.resolveFinderWindow(21, url: URL(fileURLWithPath: paths[2]))
        #expect(model.selectedRow?.id == .finderWindow(42))
        model.resolveFinderWindow(42, url: URL(fileURLWithPath: paths[0]))
        #expect(model.rows.map(\.id) == paths.map(LauncherRow.ID.dialogFolder))
        model.prepareForShow()
        #expect(model.rows.map(\.id) == paths.prefix(2).map(LauncherRow.ID.project))
        history.clear()
        #expect(OpenHistory(defaults: defaults).recentDialogFolders.isEmpty)
    }

    @Test func dialogModeLimitsScopesUntilTheNextOrdinarySearch() {
        let model = FileSearchModel(index: FileIndex(mainRoots: []), contentIndex: ContentIndex(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        model.searchesContent = true
        model.prepareForShow(inFileDialog: true)
        model.query = "蓝牙"
        #expect(model.availableScopes == [.all, .files, .contents])
        #expect(model.rows.allSatisfy { $0.file != nil })
        model.searchesContent = false
        #expect(model.availableScopes == [.files])
        model.prepareForShow()
        model.query = "蓝牙"
        #expect(model.availableScopes.contains(.system))
        #expect(model.rows.contains { $0.file == nil })
    }
}
