// SPDX-License-Identifier: MIT

import AppKit
import Combine
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

struct CompactSearchHeights: Equatable {
    var fileTypes: CGFloat = 0
    var results: CGFloat = 0
}

struct CompactSearchPresentation: Equatable {
    var visible: CompactSearchHeights
    var target: CompactSearchHeights
    var fileTypesOpacity: Double

    init(visible: CompactSearchHeights, target: CompactSearchHeights) {
        self.visible = visible
        self.target = target
        fileTypesOpacity = visible.fileTypes > 0 ? 1 : 0
    }
}

/// 文件搜索（F1、F2）：连按两下 Ctrl 弹出胶囊形的搜索框，边打字边出结果，按文件名和文件内容搜。只在主线程上使用。
@MainActor
final class FileSearchController {
    private let configStore: ConfigStore
    private let history = OpenHistory(defaults: SelfTest.isRequested ? nil : .standard)
    private let queryHistory = SearchQueryHistory(defaults: SelfTest.isRequested ? nil : .standard)
    private let index = FileIndex.shared
    private let contentIndex = ContentIndex.shared
    private lazy var model = makeModel()
    private lazy var panel = makePanel()
    private var modelLoaded = false
    private var panelLoaded = false
    private var subscriptions: Set<AnyCancellable> = []
    /// 接住 Ctrl+Enter 的事件监听（见 makePanel）
    private var keyMonitor: Any?
    private let quickOpen = FileSearchQuickOpen()
    /// 剪贴板面板正叠在搜索框上（见 clipboardHost）
    private var hostingClipboard = false
    private var showingModal = false
    private var windowPosition: FileSearchWindowPosition?
    private var expandedGeometry: FileSearchExpandedGeometry?
    private var fileTypesFade: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    private var dialog: FileDialogTarget?
    private var dialogNavigation: Task<Void, Never>?
    private var finderLookup: Task<Void, Never>?
    init(configStore: ConfigStore) {
        self.configStore = configStore
    }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        fileTypesFade?.cancel()
        prewarmTask?.cancel()
        dialogNavigation?.cancel()
        finderLookup?.cancel()
    }

    /// 按配置开始或停止建立索引。
    func applyConfig() {
        let cfg = configStore.config.fileSearch
        index.setIndexedLocations(cfg.indexedLocations)
        index.setExcludedFolders(cfg.excludedFolders)
        if modelLoaded {
            model.indexedLocations = cfg.indexedLocations
            model.repeatShortcutExpandsPanel = cfg.repeatShortcutAction == .expandPanel
        }
        if index.includeExternalDrives != cfg.includeExternalDrives {
            index.includeExternalDrives = cfg.includeExternalDrives
            if !cfg.includeExternalDrives { index.clearDriveCache() }
            if cfg.enabled && cfg.activated && (index.isIndexing || index.lastIndexed != nil) { index.rebuild() }
        }
        // 认不认图片文字变了：重新扫一遍，把图片交给内容索引，或者从内容索引里去掉。
        // 要在 start 之前设好：启动时不然会先按默认值扫一遍、马上又重扫一遍
        if ContentExtractor.readsImages.get() != cfg.searchImageText {
            ContentExtractor.readsImages.set(cfg.searchImageText)
            if cfg.searchImageText { contentIndex.forgetTextlessPDFs() }
            if cfg.enabled && cfg.activated && cfg.searchContents && (index.isIndexing || index.lastIndexed != nil) {
                index.rebuild(ignoreDriveCache: true)
            }
        }
        if cfg.enabled && cfg.activated {
            index.start()
            schedulePrewarm()
        } else if !cfg.enabled {
            prewarmTask?.cancel()
            prewarmTask = nil
            index.stop(clearDriveCache: true)
            hide()
            history.clear()
            queryHistory.clear()
            if modelLoaded {
                model.clearPersistedSession()
            } else {
                FileSearchModel.clearPersistedSession(in: SelfTest.isRequested ? nil : .standard)
            }
        }
        // 内容索引里有文件的原文，不用了就删掉
        let searchesContent = cfg.enabled && cfg.activated && cfg.searchContents
        if searchesContent {
            contentIndex.start()
            index.setContentIndex(contentIndex)
        } else {
            index.setContentIndex(nil)
            contentIndex.stop(deleteData: true)
        }
        if modelLoaded { model.searchesContent = searchesContent }
    }

    /// 启用文件搜索后在启动空闲期预热静态拼音指针、常见类型图标与离屏面板，避免用户首次呼出和首字输入卡顿。
    private func schedulePrewarm() {
        guard !SelfTest.isRequested, !panelLoaded, prewarmTask == nil else { return }
        prewarmTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self else { return }
            let cfg = self.configStore.config.fileSearch
            guard cfg.enabled && cfg.activated else { return }
            DispatchQueue.global(qos: .utility).async {
                _ = PinyinTable.hanIndicesPtr
                _ = PinyinTable.syllableInitialBitsPtr
                _ = PinyinTable.syllableSpansPtr
                _ = PinyinTable.syllableBytesPtr
                _ = Pinyin.phraseStartBitmapPtr
            }
            FileSearchModel.prewarmTypeIcons()
            FileResultLineView.warmTextEngine()
            guard !self.panelLoaded else { return }
            let warmedPanel = self.panel
            warmedPanel.contentView?.layoutSubtreeIfNeeded()
        }
    }

    var isVisible: Bool { panelLoaded && panel.isVisible }
    /// 自测用
    var currentQuery: String { model.query }
    var isKey: Bool { panelLoaded && panel.isKeyWindow }
    var visibleResults: [FileSearchResult] { model.results }
    var selectedIndex: Int { model.selection }
    var finderAccessDenied: Bool { model.finderAccessDenied }
    var windowNumber: Int { panel.windowNumber }
    var confirmingDelete: String? { model.confirmingDelete }

    /// 自测用：某一条结果上某个按钮的中心在屏幕上的位置（左上角为原点）；按钮没显示时为 nil
    func buttonCenter(_ button: FileRowButton, for path: String) -> CGPoint? {
        guard let rect = model.buttonFrames[.init(path: path, button: button)] else { return nil }
        let frame = panel.frame
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: frame.minX + rect.midX, y: primaryHeight - (frame.maxY - rect.midY))
    }

    /// 自测用：按钮里靠左边缘一点的颜色（避开文字），看鼠标停在上面时底色变没变
    func buttonFill(_ button: FileRowButton, for path: String) -> NSColor? {
        guard let rect = model.buttonFrames[.init(path: path, button: button)], let view = panel.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / max(view.bounds.width, 1)
        return rep.colorAt(x: Int((rect.minX + 3) * scale), y: Int(rect.midY * scale))?.usingColorSpace(.deviceRGB)
    }

    /// 自测用：第几条结果的中心在屏幕上的位置（左上角为原点）。只在没往下滚、只有文件名结果时准
    func rowCenter(_ index: Int) -> CGPoint {
        let frame = panel.frame
        let header = FileSearchView.compactHeaderHeight(inFolder: model.folder != nil, typeAreaHeight: model.compactLayout.visible.fileTypes)
        let top = FileSearchView.margin + header + FileSearchView.gap + FileSearchView.listPadding
            + (CGFloat(index) + 0.5) * FileSearchView.rowHeight
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: frame.minX + 200, y: primaryHeight - (frame.maxY - top))
    }

    /// 在搜索框里按 Win+V：剪贴板面板贴着搜索栏，选中的文字填到光标处，关掉以后回到搜索框。
    func clipboardHost() -> ClipboardController.Host {
        let frame = panel.frame
        let margin = FileSearchView.margin
        let height = FileSearchView.inputHeaderHeight(expanded: model.isExpanded)
            + (model.folder == nil ? 0 : FileSearchView.folderBarHeight)
        let anchor = NSRect(x: frame.minX + margin, y: frame.maxY - margin - height,
                            width: frame.width - 2 * margin, height: height)
        hostingClipboard = true
        return .init(
            anchor: anchor,
            insert: { [weak self] text in
                self?.hostingClipboard = false
                self?.insert(text)
            },
            back: { [weak self] in
                self?.hostingClipboard = false
                self?.refocus()
            },
            resigned: { [weak self] in
                self?.hostingClipboard = false
                // 点回了搜索框就接着用；点了别的程序，搜索框也关掉
                DispatchQueue.main.async {
                    guard let self, self.panel.isVisible, !self.panel.isKeyWindow else { return }
                    self.hide()
                }
            }
        )
    }

    private func refocus() {
        guard panel.isVisible else { return }
        panel.makeKeyAndOrderFront(nil)
    }

    /// 剪贴板历史里选的文字插到光标处。搜索框只有一行，换行换成空格。
    private func insert(_ text: String?) {
        refocus()
        let line = (text ?? "").components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return }
        if let editor = panel.firstResponder as? NSTextView {
            editor.insertText(line, replacementRange: editor.selectedRange())
        } else {
            model.query += line
        }
    }

    /// 连按两下 Ctrl 打开；已经开着时按设置保持打开、展开/收起面板或直接关闭。
    func summon(at pointer: CGPoint = NSEvent.mouseLocation) {
        guard !showingModal else { return }
        guard panelLoaded && panel.isVisible else { show(at: pointer); return }
        switch configStore.config.fileSearch.repeatShortcutAction {
        case .close:
            hide()
            return
        case .expandPanel:
            if !panel.isDraggingFromHandle, let screen = WindowPlacement.pointerScreen(at: pointer),
               windowPosition.map({ $0.isOn(screen.frame) }) != true {
                position(on: screen)
            }
            model.toggleExpanded()
            resize()
            panel.makeKeyAndOrderFront(nil)
            return
        case .keep:
            break
        }
        if !panel.isDraggingFromHandle, let screen = WindowPlacement.pointerScreen(at: pointer),
           windowPosition.map({ $0.isOn(screen.frame) }) != true {
            position(on: screen)
            resize()
        }
        panel.makeKeyAndOrderFront(nil)
        let composing = (panel.firstResponder as? NSTextView)?.hasMarkedText() == true
        if !model.isRenaming && !composing {
            model.finalizeFocusAfterShow(selectAll: !model.query.isEmpty)
        }
    }

    func prepareForQuit() {
        guard modelLoaded, model.isShown, configStore.config.fileSearch.enabled else { return }
        model.saveSessionForHide()
    }

    func show(at pointer: CGPoint = NSEvent.mouseLocation) {
        let cfg = configStore.config.fileSearch
        guard cfg.enabled else { return }
        cancelFileTypesFade()
        let screen = WindowPlacement.pointerScreen(at: pointer)
        let activatedNow = !cfg.activated
        if activatedNow {
            configStore.config.fileSearch.activated = true
        }
        index.includeExternalDrives = cfg.includeExternalDrives
        index.setIndexedLocations(cfg.indexedLocations)
        index.setExcludedFolders(cfg.excludedFolders)
        model.indexedLocations = cfg.indexedLocations
        model.repeatShortcutExpandsPanel = cfg.repeatShortcutAction == .expandPanel
        let searchesContent = cfg.enabled && cfg.searchContents
        if activatedNow && searchesContent {
            contentIndex.start()
            index.setContentIndex(contentIndex)
        }
        model.searchesContent = searchesContent
        index.start()
        dialogNavigation?.cancel()
        dialog = FileDialogTarget.focused()
        model.finderFolder = dialog == nil ? FinderSearchFolder.current() : nil
        let dialogFolder = dialog == nil ? nil : FinderSearchFolder.forFileDialog()
        let clipboardFolder = dialog == nil ? nil : FileDialogTarget.clipboardFolderSuggestion()
        model.isShown = true
        model.prepareForShow(
            inFileDialog: dialog != nil,
            isSavePanel: dialog?.isSavePanel == true,
            dialogFinderFolder: dialogFolder,
            dialogClipboardFolder: clipboardFolder,
            preserveQuery: !cfg.clearOnOpen && dialog == nil,
            openExpanded: cfg.defaultOpenMode == .panel && dialog == nil,
            triggersFocus: false
        )
        let target = model.preferredCompactHeights
        let initialVisible = CompactSearchHeights(
            fileTypes: (animatesCompactTypeStrip && target.results == 0) ? 0 : target.fileTypes,
            results: target.results
        )
        model.compactPresentation = .init(visible: initialVisible, target: target)
        if !SelfTest.isRequested, let data = UserDefaults.standard.data(forKey: FileSearchExpandedGeometry.defaultsKey),
           let saved = try? JSONDecoder().decode(FileSearchExpandedGeometry.self, from: data),
           saved.size.width.isFinite, saved.size.width > 0, saved.size.height.isFinite, saved.size.height > 0 {
            expandedGeometry = saved
        }
        position(on: screen)
        FrontAppTracker.shared.fileSearchPanelActive.set(true)
        panel.makeKeyAndOrderFront(nil)
        resize()
        model.finalizeFocusAfterShow(selectAll: !cfg.clearOnOpen && dialog == nil && !model.query.isEmpty)
        if let dialogFolder, dialogFolder.path == nil, let id = dialogFolder.windowID {
            readFinderWindow(id, onSelection: false)
        }
    }

    func hide() {
        quickOpen.hide()
        finderLookup?.cancel()
        FrontAppTracker.shared.fileSearchPanelActive.set(false)
        cancelFileTypesFade()
        guard panelLoaded || modelLoaded else {
            dialog = nil
            return
        }
        if panelLoaded { panel.endHandleDrag() }
        // 先丢弃未上屏的输入法组字并结束编辑，防止退出编辑时把半截拼音提交进 model.query。
        if panelLoaded && panel.isVisible {
            if let editor = panel.firstResponder as? NSTextView, editor.hasMarkedText() {
                editor.inputContext?.discardMarkedText()
                if editor.hasMarkedText() { editor.unmarkText() }
            }
            panel.endEditing(for: nil)
        }
        // 仅在面板仍处于打开状态时保存一次会话，避免 orderOut 触发 resignKey 二次写盘或停用后重写。
        if modelLoaded {
            if model.isShown {
                model.saveSessionForHide()
            }
            model.isShown = false
        }
        if panelLoaded && panel.isVisible {
            panel.orderOut(nil)
        }
        dialog = nil
    }

    /// 打开、在访达中显示，和右键菜单、结果右边按钮里的操作。除了移到废纸篓，做完都关掉搜索框。
    private func perform(_ action: FileAction, on result: FileSearchResult) {
        let url = result.fileURL
        if case .goToFolder = action {
            goToDialogFolder(for: url, requiresDirectory: false)
            return
        }
        if case .trash = action { return trash(url) }
        model.recordCurrentQuery()
        hide()
        history.record(result.path)
        switch action {
        case .open:
            NSWorkspace.shared.open(url)
        case .reveal:
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .openWith(let app):
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        case .copy:
            // 文件本身，可以粘贴到访达、聊天窗口里
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([url as NSURL])
        case .copyPath:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(result.path, forType: .string)
        case .goToFolder, .trash:
            break
        }
    }

    private func goToDialogFolder(for url: URL, requiresDirectory: Bool) {
        guard let dialog else { return }
        let selection = model.selectedRow?.id
        let query = model.query
        dialogNavigation?.cancel()
        dialogNavigation = Task {
            let destination = await Task.detached(priority: .userInitiated) {
                FileDialogTarget.folder(for: url, requiresDirectory: requiresDirectory)
            }.value
            guard !Task.isCancelled, panel.isKeyWindow, model.selectedRow?.id == selection, model.query == query else { return }
            guard let destination else {
                showSearchAlert(L("无法前往这个位置，请检查文件夹是否仍然可用。"))
                return
            }
            model.recordCurrentQuery()
            hide()
            switch await dialog.navigate(to: destination) {
            case .submitted:
                history.record(url.path)
                history.recordDialogFolder(destination.path)
            case .readyForConfirmation: break
            case .interrupted: if !Task.isCancelled { NSSound.beep() }
            }
        }
    }

    private func readFinderWindow(_ id: CGWindowID, onSelection: Bool) {
        guard !showingModal else { return }
        finderLookup?.cancel()
        // 系统授权提示可能临时接走焦点。等用户答复后只回到原来的文件面板。
        if onSelection { showingModal = true }
        finderLookup = Task {
            let lookup = await Task.detached(priority: .userInitiated) {
                Result { try FinderSearchFolder.windowURL(id, requestPermission: onSelection && !SelfTest.isRequested) }
            }.value
            if onSelection { showingModal = false }
            guard !Task.isCancelled, model.isShown else { return }
            if onSelection {
                guard let dialog, dialog.isActive else { hide(); return }
                refocus()
                guard model.selectedRow?.id == .finderWindow(id) else { return }
            }
            switch lookup {
            case .success(let url):
                model.resolveFinderWindow(id, url: url)
                if onSelection, let url { goToDialogFolder(for: url, requiresDirectory: true) }
                else if onSelection { showSearchAlert(L("无法前往这个位置，请检查文件夹是否仍然可用。")) }
            case .failure(let error):
                if onSelection {
                    let denied = (error as NSError).domain == NSOSStatusErrorDomain &&
                        [Int(errAEEventNotPermitted), Int(errAEEventWouldRequireUserConsent)].contains((error as NSError).code)
                    if denied {
                        model.finderAccessDenied = true
                    } else {
                        showSearchAlert(L("无法前往这个位置，请检查文件夹是否仍然可用。"))
                    }
                }
            }
        }
    }

    /// 移到废纸篓：搜索框不关，这一条马上从结果里拿掉
    private func trash(_ url: URL) {
        NSWorkspace.shared.recycle([url]) { [weak self] _, error in
            DispatchQueue.main.async {
                if let error {
                    Log.app.error("文件搜索：移到废纸篓失败：\(error.localizedDescription, privacy: .public)")
                    NSSound.beep()
                    return
                }
                guard let self else { return }
                self.model.remove(url.path)
                // 不等 FSEvents（要一秒左右），免得接着打字时又搜出来
                self.index.refresh(folder: url.deletingLastPathComponent().path)
            }
        }
    }

    // MARK: - 面板

    private func makeModel() -> FileSearchModel {
        modelLoaded = true
        let cfg = configStore.config.fileSearch
        let model = FileSearchModel(index: index, contentIndex: contentIndex, pinDefaults: SelfTest.isRequested ? nil : .standard)
        model.indexedLocations = cfg.indexedLocations
        model.repeatShortcutExpandsPanel = cfg.repeatShortcutAction == .expandPanel
        model.searchesContent = cfg.enabled && cfg.activated && cfg.searchContents
        model.history = history
        model.queryHistory = queryHistory
        model.onAction = { [weak self] result, action in self?.perform(action, on: result) }
        model.onDialogFolder = { [weak self] folder in
            self?.goToDialogFolder(for: URL(fileURLWithPath: folder.path, isDirectory: true), requiresDirectory: true)
        }
        model.onFinderWindow = { [weak self] id in self?.readFinderWindow(id, onSelection: true) }
        model.onFeature = { [weak self] feature in
            self?.model.recordCurrentQuery()
            if NSWorkspace.shared.open(feature.destination.url) { self?.hide() }
            else { NSSound.beep() }
        }
        model.onClose = { [weak self] in self?.hide() }
        model.onShowResultMenu = { [weak self] in self?.showPanelMenu(syntax: false) }
        model.onShowSyntaxMenu = { [weak self] in self?.showPanelMenu(syntax: true) }
        model.onChooseFolder = { [weak self] in self?.chooseFolder() }
        model.onAddLocation = { [weak self] path in
            guard let self else { return }
            guard !path.hasPrefix("/Volumes/") || self.index.isMountedLocation(path),
                  let location = self.index.makeLocation(for: path) else {
                self.showSearchAlert(L("请选择本机文件夹或已挂载的 SMB 共享"))
                return
            }
            self.configStore.config.fileSearch.addIndexedLocation(location)
        }
        model.onEditKeyword = { [weak self] in self?.editKeyword($0) }
        model.onSaveFilters = { [weak self] in self?.saveFilters() }
        model.onEditBounds = { [weak self] kind in self?.editBounds(kind) }
        model.onExcludeFolder = { [weak self] path in
            guard let self else { return }
            self.configStore.config.fileSearch.addExcludedFolder(path)
            self.index.setExcludedFolders(self.configStore.config.fileSearch.excludedFolders)
        }
        model.onUndoExcludeFolder = { [weak self] path in
            guard let self else { return }
            self.configStore.config.fileSearch.removeExcludedFolder(path)
            self.index.setExcludedFolders(self.configStore.config.fileSearch.excludedFolders)
        }
        model.onReplaceExcludedFolder = { [weak self] oldPath, newPath in
            guard let self else { return }
            self.configStore.config.fileSearch.removeExcludedFolder(oldPath)
            self.configStore.config.fileSearch.addExcludedFolder(newPath)
            self.index.setExcludedFolders(self.configStore.config.fileSearch.excludedFolders)
        }
        // 结果多少变了，面板跟着变高变矮
        model.$rows.combineLatest(model.$query, index.$isIndexing, model.$searchingContent)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.resize() }
            .store(in: &subscriptions)
        model.$isPreviewing.combineLatest(model.$folder, model.$isExpanded, model.$scope)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.resize() }
            .store(in: &subscriptions)
        model.$excludedBanner.combineLatest(model.$renameError)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.resize() }
            .store(in: &subscriptions)
        return model
    }

    private func makePanel() -> FileSearchPanel {
        panelLoaded = true
        let panel = FileSearchPanel()
        let host = NSHostingView(rootView: FileSearchView(model: model, index: index, contentIndex: contentIndex))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: panel.frame.size)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
        panel.onHandleDragEnded = { [weak self, weak panel] moved in
            guard let self, let panel else { return }
            if moved { self.rememberGeometry(of: panel, resized: panel.lastHandleDragWasResize) }
            else { self.resize() }
        }
        // 在搜索框里按 Win+V 打开的剪贴板面板叠在上面时不关
        panel.onResignKey = { [weak self] in
            self?.quickOpen.hide()
            guard let self, !self.hostingClipboard, !self.showingModal else { return }
            self.hide()
        }
        // Ctrl+Enter 是系统“显示快捷菜单”的快捷键：系统在把按键交给窗口之前就处理了，输入框上会弹出右键菜单。
        // 本程序的事件监听在那之前，在这里接住。⌘+Enter 输入框不处理，也在这里接。
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self, weak panel] event in
            guard let self, let panel, panel.isKeyWindow, !self.showingModal else { return event }
            let composing = (panel.firstResponder as? NSTextView)?.hasMarkedText() == true
            if event.type == .flagsChanged {
                let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
                if flags == .option, !composing, let host = panel.contentView {
                    self.quickOpen.show(in: host, model: self.model)
                } else { self.quickOpen.hide() }
                return event
            }
            guard event.window === panel, !self.model.isRenaming else { return event }
            if !composing {
                if let host = panel.contentView, self.quickOpen.handle(event, in: host, model: self.model) { return nil }
                if self.model.handleQuickLookKey(event) { return nil }
                if self.model.handlePanelKey(event) { return nil }
                if self.model.handleFolderKey(event) { return nil }
            }
            guard Self.isRevealKey(event) else { return event }
            // 输入法还在拼字时交给输入法（放过去的话系统会弹出右键菜单）
            if let editor = panel.firstResponder as? NSTextView, editor.hasMarkedText() {
                _ = editor.inputContext?.handleEvent(event)
                return nil
            }
            self.model.openSelected(reveal: true)
            return nil
        }
        return panel
    }

    private func showPanelMenu(syntax: Bool) {
        quickOpen.hide()
        guard !showingModal, panel.isKeyWindow, let view = panel.contentView,
              (panel.firstResponder as? NSTextView)?.hasMarkedText() != true,
              let menu = syntax ? model.syntaxMenu() : model.contextMenuForSelection() else { return }
        let point: NSPoint
        if let event = NSApp.currentEvent, event.type == .leftMouseUp, event.window === panel {
            point = view.convert(event.locationInWindow, from: nil)
        } else {
            let inset = FileSearchView.margin + 12
            let fromTop = FileSearchView.margin + FileSearchView.inputHeaderHeight(expanded: model.isExpanded)
            let y = syntax ? fromTop : view.bounds.height - inset
            point = NSPoint(x: view.bounds.minX + inset, y: view.isFlipped ? view.bounds.minY + y : view.bounds.maxY - y)
        }
        showingModal = true
        menu.popUp(positioning: nil, at: point, in: view)
        showingModal = false
        if panel.isKeyWindow && !model.isRenaming { model.focusSearch() }
        else if !panel.isKeyWindow && panel.isVisible { hide() }
    }

    private func chooseFolder() {
        guard !showingModal else { return }
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = false
        picker.level = NSWindow.Level(rawValue: panel.level.rawValue + 1)
        picker.prompt = L("选择文件夹")
        picker.directoryURL = (model.searchFolder?.path ?? model.finderFolder?.path)
            .map { URL(fileURLWithPath: index.resolvedLocationPath($0), isDirectory: true) }
        showingModal = true
        let response = picker.runModal()
        showingModal = false
        guard panel.isVisible else { return }
        if response == .OK, let url = picker.url { model.searchOnce(in: url.standardizedFileURL.path) }
        panel.makeKeyAndOrderFront(nil)
        model.focusSearch()
    }

    private func editKeyword(_ project: PinnedSearchFolder) {
        guard !showingModal else { return }
        let alert = NSAlert()
        alert.messageText = L("设置文件夹关键词")
        alert.informativeText = L("输入关键词和空格，即可在“%@”内搜索。留空可移除。", project.name)
        let input = NSTextField(string: project.keyword ?? "")
        input.setAccessibilityLabel(L("文件夹关键词"))
        input.frame.size.width = 260
        alert.accessoryView = input
        alert.addButton(withTitle: L("保存"))
        alert.addButton(withTitle: L("取消"))
        alert.window.initialFirstResponder = input
        alert.window.level = NSWindow.Level(rawValue: panel.level.rawValue + 1)
        showingModal = true
        while alert.runModal() == .alertFirstButtonReturn {
            if model.setKeyword(input.stringValue, for: project.path) { break }
            alert.informativeText = L("请使用未占用的关键词，最多 24 个字，只能包含文字、数字、短横线和下划线。")
        }
        showingModal = false
        if panel.isVisible { refocus(); model.focusSearch() }
    }

    private func saveFilters() {
        guard !showingModal else { return }
        let alert = NSAlert()
        alert.messageText = L("保存当前筛选")
        alert.addButton(withTitle: L("保存"))
        alert.addButton(withTitle: L("取消"))
        let name = NSTextField(string: "")
        name.placeholderString = L("筛选名称")
        name.setAccessibilityLabel(L("筛选名称"))
        name.frame.size.width = 240
        alert.accessoryView = name
        alert.window.initialFirstResponder = name
        alert.window.level = NSWindow.Level(rawValue: panel.level.rawValue + 1)
        showingModal = true
        let response = alert.runModal()
        showingModal = false
        if response == .alertFirstButtonReturn, !model.saveFilters(named: name.stringValue) {
            showSearchAlert(L("请输入未使用的筛选名称"))
        }
        if panel.isVisible { refocus(); model.focusSearch() }
    }

    private func showSearchAlert(_ title: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: L("好"))
        alert.window.level = NSWindow.Level(rawValue: panel.level.rawValue + 1)
        showingModal = true
        alert.runModal()
        showingModal = false
        if panel.isVisible { refocus(); model.focusSearch() }
    }

    private func editBounds(_ kind: FileSearchRangeKind) {
        guard !showingModal else { return }
        let current = kind == .date ? model.panelOptions.dateBounds : model.panelOptions.sizeBounds
        let lower = NSTextField(string: kind.label(current?.lower))
        let upper = NSTextField(string: kind.label(current?.upper))
        lower.placeholderString = kind.lowerPlaceholder
        upper.placeholderString = kind.upperPlaceholder
        lower.setAccessibilityLabel(kind.lowerPlaceholder)
        upper.setAccessibilityLabel(kind.upperPlaceholder)
        let fields = NSStackView(views: [lower, upper])
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.distribution = .fillEqually
        fields.spacing = 8
        fields.frame = NSRect(x: 0, y: 0, width: 245, height: 52)
        lower.widthAnchor.constraint(equalTo: fields.widthAnchor).isActive = true
        upper.widthAnchor.constraint(equalTo: fields.widthAnchor).isActive = true
        lower.nextKeyView = upper
        upper.nextKeyView = lower

        let alert = NSAlert()
        alert.messageText = kind.title
        alert.informativeText = L("可以只填写其中一项。")
        alert.addButton(withTitle: L("应用筛选"))
        alert.addButton(withTitle: L("取消"))
        alert.accessoryView = fields
        alert.window.initialFirstResponder = lower
        alert.window.level = NSWindow.Level(rawValue: panel.level.rawValue + 1)
        showingModal = true
        while alert.runModal() == .alertFirstButtonReturn {
            if let bounds = kind.parse(lower: lower.stringValue, upper: upper.stringValue) {
                var options = model.panelOptions
                if kind == .date {
                    options.dateBounds = bounds
                    options.modified = .custom
                } else {
                    options.sizeBounds = bounds
                    options.size = .custom
                }
                model.panelOptions = options
                break
            }
            alert.informativeText = L("请填写有效范围，起始值不能大于结束值。")
        }
        showingModal = false
        if panel.isVisible { refocus(); model.focusSearch() }
    }

    /// Ctrl+Enter、⌘+Enter：在访达中显示
    static func isRevealKey(_ event: NSEvent) -> Bool {
        (event.keyCode == 36 || event.keyCode == 76) && !event.modifierFlags.intersection([.control, .command]).isEmpty
    }

    private var preferredHeight: CGFloat {
        if model.isExpanded { return expandedGeometry?.size.height ?? FileSearchExpandedGeometry.defaultSize.height }
        let visible = model.compactLayout.visible
        let header = FileSearchView.compactHeaderHeight(inFolder: model.folder != nil, typeAreaHeight: visible.fileTypes,
                                                        hasExcludedBanner: model.excludedBanner != nil,
                                                        hasRenameError: model.renameError != nil)
        return header + FileSearchView.margin * 2 + visible.results
    }

    private func resize() {
        guard panel.isVisible, !panel.isDraggingFromHandle, let windowPosition else { return }
        let screen = screenForCompactWindow(at: windowPosition)
        updateCompactPresentation(at: windowPosition, on: screen)
        resizeToContent()
    }

    private var animatesCompactTypeStrip: Bool {
        !SelfTest.isRequested && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func updateCompactPresentation(at position: FileSearchWindowPosition, on screen: NSScreen?) {
        var target = model.preferredCompactHeights
        if let workArea = screen?.visibleFrame, !model.isExpanded {
            let header = FileSearchView.compactHeaderHeight(inFolder: model.folder != nil, typeAreaHeight: target.fileTypes,
                                                            hasExcludedBanner: model.excludedBanner != nil,
                                                            hasRenameError: model.renameError != nil)
                + FileSearchView.margin * 2
            let usableBelow = min(position.point.y, workArea.maxY) - workArea.minY
            // Allow one row and its footer even at the bottom of a display. More rows scroll inside that space.
            let minimum = header + min(target.results, FileSearchView.minimumResultAreaHeight)
            let available = min(workArea.height, max(usableBelow, minimum))
            target.results = min(target.results, max(0, available - header))
        }

        let previous = model.compactLayout
        let settled = CompactSearchPresentation(visible: target, target: target)
        guard !model.isExpanded, model.folder == nil, !model.isPreviewing, animatesCompactTypeStrip else {
            cancelFileTypesFade()
            if previous != settled { model.compactPresentation = settled }
            return
        }

        var layout = previous
        layout.target = target
        layout.visible.results = target.results
        if fileTypesFade != nil && previous.target.fileTypes == target.fileTypes {
            if layout != previous { model.compactPresentation = layout }
            return
        }
        cancelFileTypesFade()
        let from = previous.fileTypesOpacity
        let to = settled.fileTypesOpacity
        guard from != to else {
            if previous != settled { model.compactPresentation = settled }
            return
        }
        // 类型栏的内容保持完整高度，只做一次短淡化。结果高度直接跟随当前查询。
        layout.visible.fileTypes = max(previous.visible.fileTypes, target.fileTypes)
        model.compactPresentation = layout
        let startedAt = ProcessInfo.processInfo.systemUptime
        let duration = max(0.04, 0.11 * abs(to - from))
        fileTypesFade = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.panel.isVisible else { return }
                let progress = min(1, (ProcessInfo.processInfo.systemUptime - startedAt) / duration)
                let remaining = 1 - progress
                var frame = self.model.compactLayout
                frame.fileTypesOpacity = progress == 1 ? to : from + (to - from) * (1 - remaining * remaining)
                if progress == 1 { frame.visible.fileTypes = frame.target.fileTypes }
                if frame != self.model.compactLayout { self.model.compactPresentation = frame }
                if progress == 1 {
                    self.fileTypesFade = nil
                    self.resizeToContent()
                    return
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private func cancelFileTypesFade() {
        fileTypesFade?.cancel()
        fileTypesFade = nil
    }

    private func screenForCompactWindow(at position: FileSearchWindowPosition) -> NSScreen? {
        NSScreen.screens.first { position.isOn($0.frame) } ?? panel.screen ?? NSScreen.main
    }

    private func resizeToContent() {
        guard panel.isVisible, !panel.isDraggingFromHandle, let windowPosition else { return }
        let frame = searchFrame(compact: windowPosition, on: screenForCompactWindow(at: windowPosition))
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    private static let fallbackWorkArea = NSRect(x: 0, y: 0, width: 1440, height: 900)

    private func searchFrame(compact: FileSearchWindowPosition, on screen: NSScreen?) -> NSRect {
        let visible = screen?.visibleFrame ?? Self.fallbackWorkArea
        let height = preferredHeight
        if model.isExpanded {
            let geometry = expandedGeometry
            let width = geometry?.size.width ?? FileSearchExpandedGeometry.defaultSize.width
            let position: FileSearchWindowPosition
            if let saved = geometry?.position, let screen, saved.isOn(screen.frame) {
                position = saved
            } else {
                position = .init(point: CGPoint(x: visible.midX, y: visible.midY + height / 2))
            }
            return position.frame(size: CGSize(width: width, height: height), in: visible)
        }
        return compact.frame(size: CGSize(width: FileSearchPanel.width, height: height), in: visible)
    }

    /// 只在当前屏幕上恢复拖放位置，避免窗口被另一块屏幕的旧位置拉走。
    private func compactPosition(on screen: NSScreen?) -> FileSearchWindowPosition {
        if !SelfTest.isRequested,
           let screen,
           let data = UserDefaults.standard.data(forKey: FileSearchWindowPosition.defaultsKey),
           let saved = try? JSONDecoder().decode(FileSearchWindowPosition.self, from: data),
           saved.isOn(screen.frame) {
            return saved
        }
        let visible = screen?.visibleFrame ?? Self.fallbackWorkArea
        return .init(point: CGPoint(x: visible.midX, y: visible.maxY - visible.height * 0.22))
    }

    private func position(on screen: NSScreen?) {
        let position = compactPosition(on: screen)
        windowPosition = position
        panel.setFrame(searchFrame(compact: position, on: screen), display: panel.isVisible)
    }

    private func rememberGeometry(of panel: FileSearchPanel, resized: Bool) {
        let raw = FileSearchWindowPosition(frame: panel.frame)
        let screen = screenForCompactWindow(at: raw)
        let position = FileSearchWindowPosition(frame: raw.frame(size: panel.frame.size,
                                                                 in: screen?.visibleFrame ?? Self.fallbackWorkArea))
        if model.isExpanded {
            if let screen, windowPosition.map({ $0.isOn(screen.frame) }) != true {
                windowPosition = compactPosition(on: screen)
            }
            let size = resized ? panel.frame.size : (expandedGeometry?.size ?? FileSearchExpandedGeometry.defaultSize)
            expandedGeometry = FileSearchExpandedGeometry(position: position, size: size)
            resize()
            let geometry = FileSearchExpandedGeometry(position: FileSearchWindowPosition(frame: panel.frame), size: size)
            expandedGeometry = geometry
            saveGeometry(geometry, key: FileSearchExpandedGeometry.defaultsKey)
        } else {
            windowPosition = position
            resize()
            let adjusted = FileSearchWindowPosition(frame: panel.frame)
            windowPosition = adjusted
            saveGeometry(adjusted, key: FileSearchWindowPosition.defaultsKey)
        }
    }

    private func saveGeometry<T: Encodable>(_ geometry: T, key: String) {
        if !SelfTest.isRequested, let data = try? JSONEncoder().encode(geometry) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// 无边框、透明的浮动面板，形状由里面的界面画出来。
final class FileSearchPanel: NSPanel {
    static let width: CGFloat = 640
    var onResignKey: (() -> Void)?
    var onHandleDragEnded: ((Bool) -> Void)?
    private var handleDrag: (pointer: NSPoint, frame: NSRect, resizeArea: NSRect?, onRelease: (() -> Void)?)?
    private(set) var lastHandleDragWasResize = false
    var isDraggingFromHandle: Bool { handleDrag != nil }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: FileSearchView.capsuleHeight + 24),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false   // 阴影由界面自己画，跟着胶囊的形状
        isMovableByWindowBackground = false
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func beginHandleDrag(at pointer: NSPoint, resizing: Bool = false, onRelease: (() -> Void)? = nil) {
        handleDrag = (pointer, frame, resizing ? screen?.visibleFrame : nil, onRelease)
    }

    func updateHandleDrag(to pointer: NSPoint) {
        guard let drag = handleDrag else { return }
        let delta = CGSize(width: pointer.x - drag.pointer.x, height: pointer.y - drag.pointer.y)
        if let visible = drag.resizeArea {
            setFrame(FileSearchExpandedGeometry.resizedFrame(drag.frame, by: delta, in: visible), display: true)
        } else {
            setFrameOrigin(NSPoint(x: drag.frame.minX + delta.width, y: drag.frame.minY + delta.height))
        }
    }

    func endHandleDrag() {
        guard let drag = handleDrag else { return }
        handleDrag = nil
        lastHandleDragWasResize = drag.resizeArea != nil
        onHandleDragEnded?(frame != drag.frame)
        drag.onRelease?()
    }

    override func sendEvent(_ event: NSEvent) {
        if isDraggingFromHandle {
            switch event.type {
            case .leftMouseDragged:
                updateHandleDrag(to: convertPoint(toScreen: event.locationInWindow))
                return
            case .leftMouseUp:
                endHandleDrag()
                return
            default:
                break
            }
        }
        super.sendEvent(event)
    }

    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }
}

/// 启用内容搜索时默认“全部”（同时匹配文件名、系统功能与正文），未启用时默认“文件与功能”。
enum FileSearchScope: Int, CaseIterable, Identifiable {
    case all, files, contents, system

    var id: Int { rawValue }

    func title(inFolder: Bool) -> String { inFolder && self == .files ? L("文件") : title }

    var title: String {
        switch self {
        case .all: L("全部")
        case .files: L("文件与功能")
        case .contents: L("内容")
        case .system: L("系统")
        }
    }
}

/// 对一条结果做的事：Enter、Ctrl+Enter、右键菜单和结果右边的按钮里的。
enum FileAction {
    case open, goToFolder, reveal, openWith(URL), copy, copyPath, trash
}

/// 结果右边的按钮：定位（在访达中显示）、复制、删除（移到废纸篓）
enum FileRowButton: Hashable {
    case reveal, copy, delete

    /// 哪一条上的哪个按钮
    struct Slot: Hashable {
        let path: String
        let button: FileRowButton
    }
}

/// 搜索框的数据和操作。
@MainActor
final class FileSearchModel: ObservableObject {
    struct ExcludedFolderBanner: Equatable {
        let path: String
        let parentPath: String?

        var folderName: String { (path as NSString).lastPathComponent }
    }

    private var lastInput: TimeInterval = 0
    fileprivate private(set) var updatingFileQuery = false

    @Published var query = "" {
        willSet {
            let calmInitial = query.isEmpty && !newValue.isEmpty && rows.isEmpty && !hasPanelFilters && folder == nil
            let calmUpdate = !query.isEmpty && !newValue.isEmpty && !rows.isEmpty
            updatingFileQuery = isShown && searchesNames && !changingFolder && !inFileDialog
                && !isRenaming && !isPreviewing && (calmInitial || calmUpdate)
                && confirmingDelete == nil && queryHistoryCursor == nil && !hasDeferredRefresh
        }
        didSet {
            defer { updatingFileQuery = false }
            let now = ProcessInfo.processInfo.systemUptime
            let interval = now - lastInput
            if query != oldValue { lastInput = now }
            if !changingFolder { pageLimit = Self.pageSize }
            cancelRename(refocus: false)
            isNavigatingGrid = false
            contentInspectorTermFilter = nil
            contentInspectorMatchIndex = 0
            if !isApplyingHistoryQuery {
                queryHistoryNav.reset()
                if queryHistoryCursor != nil { queryHistoryCursor = nil }
                historyArrowBrowseActive = false
                lastRecordedQuery = nil
            }
            clearDeferredRefresh()
            closeQuickLook(refocus: false)
            cancelDelete()
            cancelPendingIcons()
            pendingSelectionAction = nil
            pendingStaleClear?.cancel()
            pendingStaleClear = nil
            if showsSearchingSpinner { showsSearchingSpinner = false }
            invalidateContentSearch()
            parseKeyword()
            directoryStatus = nil
            restoreFolderSelection = nil
            updateFeatures()
            let hasNonEmptyQuery = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let deferInitialSpinner = !changingFolder && searchesNames && !hasConflictingFolders
                && hasNonEmptyQuery && featureResults.isEmpty && keywordTarget == nil && rows.isEmpty && !hasPanelFilters && folder == nil && !inFileDialog
            let keepPreviousFiles = !changingFolder && searchesNames && !hasConflictingFolders
                && hasNonEmptyQuery && featureResults.isEmpty && !rows.isEmpty && rows.allSatisfy { $0.file != nil }
            // 功能和固定项目会同步换行，不能把旧按钮留到下一轮刷新。
            if !keepPreviousFiles && !deferInitialSpinner { updatingFileQuery = false }
            if keepPreviousFiles || deferInitialSpinner {
                searchNames(resetSelection: true)
                if activeNameSearch != nil {
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, self.waitingForNames else { return }
                        self.pendingStaleClear = nil
                        if !self.showsSearchingSpinner { self.showsSearchingSpinner = true }
                        self.merge(resetSelection: true)
                    }
                    pendingStaleClear = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100), execute: work)
                } else {
                    updatingFileQuery = false
                    merge(resetSelection: true)
                }
            } else {
                merge(resetSelection: true)
                searchNames(resetSelection: false)
            }
            // 慢速补字时提前启动已索引正文查询，尽量和文件名一起发布。
            // 快速连打、首字和只搜正文时保留原有的合并窗口。
            let coalesce = keepPreviousFiles && pendingStaleClear != nil && interval >= 0.09 && interval <= 0.5
                && !oldValue.isEmpty && query.hasPrefix(oldValue) && query != oldValue
            scheduleContentSearch(coalesceWithNames: coalesce)
        }
    }
    // 标题只跟随已经发布的查询。选择、进度、鼠标悬停等通知不需要重算整屏拼音。
    fileprivate let titleUpdates = FileTitleUpdates()
    // 真实文件图标在输入停顿 200ms 后批量拉取，整批仅触发一次局部图标刷新，零每行 @StateObject / Task / NSView。
    fileprivate let iconUpdates = FileIconUpdates()

    /// 明确匹配的系统功能、文件名、文件正文，各自保留类型与操作。
    @Published private(set) var rows: [LauncherRow] = [] {
        didSet {
            displayedQuery = parsedQuery
            displayedText = query
            updateFolderLabels(previous: oldValue)
            titleUpdates.objectWillChange.send()
            scheduleVisibleIconLoad()
        }
    }
    private(set) var duplicateFolderLabels: [String: String] = [:]

    private var pathsByName: [String: [String]] = [:]

    /// 翻页只重算新出现的同名组。换词、重排、删除或显示名变化时从头建立。
    private func updateFolderLabels(previous: [LauncherRow]) {
        let appending = rows.count >= previous.count && zip(previous, rows).allSatisfy {
            $0.id == $1.id && $0.file?.name == $1.file?.name
        }
        if !appending {
            pathsByName.removeAll()
            duplicateFolderLabels.removeAll()
            cancelPendingIcons()
        }
        var changed = Set<String>()
        for row in rows.dropFirst(appending ? previous.count : 0) {
            guard let file = row.file else { continue }
            pathsByName[file.name, default: []].append(file.path)
            if (pathsByName[file.name]?.count ?? 0) > 1 { changed.insert(file.name) }
        }
        // 从父目录名开始，只有重名的路径才多显示一级。
        for name in changed {
            let byParent = Dictionary(grouping: pathsByName[name] ?? []) { ($0 as NSString).deletingLastPathComponent }
            guard byParent.count > 1 else { continue }
            var remaining = byParent.keys.map { (path: $0, parts: $0.split(separator: "/")) }
            var depth = 1
            while !remaining.isEmpty {
                let bySuffix = Dictionary(grouping: remaining) { parent in
                    parent.parts.count < depth ? parent.path : parent.parts.suffix(depth).joined(separator: "/")
                }
                remaining.removeAll(keepingCapacity: true)
                for (suffix, parents) in bySuffix {
                    if parents.count == 1, let parent = parents.first {
                        for path in byParent[parent.path] ?? [] { duplicateFolderLabels[path] = suffix }
                    } else {
                        remaining.append(contentsOf: parents)
                    }
                }
                depth += 1
            }
        }
    }
    /// File-only view used by file search diagnostics.
    var results: [FileSearchResult] { rows.compactMap(\.file) }
    private var featureResults: [SystemFeature] = []
    @Published var selection = 0 {
        didSet {
            if selection != oldValue {
                refreshContentInspectorForSelection()
            }
        }
    }
    @Published private(set) var isPreviewing = false
    @Published private(set) var focusToken = 0
    @Published private(set) var selectAllToken = 0
    @Published private(set) var isExpanded = false
    private(set) var openedDirectlyExpanded = false
    @Published var repeatShortcutExpandsPanel = false
    @Published var expandedViewMode: FileSearchExpandedViewMode = .list {
        didSet {
            if expandedViewMode != oldValue {
                panelDefaults?.set(expandedViewMode.rawValue, forKey: "fileSearch.expandedViewMode")
                isNavigatingGrid = false
                merge(resetSelection: false)
            }
        }
    }
    @Published var galleryTileSize: CGFloat = 132 {
        didSet {
            let clamped = min(max(galleryTileSize, 96), 220)
            if clamped != galleryTileSize { galleryTileSize = clamped; return }
            if galleryTileSize != oldValue {
                panelDefaults?.set(Double(galleryTileSize), forKey: "fileSearch.galleryTileSize")
            }
        }
    }
    var galleryColumns = 4
    private(set) var isNavigatingGrid = false
    let thumbnailCache = FileThumbnailCache()
    @Published var showsContentInspector = false {
        didSet {
            if showsContentInspector != oldValue {
                if showsContentInspector {
                    refreshContentInspectorForSelection(immediate: true)
                } else {
                    cancelContentInspectorLoad()
                }
            }
        }
    }
    private var contentInspectorUserDismissed = false
    @Published private(set) var contentMatches: ContentDocumentMatches?
    @Published private(set) var loadingContentMatches = false
    @Published var contentInspectorMatchIndex = 0
    @Published private(set) var contentInspectorTermFilter: String?
    @Published private(set) var contentContextRadius = 1
    private var pendingContentMatchWork: DispatchWorkItem?
    private var contentMatchCancelled = Locked(false)
    private var contentMatchCache: [String: ContentDocumentMatches] = [:]
    @Published private(set) var hasDeferredRefresh = false
    @Published private(set) var excludedBanner: ExcludedFolderBanner?
    @Published private(set) var queryHistoryCursor: Int?
    @Published private(set) var renamingPath: String?
    @Published var renameDraft = ""
    @Published private(set) var renameError: String?
    @Published private(set) var renameFocusToken = 0
    @Published private(set) var statusNotice: String?
    var isRenaming: Bool { renamingPath != nil }
    private var queryHistoryNav = SearchQueryHistory.Navigation()
    private var isApplyingHistoryQuery = false
    private var historyArrowBrowseActive = false
    private var lastRecordedQuery: String?
    private var statusNoticeTimeout: DispatchWorkItem?
    private static let lastScopeKey = "fileSearch.lastScope"
    private static let lastQueryKey = "fileSearch.lastQuery"
    private var rememberedScope: FileSearchScope?
    private var lastNormalQuery = ""
    private var lastNormalSelectedID: LauncherRow.ID?
    private var lastNormalExpanded = false
    private var lastNormalInspectorOpen = false
    private var lastNormalFolder: FileSearchFolder?
    private var lastNormalFolderScope: FileSearchScope?
    private var lastNormalFilterFolder: FileSearchFolder?
    private var lastNormalPanelOptions = FileSearchOptions()
    private var lastNormalFileScopeKinds = false
    private var lastNormalReturnPoints: [ReturnPoint] = []
    private var hasSavedNormalSession = false
    @Published private(set) var recentQueries: [String] = []
    private let panelDefaults: UserDefaults?
    @Published var showsPanelFilters = true {
        didSet { panelDefaults?.set(showsPanelFilters, forKey: "fileSearch.panelFiltersVisible") }
    }
    @Published var filtersOnTop = false {
        didSet { panelDefaults?.set(filtersOnTop, forKey: "fileSearch.panelFiltersOnTop") }
    }
    @Published var panelOptions = FileSearchOptions() {
        didSet { if panelOptions != oldValue && !changingFolder { refreshPanelFilters() } }
    }
    // A choice in the compact type strip belongs to the Files scope. The expanded filters can apply across scopes.
    private var fileScopeKinds = false
    @Published private(set) var filterFolder: FileSearchFolder?
    @Published private(set) var selectedFolderIsIndexed: Bool?
    @Published var indexedLocations: [FileSearchLocation] = [] {
        didSet { if indexedLocations != oldValue { refreshFolderCoverage() } }
    }
    private var usesPanelResults = false
    private static let pageSize = 60
    private var pageLimit = FileSearchModel.pageSize
    @Published private(set) var hasMoreResults = false
    var hasPanelFilters: Bool { appliedPanelOptions.hasFilters || filterFolder != nil }
    var appliedPanelOptions: FileSearchOptions {
        var options = panelOptions
        if fileScopeKinds && effectiveScope != .files { options.toggle(.any) }
        return options
    }
    var searchFolder: FileSearchFolder? {
        let folder = folder ?? keywordFolder
        guard let folder, let filterFolder else { return folder ?? filterFolder }
        return SearchVolume.contains(index.resolvedLocationPath(filterFolder.path), under: index.resolvedLocationPath(folder.path))
            ? filterFolder : folder
    }
    private var hasConflictingFolders: Bool {
        guard let folder = folder ?? keywordFolder, let filterFolder else { return false }
        let project = index.resolvedLocationPath(folder.path)
        let filter = index.resolvedLocationPath(filterFolder.path)
        return !SearchVolume.contains(filter, under: project) && !SearchVolume.contains(project, under: filter)
    }
    private var searchOptions: FileSearchOptions {
        var options = appliedPanelOptions
        options.showsMetadata = isExpanded
        options.recursive = filterFolder != nil
        return options
    }
    @Published var searchesContent = false {
        didSet {
            guard searchesContent != oldValue else { return }
            if !availableScopes.contains(scope) {
                changingFolder = true
                scope = .files
                changingFolder = false
                if isShown { refreshScope() }
            } else if searchesContent && !isShown && folder == nil && !inFileDialog {
                let preferred = resolvedNormalScope()
                if scope != preferred {
                    changingFolder = true
                    scope = preferred
                    changingFolder = false
                }
            } else if isShown {
                refreshScope()
            }
        }
    }
    @Published var scope: FileSearchScope = .files {
        didSet {
            guard scope != oldValue && !changingFolder else { return }
            if !inFileDialog && folder == nil {
                rememberedScope = scope
                persistLastScope(scope)
            }
            refreshScope()
        }
    }
    var defaultScope: FileSearchScope { searchesContent ? .all : .files }

    private func resolvedNormalScope() -> FileSearchScope {
        if let remembered = rememberedScope, availableScopes.contains(remembered) {
            return remembered
        }
        return availableScopes.contains(defaultScope) ? defaultScope : (availableScopes.first ?? .files)
    }
    @Published private(set) var folder: FileSearchFolder?
    private struct ReturnPoint {
        let path: String?
        let query: String
        let scope: FileSearchScope
        let selection: LauncherRow.ID
        let limit: Int
    }
    private var returnPoints: [ReturnPoint] = []
    private var changingFolder = false
    private var restoreFolderSelection: LauncherRow.ID?
    var returnsToProjects: Bool {
        if case .project? = returnPoints.last?.selection { return true }
        return false
    }

    @Published private(set) var inFileDialog = false
    private(set) var isSavePanel = false
    @Published var finderAccessDenied = false
    private var dialogFolderRows: [LauncherRow] = []
    private var dialogClipboardFolder: URL?
    private var primaryAction: FileAction { inFileDialog ? .goToFolder : .open }
    var includesSystemFeatures: Bool { folder == nil && !inFileDialog }
    var showsHomophoneBanner: Bool { rows.contains { $0.file?.isHomophone == true } }

    var availableScopes: [FileSearchScope] {
        if inFileDialog && folder == nil { return searchesContent ? [.all, .files, .contents] : [.files] }
        guard let folder else { return searchesContent ? FileSearchScope.allCases : [.files, .system] }
        return searchesContent && FileIndex.indexesContents(in: folder.path) ? [.all, .files, .contents] : [.files]
    }
    var effectiveScope: FileSearchScope { availableScopes.contains(scope) ? scope : .files }
    var searchesNames: Bool { effectiveScope == .all || effectiveScope == .files }
    @Published var compactPresentation: CompactSearchPresentation?
    var preferredCompactHeights: CompactSearchHeights {
        guard !isExpanded else { return .init() }
        let showsFileTypes = folder == nil && !inFileDialog && effectiveScope == .files
        return .init(fileTypes: showsFileTypes ? FileSearchView.fileTypeAreaHeight : 0,
                     results: FileSearchView.resultAreaHeight(resultCount: rows.count, hasSectionHeader: showsPinnedFolders || contentStart != nil,
                                                             showsStatus: showsStatus, previewing: isPreviewing,
                                                             showsHomophoneBanner: showsHomophoneBanner))
    }
    var compactLayout: CompactSearchPresentation {
        if let compactPresentation { return compactPresentation }
        let preferred = preferredCompactHeights
        return .init(visible: preferred, target: preferred)
    }

    private func updateFeatures() {
        featureResults = keywordFolder == nil && keywordTarget == nil && includesSystemFeatures && effectiveScope != .contents && parsedQuery.isPlainName && parsedQuery.alternatives.isEmpty && parsedQuery.filters.isEmpty
            && (!hasPanelFilters || effectiveScope == .system)
            ? SystemFeature.search(query, browse: effectiveScope == .system) : []
    }

    private func refreshScope() {
        parseKeyword()
        closeQuickLook(refocus: false)
        pendingStaleClear?.cancel()
        pendingStaleClear = nil
        invalidateContentSearch()
        pendingSelectionAction = nil
        if fileScopeKinds {
            nameResultsQuery = nil
            directoryStatus = nil
        }
        updateFeatures()
        merge(resetSelection: true)
        if usesPanelResults || !searchesNames || nameResultsQuery != query { searchNames(resetSelection: false) }
        scheduleContentSearch()
    }
    /// 内容搜索已经发出去、结果还没回来
    @Published private(set) var searchingContent = false
    /// 鼠标停在哪一条上（各行自行局部响应悬停，不再触发整个面板重绘）。移开后补刷悬停期间暂缓的结果。
    var hoveredPath: String? {
        didSet {
            if hoveredPath == nil && hasDeferredRefresh {
                flushDeferredRefresh()
            }
        }
    }
    /// 点了一次“删除”的那一条，等着再点一次“确定删除”（过几秒自动取消）
    @Published private(set) var confirmingDelete: String?
    /// 自测用：显示着的按钮在窗口里的位置（左上角为原点）
    var buttonFrames: [FileRowButton.Slot: CGRect] = [:]
    /// 搜索框开着
    var isShown = false {
        didSet {
            if isShown != oldValue {
                index.setPanelVisible(isShown)
                contentIndex.setPanelVisible(isShown)
            }
            if !isShown {
                cancelRename(refocus: false)
                clearStatusNotice()
                clearDeferredRefresh()
                dismissExcludedBanner()
                closeQuickLook(refocus: false)
                pendingSelectionAction = nil
                pendingStaleClear?.cancel()
                pendingStaleClear = nil
                if showsSearchingSpinner { showsSearchingSpinner = false }
                pendingIndexRefresh?.cancel()
                pendingIndexRefresh = nil
                cancelPendingIcons()
                // 关闭后停止全局属性读取和临时目录枚举。切词时暂留的上一批结果不能带到下次打开。
                let showingStaleRows = waitingForNames || (searchingContent && contentResultsQuery != query)
                activeNameSearch?.closePanel()
                if activeNameSearch?.isCancelled() == true { activeNameSearch = nil }
                namesNeedRefresh = false
                invalidateContentSearch()
                searchingContent = false
                if showingStaleRows { merge(resetSelection: false) }
                restoreFolderSelection = nil
                iconCache.removeAllObjects()
                thumbnailCache.clear()
                cancelContentInspectorLoad()
                contentMatches = nil
                contentMatchCache.removeAll()
            }
        }
    }

    let index: FileIndex
    let contentIndex: ContentIndex
    private var pins: PinnedSearchFolders
    @Published private(set) var savedSearches: SavedFileSearches
    /// 打开过的文件排在前面
    var history: OpenHistory?
    /// 搜索词历史（空框 ↑ 与 ⌥↑/⌥↓ 回溯）
    var queryHistory: SearchQueryHistory? {
        didSet { syncRecentQueries() }
    }
    var onAction: (FileSearchResult, FileAction) -> Void = { _, _ in }
    var onDialogFolder: (PinnedSearchFolder) -> Void = { _ in }
    var onFinderWindow: (CGWindowID) -> Void = { _ in }
    var onFeature: (SystemFeature) -> Void = { _ in }
    var onClose: () -> Void = {}
    var onShowResultMenu: () -> Void = {}
    var onShowSyntaxMenu: () -> Void = {}
    var onChooseFolder: () -> Void = {}
    var onAddLocation: (String) -> Void = { _ in }
    var onEditKeyword: (PinnedSearchFolder) -> Void = { _ in }
    var onSaveFilters: () -> Void = {}
    var onEditBounds: (FileSearchRangeKind) -> Void = { _ in }
    var onExcludeFolder: (String) -> Void = { _ in }
    var onUndoExcludeFolder: (String) -> Void = { _ in }
    var onReplaceExcludedFolder: (String, String) -> Void = { _, _ in }

    var finderFolder: FinderSearchFolder?
    @Published private(set) var directoryStatus: FileNameSearch.DirectoryStatus?
    private var parsedQuery = FileMatcher.Query("")
    // 等待新结果的几十毫秒内，旧行保留与它们对应的高亮，不随每一键重排两次。
    private var displayedQuery = FileMatcher.Query("")
    private var displayedText = ""
    var showingPreviousResults: Bool { !rows.isEmpty && displayedText != query }
    private var rowQuery: FileMatcher.Query { showingPreviousResults ? displayedQuery : parsedQuery }
    private var keywordFolder: FileSearchFolder?
    private var keywordTarget: PinnedSearchFolder?
    private var searchText = ""

    private func parseKeyword() {
        let match = folder == nil && effectiveScope != .system ? pins.resolve(query) : nil
        keywordTarget = match?.rest == nil && filterFolder == nil ? match?.project : nil
        if let match, let rest = match.rest {
            if keywordFolder?.path != match.project.path { keywordFolder = FileSearchFolder(path: match.project.path) }
            searchText = rest
        } else {
            keywordFolder = nil
            searchText = query
        }
        parsedQuery = FileMatcher.Query(searchText)
    }

    func setKeyword(_ text: String, for path: String) -> Bool {
        guard pins.setKeyword(text, for: path) else { return false }
        merge(resetSelection: false)
        return true
    }
    @Published private var activeNameSearch: FileNameRequest?
    /// 仅当检索超过 100ms 仍未返回时才显示“正在搜索…”转圈，避免正常 3-10ms 检索抢占主线程建 ProgressView。
    @Published private(set) var showsSearchingSpinner = false
    private var namesNeedRefresh = false
    private var deferredNameRefresh = false
    private var deferredContentRefresh = false
    private var excludedBannerTimeout: DispatchWorkItem?
    private var pendingStaleClear: DispatchWorkItem?
    private var pendingIndexRefresh: DispatchWorkItem?
    private var lastIndexRefreshAt: TimeInterval = 0
    private var nameResults: [FileSearchResult] = []
    private var nameResultsQuery: String?
    private enum SelectionAction { case open, reveal, preview }
    private var pendingSelectionAction: SelectionAction?
    private var contentResults: [FileSearchResult] = []
    private var contentResultsQuery: String?
    private var contentCancelled = Locked(false)
    private var pendingContentSearch: DispatchWorkItem?
    private var contentNeedsRefresh = false
    private var deleteTimeout: DispatchWorkItem?
    private var iconLoadTimer: DispatchWorkItem?
    private var iconUpdateFlushWork: DispatchWorkItem?
    private var iconLoadGeneration = 0
    private var pendingIconFiles: [String: FileSearchResult] = [:]
    private var activeIconTasks: [String: Task<Void, Never>] = [:]
    private let iconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 300
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()
    private static let typeIconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        return cache
    }()
    private var keepCompactNames = false
    private var subscriptions: Set<AnyCancellable> = []

    /// 有内容结果时，文件名结果最多显示几条，免得内容结果被挤到很下面
    static let maxNameResultsWithContent = 6

    init(index: FileIndex, contentIndex: ContentIndex, pinDefaults: UserDefaults? = nil) {
        self.index = index
        self.contentIndex = contentIndex
        panelDefaults = pinDefaults
        showsPanelFilters = pinDefaults?.object(forKey: "fileSearch.panelFiltersVisible") as? Bool ?? true
        filtersOnTop = pinDefaults?.bool(forKey: "fileSearch.panelFiltersOnTop") ?? false
        if let rawMode = pinDefaults?.string(forKey: "fileSearch.expandedViewMode"),
           let mode = FileSearchExpandedViewMode(rawValue: rawMode) {
            expandedViewMode = mode
        }
        if let storedTile = pinDefaults?.object(forKey: "fileSearch.galleryTileSize") as? Double, storedTile >= 96, storedTile <= 220 {
            galleryTileSize = CGFloat(storedTile)
        }
        if let rawScope = pinDefaults?.object(forKey: Self.lastScopeKey) as? Int,
           let savedScope = FileSearchScope(rawValue: rawScope) {
            rememberedScope = savedScope
        }
        lastNormalQuery = pinDefaults?.string(forKey: Self.lastQueryKey) ?? ""
        pins = PinnedSearchFolders(defaults: pinDefaults)
        savedSearches = SavedFileSearches(defaults: pinDefaults)
        // 索引建好、文件有变化时，按现在的关键词重新搜一次。扫描外接硬盘时一秒会有好几次，合并防抖且选中的那条不动。
        index.$fileCount
            .dropFirst()
            // 改名和移动常常不改变数量，也要刷新当前搜索。
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.isShown else { return }
                // 从首个通知起固定合并窗口，连续的扫描批次不能无限推迟同一查询。
                guard self.pendingIndexRefresh == nil else { return }
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.isShown else { return }
                    self.pendingIndexRefresh = nil
                    self.lastIndexRefreshAt = ProcessInfo.processInfo.systemUptime
                    self.refreshFolderCoverage()
                    guard self.searchesNames,
                          !self.query.isEmpty || self.folder != nil || self.hasPanelFilters else { return }
                    // 鼠标停在结果列表上时暂缓重排，避免正要点击的行突然跳走；移开指针后立刻刷新。
                    if self.isRenaming { self.deferredNameRefresh = true; return }
                    if self.hasHoveredResult {
                        self.deferredNameRefresh = true
                        if !self.hasDeferredRefresh { self.hasDeferredRefresh = true }
                        return
                    }
                    // 只重搜文件名：内容搜索不跟着重来，不然文件一直在变时（扫描外接硬盘、装依赖）内容结果总被丢掉
                    if self.activeNameSearch == nil {
                        self.searchNames(resetSelection: false)
                    } else {
                        self.namesNeedRefresh = true
                    }
                }
                self.pendingIndexRefresh = work
                // 空闲稳态下收到新文件变动立刻在下一轮主循环刷新，消除 16-48ms 人为等待；
                // 活跃扫描或高频连续变动期间继续按窗口合并防抖。
                let scanning = self.index.isIndexing || self.index.isScanningDrives
                let quiet = ProcessInfo.processInfo.systemUptime - self.lastIndexRefreshAt >= 0.08
                if !scanning && quiet {
                    DispatchQueue.main.async(execute: work)
                } else {
                    let delay = self.rows.isEmpty ? 16 : (scanning ? 120 : 40)
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay), execute: work)
                }
            }
            .store(in: &subscriptions)
        // 正文改写、收录范围变化也需要刷新，即使文档总数相同。
        contentIndex.resultsDidChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.isShown, self.searchesTextForQuery else { return }
                if self.isRenaming { self.deferredContentRefresh = true; return }
                if self.hasHoveredResult {
                    self.deferredContentRefresh = true
                    if !self.hasDeferredRefresh { self.hasDeferredRefresh = true }
                    return
                }
                if self.searchingContent { self.contentNeedsRefresh = true }
                else { self.scheduleContentSearch() }
            }
            .store(in: &subscriptions)
    }

    private var hasHoveredResult: Bool {
        guard let hoveredPath else { return false }
        return rows.contains { $0.file?.path == hoveredPath }
    }

    func flushDeferredRefresh() {
        guard !isRenaming else { return }
        let needsNames = deferredNameRefresh
        let needsContent = deferredContentRefresh
        clearDeferredRefresh()
        guard isShown else { return }
        if needsNames && searchesNames && (!query.isEmpty || folder != nil || hasPanelFilters) {
            if activeNameSearch == nil { searchNames(resetSelection: false) }
            else { namesNeedRefresh = true }
        }
        if needsContent && searchesTextForQuery {
            if searchingContent { contentNeedsRefresh = true }
            else { scheduleContentSearch() }
        }
    }

    private func clearDeferredRefresh() {
        deferredNameRefresh = false
        deferredContentRefresh = false
        if hasDeferredRefresh { hasDeferredRefresh = false }
    }

    private var searchesTextForQuery: Bool {
        searchesContent && (effectiveScope == .contents || (effectiveScope == .all && parsedQuery.directoryInput == nil))
    }

    /// 内容结果从第几条开始（在这里显示“文件内容”的小标题）；没有内容结果、或者只看内容时为 nil
    var contentStart: Int? {
        effectiveScope == .all && panelOptions.order == .relevance ? rows.firstIndex { $0.file?.snippet != nil } : nil
    }

    var showsPinnedFolders: Bool {
        showsHomeFolders && !inFileDialog && !pins.folders.isEmpty
    }

    private var showsHomeFolders: Bool {
        folder == nil && !hasPanelFilters && searchesNames && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 只看内容时，打的字太少还不会搜
    var needsLongerQuery: Bool {
        effectiveScope == .contents && !query.trimmingCharacters(in: .whitespaces).isEmpty && !parsedQuery.branches.contains { ContentIndex.qualifies($0.contentText) }
    }

    var hasOnlyFileFilters: Bool { !parsedQuery.filters.isEmpty && parsedQuery.matchesByName }

    var nameHighlightTerms: [String] {
        guard parsedQuery.directoryInput?.listsChildren != true else { return [] }
        return parsedQuery.branches.flatMap { branch in
            branch.terms.map(\.text) + branch.filters.patterns.flatMap(\.highlights)
        }
    }

    func nameHighlightRanges(for result: FileSearchResult) -> [Range<String.Index>] {
        let parsedQuery = rowQuery
        guard parsedQuery.directoryInput?.listsChildren != true else { return [] }
        var terms: [String] = []
        var highlights: [Range<String.Index>] = []
        for branch in parsedQuery.branches {
            if !parsedQuery.alternatives.isEmpty && !branch.filters.accepts(result) { continue }
            // 正文行的普通词匹配摘要。只有明确针对名称的条件才在标题处高亮。
            if result.snippet == nil { terms += branch.terms.map(\.text) }
            else if !ContentIndex.qualifies(branch.contentText) { continue }
            for pattern in branch.filters.patterns { terms += pattern.highlights }
            for pattern in branch.filters.fuzzy where !pattern.excluded {
                highlights += pattern.ranges(in: result.name)
            }
        }
        if !terms.isEmpty {
            highlights += TextHighlight.ranges(in: result.name, terms: terms, includePinyin: result.snippet == nil)
        }
        return highlights
    }

    func nameHighlightNSRanges(for result: FileSearchResult) -> [NSRange] {
        let parsedQuery = rowQuery
        guard parsedQuery.directoryInput?.listsChildren != true else { return [] }
        var terms: [String] = []
        var fuzzyRanges: [NSRange] = []
        for branch in parsedQuery.branches {
            if !parsedQuery.alternatives.isEmpty && !branch.filters.accepts(result) { continue }
            if result.snippet == nil { terms += branch.terms.map(\.text) }
            else if !ContentIndex.qualifies(branch.contentText) { continue }
            for pattern in branch.filters.patterns { terms += pattern.highlights }
            for pattern in branch.filters.fuzzy where !pattern.excluded {
                fuzzyRanges += pattern.ranges(in: result.name).map { NSRange($0, in: result.name) }
            }
        }
        if terms.isEmpty { return fuzzyRanges }
        let direct = TextHighlight.utf16Ranges(in: result.name, terms: terms, includePinyin: result.snippet == nil)
        return fuzzyRanges.isEmpty ? direct : direct + fuzzyRanges
    }

    var folderHighlightTerms: [String] {
        rowQuery.branches.filter(\.usesFolderWords).flatMap { $0.terms.map(\.text) }
    }

    var contentHighlightTerms: [String] { parsedQuery.branches.flatMap(\.contentTerms) }

    func contentHighlightTerms(for result: FileSearchResult) -> [String] {
        let parsedQuery = rowQuery
        if parsedQuery.alternatives.isEmpty { return parsedQuery.contentTerms }
        return parsedQuery.alternatives.filter {
            $0.filters.types.acceptsDocuments && $0.filters.accepts(fileAt: result.path)
                && (result.metadata == nil || $0.filters.accepts(result.metadata))
        }.flatMap(\.contentTerms)
    }

    /// Tab、Shift+Tab 切换范围
    func cycleScope(reverse: Bool) {
        let choices = availableScopes
        let i = choices.firstIndex(of: effectiveScope) ?? 0
        scope = choices[(i + (reverse ? choices.count - 1 : 1)) % choices.count]
    }

    /// 等待文件名或正文时保留状态位置，避免结果卡反复消失；首字快速检索 100ms 内不闪烁转圈条。
    var showsStatus: Bool {
        guard rows.isEmpty else { return false }
        if waitingForNames && !showsSearchingSpinner && !searchingContent { return false }
        return !query.trimmingCharacters(in: .whitespaces).isEmpty || ((folder != nil || hasPanelFilters) && searchesNames)
    }

    static func clearPersistedSession(in defaults: UserDefaults?) {
        defaults?.removeObject(forKey: lastScopeKey)
        defaults?.removeObject(forKey: lastQueryKey)
    }

    func clearPersistedSession() {
        rememberedScope = nil
        lastNormalQuery = ""
        lastNormalSelectedID = nil
        lastNormalExpanded = false
        lastNormalInspectorOpen = false
        lastNormalFolder = nil
        lastNormalFolderScope = nil
        lastNormalFilterFolder = nil
        lastNormalPanelOptions = FileSearchOptions()
        lastNormalFileScopeKinds = false
        lastNormalReturnPoints.removeAll()
        hasSavedNormalSession = false
        lastRecordedQuery = nil
        returnPoints.removeAll()
        isExpanded = false
        usesPanelResults = false
        showsContentInspector = false
        changingFolder = true
        folder = nil
        filterFolder = nil
        fileScopeKinds = false
        panelOptions = FileSearchOptions()
        scope = defaultScope
        query = ""
        changingFolder = false
        activeNameSearch?.cancel()
        activeNameSearch = nil
        pendingStaleClear?.cancel()
        pendingStaleClear = nil
        if showsSearchingSpinner { showsSearchingSpinner = false }
        cancelPendingIcons()
        nameResults = []
        nameResultsQuery = nil
        contentResults = []
        contentResultsQuery = nil
        rows = []
        selection = 0
        Self.clearPersistedSession(in: panelDefaults)
        syncRecentQueries()
    }

    func saveSessionForHide() {
        recordCurrentQuery()
        guard !inFileDialog else { return }
        hasSavedNormalSession = true
        lastNormalSelectedID = selectedRow?.id
        lastNormalExpanded = isExpanded
        lastNormalInspectorOpen = showsContentInspector
        lastNormalFolder = folder
        lastNormalFolderScope = folder != nil ? effectiveScope : nil
        lastNormalFilterFolder = filterFolder
        lastNormalPanelOptions = panelOptions
        lastNormalFileScopeKinds = fileScopeKinds
        lastNormalReturnPoints = returnPoints
        lastNormalQuery = query
        if folder == nil {
            // 内容搜索关闭时自动退回 .files 是系统降级，不要覆盖用户原本的偏好，避免日后开启内容搜索时被锁死在“文件”。
            if searchesContent || effectiveScope != .files {
                rememberedScope = effectiveScope
                persistLastScope(effectiveScope)
            }
            persistLastQuery(query)
        } else if let root = returnPoints.first {
            if searchesContent || root.scope != .files {
                rememberedScope = root.scope
                persistLastScope(root.scope)
            }
            persistLastQuery(root.query)
        }
    }

    private func persistLastScope(_ value: FileSearchScope) {
        guard let panelDefaults else { return }
        if (panelDefaults.object(forKey: Self.lastScopeKey) as? Int) != value.rawValue {
            panelDefaults.set(value.rawValue, forKey: Self.lastScopeKey)
        }
    }

    private func persistLastQuery(_ value: String) {
        guard let panelDefaults else { return }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.count > SearchQueryHistory.maxLength {
            if panelDefaults.object(forKey: Self.lastQueryKey) != nil {
                panelDefaults.removeObject(forKey: Self.lastQueryKey)
            }
        } else if panelDefaults.string(forKey: Self.lastQueryKey) != value {
            panelDefaults.set(value, forKey: Self.lastQueryKey)
        }
    }

    private func restoredAccessibleFolder(_ saved: FileSearchFolder?) -> FileSearchFolder? {
        guard let saved else { return nil }
        let resolved = index.resolvedLocationPath(saved.path)
        let mounts = SearchVolume.mounted()
        if let mount = mounts.filter({ $0.contains(resolved) }).max(by: { $0.path.count < $1.path.count }), !mount.isLocal {
            return FileSearchFolder(path: resolved)
        }
        if indexedLocations.contains(where: { $0.share != nil && SearchVolume.contains(saved.path, under: $0.path) }) {
            return FileSearchFolder(path: resolved)
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return FileSearchFolder(path: resolved)
    }

    func selectRow(at index: Int) {
        restoreFolderSelection = nil
        guard rows.indices.contains(index) else { return }
        selection = index
    }

    private func syncRecentQueries() {
        let next = queryHistory?.items ?? []
        if recentQueries != next { recentQueries = next }
    }

    func finalizeFocusAfterShow(selectAll: Bool) {
        focusToken += 1
        if selectAll && !query.isEmpty {
            selectAllToken += 1
        }
    }

    func clearQuery() {
        recordCurrentQuery()
        query = ""
        if !inFileDialog && folder == nil {
            lastNormalQuery = ""
            persistLastQuery("")
        }
        focusSearch()
    }

    func applyHistoryQuery(_ text: String) {
        let cleaned = SearchQueryHistory.normalize(text)
        guard !cleaned.isEmpty else { return }
        queryHistoryNav.reset()
        queryHistoryCursor = nil
        historyArrowBrowseActive = false
        query = cleaned
        focusSearch()
    }

    func clearQueryHistory() {
        queryHistory?.clear()
        queryHistoryNav.reset()
        queryHistoryCursor = nil
        historyArrowBrowseActive = false
        lastRecordedQuery = nil
        syncRecentQueries()
        focusSearch()
    }

    func prepareForShow(inFileDialog: Bool = false, isSavePanel: Bool = false,
                        dialogFinderFolder: FinderSearchFolder? = nil, dialogClipboardFolder: URL? = nil,
                        preserveQuery: Bool = false, openExpanded: Bool = false,
                        triggersFocus: Bool = true) {
        let wasInFileDialog = self.inFileDialog
        self.inFileDialog = inFileDialog
        self.isSavePanel = inFileDialog && isSavePanel
        self.dialogClipboardFolder = inFileDialog ? dialogClipboardFolder : nil
        finderAccessDenied = false
        dialogFolderRows = inFileDialog ? dialogSuggestions(finder: dialogFinderFolder) : []
        clearDeferredRefresh()
        dismissExcludedBanner()
        cancelRename(refocus: false)
        clearStatusNotice()
        queryHistoryNav.reset()
        queryHistoryCursor = nil
        historyArrowBrowseActive = false
        lastRecordedQuery = nil
        hoveredPath = nil
        isNavigatingGrid = false
        contentInspectorUserDismissed = false
        contentMatches = nil
        contentInspectorTermFilter = nil
        contentInspectorMatchIndex = 0
        syncRecentQueries()

        if preserveQuery && !inFileDialog {
            let restoredFolder: FileSearchFolder?
            let restoredReturnPoints: [ReturnPoint]
            let keptQuery: String
            if hasSavedNormalSession, let savedFolder = lastNormalFolder {
                if let validFolder = restoredAccessibleFolder(savedFolder) {
                    restoredFolder = validFolder
                    restoredReturnPoints = lastNormalReturnPoints
                    keptQuery = lastNormalQuery
                } else {
                    restoredFolder = nil
                    restoredReturnPoints = []
                    keptQuery = lastNormalReturnPoints.first?.query ?? ""
                }
            } else {
                restoredFolder = nil
                restoredReturnPoints = []
                keptQuery = (hasSavedNormalSession || wasInFileDialog)
                    ? lastNormalQuery
                    : (!query.isEmpty ? query : lastNormalQuery)
            }

            let restoredFilterFolder = hasSavedNormalSession ? restoredAccessibleFolder(lastNormalFilterFolder) : nil
            let restoredOptions = hasSavedNormalSession ? lastNormalPanelOptions : FileSearchOptions()
            let restoredFileScopeKinds = hasSavedNormalSession ? lastNormalFileScopeKinds : false
            let targetScope: FileSearchScope = {
                if let targetFolder = restoredFolder {
                    let allowed: [FileSearchScope] = searchesContent && FileIndex.indexesContents(in: targetFolder.path)
                        ? [.all, .files, .contents] : [.files]
                    if let savedFolderScope = lastNormalFolderScope, allowed.contains(savedFolderScope) { return savedFolderScope }
                    if let remembered = rememberedScope, allowed.contains(remembered) { return remembered }
                    return allowed.contains(defaultScope) ? defaultScope : .files
                }
                return resolvedNormalScope()
            }()

            let hasRestoredFilters = restoredOptions.hasFilters || restoredFilterFolder != nil
            let targetExpanded = openExpanded || (hasSavedNormalSession && lastNormalExpanded
                && (!keptQuery.isEmpty || hasRestoredFilters || restoredFolder != nil))
            let targetInspector = targetExpanded && hasSavedNormalSession && lastNormalInspectorOpen
                && searchesContent && targetScope != .system

            let canReuseLiveState = !wasInFileDialog
                && folder?.path == restoredFolder?.path
                && filterFolder?.path == restoredFilterFolder?.path
                && effectiveScope == targetScope
                && query == keptQuery
                && panelOptions == restoredOptions
                && fileScopeKinds == restoredFileScopeKinds
                && isExpanded == targetExpanded
                && (!rows.isEmpty || (keptQuery.isEmpty && !hasRestoredFilters && restoredFolder == nil))

            openedDirectlyExpanded = openExpanded || targetExpanded
            isExpanded = targetExpanded
            usesPanelResults = targetExpanded
            returnPoints = restoredReturnPoints

            if canReuseLiveState {
                changingFolder = true
                folder = restoredFolder
                filterFolder = restoredFilterFolder
                fileScopeKinds = restoredFileScopeKinds
                panelOptions = restoredOptions
                scope = targetScope
                changingFolder = false
                refreshFolderCoverage()
                updateFeatures()
                if let id = lastNormalSelectedID, let idx = rows.firstIndex(where: { $0.id == id }) {
                    selection = idx
                }
                restoreFolderSelection = lastNormalSelectedID
                if !keptQuery.isEmpty || folder != nil || hasPanelFilters {
                    searchNames(resetSelection: false)
                    scheduleContentSearch()
                } else {
                    merge(resetSelection: false)
                }
                showsContentInspector = targetInspector
                if showsContentInspector {
                    refreshContentInspectorForSelection(immediate: true)
                }
                if triggersFocus { focusToken += 1 }
            } else {
                showsContentInspector = false
                changingFolder = true
                fileScopeKinds = restoredFileScopeKinds
                panelOptions = restoredOptions
                filterFolder = restoredFilterFolder
                changingFolder = false
                navigate(to: restoredFolder?.path, query: keptQuery, scope: targetScope, selecting: lastNormalSelectedID,
                         triggersFocus: triggersFocus)
                showsContentInspector = targetInspector
            }
            if triggersFocus && !keptQuery.isEmpty {
                selectAllToken += 1
            }
            return
        }

        returnPoints.removeAll()
        openedDirectlyExpanded = openExpanded
        isExpanded = openExpanded
        usesPanelResults = openExpanded
        showsContentInspector = false
        changingFolder = true
        fileScopeKinds = false
        panelOptions = FileSearchOptions()
        filterFolder = nil
        changingFolder = false
        let resetScope: FileSearchScope = if inFileDialog {
            searchesContent ? .all : .files
        } else {
            defaultScope
        }
        navigate(to: nil, query: "", scope: resetScope, selecting: nil, triggersFocus: triggersFocus)
    }

    private func dialogSuggestions(finder: FinderSearchFolder?) -> [LauncherRow] {
        var rows: [LauncherRow] = []
        var seen: Set<String> = []
        func append(path: String, name: String?, source: DialogFolderSource) {
            guard path.hasPrefix("/") else { return }
            let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            guard seen.insert(url.path).inserted else { return }
            rows.append(.dialogFolder(.init(path: url.path, name: name ?? url.lastPathComponent), source))
        }
        if let finder {
            if let path = finder.path { append(path: path, name: finder.title, source: .finder) }
            else if let id = finder.windowID { rows.append(.finderWindow(id, finder.title)) }
        }
        if let clip = dialogClipboardFolder {
            append(path: clip.path, name: clip.lastPathComponent, source: .clipboard)
        }
        for folder in pins.folders { append(path: folder.path, name: folder.name, source: .pinned) }
        for path in history?.recentDialogFolders ?? [] { append(path: path, name: nil, source: .recent) }
        return rows
    }

    func resolveFinderWindow(_ id: CGWindowID, url: URL?) {
        guard case .finderWindow(id, let title) = dialogFolderRows.first else { return }
        let finder = url.map { FinderSearchFolder(path: $0.path, title: title) }
        dialogFolderRows = dialogSuggestions(finder: finder)
        if showsHomeFolders { merge(resetSelection: false) }
    }

    func toggleExpanded() {
        isExpanded.toggle()
        if !usesPanelResults {
            usesPanelResults = true
            merge(resetSelection: false)
            searchNames(resetSelection: false)
            scheduleContentSearch()
        } else if isExpanded {
            if nameResults.contains(where: { $0.metadata == nil }) {
                searchNames(resetSelection: false)
            }
            if contentResults.contains(where: { $0.metadata == nil }) {
                scheduleContentSearch()
            }
        }
        if isExpanded {
            if expandedViewMode == .gallery { merge(resetSelection: false) }
            refreshContentInspectorForSelection(immediate: true)
        } else {
            if expandedViewMode == .gallery { merge(resetSelection: false) }
            cancelContentInspectorLoad()
        }
        focusSearch()
    }

    var canUseGalleryView: Bool {
        isExpanded && effectiveScope != .system && !showsPinnedFolders && !inFileDialog
    }

    var isGalleryViewActive: Bool {
        canUseGalleryView && expandedViewMode == .gallery
    }

    func toggleContentInspector() {
        guard isExpanded && effectiveScope != .system else { return }
        showsContentInspector.toggle()
        contentInspectorUserDismissed = !showsContentInspector
        focusSearch()
    }

    func dismissContentInspector() {
        showsContentInspector = false
        contentInspectorUserDismissed = true
        focusSearch()
    }

    func toggleContentInspectorTerm(_ term: String) {
        if contentInspectorTermFilter?.caseInsensitiveCompare(term) == .orderedSame {
            contentInspectorTermFilter = nil
        } else {
            contentInspectorTermFilter = term
        }
        contentInspectorMatchIndex = 0
    }

    func cycleContentContextRadius() {
        contentContextRadius = (contentContextRadius + 1) % 3
        contentMatchCache.removeAll()
        refreshContentInspectorForSelection(immediate: true)
    }

    func stepContentMatch(_ delta: Int) {
        guard let matches = contentMatches, matches.path == selectedResult?.path else { return }
        let list: [ContentDocumentMatches.Occurrence]
        if let term = contentInspectorTermFilter {
            list = matches.occurrences.filter { occ in
                occ.matchedTerms.contains { $0.caseInsensitiveCompare(term) == .orderedSame }
            }
        } else {
            list = matches.occurrences
        }
        guard !list.isEmpty else { return }
        contentInspectorMatchIndex = (contentInspectorMatchIndex + delta + list.count) % list.count
    }

    private func cancelContentInspectorLoad() {
        pendingContentMatchWork?.cancel()
        pendingContentMatchWork = nil
        contentMatchCancelled.set(true)
        contentMatchCancelled = Locked(false)
        if loadingContentMatches { loadingContentMatches = false }
    }

    private func refreshContentInspectorForSelection(immediate: Bool = false) {
        cancelContentInspectorLoad()
        guard isShown, isExpanded, !isPreviewing, effectiveScope != .system, let result = selectedResult else {
            if contentMatches != nil { contentMatches = nil }
            return
        }
        if result.snippet != nil, !showsContentInspector, !contentInspectorUserDismissed {
            showsContentInspector = true
            return
        }
        guard showsContentInspector else { return }
        let terms = contentHighlightTerms(for: result)
        guard !terms.isEmpty, !result.isDirectory else {
            contentMatches = nil
            contentInspectorMatchIndex = 0
            return
        }
        let cacheKey = "\(result.path)|\(terms.joined(separator: "\u{1F}"))|\(contentContextRadius)"
        if let cached = contentMatchCache[cacheKey] {
            contentMatches = cached
            contentInspectorMatchIndex = 0
            loadingContentMatches = false
            return
        }
        loadingContentMatches = true
        let cancelled = contentMatchCancelled
        let path = result.path
        let radius = contentContextRadius
        let work = DispatchWorkItem { [weak self] in
            guard let self, !cancelled.get() else { return }
            self.contentIndex.documentMatches(forPath: path, terms: terms, contextRadius: radius, cancelled: cancelled) { [weak self] loaded in
                guard let self, self.contentMatchCancelled === cancelled else { return }
                self.loadingContentMatches = false
                if let loaded {
                    if self.contentMatchCache.count >= 8 { self.contentMatchCache.removeAll(keepingCapacity: true) }
                    self.contentMatchCache[cacheKey] = loaded
                }
                self.contentMatches = loaded
                self.contentInspectorMatchIndex = 0
            }
        }
        pendingContentMatchWork = work
        if immediate {
            work.perform()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(55), execute: work)
        }
    }

    func focusSearch() { focusToken += 1 }

    func toggleFileKind(_ kind: FileSearchKind, inCompactStrip: Bool = false) {
        var options = appliedPanelOptions
        options.toggle(kind)
        let scoped = inCompactStrip && !options.kinds.isEmpty
        let changedScope = scoped != fileScopeKinds
        fileScopeKinds = scoped
        if options != panelOptions { panelOptions = options }
        else if changedScope { refreshPanelFilters() }
    }

    func searchOnce(in path: String) {
        setFilterFolder(path)
        if !isExpanded { toggleExpanded() }
        focusSearch()
    }

    var canChooseSearchFolder: Bool {
        searchesNames && !inFileDialog && searchFolder == nil && !hasPanelFilters && directoryStatus == nil
            && parsedQuery.isPlainName && parsedQuery.scopedDirectory == nil && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func setFilterFolder(_ path: String?) {
        guard path != filterFolder?.path else { return }
        selectedFolderIsIndexed = nil
        filterFolder = path.map(FileSearchFolder.init(path:))
        refreshFolderCoverage()
        refreshPanelFilters()
    }

    private func refreshFolderCoverage() {
        guard let path = (filterFolder ?? folder)?.path else { selectedFolderIsIndexed = nil; return }
        index.isFolderIndexed(path) { [weak self] indexed in
            guard let self, (self.filterFolder ?? self.folder)?.path == path else { return }
            if self.selectedFolderIsIndexed != indexed { self.selectedFolderIsIndexed = indexed }
        }
    }

    var canSaveFilters: Bool { hasPanelFilters || folder != nil || panelOptions.order != .relevance }

    func saveFilters(named name: String) -> Bool {
        guard canSaveFilters else { return false }
        return savedSearches.add(name: name, folder: searchFolder?.path, options: appliedPanelOptions)
    }

    func applySavedFilters(_ saved: SavedFileSearch) {
        changingFolder = true
        selectedFolderIsIndexed = nil
        if folder != nil {
            folder = nil
            returnPoints.removeAll()
        }
        fileScopeKinds = false
        panelOptions = saved.options
        filterFolder = saved.folder.map(FileSearchFolder.init(path:))
        changingFolder = false
        refreshFolderCoverage()
        refreshPanelFilters()
    }

    func removeSavedFilters(_ id: UUID) { savedSearches.remove(id) }

    func clearPanelFilters() {
        let order = panelOptions.order
        changingFolder = true
        filterFolder = nil
        fileScopeKinds = false
        panelOptions = FileSearchOptions(order: order)
        changingFolder = false
        refreshFolderCoverage()
        refreshPanelFilters()
    }

    private func refreshPanelFilters() {
        parseKeyword()
        pageLimit = Self.pageSize
        closeQuickLook(refocus: false)
        cancelDelete()
        pendingSelectionAction = nil
        activeNameSearch?.cancel()
        invalidateContentSearch()
        nameResultsQuery = nil
        contentResultsQuery = nil
        directoryStatus = nil
        updateFeatures()
        merge(resetSelection: true)
        searchNames(resetSelection: false)
        scheduleContentSearch()
        focusSearch()
    }

    var isLoadingResults: Bool { activeNameSearch != nil || searchingContent }
    var isLoadingMore: Bool { pageLimit > Self.pageSize && isLoadingResults && !waitingForNames }
    var visiblePageRows = 10

    func loadMoreResults(refocus: Bool = true) {
        guard hasMoreResults, !isLoadingResults, !isRenaming, refocus || (isShown && isExpanded && !isPreviewing) else { return }
        let needsNames = searchesNames && (nameResultsQuery != query || nameResults.count > pageLimit)
        let needsContents = canSearchCurrentContent && (contentResultsQuery != query || contentResults.count > pageLimit)
        // 自动滚动时逐步增大批次，减少长列表重排。手动、正文和临时目录仍只取一页。
        let continuous = !refocus && needsNames && !needsContents && searchFolder == nil
            && parsedQuery.isPlainName && parsedQuery.scopedDirectory == nil && !searchOptions.needsMetadata
            && !parsedQuery.needsMetadata
        pageLimit += continuous ? min(pageLimit, Self.pageSize * 4) : Self.pageSize
        if needsNames { searchNames(resetSelection: false) }
        if needsContents { scheduleContentSearch() }
        if !isLoadingResults { merge(resetSelection: false) }
        if refocus { focusSearch() }
    }

    func approachLastRow() {
        guard let last = rows.last else { return }
        approachPageEnd(rows.count - 1, id: last.id)
    }

    private var pageLoadScheduled = false

    func approachPageEnd(_ position: Int, id: LauncherRow.ID) {
        let lead = min(20, max(12, visiblePageRows + 6))
        guard !pageLoadScheduled, isShown, isExpanded, usesPanelResults, hasMoreResults, !isLoadingResults, !isPreviewing,
              position >= rows.count - lead, rows.indices.contains(position), rows[position].id == id else { return }
        // onAppear 正在布置新行。下一轮主循环再发布加载状态，避免在同一次布局中重排整张列表。
        let count = rows.count, text = query
        pageLoadScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pageLoadScheduled = false
            guard self.isShown, self.isExpanded, self.usesPanelResults, !self.isPreviewing, self.query == text,
                  self.rows.count == count, self.rows[position].id == id else { return }
            self.loadMoreResults(refocus: false)
        }
    }

    func searchInside(_ result: FileSearchResult) {
        guard !showingPreviousResults else { return }
        guard result.canSearchInside else { return }
        enterFolder(result.path, returningTo: .file(result.path))
    }

    func openProject(_ project: PinnedSearchFolder) {
        enterFolder(project.path, returningTo: .project(project.path))
    }

    private func enterFolder(_ path: String, returningTo id: LauncherRow.ID) {
        guard path != folder?.path, rows.contains(where: { $0.id == id }) else { return }
        returnPoints.append(ReturnPoint(path: folder?.path, query: query, scope: effectiveScope, selection: id, limit: pageLimit))
        navigate(to: path, query: "", scope: effectiveScope, selecting: nil)
    }

    func leaveFolder() {
        guard let previous = returnPoints.popLast() else { return }
        navigate(to: previous.path, query: previous.query, scope: previous.scope, selecting: previous.selection, limit: previous.limit)
    }

    func cancelSearch() {
        if isRenaming { cancelRename() }
        else if isPreviewing { closeQuickLook() }
        else if folder != nil { leaveFolder() }
        else if isExpanded && !openedDirectlyExpanded { toggleExpanded() }
        else { onClose() }
    }

    func recordCurrentQuery() {
        guard folder == nil else { return }
        let normalized = SearchQueryHistory.normalize(query)
        guard SearchQueryHistory.isRecordable(normalized), normalized != lastRecordedQuery else { return }
        queryHistory?.record(normalized)
        lastRecordedQuery = normalized
        syncRecentQueries()
    }

    @discardableResult
    func recallQueryHistory(older: Bool) -> Bool {
        guard !isRenaming, !isPreviewing, let items = queryHistory?.items, !items.isEmpty else { return false }
        let next = older
            ? queryHistoryNav.stepOlder(currentQuery: query, in: items)
            : queryHistoryNav.stepNewer(in: items)
        guard let next else { return false }
        isApplyingHistoryQuery = true
        query = next
        isApplyingHistoryQuery = false
        queryHistoryCursor = queryHistoryNav.cursor
        historyArrowBrowseActive = queryHistoryNav.isActive
        focusToken += 1
        return true
    }

    var queryHistoryTotalCount: Int { queryHistory?.items.count ?? 0 }

    func beginRenameSelected() {
        guard let result = selectedResult else { return }
        beginRename(result)
    }

    func beginRename(_ result: FileSearchResult) {
        guard !showingPreviousResults, !inFileDialog, !isPreviewing,
              let position = rows.firstIndex(where: { $0.id == .file(result.path) }) else { return }
        selection = position
        cancelDelete()
        pendingSelectionAction = nil
        renameError = nil
        renameDraft = (result.path as NSString).lastPathComponent
        renamingPath = result.path
        renameFocusToken += 1
    }

    func commitRename() {
        guard let oldPath = renamingPath else { return }
        switch FileRename.perform(at: oldPath, toNewName: renameDraft) {
        case .success(nil):
            cancelRename(refocus: true)
        case .success(let outcome?):
            applyRenamedOutcome(outcome)
            cancelRename(refocus: true)
            showStatusNotice(L("已重命名为“%@”", outcome.newName))
        case .failure(let error):
            renameError = error.localizedDescription
            renameFocusToken += 1
        }
    }

    func cancelRename(refocus: Bool = true) {
        guard renamingPath != nil || renameError != nil else { return }
        renamingPath = nil
        renameDraft = ""
        renameError = nil
        if refocus { focusToken += 1 }
        // 等此次点击、切词或关闭操作完成，再补查编辑期间积累的变化。
        if deferredNameRefresh || deferredContentRefresh {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isShown else { return }
                self.flushDeferredRefresh()
            }
        }
    }

    private func applyRenamedOutcome(_ outcome: FileRename.Outcome) {
        let oldPrefix = outcome.oldPath.hasSuffix("/") ? outcome.oldPath : outcome.oldPath + "/"
        func rewritten(_ item: FileSearchResult) -> FileSearchResult {
            if item.path == outcome.oldPath {
                return FileSearchResult(
                    path: outcome.newPath,
                    name: outcome.newName,
                    isDirectory: item.isDirectory,
                    score: item.score,
                    snippet: item.snippet,
                    nameRank: item.nameRank,
                    canSearchInside: item.canSearchInside,
                    metadata: FileSearchMetadata.read(outcome.newPath) ?? item.metadata,
                    isHomophone: item.isHomophone
                )
            }
            if item.path.hasPrefix(oldPrefix) {
                let updatedPath = outcome.newPath + "/" + String(item.path.dropFirst(oldPrefix.count))
                return FileSearchResult(
                    path: updatedPath,
                    name: item.name,
                    isDirectory: item.isDirectory,
                    score: item.score,
                    snippet: item.snippet,
                    nameRank: item.nameRank,
                    canSearchInside: item.canSearchInside,
                    metadata: item.metadata,
                    isHomophone: item.isHomophone
                )
            }
            return item
        }
        nameResults = nameResults.map(rewritten)
        contentResults = contentResults.map(rewritten)
        contentMatchCache.removeAll()
        thumbnailCache.clear()
        history?.rename(from: outcome.oldPath, to: outcome.newPath)
        merge(resetSelection: false)
        if let idx = rows.firstIndex(where: { $0.id == .file(outcome.newPath) }) {
            selection = idx
        }
        refreshContentInspectorForSelection(immediate: true)
        index.refresh(folder: outcome.parentPath)
    }

    func showStatusNotice(_ message: String) {
        statusNoticeTimeout?.cancel()
        statusNotice = message
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.statusNotice == message else { return }
            self.statusNotice = nil
            self.statusNoticeTimeout = nil
        }
        statusNoticeTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: work)
    }

    private func clearStatusNotice() {
        statusNoticeTimeout?.cancel()
        statusNoticeTimeout = nil
        if statusNotice != nil { statusNotice = nil }
    }


    private func navigate(to path: String?, query text: String, scope requested: FileSearchScope, selecting: LauncherRow.ID?,
                          limit: Int? = nil, triggersFocus: Bool = true) {
        changingFolder = true
        folder = path.map(FileSearchFolder.init(path:))
        scope = availableScopes.contains(requested) ? requested : .files
        pageLimit = limit ?? Self.pageSize
        // 相同的关键词在不同目录里是不同的查询。旧结果和待执行的回车不能跨范围使用。
        nameResults = []
        nameResultsQuery = nil
        contentResults = []
        contentResultsQuery = nil
        query = text
        changingFolder = false
        refreshFolderCoverage()
        if let selecting, let position = rows.firstIndex(where: { $0.id == selecting }) {
            selection = position
        } else {
            restoreFolderSelection = selecting
        }
        if triggersFocus { focusToken += 1 }
    }

    /// 打了字时从第一条选起；文件有变化重新搜时，选中的那条不动
    private func searchNames(resetSelection: Bool) {
        activeNameSearch?.cancel()
        guard searchesNames, !(inFileDialog && showsHomeFolders) else { activeNameSearch = nil; return }
        guard !hasConflictingFolders else {
            activeNameSearch = nil
            directoryStatus = .outsideFolder
            return
        }
        let direct = parsedQuery.directoryInput != nil && searchFolder == nil && parsedQuery.pendingScopedPath == nil
            && !parsedQuery.needsMetadata && !searchOptions.needsMetadata && !searchOptions.showsMetadata
        let request = FileNameRequest(direct: direct)
        activeNameSearch = request
        namesNeedRefresh = false
        index.searchPage(parsedQuery, limit: usesPanelResults ? pageLimit + 1 : 60, boosts: history?.boosts() ?? [:],
                         preferredFolder: finderFolder?.path, finderTitle: finderFolder?.title, within: searchFolder, options: searchOptions,
                         isCancelled: request.isCancelled, beginFallback: request.beginFallback) { [weak self] page in
            guard let self, self.activeNameSearch === request else { return }
            self.activeNameSearch = nil
            self.pendingStaleClear?.cancel()
            self.pendingStaleClear = nil
            if self.showsSearchingSpinner { self.showsSearchingSpinner = false }
            // 开始重命名前发出的查询也不能挪动编辑行。
            if self.isRenaming { self.deferredNameRefresh = true; return }
            self.directoryStatus = page.directory
            self.nameResults = page.results
            self.nameResultsQuery = self.query
            self.merge(resetSelection: resetSelection)
            if let id = self.restoreFolderSelection {
                if let i = self.rows.firstIndex(where: { $0.id == id }) {
                    self.selection = i
                    self.restoreFolderSelection = nil
                } else if !self.searchingContent {
                    self.restoreFolderSelection = nil
                }
            }
            self.finishSelectionAction()
            // 扫盘时同一个查询可连续收到多批更新。先显示已找到的结果，再补一次最新的。
            if self.namesNeedRefresh && self.isShown { self.searchNames(resetSelection: false) }
        }
    }

    private func invalidateContentSearch() {
        pendingContentSearch?.cancel()
        contentNeedsRefresh = false
        contentCancelled.set(true)
        contentCancelled = Locked(false)
    }

    var canSearchCurrentContent: Bool {
        searchesTextForQuery && !hasConflictingFolders && !appliedPanelOptions.foldersOnly
            && parsedQuery.branches.contains { $0.filters.types.acceptsDocuments && ContentIndex.qualifies($0.contentText) }
    }

    /// 内容搜索稍等一下再发（打字很快时只搜最后一次），旧的结果先留着，新的来了再换，免得列表一闪一闪。
    private func scheduleContentSearch(coalesceWithNames: Bool = false) {
        invalidateContentSearch()
        let q = query
        let words = searchText
        let folderPath = searchFolder?.path
        guard canSearchCurrentContent else {
            searchingContent = false
            if !contentResults.isEmpty {
                contentResults = []
                contentResultsQuery = nil
                // 删回一个字母后正文暂时不够长。让已有的短时保留逻辑接管，
                // 不要在新文件名返回之前清空整张列表。
                if !waitingForNames { merge(resetSelection: false) }
            }
            return
        }
        searchingContent = true
        let cancelled = contentCancelled
        let options = searchOptions
        let limit = usesPanelResults ? pageLimit + 1 : 30
        let work = DispatchWorkItem { [weak self] in
            guard let self, !cancelled.get() else { return }
            self.contentIndex.search(words, limit: limit, within: folderPath, options: options, cancelled: cancelled) { [weak self] hits in
                // 关键词、范围变了就不要了（只看关键词：文件名重搜不影响内容结果）
                guard let self, self.isShown, self.contentCancelled === cancelled else { return }
                if self.isRenaming {
                    self.searchingContent = false
                    self.deferredContentRefresh = true
                    return
                }
                // 打开过的文件往前放，其余按相关程度
                let boosts = self.history?.boosts() ?? [:]
                self.contentResults = hits.enumerated().map { position, hit in
                    FileSearchResult(path: hit.path, name: (hit.path as NSString).lastPathComponent,
                                     isDirectory: false, score: (boosts[hit.path] ?? 0) - Double(position) * 0.01,
                                     snippet: hit.snippet, metadata: hit.metadata)
                }
                .sorted { $0.score > $1.score }
                self.contentResultsQuery = q
                self.searchingContent = false
                // 文件名回调和原有 100ms 兜底都会合并该批正文。旧行的可操作性
                // 由已发布的查询校验，不能因为新正文先返回就放行。
                if coalesceWithNames && self.waitingForNames && self.pendingStaleClear != nil
                    && self.restoreFolderSelection == nil && !self.contentNeedsRefresh { return }
                self.merge(resetSelection: false)
                if let id = self.restoreFolderSelection {
                    self.restoreFolderSelection = nil
                    if let i = self.rows.firstIndex(where: { $0.id == id }) { self.selection = i }
                }
                self.finishSelectionAction()
                if self.contentNeedsRefresh && self.isShown { self.scheduleContentSearch() }
            }
        }
        pendingContentSearch = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(coalesceWithNames ? 25 : 80), execute: work)
    }

    /// 合并两路结果。同一个文件名字和内容都匹配时只列在文件名里。选中的那条尽量不动。
    private func merge(resetSelection: Bool) {
        if resetSelection { keepCompactNames = false }
        let selectedID = resetSelection ? nil : selectedRow?.id
        defer {
            let kept = selectedID.flatMap { id in rows.firstIndex { $0.id == id } }
            if let kept {
                selection = kept
            } else if !resetSelection, selectedID != nil, !rows.isEmpty {
                selection = min(selection, rows.count - 1)
                pendingSelectionAction = nil
                closeQuickLook()
            } else {
                selection = 0
                closeQuickLook()
            }
            refreshContentInspectorForSelection()
        }
        if inFileDialog && showsHomeFolders {
            hasMoreResults = false
            rows = dialogFolderRows
            return
        }
        if showsPinnedFolders {
            hasMoreResults = false
            rows = pins.folders.map(LauncherRow.project)
            return
        }
        var rawNamesFound = nameResultsQuery == query ? nameResults : []
        if let target = keywordTarget, searchesNames, !hasPanelFilters {
            rawNamesFound.removeAll { $0.path == target.path }
            rawNamesFound.insert(FileSearchResult(path: target.path, name: target.name, isDirectory: true,
                                                  score: 1000, canSearchInside: true), at: 0)
        }
        let dialogAugmentedNames: [FileSearchResult] = {
            guard keywordFolder == nil && inFileDialog && !showsHomeFolders && !nameHighlightTerms.isEmpty,
                  folder == nil, filterFolder == nil, parsedQuery.alternatives.isEmpty, parsedQuery.filters.isEmpty,
                  panelOptions.kinds.isEmpty, panelOptions.modified == .any, panelOptions.size == .any else { return rawNamesFound }
            var existing = Set(rawNamesFound.map(\.path))
            var extras: [FileSearchResult] = []
            for row in dialogFolderRows {
                guard case .dialogFolder(let folder, _) = row,
                      !existing.contains(folder.path),
                      TextHighlight.unmatchedTerms(in: folder.name, terms: nameHighlightTerms, includePinyin: true).isEmpty else { continue }
                existing.insert(folder.path)
                extras.append(FileSearchResult(path: folder.path, name: folder.name, isDirectory: true, score: 950, canSearchInside: true))
            }
            return extras + rawNamesFound
        }()
        let namesFound: [FileSearchResult] = if inFileDialog && isSavePanel && panelOptions.order == .relevance {
            // 存储面板主要为了选保存目录，同相关度列表里把文件夹排在前面。
            dialogAugmentedNames.filter(\.canSearchInside) + dialogAugmentedNames.filter { !$0.canSearchInside }
        } else {
            dialogAugmentedNames
        }
        let contentsFound = searchesTextForQuery && contentResultsQuery == query ? contentResults : []
        if usesPanelResults {
            mergePanelResults(names: searchesNames ? namesFound : [], contents: contentsFound, keeping: selectedID)
            return
        }
        hasMoreResults = false
        switch effectiveScope {
        case .files:
            rows = featureResults.map(LauncherRow.feature) + namesFound.map(LauncherRow.file)
            return
        case .system:
            rows = featureResults.map(LauncherRow.feature)
            return
        case .contents:
            rows = contentsFound.map(LauncherRow.file)
            return
        case .all:
            break
        }
        // 内容结果都是名字也匹配的文件时，不用为它们腾地方
        let allNamePaths = Set(namesFound.map(\.path))
        let hasContentOnly = contentsFound.contains { !allNamePaths.contains($0.path) }
        // 正文晚到时，方向键、预览或悬停已经定位的文件不能被截断并换成另一条。
        if !resetSelection, !keepCompactNames, hasContentOnly,
           selection > 0 || hoveredPath != nil || isPreviewing || isRenaming,
           rows.count > Self.maxNameResultsWithContent, contentStart == nil {
            keepCompactNames = true
        }
        let names = hasContentOnly && !keepCompactNames ? Array(namesFound.prefix(Self.maxNameResultsWithContent)) : namesFound
        let shown = Set(names.map(\.path))
        rows = featureResults.map(LauncherRow.feature) + (names + contentsFound.filter { !shown.contains($0.path) }).map(LauncherRow.file)
    }

    private func mergePanelResults(names: [FileSearchResult], contents: [FileSearchResult], keeping selectedID: LauncherRow.ID?) {
        let files: [FileSearchResult]
        if panelOptions.order == .relevance {
            hasMoreResults = names.count > pageLimit || contents.count > pageLimit
            let names = Array(names.prefix(pageLimit))
            let paths = Set(names.map(\.path))
            files = names + contents.prefix(pageLimit).filter { !paths.contains($0.path) }
        } else {
            let paths = Set(names.map(\.path))
            let ordered = (names + contents.filter { !paths.contains($0.path) }).sorted(by: panelOptions.order.precedes)
            hasMoreResults = ordered.count > pageLimit
            // 晚到的另一组命中可能把当前行挤出这一页。保留到该行，后续翻页再补全排序。
            var end = pageLimit
            if case .file(let path) = selectedID, let position = ordered.firstIndex(where: { $0.path == path }) {
                end = max(end, position + 1)
            }
            files = Array(ordered.prefix(end))
        }
        let leadingFeatures = isGalleryViewActive ? [] : featureResults.map(LauncherRow.feature)
        rows = leadingFeatures + files.map(LauncherRow.file)
    }

    #if DEBUG
    /// 截图用：直接显示给定的结果。假文件不存在，系统只给空白图标，可以按路径给图标。
    func showPreview(query: String, results: [FileSearchResult], icons: [String: NSImage] = [:]) {
        self.query = query
        activeNameSearch?.cancel()
        activeNameSearch = nil
        pendingStaleClear?.cancel()
        pendingStaleClear = nil
        if showsSearchingSpinner { showsSearchingSpinner = false }
        cancelPendingIcons()
        pendingContentSearch?.cancel()
        for (path, image) in icons {
            iconCache.setObject(image, forKey: path as NSString)
        }
        self.rows = results.map(LauncherRow.file)
        selection = 0
    }
    #endif

    var selectedRow: LauncherRow? { rows.indices.contains(selection) ? rows[selection] : nil }
    var selectedResult: FileSearchResult? { selectedRow?.file }

    func toggleQuickLook() {
        if isPreviewing { closeQuickLook(); return }
        if pendingSelectionAction == .preview { pendingSelectionAction = nil; return }
        pendingSelectionAction = .preview
        finishSelectionAction()
    }

    private func showQuickLook(_ result: FileSearchResult) {
        guard let index = rows.firstIndex(where: { $0.id == .file(result.path) }) else { return }
        selection = index
        pendingSelectionAction = nil
        cancelDelete()
        isPreviewing = true
    }

    func closeQuickLook(refocus: Bool = true) {
        guard isPreviewing else { return }
        isPreviewing = false
        if refocus { focusToken += 1 }
        refreshContentInspectorForSelection(immediate: true)
    }

    func handleFolderKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "f",
           !showingPreviousResults, let result = selectedResult, result.canSearchInside {
            if !event.isARepeat { searchInside(result) }
            return true
        }
        if modifiers.isEmpty, event.keyCode == KeyCode.escape, folder != nil {
            if !event.isARepeat { cancelSearch() }
            return true
        }
        return false
    }

    func handlePanelKey(_ event: NSEvent) -> Bool {
        guard !isRenaming else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == .option && (event.keyCode == KeyCode.upArrow || event.keyCode == KeyCode.downArrow) {
            if !isPreviewing, recallQueryHistory(older: event.keyCode == KeyCode.upArrow) {
                return true
            }
        }
        if modifiers == .command, event.keyCode == KeyCode.slash, effectiveScope != .system, !isPreviewing {
            if !event.isARepeat { onShowSyntaxMenu() }
            return true
        }
        if modifiers.isEmpty && event.keyCode == KeyCode.f2 {
            if !inFileDialog && !isPreviewing && selectedResult != nil {
                if !event.isARepeat { beginRenameSelected() }
                return true
            }
        }
        if modifiers == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "c",
           !showingPreviousResults, let result = selectedResult {
            if !event.isARepeat {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(result.path, forType: .string)
                showStatusNotice(L("已复制路径"))
            }
            return true
        }
        if isExpanded && effectiveScope != .system {
            if modifiers == .command && event.keyCode == KeyCode.one && canUseGalleryView {
                if !event.isARepeat { expandedViewMode = .list }
                return true
            }
            if modifiers == .command && event.keyCode == KeyCode.two && canUseGalleryView {
                if !event.isARepeat { expandedViewMode = .gallery }
                return true
            }
            if modifiers == .command && event.charactersIgnoringModifiers?.lowercased() == "i" {
                if !event.isARepeat { toggleContentInspector() }
                return true
            }
            if showsContentInspector && event.keyCode == KeyCode.f3 && (modifiers.isEmpty || modifiers == .shift) {
                stepContentMatch(modifiers == .shift ? -1 : 1)
                return true
            }
        }
        if event.keyCode == KeyCode.o, modifiers == .control || modifiers == .command {
            if !event.isARepeat { onShowResultMenu() }
            return true
        }
        if modifiers == .control, event.keyCode == KeyCode.e {
            if !event.isARepeat { toggleExpanded() }
            return true
        }
        if isExpanded && modifiers.isEmpty && event.keyCode == KeyCode.escape {
            if !event.isARepeat { cancelSearch() }
            return true
        }
        if isExpanded && !isPreviewing && modifiers.isEmpty && (event.keyCode == KeyCode.pageUp || event.keyCode == KeyCode.pageDown) {
            move(event.keyCode == KeyCode.pageUp ? -visiblePageRows : visiblePageRows)
            return true
        }
        if modifiers == .command && (event.keyCode == KeyCode.upArrow || event.keyCode == KeyCode.downArrow) {
            selectBoundary(first: event.keyCode == KeyCode.upArrow)
            return true
        }
        if modifiers.isEmpty && (query.isEmpty || isPreviewing) && (event.keyCode == KeyCode.home || event.keyCode == KeyCode.end) {
            selectBoundary(first: event.keyCode == KeyCode.home)
            return true
        }
        return false
    }

    func handleQuickLookKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "y" {
            if !event.isARepeat { toggleQuickLook() }
            return true
        }
        guard isPreviewing, modifiers.isEmpty else { return false }
        switch event.keyCode {
        case KeyCode.escape: closeQuickLook()
        case KeyCode.upArrow: move(-1)
        case KeyCode.downArrow: move(1)
        default: return false
        }
        return true
    }

    func adjacentPreviewIndex(_ direction: Int) -> Int? {
        guard direction == 1 || direction == -1 else { return nil }
        var index = selection + direction
        while rows.indices.contains(index) {
            if rows[index].file != nil { return index }
            index += direction
        }
        return nil
    }

    func move(_ delta: Int) {
        guard !isRenaming else { return }
        restoreFolderSelection = nil
        if delta == -1, !isPreviewing {
            let emptyQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if emptyQuery && (rows.isEmpty || (selection == 0 && !inFileDialog)) {
                if recallQueryHistory(older: true) { return }
            } else if historyArrowBrowseActive && selection == 0 {
                if recallQueryHistory(older: true) { return }
            }
        } else if delta == 1, !isPreviewing, historyArrowBrowseActive {
            if rows.isEmpty {
                if recallQueryHistory(older: false) { return }
            } else {
                historyArrowBrowseActive = false
            }
        }
        guard !rows.isEmpty else { return }
        if isPreviewing {
            if let next = adjacentPreviewIndex(delta) { selection = next }
        } else if isGalleryViewActive && (delta == 1 || delta == -1) {
            isNavigatingGrid = true
            let step = max(1, galleryColumns)
            selection = min(max(selection + delta * step, 0), rows.count - 1)
        } else if delta == 1 || delta == -1 {
            selection = (selection + delta + rows.count) % rows.count
        } else {
            selection = min(max(selection + delta, 0), rows.count - 1)
        }
    }

    func exitGridNavigation() {
        isNavigatingGrid = false
    }

    func handleGalleryHorizontalMove(_ delta: Int) -> Bool {
        guard isGalleryViewActive, !isPreviewing, !isRenaming, !rows.isEmpty else { return false }
        let emptyQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard emptyQuery || isNavigatingGrid else { return false }
        if delta < 0 && selection == 0 && !emptyQuery {
            // 回到第 0 项后再按 ← 退出网格导航，把光标控制权还给搜索框。
            isNavigatingGrid = false
            return false
        }
        isNavigatingGrid = true
        selection = min(max(selection + delta, 0), rows.count - 1)
        return true
    }

    func selectBoundary(first: Bool) {
        restoreFolderSelection = nil
        guard !rows.isEmpty else { return }
        if isPreviewing {
            let target = first ? rows.firstIndex(where: { $0.file != nil }) : rows.lastIndex(where: { $0.file != nil })
            if let target { selection = target }
        } else {
            selection = first ? 0 : rows.count - 1
        }
    }

    /// Enter 打开；按着 Ctrl 或 ⌘ 时在访达中显示。
    func openSelected(clicked: FileSearchResult? = nil) {
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        let reveal = flags.contains(.control) || flags.contains(.command)
        if let clicked {
            guard !showingPreviousResults,
                  !waitingForNames || (clicked.snippet != nil && contentResultsQuery == query) else { return }
            pendingSelectionAction = nil
            onAction(clicked, reveal ? .reveal : primaryAction)
        } else {
            openSelected(reveal: reveal)
        }
    }

    func openSelected(reveal: Bool) {
        pendingSelectionAction = reveal ? .reveal : .open
        finishSelectionAction()
    }

    var waitingForNames: Bool {
        // A → 关键词 B → A 时，缓存的查询仍可能是 A，屏幕上却是刚同步插入的 B。
        searchesNames && activeNameSearch != nil && (nameResultsQuery != query || showingPreviousResults)
    }

    /// 快速打字后立即回车时，只打开这一轮的结果。全文检索可能比文件名晚返回。
    private func finishSelectionAction() {
        guard let action = pendingSelectionAction, isShown, !showingPreviousResults else { return }
        if case .feature(let feature) = selectedRow {
            pendingSelectionAction = nil
            if case .open = action { onFeature(feature) }
            return
        }
        if case .project(let project) = selectedRow {
            pendingSelectionAction = nil
            if case .open = action { openProject(project) }
            return
        }
        if case .dialogFolder(let folder, _) = selectedRow {
            pendingSelectionAction = nil
            if case .open = action { onDialogFolder(folder) }
            return
        }
        if case .finderWindow(let id, _) = selectedRow {
            pendingSelectionAction = nil
            if case .open = action { onFinderWindow(id) }
            return
        }
        guard !waitingForNames else { return }
        if searchingContent && contentResultsQuery != query && (selectedResult?.snippet != nil || selectedResult == nil) { return }
        pendingSelectionAction = nil
        guard let result = selectedResult else { return }
        switch action {
        case .preview: showQuickLook(result)
        case .open: onAction(result, primaryAction)
        case .reveal: onAction(result, .reveal)
        }
    }

    var canNumberFiles: Bool {
        isShown && !isRenaming && !isPreviewing && !isGalleryViewActive && effectiveScope != .system
    }

    func numberedResult(_ row: FileSearchQuickOpen.Row) -> FileSearchResult? {
        guard canNumberFiles, !showingPreviousResults, rows.indices.contains(row.position), let file = rows[row.position].file,
              file.path == row.path else { return nil }
        if file.snippet != nil { return contentResultsQuery == query ? file : nil }
        return waitingForNames ? nil : file
    }

    var canShowResultMenu: Bool {
        guard !showingPreviousResults else { return false }
        switch selectedRow {
        case .file(let result):
            return !waitingForNames && (result.snippet == nil || !searchingContent || contentResultsQuery == query)
        case .project: return true
        default: return false
        }
    }

    func contextMenuForSelection() -> NSMenu? {
        guard canShowResultMenu else { return nil }
        pendingSelectionAction = nil
        cancelDelete()
        switch selectedRow {
        case .file(let result): return contextMenu(for: result)
        case .project(let project): return contextMenu(for: project)
        default: return nil
        }
    }

    /// 右键菜单。先选中这一条（像访达那样），看得出菜单是对哪一条的
    func contextMenu(for result: FileSearchResult) -> NSMenu? {
        guard !showingPreviousResults, let position = rows.firstIndex(where: { $0.id == .file(result.path) }) else { return nil }
        selection = position
        let pinItem: NSMenuItem?
        if result.canSearchInside && !inFileDialog {
            if pins.contains(result.path) {
                pinItem = ActionMenuItem(L("取消固定"), symbol: "pin.slash") { [weak self] in self?.unpinProject(result.path) }
            } else {
                pinItem = ActionMenuItem(L("固定到常用项目夹"), symbol: "pin") { [weak self] in
                    self?.pins.pin(.init(path: result.path, name: result.name))
                }
            }
        } else {
            pinItem = nil
        }
        let excludeFolderItem: NSMenuItem?
        if !inFileDialog {
            let target = result.canSearchInside ? result.path : (result.path as NSString).deletingLastPathComponent
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            if !target.isEmpty && target != "/" && target != home {
                let title = result.canSearchInside ? L("不再搜索此文件夹") : L("不再搜索所在文件夹")
                excludeFolderItem = ActionMenuItem(title, symbol: "eye.slash") { [weak self] in
                    self?.excludeFolder(target)
                }
            } else {
                excludeFolderItem = nil
            }
        } else {
            excludeFolderItem = nil
        }
        return FileContextMenu.make(for: result, inFileDialog: inFileDialog, pinItem: pinItem,
                                    excludeFolderItem: excludeFolderItem,
                                    searchInside: { [weak self] in self?.searchInside(result) },
                                    preview: { [weak self] in self?.showQuickLook(result) },
                                    rename: inFileDialog ? nil : { [weak self] in self?.beginRename(result) }) { [weak self] action in
            self?.onAction(result, action)
        }
    }

    func excludeFolder(_ path: String) {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard !normalized.isEmpty, normalized != "/", normalized != home else { return }
        onExcludeFolder(normalized)
        removeUnderFolder(normalized)
        let parent = (normalized as NSString).deletingLastPathComponent
        let validParent = (!parent.isEmpty && parent != "/" && parent != home && parent != normalized) ? parent : nil
        showExcludedBanner(.init(path: normalized, parentPath: validParent))
    }

    func undoExcludedFolder() {
        guard let banner = excludedBanner else { return }
        dismissExcludedBanner()
        onUndoExcludeFolder(banner.path)
        if isShown {
            searchNames(resetSelection: false)
            scheduleContentSearch()
        }
    }

    func broadenExcludedFolderToParent() {
        guard let banner = excludedBanner, let parent = banner.parentPath else { return }
        onReplaceExcludedFolder(banner.path, parent)
        removeUnderFolder(parent)
        let grandParent = (parent as NSString).deletingLastPathComponent
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let validGrandParent = (!grandParent.isEmpty && grandParent != "/" && grandParent != home && grandParent != parent)
            ? grandParent : nil
        showExcludedBanner(.init(path: parent, parentPath: validGrandParent))
    }

    func dismissExcludedBanner() {
        excludedBannerTimeout?.cancel()
        excludedBannerTimeout = nil
        if excludedBanner != nil { excludedBanner = nil }
    }

    private func showExcludedBanner(_ banner: ExcludedFolderBanner) {
        excludedBannerTimeout?.cancel()
        excludedBanner = banner
        let timeout = DispatchWorkItem { [weak self] in self?.dismissExcludedBanner() }
        excludedBannerTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
    }

    private func removeUnderFolder(_ folderPath: String) {
        nameResults.removeAll { SearchVolume.contains($0.path, under: folderPath) }
        contentResults.removeAll { SearchVolume.contains($0.path, under: folderPath) }
        merge(resetSelection: false)
    }

    func contextMenu(for project: PinnedSearchFolder) -> NSMenu? {
        guard let position = rows.firstIndex(where: { $0.id == .project(project.path) }) else { return nil }
        selection = position
        let menu = NSMenu()
        menu.addItem(ActionMenuItem(L("在此文件夹中搜索"), symbol: "magnifyingglass") { [weak self] in self?.openProject(project) })
        menu.addItem(ActionMenuItem(L("设置文件夹关键词…"), symbol: "textformat") { [weak self] in self?.onEditKeyword(project) })
        menu.addItem(ActionMenuItem(L("取消固定"), symbol: "pin.slash") { [weak self] in self?.unpinProject(project.path) })
        return menu
    }

    func unpinProject(_ path: String) {
        pins.unpin(path)
        if keywordFolder?.path == path || keywordTarget?.path == path {
            let text = query
            query = text
        } else { merge(resetSelection: false) }
    }

    func dragItem(for result: FileSearchResult) -> NSItemProvider {
        showingPreviousResults ? NSItemProvider() : NSItemProvider(object: result.fileURL as NSURL)
    }

    /// 结果右边的按钮。定位、复制做完关掉搜索框（和右键菜单一样）；删除要点两下
    func tapped(_ button: FileRowButton, on result: FileSearchResult, clickCount: Int = 1) {
        guard !showingPreviousResults else { return }
        switch button {
        case .reveal:
            cancelDelete()
            onAction(result, .reveal)
        case .copy:
            cancelDelete()
            onAction(result, .copy)
        case .delete:
            deleteTapped(result, clickCount: clickCount)
        }
    }

    /// “删除”点一下变成“确定删除”，再点一下才移到废纸篓。双击的第二下不算，免得一双击就删了；
    /// 3 秒内没再点、打了字就取消（双击速度调得很慢时多等一会儿，不然等过了双击时间就取消了）
    private func deleteTapped(_ result: FileSearchResult, clickCount: Int) {
        guard confirmingDelete == result.path else {
            cancelDelete()
            confirmingDelete = result.path
            let timeout = DispatchWorkItem { [weak self] in self?.confirmingDelete = nil }
            deleteTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + max(3, NSEvent.doubleClickInterval + 2), execute: timeout)
            return
        }
        guard clickCount < 2 else { return }
        cancelDelete()
        onAction(result, .trash)
    }

    private func cancelDelete() {
        deleteTimeout?.cancel()
        deleteTimeout = nil
        if confirmingDelete != nil { confirmingDelete = nil }
    }

    /// 文件已经不在了（移到了废纸篓）：从结果里拿掉，选中的位置不动，下一条顶上来
    func remove(_ path: String) {
        let removingSelected = selectedResult?.path == path
        let position = selection
        nameResults.removeAll { $0.path == path }
        contentResults.removeAll { $0.path == path }
        merge(resetSelection: false)
        if removingSelected { selection = min(position, max(rows.count - 1, 0)) }
    }

    /// 预热常见文件类型图标缓存，避免冷启动首屏行绘制触发 LaunchServices 同步 IPC。
    static func prewarmTypeIcons() {
        let commonTypes: [(String, UTType?)] = [
            ("__folder__", .folder),
            ("__data__", .data),
        ]
        for (key, type) in commonTypes {
            if typeIconCache.object(forKey: key as NSString) == nil, let type {
                typeIconCache.setObject(NSWorkspace.shared.icon(for: type), forKey: key as NSString)
            }
        }
        for ext in ["pdf", "docx", "xlsx", "pptx", "txt", "md", "png", "jpg", "swift", "json", "zip"] {
            let key = "ext:\(ext)" as NSString
            if typeIconCache.object(forKey: key) == nil {
                let type = UTType(filenameExtension: ext) ?? .data
                typeIconCache.setObject(NSWorkspace.shared.icon(for: type), forKey: key)
            }
        }
    }

    func cachedIcon(for result: FileSearchResult) -> NSImage? {
        iconCache.object(forKey: result.path as NSString)
    }

    /// 零磁盘 I/O 的即时类型图标，避免在网络盘或慢速外接盘上滚列表时阻塞主线程。
    func placeholderIcon(for result: FileSearchResult) -> NSImage {
        let ext = (result.path as NSString).pathExtension.lowercased()
        let key: String = if result.isDirectory && ext != "app" {
            "__folder__"
        } else if ext.isEmpty {
            "__data__"
        } else {
            "ext:\(ext)"
        }
        if let cached = Self.typeIconCache.object(forKey: key as NSString) { return cached }
        let type: UTType = if result.isDirectory && ext != "app" {
            .folder
        } else if !ext.isEmpty, let matched = UTType(filenameExtension: ext) {
            matched
        } else {
            .data
        }
        let image = NSWorkspace.shared.icon(for: type)
        Self.typeIconCache.setObject(image, forKey: key as NSString)
        return image
    }

    func icon(for result: FileSearchResult) -> NSImage {
        cachedIcon(for: result) ?? placeholderIcon(for: result)
    }

    /// 供滚动进入视口的列表行与画廊卡片按需登记真实图标请求（已缓存项零开销）。
    func requestIcon(for result: FileSearchResult) {
        guard isShown, cachedIcon(for: result) == nil, activeIconTasks[result.path] == nil else { return }
        if pendingIconFiles.count >= 64 { pendingIconFiles.removeAll(keepingCapacity: true) }
        pendingIconFiles[result.path] = result
        scheduleVisibleIconLoad()
    }

    private func coalesceIconUpdate() {
        guard iconUpdateFlushWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.iconUpdateFlushWork = nil
            guard self.isShown else { return }
            self.iconUpdates.objectWillChange.send()
        }
        iconUpdateFlushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16), execute: work)
    }

    /// 集中防抖加载真实缩略图标：快速输入期间零 Task 分配与取消，停顿 200ms 后再批量请求当前可见行与滚入行图标并合帧刷新。
    func scheduleVisibleIconLoad() {
        iconLoadTimer?.cancel()
        guard isShown, !rows.isEmpty || !pendingIconFiles.isEmpty else { return }
        let wait = max(0.065, lastInput + 0.20 - ProcessInfo.processInfo.systemUptime)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isShown else { return }
            let remaining = self.lastInput + 0.20 - ProcessInfo.processInfo.systemUptime
            if remaining > 0.005 {
                self.scheduleVisibleIconLoad()
                return
            }
            self.iconLoadTimer = nil
            let limit = self.isExpanded ? 24 : 10
            var targets: [FileSearchResult] = []
            var seen = Set<String>()
            for result in self.rows.prefix(limit).compactMap(\.file) {
                if self.cachedIcon(for: result) == nil, seen.insert(result.path).inserted {
                    targets.append(result)
                }
            }
            if !self.pendingIconFiles.isEmpty {
                let queued = self.pendingIconFiles
                self.pendingIconFiles.removeAll(keepingCapacity: true)
                for (path, result) in queued where self.cachedIcon(for: result) == nil && seen.insert(path).inserted {
                    targets.append(result)
                }
            }
            guard !targets.isEmpty else { return }
            let gen = self.iconLoadGeneration
            for result in targets {
                let path = result.path
                guard self.activeIconTasks[path] == nil else { continue }
                let url = result.fileURL
                self.activeIconTasks[path] = Task { @MainActor [weak self] in
                    defer {
                        if let self, self.iconLoadGeneration == gen {
                            self.activeIconTasks.removeValue(forKey: path)
                        }
                    }
                    do {
                        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 48, height: 48),
                                                                   scale: 2, representationTypes: .icon)
                        let generator = QLThumbnailGenerator.shared
                        let representation = try await withTaskCancellationHandler {
                            try Task.checkCancellation()
                            return try await generator.generateBestRepresentation(for: request)
                        } onCancel: {
                            generator.cancel(request)
                        }
                        guard !Task.isCancelled, let self, self.isShown, self.iconLoadGeneration == gen else { return }
                        let image = representation.nsImage
                        self.iconCache.setObject(image, forKey: path as NSString, cost: 48 * 48 * 16)
                        self.coalesceIconUpdate()
                    } catch {}
                }
            }
        }
        iconLoadTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    private func cancelPendingIcons() {
        iconLoadGeneration &+= 1
        iconLoadTimer?.cancel()
        iconLoadTimer = nil
        iconUpdateFlushWork?.cancel()
        iconUpdateFlushWork = nil
        pendingIconFiles.removeAll(keepingCapacity: true)
        for task in activeIconTasks.values { task.cancel() }
        activeIconTasks.removeAll(keepingCapacity: true)
    }

    /// 兼容需要直接 async 获取图标的调用方。
    func loadIcon(for result: FileSearchResult) async -> NSImage? {
        if let image = cachedIcon(for: result) { return image }
        do {
            var wait = max(0.065, lastInput + 0.20 - ProcessInfo.processInfo.systemUptime)
            repeat {
                try await Task.sleep(for: .seconds(wait))
                try Task.checkCancellation()
                guard isShown else { return nil }
                wait = lastInput + 0.20 - ProcessInfo.processInfo.systemUptime
            } while wait > 0
            let request = QLThumbnailGenerator.Request(fileAt: result.fileURL, size: CGSize(width: 48, height: 48),
                                                       scale: 2, representationTypes: .icon)
            let generator = QLThumbnailGenerator.shared
            let representation = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await generator.generateBestRepresentation(for: request)
            } onCancel: {
                generator.cancel(request)
            }
            guard !Task.isCancelled, isShown else { return nil }
            let image = representation.nsImage
            iconCache.setObject(image, forKey: result.path as NSString, cost: 48 * 48 * 16)
            return image
        } catch { return nil }
    }
}

