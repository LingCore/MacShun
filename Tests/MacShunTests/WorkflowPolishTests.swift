// SPDX-License-Identifier: MIT

import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import MacShun

@Suite("快捷键总览与冲突检测")
struct ShortcutCatalogTests {
    @Test func defaultConfigHasNoConflicts() {
        let config = AppConfig()
        let conflicts = ShortcutCatalog.conflicts(in: config, layout: .windows)
        #expect(conflicts.isEmpty)
        let entries = ShortcutCatalog.entries(for: config, layout: .windows)
        #expect(entries.contains { $0.group == .global })
        #expect(entries.contains { $0.group == .windowsRemap })
        #expect(entries.contains { $0.group == .windowSnap })
        #expect(entries.contains { $0.group == .mouse })
    }

    @Test func detectsDuplicateGlobalShortcuts() {
        var config = AppConfig()
        let shared = WinShortcut(keyCode: KeyCode.a, modifiers: [.ctrl, .shift])
        config.keyboard.captureShortcut = shared
        config.clipboard.openShortcut = shared
        let conflicts = ShortcutCatalog.conflicts(in: config, layout: .windows)
        #expect(conflicts.contains { $0.severity == .error && $0.slot == .clipboardOpen })

        let validation = ShortcutCatalog.validationMessage(
            for: shared,
            slot: .captureImage,
            in: config,
            layout: .windows
        )
        #expect(validation != nil)
    }

    @Test func detectsShadowingDefaultClipboardAndBuiltinRemaps() {
        var config = AppConfig()
        // 默认剪贴板快捷键是 Win+V。
        let defaultClip = WinShortcut(keyCode: KeyCode.v, modifiers: .win)
        config.keyboard.captureShortcut = defaultClip
        let clipConflicts = ShortcutCatalog.conflicts(in: config, layout: .windows)
        #expect(clipConflicts.contains { $0.slot == .captureImage && $0.severity == .error })

        // Ctrl+F 被内置 ctrlAsCommand 改写，若设为全局快捷键应告警。
        config.keyboard.captureShortcut = WinShortcut(keyCode: KeyCode.f, modifiers: .ctrl)
        let remapConflicts = ShortcutCatalog.conflicts(in: config, layout: .windows)
        #expect(remapConflicts.contains { $0.slot == .captureImage && $0.severity == .warning })

        // F2 在开启 Finder 重命名时被设为全局快捷键应告警。
        config.keyboard.captureShortcut = WinShortcut(keyCode: KeyCode.f2, modifiers: [])
        let f2Conflicts = ShortcutCatalog.conflicts(in: config, layout: .windows)
        #expect(f2Conflicts.contains { $0.slot == .captureImage && $0.severity == .warning })
    }
}

