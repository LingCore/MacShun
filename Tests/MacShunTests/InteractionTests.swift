// SPDX-License-Identifier: MIT

import AppKit
import Testing
@testable import MacShun

@Suite(.serialized)
struct InteractionTests {
    @Test func cacheUsesCompleteCandidatesAndInvalidatesOnRenameAndBranch() throws {
        func entries(_ names: [String]) -> FolderEntries {
            FolderEntries(names.map { FileEntry(name: $0, isDirectory: false, isPackage: false) })
        }
        var folders = IndexedFolders(["/a": entries(["alpha.txt", "alps.txt"]), "/b": entries(["alphabet.txt"])])
        let cache = FileNameCache()
        func run(_ text: String, limit: Int = 1, excluded: [String] = []) throws -> [String] {
            let search = FileNameSearch(query: .init(text), limit: limit, boosts: [:], preferredFolder: nil,
                                        excludedFolders: excluded)
            let fresh = try #require(search.run(in: folders, isCancelled: { false }))
            let cached = try #require(search.run(in: folders, cache: cache, isCancelled: { false }))
            #expect(fresh.results == cached.results)
            return cached.results.map(\.name)
        }
        #expect(try run("al").count == 1)
        #expect(try run("alphabet") == ["alphabet.txt"])
        #expect(try run("al", limit: 4).count == 3)
        #expect(try run("al", limit: 4, excluded: ["/b"]).count == 2)
        let old = folders
        folders["/b"] = entries(["alphabetical.txt"])
        #expect(try run("alphabet") == ["alphabetical.txt"])
        folders = old
        folders["/b"] = entries(["alphabet-new.txt"])
        #expect(try run("alphabet") == ["alphabet-new.txt"])
        #expect(try run("ext:txt", limit: 10).count == 3)
    }

    @Test func partialRankingKeepsNaturalOrderAndEveryPagePrefix() throws {
        var folders = IndexedFolders()
        for i in 0..<256 {
            folders["/folder-\(i)"] = FolderEntries((0..<72).map { n in
                FileEntry(name: "item\((n * 53 + i) % 131).pdf", isDirectory: false, isPackage: false)
            })
        }
        let cache = FileNameCache()
        func ranked(_ limit: Int, visible: Int? = nil) throws -> [FileSearchResult] {
            let request = FileNameSearch(query: .init("ext:pdf"), limit: limit, boosts: [:],
                                         preferredFolder: nil, visibleLimit: visible)
            return try #require(request.run(in: folders, cache: cache, isCancelled: { false })).results
        }
        let first = try ranked(61)
        let expanded = try ranked(181, visible: 121)
        let next = try ranked(241, visible: 181)
        let all = try ranked(folders.fileCount)
        #expect(first == Array(all.prefix(61)))
        #expect(expanded == Array(all.prefix(181)))
        #expect(next == expanded)
        #expect(Set(all.map(\.path)).count == folders.fileCount)
    }

    @Test func pinnedKeywordIsExplicitUniqueAndOptional() throws {
        var pins = PinnedSearchFolders(defaults: nil)
        pins.pin(.init(path: "/a", name: "A"))
        pins.pin(.init(path: "/b", name: "B"))
        #expect((pins.setKeyword("Plan", for: "/a")) == true)
        #expect(!(pins.setKeyword("plan", for: "/b")) == true)
        #expect(!(pins.setKeyword("p q", for: "/a")) == true)
        #expect(pins.resolve("plan")?.project.path == "/a")
        #expect(pins.resolve("plan ")?.rest == "")
        #expect(pins.resolve("PLAN  项目 报价")?.rest == "项目 报价")
        #expect(pins.resolve("planet") == nil)
        #expect((pins.setKeyword("", for: "/a")) == true)
        #expect(pins.resolve("plan ") == nil)
    }