// MARK: - 界面

/// 输入由 AppKit 立即回显。保留上一页时不为旧内容安排第二次排版，
/// 新结果、等待超时清理旧行或用户操作都会直接通知视图。
private final class FileSearchViewUpdates: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    @MainActor private var subscription: AnyCancellable?

    @MainActor init(_ model: FileSearchModel) {
        subscription = model.objectWillChange.sink { [weak self, weak model] in
            guard let model, !model.updatingFileQuery else { return }
            self?.objectWillChange.send()
        }
    }
}

struct FileSearchView: View {
    let model: FileSearchModel
    @ObservedObject private var updates: FileSearchViewUpdates
    let index: FileIndex
    let contentIndex: ContentIndex

    init(model: FileSearchModel, index: FileIndex, contentIndex: ContentIndex) {
        self.model = model
        self.index = index
        self.contentIndex = contentIndex
        updates = FileSearchViewUpdates(model)
    }

    /// 仅在自测与单元测试里采集按钮坐标，正式版（.app）省掉每行 GeometryReader + PreferenceKey 开销。
    static let recordsButtonFrames: Bool = SelfTest.isRequested || Bundle.main.bundleURL.pathExtension != "app"

    static let capsuleHeight: CGFloat = 56
    private static let expandedSearchHeight: CGFloat = 54
    private static let sidebarWidth: CGFloat = 198
    private static let sidebarBreakpoint: CGFloat = 680
    static let folderBarHeight: CGFloat = 34
    static let excludedBannerHeight: CGFloat = 34
    static let homophoneBannerHeight: CGFloat = 30
    static let rowHeight: CGFloat = 46
    static let expandedRowHeight: CGFloat = 39
    static let maxVisibleRows = 8
    /// 四周给阴影留的空白
    static let margin: CGFloat = 12
    static let gap: CGFloat = 8
    static let listPadding: CGFloat = 6
    private static let footerHeight: CGFloat = 36
    private static let statusHeight: CGFloat = 56
    static let sectionHeaderHeight: CGFloat = 26