@Suite("全局配置导入导出")
struct ConfigTransferTests {
    @Test func roundTripPreservesPreferencesAndSanitizesPrivateLocalState() throws {
        var original = AppConfig()
        original.keyboard.captureShortcut = WinShortcut(keyCode: KeyCode.f1, modifiers: [])
        original.keyboard.layouts = ["76:615:Private Owner Keyboard": .mac]
        var mouseSettings = MouseDeviceSettings()
        mouseSettings.linearPointer = false
        original.mouse.devices = ["1133:49271:Private Owner Mouse": mouseSettings]
        original.capture.filenameTemplate = "Shot_{date}_{size}"
        original.capture.saveDirectory = NSHomeDirectory() + "/Desktop/Captures"
        original.capture.includeCursor = true
        original.fileSearch.activated = true
        original.fileSearch.excludedFolders = [NSHomeDirectory() + "/Projects/Temp"]
        original.fileSearch.indexedLocations = [
            FileSearchLocation(id: UUID(), path: NSHomeDirectory() + "/SharedNotes", share: nil),
            FileSearchLocation(
                id: UUID(),
                path: "/Volumes/NAS",
                share: .init(server: "192.168.1.99", name: "team", subpath: "/docs")
            ),
        ]
        original.clipboard.maxItems = 800
        original.clipboard.sync.enabled = true
        original.clipboard.sync.deviceName = "Private-Workstation"
        original.clipboard.sync.manualPeers = ["10.0.0.42:54321"]
        original.clipboard.sync.deviceAutoWriteOverrides = ["peer-1": true]

        let data = try ConfigTransfer.exportData(from: original)
        let rawText = String(decoding: data, as: UTF8.self)
        // 脱敏校验：绝不含本机设备名、蓝牙外设名、手动对端 IP、SMB 共享主机名或硬编码用户主目录绝对路径。
        #expect(!rawText.contains("Private-Workstation"))
        #expect(!rawText.contains("Private Owner"))
        #expect(!rawText.contains("10.0.0.42"))
        #expect(!rawText.contains("192.168.1.99"))
        #expect(rawText.contains("~/Desktop/Captures"))
        #expect(rawText.contains("~/Projects/Temp"))
        #expect(ConfigTransfer.abbreviateHome("~/Desktop", homeDirectory: NSHomeDirectory()) == "~/Desktop")

        let doc = try ConfigTransfer.decode(data: data)
        let preview = ConfigTransfer.preview(of: doc)
        #expect(preview.customShortcutCount == 1)
        #expect(preview.excludedFolderCount == 1)
        #expect(doc.config.fileSearch.activated == false)
        #expect(doc.config.capture.saveDirectory == "~/Desktop/Captures")
        #expect(doc.config.fileSearch.indexedLocations.count == 1)

        // 合并到当前机器配置时，展开 ~ 并保留本机外设绑定、跨设备配对与 fileSearch.activated 状态。
        var current = AppConfig()
        current.keyboard.layouts = ["local-kbd": .windows]
        var localMouse = MouseDeviceSettings()
        localMouse.linearPointer = false
        current.mouse.devices = ["local-mouse": localMouse]
        current.fileSearch.activated = true
        current.clipboard.sync.enabled = true
        current.clipboard.sync.deviceName = "Local-Mac"
        current.clipboard.sync.manualPeers = ["192.168.50.8:54321"]
        let merged = ConfigTransfer.mergedConfig(importing: doc.config, into: current)
        #expect(merged.capture.saveDirectory == NSHomeDirectory() + "/Desktop/Captures")
        #expect(merged.capture.filenameTemplate == "Shot_{date}_{size}")
        #expect(merged.capture.includeCursor == true)
        #expect(merged.clipboard.maxItems == 800)
        #expect(merged.keyboard.layouts == ["local-kbd": .windows])
        #expect(merged.mouse.devices["local-mouse"]?.linearPointer == false)
        #expect(merged.fileSearch.activated == true)
        #expect(merged.clipboard.sync.enabled == true)
        #expect(merged.clipboard.sync.deviceName == "Local-Mac")
        #expect(merged.clipboard.sync.manualPeers == ["192.168.50.8:54321"])

        // 恶意或损坏导入路径（`/`、`/Volumes`、相对路径、普通文件）必须被过滤，不进入索引或保存目录。
        let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent("macshun-cfg-file-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: tmpFile)
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        var hostile = AppConfig()
        hostile.capture.saveDirectory = "relative/path"
        hostile.fileSearch.excludedFolders = ["relative/exclude", "/", NSHomeDirectory()]
        hostile.fileSearch.indexedLocations = [
            FileSearchLocation(id: UUID(), path: "/", share: nil),
            FileSearchLocation(id: UUID(), path: "/Volumes", share: nil),
            FileSearchLocation(id: UUID(), path: ".", share: nil),
            FileSearchLocation(id: UUID(), path: tmpFile.path, share: nil),
        ]
        let safeMerged = ConfigTransfer.mergedConfig(importing: hostile, into: AppConfig())
        #expect(safeMerged.capture.saveDirectory.isEmpty)
        #expect(safeMerged.fileSearch.excludedFolders.isEmpty)
        #expect(safeMerged.fileSearch.indexedLocations.isEmpty)
    }

    @Test func rejectsInvalidBackupOversizedAndFutureVersions() {
        // ZIP 头（剪贴板历史备份）明确识别并提示去剪贴板页还原。
        let zipBytes = Data([0x50, 0x4B, 0x03, 0x04, 0x00, 0x00])
        #expect(throws: ConfigTransfer.TransferError.clipboardBackupInstead) {
            _ = try ConfigTransfer.decode(data: zipBytes)
        }

        // 超大文件拒绝读取。
        let oversized = Data(repeating: 0x20, count: ConfigTransfer.maxImportBytes + 1)
        #expect(throws: ConfigTransfer.TransferError.fileTooLarge) {
            _ = try ConfigTransfer.decode(data: oversized)
        }

