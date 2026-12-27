// SPDX-License-Identifier: MIT

import AppKit
import Combine
import SwiftUI

/// 剪贴板历史面板（C1）。不会把本程序切到前台，原来的应用保持在前台，选中后直接粘贴到它里面。
final class ClipboardPanel: NSPanel {
    static let size = NSSize(width: 400, height: 460)
    static let previewWidth: CGFloat = 344
    static let expandedWidth = size.width + previewWidth

    var onBecomeKey: (() -> Void)?
    var onResignKey: (() -> Void)?
    var allowKey = true

    init() {
        super.init(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView, .resizable],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = .popUpMenu
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        minSize = NSSize(width: 320, height: 240)
        maxSize = NSSize(width: 980, height: 980)
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = true
        }
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    override var canBecomeKey: Bool { allowKey }
    override var canBecomeMain: Bool { false }

    override func becomeKey() {
        super.becomeKey()
        onBecomeKey?()
    }

    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }
}

/// 数字快贴和连续搜索必须读取当前列表已经排好的那一屏。
@MainActor
protocol ClipboardHistoryViewport: AnyObject {
    var visibleIDs: Set<UUID> { get }
    func scrollingCandidates() -> [UUID]
}

/// 面板的数据和操作。
@MainActor
final class ClipboardPanelModel: ObservableObject {
    enum GroupEditorMode: Equatable {
        case create(assignItemIDs: [UUID])
        case rename(UUID)
        case find
    }

    @Published var query = "" {
        didSet { if query != oldValue && !suppressRefresh { resetResults(typing: true) } }
    }
    @Published var filter: ClipboardFilter = .all {
        didSet {
            if filter != oldValue && !suppressRefresh {
                resetResults()
            }
        }
    }
    @Published var activeGroupID: UUID? {
        didSet { if activeGroupID != oldValue && !suppressRefresh { resetResults() } }
    }
    @Published var sourceApp: String? {
        didSet { if sourceApp != oldValue && !suppressRefresh { resetResults() } }
    }
    @Published private(set) var sourceApps: [String] = []
    @Published private(set) var groups: [ClipboardGroup] = []
    @Published private(set) var canUndo = false
    @Published var recordingPaused = false
    @Published var isWindowPinned = false
    @Published var pastePlainByDefault = false
    @Published var clickAction: ClipboardClickAction = .selectOnly
    var clickToPaste: Bool {
        get { clickAction == .paste }
        set { clickAction = newValue ? .paste : .selectOnly }
    }
    @Published var showsRowButtons = true
    @Published var pinnedFirst = true {
        didSet { if pinnedFirst != oldValue && !suppressRefresh { resetResults() } }
    }
    @Published private(set) var promotedPinnedCount = 0
    @Published private(set) var contentSearchTerms: [String] = []
    @Published var canRememberMovedPosition = false
    @Published var keepPlaceOnPaste = false
    var keepDuplicates = false
    @Published var batchSeparator: ClipboardBatchSeparator = .newline
    @Published var defaultOpenFilter = "all"
    @Published private(set) var syncRunning = false
    @Published private(set) var syncPaused = false
    @Published private(set) var onlinePeers: [ConnectedSyncPeer] = []
    @Published private(set) var results: [ClipboardItem] = [] {
        didSet { resultVersion &+= 1 }
    }
    private(set) var resultVersion: UInt64 = 0
    private var searchTask: Task<Void, Never>?
    private var sourceRevision: UInt64?
    private var pendingPaste: (revision: UInt64, changeCount: Int, frontPID: pid_t?, candidates: [UUID])?
    private var pendingSelectionDelta = 0
    private var anchorAfterTyping = false
    private(set) var scrollAnchor: UUID?
    func scrollingCandidates() -> [UUID] { rowState.viewport?.scrollingCandidates() ?? [] }
    func cancelPendingPaste() { pendingPaste = nil }
    @Published private(set) var searchPending = false
    @Published private(set) var isPreviewOpen = false
    @Published private(set) var opensAbove = false
    /// 点了一次“全部清除”，等着再点一次确认（过几秒自动取消）
    @Published private(set) var confirmingClear = false
    @Published var selection = 0 {
        didSet {
            if selection != oldValue {
                previewSelection = nil
                if isEditingText { cancelEditText() }
                onSelectionChanged(selectedItem)
            }
        }
    }
    /// 鼠标停在哪一条上
    var hoveredID: UUID? {
        get { rowState.hoveredID }
        set {
            guard newValue != rowState.hoveredID else { return }
            rowState.hoveredID = newValue
            onHoverChange(newValue)
        }
    }
    @Published var showsQuickPasteNumbers = false
    /// 仅在“有无选中文字”状态切换时通知视图，避免拖动选区过程中逐字符触发整面板 SwiftUI 重绘。
    @Published private(set) var hasPreviewSelection = false
    private(set) var previewSelection: String? {
        didSet {
            let has = previewSelection != nil
            if hasPreviewSelection != has { hasPreviewSelection = has }
        }
    }
    @Published private(set) var batchIDs: [UUID] = []
    private var batchAnchorIndex: Int?
    @Published private var noteItem: ClipboardItem?
    @Published var noteDraft = ""
    @Published var noteColorDraft: ClipboardNoteColor?
    @Published private(set) var editingTextItemID: UUID?
    @Published var textDraft = ""
    @Published private(set) var groupEditorMode: GroupEditorMode?
    @Published var groupDraft = ""
    /// 每次打开面板或关闭预览/备注时加一，搜索框据此重新获得焦点。
    @Published private(set) var focusToken = 0
    /// 仅在打开面板时加一，列表据此重置滚动到边缘（关闭预览/备注不重置滚动位置）。
    @Published private(set) var showToken = 0

    /// 可见行由当前列表持有，避免在 SwiftUI 布局后再异步复制一份过期的快照。
    @MainActor
    final class RowState: ObservableObject {
        weak var viewport: (any ClipboardHistoryViewport)?
        var visibleIDs: Set<UUID> { viewport?.visibleIDs ?? [] }
        @Published fileprivate(set) var hoveredID: UUID?
    }

    let rowState = RowState()
    let store: ClipboardStore
    private let pasteboard: NSPasteboard
    var onPaste: (ClipboardItem) -> Void = { _ in }
    var onPasteBatch: ([ClipboardItem]) -> Void = { _ in }
    var onPasteFilesBatch: ([ClipboardItem]) -> Void = { _ in }
    var onCopy: (ClipboardItem) -> Void = { _ in }
    var onCopyAndClose: (ClipboardItem) -> Void = { _ in }
    var onCopyRawText: (String) -> Void = { _ in }
    var onSaveToDownloads: (ClipboardItem) -> Void = { _ in }
    var onSaveFiles: ([ClipboardItem], Bool) -> Void = { _, _ in }
    var onOpenExternal: (ClipboardItem) -> Void = { _ in }
    var onEditImage: (ClipboardItem) -> Void = { _ in }
    var onOpenLightbox: (ClipboardItem) -> Void = { _ in }
    var onSelectionChanged: (ClipboardItem?) -> Void = { _ in }
    var onSendToDevice: (ClipboardItem, String?) -> Void = { _, _ in }
    var onPreviewChange: (Bool) -> Void = { _ in }
    var onHoverChange: (UUID?) -> Void = { _ in }
    var recordHoverMotion: (CGPoint) -> Void = { _ in }
    var shouldHoldHover: (CGPoint) -> Bool = { _ in false }
    var onWindowPinChanged: (Bool) -> Void = { _ in }
    var onPinnedFirstChanged: (Bool) -> Void = { _ in }
    var onRememberMovedPosition: () -> Void = {}
    var onBatchSeparatorChanged: (ClipboardBatchSeparator) -> Void = { _ in }
    var onDefaultOpenFilterChanged: (String) -> Void = { _ in }
    var onClose: () -> Void = {}
    var onCopiedToPasteboard: () -> Void = {}
    @Published private(set) var copyFeedback: String?
    private var textCopy: Task<Void, Never>?
    private var feedbackTimeout: Task<Void, Never>?
    private var pendingClickTask: Task<Void, Never>?
    var onFloat: (ClipboardItem) -> Void = { _ in }
    var onFloatText: (ClipboardItem) -> Void = { _ in }