    static func inputHeaderHeight(expanded: Bool) -> CGFloat {
        expanded ? expandedSearchHeight : capsuleHeight
    }

    static let fileTypeAreaHeight = gap + FileSearchTypeCapsule.height
    static let minimumResultAreaHeight = gap + rowHeight + listPadding * 2 + footerHeight

    static func compactHeaderHeight(inFolder: Bool, typeAreaHeight: CGFloat, hasExcludedBanner: Bool = false, hasRenameError: Bool = false) -> CGFloat {
        capsuleHeight + (inFolder ? folderBarHeight : 0) + (hasExcludedBanner ? excludedBannerHeight : 0)
            + (hasRenameError ? excludedBannerHeight : 0) + typeAreaHeight
    }

    static func height(resultCount: Int, hasSectionHeader: Bool, showsStatus: Bool, previewing: Bool = false,
                       inFolder: Bool = false, typeAreaHeight: CGFloat, hasExcludedBanner: Bool = false,
                       showsHomophoneBanner: Bool = false) -> CGFloat {
        let header = compactHeaderHeight(inFolder: inFolder, typeAreaHeight: typeAreaHeight, hasExcludedBanner: hasExcludedBanner)
        return header + margin * 2 + resultAreaHeight(resultCount: resultCount, hasSectionHeader: hasSectionHeader,
                                                       showsStatus: showsStatus, previewing: previewing,
                                                       showsHomophoneBanner: showsHomophoneBanner)
    }