        // 更高版本配置格式拒绝导入。
        let futureJSON = Data(#"{"app":"MacShun","kind":"config","formatVersion":99,"appVersion":"9.0.0","exportedAt":"2026-01-01T00:00:00Z","config":{}}"#.utf8)
        #expect(throws: ConfigTransfer.TransferError.unsupportedVersion(99)) {
            _ = try ConfigTransfer.decode(data: futureJSON)
        }

        // 损坏 JSON 拒绝导入。
        #expect(throws: ConfigTransfer.TransferError.invalidFormat) {
            _ = try ConfigTransfer.decode(data: Data("not json".utf8))
        }
    }
}

@Suite("搜索词历史与原地重命名")
struct SearchWorkflowTests {
    @Test func queryHistoryDeduplicatesCapsAndNavigatesWithDraft() {
        let suiteName = "MacShun.SearchHistoryTest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let history = SearchQueryHistory(defaults: defaults)
        history.record("  alpha  ")
        history.record("beta")
        history.record("gamma")
        history.record("alpha") // 移到最前，不重复
        #expect(history.items == ["alpha", "gamma", "beta"])

        // 超过上限 50 时淘汰最旧记录
        for i in 0..<55 {
            history.record("entry-\(i)")
        }
        #expect(history.items.count == SearchQueryHistory.capacity)
        #expect(history.items.first == "entry-54")

        history.clear()
        history.record("gamma")
        history.record("alpha")
        history.record("delta")
        #expect(history.items == ["delta", "alpha", "gamma"])

        var nav = SearchQueryHistory.Navigation()
        #expect(nav.stepOlder(currentQuery: "draft", in: history.items) == "delta")
        #expect(nav.cursor == 0)
        #expect(nav.stepOlder(currentQuery: "delta", in: history.items) == "alpha")
        #expect(nav.stepOlder(currentQuery: "alpha", in: history.items) == "gamma")
        #expect(nav.stepOlder(currentQuery: "gamma", in: history.items) == nil)
        #expect(nav.stepNewer(in: history.items) == "alpha")
        #expect(nav.stepNewer(in: history.items) == "delta")
        // 退回最新之后恢复原始草稿
        #expect(nav.stepNewer(in: history.items) == "draft")
        #expect(!nav.isActive)

        history.clear()
        #expect(history.items.isEmpty)
    }

    @Test func fileRenameValidationStemAndDiskExecution() throws {
        #expect(FileRename.stemUTF16Length(for: "report.pdf", isDirectory: false) == 6)
        #expect(FileRename.stemUTF16Length(for: "archive.tar.gz", isDirectory: false) == 11)
        #expect(FileRename.stemUTF16Length(for: ".gitignore", isDirectory: false) == 10)
        #expect(FileRename.stemUTF16Length(for: "project.v1", isDirectory: true) == 10)
        #expect(FileRename.stemUTF16Length(for: "Notes.app", isDirectory: true, isPackage: true) == 5)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacShun-Rename-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileA = dir.appendingPathComponent("sample.txt")
        let fileB = dir.appendingPathComponent("other.txt")
        try Data("hello".utf8).write(to: fileA)
        try Data("world".utf8).write(to: fileB)

        #expect(FileRename.validate(newName: "   ", originalName: "sample.txt", parentPath: dir.path) == .empty)
        #expect(FileRename.validate(newName: "a/b.txt", originalName: "sample.txt", parentPath: dir.path) == .invalidCharacters)
        #expect(FileRename.validate(newName: "a:b.txt", originalName: "sample.txt", parentPath: dir.path) == .invalidCharacters)
        #expect(FileRename.validate(newName: "..", originalName: "sample.txt", parentPath: dir.path) == .reservedName)
        #expect(FileRename.validate(newName: String(repeating: "a", count: 256), originalName: "sample.txt", parentPath: dir.path) == .tooLong)
        #expect(FileRename.validate(newName: "other.txt", originalName: "sample.txt", parentPath: dir.path) == .alreadyExists)
        #expect(FileRename.validate(newName: "sample.txt", originalName: "sample.txt", parentPath: dir.path) == .unchanged)

        // 仅改大小写应当放行并在磁盘生效。
        let caseRes = FileRename.perform(at: fileA.path, toNewName: "Sample.txt")
        guard case .success(let caseOutcome?) = caseRes else {
            Issue.record("大小写重命名失败：\(caseRes)")
            return
        }
        #expect(caseOutcome.newName == "Sample.txt")
        #expect(FileManager.default.fileExists(atPath: caseOutcome.newPath))

        // 常规改名并同步更新 OpenHistory。
        let normalRes = FileRename.perform(at: caseOutcome.newPath, toNewName: "renamed.txt")
        guard case .success(let finalOutcome?) = normalRes else {
            Issue.record("常规重命名失败：\(normalRes)")
            return
        }
        #expect(FileManager.default.fileExists(atPath: finalOutcome.newPath))
        #expect(!FileManager.default.fileExists(atPath: caseOutcome.newPath))

        let suite = "MacShun.OpenHistoryRename.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = OpenHistory(defaults: defaults)
        history.record(fileA.path)
        history.rename(from: fileA.path, to: finalOutcome.newPath)
        let boosts = history.boosts()
        #expect(boosts[fileA.path] == nil)
        #expect((boosts[finalOutcome.newPath] ?? 0) > 0)
    }

