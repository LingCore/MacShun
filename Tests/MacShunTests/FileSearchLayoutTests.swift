// SPDX-License-Identifier: MIT

import AppKit
import SwiftUI
import Testing
@testable import MacShun

@Suite("搜索结果布局", .serialized)
@MainActor
struct FileSearchLayoutTests {
    @Test func liveInsertKeepsTheRenameEditorAndDraft() async throws {
        _ = NSApplication.shared
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let original = root.appendingPathComponent("report-b.txt")
        try Data().write(to: original)
        let index = FileIndex(mainRoots: [root.path], externalRoots: { [] }, recentFolders: [], driveCache: nil)
        let content = ContentIndex(directory: root.appendingPathComponent("index"))
        let model = FileSearchModel(index: index, contentIndex: content)
        index.start()
        defer { model.isShown = false; index.stop() }
        model.isShown = true
        model.prepareForShow(openExpanded: true, triggersFocus: false)
        model.panelOptions = FileSearchOptions(order: .nameAscending)
        model.query = "report"
        let host = NSHostingView(rootView: FileSearchView(model: model, index: index, contentIndex: content))
        host.sizingOptions = []
        let window = FileSearchPanel()
        window.setFrame(NSRect(x: -4000, y: 0, width: 640, height: 500), display: false)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            try #require(condition())
        }
        func editor(_ view: NSView) -> NSTextField? {
            if let text = view as? NSTextField, text.isEditable, text.isBezeled { return text }
            for child in view.subviews {
                if let field = editor(child) { return field }
            }
            return nil
        }
        try await waitFor { !index.isIndexing && model.selectedResult?.path == original.path }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        model.beginRenameSelected()
        try await waitFor { editor(host)?.currentEditor() is NSTextView }
        let field = try #require(editor(host))
        let text = try #require(field.currentEditor() as? NSTextView)
        text.insertText("draft", replacementRange: NSRange(location: 0, length: 8))
        try #require(model.renameDraft == "draft.txt")
        let insertion = text.selectedRange()
        try await Task.sleep(for: .milliseconds(80))
        try #require(model.isRenaming)
        try Data().write(to: root.appendingPathComponent("report-a.txt"), options: .atomic)
        try await waitFor { index.fileCount == 2 }
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        #expect(model.renamingPath == original.path && model.renameDraft == "draft.txt")
        #expect(editor(host) === field && field.stringValue == "draft.txt")
        #expect(field.currentEditor() === text && text.selectedRange() == insertion)
        #expect(model.rows.count == 1 && model.selection == 0)
        model.cancelRename()
        try await waitFor { model.rows.count == 2 && model.selection == 1 }
        #expect(model.selectedResult?.path == original.path)
    }

    @Test(arguments: [true, false])
    func reusedFileLineUpdatesInitialsAndClearsOldHighlights(_ expanded: Bool) async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = FileIndex(mainRoots: [], externalRoots: { [] }, recentFolders: [], driveCache: nil)
        let content = ContentIndex(directory: directory)
        let model = FileSearchModel(index: index, contentIndex: content)
        model.isShown = true
        model.prepareForShow(openExpanded: expanded, triggersFocus: false)
        model.scope = .files
        let host = NSHostingView(rootView: FileSearchView(model: model, index: index, contentIndex: content))
        host.sizingOptions = []
        let window = FileSearchPanel()
        window.setFrame(NSRect(x: -4000, y: 0, width: expanded ? 880 : 420, height: 560), display: false)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil); model.isShown = false }

        func line(in view: NSView) -> FileResultLineView? {
            if let line = view as? FileResultLineView { return line }
            for child in view.subviews {
                if let item = line(in: child) { return item }
            }
            return nil
        }
        var firstLine: FileResultLineView?
        let name = "📁年度报价.xlsx"
        for (query, filename, match) in [("nd", name, "年度"), ("bj", name, "报价"), ("jh", "项目计划.pdf", "计划")] {
            let result = FileSearchResult(path: "/Samples/" + filename, name: filename, isDirectory: false, score: 1)
            model.showPreview(query: query, results: [result])
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            let item = try #require(line(in: host))
            if let firstLine, filename == name { #expect(item === firstLine) }
            if firstLine == nil { firstLine = item }
            #expect(item.hitTest(NSPoint(x: item.frame.midX, y: item.frame.midY)) == nil)
            #expect(item.title.string == filename)
            #expect(item.bounds.height == (expanded ? FileSearchView.expandedRowHeight : FileSearchView.rowHeight))
            if !expanded {
                let button = try #require(model.buttonFrames[.init(path: result.path, button: .reveal)])
                let textFrame = item.convert(item.bounds, to: host)
                #expect(textFrame.width > 0 && textFrame.maxX < button.minX)
            }
            var marked: [NSRange] = []
            item.title.enumerateAttribute(.font, in: NSRange(location: 0, length: item.title.length)) { font, range, _ in
                if (font as? NSFont) == NSFont.systemFont(ofSize: 14, weight: .semibold) { marked.append(range) }
            }
            #expect(marked == [(filename as NSString).range(of: match)])
        }
    }

    @Test func duplicateFileNamesShowDistinguishingFolders() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = FileSearchModel(index: FileIndex(mainRoots: []), contentIndex: ContentIndex(directory: directory))
        let paths = ["/Projects/甲/交付/封面.png", "/Projects/乙/交付/封面.png", "/交付/封面.png",
                     "/Projects/归档/封面.png", "/Projects/乙/交付/报价.pdf"]
        let files = paths.map { FileSearchResult(path: $0, name: ($0 as NSString).lastPathComponent, isDirectory: false, score: 1) }
        model.showPreview(query: "封", results: files)
        #expect(model.duplicateFolderLabels == [paths[0]: "甲/交付", paths[1]: "乙/交付", paths[2]: "/交付", paths[3]: "归档"])
        model.showPreview(query: "甲", results: [files[0]])
        #expect(model.duplicateFolderLabels.isEmpty)
    }

    @Test func resultMenuShortcutsUseTheSelectedFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = FileSearchModel(index: FileIndex(mainRoots: []), contentIndex: ContentIndex(directory: directory))
        let first = FileSearchResult(path: "/tmp/first.txt", name: "first.txt", isDirectory: false, score: 2)
        let second = FileSearchResult(path: "/tmp/second.txt", name: "second.txt", isDirectory: false, score: 1)
        model.showPreview(query: "txt", results: [first, second])
        model.selection = 1
        var menus: [NSMenu] = []
        model.onShowResultMenu = { [weak model] in
            if let menu = model?.contextMenuForSelection() { menus.append(menu) }
        }
        var copied: [String] = []
        model.onAction = { result, action in
            if case .copyPath = action { copied.append(result.path) }
        }

        func press(_ modifiers: NSEvent.ModifierFlags, repeatKey: Bool = false) throws -> Bool {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                                      timestamp: 0, windowNumber: 0, context: nil, characters: "o",
                                                      charactersIgnoringModifiers: "o", isARepeat: repeatKey, keyCode: KeyCode.o))
            return model.handlePanelKey(event)
        }
        #expect(try press(.control))
        #expect(try press(.command))
        #expect(try press(.command, repeatKey: true))
        #expect(try !press([.command, .shift]))
        #expect(menus.count == 2)
        let copy = try #require(menus.first?.item(withTitle: L("复制路径")))
        let action = try #require(copy.action)
        #expect(NSApplication.shared.sendAction(action, to: copy.target, from: copy))
        #expect(copied == [second.path])
        #expect(model.selection == 1)
        #expect(model.query == "txt")

        model.showPreview(query: "missing", results: [])
        #expect(try press(.control))
        #expect(menus.count == 2)
    }

    @Test func draggedPositionKeepsThePanelReachableAndRestoresTheCompactAnchor() throws {
        let inUse = CGRect(x: -1024, y: 24, width: 1024, height: 704)
        let position = FileSearchWindowPosition(point: CGPoint(x: -390, y: 402))
        let reopened = try JSONDecoder().decode(FileSearchWindowPosition.self, from: JSONEncoder().encode(position))
        #expect(reopened.isOn(inUse))
        #expect(!reopened.isOn(CGRect(x: 0, y: 0, width: 1440, height: 900)))
        let expanded = reopened.frame(size: CGSize(width: 920, height: 600), in: inUse)
        #expect(inUse.contains(expanded))
        #expect(expanded.minY == inUse.minY)
        let compact = reopened.frame(size: CGSize(width: 640, height: 80), in: inUse)
        #expect(compact.midX == position.point.x && compact.maxY == position.point.y)
    }

    @Test func resizingKeepsTheTopLeftAnchorAndClampsToTheDisplay() throws {
        let workArea = CGRect(x: 0, y: 0, width: 1440, height: 860)
        let frame = CGRect(x: 250, y: 180, width: 920, height: 600)
        let larger = FileSearchExpandedGeometry.resizedFrame(frame, by: CGSize(width: 450, height: -400), in: workArea)
        #expect(larger == CGRect(x: 250, y: 0, width: 1190, height: 780))
        let smaller = FileSearchExpandedGeometry.resizedFrame(frame, by: CGSize(width: -850, height: 515), in: workArea)
        #expect(smaller == CGRect(x: 250, y: 470, width: 420, height: 310))
        let saved = FileSearchExpandedGeometry(position: .init(frame: smaller), size: smaller.size)
        let decoded = try JSONDecoder().decode(FileSearchExpandedGeometry.self, from: JSONEncoder().encode(saved))
        #expect(decoded.position.frame(size: decoded.size, in: workArea) == smaller)
    }

    @Test func dragMovesTheNativePanelAndCommitsItsPositionOnceAtMouseUp() throws {
        _ = NSApplication.shared
        let panel = FileSearchPanel()
        let initial = panel.frame.origin
        var moves: [Bool] = []
        var releases = 0
        panel.onHandleDragEnded = { moves.append($0) }
        let start = NSPoint(x: 200, y: 30)
        panel.beginHandleDrag(at: panel.convertPoint(toScreen: start)) { releases += 1 }
        func mouseEvent(_ type: NSEvent.EventType, location: NSPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                           windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        panel.sendEvent(try mouseEvent(.leftMouseDragged, location: NSPoint(x: 280, y: 65)))
        #expect(panel.isDraggingFromHandle)
        #expect(panel.frame.origin == NSPoint(x: initial.x + 80, y: initial.y + 35))
        #expect(moves.isEmpty)
        #expect(releases == 0)
        panel.sendEvent(try mouseEvent(.leftMouseUp, location: start))
        panel.endHandleDrag()
        #expect(!panel.isDraggingFromHandle)
        #expect(moves == [true])
        #expect(releases == 1)
    }

    @Test(arguments: [CGFloat(640), CGFloat(420)], [false, true])
    func firstResultStaysBelowSearchWhenPanelExpands(_ width: CGFloat, _ dark: Bool) async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = FileSearchModel(index: FileIndex.shared, contentIndex: ContentIndex(directory: directory), pinDefaults: nil)
        let view = FileSearchView(model: model, index: FileIndex.shared, contentIndex: ContentIndex.shared)
            .environment(\.sizeCategory, width < 500 ? .accessibilityExtraExtraExtraLarge : .large)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: width, height: 80)
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: width, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        defer { window.orderOut(nil) }
        window.orderFrontRegardless()
        let results = (0..<20).map { FileSearchResult(path: "/tmp/sample-\($0).txt", name: "sample-\($0).txt", isDirectory: false, score: 1) }
        try await Task.sleep(for: .milliseconds(100))
        model.showPreview(query: "sample", results: results)
        // Results arrive while the native window still has its collapsed height.
        try await Task.sleep(for: .milliseconds(100))
        let fullHeight = FileSearchView.height(resultCount: results.count, hasSectionHeader: false,
                                               showsStatus: false, typeAreaHeight: model.compactLayout.visible.fileTypes)
        window.setContentSize(NSSize(width: width, height: fullHeight))
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
        }
        try await Task.sleep(for: .milliseconds(100))
        try checkFirstRow(model, phase: "expanded")
        model.selection = results.count - 1
        try await Task.sleep(for: .milliseconds(100))
        model.selection = 0
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        try checkFirstRow(model, phase: "returned to first")
        window.setContentSize(NSSize(width: width, height: 260))
        host.layoutSubtreeIfNeeded()
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) { host.cacheDisplay(in: host.bounds, to: rep) }
        try await Task.sleep(for: .milliseconds(150))
        try checkFirstRow(model, phase: "compact height")
    }

    private func checkFirstRow(_ model: FileSearchModel, phase: String) throws {
        let button = try #require(model.buttonFrames[.init(path: "/tmp/sample-0.txt", button: .copy)])
        // The 22pt button is centered in a 46pt row; check the entire row.
        let top = button.minY - (FileSearchView.rowHeight - button.height) / 2
        let header = FileSearchView.compactHeaderHeight(inFolder: model.folder != nil, typeAreaHeight: model.compactLayout.visible.fileTypes)
        #expect(top >= FileSearchView.margin + header + FileSearchView.gap, "\(phase)")
    }

    @Test(arguments: [CGFloat(920), CGFloat(420)], [false, true])
    func selectedResultRemainsVisibleAfterCollapsingTheSearchPanel(_ width: CGFloat, _ dark: Bool) async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for number in 1...67 {
            try Data(count: number * 1500).write(to: directory.appendingPathComponent("report-\(number).pdf"))
        }
        let index = FileIndex(mainRoots: [])
        let contentIndex = ContentIndex(directory: directory.appendingPathComponent("db"))
        let model = FileSearchModel(index: index, contentIndex: contentIndex)
        model.isShown = true
        model.toggleExpanded()
        model.setFilterFolder(directory.path)
        model.panelOptions = FileSearchOptions(kind: .pdf, modified: .week, size: .underMB, order: .largest)
        #expect(model.saveFilters(named: "本周的项目 PDF"))
        model.query = "report"
        let view = FileSearchView(model: model, index: index, contentIndex: contentIndex)
            .environment(\.sizeCategory, width < 500 ? .accessibilityExtraExtraExtraLarge : .large)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: width, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        defer { window.orderOut(nil) }
        window.orderFrontRegardless()

        let deadline = ContinuousClock.now + .seconds(4)
        while model.results.count != 60, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.results.count == 60)
        #expect(model.results.first?.name == "report-67.pdf")
        #expect(model.hasMoreResults)
        try await Task.sleep(for: .milliseconds(180))
        host.layoutSubtreeIfNeeded()

        // The native triggers must fill the custom rows, including in the narrow top strip.
        let labels = Set([L("修改时间"), L("大小"), L("目录")])
        func menuButtons(in view: NSView) -> [NSButton] {
            if let button = view as? NSButton, labels.contains(button.accessibilityLabel() ?? "") { return [button] }
            return view.subviews.flatMap { menuButtons(in: $0) }
        }
        let buttons = menuButtons(in: host)
        #expect(buttons.count == labels.count)
        let minimumHeight: CGFloat = width < 500 ? 25 : 28
        #expect(buttons.allSatisfy { $0.bounds.height >= minimumHeight })

        model.selection = model.results.count - 1
        let selectedPath = try #require(model.selectedResult?.path)
        let loaded = ContinuousClock.now + .seconds(3)
        while model.results.count != 67, ContinuousClock.now < loaded { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.results.count == 67)
        #expect(model.selectedResult?.path == selectedPath)
        let shortcut = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .control,
                                                      timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                      characters: "\u{05}", charactersIgnoringModifiers: "e",
                                                      isARepeat: false, keyCode: KeyCode.e))
        #expect(model.handlePanelKey(shortcut))
        #expect(!model.isExpanded)
        window.setContentSize(NSSize(width: min(width, 640), height: 370))
        try await Task.sleep(for: .milliseconds(180))
        host.layoutSubtreeIfNeeded()
        let button = try #require(model.buttonFrames[.init(path: selectedPath, button: .copy)])
        #expect(model.selectedResult?.path == selectedPath)
        #expect(model.query == "report")
        #expect(button.minY > FileSearchView.capsuleHeight + FileSearchView.margin + FileSearchView.gap)
        #expect(button.maxY < host.bounds.height - 36)

    }

    @Test(arguments: [true, false])
    func numberShortcutsFollowTheVisibleFilesAfterScrolling(_ expanded: Bool) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = FileIndex(mainRoots: [])
        let content = ContentIndex(directory: root)
        let model = FileSearchModel(index: index, contentIndex: content)
        let shortcuts = FileSearchQuickOpen()
        model.prepareForShow(openExpanded: expanded)
        model.isShown = true
        model.showsPanelFilters = false
        let results = (0..<36).map {
            FileSearchResult(path: "/example/sample-\($0).txt", name: "sample-\($0).txt", isDirectory: false, score: 1)
        }
        model.showPreview(query: "sample", results: results)
        var opened: [String] = []
        model.onAction = { file, action in
            if case .open = action { opened.append(file.path) }
        }
        let host = NSHostingView(rootView: FileSearchView(model: model, index: index, contentIndex: content))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 640, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { shortcuts.hide(); model.isShown = false; window.orderOut(nil) }
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(180))
        host.layoutSubtreeIfNeeded()

        func press(_ flags: NSEvent.ModifierFlags, repeated: Bool = false) throws -> Bool {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                                      windowNumber: window.windowNumber, context: nil, characters: "2",
                                                      charactersIgnoringModifiers: "2", isARepeat: repeated, keyCode: KeyCode.two))
            return shortcuts.handle(event, in: host, model: model)
        }
        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, (scroll.documentView?.bounds.height ?? 0) > 950 { return scroll }
            for child in view.subviews {
                if let scroll = scrollView(in: child) { return scroll }
            }
            return nil
        }

        shortcuts.show(in: host, model: model)
        #expect(shortcuts.targets.first?.position == 0)
        #expect((3...9).contains(shortcuts.targets.count))
        #expect(try !press(.command))
        #expect(try !press([.option, .shift]))
        #expect(try press(.option, repeated: true))
        #expect(opened.isEmpty)
        let scroll = try #require(scrollView(in: host))
        let height = expanded ? FileSearchView.expandedRowHeight : FileSearchView.rowHeight
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 3 * height + 14))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await Task.sleep(for: .milliseconds(180))
        #expect(shortcuts.targets.first?.position == 4)
        #expect(try press(.option))
        #expect(opened == [results[5].path])
        #expect(model.selection == 5)
        #expect(shortcuts.targets.isEmpty)

        // 菜单期间可能错过松键事件。未显示编号的第一次按键只恢复提示。
        shortcuts.show(in: host, model: model)
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: NSMenu())
        #expect(shortcuts.targets.isEmpty)
        #expect(try press(.option))
        #expect(opened.count == 1)
        #expect(!shortcuts.targets.isEmpty)

        let replacements = (0..<36).map {
            FileSearchResult(path: "/example/fresh-\($0).txt", name: "fresh-\($0).txt", isDirectory: false, score: 1)
        }
        model.showPreview(query: "fresh", results: replacements)
        try await Task.sleep(for: .milliseconds(180))
        let first = try #require(shortcuts.targets.first)
        #expect(first.path == replacements[first.position].path)
        model.query = "changed query"
        _ = try press(.option)
        #expect(opened.count == 1)
        model.isShown = false
        #expect(try !press(.option))
    }

    @Test func galleryOnlyLoadsMoreWhenNearTheEnd() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<215 { try Data().write(to: root.appendingPathComponent("album-\(i).txt")) }
        let index = FileIndex(mainRoots: [], externalRoots: { [] }, recentFolders: [], driveCache: nil)
        let content = ContentIndex(directory: root.appendingPathComponent("content"))
        let model = FileSearchModel(index: index, contentIndex: content)
        model.isShown = true
        model.prepareForShow(openExpanded: true)
        model.showsPanelFilters = false
        model.setFilterFolder(root.path)
        model.query = "album"
        model.expandedViewMode = .gallery
        let host = NSHostingView(rootView: FileSearchView(model: model, index: index, contentIndex: content))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 880, height: 560),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { model.isShown = false; window.orderOut(nil) }
        window.orderFrontRegardless()
        let start = ContinuousClock.now + .seconds(4)
        while model.rows.isEmpty, ContinuousClock.now < start { try await Task.sleep(for: .milliseconds(15)) }
        try await Task.sleep(for: .milliseconds(350))
        host.layoutSubtreeIfNeeded()
        try #require(model.rows.count == 60 && model.hasMoreResults && !model.isLoadingResults)
        func grid(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, (scroll.documentView?.bounds.height ?? 0) > 950 { return scroll }
            for child in view.subviews {
                if let scroll = grid(in: child) { return scroll }
            }
            return nil
        }
        let scroll = try #require(grid(in: host))
        let doc = try #require(scroll.documentView)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: doc.bounds.height - scroll.contentView.bounds.height))
        scroll.reflectScrolledClipView(scroll.contentView)
        let end = ContinuousClock.now + .seconds(3)
        while model.rows.count == 60, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(150))
        #expect(model.rows.count == 120)
        model.approachLastRow()
        model.isShown = false
        try await Task.sleep(for: .milliseconds(90))
        #expect(model.rows.count == 120 && !model.isLoadingResults)
    }
}