    static func resultAreaHeight(resultCount: Int, hasSectionHeader: Bool, showsStatus: Bool, previewing: Bool,
                                 showsHomophoneBanner: Bool = false) -> CGFloat {
        if previewing { return gap + 386 }
        if resultCount > 0 {
            return gap + CGFloat(min(resultCount, maxVisibleRows)) * rowHeight + listPadding * 2 + footerHeight
                + (hasSectionHeader ? sectionHeaderHeight : 0)
                + (showsHomophoneBanner ? homophoneBannerHeight : 0)
        }
        return showsStatus ? gap + statusHeight : 0
    }

    var body: some View {
        let expanded = model.isExpanded
        return VStack(spacing: 0) {
            searchHeader
            if expanded {
                Divider()
                expandedBodyWithFooter
            } else {
                let layout = model.compactLayout
                if layout.visible.fileTypes > 0 {
                    let interactive = layout.target.fileTypes > 0 && layout.fileTypesOpacity == 1
                    FileSearchTypeCapsule(model: model, options: model.panelOptions).equatable()
                        .padding(.top, Self.gap)
                        .opacity(layout.fileTypesOpacity)
                        .allowsHitTesting(interactive)
                        .accessibilityHidden(!interactive)
                }
                if layout.visible.results > 0 { compactResults(layout) }
            }
        }
        .background {
            if expanded { VisualEffectBackground().clipShape(panelShape) }
        }
        .clipShape(expanded ? AnyShape(panelShape) : AnyShape(Rectangle().inset(by: -Self.margin)))
        .overlay {
            if expanded { panelShape.strokeBorder(Color.primary.opacity(0.13), lineWidth: 0.5).allowsHitTesting(false) }
        }
        .overlay(alignment: .bottomTrailing) {
            if expanded {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(width: 16, height: 16)
                    .overlay { FileSearchResizeRegion() }
                    .padding(2)
                    .accessibilityHidden(true)
            }
        }
        .shadow(color: .black.opacity(expanded ? 0.28 : 0), radius: 10, y: 4)
        .padding(Self.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func compactResults(_ layout: CompactSearchPresentation) -> some View {
        GeometryReader { geometry in
            let height = model.compactPresentation == nil ? geometry.size.height : layout.visible.results
            searchBody
                .frame(height: max(0, height - Self.gap))
                .padding(.top, Self.gap)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxHeight: layout.visible.results)
        .clipped()
    }

    private var panelShape: RoundedRectangle { RoundedRectangle(cornerRadius: 15, style: .continuous) }

    private var searchHeader: some View {
        let expanded = model.isExpanded
        let hasSubbar = model.folder != nil || model.excludedBanner != nil || model.renameError != nil
        let capsule = RoundedRectangle(cornerRadius: hasSubbar ? 16 : Self.capsuleHeight / 2, style: .continuous)
        return VStack(spacing: 0) {
            inputRow
            if let folder = model.folder {
                VStack(spacing: 0) {
                    Divider().padding(.horizontal, 14)
                    HStack(spacing: 8) {
                        Image(systemName: "folder")
                        Text((folder.path as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.head).help(folder.path)
                        Spacer(minLength: 8)
                        searchButton(model.returnsToProjects ? L("返回常用项目夹") : L("返回上次搜索"),
                                     key: expanded || model.isPreviewing ? nil : "Esc", symbol: "arrow.uturn.backward") {
                            model.leaveFolder()
                        }
                    }
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .frame(maxHeight: .infinity)
                }
                .frame(height: Self.folderBarHeight)
            }
            if let banner = model.excludedBanner {
                VStack(spacing: 0) {
                    Divider().padding(.horizontal, 14)
                    HStack(spacing: 8) {
                        Image(systemName: "eye.slash")
                            .foregroundStyle(.secondary)
                        Text(L("已不再搜索“%@”", banner.folderName))
                            .lineLimit(1).truncationMode(.middle)
                            .help(banner.path)
                        Spacer(minLength: 8)
                        if banner.parentPath != nil {
                            Button { model.broadenExcludedFolderToParent() } label: {
                                Text(L("改成上一级"))
                                    .font(.caption)
                                    .padding(.horizontal, 8)
                                    .frame(minHeight: 22)
                            }
                            .buttonStyle(.chip())
                            .fixedSize()
                        }
                        Button { model.undoExcludedFolder() } label: {
                            Text(L("撤销"))
                                .font(.caption)
                                .padding(.horizontal, 8)
                                .frame(minHeight: 22)
                        }
                        .buttonStyle(.chip())
                        .fixedSize()
                    }
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .frame(maxHeight: .infinity)
                }
                .frame(height: Self.excludedBannerHeight)
            }
            if let error = model.renameError {
                VStack(spacing: 0) {
                    Divider().padding(.horizontal, 14)
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(error)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 8)
                        Button { model.cancelRename() } label: {
                            Text(L("取消"))
                                .font(.caption)
                                .padding(.horizontal, 8)
                                .frame(minHeight: 22)
                        }
                        .buttonStyle(.chip())
                        .fixedSize()
                    }
                    .font(.system(size: 12))
                    .padding(.horizontal, 16)
                    .frame(maxHeight: .infinity)
                }
                .frame(height: Self.excludedBannerHeight)
            }
        }
        .background {
            if !expanded { VisualEffectBackground().clipShape(capsule) }
        }
        .overlay {
            if !expanded { capsule.strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5).allowsHitTesting(false) }
        }
        .overlay(alignment: .top) {
            FileSearchWindowGrip(height: expanded ? 12 : 15, toggle: model.toggleExpanded)
                .padding(.top, expanded ? 4 : 0)
        }
        .shadow(color: .black.opacity(expanded ? 0 : 0.25), radius: 10, y: 4)
    }