    @Test func fileDialogPathsEquivalentHandlesTrailingSlash() {
        #expect(FileDialogTarget.pathsEquivalent("/tmp/demo", "/tmp/demo/"))
        #expect(FileDialogTarget.pathsEquivalent("/tmp/demo///", "/tmp/demo"))
        #expect(!FileDialogTarget.pathsEquivalent("/tmp/demo", "/tmp/demo2"))
    }
}

@Suite("正文多处命中与图片画廊缩略图")
struct ContentPreviewAndGalleryTests {
    @Test func extractorFindsMultipleLinesContextAndMinifiedWindow() throws {
        let text = [
            "line 1 intro",
            "line 2 alpha beta target",
            "line 3 middle context",
            "line 4 second alpha hit",
            "line 5 trailing",
        ].joined(separator: "\n")

        let doc = try #require(ContentMatchExtractor.extract(
            path: "/tmp/demo.txt",
            text: text,
            terms: ["alpha", "beta"],
            contextRadius: 1
        ))
        #expect(doc.occurrences.count == 2)
        #expect(doc.occurrences[0].lineNumber == 2)
        #expect(doc.occurrences[0].contextLines.map(\.text) == [
            "line 1 intro",
            "line 2 alpha beta target",
            "line 3 middle context",
        ])
        #expect(doc.termCounts.first { $0.term == "alpha" }?.count == 2)
        #expect(doc.termCounts.first { $0.term == "beta" }?.count == 1)
        #expect(!doc.truncated)

        // 超长压缩单行应围绕首个命中截窗并带省略号。
        let longLine = String(repeating: "x", count: 400) + "NEEDLE" + String(repeating: "y", count: 400)
        let minified = try #require(ContentMatchExtractor.extract(
            path: "/tmp/min.js",
            text: longLine,
            terms: ["needle"],
            contextRadius: 0
        ))
        #expect(minified.occurrences.count == 1)
        #expect(minified.occurrences[0].previewText.contains("NEEDLE"))
        #expect(minified.occurrences[0].previewText.hasPrefix("…"))
        #expect(minified.occurrences[0].previewText.hasSuffix("…"))
        #expect(minified.occurrences[0].previewText.count < 360)

        // 零正命中的文档必须返回 nil，绝不伪造“第 1 / 1 处命中”。
        #expect(ContentMatchExtractor.extract(path: "/tmp/nomatch.txt", text: "completely unrelated body", terms: ["missing"]) == nil)

        // 跨换行中文短语应定位到真实行号并只记录真实命中的词。
        let wrappedCJK = "第一行前言\n第二行合\n同正文内容"
        let cjkMatch = try #require(ContentMatchExtractor.extract(path: "/tmp/cjk.txt", text: wrappedCJK, terms: ["合同", "不存在"], contextRadius: 0))
        #expect(cjkMatch.occurrences.count == 1)
        #expect(cjkMatch.occurrences[0].lineNumber == 2)
        #expect(cjkMatch.occurrences[0].matchedTerms == ["合同"])
        #expect(cjkMatch.termCounts.map(\.term) == ["合同"])
    }

    @Test func contentIndexDocumentMatchesEndToEnd() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacShun-DocMatches-\(UUID().uuidString)", isDirectory: true)
        let dbDir = root.appendingPathComponent("db", isDirectory: true)
        let docsDir = root.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let noteURL = docsDir.appendingPathComponent("notes.md")
        let body = "第一行前言\n这里提到了季度复盘计划\n第三行其他内容\n再次确认季度复盘截止日期\n尾注"
        try Data(body.utf8).write(to: noteURL)

        let index = ContentIndex(directory: dbDir)
        index.start()
        index.setSearchRoots([docsDir.path])
        index.sync(files: [noteURL.path], scopes: [ContentIndex.Scope(folder: docsDir.path, recursive: true)])
        index.waitUntilIdle()

        let extracted = try #require(index.documentMatchesNow(forPath: noteURL.path, terms: ["季度复盘"], contextRadius: 1))
        #expect(extracted.occurrences.count == 2)
        #expect(extracted.occurrences[0].lineNumber == 2)
        #expect(extracted.occurrences[1].lineNumber == 4)

        index.stop(deleteData: true)
    }

    @MainActor
    @Test func thumbnailCacheHelpersAndSyntheticPNGDecode() throws {
        #expect(FileThumbnailCache.isSupportedImage(path: "/tmp/photo.png", isDirectory: false))
        #expect(FileThumbnailCache.isSupportedImage(path: "/tmp/shot.HEIC", isDirectory: false))
        #expect(!FileThumbnailCache.isSupportedImage(path: "/tmp/readme.md", isDirectory: false))
        #expect(!FileThumbnailCache.isSupportedImage(path: "/tmp/folder.png", isDirectory: true))
        #expect(FileThumbnailCache.bucketPixelSize(for: 100, scale: 1) == 128)
        #expect(FileThumbnailCache.bucketPixelSize(for: 100, scale: 2) == 256)
        #expect(FileThumbnailCache.bucketPixelSize(for: 1000, scale: 2) == 512)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacShun-Thumb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pngURL = dir.appendingPathComponent("synthetic.png")
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let cgImage = ctx.makeImage()!
        let dest = CGImageDestinationCreateWithURL(pngURL as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cgImage, nil)
        #expect(CGImageDestinationFinalize(dest))

        let decoded = FileThumbnailCache.decodeThumbnail(at: pngURL.path, maxPixelSize: 128)
        #expect(decoded != nil)
        #expect(FileThumbnailCache.decodeThumbnail(at: dir.appendingPathComponent("missing.png").path, maxPixelSize: 128) == nil)
    }
}