    let thumbnails = ClipboardImageCache(size: .row)
    let previews = ClipboardImageCache(size: .preview)
    private var subscriptions: Set<AnyCancellable> = []
    private var syncSubscriptions: Set<AnyCancellable> = []
    private var clearTimeout: DispatchWorkItem?
    private var isActive = true
    private var needsRefresh = false
    private var suppressRefresh = false
    private var lastViewedTabKey = "all"

    init(store: ClipboardStore, pasteboard: NSPasteboard = .general, sync: ClipboardSyncService? = nil) {
        self.store = store
        self.pasteboard = pasteboard
        groups = store.groups
        canUndo = store.canUndo
        store.$items
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if self.isActive {
                    self.refresh(keepingSelection: true)
                } else {
                    self.needsRefresh = true
                }
            }
            .store(in: &subscriptions)
        store.$groups
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                guard let self else { return }
                guard self.groups != value else { return }
                self.groups = value
                if self.isActive && !self.query.isEmpty { self.refresh(keepingSelection: true) }
                if let active = self.activeGroupID, !value.contains(where: { $0.id == active }) {
                    self.activeGroupID = nil
                }
            }
            .store(in: &subscriptions)
        store.$canUndo
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in self?.canUndo = value }
            .store(in: &subscriptions)
        if let sync {
            syncRunning = sync.isRunning
            syncPaused = sync.isPaused
            onlinePeers = sync.connectedPeers
            sync.$isRunning
                .receive(on: DispatchQueue.main)
                .sink { [weak self] value in self?.syncRunning = value }
                .store(in: &syncSubscriptions)
            sync.$isPaused
                .receive(on: DispatchQueue.main)
                .sink { [weak self] value in self?.syncPaused = value }
                .store(in: &syncSubscriptions)
            sync.$connectedPeers
                .receive(on: DispatchQueue.main)
                .sink { [weak self] peers in self?.onlinePeers = peers }
                .store(in: &syncSubscriptions)
        }
    }

    func setActive(_ active: Bool) {
        isActive = active
        if !active {
            searchTask?.cancel()
            searchTask = nil
            cancelPendingPaste()
            if searchPending { needsRefresh = true; searchPending = false }
        }
        if active && needsRefresh {
            needsRefresh = false
            refresh(keepingSelection: true)
        }
    }

    var currentTabKey: String {
        if let activeGroupID { return "group:\(activeGroupID.uuidString)" }
        return filter.rawValue
    }

    func prepareForShow(
        opensAbove: Bool = false,
        restorePreview: Bool = false,
        wasPreviewOpen: Bool = false,
        openPinned: Bool = false,
        initialTabKey: String? = nil
    ) {
        cancelTextCopy()
        cancelPendingPaste()
        pendingSelectionDelta = 0
        anchorAfterTyping = false
        cancelPendingClick()
        canRememberMovedPosition = false
        editingTextItemID = nil
        textDraft = ""
        noteItem = nil
        noteDraft = ""
        noteColorDraft = nil
        groupEditorMode = nil
        groupDraft = ""
        clearBatch()
        self.opensAbove = opensAbove
        isWindowPinned = openPinned
        suppressRefresh = true
        sourceApp = nil
        query = ""
        applyOpenTabKey(initialTabKey)
        suppressRefresh = false
        needsRefresh = false
        selection = 0
        hoveredID = nil
        cancelClear()
        refresh()
        setPreviewOpen(restorePreview && wasPreviewOpen && selectedItem != nil)
        thumbnails.prepareForOpening(selectedItem.flatMap { store.imageURL(for: $0) })
        showToken += 1
        focusToken += 1
    }

    private func applyOpenTabKey(_ rawKey: String?) {
        let key = rawKey == "last" ? lastViewedTabKey : (rawKey ?? "all")
        if key.hasPrefix("group:"), let id = UUID(uuidString: String(key.dropFirst(6))),
           store.groups.contains(where: { $0.id == id }) {
            activeGroupID = id
            filter = .all
        } else if let f = ClipboardFilter(rawValue: key) {
            activeGroupID = nil
            filter = f
        } else {
            activeGroupID = nil
            filter = .all
        }
    }

    func rememberCurrentTab() {
        lastViewedTabKey = currentTabKey
    }

    private func resetResults(typing: Bool = false) {
        anchorAfterTyping = typing && !query.isEmpty
        cancelClear()
        cancelPendingClick()
        cancelPendingPaste()
        pendingSelectionDelta = 0
        selection = 0
        hoveredID = nil
        batchAnchorIndex = nil
        refresh()
    }

    /// 只在完整历史中提供“全部清除”，避免被误解为只清除筛选结果。
    var canClear: Bool {
        activeGroupID == nil && filter == .all && sourceApp == nil && query.isEmpty
            && store.items.contains { !$0.isProtected }
    }

    /// 全部清除：点两下才清，免得误点。固定和分组里的条目保留，支持 ⌘Z 撤销。
    func clearTapped() {
        guard canClear else { return }
        guard confirmingClear else {
            confirmingClear = true
            let timeout = DispatchWorkItem { [weak self] in self?.confirmingClear = false }
            clearTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: timeout)
            return
        }
        cancelClear()
        store.clearUnpinned()
        selection = 0
        showFeedback(L("已清除历史，按 ⌘Z 可撤销"))
    }

    private func cancelClear() {
        clearTimeout?.cancel()
        clearTimeout = nil
        if confirmingClear { confirmingClear = false }
    }

    func refresh(keepingSelection: Bool = false) {
        searchTask?.cancel()
        searchTask = nil
        let previous = results.indices.contains(selection) ? results[selection] : nil
        let request = store.searchWork(query, filter: filter, groupID: activeGroupID,
                                       sourceApp: sourceApp, pinnedFirst: pinnedFirst)
        if !query.isEmpty && request.base.count >= 128 {
            // 保留旧行避免闪白，但在新查询完成前冻结操作。数据变动时立即撤走可能已遮住的旧内容。
            if sourceRevision != store.revision { results = [] }
            if !searchPending { searchPending = true }
            searchTask = Task.detached(priority: .userInitiated) { [weak self] in
                var work = request
                let result = work.run()
                guard !Task.isCancelled else { return }
                await self?.finishSearch(work, result, previous: previous, keepingSelection: keepingSelection)
            }
        } else {
            var work = request
            let result = work.run()
            finishSearch(work, result, previous: previous, keepingSelection: keepingSelection)
        }
    }

    private func finishSearch(_ work: ClipboardStore.SearchWork, _ search: ClipboardStore.SearchResult,
                              previous: ClipboardItem?, keepingSelection: Bool) {
        guard !Task.isCancelled else { return }
        guard store.accept(work) else {
            refresh(keepingSelection: keepingSelection)
            return
        }
        searchTask = nil
        if searchPending { searchPending = false }
        results = search.items
        if promotedPinnedCount != search.promotedPinnedCount {
            promotedPinnedCount = search.promotedPinnedCount
        }
        if contentSearchTerms != search.contentTerms {
            contentSearchTerms = search.contentTerms
        }
        if sourceRevision != store.revision {
            sourceRevision = store.revision
            let sources = Set(store.items.compactMap(\.sourceApp)).map { ($0, AppInfo.name($0)) }.sorted {
                let order = $0.1.localizedStandardCompare($1.1)
                return order == .orderedSame ? $0.0 < $1.0 : order == .orderedAscending
            }.map(\.0)
            if sourceApps != sources { sourceApps = sources }
        }
        if !batchIDs.isEmpty {
            let available = Set(store.items.map(\.id))
            let remaining = batchIDs.filter(available.contains)
            if batchIDs != remaining { batchIDs = remaining }
        }
        // 滚动中换词时先在原视口找仍命中的记录，选中它再一起发布，避免回车粘贴屏外首项。
        // 已按回车则按提交时的视口选择，不让异步完成时机或后续滚动改变目标。
        scrollAnchor = nil
        if anchorAfterTyping && pendingSelectionDelta == 0 && !isPreviewOpen {
            for id in pendingPaste?.candidates ?? scrollingCandidates() {
                if let index = results.firstIndex(where: { $0.id == id }) {
                    scrollAnchor = id
                    selection = index
                    break
                }
            }
        }
        anchorAfterTyping = false
        if scrollAnchor == nil, keepingSelection, let previous,
           let index = results.firstIndex(where: { $0.id == previous.id || $0.tiffFingerprint == previous.fingerprint }) {
            selection = index
        }
        if selection >= results.count { selection = max(results.count - 1, 0) }
        if selectedItem?.id != previous?.id {
            previewSelection = nil
            if isEditingText { cancelEditText() }
            onSelectionChanged(selectedItem)
        }
        if let hoveredID, !results.contains(where: { $0.id == hoveredID }) { self.hoveredID = nil }
        if results.isEmpty { setPreviewOpen(false) }
        if pendingSelectionDelta != 0 {
            if !results.isEmpty { selection = min(max(0, selection + pendingSelectionDelta), results.count - 1) }
            pendingSelectionDelta = 0
        }
        if let request = pendingPaste {
            cancelPendingPaste()
            guard isActive, !isModalInputActive, request.revision == store.revision,
                  request.changeCount == pasteboard.changeCount,
                  request.frontPID == NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
            pasteSelected()
        }
    }

    var selectedItem: ClipboardItem? {
        !searchPending && results.indices.contains(selection) ? results[selection] : nil
    }

    func move(_ delta: Int) {
        if searchPending {
            // 刷新索引时要先恢复选中条目，再按相对位移移动；新查询则从首条开始。
            if pendingPaste == nil { pendingSelectionDelta = max(-selection, pendingSelectionDelta + (opensAbove ? -delta : delta)) }
            return
        }
        guard !results.isEmpty else { return }
        hoveredID = nil
        batchAnchorIndex = nil
        selection = min(max(selection + (opensAbove ? -delta : delta), 0), results.count - 1)
    }

    func extendSelection(_ delta: Int) {
        guard !searchPending, !results.isEmpty else { return }
        let anchor = batchAnchorIndex ?? selection
        batchAnchorIndex = anchor
        let next = min(max(selection + (opensAbove ? -delta : delta), 0), results.count - 1)
        selection = next
        let lo = min(anchor, next)
        let hi = max(anchor, next)
        let range = anchor <= next ? Array(lo...hi) : Array((lo...hi).reversed())
        var picked: [UUID] = []
        for idx in range {
            let item = results[idx]
            if item.kind == .text || (item.kind == .files && !item.isPendingRemoteFiles) {
                picked.append(item.id)
            }
        }
        batchIDs = picked
    }

    func select(_ item: ClipboardItem) {
        if let index = results.firstIndex(where: { $0.id == item.id }) {
            selection = index
            batchAnchorIndex = index
        }
    }

    func toggleWindowPin() {
        isWindowPinned.toggle()
        onWindowPinChanged(isWindowPinned)
        showFeedback(isWindowPinned ? L("已钉住窗口，粘贴后不会收起") : L("已取消钉住窗口"))
    }

    func togglePinnedFirst() {
        pinnedFirst.toggle()
        onPinnedFirstChanged(pinnedFirst)
        showFeedback(pinnedFirst ? L("固定条目已置顶") : L("已按复制时间排序"))
    }

    func cancelPendingClick() {
        pendingClickTask?.cancel()
        pendingClickTask = nil
    }

    func handleRowSingleClick(_ item: ClipboardItem) {
        cancelPendingClick()
        switch clickAction {
        case .selectOnly:
            select(item)
        case .preview:
            let wasOpenHere = isPreviewOpen && selectedItem?.id == item.id
            select(item)
            let delayMs = Int(max(180, min(NSEvent.doubleClickInterval * 1000, 340)))
            pendingClickTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard let self, !Task.isCancelled else { return }
                self.pendingClickTask = nil
                guard self.selectedItem?.id == item.id else { return }
                self.setPreviewOpen(!wasOpenHere)
            }
        case .copy:
            select(item)
            onCopyAndClose(item)
        case .paste:
            select(item)
            pasteEffective(item)
        }
    }

    func handleRowDoubleClick(_ item: ClipboardItem) {
        cancelPendingClick()
        guard clickAction != .paste else { return }
        select(item)
        pasteEffective(item)
    }

    func setPreviewOpen(_ open: Bool) {
        guard open != isPreviewOpen, !open || selectedItem != nil else { return }
        previewSelection = nil
        hoveredID = nil
        if !open && isEditingText {
            editingTextItemID = nil
            textDraft = ""
        }
        isPreviewOpen = open
        onPreviewChange(open)
    }

    private var quickPasteRows: [ClipboardItem] {
        let visible = rowState.visibleIDs
        return Array(results.lazy.filter { visible.contains($0.id) }.prefix(9))
    }

    func quickPasteNumber(for id: UUID) -> Int? {
        guard showsQuickPasteNumbers, !isModalInputActive, rowState.visibleIDs.contains(id) else { return nil }
        return quickPasteRows.firstIndex { $0.id == id }.map { $0 + 1 }
    }

    func pasteVisibleRow(_ number: Int) {
        guard !searchPending else { return }
        let rows = quickPasteRows
        guard number > 0, number <= rows.count else { return }
        pasteEffective(rows[number - 1])
    }

    func selectPreviewText(_ text: String?, for id: UUID) {
        guard isPreviewOpen, selectedItem?.id == id, previewSelection != text else { return }
        previewSelection = text
    }

    func pasteEffective(_ item: ClipboardItem) {
        if pastePlainByDefault && item.kind == .text {
            pasteAsPlainText(item)
        } else {
            onPaste(item)
        }
    }

    /// Shift+Enter：与默认粘贴相反（默认保留格式时粘贴纯文本，默认纯文本时保留格式）。
    func pasteAlternate(_ item: ClipboardItem) {
        guard item.kind == .text else { onPaste(item); return }
        if pastePlainByDefault {
            onPaste(item)
        } else {
            pasteAsPlainText(item)
        }
    }

    func pastePreview(_ item: ClipboardItem) {
        guard let text = previewSelection, selectedItem?.id == item.id else {
            pasteEffective(item)
            return
        }
        pasteTextSnippet(text, from: item)
    }

    func pasteTextSnippet(_ text: String, from item: ClipboardItem? = nil) {
        guard !text.isEmpty else { return }
        var excerpt = item ?? ClipboardItem(
            id: UUID(), kind: .text, text: text, extraFiles: [:],
            imageFile: nil, imageWidth: nil, imageHeight: nil, fileURLs: nil,
            fingerprint: "", created: Date(), lastUsed: Date(), pinned: false
        )
        excerpt.kind = .text
        excerpt.text = text
        excerpt.extraFiles = [:]
        onPaste(excerpt)
    }

    func cancel() {
        cancelPendingPaste()
        cancelPendingClick()
        if isEditingText {
            cancelEditText()
        } else if isEditingNote {
            cancelNote()
        } else if isEditingGroup {
            cancelGroupEditor()
        } else if isPreviewOpen {
            setPreviewOpen(false)
            focusToken += 1
        } else if !batchIDs.isEmpty {
            clearBatch()
        } else {
            onClose()
        }
    }

    var activeItemsForAction: [ClipboardItem] {
        if !batchIDs.isEmpty {
            let map = Dictionary(uniqueKeysWithValues: store.items.map { ($0.id, $0) })
            let picked = batchIDs.compactMap { map[$0] }
            if !picked.isEmpty { return picked }
        }
        return selectedItem.map { [$0] } ?? []
    }

    func pasteSelected() {
        if searchPending {
            guard pendingPaste == nil else { return }
            pendingPaste = (store.revision, pasteboard.changeCount, NSWorkspace.shared.frontmostApplication?.processIdentifier,
                            anchorAfterTyping ? scrollingCandidates() : [])
            return
        }
        if batchIDs.isEmpty {
            if let item = selectedItem { pasteEffective(item) }
        } else {
            let map = Dictionary(uniqueKeysWithValues: store.items.map { ($0.id, $0) })
            let selected = batchIDs.compactMap { map[$0] }
            guard selected.count == batchIDs.count else {
                refresh(keepingSelection: true)
                return
            }
            if selected.count == 1, let item = selected.first {
                if item.kind == .text { pasteAsPlainText(item) } else { onPaste(item) }
            } else if selected.allSatisfy({ $0.kind == .files && !$0.isPendingRemoteFiles }) {
                onPasteFilesBatch(selected)
            } else {
                let pasteable = selected.filter { $0.kind == .text || ($0.kind == .files && !$0.isPendingRemoteFiles) }
                guard !pasteable.isEmpty else {
                    showFeedback(L("合并粘贴仅支持文字和文件"))
                    return
                }
                onPasteBatch(pasteable)
            }
        }
    }

    func toggleBatch(_ item: ClipboardItem) {
        guard item.kind == .text || item.kind == .image || (item.kind == .files && !item.isPendingRemoteFiles) else { return }
        if let index = batchIDs.firstIndex(of: item.id) {
            batchIDs.remove(at: index)
        } else {
            batchIDs.append(item.id)
        }
        if let rowIdx = results.firstIndex(where: { $0.id == item.id }) {
            batchAnchorIndex = rowIdx
        }
    }

    func selectBatchRange(to item: ClipboardItem) {
        guard let targetIdx = results.firstIndex(where: { $0.id == item.id }) else { return }
        let anchor = batchAnchorIndex ?? selection
        batchAnchorIndex = anchor
        selection = targetIdx
        let lo = min(anchor, targetIdx)
        let hi = max(anchor, targetIdx)
        let order = anchor <= targetIdx ? Array(lo...hi) : Array((lo...hi).reversed())
        var picked: [UUID] = []
        for idx in order {
            let entry = results[idx]
            if entry.kind == .text || entry.kind == .image || (entry.kind == .files && !entry.isPendingRemoteFiles) {
                picked.append(entry.id)
            }
        }
        batchIDs = picked
    }

    /// 两段式 ⌘A（#682）：首次全选未固定且未分组条目；再次按 ⌘A 扩展到全部可见条目（含固定与分组）。
    func selectAllVisible() {
        let allEligible = results.filter { item in
            item.kind == .text || item.kind == .image || (item.kind == .files && !item.isPendingRemoteFiles)
        }
        guard !allEligible.isEmpty else { return }
        if activeGroupID != nil || filter == .pinned {
            batchIDs = allEligible.map(\.id)
            return
        }
        let unprotected = allEligible.filter { !$0.isProtected }
        let protectedCount = allEligible.count - unprotected.count
        let unprotectedIDs = unprotected.map(\.id)
        if !unprotectedIDs.isEmpty && Set(batchIDs) != Set(unprotectedIDs) {
            batchIDs = unprotectedIDs
            if protectedCount > 0 {
                showFeedback(L("已选 %ld 条，再按 ⌘A 包含固定和分组的 %ld 条", unprotectedIDs.count, protectedCount))
            }
        } else {
            batchIDs = allEligible.map(\.id)
            if protectedCount > 0 {
                showFeedback(L("已全选全部 %ld 条（含固定和分组）", allEligible.count))
            }
        }
    }

    func clearBatch() {
        batchAnchorIndex = nil
        if !batchIDs.isEmpty { batchIDs = [] }
    }

    func cycleBatchSeparator() {
        let next = batchSeparator.next
        batchSeparator = next
        onBatchSeparatorChanged(next)
    }

    // MARK: - 备注与文字编辑

    var isEditingNote: Bool { noteItem != nil }
    var isEditingText: Bool { editingTextItemID != nil }
    var isEditingGroup: Bool { groupEditorMode != nil }
    var isModalInputActive: Bool { isEditingNote || isEditingGroup || isEditingText }

    func beginNote(_ item: ClipboardItem) {
        guard !isEditingNote else { return }
        cancelEditText()
        cancelGroupEditor()
        setPreviewOpen(false)
        select(item)
        hoveredID = nil
        noteDraft = item.note ?? ""
        noteColorDraft = item.noteColor
        noteItem = item
        focusToken += 1
    }

    func saveNote() {
        guard let item = noteItem else { return }
        if let current = store.items.first(where: { $0.id == item.id || $0.tiffFingerprint == item.fingerprint }) {
            store.setNote(noteDraft, color: noteColorDraft, for: current.id)
        }
        cancelNote()
    }

    func cancelNote() {
        guard noteItem != nil else { return }
        noteItem = nil
        noteDraft = ""
        noteColorDraft = nil
        focusToken += 1
    }

    func beginEditText(_ item: ClipboardItem) {
        guard item.kind == .text, !item.isMasked, let text = item.text else { return }
        cancelNote()
        cancelGroupEditor()
        select(item)
        textDraft = text
        editingTextItemID = item.id
        setPreviewOpen(true)
    }

    func saveEditedText(allowDuplicate: Bool? = nil) {
        guard let id = editingTextItemID else { return }
        let outcome = store.updateText(textDraft, for: id, allowDuplicate: allowDuplicate ?? keepDuplicates)
        switch outcome {
        case .updated:
            editingTextItemID = nil
            textDraft = ""
            focusToken += 1
            showFeedback(L("已保存修改"))
        case .unchanged:
            cancelEditText()
        case .empty:
            showFeedback(L("内容不能为空"))
        case .duplicate:
            showFeedback(L("历史里已有完全相同的文字"))
        case .unsupported:
            showFeedback(L("无法修改此条目"))
        }
    }

    func cancelEditText() {
        guard editingTextItemID != nil else { return }
        editingTextItemID = nil
        textDraft = ""
        focusToken += 1
    }

    // MARK: - 分组与排序

    func selectGroup(_ id: UUID?) {
        suppressRefresh = true
        activeGroupID = id
        if filter == .pinned { filter = .all }
        suppressRefresh = false
        resetResults()
    }

    func beginCreateGroup(for ids: [UUID]) {
        cancelNote()
        cancelEditText()
        groupDraft = ""
        groupEditorMode = .create(assignItemIDs: ids)
        focusToken += 1
    }

    func beginRenameGroup(_ group: ClipboardGroup) {
        cancelNote()
        cancelEditText()
        groupDraft = group.name
        groupEditorMode = .rename(group.id)
        focusToken += 1
    }

    func beginFindGroup() {
        guard !groups.isEmpty else {
            beginCreateGroup(for: [])
            return
        }
        cancelNote()
        cancelEditText()
        groupDraft = ""
        groupEditorMode = .find
        focusToken += 1
    }

    func commitGroupEditor() {
        guard let mode = groupEditorMode else { return }
        let trimmed = groupDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case .create(let itemIDs):
            guard !trimmed.isEmpty, let created = store.addGroup(trimmed) else {
                cancelGroupEditor()
                return
            }
            if !itemIDs.isEmpty {
                store.setGroup(created.id, for: itemIDs)
                showFeedback(L("已移到分组“%@”", created.name))
            } else {
                selectGroup(created.id)
                showFeedback(L("已创建分组“%@”", created.name))
            }
        case .rename(let id):
            if !trimmed.isEmpty {
                store.renameGroup(id, to: trimmed)
            }
        case .find:
            if trimmed.isEmpty {
                selectGroup(nil)
            } else {
                let term = PinyinIndex.Query(trimmed)
                if let hit = groups.first(where: {
                    term.matchesOriginal($0.name)
                        || (term.asciiBytes != nil && PinyinIndex.matchesEncoded(term, encoded: PinyinIndex.encodeSyllables($0.name)))
                }) {
                    selectGroup(hit.id)
                } else {
                    showFeedback(L("没有找到分组“%@”", trimmed))
                }
            }
        }
        cancelGroupEditor()
    }

    func cancelGroupEditor() {
        guard groupEditorMode != nil else { return }
        groupEditorMode = nil
        groupDraft = ""
        focusToken += 1
    }

    func canReorderCurrentList() -> Bool {
        query.isEmpty && sourceApp == nil && (activeGroupID != nil ? filter == .all : filter == .pinned)
    }

    func moveItemInCurrentList(_ item: ClipboardItem, delta: Int) {
        guard canReorderCurrentList() else { return }
        let moved = store.moveItem(item.id, delta: delta, groupID: activeGroupID)
        if moved {
            refresh(keepingSelection: true)
        }
    }

    func setCurrentTabAsDefault(_ key: String) {
        let next = defaultOpenFilter == key ? "all" : key
        defaultOpenFilter = next
        onDefaultOpenFilterChanged(next)
        showFeedback(next == "all" ? L("已恢复默认打开“全部”") : L("已设为打开时默认显示"))
    }

    func pasteAsPlainText(_ item: ClipboardItem) {
        guard item.kind == .text, item.text != nil else { return }
        var plainItem = item
        plainItem.extraFiles = [:]
        onPaste(plainItem)
    }

    func togglePinSelected() {
        if let item = selectedItem { store.togglePin(item.id) }
    }

    func deleteSelectedOrBatch() {
        guard !searchPending else { return }
        if !batchIDs.isEmpty {
            let count = batchIDs.count
            store.deleteItems(batchIDs)
            clearBatch()
            showFeedback(L("已删除 %ld 条，按 ⌘Z 可撤销", count))
        } else if let item = selectedItem {
            store.delete(item.id)
            showFeedback(L("已删除，按 ⌘Z 可撤销"))
        }
    }

    func undoDelete() {
        let restored = store.undo()
        if restored > 0 {
            refresh(keepingSelection: true)
            showFeedback(L("已撤销删除"))
        }
    }

    func handleDeleteShortcut(_ key: CGKeyCode, modifiers: NSEvent.ModifierFlags, isRepeat: Bool) -> Bool {
        // ⌥⌦（含 Windows 布局转来的 Ctrl+Delete）交给编辑器向右删词。
        guard modifiers == .command, key == KeyCode.forwardDelete || key == KeyCode.backspace else { return false }
        if !isRepeat { deleteSelectedOrBatch() }
        return true
    }

    func cancelTextCopy() {
        textCopy?.cancel()
        textCopy = nil
        feedbackTimeout?.cancel()
        feedbackTimeout = nil
        copyFeedback = nil
    }

    func showFeedback(_ message: String, autoDismiss: Bool = true) {
        cancelTextCopy()
        copyFeedback = message
        guard autoDismiss else { return }
        feedbackTimeout = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2200))
            guard let self, !Task.isCancelled, self.copyFeedback == message else { return }
            self.copyFeedback = nil
        }
    }

    func clearFeedback() {
        feedbackTimeout?.cancel()
        feedbackTimeout = nil
        copyFeedback = nil
    }

    func clearFeedbackIf(_ message: String) {
        if copyFeedback == message {
            clearFeedback()
        }
    }

    func copyImageText(_ item: ClipboardItem, to board: NSPasteboard? = nil) {
        let board = board ?? pasteboard
        cancelTextCopy()
        let count = board.changeCount
        copyFeedback = L("正在识别文字…")
        textCopy = Task {
            let value = await store.recognizedText(for: item.id, fingerprint: item.fingerprint)
            guard !Task.isCancelled else { return }
            guard store.items.contains(where: { $0.id == item.id || $0.tiffFingerprint == item.fingerprint }),
                  let value, !value.isEmpty else {
                showFeedback(L("图片里没有可复制的文字"))
                return
            }
            guard board.changeCount == count else { showFeedback(L("剪贴板已更改，请重新取字")); return }
            let textItem = NSPasteboardItem()
            guard textItem.setString(value, forType: .string) else { showFeedback(L("未能写入剪贴板")); return }
            board.clearContents()
            if board.writeObjects([textItem]) {
                if board === pasteboard { onCopiedToPasteboard() }
                showFeedback(L("已复制识别的文字"))
            } else {
                showFeedback(L("未能写入剪贴板"))
            }
        }
    }
}