    private var inputRow: some View {
        let expanded = model.isExpanded
        let height = Self.inputHeaderHeight(expanded: expanded)
        return GeometryReader { geometry in
            let showsFileTools = expanded && model.effectiveScope != .system
            let showsInspectorTool = model.searchesContent && geometry.size.width >= Self.sidebarBreakpoint
            let extraToolWidth: CGFloat = showsFileTools
                ? CGFloat((model.canUseGalleryView ? 32 : 0) + (showsInspectorTool ? 32 : 0) + 32)
                : 0
            let iconThreshold: CGFloat = (showsFileTools ? 535 : (expanded ? 470 : 400)) + extraToolWidth
            let fullThreshold: CGFloat = (showsFileTools ? 710 : 590) + extraToolWidth
            let scopePresentation: ScopePicker.Presentation = if expanded && geometry.size.width < 535 {
                .menu
            } else if geometry.size.width < iconThreshold {
                .icons
            } else if expanded && geometry.size.width >= fullThreshold {
                .fullTitles
            } else {
                .shortTitles
            }
            let tight = geometry.size.width < 460
            let rowSpacing: CGFloat = tight ? 4 : (expanded ? 9 : 8)
            let fieldMinWidth: CGFloat = expanded ? (geometry.size.width >= 520 ? 96 : 44) : 80
            HStack(spacing: rowSpacing) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: expanded ? 17 : 20, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .overlay { FileSearchDragRegion(toggle: model.toggleExpanded) }
                SearchField(
                    text: Binding(get: { model.query }, set: { model.query = $0 }),
                    placeholder: showsFileTools && (scopePresentation == .icons || scopePresentation == .menu) ? L("搜索") : placeholder,
                    focusToken: model.focusToken,
                    selectAllToken: model.selectAllToken,
                    fontSize: 20,
                    onMove: { model.move($0) },
                    onSubmit: { model.openSelected() },
                    onCancel: { model.cancelSearch() },
                    onTab: model.availableScopes.count > 1 ? { model.cycleScope(reverse: $0) } : nil,
                    onHorizontalMove: { model.handleGalleryHorizontalMove($0) },
                    onFocusClick: { model.exitGridNavigation() }
                )
                .frame(minWidth: fieldMinWidth)
                if let cursor = model.queryHistoryCursor, model.queryHistoryTotalCount > 0 {
                    Text(L("历史 %ld/%ld", cursor + 1, model.queryHistoryTotalCount))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                        .fixedSize()
                        .help(L("按 ⌥↑ / ⌥↓ 切换搜索词历史"))
                }
                if !model.query.isEmpty && !model.isRenaming {
                    Button {
                        model.clearQuery()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(HoverIconStyle(color: .primary))
                    .accessibilityLabel(L("清空搜索词"))
                    .help(L("清空搜索词"))
                } else if !model.isRenaming && !model.inFileDialog && !model.recentQueries.isEmpty {
                    Menu {
                        ForEach(Array(model.recentQueries.prefix(10)), id: \.self) { recent in
                            Button(recent) {
                                model.applyHistoryQuery(recent)
                            }
                        }
                        Divider()
                        Button(L("清空搜索历史"), role: .destructive) {
                            model.clearQueryHistory()
                        }
                    } label: {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 13.5, weight: .medium))
                            .opacity(0.7)
                            .frame(width: 22, height: 22)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel(L("最近搜索"))
                    .help(L("最近搜索（空框按 ↑ 或随时按 ⌥↑）"))
                }
                if model.folder == nil && model.searchesNames {
                    FileSearchIndexingSpinner(index: index)
                }
                if model.availableScopes.count > 1 {
                    ScopePicker(selection: model.effectiveScope, scopes: model.availableScopes,
                                inFolder: !model.includesSystemFeatures, presentation: scopePresentation) { scope in
                        model.scope = scope
                        model.focusSearch()
                    }.equatable()
                    .padding(.leading, expanded ? 0 : 8)
                }
                if showsFileTools {
                    Divider().frame(height: 18).padding(.horizontal, tight ? 1 : 2)
                    FileSearchHeaderTools(model: model, showsInspector: showsInspectorTool, tight: tight,
                                          isRenaming: model.isRenaming,
                                          visible: model.showsPanelFilters, hasFilters: model.hasPanelFilters,
                                          galleryAvailable: model.canUseGalleryView, isGallery: model.expandedViewMode == .gallery,
                                          inspectorActive: model.showsContentInspector, order: model.panelOptions.order).equatable()
                }
                panelToggle
            }
            .padding(.horizontal, expanded ? (tight ? 10 : 12) : 17)
            .frame(maxHeight: .infinity)
            .padding(.top, expanded ? Self.gap : 0)
        }
        .frame(height: height)
    }

    private var expandedBodyWithFooter: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= Self.sidebarBreakpoint
            let top = model.filtersOnTop || !wide
            let showsFilters = model.showsPanelFilters && model.effectiveScope != .system
            let showsInspector = model.showsContentInspector
                && !model.isPreviewing
                && model.effectiveScope != .system
                && geometry.size.width >= Self.sidebarBreakpoint
                && model.selectedResult != nil
            let inspectorWidth = min(330, max(250, geometry.size.width * 0.34))
            VStack(spacing: 0) {
                if showsFilters && top {
                    FileSearchPanelControls(model: model, onTop: true, canShowSidebar: wide).equatable()
                    Divider()
                }
                HStack(spacing: 0) {
                    if showsFilters && !top {
                        FileSearchPanelControls(model: model, onTop: false, canShowSidebar: true).equatable()
                            .frame(width: Self.sidebarWidth)
                        Divider()
                    }
                    searchBody.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if showsInspector, let selected = model.selectedResult {
                        Divider()
                        ContentMatchInspectorView(model: model, result: selected)
                            .frame(width: inspectorWidth)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                FileSearchFooter(model: model, contentIndex: contentIndex, availableWidth: max(0, geometry.size.width - 38))
                    .equatable()
                    .padding(.leading, 12)
                    .padding(.trailing, 26)
                    .frame(height: Self.footerHeight)
            }
        }
    }

    @ViewBuilder private var searchBody: some View {
        if model.isPreviewing, let result = model.selectedResult {
            FileQuickLook(model: model, result: result)
        } else if model.isExpanded {
            // 展开模式下保持列头与 NSScrollView 结构常驻，0→60 行切换时不再销毁重建列表容器。
            GeometryReader { geometry in
                if !model.rows.isEmpty && model.isGalleryViewActive {
                    FileSearchGalleryView(model: model, viewportWidth: geometry.size.width)
                } else {
                    let columns = fileColumns(for: geometry.size.width)
                    ZStack(alignment: .top) {
                        resultList(compact: geometry.size.width < 760,
                                   viewportWidth: geometry.size.width,
                                   viewportHeight: geometry.size.height,
                                   fileColumns: columns)
                        if model.rows.isEmpty {
                            status
                                .padding(.top, columns.showsFolder ? FileResultColumns.headerHeight : 0)
                        }
                    }
                }
            }
        } else if !model.rows.isEmpty {
            GeometryReader { geometry in
                resultList(compact: geometry.size.width < 500,
                           viewportWidth: geometry.size.width,
                           viewportHeight: geometry.size.height,
                           fileColumns: .none)
            }
        } else if model.showsStatus {
            status
        }
    }

    private func fileColumns(for width: CGFloat) -> FileResultColumns {
        guard model.isExpanded, model.effectiveScope != .system, !model.showsPinnedFolders,
              model.rows.isEmpty || model.rows.contains(where: { $0.file != nil }) else { return .none }
        return FileResultColumns(width: width)
    }

    private var panelToggle: some View {
        let title = model.isExpanded ? L("收起搜索面板") : L("展开搜索面板")
        return Button { model.toggleExpanded() } label: {
            Image(systemName: model.isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 13, weight: .medium))
                .frame(width: 28, height: 28)
                .overlay(alignment: .topTrailing) {
                    if model.hasPanelFilters && !model.isExpanded {
                        Circle().fill(Color.accentColor).frame(width: 6, height: 6).padding(3)
                    }
                }
        }
        .buttonStyle(.searchPanelTool())
        .accessibilityLabel(title)
        .accessibilityValue(model.hasPanelFilters ? L("筛选已启用") : "")
        .help(model.repeatShortcutExpandsPanel ? "\(title)  Ctrl+E / \(L("连按两下 Ctrl"))" : "\(title)  Ctrl+E")
    }

    private var placeholder: String {
        if model.showsPinnedFolders { return L("输入关键词") }
        if model.folder != nil {
            return model.effectiveScope == .contents ? L("搜索此文件夹里的正文") : L("搜索此文件夹及子文件夹")
        }
        if model.inFileDialog && model.effectiveScope != .contents { return L("查找要前往的位置") }
        return switch model.effectiveScope {
        case .files: L("搜索文件或系统功能")
        case .contents: L("搜索文件里的文字")
        case .all: L("搜索文件、内容或系统功能")
        case .system: L("试试“耳机连不上”")
        }
    }

    private var card: RoundedRectangle { RoundedRectangle(cornerRadius: 16, style: .continuous) }

    private struct ScrollRequest: Equatable {
        let selection: LauncherRow.ID?
        let position: Int
        let viewportHeight: CGFloat
    }
    private enum ListAnchor: Hashable { case top, row(Int) }

    private func resultList(compact: Bool, viewportWidth: CGFloat, viewportHeight: CGFloat, fileColumns: FileResultColumns) -> some View {
        let expanded = model.isExpanded
        let listHeight = viewportHeight - (fileColumns.showsFolder ? FileResultColumns.headerHeight : 0)
        return VStack(spacing: 0) {
            if fileColumns.showsFolder { columnHeaders(fileColumns) }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        let contentStart = model.contentStart
                        Color.clear.frame(height: Self.listPadding).id(ListAnchor.top)
                        if model.showsHomophoneBanner { homophoneBanner }
                        if model.showsPinnedFolders { sectionHeader(L("常用项目夹")) }
                        // 复用相同位置的视图。查询结果和选择仍以路径识别，只有滚动锚点使用行号。
                        ForEach(Array(model.rows.enumerated()), id: \.offset) { position, row in
                            VStack(spacing: 0) {
                                if position == contentStart { sectionHeader(L("文件内容")) }
                                switch row {
                                case .feature(let feature):
                                    SystemFeatureRow(feature: feature, selected: position == model.selection, expanded: expanded) {
                                        guard model.rows.indices.contains(position), model.rows[position].id == .feature(feature.id) else { return }
                                        model.selection = position
                                        model.openSelected(reveal: false)
                                    }
                                case .project(let project):
                                    PinnedFolderRow(name: project.name, path: project.path, keyword: project.keyword, selected: position == model.selection, expanded: expanded) {
                                        model.openProject(project)
                                    }
                                    .overlay(ContextMenuArea { model.contextMenu(for: project) })
                                case .dialogFolder(let folder, let source):
                                    PinnedFolderRow(name: folder.name, path: folder.path, source: source, selected: position == model.selection, expanded: expanded) {
                                        model.selection = position
                                        model.openSelected(reveal: false)
                                    }
                                case .finderWindow(_, let title):
                                    PinnedFolderRow(name: title, path: nil, source: .finder, finderAccessDenied: model.finderAccessDenied,
                                                    selected: position == model.selection, expanded: expanded) {
                                        model.selection = position
                                        model.openSelected(reveal: false)
                                    }
                                case .file(let result):
                                    fileRow(result, position: position, compact: compact, columns: fileColumns)
                                        .onAppear { if expanded { model.approachPageEnd(position, id: row.id) } }
                                }
                            }
                            .id(ListAnchor.row(position))
                        }
                        if expanded && model.hasMoreResults {
                            FileSearchLoadMoreSentinel(model: model, isLoadingResults: model.isLoadingResults)
                                .id(model.rows.count)
                        }
                    }
                    .padding(.horizontal, Self.listPadding)
                    .padding(.bottom, Self.listPadding)
                    .onPreferenceChange(RowButtonFrames.self) {
                        if Self.recordsButtonFrames { model.buttonFrames = $0 }
                    }
                }
                .scrollIndicators(.never)
                .onChange(of: ScrollRequest(selection: model.selectedRow?.id, position: model.selection,
                                            viewportHeight: listHeight), initial: true) { old, new in
                    if expanded {
                        let bodyHeight = max(0, listHeight - 2 * Self.listPadding)
                        model.visiblePageRows = max(1, Int(bodyHeight / Self.expandedRowHeight))
                    }
                    let minHeight = expanded ? Self.expandedRowHeight : Self.rowHeight + Self.footerHeight
                    // 结果先到、原生面板后变高。不能在折叠高度里滚动，否则首行会留在可视区上方。
                    guard new.viewportHeight >= minHeight else { return }
                    let selectionChanged = old.selection != new.selection || old.position != new.position
                    let becameVisible = old.viewportHeight < minHeight
                    guard selectionChanged || becameVisible || !expanded else { return }
                    guard model.selectedRow != nil else { return }
                    if model.selection == 0 { proxy.scrollTo(ListAnchor.top, anchor: .top) }
                    else { proxy.scrollTo(ListAnchor.row(model.selection)) }
                    // macOS 15 的 LazyVStack 滚到末行时可能把下方 1pt 哨兵留在视口外，选中到达页尾时主动续页。
                    if expanded && selectionChanged && model.hasMoreResults && !model.rows.isEmpty
                        && model.selection >= model.rows.count - 1 {
                        model.approachLastRow()
                    }
                }
            }
            if !expanded {
                Divider().opacity(0.6)
                FileSearchFooter(model: model, contentIndex: contentIndex, availableWidth: max(0, viewportWidth - 24))
                    .equatable()
                    .padding(.horizontal, 12)
                    .frame(height: Self.footerHeight)
            }
        }
        .background {
            if !expanded { VisualEffectBackground().clipShape(card) }
        }
        .overlay {
            if !expanded { card.strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5).allowsHitTesting(false) }
        }
        .shadow(color: .black.opacity(expanded ? 0 : 0.25), radius: 10, y: 4)
    }

    private func fileRow(_ result: FileSearchResult, position: Int, compact: Bool, columns: FileResultColumns) -> some View {
        let isRenamingRow = model.renamingPath == result.path
        return FileResultRow(
            model: model,
            result: result,
            position: position,
            isSelected: position == model.selection,
            isRenaming: isRenamingRow,
            renameFocusToken: isRenamingRow ? model.renameFocusToken : 0,
            confirmingDelete: model.confirmingDelete == result.path,
            expanded: model.isExpanded,
            inFileDialog: model.inFileDialog,
            distinctFolder: model.duplicateFolderLabels[result.path],
            wasOpened: model.history?.hasOpened(result.path) == true && !model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            folderHighlightTerms: model.folderHighlightTerms,
            contentHighlightTerms: result.snippet == nil ? [] : model.contentHighlightTerms(for: result),
            compact: compact,
            columns: columns
        ).equatable()
    }

    private func columnHeaders(_ columns: FileResultColumns) -> some View {
        let inset = Self.listPadding + FileSearchRowStyle.inset
        return HStack(spacing: FileSearchRowStyle.spacing) {
            sortColumn(L("名称"), first: .nameAscending, second: .nameDescending, firstIsAscending: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            sortColumn(L("所在目录"), first: .folder, second: .folderDescending, firstIsAscending: true)
                .frame(width: FileResultColumns.folderWidth, alignment: .leading)
            if columns.showsDate {
                sortColumn(L("修改时间"), first: .newest, second: .oldest)
                    .frame(width: FileResultColumns.dateWidth, alignment: .leading)
            }
            if columns.showsSize {
                sortColumn(L("大小"), first: .largest, second: .smallest)
                    .frame(width: FileResultColumns.sizeWidth, alignment: .trailing)
            }
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.leading, inset + FileSearchRowStyle.iconSize(expanded: true) + FileSearchRowStyle.spacing)
        .padding(.trailing, inset)
        .frame(height: FileResultColumns.headerHeight)
        .overlay(alignment: .bottom) { Divider().padding(.horizontal, inset).opacity(0.6) }
    }

    private func sortColumn(_ title: String, first: FileSearchOrder, second: FileSearchOrder,
                            firstIsAscending: Bool = false) -> some View {
        let order = model.panelOptions.order
        let active = order == first || order == second
        return Button {
            model.panelOptions.order = order == first ? second : first
        } label: {
            HStack(spacing: 4) {
                Text(title)
                if active {
                    Image(systemName: (order == first) == firstIsAscending ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(active ? .primary : .secondary)
        .accessibilityValue(active ? order.title : "")
        .help(L("按“%@”排序", title))
    }

    private var homophoneBanner: some View {
        HStack(spacing: 8) {
            Text(L("未直接匹配"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.accentColor.opacity(0.14), in: Capsule())
            Text(L("下面是读音相近的结果"))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: Self.homophoneBannerHeight)
    }

    private func sectionHeader(_ title: String) -> some View {
        HStack(spacing: 6) {
            Text(title)
            Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 0.5)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .frame(height: Self.sectionHeaderHeight)
    }

    private var status: some View {
        FileSearchEmptyStatus(model: model, index: index, contentIndex: contentIndex, statusHeight: Self.statusHeight)
    }
}

enum FileResultColumns: Equatable {
    case none, folder, folderAndDate, all

    static let headerHeight: CGFloat = 29
    static let folderWidth: CGFloat = 178
    static let dateWidth: CGFloat = 132
    static let sizeWidth: CGFloat = 70

    init(width: CGFloat) {
        let spacing = FileSearchRowStyle.spacing
        let leadingArea = 2 * (FileSearchView.listPadding + FileSearchRowStyle.inset)
            + FileSearchRowStyle.iconSize(expanded: true) + 2 * spacing
        // Leave room for two lines of filename and a content match before adding metadata columns.
        let available = width - leadingArea - 220
        let folder = Self.folderWidth + spacing
        let date = Self.dateWidth + spacing
        if available >= folder + date + Self.sizeWidth + spacing { self = .all }
        else if available >= folder + date { self = .folderAndDate }
        else if available >= folder { self = .folder }
        else { self = .none }
    }

    var showsFolder: Bool { self != .none }
    var showsDate: Bool { self == .folderAndDate || self == .all }
    var showsSize: Bool { self == .all }
}

/// 仅在文件索引运行中时显示的小旋转器，避免索引计数刷新重绘整个搜索面板。
private struct FileSearchIndexingSpinner: View {
    @ObservedObject var index: FileIndex

    var body: some View {
        if index.isIndexing {
            ProgressView().controlSize(.small)
        }
    }
}

@MainActor
private func searchButton(_ title: String, key: String?, symbol: String, showKey: Bool = true, showTitle: Bool = true,
                          action: @escaping () -> Void) -> some View {
    Button(action: action) {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            if showTitle { Text(title) }
            if showKey, let key { Text(key).foregroundStyle(.secondary).font(.caption2) }
        }
        .font(.caption).padding(.horizontal, 7).frame(minWidth: 26, minHeight: 23).fixedSize()
    }
    .buttonStyle(.chip())
    .accessibilityLabel(title)
    .help(key.map { "\(title)  \($0)" } ?? title)
}

/// 排序菜单与工具栏只随显示选项变化，不随每次文件名命中重新创建。
private struct FileSearchHeaderTools: View, Equatable {
    let model: FileSearchModel
    let showsInspector: Bool
    let tight: Bool
    let isRenaming: Bool
    let visible: Bool
    let hasFilters: Bool
    let galleryAvailable: Bool
    let isGallery: Bool
    let inspectorActive: Bool
    let order: FileSearchOrder

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.showsInspector == rhs.showsInspector && lhs.tight == rhs.tight
            && lhs.isRenaming == rhs.isRenaming && lhs.visible == rhs.visible && lhs.hasFilters == rhs.hasFilters
            && lhs.galleryAvailable == rhs.galleryAvailable && lhs.isGallery == rhs.isGallery
            && lhs.inspectorActive == rhs.inspectorActive && lhs.order == rhs.order
    }

    var body: some View {
        let title = visible ? L("隐藏筛选") : L("显示筛选")
        return HStack(spacing: tight ? 2 : 4) {
            FileSearchSyntaxButton(isRenaming: isRenaming, action: model.onShowSyntaxMenu).equatable()
            if galleryAvailable {
                let modeHelp = isGallery ? L("切换到列表视图（⌘1）") : L("切换到图片画廊视图（⌘2）")
                Button {
                    model.expandedViewMode = isGallery ? .list : .gallery
                    model.focusSearch()
                } label: {
                    Image(systemName: isGallery ? "list.bullet" : "square.grid.2x2")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.searchPanelTool(active: isGallery))
                .accessibilityLabel(isGallery ? L("列表视图") : L("画廊视图"))
                .help(modeHelp)
            }

            if showsInspector {
                let inspectorTitle = inspectorActive ? L("隐藏正文命中预览") : L("正文命中预览")
                Button {
                    model.toggleContentInspector()
                } label: {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.searchPanelTool(active: inspectorActive))
                .accessibilityLabel(inspectorTitle)
                .help("\(inspectorTitle)  ⌘I")
            }

            Menu {
                Picker(L("排序"), selection: Binding(get: { model.panelOptions.order }, set: { model.panelOptions.order = $0 })) {
                    ForEach(FileSearchOrder.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 26, height: 28)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(L("排序"))
            .accessibilityValue(order.title)
            .help(L("排序"))

            Button {
                model.showsPanelFilters.toggle()
                model.focusSearch()
            } label: {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.searchPanelTool(active: visible || hasFilters))
            .accessibilityLabel(title)
            .accessibilityValue(hasFilters ? L("筛选已启用") : "")
            .help(title)
        }
    }
}

/// 页脚按容器宽度确定性选择展示密度，避免 ViewThatFits 每次更新重复测量三套完整按钮树。
private struct FileSearchFooter: View, Equatable {
    let model: FileSearchModel
    let contentIndex: ContentIndex
    let availableWidth: CGFloat
    private let count: Int
    private let hasFile: Bool
    private let folderResult: FileSearchResult?
    private let projectPath: String?
    private let canCollapse: Bool
    private let searchesContent: Bool
    private let hasMultipleScopes: Bool
    private let inFolder: Bool
    private let hasMoreResults: Bool
    private let isPreviewing: Bool
    private let isLoadingMore: Bool
    private let isLoadingResults: Bool
    private let isExpanded: Bool
    private let canShowResultMenu: Bool
    private let showsPinnedFolders: Bool
    private let inFileDialog: Bool
    private let hasDeferredRefresh: Bool
    private let statusNotice: String?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.contentIndex === rhs.contentIndex
            && Int(lhs.availableWidth / 16) == Int(rhs.availableWidth / 16)
            && lhs.count == rhs.count && lhs.hasFile == rhs.hasFile
            && lhs.folderResult?.path == rhs.folderResult?.path
            && lhs.projectPath == rhs.projectPath && lhs.canCollapse == rhs.canCollapse
            && lhs.searchesContent == rhs.searchesContent && lhs.hasMultipleScopes == rhs.hasMultipleScopes
            && lhs.inFolder == rhs.inFolder && lhs.hasMoreResults == rhs.hasMoreResults
            && lhs.isPreviewing == rhs.isPreviewing && lhs.isLoadingMore == rhs.isLoadingMore
            && lhs.isLoadingResults == rhs.isLoadingResults && lhs.isExpanded == rhs.isExpanded
            && lhs.canShowResultMenu == rhs.canShowResultMenu && lhs.showsPinnedFolders == rhs.showsPinnedFolders
            && lhs.inFileDialog == rhs.inFileDialog && lhs.hasDeferredRefresh == rhs.hasDeferredRefresh
            && lhs.statusNotice == rhs.statusNotice
    }

    init(model: FileSearchModel, contentIndex: ContentIndex, availableWidth: CGFloat) {
        self.model = model
        self.contentIndex = contentIndex
        self.availableWidth = availableWidth
        count = model.rows.count
        let selected = model.selectedResult
        hasFile = selected != nil
        folderResult = selected?.canSearchInside == true ? selected : nil
        if case .project(let project) = model.selectedRow { projectPath = project.path }
        else { projectPath = nil }
        canCollapse = model.isExpanded && !model.openedDirectlyExpanded
        searchesContent = model.searchesContent && [.all, .contents].contains(model.effectiveScope)
        hasMultipleScopes = model.availableScopes.count > 1
        inFolder = model.folder != nil
        hasMoreResults = model.hasMoreResults
        isPreviewing = model.isPreviewing
        isLoadingMore = model.isLoadingMore
        isLoadingResults = model.isLoadingResults
        isExpanded = model.isExpanded
        canShowResultMenu = model.canShowResultMenu
        showsPinnedFolders = model.showsPinnedFolders
        inFileDialog = model.inFileDialog
        hasDeferredRefresh = model.hasDeferredRefresh
        statusNotice = model.statusNotice
    }

    private enum FooterDensity: Equatable { case detailed, compact, icons }

    private var density: FooterDensity {
        guard !dynamicTypeSize.isAccessibilitySize && dynamicTypeSize < .xxLarge else { return .icons }
        let typeExtra: CGFloat = dynamicTypeSize >= .xLarge ? 100 : 0
        let extra: CGFloat = (folderResult != nil ? 96 : 0) + (hasDeferredRefresh ? 110 : 0) + typeExtra
        let detailedMin: CGFloat = (isExpanded ? 820 : 600) + extra
        let compactMin: CGFloat = (isExpanded ? 540 : 420) + extra
        if availableWidth >= detailedMin { return .detailed }
        if availableWidth >= compactMin { return .compact }
        return .icons
    }

    var body: some View {
        resultFooter(density: density)
    }

    private func pageControls(iconOnly: Bool) -> some View {
        HStack(spacing: 8) {
            if count > 0 {
                Text(hasMoreResults ? L("已显示 %ld 项", count) : L("%ld 项结果", count))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .fixedSize(horizontal: !iconOnly, vertical: false)
            }
            if hasMoreResults && !isPreviewing {
                // 输入时仍保留上一页，暂时禁用按钮，不反复插入加载指示改变页脚宽度。
                if isLoadingMore { ProgressView().controlSize(.mini) }
                searchButton(L("继续加载"), key: nil, symbol: "plus", showTitle: !iconOnly) { model.loadMoreResults() }
                    .disabled(isLoadingResults)
            }
        }
    }

    private func resultFooter(density: FooterDensity) -> some View {
        let detailed = density == .detailed
        let iconOnly = density == .icons
        return HStack(spacing: iconOnly ? 6 : 8) {
            if isExpanded { pageControls(iconOnly: iconOnly) }
            if hasFile || canShowResultMenu {
                searchButton(L("更多操作"), key: "Ctrl+O / ⌘O", symbol: "ellipsis", showKey: false, showTitle: detailed) {
                    model.onShowResultMenu()
                }
                .disabled(!canShowResultMenu)
            }
            if hasFile {
                if let result = folderResult {
                    searchButton(L("在此搜索"), key: "⌘F", symbol: "magnifyingglass", showKey: detailed, showTitle: !iconOnly) {
                        model.searchInside(result)
                    }
                }
                searchButton(isPreviewing ? L("关闭预览") : L("快速查看"), key: "⌘Y",
                             symbol: isPreviewing ? "eye.slash" : "eye", showKey: detailed, showTitle: !iconOnly) {
                    model.toggleQuickLook()
                }
            } else if let projectPath {
                searchButton(L("取消固定"), key: nil, symbol: "pin.slash", showTitle: !iconOnly) { model.unpinProject(projectPath) }
            }
            Spacer(minLength: 0)
            if let notice = statusNotice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else if !iconOnly && count > 0 {
                KeyHint(key: "Enter", action: showsPinnedFolders ? L("在此搜索") : inFileDialog ? L("前往文件夹") : L("打开"))
            }
            if statusNotice == nil, detailed, hasFile {
                KeyHint(key: "Ctrl+Enter", action: L("在访达中显示"))
            }
            if hasDeferredRefresh {
                Button {
                    model.flushDeferredRefresh()
                } label: {
                    HStack(spacing: 4) {
                        Circle().fill(Color.accentColor).frame(width: 5, height: 5)
                        Text(iconOnly ? L("刷新") : L("有新变化，移开后刷新"))
                    }
                    .font(.caption)
                    .padding(.horizontal, 7).frame(minHeight: 22).fixedSize()
                }
                .buttonStyle(.chip())
                .help(L("文件有变化；鼠标移开列表或点击此处刷新"))
            }
            FileSearchFooterContentStatus(
                contentIndex: contentIndex,
                searchesContent: searchesContent,
                detailed: detailed,
                hasMultipleScopes: hasMultipleScopes,
                isExpanded: canCollapse,
                inFolder: inFolder
            )
        }
    }
}

/// 页脚右侧的正文读取进度，局部订阅 ContentIndex。
private struct FileSearchFooterContentStatus: View {
    @ObservedObject var contentIndex: ContentIndex
    let searchesContent: Bool
    let detailed: Bool
    let hasMultipleScopes: Bool
    let isExpanded: Bool
    let inFolder: Bool

    var body: some View {
        if searchesContent && contentIndex.pendingCount > 0 {
            ProgressView().controlSize(.mini).accessibilityLabel(L("正在读取文件内容")).help(L("正在读取文件内容"))
            if detailed { Text(L("正在读取文件内容")).font(.caption).foregroundStyle(.secondary).fixedSize() }
        } else if detailed {
            if hasMultipleScopes { KeyHint(key: "Tab", action: L("切换范围")) }
            if isExpanded { KeyHint(key: "Esc", action: L("收起")) }
            else if !inFolder { KeyHint(key: "Esc", action: L("关闭")) }
        }
    }
}

/// 空结果状态栏：仅在无结果时挂载，局部订阅 FileIndex / ContentIndex。
@MainActor
private final class EmptySearchDrives: ObservableObject {
    @Published var paths: [String] = []
    @Published var revision = 0
}

private struct FileSearchEmptyStatus: View {
    @StateObject private var drives = EmptySearchDrives()
    @ObservedObject var model: FileSearchModel
    @ObservedObject var index: FileIndex
    @ObservedObject var contentIndex: ContentIndex
    let statusHeight: CGFloat

    private var card: RoundedRectangle { RoundedRectangle(cornerRadius: 16, style: .continuous) }

    private var showsRecentChips: Bool {
        model.isExpanded
            && !model.inFileDialog
            && model.folder == nil
            && !model.hasPanelFilters
            && model.effectiveScope != .system
            && !model.waitingForNames
            && !model.searchingContent
            && model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !model.recentQueries.isEmpty
    }

    private struct DriveRequest: Equatable {
        let locations: [FileSearchLocation]
        let revision: Int
    }

    private func useDrive(_ path: String, permanently: Bool) {
        guard index.isAvailableDrive(path) else {
            drives.paths.removeAll { $0 == path }
            return
        }
        if permanently { model.onAddLocation(path) }
        else { model.searchOnce(in: path) }
    }

    private var canOfferActions: Bool {
        !model.isLoadingResults && !model.needsLongerQuery && model.effectiveScope != .system
            && !index.isIndexing && !index.isScanningDrives
    }

    @ViewBuilder private var recoveryActions: some View {
        if model.hasPanelFilters {
            action(L("清除筛选"), perform: model.clearPanelFilters)
        } else if model.canChooseSearchFolder {
            action(L("只搜这一次…"), perform: model.onChooseFolder)
        }
        if model.isExpanded, let path = (model.filterFolder ?? model.folder)?.path,
           model.selectedFolderIsIndexed == false, model.directoryStatus == nil,
           !model.indexedLocations.contains(where: { $0.path == path }) {
            action(L("加入搜索范围")) { model.onAddLocation(path) }
        }
    }

    private func action(_ title: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title).font(.callout).padding(.horizontal, 10).frame(minHeight: 26)
        }
        .buttonStyle(.chip())
        .fixedSize()
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                if (model.waitingForNames && model.showsSearchingSpinner) || model.searchingContent {
                    ProgressView().controlSize(.small)
                    Text(L("正在搜索…"))
                } else if model.waitingForNames {
                    Color.clear.frame(height: 1)
                } else if model.needsLongerQuery || (model.effectiveScope == .contents && model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                    Image(systemName: "text.magnifyingglass").foregroundStyle(.tertiary)
                    Text(model.hasOnlyFileFilters || model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                         ? L("输入要在文件内容里查找的关键词") : L("至少输入两个汉字或三个字母才搜内容"))
                } else if model.canSearchCurrentContent && contentIndex.pendingCount > 0 && model.directoryStatus == nil {
                    ProgressView().controlSize(.small)
                    Text(L("正在读取文件内容，结果可能还不全…"))
                } else if model.searchesNames, let directory = model.directoryStatus {
                    Image(systemName: directory == .unavailable ? "folder.badge.questionmark" : "folder").foregroundStyle(.tertiary)
                    switch directory {
                    case .partial: Text(L("部分子文件夹无法读取，其余位置没有匹配项"))
                    case .outsideFolder: Text(L("这个路径在当前搜索范围之外"))
                    case .unavailable: Text(L("无法打开这个文件夹，请检查路径或访问权限"))
                    case .listing: Text(L("这个文件夹里没有匹配的项目"))
                    case .offline: Text(L("共享已离线，用访达重新连接"))
                    case .indexing: Text(L("正在收录共享中的文件…"))
                    }
                } else if model.folder == nil && index.isIndexing && model.searchesNames {
                    ProgressView().controlSize(.small)
                    Text(L("正在建立索引，马上就好…"))
                } else if model.folder == nil && index.isScanningDrives && model.searchesNames {
                    ProgressView().controlSize(.small)
                    Text(L("正在扫描外接硬盘，结果可能还不全…"))
                } else if model.effectiveScope == .contents && model.searchFolder != nil {
                    Image(systemName: "folder").foregroundStyle(.tertiary)
                    Text(L("此范围内没有匹配的已收录正文"))
                } else if model.folder != nil {
                    Image(systemName: "folder").foregroundStyle(.tertiary)
                    Text(L("此文件夹及子文件夹中没有匹配项"))
                } else if model.hasPanelFilters {
                    Image(systemName: "line.3.horizontal.decrease.circle").foregroundStyle(.tertiary)
                    Text(L("没有匹配筛选条件的项目"))
                } else if model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
                    Text(model.effectiveScope == .contents ? L("输入要在文件内容里查找的关键词") : L("输入关键词或选择筛选条件"))
                } else {
                    Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
                    Text(L("没有找到，换个关键词或试试拼音首字母"))
                }
                if !model.isExpanded && canOfferActions { recoveryActions }
            }
            if model.isExpanded && canOfferActions {
                HStack(spacing: 10) { recoveryActions }
                if model.canChooseSearchFolder {
                    VStack(spacing: 0) {
                        if !drives.paths.isEmpty {
                            Menu {
                                ForEach(drives.paths, id: \.self) { path in
                                    Section((path as NSString).lastPathComponent) {
                                        Button(L("只搜这一次")) { useDrive(path, permanently: false) }
                                        Button(L("加入搜索范围")) { useDrive(path, permanently: true) }
                                    }
                                }
                            } label: {
                                Label(L("未收录的外接硬盘"), systemImage: "externaldrive")
                            }
                            .fixedSize()
                        }
                    }
                    .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)
                        .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification))
                        .receive(on: DispatchQueue.main)) { _ in drives.revision &+= 1 }
                    .task(id: DriveRequest(locations: model.indexedLocations, revision: drives.revision)) {
                        drives.paths = []
                        guard !index.includeExternalDrives else { return }
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled else { return }
                        let paths = await index.unindexedDrives()
                        if !Task.isCancelled { drives.paths = paths }
                    }
                }
            }
            if showsRecentChips {
                VStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Text(L("最近搜索"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.tertiary)
                        Text("·")
                            .font(.caption)
                            .foregroundStyle(.quaternary)
                            .accessibilityHidden(true)
                        Button(L("清空")) {
                            model.clearQueryHistory()
                        }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    WrappingHStack(horizontalSpacing: 6, verticalSpacing: 6) {
                        ForEach(Array(model.recentQueries.prefix(6)), id: \.self) { recent in
                            let label = recent.count > 22 ? String(recent.prefix(21)) + "…" : recent
                            Button {
                                model.applyHistoryQuery(recent)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(.secondary)
                                    Text(label)
                                        .font(.caption)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 10)
                                .frame(height: 24)
                            }
                            .buttonStyle(.chip())
                            .help(recent)
                        }
                    }
                    .frame(maxWidth: 460)
                }
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: model.isExpanded ? .infinity : nil)
        .frame(height: model.isExpanded ? nil : statusHeight)
        .background {
            if !model.isExpanded { VisualEffectBackground().clipShape(card) }
        }
        .overlay {
            if !model.isExpanded { card.strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5).allowsHitTesting(false) }
        }
        .shadow(color: .black.opacity(model.isExpanded ? 0 : 0.25), radius: 10, y: 4)
    }
}