@Suite("后台稳定性自保护与脱敏排错摘要")
struct StabilityAndDiagnosticsTests {
    @Test func eventStormGuardEscalatesCollapsesAndRecovers() {
        var guardState = EventStormGuard()
        #expect(guardState.record(directoryCount: 3, recursiveCount: 0, pendingTotal: 3, now: 10) == 3.0)
        #expect(guardState.level == 0)

        // 突发 80 个目录变化 → 升至 1 档（10s）
        #expect(guardState.record(directoryCount: 80, recursiveCount: 0, pendingTotal: 83, now: 12) == 10.0)
        #expect(guardState.level == 1)
        #expect(guardState.stormEpisodes == 1)

        // 持续突发超 300 → 升至 2 档（30s）
        #expect(guardState.record(directoryCount: 300, recursiveCount: 1, pendingTotal: 383, now: 15) == 30.0)
        #expect(guardState.level == 2)

        // 静默 50 秒后执行 flush，窗口已过期，档位应平滑降一档
        guardState.noteFlush(now: 65)
        #expect(guardState.level == 1)
        // 空闲满 120 秒后有效档位应立即归零，不长期误报降级
        #expect(guardState.effectiveLevel(now: 140) == 0)

        // 静默 130 秒后完全恢复默认 3s
        #expect(guardState.record(directoryCount: 1, recursiveCount: 0, pendingTotal: 1, now: 150) == 3.0)
        #expect(guardState.level == 0)

        // 路径折叠：深层同一父目录下大量子目录被折叠，浅层目录保留。
        var flood: [String: Bool] = [:]
        for i in 0..<600 {
            flood["/Users/demo/Workspace/repo/pkg_\(i)"] = false
        }
        flood["/Users/demo/Desktop"] = false
        let (collapsed, didCollapse) = EventStormGuard.collapsePending(flood, threshold: 512)
        #expect(didCollapse)
        #expect(collapsed["/Users/demo/Workspace/repo"] == true)
        #expect(collapsed["/Users/demo/Desktop"] == false)
        #expect(collapsed.count < 10)
    }

