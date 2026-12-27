// SPDX-License-Identifier: MIT

import AppKit
import Testing
@testable import MacShun

@MainActor
@Suite("剪贴板图片文字与贴图")
struct ClipboardImageTests {
    private func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("pin-test-" + UUID().uuidString)
    }

    /// 在隔离的剪贴板中生成测试图，走 ClipboardWatcher 正常的记录入口。
    private func sample(_ text: String, on board: NSPasteboard) throws -> ClipboardCapture {
        _ = NSApplication.shared
        let ctx = try #require(CGContext(data: nil, width: 800, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 120))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        (text as NSString).draw(at: CGPoint(x: 25, y: 31),
                                withAttributes: [.font: NSFont.systemFont(ofSize: 42), .foregroundColor: NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        let image = try #require(ctx.makeImage())
        let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        board.clearContents()
        board.setData(png, forType: .png)
        return try #require(ClipboardWatcher.capture(from: board, recordImages: true))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        try #require(condition())
    }

    @Test func finderFileReferencesRoundTripInOrderWithoutCopyingContents() async throws {
        _ = NSApplication.shared
        let dir = folder()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let first = dir.appendingPathComponent("装配.step")
        let second = dir.appendingPathComponent("notes.txt")
        try Data("part".utf8).write(to: first)
        try Data("notes".utf8).write(to: second)
        let urls = [first, second].map(\.standardizedFileURL)

        #expect(board.writeObjects(urls.map { $0 as NSURL }))
        let capture = try #require(ClipboardWatcher.capture(from: board, recordImages: false))
        #expect(capture.kind == .files && capture.fileURLs == urls)
        let history = dir.appendingPathComponent("history")
        let store = ClipboardStore(directory: history)
        store.add(capture, maxItems: 10)
        store.saveNow()
        let reopened = ClipboardStore(directory: history)
        let item = try #require(reopened.search("zp", filter: .files).first)
        #expect(item.fileURLs == urls)
        #expect(reopened.search("notes", filter: .text).isEmpty)

        board.clearContents()
        board.setString("keep until files are ready", forType: .string)
        let controller = ClipboardController(configStore: ConfigStore(), store: reopened, pasteboard: board)
        controller.paste(item)
        try await waitUntil {
            let restored = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
            return restored?.map(\.standardizedFileURL) == urls
        }
        #expect(await ClipboardController.filesAvailable(urls))
        try FileManager.default.removeItem(at: second)
        #expect(await !ClipboardController.filesAvailable(urls))
    }

    @Test func tiffIsImmediatelyPasteableAndMergesWithAnExistingPNGAtCapacity() async throws {
        let dir = folder(), board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: dir) }
        let sample = try sample("archive", on: board)
        let tiff = try #require(sample.png.flatMap { NSBitmapImageRep(data: $0)?.tiffRepresentation })
        let oldPNG = try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
        let store = ClipboardStore(directory: dir)
        store.add(.init(kind: .text, text: "older", fingerprint: "older"), maxItems: 2)
        var old = sample
        old.png = oldPNG
        old.fingerprint = ClipboardStore.fingerprint([Data("image".utf8), oldPNG])
        store.add(old, maxItems: 2)
        let originalID = try #require(store.sortedItems.first?.id)
        board.clearContents()
        board.setData(tiff, forType: .tiff)
        let capture = try #require(ClipboardWatcher.capture(from: board, recordImages: true))
        store.add(capture, maxItems: 2)
        let staged = try #require(store.sortedItems.first)
        #expect(store.sortedItems.count == 2 && staged.imageFile?.hasSuffix(".tiff") == true)
        let model = ClipboardPanelModel(store: store, pasteboard: board)
        model.prepareForShow()
        let controller = ClipboardController(configStore: ConfigStore(), store: store, pasteboard: board)
        controller.paste(staged)
        #expect(board.data(forType: .tiff) == tiff && board.data(forType: .png) == oldPNG)
        try await waitUntil { store.items.count == 2 && store.sortedItems.first?.tiffFingerprint == capture.fingerprint }
        model.refresh(keepingSelection: true)
        #expect(model.selectedItem?.id == originalID)
        #expect(store.sortedItems.last?.text == "older")
        store.add(capture, maxItems: 2)
        #expect(store.items.count == 2 && store.sortedItems.first?.id == originalID)
        store.saveNow()
        let reopened = ClipboardStore(directory: dir)
        reopened.add(capture, maxItems: 2)
        #expect(reopened.sortedItems.first?.id == originalID && reopened.items.count == 2)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("blobs").path)
        #expect(files == [originalID.uuidString + ".png"])
    }

    @Test func queuedTIFFSurvivesRestartAndDeletionWithoutReordering() async throws {
        let live = folder(), saved = folder(), board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: live)
            try? FileManager.default.removeItem(at: saved)
        }
        let picture = try sample("queued", on: board)
        let tiff = try #require(picture.png.flatMap { NSBitmapImageRep(data: $0)?.tiffRepresentation })
        board.clearContents()
        board.setData(tiff, forType: .tiff)
        let capture = try #require(ClipboardWatcher.capture(from: board, recordImages: true))
        let store = ClipboardStore(directory: live)
        let date = Date(timeIntervalSince1970: 1000)
        store.add(capture, maxItems: 5, now: date)
        store.add(.init(kind: .text, text: "later", fingerprint: "later"), maxItems: 5, now: date.addingTimeInterval(0.1))
        let ids = store.sortedItems.map(\.id)
        store.saveNow()
        try FileManager.default.copyItem(at: live, to: saved)
        store.clearUnpinned()
        let reopened = ClipboardStore(directory: saved)
        #expect(reopened.sortedItems.map(\.id) == ids)
        try await waitUntil { reopened.items.contains { $0.tiffFingerprint == capture.fingerprint } }
        reopened.saveNow()
        #expect(ClipboardStore(directory: saved).sortedItems.map(\.id) == ids)
        #expect(store.items.isEmpty)
        let files = try FileManager.default.contentsOfDirectory(atPath: live.appendingPathComponent("blobs").path)
        #expect(files.isEmpty)
    }

    @Test func oldAndNewImagesUseLocalOCRAndSurviveReload() async throws {
        let dir = folder()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: dir) }
        let first = try sample("项目进度  ENGINE 742", on: board)
        let old = ClipboardStore(directory: dir)
        old.add(first, maxItems: 20)
        old.saveNow()
        let store = ClipboardStore(directory: dir)
        let firstID = try #require(store.items.first?.id)
        #expect(store.items.first?.imageText == nil)
        let model = ClipboardPanelModel(store: store)
        model.query = "engine 742"
        #expect(model.results.isEmpty)
        store.setImageRecognition(enabled: true)
        try await waitUntil { model.results.first?.id == firstID }
        #expect(store.search("项目").first?.id == firstID)
        #expect(store.search("xmjd").first?.id == firstID)
        #expect(model.selectedItem?.kind == .image && model.selectedItem?.text == nil)
        let fresh = try sample("HARBOUR 519", on: board)
        store.add(fresh, maxItems: 20)
        try await waitUntil { store.search("harbour").count == 1 }
        store.add(first, maxItems: 20)
        #expect(store.items.count == 2)
        store.saveNow()
        let rereads = Locked(0)
        let reopened = ClipboardStore(directory: dir) { _ in rereads.update { $0 += 1 }; return "" }
        reopened.setImageRecognition(enabled: true)
        #expect(reopened.search("engine").first?.id == firstID)
        #expect(reopened.search("519").first?.kind == .image)
        #expect(rereads.get() == 0)
    }

    @Test func removalWhileRecognizingDoesNotReviveAResult() async throws {
        let dir = folder(), board = NSPasteboard.withUniqueName()
        let started = Locked(false), calls = Locked(0)
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); board.releaseGlobally(); try? FileManager.default.removeItem(at: dir) }
        let store = ClipboardStore(directory: dir) { _ in
            if calls.update({ $0 += 1; return $0 }) == 1 {
                started.set(true)
                _ = gate.wait(timeout: .now() + 10)
                return "deleted text"
            }
            return ""
        }
        store.setImageRecognition(enabled: true)
        store.add(try sample("A", on: board), maxItems: 3)
        try await waitUntil { started.get() }
        store.clearUnpinned()
        let blank = try sample("", on: board)
        store.add(blank, maxItems: 3)
        gate.signal()
        try await waitUntil { store.items.first?.imageText == "" }
        store.add(blank, maxItems: 3)
        #expect(store.search("deleted").isEmpty && calls.get() == 2)
        #expect(store.items.count == 1)
    }

    @Test func copyTextSharesIndexingAndPreservesNewerClipboardContents() async throws {
        let dir = folder(), board = NSPasteboard.withUniqueName()
        let calls = Locked(0), gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); board.releaseGlobally(); try? FileManager.default.removeItem(at: dir) }
        let store = ClipboardStore(directory: dir) { _ in
            calls.update { $0 += 1 }
            _ = gate.wait(timeout: .now() + 8)
            return "indexed"
        }
        store.setImageRecognition(enabled: true)
        store.add(try sample("indexed", on: board), maxItems: 3)
        try await waitUntil { calls.get() == 1 }
        let item = try #require(store.items.first)
        let model = ClipboardPanelModel(store: store)
        model.copyImageText(item, to: board)
        board.clearContents()
        board.setString("later copy", forType: .string)
        gate.signal()
        try await waitUntil { model.copyFeedback == L("剪贴板已更改，请重新取字") }
        #expect(board.string(forType: .string) == "later copy")
        model.copyImageText(item, to: board)
        try await waitUntil { board.string(forType: .string) == "indexed" }
        #expect(calls.get() == 1)
    }

    @Test func explicitlyCopyingAnEmptyImageKeepsTheClipboard() async throws {
        let dir = folder(), board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: dir) }
        let store = ClipboardStore(directory: dir) { _ in "" }
        store.add(try sample("", on: board), maxItems: 3)
        let item = try #require(store.items.first)
        let model = ClipboardPanelModel(store: store)
        let count = board.changeCount
        model.copyImageText(item, to: board)
        try await waitUntil { model.copyFeedback == L("图片里没有可复制的文字") }
        #expect(board.changeCount == count && board.data(forType: .png) != nil)
        #expect(store.items.first?.imageText == nil)
    }

    @Test func floatingCopiesFullImageRegardlessOfAppearance() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let capture = try sample("Reference", on: board)
        let picture = try #require(PinPicture.read(board))
        let manager = ScreenPins()
        defer { manager.closeAll() }
        let first = try #require(manager.show(picture, at: CGRect(x: 180, y: 200, width: 400, height: 60), pasteboard: board))
        let second = try #require(manager.show(picture, pasteboard: board))
        #expect(first.frame.size == CGSize(width: 400, height: 60))
        #expect(first.level == .floating && first.isVisible && second.isVisible)
        let anchor = CGPoint(x: first.frame.midX, y: first.frame.midY)
        first.scale(to: 1.5, around: anchor)
        #expect(first.frame.midX == anchor.x && first.frame.midY == anchor.y)
        #expect(first.frame.size == CGSize(width: 600, height: 90))
        first.adjustOpacity(-0.45)
        #expect(abs(first.alphaValue - 0.55) < 0.01)
        board.clearContents()
        board.setString("prior", forType: .string)
        #expect(PinPicture.read(board) == nil)
        first.copyPicture()
        #expect(board.data(forType: .png) == capture.png)
        #expect(PinPicture.read(board)?.pixels == CGSize(width: 800, height: 120))
        first.setContentSize(CGSize(width: 94, height: 64))
        let surface = try #require(first.contentView)
        let enter = try #require(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [],
            timestamp: 1, windowNumber: first.windowNumber, context: nil, eventNumber: 1, trackingNumber: 0, userData: nil))
        surface.mouseEntered(with: enter)
        first.adjustOpacity(0)
        surface.layoutSubtreeIfNeeded()
        let close = try #require(surface.subviews.compactMap { $0 as? NSButton }.first)
        let badge = try #require(surface.subviews.compactMap { $0 as? NSTextField }.first)
        #expect(!close.isHidden && !badge.isHidden && !close.frame.intersects(badge.frame))
        #expect(surface.bounds.contains(close.frame) && surface.bounds.contains(badge.frame))
        let number = first.windowNumber
        try close.sendTestClick()
        #expect(manager.windows.count == 1 && manager.windows.first === second && ScreenPins.frames.get()[number] == nil)
        manager.closeAll()
        #expect(manager.windows.isEmpty)
    }
}