/// 展开列表底部的自动翻页哨兵：仅在实际处于视口内时才触发继续加载，防止翻页级联。
private final class LoadMoreSentinelState: ObservableObject {
    var visible = false
}

struct FileSearchLoadMoreSentinel: View {
    let model: FileSearchModel
    let isLoadingResults: Bool
    @StateObject private var state = LoadMoreSentinelState()

    var body: some View {
        Color.clear.frame(height: 1)
            .accessibilityHidden(true)
            .onAppear {
                state.visible = true
                model.approachLastRow()
            }
            .onDisappear {
                state.visible = false
            }
            .onChange(of: isLoadingResults) { wasLoading, loading in
                if wasLoading && !loading && state.visible {
                    model.approachLastRow()
                }
            }
    }
}

/// 纯 SwiftUI 图标视图：零 NSView、零每行 @StateObject、零每行 .task；输入停顿后由 model 批量拉取真实缩略图并通知更新。
private final class FileIconUpdates: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
}

struct FileResultIcon: View {
    let model: FileSearchModel
    let result: FileSearchResult
    let size: CGFloat
    @ObservedObject private var updates: FileIconUpdates

    init(model: FileSearchModel, result: FileSearchResult, size: CGFloat) {
        self.model = model
        self.result = result
        self.size = size
        updates = model.iconUpdates
    }