    @Test func driveCacheSaveGatePreventsWriteAmplification() {
        var gate = DriveCacheSaveGate()
        gate.noteSaved(root: "/Volumes/Work", now: 100)

        // 少量改动且距上次落盘未满 10 分钟 → 推迟刷盘
        gate.recordDirty(root: "/Volumes/Work", mutations: 5)
        let early = gate.evaluateFlush(now: 160)
        #expect(early.readyRoots.isEmpty)
        #expect(early.nextRetryDelay != nil)
        #expect(gate.deferredSaves == 1)

        // 累计超过阈值（>= 50）→ 立即放行刷盘
        gate.recordDirty(root: "/Volumes/Work", mutations: 48)
        let burst = gate.evaluateFlush(now: 200)
        #expect(burst.readyRoots == ["/Volumes/Work"])

        // 再次少量改动但满 10 分钟后 → 允许刷盘
        gate.recordDirty(root: "/Volumes/Work", mutations: 2)
        let aged = gate.evaluateFlush(now: 805)
        #expect(aged.readyRoots == ["/Volumes/Work"])
    }

    @Test func clipboardStormGuardAndAdaptiveSaveCoalescer() {
        var storm = ClipboardStormGuard()
        for i in 0..<14 {
            #expect(storm.recordChange(now: 10 + Double(i) * 0.1) == .captureNow)
        }
        // 5 秒内第 15 次触发风暴合并保护
        if case .deferForSettle(let delay) = storm.recordChange(now: 12.0) {
            #expect(delay == ClipboardStormGuard.settleDelay)
        } else {
            Issue.record("预期触发剪贴板风暴合并保护")
        }
        #expect(storm.isStormActive)
        #expect(storm.stormEpisodes == 1)
        // 1.5 秒静默补偿结束后，紧接着的一次正常复制应直接放行，不再误触风暴保护
        storm.finishSettle(now: 13.5)
        #expect(!storm.isStormActive)
        #expect(storm.recordChange(now: 14.0) == .captureNow)
        #expect(storm.stormEpisodes == 1)

        var coalescer = AdaptiveSaveCoalescer()
        #expect(coalescer.nextDelay(now: 1.0) == AdaptiveSaveCoalescer.normalDelay)
        for i in 1...6 {
            coalescer.noteCoalescedRequest(now: 1.0 + Double(i) * 0.1)
        }
        // 高频突发时拉宽防抖窗口
        #expect(coalescer.nextDelay(now: 2.0) == AdaptiveSaveCoalescer.elevatedDelay)
        // 大清单 + 高频突发 → 最宽防抖
        coalescer.recordSuccess(bytesWritten: 2 * 1024 * 1024)
        #expect(coalescer.nextDelay(now: 2.5) == AdaptiveSaveCoalescer.heavyDelay)

        // 连续写失败 → 指数退避，成功后重置
        #expect(coalescer.recordFailure() == 2)
        #expect(coalescer.recordFailure() == 8)
        #expect(coalescer.consecutiveFailures == 2)
        coalescer.recordSuccess(bytesWritten: 512)
        #expect(coalescer.consecutiveFailures == 0)
    }

    @Test func diagnosticsReportIsSanitizedAndReflectsDegradedState() {
        #expect(RuntimeDiagnostics.sanitizedExtension(forPath: "/Users/secret/file.PDF") == "pdf")
        #expect(RuntimeDiagnostics.sanitizedExtension(forPath: "/Users/secret/noext") == "none")

        var snapshot = RuntimeDiagnostics.Snapshot(
            generatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            appVersion: "1.0.0",
            osVersion: "Version 15.0",
            architecture: "arm64",
            uptimeSeconds: 3600,
            residentMemoryBytes: 64 * 1_048_576,
            thermalState: "nominal",
            lowPowerMode: false,
            accessibilityGranted: true,
            inputMonitoringGranted: true,
            pasteboardStatus: "allowed",
            fullDiskAccessGranted: false,
            eventTapRunning: true,
            nativeTilingConflict: false,
            shortcutConflictCount: 0,
            keyboardCount: 1,
            mouseCount: 1,
            fileIndex: .init(fileCount: 12000, folderCount: 900, stormLevel: 2, stormEpisodes: 1),
            contentIndex: .init(enabled: true, documentCount: 800, slowReadCount: 1, slowExtensions: ["pdf": 1]),
            clipboard: .init(enabled: true, itemCount: 120, syncEnabled: true, syncPeerCount: 2)
        )
        #expect(snapshot.isDegraded)
        #expect(!snapshot.degradedReasons.isEmpty)

        let report = RuntimeDiagnostics.formatReport(snapshot)
        #expect(report.contains("[FileIndex]"))
        #expect(report.contains("[ContentIndex]"))
        #expect(report.contains("[Clipboard]"))
        #expect(report.contains("storm_level: 2"))
        #expect(report.contains("slow_read_extensions: pdf=1"))
        #expect(!report.contains(NSHomeDirectory()))

        snapshot.fileIndex.stormLevel = 0
        #expect(!snapshot.isDegraded)
    }