// MARK: - 界面

struct ClipboardPanelView: View {
    @ObservedObject var model: ClipboardPanelModel
    static let searchBarHeight: CGFloat = 50

    var body: some View {
        GeometryReader { geometry in
            let showBoth = model.isPreviewOpen && geometry.size.width >= ClipboardPanel.expandedWidth - 1
            HStack(spacing: 0) {
                if !model.isPreviewOpen || showBoth {
                    history.frame(width: showBoth ? max(ClipboardPanel.size.width, geometry.size.width - ClipboardPanel.previewWidth) : nil)
                }
                if model.isPreviewOpen, let item = model.selectedItem {
                    if showBoth { Divider().padding(.vertical, 12) }
                    ClipboardPreview(model: model, item: item, showsFeedback: !showBoth)
                        .frame(width: showBoth ? ClipboardPanel.previewWidth : nil)
                        .id(item.id)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(idealWidth: ClipboardPanel.size.width, idealHeight: ClipboardPanel.size.height)
        .background(VisualEffectBackground())
    }

    private var history: some View {
        VStack(spacing: 0) {
            if model.opensAbove {
                footer
            } else {
                searchBar
                filters.disabled(model.isEditingNote || model.isEditingGroup)
            }
            Divider().opacity(0.6)
            if model.results.isEmpty {
                emptyState
            } else {
                ClipboardHistoryList(model: model, isDisabled: model.isEditingNote || model.isEditingGroup)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider().opacity(0.6)
            if model.opensAbove {
                filters.disabled(model.isEditingNote || model.isEditingGroup)
                searchBar
            } else {
                footer
            }
        }
    }

    private var searchBar: some View {
        GeometryReader { geometry in
            Group {
                if model.isEditingNote {
                    noteEditor
                } else if model.isEditingGroup {
                    groupEditor
                } else {
                    searchControls(width: geometry.size.width)
                }
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.horizontal, 16)
        .frame(height: Self.searchBarHeight)
    }

    private func searchControls(width: CGFloat) -> some View {
        let compactConfirm = model.confirmingClear && width < 380
        let showsCount = width >= 355 && !model.confirmingClear
        let compactSpacing: CGFloat = width < 355 ? 5 : 8
        return HStack(spacing: compactSpacing) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.secondary)
            SearchField(
                text: $model.query,
                placeholder: L("搜索剪贴板"),
                focusToken: model.focusToken,
                onMove: { model.move($0) },
                onSubmit: { model.pasteSelected() },
                onCancel: { model.cancel() }
            )
            .frame(minWidth: 96)
            .padding(.trailing, 2)
            .help(L("搜索剪贴板，支持拼音、首字母和 @应用名"))
            if !compactConfirm {
                if !model.sourceApps.isEmpty || model.sourceApp != nil { sourceMenu }
                if model.activeGroupID == nil && model.filter != .pinned { sortOrderButton }
                pinWindowButton
            }
            // 等着确认清除时，按钮变宽，条数先不显示
            if showsCount && !model.results.isEmpty {
                Text(L("%ld 条", model.results.count))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                    .fixedSize()
            }
            if model.canClear {
                clearButton
            }
        }
    }

    private var sortOrderButton: some View {
        Button { model.togglePinnedFirst() } label: {
            Image(systemName: model.pinnedFirst ? "arrow.up.to.line" : "clock")
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24, height: 24)
                .foregroundStyle(model.pinnedFirst ? Color.secondary : Color.accentColor)
        }
        .buttonStyle(.chip())
        .help(model.pinnedFirst ? L("固定条目置顶（点击切换为按时间排序）") : L("按时间排序（点击切换为固定条目置顶）"))
        .accessibilityLabel(model.pinnedFirst ? L("固定条目置顶") : L("按时间排序"))
    }

    private var pinWindowButton: some View {
        Button { model.toggleWindowPin() } label: {
            Image(systemName: model.isWindowPinned ? "pin.fill" : "pin")
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24, height: 24)
                .foregroundStyle(model.isWindowPinned ? Color.accentColor : .secondary)
        }
        .buttonStyle(.chip())
        .help(model.isWindowPinned ? L("取消钉住窗口（⌘T）") : L("钉住窗口以便连续粘贴（⌘T）"))
        .accessibilityLabel(model.isWindowPinned ? L("取消钉住窗口") : L("钉住窗口"))
    }

    private var noteEditor: some View {
        HStack(spacing: 8) {
            Image(systemName: "note.text")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(model.noteColorDraft?.color ?? .secondary)
            SearchField(
                text: $model.noteDraft,
                placeholder: L("输入备注"),
                focusToken: model.focusToken,
                onMove: { _ in },
                onSubmit: { model.saveNote() },
                onCancel: { model.cancelNote() }
            )
            .accessibilityLabel(L("输入备注"))
            HStack(spacing: 4) {
                ForEach(ClipboardNoteColor.allCases) { noteColor in
                    let selected = model.noteColorDraft == noteColor
                    Button {
                        model.noteColorDraft = selected ? nil : noteColor
                    } label: {
                        Circle()
                            .fill(noteColor.color)
                            .frame(width: 11, height: 11)
                            .overlay {
                                if selected {
                                    Circle().strokeBorder(Color.primary, lineWidth: 1.5).padding(-2)
                                }
                            }
                            .frame(width: 15, height: 15)
                    }
                    .buttonStyle(.plain)
                    .help(noteColor.title)
                }
            }
            RowButton(symbol: "checkmark", help: L("保存备注")) { model.saveNote() }
            RowButton(symbol: "xmark", help: L("取消")) { model.cancelNote() }
        }
    }

    private var groupEditor: some View {
        let placeholder: String = {
            switch model.groupEditorMode {
            case .create: return L("输入新分组名称")
            case .rename: return L("输入新的分组名称")
            case .find: return L("输入分组名称（回车进入）")
            case nil: return ""
            }
        }()
        return HStack(spacing: 8) {
            Image(systemName: model.groupEditorMode == .find ? "folder.badge.magnifyingglass" : "folder.badge.plus")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
            SearchField(
                text: $model.groupDraft,
                placeholder: placeholder,
                focusToken: model.focusToken,
                onMove: { _ in },
                onSubmit: { model.commitGroupEditor() },
                onCancel: { model.cancelGroupEditor() }
            )
            RowButton(symbol: "checkmark", help: L("确定")) { model.commitGroupEditor() }
            RowButton(symbol: "xmark", help: L("取消")) { model.cancelGroupEditor() }
        }
    }

    private var sourceMenu: some View {
        let title = L("按来源应用筛选")
        let active = model.sourceApp != nil
        return HoverReader { hovering in
            Menu {
                Picker(title, selection: $model.sourceApp) {
                    Text(L("所有来源")).tag(nil as String?)
                    ForEach(model.sourceApps, id: \.self) { source in
                        Text(AppInfo.name(source)).tag(Optional(source))
                    }
                }
                .labelsHidden()
            } label: {
                Image(systemName: active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 24, height: 24)
                    .foregroundStyle(active ? AnyShapeStyle(Color.accentColor) : (hovering ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .frame(width: 24, height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(active
                          ? Color.accentColor.opacity(hovering ? 0.22 : 0.14)
                          : Color.primary.opacity(hovering ? 0.14 : 0.08))
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .help(model.sourceApp.map { L("仅显示 %@ 的记录", AppInfo.name($0)) } ?? title)
        .accessibilityLabel(title)
        .accessibilityValue(model.sourceApp.map(AppInfo.name) ?? L("所有来源"))
    }

    private var filters: some View {
        HStack(spacing: 6) {
            if let activeGroup = model.store.group(for: model.activeGroupID) {
                HStack(spacing: 6) {
                    Button { model.selectGroup(nil) } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.chip())
                    .help(L("返回全部分类"))

                    Label(activeGroup.name, systemImage: "folder.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Picker(L("筛选"), selection: $model.filter) {
                        ForEach(ClipboardFilter.allCases.filter { $0 != .pinned }, id: \.self) { type in
                            Text(type.title).tag(type)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                    .accessibilityLabel(L("筛选"))
                    .help(L("在当前分组内按类型筛选"))
                    groupMenu
                }
                .frame(maxWidth: .infinity)
            } else {
                ViewThatFits(in: .horizontal) {
                    filterPicker
                    filterPicker.controlSize(.small)
                    filterPicker.controlSize(.mini)
                }
                .frame(maxWidth: .infinity)
                groupMenu
            }
        }
        .padding(.horizontal, 16)
        .padding(model.opensAbove ? .top : .bottom, 9)
    }

    private var filterPicker: some View {
        Picker(L("筛选"), selection: $model.filter) {
            ForEach(ClipboardFilter.allCases, id: \.self) { filter in
                Text(filter.title).tag(filter)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
    }

    private var groupMenu: some View {
        let activeGroup = model.store.group(for: model.activeGroupID)
        return HoverReader { hovering in
            Menu {
                if !model.groups.isEmpty {
                    Section(L("自定义分组")) {
                        ForEach(model.groups) { group in
                            let count = model.store.itemCount(inGroup: group.id)
                            Button {
                                model.selectGroup(group.id)
                            } label: {
                                let label = count > 0 ? "\(group.name) (\(count))" : group.name
                                if model.activeGroupID == group.id {
                                    Label(label, systemImage: "checkmark")
                                } else {
                                    Text(label)
                                }
                            }
                        }
                    }
                    Divider()
                }
                if let activeGroup {
                    Button(L("重命名当前分组…")) { model.beginRenameGroup(activeGroup) }
                    Button(L("删除当前分组（保留条目）"), role: .destructive) {
                        model.store.deleteGroup(activeGroup.id, deleteItems: false)
                        model.showFeedback(L("已删除分组，按 ⌘Z 可撤销"))
                    }
                    Divider()
                }
                Button(L("新建分组…")) { model.beginCreateGroup(for: []) }
                if !model.groups.isEmpty {
                    Button(L("快速查找分组（⌘G）")) { model.beginFindGroup() }
                }
                Divider()
                let currentKey = model.currentTabKey
                Button {
                    model.setCurrentTabAsDefault(currentKey)
                } label: {
                    if model.defaultOpenFilter == currentKey && currentKey != "all" {
                        Label(L("打开时默认显示此栏"), systemImage: "checkmark")
                    } else {
                        Text(L("打开时默认显示此栏"))
                    }
                }
                Button {
                    model.setCurrentTabAsDefault("last")
                } label: {
                    if model.defaultOpenFilter == "last" {
                        Label(L("打开时记住上次查看的栏"), systemImage: "checkmark")
                    } else {
                        Text(L("打开时记住上次查看的栏"))
                    }
                }
            } label: {
                Image(systemName: activeGroup != nil ? "folder.fill" : "folder")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 24, height: 22)
                    .foregroundStyle(activeGroup != nil ? AnyShapeStyle(Color.accentColor) : (hovering ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .frame(width: 24, height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(activeGroup != nil
                          ? Color.accentColor.opacity(hovering ? 0.22 : 0.14)
                          : Color.primary.opacity(hovering ? 0.14 : 0.08))
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .help(L("分组与默认标签页（⌘G）"))
        .accessibilityLabel(L("分组"))
    }

    /// 搜索栏右侧的“全部清除”。点一下变红，再点一下才清
    private var clearButton: some View {
        let confirming = model.confirmingClear
        return Button { model.clearTapped() } label: {
            Text(confirming ? L("再点一次清除") : L("全部清除"))
                .font(.system(size: 11, weight: confirming ? .semibold : .regular))
                .padding(.horizontal, 8)
                .frame(height: 22)
                .fixedSize()
        }
        .buttonStyle(.chip(destructive: confirming))
        .help(L("清除未固定且未分组的记录"))
    }

    private var emptyState: some View {
        let emptyHistory = model.query.isEmpty && model.filter == .all && model.activeGroupID == nil && model.sourceApp == nil
        return VStack(spacing: 8) {
            Image(systemName: emptyHistory ? "doc.on.clipboard" : "magnifyingglass")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.tertiary)
                .padding(.bottom, 4)
            Text(emptyHistory ? L("还没有记录") : L("没有找到"))
                .font(.headline)
            Text(emptyHistory ? L("复制的文字、图片和文件会出现在这里")
                : model.activeGroupID != nil && model.filter == .all && model.query.isEmpty ? L("这个分组还没有记录")
                : model.query.isEmpty ? L("这个分类还没有记录") : L("换个关键词，或者试试拼音首字母"))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let feedback = model.copyFeedback {
                Text(feedback)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(feedback)
                if model.canUndo {
                    Button { model.undoDelete() } label: {
                        Text(L("撤销"))
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .frame(minHeight: 22)
                    }
                    .buttonStyle(.chip())
                }
            } else if !model.batchIDs.isEmpty {
                Text(L("已选 %ld 条", model.batchIDs.count))
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Button {
                    model.cycleBatchSeparator()
                } label: {
                    Text(L("分隔：%@", model.batchSeparator.title))
                        .font(.system(size: 11))
                        .padding(.horizontal, 6)
                        .frame(height: 20)
                }
                .buttonStyle(.chip())
                .help(L("点击切换合并粘贴分隔符"))
            } else if model.canRememberMovedPosition {
                HStack(spacing: 6) {
                    Button { model.onRememberMovedPosition() } label: {
                        Text(L("记住这个位置"))
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .frame(minHeight: 22)
                    }
                    .buttonStyle(.chip())
                    RowButton(symbol: "xmark", help: L("暂不记住")) {
                        model.canRememberMovedPosition = false
                    }
                }
            } else if model.isWindowPinned {
                Label(L("已钉住 · 连续粘贴"), systemImage: "pin.fill")
                    .font(.callout)
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
            } else if model.recordingPaused {
                Label(L("记录已暂停"), systemImage: "pause.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if model.syncRunning {
                HStack(spacing: 8) {
                    syncStatusBadge
                    if model.selectedItem != nil {
                        KeyHint(key: "⌘Y", action: L("预览"))
                    }
                }
            } else if model.selectedItem != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        KeyHint(key: "↑↓", action: L("选择"))
                        KeyHint(key: "⌘Y", action: L("预览"))
                    }
                    KeyHint(key: "⌘Y", action: L("预览"))
                }
            }
            Spacer(minLength: 0)
            if !model.isModalInputActive && !model.batchIDs.isEmpty {
                RowButton(symbol: "xmark", help: L("清除合并选择")) { model.clearBatch() }
            }
            if !model.isModalInputActive && (!model.isPreviewOpen || !model.batchIDs.isEmpty) {
                let buttonTitle: String = {
                    if !model.batchIDs.isEmpty { return L("合并粘贴") }
                    if model.pastePlainByDefault, model.selectedItem?.kind == .text { return L("纯文本粘贴") }
                    return L("粘贴")
                }()
                Button { model.pasteSelected() } label: {
                    Label(buttonTitle, systemImage: "return")
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 9)
                        .frame(minHeight: 24)
                }
                .buttonStyle(.chip())
                .disabled(model.selectedItem == nil && model.batchIDs.isEmpty)
            }
        }
        .frame(minHeight: 24)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    private var syncStatusBadge: some View {
        let count = model.onlinePeers.count
        let names = model.onlinePeers.map(\.deviceName).joined(separator: L("、"))
        return HStack(spacing: 5) {
            Circle()
                .fill(model.syncPaused ? Color.orange : (count > 0 ? Color.green : Color.secondary.opacity(0.45)))
                .frame(width: 6, height: 6)
            Text(model.syncPaused ? L("共享已暂停")
                 : count > 0 ? L("已连接 %ld 台", count) : L("等待设备"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .help(names.isEmpty ? L("跨设备剪贴板共享") : L("在线设备：%@", names))
    }
}

/// 底部的按键提示，按键画成键帽的样子。
struct KeyHint: View {
    let key: String
    let action: String

    var body: some View {
        HStack(spacing: 5) {
            Text(key)
                .font(.system(size: 10, weight: .medium))
                .padding(.horizontal, 5)
                .frame(minWidth: 18, minHeight: 17)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                )
            Text(action)
                .font(.system(size: 11))
        }
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .fixedSize()
    }
}

struct ClipboardRow: View {
    let model: ClipboardPanelModel
    let item: ClipboardItem
    let previewText: String
    let matchedImageLine: String?
    let isSelected: Bool
    let isHovered: Bool
    let badgeNumber: Int?
    let badgeIsQuickPaste: Bool
    let isBatchSelected: Bool
    var clickAction: ClipboardClickAction = .selectOnly
    var showsRowButtons: Bool = true
    var highlightTerms: [String] = []
    var previewSpans: [Range<String.Index>]? = nil
    var keepPlaceOnPaste: Bool = false
    var pastePlainByDefault: Bool = false
    var inGroupView: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    private static let timeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = AppLanguage.uiLocale
        f.unitsStyle = .short
        return f
    }()

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            ZStack {
                if let number = badgeNumber {
                    Text("\(number)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                        .frame(width: 24, height: 24)
                        .background((badgeIsQuickPaste ? Color.primary : Color.accentColor).opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityHidden(true)
                } else if let color = item.colorInfo {
                    ClipboardColorSwatch(color: color, cornerRadius: 6, checkerSize: 4)
                        .frame(width: 24, height: 24)
                } else {
                    sourceIcon
                }
            }
            .frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 4) {
                if let note = item.note {
                    HStack(spacing: 5) {
                        if let noteColor = item.noteColor {
                            Circle()
                                .fill(noteColor.color)
                                .frame(width: 7, height: 7)
                        }
                        highlightedText(note, fontSize: 12, baseWeight: .semibold)
                            .foregroundStyle(item.noteColor?.color ?? .primary)
                            .lineLimit(1)
                    }
                }
                content
                HStack(spacing: 6) {
                    meta
                    Spacer(minLength: 0)
                    if showsRowButtons && (isHovered || isSelected) { actions }
                }
                // 操作放在来源行，鼠标经过时正文保持原有换行，下一条也不会跳动。
                .frame(minHeight: 24)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(rowFill)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            model.handleRowDoubleClick(item)
        }
        .onTapGesture {
            model.handleRowSingleClick(item)
        }
        .highPriorityGesture(TapGesture().modifiers(.command).onEnded { model.toggleBatch(item) })
        .highPriorityGesture(TapGesture().modifiers(.shift).onEnded { model.selectBatchRange(to: item) })
        .onDrag {
            if let url = ClipboardFileExport.prepareDragURL(for: item, store: model.store) {
                return NSItemProvider(object: url as NSURL)
            }
            return NSItemProvider(object: (item.text ?? "") as NSString)
        }
        .contextMenu { rowMenu }
        .accessibilityAction(named: Text(L("粘贴"))) { model.pasteEffective(item) }
        .accessibilityAddTraits(isSelected || isBatchSelected ? .isSelected : [])
    }

    private var rowFill: Color {
        if isSelected { return Color.accentColor.opacity(0.22) }
        if isBatchSelected { return Color.accentColor.opacity(0.10) }
        if isHovered { return Color.primary.opacity(0.05) }
        return .clear
    }

    /// 从哪个应用或远端设备复制的，找不到应用时按设备平台或内容类型显示图标。
    @ViewBuilder
    private var sourceIcon: some View {
        if let icon = AppInfo.icon(item.sourceApp) {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 26, height: 26)
        } else if let platform = item.sourcePlatform {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.accentColor.opacity(0.12))
                .frame(width: 24, height: 24)
                .overlay {
                    Image(systemName: item.isPendingRemoteFiles ? "icloud.and.arrow.down" : platform.displaySymbol)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }
                .frame(width: 26, height: 26)
        } else {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(0.07))
                .frame(width: 24, height: 24)
                .overlay {
                    Image(systemName: item.kind == .files ? "doc.on.doc"
                          : item.kind == .image ? "photo" : item.isWebLink ? "link" : "text.alignleft")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(width: 26, height: 26)
        }
    }

    @ViewBuilder
    private var content: some View {
        if item.isMasked {
            HStack(spacing: 6) {
                Image(systemName: "eye.slash")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("••••••••")
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        } else {
            switch item.kind {
            case .text:
                highlightedText(previewText, fontSize: 13, spans: previewSpans)
                    .lineLimit(2)
                    .truncationMode(.tail)
            case .image:
                let size = Self.thumbnailSize(for: item)
                ZStack(alignment: .bottomTrailing) {
                    ClipboardImageView(url: model.store.imageURL(for: item), cache: model.thumbnails)
                        .frame(width: size.width, height: size.height)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.1))
                        }
                    if item.isAnimatedImage {
                        Text("GIF")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                            .padding(3)
                    }
                }
                if let matchedImageLine {
                    highlightedText(matchedImageLine, fontSize: 11)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            case .files where item.isImageFilesOnly:
                if let first = item.fileURLs?.first {
                    ZStack(alignment: .bottomTrailing) {
                        ClipboardImageView(url: first, cache: model.thumbnails)
                            .frame(width: 90, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.1))
                            }
                        if item.fileCount > 1 {
                            Text("\(item.fileCount)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.black.opacity(0.65), in: Capsule())
                                .padding(3)
                        }
                    }
                    highlightedText(previewText, fontSize: 11)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    highlightedText(previewText, fontSize: 13)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
            case .files:
                highlightedText(previewText, fontSize: 13)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
        }
    }

    private func highlightedText(_ value: String, fontSize: CGFloat, baseWeight: Font.Weight = .regular,
                                 spans: [Range<String.Index>]? = nil) -> Text {
        if let spans {
            guard !spans.isEmpty else { return Text(value).font(.system(size: fontSize, weight: baseWeight)) }
            let color = TextHighlight.highlightColor(for: colorScheme, selected: isSelected)
            return Text(TextHighlight.attributed(value, spans: spans, fontSize: fontSize, highlightColor: color))
                .font(.system(size: fontSize, weight: baseWeight))
        }
        guard !highlightTerms.isEmpty else {
            return Text(value).font(.system(size: fontSize, weight: baseWeight))
        }
        return Text(TextHighlight.attributed(
            value,
            terms: highlightTerms,
            fontSize: fontSize,
            highlightColor: TextHighlight.highlightColor(for: colorScheme, selected: isSelected),
            weight: .semibold,
            includePinyin: true
        ))
        .font(.system(size: fontSize, weight: baseWeight))
    }

    /// 缩略图最高 72、最宽 220，保持原来的比例。
    static func thumbnailSize(for item: ClipboardItem) -> CGSize {
        let w = CGFloat(max(item.imageWidth ?? 72, 1)), h = CGFloat(max(item.imageHeight ?? 72, 1))
        let scale = min(72 / h, 220 / w, 1)
        return CGSize(width: max(w * scale, 24), height: max(h * scale, 24))
    }

    private var meta: some View {
        HStack(spacing: 4) {
            if item.pinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.orange)
            }
            if !inGroupView, let group = model.store.group(for: item.groupID) {
                Text(group.name)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TextHighlight.highlightColor(for: colorScheme, selected: isSelected))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        Color.accentColor.opacity(colorScheme == .dark ? (isSelected ? 0.26 : 0.20) : 0.13),
                        in: Capsule()
                    )
                    .lineLimit(1)
            }
            if keepPlaceOnPaste, item.lastPasted != nil {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.accentColor)
                    .help(L("已粘贴过"))
            }
            Text(metaText)
                .lineLimit(1)
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }

    private var metaText: String {
        var parts: [String] = []
        if item.kind == .image, let w = item.imageWidth, let h = item.imageHeight {
            parts.append(item.isAnimatedImage ? L("动图 %@×%@", "\(w)", "\(h)") : L("图片 %@×%@", "\(w)", "\(h)"))
        }
        if item.kind == .files {
            parts.append(L("%ld 个文件", item.fileCount))
            if let remote = item.remoteFiles {
                parts.append(L("待接收 · %@", SyncPathSanitizer.formatBytes(remote.totalBytes)))
            }
        }
        if let device = item.sourceDeviceName, !device.isEmpty {
            parts.append(L("来自 %@", device))
        } else if let app = item.sourceApp {
            parts.append(AppInfo.name(app))
        }
        let now = Date()
        parts.append(now.timeIntervalSince(item.lastUsed) < 60 ? L("刚刚") :
            Self.timeFormatter.localizedString(for: item.lastUsed, relativeTo: now))
        return parts.joined(separator: " · ")
    }

    private var actions: some View {
        HStack(spacing: 4) {
            RowButton(symbol: "eye", help: L("预览")) {
                model.select(item)
                model.setPreviewOpen(true)
            }
            if clickAction != .paste {
                RowButton(symbol: "return", help: pastePlainByDefault && item.kind == .text ? L("纯文本粘贴") : L("粘贴")) {
                    model.pasteEffective(item)
                }
            }
            RowButton(symbol: item.pinned ? "pin.slash" : "pin", help: item.pinned ? L("取消固定") : L("固定")) {
                model.store.togglePin(item.id)
            }
            HoverReader { hovering in
                Menu {
                    rowMenu
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .foregroundStyle(hovering ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(hovering ? 0.14 : 0.08))
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .help(L("更多操作"))
            .accessibilityLabel(L("更多操作"))
        }
    }

    @ViewBuilder
    private var rowMenu: some View {
        let targets = isBatchSelected && model.batchIDs.count > 1 ? model.activeItemsForAction : [item]
        let many = targets.count > 1

        if many {
            Button(L("合并粘贴 %ld 条", targets.count)) { model.pasteSelected() }
        } else {
            Button(item.isPendingRemoteFiles ? L("接收并粘贴")
                   : (pastePlainByDefault && item.kind == .text) ? L("纯文本粘贴") : L("粘贴")) {
                model.pasteEffective(item)
            }
            if item.kind == .text {
                if pastePlainByDefault {
                    if item.hasFormattedExtras {
                        Button(L("保留格式粘贴")) { model.onPaste(item) }
                    }
                } else {
                    Button(L("粘贴为纯文本")) { model.pasteAsPlainText(item) }
                }
            }
            Button(item.isPendingRemoteFiles ? L("接收并复制") : L("复制")) { model.onCopy(item) }
        }

        if !many {
            if item.isWebLink {
                Button(L("在浏览器中打开")) { model.onOpenExternal(item) }
            } else if item.kind == .files && !item.isPendingRemoteFiles {
                Button(L("在访达中显示")) { model.onOpenExternal(item) }
            } else if item.kind == .image {
                Button(L("用预览打开")) { model.onOpenExternal(item) }
            }
            if item.kind == .files && (item.isPendingRemoteFiles || item.sourceDeviceID != nil) {
                Button(L("保存到“下载”")) { model.onSaveToDownloads(item) }
            }
            if item.kind == .image {
                Button(L("复制图中文字")) { model.copyImageText(item) }
                if !item.isMasked, let text = item.imageText, let url = CaptureLink.parse(text) {
                    Button(L("打开网址")) { NSWorkspace.shared.open(url) }.help(url.absoluteString)
                }
                Button(L("编辑标注…")) { model.onEditImage(item) }
                Button(L("贴到屏幕")) { model.onFloat(item) }
            } else if item.isImageFilesOnly {
                if item.fileCount == 1 {
                    Button(L("编辑标注…")) { model.onEditImage(item) }
                }
                Button(L("贴到屏幕")) { model.onFloat(item) }
            } else if item.kind == .text {
                if !item.isMasked {
                    Button(L("修改文字…")) { model.beginEditText(item) }
                    Button(L("贴到屏幕")) { model.onFloatText(item) }
                }
                Button(!isBatchSelected ? L("加入合并粘贴") : L("从合并粘贴移除")) { model.toggleBatch(item) }
            }
        }

        if !item.isPendingRemoteFiles {
            Button(many ? L("保存 %ld 条为文件…", targets.count) : L("保存为文件…")) {
                model.onSaveFiles(targets, false)
            }
            if many && targets.allSatisfy({ $0.kind == .text }) {
                Button(L("合并保存为一个文件…")) {
                    model.onSaveFiles(targets, true)
                }
            }
        }

        if !many && !model.onlinePeers.isEmpty && !item.isPendingRemoteFiles {
            Menu(L("发送到设备")) {
                if model.onlinePeers.count > 1 {
                    Button(L("全部在线设备")) { model.onSendToDevice(item, nil) }
                    Divider()
                }
                ForEach(model.onlinePeers) { peer in
                    Button {
                        model.onSendToDevice(item, peer.deviceID)
                    } label: {
                        Label(peer.deviceName, systemImage: peer.platform.displaySymbol)
                    }
                }
            }
        }

        Divider()
        if !many {
            Button(item.isMasked ? L("显示内容") : L("遮住内容")) { model.store.toggleMasked(item.id) }
            Button(item.note == nil ? L("添加备注…") : L("编辑备注…")) { model.beginNote(item) }
        }
        Button(item.pinned ? L("取消固定") : L("固定")) {
            if many {
                let targetPinned = !item.pinned
                for entry in targets where entry.pinned != targetPinned {
                    model.store.togglePin(entry.id)
                }
            } else {
                model.store.togglePin(item.id)
            }
        }
        if !many && model.canReorderCurrentList() {
            let upDelta = model.opensAbove ? 1 : -1
            Button(L("上移")) { model.moveItemInCurrentList(item, delta: upDelta) }
            Button(L("下移")) { model.moveItemInCurrentList(item, delta: -upDelta) }
        }
        Menu(L("分组")) {
            ForEach(model.groups) { group in
                let allInGroup = targets.allSatisfy { $0.groupID == group.id }
                Button {
                    model.store.setGroup(group.id, for: targets.map(\.id))
                    model.showFeedback(L("已移到分组“%@”", group.name))
                } label: {
                    if allInGroup {
                        Label(group.name, systemImage: "checkmark")
                    } else {
                        Text(group.name)
                    }
                }
            }
            if !model.groups.isEmpty { Divider() }
            Button(L("移到新分组…")) { model.beginCreateGroup(for: targets.map(\.id)) }
            if targets.contains(where: { $0.groupID != nil }) {
                Button(L("移出分组")) {
                    model.store.setGroup(nil, for: targets.map(\.id))
                    model.showFeedback(L("已移出分组"))
                }
            }
        }
        Divider()
        Button(many ? L("删除 %ld 条", targets.count) : L("删除"), role: .destructive) {
            if many {
                model.deleteSelectedOrBatch()
            } else {
                model.store.delete(item.id)
                model.showFeedback(L("已删除，按 ⌘Z 可撤销"))
            }
        }
    }

    /// 预览只显示一段：去掉首尾空白，连续的空白和换行合成一个空格。
    static func preview(_ text: String) -> String {
        let head = text.prefix(400)
        return head.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

private struct RowButton: View {
    let symbol: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.chip())
        .help(help)
        .accessibilityLabel(help)
    }
}

struct VisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