    var body: some View {
        Image(nsImage: model.icon(for: result))
            .resizable()
            .frame(width: size, height: size)
            .onAppear { model.requestIcon(for: result) }
    }
}

private final class FileTitleUpdates: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
}

/// 同一文件继续命中时，仅标题需要随输入改变高亮。保持行内图标、目录、悬停和按钮不变。
private struct FileResultTitle: View {
    @ObservedObject var updates: FileTitleUpdates
    let model: FileSearchModel
    let result: FileSearchResult
    let expanded: Bool
    let isSelected: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(TextHighlight.attributed(
            result.name, spans: model.nameHighlightRanges(for: result), fontSize: 14,
            highlightColor: expanded ? TextHighlight.highlightColor(for: colorScheme, selected: isSelected) : .primary
        ))
        .font(.system(size: 14))
        .lineLimit(1)
        .truncationMode(.middle)
    }
}

/// 列表复用固定大小的文字区。紧凑面板保留两行，展开面板沿用表头列宽。
private struct FileResultLine: NSViewRepresentable {
    @ObservedObject var updates: FileTitleUpdates
    let model: FileSearchModel
    let result: FileSearchResult
    let selected: Bool
    let expanded: Bool
    let folder: String
    let layout: FileResultLineView.Layout
    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context: Context) -> FileResultLineView { FileResultLineView() }

    func updateNSView(_ view: FileResultLineView, context: Context) {
        let highlights = model.nameHighlightNSRanges(for: result)
        let color = expanded ? TextHighlight.highlightNSColor(for: colorScheme, selected: selected) : .labelColor
        view.update(name: result.name, highlights: highlights, color: color, folder: folder, layout: layout)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: FileResultLineView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: expanded ? FileSearchView.expandedRowHeight : FileSearchView.rowHeight)
    }
}