    @Test func clearOnOpenDefaultsFalseAndMigratesLegacyConfigOnce() throws {
        #expect(!FileSearchConfig().clearOnOpen)

        let suite = "MacShunTests.ClearOnOpenMigration.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var legacy = AppConfig()
        legacy.fileSearch.clearOnOpen = true
        defaults.set(try JSONEncoder().encode(legacy), forKey: "config.v1")

        // 首次迁移把旧版默认 true 切到 false，同时写迁移标记。
        let firstLoad = ConfigStore(defaults: defaults, migrateDefaults: true)
        #expect(!firstLoad.config.fileSearch.clearOnOpen)

        // 用户之后手动改回 true，不应再被二次覆盖。
        firstLoad.config.fileSearch.clearOnOpen = true
        let secondLoad = ConfigStore(defaults: defaults, migrateDefaults: true)
        #expect(secondLoad.config.fileSearch.clearOnOpen)
    }

    @Test @MainActor func fileSearchPreservesSessionScopeFiltersAndSurvivesRestart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacShunSession-\(UUID().uuidString)")
        let folderA = root.appendingPathComponent("Projects")
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suite = "MacShunTests.FileSearchSession.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let index = FileIndex(mainRoots: [])
        let contentIndex = ContentIndex(directory: root.appendingPathComponent("content"))
        let queryHistory = SearchQueryHistory(defaults: defaults)

        let model = FileSearchModel(index: index, contentIndex: contentIndex, pinDefaults: defaults)
        model.queryHistory = queryHistory
        model.searchesContent = true

        // 首次打开默认进入“全部”范围。
        model.isShown = true
        model.prepareForShow(preserveQuery: true)
        #expect(model.scope == .all)

        // 搜索、切换筛选并选中某一项，关闭再重新呼出应完整保留。
        model.query = "季度汇总"
        model.panelOptions = FileSearchOptions(kind: .pdf, modified: .week, size: .any, order: .newest)
        model.setFilterFolder(folderA.path)
        model.toggleExpanded()
        model.saveSessionForHide()
        model.isShown = false

        // 中途在打开/保存文件弹窗里呼出搜索，不能覆盖普通搜索的关键词与范围。
        model.isShown = true
        model.prepareForShow(inFileDialog: true, preserveQuery: false)
        #expect(model.query.isEmpty)
        #expect(model.scope == .all)
        model.query = "临时保存目录"
        model.scope = .files
        model.saveSessionForHide()
        model.isShown = false

        // 回到普通搜索：上次查询、范围、筛选与展开状态均完好无损。
        model.isShown = true
        let tokensBefore = model.selectAllToken
        model.prepareForShow(preserveQuery: true)
        #expect(model.query == "季度汇总")
        #expect(model.scope == .all)
        #expect(model.panelOptions == FileSearchOptions(kind: .pdf, modified: .week, size: .any, order: .newest))
        #expect(model.filterFolder?.path == folderA.path)
        #expect(model.isExpanded)
        #expect(model.selectAllToken > tokensBefore)

        // 切换到“内容”并关闭，模拟应用重启（重新实例化模型）：上次关键词和“内容”范围都能恢复。
        model.scope = .contents
        model.query = "架构评审"
        model.saveSessionForHide()
        model.isShown = false

        let restarted = FileSearchModel(index: index, contentIndex: contentIndex, pinDefaults: defaults)
        restarted.queryHistory = SearchQueryHistory(defaults: defaults)
        restarted.searchesContent = true
        restarted.isShown = true
        restarted.prepareForShow(preserveQuery: true)
        #expect(restarted.query == "架构评审")
        #expect(restarted.scope == .contents)
        #expect(restarted.recentQueries.contains("架构评审"))
        #expect(restarted.recentQueries.contains("季度汇总"))

        // 主动点击 × 清空：记录进搜索历史，同时清空持久化的上次关键词，下次呼出保持空框。
        restarted.clearQuery()
        #expect(restarted.query.isEmpty)
        restarted.saveSessionForHide()
        restarted.isShown = false

