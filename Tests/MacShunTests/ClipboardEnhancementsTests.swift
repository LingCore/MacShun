// SPDX-License-Identifier: MIT

import AppKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import MacShun

@Suite("剪贴板增强功能")
@MainActor
struct ClipboardEnhancementsTests {
    private func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("MacShunClipEnhTests-\(UUID().uuidString)", isDirectory: true)
    }

    private func text(_ s: String, sourceApp: String? = nil, extras: [String: Data] = [:]) -> ClipboardCapture {
        ClipboardCapture(
            kind: .text, text: s, extras: extras,
            fingerprint: ClipboardStore.fingerprint([Data("text".utf8), Data(s.utf8)]),
            sourceApp: sourceApp
        )
    }

    private func makeAnimatedGIF() throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 2, nil) else {
            throw NSError(domain: "Test", code: 1)
        }
        let gifProps: [CFString: Any] = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]]
        CGImageDestinationSetProperties(dest, gifProps as CFDictionary)
        let frameProps: [CFString: Any] = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]]
        for color in [NSColor.red, NSColor.blue] {
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            )!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            color.setFill()
            NSBezierPath(rect: NSRect(x: 0, y: 0, width: 8, height: 8)).fill()
            NSGraphicsContext.restoreGraphicsState()
            let cg = try #require(rep.cgImage)
            CGImageDestinationAddImage(dest, cg, frameProps as CFDictionary)
        }
        #expect(CGImageDestinationFinalize(dest))
        return data as Data
    }

    // MARK: - 颜色识别与格式转换

    @Test func colorParsingAndNotations() throws {
        let hex3 = try #require(ClipboardColorInfo.parse("#F80"))
        #expect(hex3.hexString == "#FF8800")
        #expect(hex3.rgbString == "rgb(255, 136, 0)")
        #expect(!hex3.isTranslucent)
        #expect(hex3.notations.map(\.label) == ["HEX", "RGB", "HSL"])

        let hex8 = try #require(ClipboardColorInfo.parse("#ff880080;"))
        #expect(hex8.isTranslucent)
        #expect(hex8.hexString == "#FF880080")
        #expect(hex8.argbHexString == "#80FF8800")
        #expect(hex8.notations.map(\.label) == ["HEX", "RGB", "HSL", "ARGB"])

        let rgb = try #require(ClipboardColorInfo.parse("rgb(255 136 0 / 50%)"))
        #expect(rgb.isTranslucent)
        #expect(rgb.rgbString == "rgba(255, 136, 0, 0.5)")

        let hsl = try #require(ClipboardColorInfo.parse("hsl(0, 100%, 50%)"))
        #expect(hsl.hexString == "#FF0000")
        #expect(hsl.hslString == "hsl(0, 100%, 50%)")

        #expect(ClipboardColorInfo.parse("hello #ff8800") == nil)
        #expect(ClipboardColorInfo.parse("rgb(300, 0, 0)") == nil)
        #expect(ClipboardColorInfo.parse("#12345") == nil)
    }

    // MARK: - 撤销删除

    @Test func undoRestoresDeletedItemsImagesAndGroups() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ClipboardStore(directory: dir)

        var imgCapture = ClipboardCapture(kind: .image, png: Data([0x89, 0x50, 0x4E, 0x47, 1, 2]), fingerprint: "img-undo")
        imgCapture.imageSize = CGSize(width: 10, height: 10)
        store.add(imgCapture, maxItems: 10)
        store.add(text("Rich", extras: ["public.rtf": Data("{\\rtf1 ok}".utf8)]), maxItems: 10)
        store.add(text("Plain"), maxItems: 10)

        let imgItem = try #require(store.items.first { $0.kind == .image })
        let imgURL = try #require(store.imageURL(for: imgItem))
        #expect(FileManager.default.fileExists(atPath: imgURL.path))

        // 删除后磁盘文件立刻移除，但撤销能完整恢复条目和图片文件。
        store.delete(imgItem.id)
        #expect(!FileManager.default.fileExists(atPath: imgURL.path))
        #expect(store.canUndo)
        #expect(store.undo() == 1)
        #expect(FileManager.default.fileExists(atPath: imgURL.path))
        #expect(store.items.contains { $0.id == imgItem.id })

        // 清空未固定也支持一键撤销。
        let grp = try #require(store.addGroup("常用"))
        let plain = try #require(store.items.first { $0.text == "Plain" })
        store.setGroup(grp.id, for: [plain.id])
        store.clearUnpinned()
        #expect(store.items.map(\.id) == [plain.id])
        #expect(store.undo() == 2)
        #expect(store.items.count == 3)
        let rich = try #require(store.items.first { $0.text == "Rich" })
        #expect(store.extraData(for: rich)["public.rtf"] == Data("{\\rtf1 ok}".utf8))

        // 删除分组（连带条目）后撤销也能恢复分组与条目。
        store.deleteGroup(grp.id, deleteItems: true)
        #expect(store.groups.isEmpty)
        #expect(store.items.count == 2)
        #expect(store.undo() == 1)
        #expect(store.groups.count == 1)
        #expect(store.items.count == 3)
        store.saveNow()
    }

    // MARK: - 自定义分组、保护与手动排序

    @Test func groupsProtectItemsAndSupportReorderingAndPersistence() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ClipboardStore(directory: dir)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let g1 = try #require(store.addGroup("话术"))
        let g2 = try #require(store.addGroup("话术"))
        #expect(g2.name == "话术 2")
        store.renameGroup(g2.id, to: "SQL")
        #expect(store.group(for: g2.id)?.name == "SQL")

        store.add(text("第一句"), maxItems: 2, now: t0)
        store.add(text("第二句"), maxItems: 2, now: t0.addingTimeInterval(1))
        let firstID = try #require(store.items.first { $0.text == "第一句" }?.id)
        let secondID = try #require(store.items.first { $0.text == "第二句" }?.id)
        store.setGroup(g1.id, for: [firstID, secondID])

        // 超过 maxItems 与 maxDays，分组条目依然保留。
        for i in 1...5 {
            store.add(text("临时\(i)"), maxItems: 2, maxDays: 7, now: t0.addingTimeInterval(Double(i + 20) * 86_400))
        }
        #expect(store.itemCount(inGroup: g1.id) == 2)
        let groupBefore = store.search("", groupID: g1.id)
        #expect(groupBefore.count == 2)
        #expect(store.moveItem(groupBefore[0].id, delta: 1, groupID: g1.id))
        let groupAfter = store.search("", groupID: g1.id)
        #expect(groupAfter.map(\.id) == [groupBefore[1].id, groupBefore[0].id])

        store.saveNow()
        let reloaded = ClipboardStore(directory: dir)
        #expect(reloaded.groups.map(\.name) == ["话术", "SQL"])
        #expect(reloaded.search("", groupID: g1.id).map(\.id) == groupAfter.map(\.id))
        reloaded.saveNow()
    }

    // MARK: - 就地修改文字、遮住内容、彩色备注与 @来源搜索

    @Test func inlineTextEditMaskingColoredNotesAndAtSourceSearch() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ClipboardStore(directory: dir)

        store.add(text("旧文案", sourceApp: "com.apple.Notes", extras: ["public.html": Data("<b>旧</b>".utf8)]), maxItems: 10)
        store.add(text("另一条", sourceApp: "com.apple.TextEdit"), maxItems: 10)
        let item = try #require(store.items.first { $0.text == "旧文案" })
        store.setNote("重要密码", color: .red, for: item.id)

        // 修改文字原地更新，清除富文本附件，拒绝空文本或重复文本。
        #expect(store.updateText("   ", for: item.id) == .empty)
        #expect(store.updateText("另一条", for: item.id) == .duplicate)
        #expect(store.updateText("新文案 secret-999", for: item.id) == .updated)
        let edited = try #require(store.items.first { $0.id == item.id })
        #expect(edited.text == "新文案 secret-999")
        #expect(edited.extraFiles.isEmpty)
        #expect(edited.note == "重要密码")
        #expect(edited.noteColor == .red)

        // 遮住后搜索正文匹配不到，但搜索备注仍能命中，且拒绝修改和颜色识别。
        store.toggleMasked(item.id)
        #expect(store.search("secret-999").isEmpty)
        #expect(store.search("zymm").map(\.id) == [item.id])
        #expect(store.updateText("改不了", for: item.id) == .unsupported)
        store.toggleMasked(item.id)
        #expect(store.search("secret-999").map(\.id) == [item.id])

        // @应用名 行内筛选 + 多词 AND 搜索。
        #expect(store.search("@Notes 新文案 999").map(\.id) == [item.id])
        #expect(store.search("@TextEdit 新文案").isEmpty)
        #expect(store.search("@TextEdit 另一条").count == 1)

        // 持久化彩色备注和遮住状态。
        store.setMasked(true, for: [item.id])
        store.saveNow()
        let reloaded = ClipboardStore(directory: dir)
        let loadedItem = try #require(reloaded.items.first { $0.id == item.id })
        #expect(loadedItem.isMasked)
        #expect(loadedItem.noteColor == .red)
        reloaded.setNote("", color: .blue, for: item.id)
        #expect(reloaded.items.first { $0.id == item.id }?.noteColor == nil)
        reloaded.saveNow()
    }

    // MARK: - 保留重复项、保留天数与粘贴后保持原位

    @Test func duplicatesRetentionAndKeepPlaceOnPaste() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ClipboardStore(directory: dir)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // 保留重复项：0.5 秒内防抖合并，超过 0.5 秒单独记录。
        store.add(text("hello"), maxItems: 10, keepDuplicates: true, now: t0)
        store.add(text("hello"), maxItems: 10, keepDuplicates: true, now: t0.addingTimeInterval(0.2))
        #expect(store.items.count == 1)
        store.add(text("hello"), maxItems: 10, keepDuplicates: true, now: t0.addingTimeInterval(1.0))
        #expect(store.items.count == 2)

        // 粘贴后保持位置：顺序不变但写入 lastPasted（且 lastPasted 保护条目不过期）。
        store.add(text("older"), maxItems: 10, now: t0.addingTimeInterval(-10 * 86_400))
        let older = try #require(store.items.first { $0.text == "older" })
        let beforeOrder = store.sortedItems.map(\.id)
        store.markUsed([older.id], keepPlace: true, now: t0.addingTimeInterval(2))
        #expect(store.sortedItems.map(\.id) == beforeOrder)
        #expect(store.items.first { $0.id == older.id }?.lastPasted != nil)

        // maxDays = 7：刚刚粘贴过的 older 不过期，真正 10 天未碰的 stale 会被清理。
        store.add(text("stale"), maxItems: 10, now: t0.addingTimeInterval(-10 * 86_400))
        store.trim(maxItems: 10, maxDays: 7, now: t0.addingTimeInterval(2))
        #expect(store.items.contains { $0.id == older.id })
        #expect(!store.items.contains { $0.text == "stale" })
        store.saveNow()
    }

    // MARK: - 监听器防卡顿、应用黑名单与 GIF 动图

    @Test func watcherExcludesAppsSkipsHeavyRichTextAndCapturesAnimatedGIF() throws {
        let dir = tempDirectory()
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: dir)
        }
        var cfg = ClipboardConfig()
        cfg.excludedApps = ["com.example.secret"]
        let store = ClipboardStore(directory: dir)
        let watcher = ClipboardWatcher(store: store, pasteboard: board, config: { cfg })
        defer { watcher.stop(); store.saveNow() }
        watcher.start()

        // 排除列表里的应用不记录。
        board.clearContents()
        board.setString("top-secret", forType: .string)
        watcher.recordPendingChange(sourceApp: "com.example.secret")
        #expect(store.items.isEmpty)

        // Word 来源和大文本（>64K 字符）跳过 RTF/HTML 富格式。
        let wordItem = NSPasteboardItem()
        wordItem.setString("Word 选区", forType: .string)
        wordItem.setData(Data("{\\rtf1 huge}".utf8), forType: .rtf)
        board.clearContents()
        #expect(board.writeObjects([wordItem]))
        let wordCap = try #require(ClipboardWatcher.capture(from: board, recordImages: true, sourceApp: "com.microsoft.Word"))
        #expect(wordCap.text == "Word 选区")
        #expect(wordCap.extras.isEmpty)

        let longItem = NSPasteboardItem()
        longItem.setString(String(repeating: "x", count: ClipboardWatcher.maxRichTextUTF16 + 10), forType: .string)
        longItem.setData(Data("<b>long</b>".utf8), forType: .html)
        board.clearContents()
        #expect(board.writeObjects([longItem]))
        let longCap = try #require(ClipboardWatcher.capture(from: board, recordImages: true, sourceApp: "com.apple.Safari"))
        #expect(longCap.extras.isEmpty)

        // 动图 GIF 原样捕获并保存为 .gif。
        let gifData = try makeAnimatedGIF()
        #expect(ClipboardImage.isAnimatedGIF(gifData))
        let gifPb = NSPasteboardItem()
        gifPb.setData(gifData, forType: ClipboardWatcher.gifPasteboardType)
        board.clearContents()
        #expect(board.writeObjects([gifPb]))
        let gifCap = try #require(ClipboardWatcher.capture(from: board, recordImages: true, sourceApp: "com.apple.Safari"))
        #expect(gifCap.kind == .image)
        #expect(gifCap.gif == gifData)
        store.add(gifCap, maxItems: 10)
        let storedGIF = try #require(store.items.first)
        #expect(storedGIF.isAnimatedImage)
        #expect(store.imageURL(for: storedGIF)?.pathExtension == "gif")
    }

    // MARK: - 图片文件归类、导出为文件与备份还原

    @Test func smartFileExportAndBackupRestore() throws {
        let dir = tempDirectory()
        let exportDir = tempDirectory()
        let zipURL = FileManager.default.temporaryDirectory.appendingPathComponent("MacShunBackupTest-\(UUID().uuidString).zip")
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: exportDir)
            try? FileManager.default.removeItem(at: zipURL)
        }

        // 智能文件类型识别。
        #expect(ClipboardFileExport.detectTextKind(#"{"a":1}"#) == .json)
        #expect(ClipboardFileExport.detectTextKind("name\tage\nAlice\t30") == .table)
        #expect(ClipboardFileExport.detectTextKind("<!DOCTYPE html><html><title>示例页</title></html>") == .web)
        #expect(ClipboardFileExport.htmlTitle(in: "<html><head><title>A &amp; B</title></head></html>") == "A & B")
        #expect(ClipboardFileExport.detectTextKind("#!/usr/bin/env python3\nprint(1)") == .python)
        #expect(ClipboardFileExport.detectTextKind("#!/bin/zsh\necho hi") == .shell)
        #expect(ClipboardFileExport.detectTextKind("https://example.com", isWebLink: true) == .link)

        let csv = String(decoding: ClipboardFileExport.csvData(fromTabText: "a\tb,c\n1\t\"hi\""), as: UTF8.self)
        #expect(csv.hasPrefix("\u{FEFF}"))
        #expect(csv.contains("\"b,c\""))
        #expect(csv.contains("\"\"\"hi\"\"\""))

        // 写入导出文件（重名自动递增编号）。
        let store = ClipboardStore(directory: dir)
        store.add(text("第一行标题\n正文内容"), maxItems: 10)
        store.add(text("https://apple.com"), maxItems: 10)
        let grp = try #require(store.addGroup("归档"))
        store.setGroup(grp.id, for: [store.items[0].id])
        store.setNote("说明", color: .green, for: store.items[0].id)

        let plan = ClipboardFileExport.plan(items: store.items, store: store)
        let saved1 = ClipboardFileExport.write(plan, to: exportDir)
        let saved2 = ClipboardFileExport.write(plan, to: exportDir)
        #expect(saved1.savedURLs.count == 2)
        #expect(saved2.savedURLs.count == 2)
        #expect(saved2.savedURLs.allSatisfy { $0.lastPathComponent.contains("(2)") })

        // ZIP 备份与还原。
        store.saveNow()
        let exported = try ClipboardBackup.exportBackup(from: dir, to: zipURL)
        #expect(exported.itemCount == 2)
        #expect(exported.groupCount == 1)

        let restoredDir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: restoredDir) }
        let restored = try ClipboardBackup.restoreBackup(from: zipURL, to: restoredDir)
        #expect(restored.itemCount == 2)
        #expect(restored.groupCount == 1)
        let reopened = ClipboardStore(directory: restoredDir)
        #expect(reopened.items.count == 2)
        #expect(reopened.groups.map(\.name) == ["归档"])
        #expect(reopened.items.first { $0.note == "说明" }?.noteColor == .green)

        // 损坏的压缩包必须报错且不破坏现有数据。
        let badZip = exportDir.appendingPathComponent("corrupt.zip")
        try Data("not a zip".utf8).write(to: badZip)
        #expect(throws: ClipboardBackup.BackupError.self) {
            _ = try ClipboardBackup.restoreBackup(from: badZip, to: restoredDir)
        }
        reopened.reloadFromDisk()
        #expect(reopened.items.count == 2)
        reopened.saveNow()
    }

    // MARK: - 自定义剪贴板快捷键与全局纯文本粘贴

    @Test func customClipboardAndPlainPasteShortcuts() {
        let customOpen = WinShortcut(keyCode: KeyCode.v, modifiers: [.ctrl, .alt])
        let plainPaste = WinShortcut(keyCode: KeyCode.v, modifiers: [.ctrl, .shift])

        // 即使关闭键盘改写总开关，自定义剪贴板与纯文本快捷键仍生效。
        var cfg = KeyboardConfig()
        cfg.enabled = false
        cfg.layout = .windows
        let mapper = KeyMapper(config: cfg)
        let ctx = KeyContext(
            appKind: .normal,
            clipboardEnabled: true,
            clipboardOpenShortcut: customOpen,
            clipboardPastePlainShortcut: plainPaste,
            focus: { .text }
        )
        #expect(mapper.action(keyCode: KeyCode.v, flags: [.maskControl, .maskAlternate], context: ctx) == .command(.clipboardHistory))
        #expect(mapper.action(keyCode: KeyCode.v, flags: [.maskControl, .maskShift], context: ctx) == .command(.pastePlainText))

        // 配置了自定义呼出键后，原有 Win+V / Option+V 放行不再抢占。
        cfg.enabled = true
        let enabledMapper = KeyMapper(config: cfg)
        #expect(enabledMapper.action(keyCode: KeyCode.v, flags: .maskCommand, context: ctx) == .pass)

        // 剪贴板历史关闭时，全局纯文本粘贴快捷键仍有效。
        var disabledHistoryCtx = ctx
        disabledHistoryCtx.clipboardEnabled = false
        #expect(enabledMapper.action(keyCode: KeyCode.v, flags: [.maskControl, .maskShift], context: disabledHistoryCtx) == .command(.pastePlainText))
    }

    // MARK: - 面板多选、分隔符与默认纯文本粘贴

    @Test func panelModelPastePlainDefaultSeparatorAndRangeSelect() throws {
        let dir = tempDirectory()
        let board = NSPasteboard.withUniqueName()
        let configStore = ConfigStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: dir)
        }
        let store = ClipboardStore(directory: dir)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        store.add(text("First", extras: ["public.html": Data("<b>First</b>".utf8)]), maxItems: 10, now: t0)
        store.add(text("Second"), maxItems: 10, now: t0.addingTimeInterval(1))
        store.add(text("Third"), maxItems: 10, now: t0.addingTimeInterval(2))

        let model = ClipboardPanelModel(store: store, pasteboard: board)
        let controller = ClipboardController(configStore: configStore, store: store, pasteboard: board)
        model.prepareForShow()

        // 默认纯文本粘贴开启时，普通粘贴去格式，Shift+Enter 保留格式。
        model.pastePlainByDefault = true
        var lastPasted: ClipboardItem?
        model.onPaste = { lastPasted = $0 }
        let formattedItem = try #require(store.items.first { $0.text == "First" })
        model.pasteEffective(formattedItem)
        #expect(lastPasted?.extraFiles.isEmpty == true)
        model.pasteAlternate(formattedItem)
        #expect(lastPasted?.extraFiles.isEmpty == false)

        // 范围多选与自定义分隔符（逗号）。
        model.select(model.results[0])
        model.selectBatchRange(to: model.results[2])
        #expect(model.batchIDs.count == 3)
        configStore.config.clipboard.batchSeparator = .comma
        model.onPasteBatch = { controller.pasteBatch($0) }
        model.pasteSelected()
        #expect(board.string(forType: .string) == "Third, Second, First")

        // ⌘A 全选排除已固定条目。
        store.togglePin(model.results[0].id)
        model.refresh()
        model.selectAllVisible()
        #expect(model.batchIDs.count == 2)
        store.saveNow()
    }
}