private struct FileResultRow: View, Equatable {
    let model: FileSearchModel
    let result: FileSearchResult
    let position: Int
    let isSelected: Bool
    let isRenaming: Bool
    let renameFocusToken: Int
    let confirmingDelete: Bool
    let expanded: Bool
    let inFileDialog: Bool
    let distinctFolder: String?
    let wasOpened: Bool
    let folderHighlightTerms: [String]
    let contentHighlightTerms: [String]
    let compact: Bool
    let columns: FileResultColumns

    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.colorScheme) private var colorScheme

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.result == rhs.result && lhs.position == rhs.position
            && lhs.isSelected == rhs.isSelected
            && lhs.isRenaming == rhs.isRenaming && lhs.renameFocusToken == rhs.renameFocusToken
            && lhs.confirmingDelete == rhs.confirmingDelete && lhs.expanded == rhs.expanded
            && lhs.inFileDialog == rhs.inFileDialog && lhs.distinctFolder == rhs.distinctFolder
            && lhs.wasOpened == rhs.wasOpened
            && lhs.folderHighlightTerms == rhs.folderHighlightTerms && lhs.contentHighlightTerms == rhs.contentHighlightTerms
            && lhs.compact == rhs.compact && lhs.columns == rhs.columns
    }

    private static let home = FileManager.default.homeDirectoryForCurrentUser.path
    private static let sizeFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .binary
        return formatter
    }()
    private static var dateFormatterLocale: String?
    private static var cachedDateFormatter: DateFormatter?

    private static func formatModified(_ timestamp: Double) -> String {
        let locale = AppLanguage.uiLocale
        if cachedDateFormatter == nil || dateFormatterLocale != locale.identifier {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.dateStyle = .short
            formatter.timeStyle = .short
            cachedDateFormatter = formatter
            dateFormatterLocale = locale.identifier
        }
        return cachedDateFormatter!.string(from: Date(timeIntervalSince1970: timestamp))
    }

    /// 所在的文件夹，个人文件夹写成 ~
    private var fullFolder: String {
        let parent = (result.path as NSString).deletingLastPathComponent
        if parent == Self.home { return "~" }
        if parent.hasPrefix(Self.home + "/") { return "~" + parent.dropFirst(Self.home.count) }
        return parent
    }

    private var folderTruncation: Text.TruncationMode { distinctFolder == nil ? .head : .tail }

    private var modified: String? {
        result.metadata.map { Self.formatModified($0.modified) }
    }

    private var size: String? {
        guard let bytes = result.metadata?.size else { return nil }
        if !result.isDirectory && bytes == 0 { return L("空文件") }
        return Self.sizeFormatter.string(fromByteCount: bytes)
    }

    private var unmatchedFolderTerms: [String] {
        TextHighlight.unmatchedTerms(in: result.name, terms: folderHighlightTerms)
    }

    // 同一位置继续命中同一文件时，保留拖放、点按手势和菜单。标题独立更新高亮。
    var body: some View {
        return Group {
            if isRenaming {
                row
            } else if expanded {
                row.onTapGesture(count: 2) {
                    if model.isRenaming { model.cancelRename(refocus: false) }
                    model.selectRow(at: position)
                    model.openSelected(clicked: result)
                }
                .simultaneousGesture(TapGesture().onEnded {
                    if model.isRenaming { model.cancelRename(refocus: false) }
                    model.selectRow(at: position)
                })
            } else {
                row.onTapGesture {
                    if model.isRenaming { model.cancelRename(refocus: false) }
                    model.selectRow(at: position)
                    model.openSelected(clicked: result)
                }
            }
        }
        .onDrag { model.dragItem(for: result) }
        .overlay(ContextMenuArea(quickRow: .init(position: position, path: result.path)) {
            isRenaming ? nil : model.contextMenu(for: result)
        })
    }

    private var row: some View {
        let iconSize = FileSearchRowStyle.iconSize(expanded: expanded)
        let fullFolderText = fullFolder
        let folderText = distinctFolder ?? fullFolderText
        let folderTerms = unmatchedFolderTerms
        let isEmptyFile = !result.isDirectory && result.metadata?.size == 0
        return HoverReader { hovering in
            let wantsHelp = hovering && (expanded || distinctFolder != nil)
            let showActions = !isRenaming && !expanded && !inFileDialog && (isSelected || hovering || confirmingDelete)
            let modifiedText = (columns.showsDate || wantsHelp) ? modified : nil
            let sizeText = (columns.showsSize || wantsHelp) ? size : nil
            let helpText = wantsHelp
                ? ([result.path] + [modifiedText, sizeText].compactMap { $0 }).joined(separator: "\n")
                : ""
            HStack(spacing: FileSearchRowStyle.spacing) {
                FileResultIcon(model: model, result: result, size: iconSize)
                if layoutDirection == .leftToRight && !isRenaming && result.snippet == nil && !wasOpened
                    && !result.isHomophone && (!isEmptyFile || columns.showsSize) && folderTerms.isEmpty {
                    let layout: FileResultLineView.Layout = columns.showsFolder
                        ? .columns(modified: columns.showsDate ? modifiedText ?? "—" : nil,
                                   size: columns.showsSize ? sizeText ?? "—" : nil)
                        : .stacked(truncateHead: distinctFolder == nil)
                    FileResultLine(updates: model.titleUpdates, model: model, result: result, selected: isSelected,
                                   expanded: expanded, folder: folderText, layout: layout)
                        .frame(maxWidth: .infinity)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel([result.name, fullFolderText, columns.showsDate ? modifiedText : nil,
                                             columns.showsSize ? sizeText : nil].compactMap { $0 }.joined(separator: ", "))
                    if showActions { actions.fixedSize() }
                } else {
                    if isRenaming {
                        InlineRenameField(
                            text: Binding(get: { model.renameDraft }, set: { model.renameDraft = $0 }),
                            stemLength: FileRename.stemUTF16Length(
                                for: (result.path as NSString).lastPathComponent,
                                isDirectory: result.isDirectory,
                                isPackage: result.isDirectory && !result.canSearchInside
                            ),
                            focusToken: renameFocusToken,
                            onCommit: { model.commitRename() },
                            onCancel: { model.cancelRename() },
                            onFocusLost: { model.cancelRename(refocus: false) }
                        )
                        .frame(maxWidth: .infinity)
                    } else if let snippet = result.snippet {
                        // 正文命中显示文件名和摘要。没有独立目录列时才在第一行补位置。
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                highlightedName.layoutPriority(1)
                                if wasOpened { openedBadge }
                                if !columns.showsFolder {
                                    Text(folderText)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(folderTruncation)
                                        .accessibilityLabel(fullFolderText)
                                }
                            }
                            highlighted(snippet, terms: contentHighlightTerms, size: 12, includePinyin: false)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                highlightedName
                                if wasOpened { openedBadge }
                                if isEmptyFile && !columns.showsSize {
                                    Text(L("空文件"))
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.primary.opacity(0.06), in: Capsule())
                                }
                                if result.isHomophone { Text(L("同音")).font(.caption2).foregroundStyle(.secondary) }
                            }
                            if !columns.showsFolder {
                                highlighted(folderText, terms: folderTerms, size: 11, includePinyin: true)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(folderTruncation)
                                    .accessibilityLabel(fullFolderText)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                    // 选中的、鼠标停着的、等着确认删除的那条才显示，免得每条都是按钮
                    if showActions {
                        actions
                    }
                    if columns.showsFolder {
                        highlighted(folderText, terms: folderTerms, size: 11, includePinyin: true)
                            .frame(width: FileResultColumns.folderWidth, alignment: .leading)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                            .accessibilityLabel(fullFolderText)
                    }
                    if columns.showsDate {
                        Text(modifiedText ?? "—").frame(width: FileResultColumns.dateWidth, alignment: .leading)
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                    }
                    if columns.showsSize {
                        Text(sizeText ?? "—").frame(width: FileResultColumns.sizeWidth, alignment: .trailing)
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                    }
                }
            }
            .modifier(FileSearchRowStyle(expanded: expanded, selected: isSelected, hovering: hovering))
            .help(helpText)
            .onChange(of: hovering ? result.path : nil) { previous, current in
                if let current { model.hoveredPath = current }
                else if model.hoveredPath == previous { model.hoveredPath = nil }
            }
        }
    }

    /// 定位、复制、删除。删除放最右边：点一下变成红色的“确定删除”，往左变宽，鼠标下面还是它
    private var actions: some View {
        HStack(spacing: 4) {
            button(.reveal, L("定位"), symbol: "folder", help: L("在访达中显示"))
            button(.copy, L("复制"), symbol: "doc.on.doc", help: L("复制文件，可以粘贴到访达或聊天窗口"))
            button(.delete, confirmingDelete ? L("确定删除") : L("删除"), symbol: "trash",
                   help: L("移到废纸篓，要点两下"), destructive: confirmingDelete)
        }
    }

    private func button(_ kind: FileRowButton, _ title: String, symbol: String, help: String, destructive: Bool = false) -> some View {
        Button {
            model.tapped(kind, on: result, clickCount: NSApp.currentEvent?.clickCount ?? 1)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .medium))
                if !compact || destructive {
                    Text(title).font(.system(size: 11, weight: destructive ? .semibold : .regular))
                }
            }
            .padding(.horizontal, 7)
            .frame(height: 22)
            .fixedSize()
        }
        .buttonStyle(.chip(destructive: destructive))
        .accessibilityLabel(title)
        .help(help)
        .background {
            if FileSearchView.recordsButtonFrames {
                GeometryReader { geo in
                    Color.clear.preference(key: RowButtonFrames.self,
                                           value: [FileRowButton.Slot(path: result.path, button: kind): geo.frame(in: .global)])
                }
            }
        }
    }

    private var openedBadge: some View {
        Text(L("打开过"))
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Color.primary.opacity(0.06), in: Capsule())
            .fixedSize()
    }

    private var highlightedName: some View {
        FileResultTitle(updates: model.titleUpdates, model: model, result: result, expanded: expanded, isSelected: isSelected)
    }

    /// 搜索词在文件名、父目录或正文摘要中的实际命中位置（词首优先、重音折叠、支持拼音）。
    private func highlighted(_ value: String, terms: [String], size: CGFloat, includePinyin: Bool) -> Text {
        guard !terms.isEmpty else { return Text(verbatim: value) }
        return Text(TextHighlight.attributed(
            value,
            terms: terms,
            fontSize: size,
            highlightColor: expanded ? TextHighlight.highlightColor(for: colorScheme, selected: isSelected) : .primary,
            weight: .semibold,
            includePinyin: includePinyin
        ))
    }
}

/// 显示着的按钮在窗口里的位置（自测用）
private struct RowButtonFrames: PreferenceKey {
    static let defaultValue: [FileRowButton.Slot: CGRect] = [:]

    static func reduce(value: inout [FileRowButton.Slot: CGRect], nextValue: () -> [FileRowButton.Slot: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// 结果的右键菜单：打开、打开方式、在访达中显示、复制、复制路径、移到废纸篓。
enum FileContextMenu {
    static func make(for result: FileSearchResult, inFileDialog: Bool = false, pinItem: NSMenuItem? = nil,
                     excludeFolderItem: NSMenuItem? = nil,
                     searchInside: @escaping () -> Void, preview: @escaping () -> Void,
                     rename: (() -> Void)? = nil,
                     perform: @escaping (FileAction) -> Void) -> NSMenu {
        let url = result.fileURL
        let menu = NSMenu()
        if inFileDialog {
            menu.addItem(ActionMenuItem(L("前往文件夹"), symbol: "folder") { perform(.goToFolder) })
        } else {
            menu.addItem(ActionMenuItem(L("打开"), symbol: "arrow.up.forward.app") { perform(.open) })
        }
        if result.canSearchInside {
            menu.addItem(ActionMenuItem(L("在此文件夹中搜索"), symbol: "folder", handler: searchInside))
            if let pinItem { menu.addItem(pinItem) }
        }
        if let openWith = openWithItem(url, perform: perform) { menu.addItem(openWith) }
        menu.addItem(ActionMenuItem(L("快速查看"), symbol: "eye", handler: preview))
        menu.addItem(ActionMenuItem(L("在访达中显示"), symbol: "folder") { perform(.reveal) })
        if let rename {
            menu.addItem(.separator())
            menu.addItem(ActionMenuItem(L("重命名"), symbol: "pencil", handler: rename))
        }
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(L("复制"), symbol: "doc.on.doc") { perform(.copy) })
        menu.addItem(ActionMenuItem(L("复制路径"), symbol: "link") { perform(.copyPath) })
        if let excludeFolderItem {
            menu.addItem(.separator())
            menu.addItem(excludeFolderItem)
        }
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(L("移到废纸篓"), symbol: "trash") { perform(.trash) })
        return menu
    }

    /// 能打开它的应用，默认的那个放最上面。应用程序本身不用选
    private static func openWithItem(_ url: URL, perform: @escaping (FileAction) -> Void) -> NSMenuItem? {
        guard url.pathExtension.lowercased() != "app" else { return nil }
        let workspace = NSWorkspace.shared
        let preferred = workspace.urlForApplication(toOpen: url)?.standardizedFileURL
        // 同一个应用装了几份时（比如“下载”里还有一份）只列一个
        var seen = Set<String>()
        let apps = workspace.urlsForApplications(toOpen: url)
            .map { (url: $0.standardizedFileURL, name: FileManager.default.displayName(atPath: $0.path)) }
            .sorted { a, b in
                if (a.url == preferred) != (b.url == preferred) { return a.url == preferred }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            .filter { seen.insert($0.name).inserted }
        guard !apps.isEmpty else { return nil }

        let submenu = NSMenu()
        for app in apps {
            let isDefault = app.url == preferred
            let item = ActionMenuItem(isDefault ? L("%@（默认）", app.name) : app.name) { perform(.openWith(app.url)) }
            let icon = workspace.icon(forFile: app.url.path)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            submenu.addItem(item)
            if isDefault && apps.count > 1 { submenu.addItem(.separator()) }
        }
        let item = NSMenuItem(title: L("打开方式"), action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil)
        item.submenu = submenu
        return item
    }
}

/// 点了就执行一段代码的菜单项
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, symbol: String? = nil, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func run() { handler() }
}

/// 盖在一条结果上：右键（和按着 Ctrl 点）弹出菜单，左键、滚轮照常交给下面的 SwiftUI。
struct ContextMenuArea: NSViewRepresentable {
    var quickRow: FileSearchQuickOpen.Row? = nil
    let menu: () -> NSMenu?

    func makeNSView(context: Context) -> MenuView { MenuView() }

    func updateNSView(_ view: MenuView, context: Context) {
        view.quickRow = quickRow
        view.makeMenu = menu
    }

    final class MenuView: NSView {
        var quickRow: FileSearchQuickOpen.Row?
        var makeMenu: (() -> NSMenu?)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            let wantsMenu = event.type == .rightMouseDown || event.type == .leftMouseDown && event.modifierFlags.contains(.control)
            return wantsMenu ? super.hitTest(point) : nil
        }

        override func menu(for event: NSEvent) -> NSMenu? { makeMenu?() }
    }
}

/// 搜索框右边的范围选择器。
private struct ScopePicker: View, Equatable {
    enum Presentation: Equatable { case fullTitles, shortTitles, icons, menu }

    let selection: FileSearchScope
    let scopes: [FileSearchScope]
    let inFolder: Bool
    let presentation: Presentation
    let choose: (FileSearchScope) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.selection == rhs.selection && lhs.scopes == rhs.scopes
            && lhs.inFolder == rhs.inFolder && lhs.presentation == rhs.presentation
    }

    var body: some View {
        if presentation == .menu {
            let title = selection.title(inFolder: inFolder)
            Menu {
                Picker(L("搜索范围"), selection: Binding(get: { selection }, set: choose)) {
                    ForEach(scopes) { scope in Text(scope.title(inFolder: inFolder)).tag(scope) }
                }
            } label: {
                label(for: selection, title: title)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 28, height: 28)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(L("搜索范围"))
            .accessibilityValue(title)
            .help(L("搜索范围") + " · " + title + "  Tab")
        } else { buttons }
    }

    private var buttons: some View {
        HStack(spacing: 2) {
            ForEach(scopes) { scope in
                let selected = scope == selection
                let title = scope.title(inFolder: inFolder)
                Button { choose(scope) } label: {
                    HoverReader { hovering in
                        label(for: scope, title: title)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(selected || hovering ? .primary : .secondary)
                            .frame(minWidth: 28, minHeight: 28)
                            .background(Color.primary.opacity(hovering ? 0.07 : 0), in: RoundedRectangle(cornerRadius: 6))
                            .overlay(alignment: .bottom) {
                                if selected {
                                    Capsule().fill(Color.accentColor).frame(width: 14, height: 2)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(title)
            }
        }
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("搜索范围"))
    }

    @ViewBuilder private func label(for scope: FileSearchScope, title: String) -> some View {
        if presentation == .icons || presentation == .menu {
            let symbol = switch scope {
            case .all: "square.grid.2x2"
            case .files: "folder"
            case .contents: "text.alignleft"
            case .system: "gearshape"
            }
            Image(systemName: symbol)
        } else {
            Text(presentation == .shortTitles && scope == .files ? L("文件") : title)
                .padding(.horizontal, presentation == .fullTitles ? 9 : 7)
        }
    }
}