    @MainActor @Test func asynchronousClipboardSelectionAndMasking() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let board = NSPasteboard.withUniqueName()
        let store = ClipboardStore(directory: dir)
        defer { store.saveNow(); try? FileManager.default.removeItem(at: dir); board.releaseGlobally() }
        for i in 0..<165 {
            store.add(.init(kind: .text, text: "计划 Q\(i) 合同", fingerprint: "\(i)"), maxItems: 200)
        }
        let model = ClipboardPanelModel(store: store, pasteboard: board)
        model.prepareForShow()
        var pasted: [String] = []
        model.onPaste = { pasted.append($0.text ?? "") }
        model.query = "计划"
        model.query = "Q132"
        model.pasteSelected()
        for _ in 0..<300 where model.searchPending { try await Task.sleep(for: .milliseconds(5)) }
        #expect(pasted == ["计划 Q132 合同"])
        let target = try #require(model.selectedItem)
        model.query = "jh"
        let old = store.searchWork("jh", filter: .all, groupID: nil, sourceApp: nil, pinnedFirst: true)
        store.setMasked(true, for: [target.id])
        #expect(!store.accept(old))
        for _ in 0..<300 where model.searchPending { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!model.results.contains { $0.id == target.id })
        model.query = "计划"
        model.move(1)
        model.pasteSelected()
        for _ in 0..<300 where model.searchPending { try await Task.sleep(for: .milliseconds(5)) }
        #expect(pasted.last == model.results[1].text)
        model.selection = 5
        model.refresh(keepingSelection: true)
        model.move(1)
        model.pasteSelected()
        for _ in 0..<300 where model.searchPending { try await Task.sleep(for: .milliseconds(5)) }
        #expect(pasted.last == model.results[6].text)
        model.query = "合同"
        model.pasteSelected()
        board.clearContents()
        board.setString("new", forType: .string)
        for _ in 0..<300 where model.searchPending { try await Task.sleep(for: .milliseconds(5)) }
        #expect(pasted.count == 3)
        model.query = "计划"
        model.pasteSelected()
        model.setActive(false)
        try await Task.sleep(for: .milliseconds(50))
        #expect(pasted.count == 3)
    }

    @MainActor @Test func groupAndTypeIntersect() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let board = NSPasteboard.withUniqueName()
        let store = ClipboardStore(directory: dir)
        defer { store.saveNow(); try? FileManager.default.removeItem(at: dir); board.releaseGlobally() }
        store.add(.init(kind: .text, text: "A", fingerprint: "1"), maxItems: 20)
        store.add(.init(kind: .files, fileURLs: [dir.appendingPathComponent("file.txt")], fingerprint: "2"), maxItems: 20)
        let group = try #require(store.addGroup("Work"))
        store.setGroup(group.id, for: store.items.map(\.id))
        store.add(.init(kind: .text, text: "B", fingerprint: "3"), maxItems: 20)
        let model = ClipboardPanelModel(store: store, pasteboard: board)
        model.selectGroup(group.id)
        model.filter = .text
        #expect(model.activeGroupID == group.id && model.results.map(\.text) == ["A"])
        #expect(!model.canReorderCurrentList())
        model.filter = .all
        #expect(model.results.count == 2 && model.canReorderCurrentList())
    }

    @MainActor @Test func pngPromiseIsReadableImmediatelyAndNeverReplacesAnotherCopy() throws {
        let context = try #require(CGContext(data: nil, width: 1920, height: 1080, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = CaptureClipboard(pasteboard: board)
        #expect(clipboard.copy(PreparedPNG(image)))
        let data = try #require(board.data(forType: .png))
        #expect(PinPicture(png: data)?.cgImage.width == 1920)
        let pending = PreparedPNG(image)
        #expect(clipboard.copy(pending))
        board.clearContents()
        board.setString("next", forType: .string)
        #expect(pending.data() != nil)
        #expect(board.string(forType: .string) == "next")
        #expect(!clipboard.containsScreenshot)
    }

    @Test func autoSaveOptInAndCollision() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var config = try JSONDecoder().decode(CaptureConfig.self, from: Data("{}".utf8))
        #expect(CaptureAutoSave(config: config, directory: dir, size: .zero, appName: nil) == nil)
        config.autoSave = true
        config.filenameTemplate = "Example"
        let request = try #require(CaptureAutoSave(config: config, directory: dir, size: .zero, appName: nil))
        let first = try request.write(Data([1]))
        let second = try request.write(Data([2]))
        #expect(first != second)
        #expect(try Data(contentsOf: first) == Data([1]))
        #expect(try Data(contentsOf: second) == Data([2]))
    }

    @Test func recognizedWebAddressMustStandAlone() {
        #expect(CaptureLink.parse(" example.org/path ")?.scheme == "https")
        #expect(CaptureLink.parse("https://example.org/path")?.host == "example.org")
        for invalid in ["file:///tmp/test", "javascript:foo", "hello@example.org", "open example.org", "https://user@example.org"] {
            #expect(CaptureLink.parse(invalid) == nil)
        }
    }
}