        let afterClear = FileSearchModel(index: index, contentIndex: contentIndex, pinDefaults: defaults)
        afterClear.queryHistory = SearchQueryHistory(defaults: defaults)
        afterClear.searchesContent = true
        afterClear.isShown = true
        afterClear.prepareForShow(preserveQuery: true)
        #expect(afterClear.query.isEmpty)
        #expect(afterClear.scope == .contents)
        #expect(afterClear.recentQueries.first == "架构评审")

        // 从最近搜索列表点选词条并清空历史。
        afterClear.applyHistoryQuery("季度汇总")
        #expect(afterClear.query == "季度汇总")
        afterClear.clearQueryHistory()
        #expect(afterClear.recentQueries.isEmpty)

        // 开启“每次呼出清空搜索框”时，清空输入并回到默认“全部”范围（不是跳到“文件”）。
        afterClear.prepareForShow(preserveQuery: false)
        #expect(afterClear.query.isEmpty)
        #expect(afterClear.scope == .all)

        // 停用文件搜索时彻底清理持久化会话与内存活状态，同进程重新启用不复活旧词。
        afterClear.query = "待清理"
        afterClear.scope = .files
        afterClear.saveSessionForHide()
        afterClear.clearPersistedSession()
        #expect(afterClear.query.isEmpty)
        afterClear.prepareForShow(preserveQuery: true)
        #expect(afterClear.query.isEmpty)
        #expect(afterClear.scope == .all)

        let wiped = FileSearchModel(index: index, contentIndex: contentIndex, pinDefaults: defaults)
        wiped.searchesContent = true
        wiped.prepareForShow(preserveQuery: true)
        #expect(wiped.query.isEmpty)
        #expect(wiped.scope == .all)

        // 重启后首次就在文件弹窗里搜索，不得泄漏到普通搜索，也不得覆盖持久化的上次普通搜索词。
        wiped.isShown = true
        wiped.query = "预算审批"
        wiped.saveSessionForHide()
        wiped.isShown = false

        let freshAfterRestart = FileSearchModel(index: index, contentIndex: contentIndex, pinDefaults: defaults)
        freshAfterRestart.searchesContent = true
        freshAfterRestart.isShown = true
        freshAfterRestart.prepareForShow(inFileDialog: true, preserveQuery: false)
        freshAfterRestart.query = "弹窗临时词"
        freshAfterRestart.saveSessionForHide()
        freshAfterRestart.isShown = false

        freshAfterRestart.isShown = true
        freshAfterRestart.prepareForShow(inFileDialog: false, preserveQuery: true)
        #expect(freshAfterRestart.query == "预算审批")
        #expect(freshAfterRestart.scope == .all)

        // 内容搜索关闭期间打开再关闭，不应把 .files 降级固化为用户偏好；日后开启内容搜索应默认进入“全部”。
        let contentToggleSuite = "MacShunTests.ContentToggleScope.\(UUID().uuidString)"
        let toggleDefaults = try #require(UserDefaults(suiteName: contentToggleSuite))
        defer { toggleDefaults.removePersistentDomain(forName: contentToggleSuite) }
        let noContentModel = FileSearchModel(index: index, contentIndex: contentIndex, pinDefaults: toggleDefaults)
        noContentModel.searchesContent = false
        noContentModel.isShown = true
        noContentModel.prepareForShow(preserveQuery: true)
        #expect(noContentModel.scope == .files)
        noContentModel.saveSessionForHide()
        noContentModel.isShown = false

        let contentEnabledModel = FileSearchModel(index: index, contentIndex: contentIndex, pinDefaults: toggleDefaults)
        contentEnabledModel.searchesContent = true
        contentEnabledModel.isShown = true
        contentEnabledModel.prepareForShow(preserveQuery: true)
        #expect(contentEnabledModel.scope == .all)

        // 超长搜索词不写盘，并清除旧的持久化关键词。
        contentEnabledModel.query = "短词"
        contentEnabledModel.saveSessionForHide()
        #expect(toggleDefaults.string(forKey: "fileSearch.lastQuery") == "短词")
        contentEnabledModel.query = String(repeating: "a", count: SearchQueryHistory.maxLength + 10)
        contentEnabledModel.saveSessionForHide()
        #expect(toggleDefaults.string(forKey: "fileSearch.lastQuery") == nil)
    }
}
