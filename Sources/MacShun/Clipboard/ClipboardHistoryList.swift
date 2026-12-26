// SPDX-License-Identifier: MIT

import AppKit
import Combine
import SwiftUI

/// 剪贴板历史虚拟滚动列表。
///
/// 使用原生 AppKit `NSScrollView` 搭配按需复用的 `NSHostingView` 行单元，精确维护每行高度与累计偏移：
/// 向上展开（搜索栏在底部）时，最新记录始终紧贴列表底端，反复换向滚动或快速滑到底部都不会出现行高重估导致的异常空白或卡顿。
struct ClipboardHistoryList: NSViewRepresentable {
    @ObservedObject var model: ClipboardPanelModel
    let isDisabled: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeNSView(context: Context) -> ClipboardHistoryScrollView {
        let scrollView = ClipboardHistoryScrollView()
        let documentView = ClipboardHistoryDocumentView()
        scrollView.documentView = documentView
        context.coordinator.attach(scrollView: scrollView, documentView: documentView)
        return scrollView
    }

    func updateNSView(_ scrollView: ClipboardHistoryScrollView, context: Context) {
        let env = CellEnvironment(from: context.environment, isEnabled: !isDisabled)
        scrollView.isInteractionDisabled = isDisabled
        scrollView.awaitingResults = model.searchPending
        context.coordinator.update(model: model, environment: env, isDisabled: isDisabled)
    }

    static func dismantleNSView(_ scrollView: ClipboardHistoryScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }
}

// MARK: - 环境与单元容器

private struct CellEnvironment: Equatable {
    let dynamicTypeSize: DynamicTypeSize
    let controlActiveState: ControlActiveState
    let layoutDirection: LayoutDirection
    let locale: Locale
    let colorScheme: ColorScheme
    let isEnabled: Bool

    init(from env: EnvironmentValues, isEnabled: Bool) {
        self.dynamicTypeSize = env.dynamicTypeSize
        self.controlActiveState = env.controlActiveState
        self.layoutDirection = env.layoutDirection
        self.locale = env.locale
        self.colorScheme = env.colorScheme
        self.isEnabled = isEnabled
    }
}

private struct RowDescriptor {
    let logicalIndex: Int
    let item: ClipboardItem
    let groupTitle: String?
    var previewText: String
    var matchedImageLine: String?
    var previewSpans: [Range<String.Index>]?
    var needsSnippet = false
}

private struct RowHeightKey: Hashable {
    let id: UUID
    let fingerprint: String
    let note: String?
    let noteColor: ClipboardNoteColor?
    let isMasked: Bool
    let groupTitle: String?
    let isFirstRow: Bool
    let matchedImageLine: String?
    let previewSnippet: String?
    let widthTenths: Int
    let dynamicTypeSize: DynamicTypeSize
}

private struct CellPayload: Equatable {
    let item: ClipboardItem
    let previewText: String
    let matchedImageLine: String?
    let groupTitle: String?
    let isFirstRow: Bool
    let opensAbove: Bool
    let isSelected: Bool
    let isHovered: Bool
    let badgeNumber: Int?
    let badgeIsQuickPaste: Bool
    let isBatchSelected: Bool
    let clickAction: ClipboardClickAction
    let showsRowButtons: Bool
    let highlightTerms: [String]
    let previewSpans: [Range<String.Index>]?
    let keepPlaceOnPaste: Bool
    let pastePlainByDefault: Bool
    let inGroupView: Bool
    let rowWidth: CGFloat
    let environment: CellEnvironment
    let timeEpoch: Int
}

private struct ClipboardCellContainer: View {
    let model: ClipboardPanelModel
    let payload: CellPayload?

    var body: some View {
        if let payload {
            VStack(alignment: .leading, spacing: 1) {
                if !payload.opensAbove, let title = payload.groupTitle {
                    groupHeading(title, isFirst: payload.isFirstRow, opensAbove: false)
                }
                ClipboardRow(
                    model: model,
                    item: payload.item,
                    previewText: payload.previewText,
                    matchedImageLine: payload.matchedImageLine,
                    isSelected: payload.isSelected,
                    isHovered: payload.isHovered,
                    badgeNumber: payload.badgeNumber,
                    badgeIsQuickPaste: payload.badgeIsQuickPaste,
                    isBatchSelected: payload.isBatchSelected,
                    clickAction: payload.clickAction,
                    showsRowButtons: payload.showsRowButtons,
                    highlightTerms: payload.highlightTerms,
                    previewSpans: payload.previewSpans,
                    keepPlaceOnPaste: payload.keepPlaceOnPaste,
                    pastePlainByDefault: payload.pastePlainByDefault,
                    inGroupView: payload.inGroupView
                )
                if payload.opensAbove, let title = payload.groupTitle {
                    groupHeading(title, isFirst: payload.isFirstRow, opensAbove: true)
                }
            }
            .frame(width: payload.rowWidth, alignment: .leading)
            .id(payload.item.id)
            .environment(\.dynamicTypeSize, payload.environment.dynamicTypeSize)
            .environment(\.controlActiveState, payload.environment.controlActiveState)
            .environment(\.layoutDirection, payload.environment.layoutDirection)
            .environment(\.locale, payload.environment.locale)
            .environment(\.colorScheme, payload.environment.colorScheme)
            .environment(\.isEnabled, payload.environment.isEnabled)
        } else {
            Color.clear.frame(width: 1, height: 1)
        }
    }

    private func groupHeading(_ title: String, isFirst: Bool, opensAbove: Bool) -> some View {
        Text(title)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(opensAbove ? .bottom : .top, isFirst ? 2 : 10)
            .padding(opensAbove ? .top : .bottom, 4)
    }
}

// MARK: - AppKit 滚动与文档视图

private final class HiddenScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }
    override class func scrollerWidth(for controlSize: NSControl.ControlSize, scrollerStyle: NSScroller.Style) -> CGFloat { 0 }
    override func draw(_ dirtyRect: NSRect) {}
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class ClipboardHistoryScrollView: NSScrollView {
    var onLayout: (() -> Void)?
    var onScrollWheel: (() -> Void)?
    var isInteractionDisabled = false
    var awaitingResults = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = false
        borderType = .noBorder
        // 保留垂直滚动器（透明零宽）以确保 AppKit 完整接收按行步进的离散鼠标滚轮事件，
        // 同时保持无滚动条视觉且不挤占内容宽度。
        verticalScroller = HiddenScroller()
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        scrollerStyle = .overlay
        verticalLineScroll = 10
        verticalPageScroll = 0
        verticalScrollElasticity = .automatic
        horizontalScrollElasticity = .none
        automaticallyAdjustsContentInsets = false
        contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        contentView.postsBoundsChangedNotifications = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        if scrollerStyle != .overlay { scrollerStyle = .overlay }
        super.layout()
        onLayout?()
    }

    override func scrollWheel(with event: NSEvent) {
        guard !isInteractionDisabled else { return }
        onScrollWheel?()
        super.scrollWheel(with: event)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isInteractionDisabled, let hit = super.hitTest(point) else { return nil }
        // 搜索未完成时仍接收滚轮和触控板事件，但旧行不可点击。
        return awaitingResults ? self : hit
    }
}

final class ClipboardHistoryDocumentView: NSView {
    var onHoverPoint: ((CGPoint?) -> Void)?
    private var trackingArea: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverPoint?(convert(event.locationInWindow, from: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        onHoverPoint?(convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        // 弹出“更多操作”菜单期间系统进入 eventTracking 模式；保留当前悬停行，避免菜单宿主按钮被移除。
        if RunLoop.current.currentMode == .eventTracking { return }
        onHoverPoint?(nil)
    }
}

// MARK: - 行高估算器

@MainActor
private enum ClipboardRowHeightEstimator {
    private static let bodyFont = NSFont.systemFont(ofSize: 13)
    private static let noteFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    private static let layoutManager = NSLayoutManager()
    private static let bodyLineHeight = ceil(layoutManager.defaultLineHeight(for: bodyFont))
    private static let noteLineHeight = ceil(layoutManager.defaultLineHeight(for: noteFont))

    static func captionLineHeight(for size: DynamicTypeSize) -> CGFloat {
        let base = ceil(layoutManager.defaultLineHeight(for: NSFont.preferredFont(forTextStyle: .caption1)))
        let scale: CGFloat
        switch size {
        case .xSmall: scale = 0.85
        case .small: scale = 0.92
        case .medium, .large: scale = 1.0
        case .xLarge: scale = 1.1
        case .xxLarge: scale = 1.2
        case .xxxLarge: scale = 1.25
        case .accessibility1: scale = 1.35
        case .accessibility2: scale = 1.45
        case .accessibility3: scale = 1.55
        case .accessibility4: scale = 1.65
        case .accessibility5: scale = 1.75
        @unknown default: scale = 1.0
        }
        return ceil(base * scale)
    }

    static func estimateHeight(
        descriptor: RowDescriptor,
        rowWidth: CGFloat,
        dynamicTypeSize: DynamicTypeSize
    ) -> CGFloat {
        let textWidth = max(rowWidth - 56, 40)
        let captionHeight = captionLineHeight(for: dynamicTypeSize)
        var innerHeight: CGFloat = 0
        if descriptor.item.note != nil {
            innerHeight += noteLineHeight + 4
        }
        if descriptor.item.isMasked {
            innerHeight += bodyLineHeight
        } else {
            switch descriptor.item.kind {
            case .image:
                innerHeight += ClipboardRow.thumbnailSize(for: descriptor.item).height
                if descriptor.matchedImageLine != nil {
                    innerHeight += 4 + captionHeight
                }
            case .files where descriptor.item.isImageFilesOnly:
                innerHeight += 56 + 4 + captionHeight
            case .text, .files:
                innerHeight += textBlockHeight(descriptor.previewText, maxWidth: textWidth)
            }
        }
        innerHeight += 4 + 24
        var total = ceil(innerHeight + 16)
        if descriptor.groupTitle != nil {
            let edgePad: CGFloat = descriptor.logicalIndex == 0 ? 2 : 10
            total += 1 + captionHeight + edgePad + 4
        }
        return total
    }

    private static func textBlockHeight(_ text: String, maxWidth: CGFloat) -> CGFloat {
        guard !text.isEmpty else { return bodyLineHeight }
        let ns = text as NSString
        let singleWidth = ns.size(withAttributes: [.font: bodyFont]).width
        if singleWidth <= maxWidth - 2 {
            return bodyLineHeight
        }
        return bodyLineHeight * 2
    }
}

// MARK: - 协调器

extension ClipboardHistoryList {
    @MainActor
    final class Coordinator {
        private static let margin: CGFloat = 8
        private static let rowSpacing: CGFloat = 1
        private static let overscan: CGFloat = 240
        private static let maxReusePool = 12

        private(set) var model: ClipboardPanelModel
        private weak var scrollView: ClipboardHistoryScrollView?
        private weak var documentView: ClipboardHistoryDocumentView?
        private var boundsObserver: NSObjectProtocol?
        private var hoverSubscription: AnyCancellable?

        private var environment: CellEnvironment?
        private var isDisabled = false
        private var opensAbove = false
        private var filter: ClipboardFilter = .all
        private var activeGroupID: UUID?
        private var sourceApp: String?
        private var query = ""
        private var showToken = -1
        private var selection = 0
        private var selectedItemID: UUID?
        private var selectedItemPinned: Bool?
        private var batchIDs: [UUID] = []
        private var showsQuickPasteNumbers = false
        private var clickAction: ClipboardClickAction = .selectOnly
        private var showsRowButtons = true
        private var pinnedFirst = true
        private var promotedPinnedCount = 0
        private var contentSearchTerms: [String] = []
        private var keepPlaceOnPaste = false
        private var pastePlainByDefault = false
        private var hoveredID: UUID?

        private var resultVersion: UInt64?
        private var descriptors: [RowDescriptor] = []
        private var heights: [CGFloat] = []
        private var yOrigins: [CGFloat] = []
        private var topOffset: CGFloat = margin
        private var totalContentHeight: CGFloat = 0
        private var documentHeight: CGFloat = 0
        private var lastLayoutWidth: CGFloat = 0
        private var lastLayoutHeight: CGFloat = 0

        private var previewCache: [UUID: (fingerprint: String, text: String)] = [:]
        private var measuredHeights: [RowHeightKey: CGFloat] = [:]
        private var estimatedHeights: [RowHeightKey: CGFloat] = [:]

        private var activeCells: [Int: CellSlot] = [:]
        // 刚离开预取区的行保留宿主与布局。只按条目身份取回，超出上限才改给别的行。
        private static let maxRecent = 48
        private var recentLimit = 4
        private var previousLeadingRow: Int?
        private var rowTravel = 0
        private var recent: [CellSlot] = []
        private var storeRevision: UInt64?
        private var lastScrollTime: TimeInterval = -.infinity
        private var reusePool: [NSHostingView<ClipboardCellContainer>] = []
        private var visibleIDs: Set<UUID> = []
        private var quickPasteMap: [UUID: Int] = [:]

        private var isUpdatingLayout = false
        private var isInSwiftUIUpdate = false
        private var needsEdgeSnap = true
        private var pendingSelectionScroll = false
        private var userHasScrolled = false
        private var pendingVisibleCommit = false
        private var hoverHoldSettleWork: DispatchWorkItem?

        private final class CellSlot {
            let view: NSHostingView<ClipboardCellContainer>
            var payload: CellPayload
            var heightKey: RowHeightKey

            init(view: NSHostingView<ClipboardCellContainer>, payload: CellPayload, heightKey: RowHeightKey) {
                self.view = view
                self.payload = payload
                self.heightKey = heightKey
            }
        }

        init(model: ClipboardPanelModel) {
            self.model = model
        }

        func attach(scrollView: ClipboardHistoryScrollView, documentView: ClipboardHistoryDocumentView) {
            self.scrollView = scrollView
            self.documentView = documentView
            model.scrollingCandidates = { [weak self] in self?.scrollingCandidates() ?? [] }

            scrollView.onLayout = { [weak self] in
                self?.handleViewportLayout()
            }
            scrollView.onScrollWheel = { [weak self] in
                self?.handleScrollWheel()
            }
            documentView.onHoverPoint = { [weak self] point in
                self?.handleHover(at: point)
            }

            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleBoundsDidChange()
                }
            }

            hoverSubscription = model.rowState.$hoveredID.sink { [weak self] newHover in
                self?.handleHoverStateChanged(newHover)
            }
        }

        func detach() {
            hoverHoldSettleWork?.cancel()
            hoverHoldSettleWork = nil
            if let boundsObserver {
                NotificationCenter.default.removeObserver(boundsObserver)
                self.boundsObserver = nil
            }
            hoverSubscription?.cancel()
            hoverSubscription = nil
            scrollView?.onLayout = nil
            scrollView?.onScrollWheel = nil
            documentView?.onHoverPoint = nil

            clearRecent()
            for slot in activeCells.values {
                slot.view.rootView = ClipboardCellContainer(model: model, payload: nil)
                slot.view.removeFromSuperview()
            }
            activeCells.removeAll()
            for view in reusePool {
                view.removeFromSuperview()
            }
            reusePool.removeAll()

            let model = self.model
            if model.isPreviewOpen || model.results.isEmpty {
                DispatchQueue.main.async {
                    if model.isPreviewOpen || model.results.isEmpty {
                        model.updateVisibleRows([])
                    }
                }
            }
        }

        // MARK: - SwiftUI 同步入口

        fileprivate func update(model: ClipboardPanelModel, environment: CellEnvironment, isDisabled: Bool) {
            isInSwiftUIUpdate = true
            defer { isInSwiftUIUpdate = false }

            self.model = model
            let previousEnv = self.environment
            let previousOpensAbove = self.opensAbove
            let previousShowToken = self.showToken
            let previousFilter = self.filter
            let previousGroupID = self.activeGroupID
            let previousSourceApp = self.sourceApp
            let previousQuery = self.query
            let previousSelectedID = self.selectedItemID
            let previousSelectedPinned = self.selectedItemPinned
            let previousBatchIDs = self.batchIDs
            let previousShowsQuick = self.showsQuickPasteNumbers
            let previousClickAction = self.clickAction
            let previousShowsRowButtons = self.showsRowButtons
            let previousPinnedFirst = self.pinnedFirst
            let previousPromotedPinnedCount = self.promotedPinnedCount
            let previousContentSearchTerms = self.contentSearchTerms
            let previousKeepPlace = self.keepPlaceOnPaste
            let previousPastePlain = self.pastePlainByDefault
            let previousDisabled = self.isDisabled
            let previousVersion = resultVersion
            resultVersion = model.resultVersion

            self.environment = environment
            self.isDisabled = isDisabled
            self.opensAbove = model.opensAbove
            self.filter = model.filter
            self.activeGroupID = model.activeGroupID
            self.sourceApp = model.sourceApp
            if !model.searchPending { self.query = model.query }
            self.showToken = model.showToken
            if !model.searchPending {
                self.selection = model.selection
                self.selectedItemID = model.selectedItem?.id
                self.selectedItemPinned = model.selectedItem?.pinned
            }
            self.batchIDs = model.batchIDs
            self.showsQuickPasteNumbers = model.showsQuickPasteNumbers
            self.clickAction = model.clickAction
            self.showsRowButtons = model.showsRowButtons
            self.pinnedFirst = model.pinnedFirst
            self.promotedPinnedCount = model.promotedPinnedCount
            self.contentSearchTerms = model.contentSearchTerms
            self.keepPlaceOnPaste = model.keepPlaceOnPaste
            self.pastePlainByDefault = model.pastePlainByDefault
            self.hoveredID = model.hoveredID

            let scopeReset = (previousShowToken != showToken)
                || (previousOpensAbove != opensAbove)
                || (previousFilter != filter)
                || (previousGroupID != activeGroupID)
                || (previousSourceApp != sourceApp)
                || (previousPinnedFirst != pinnedFirst)
            let contextReset = scopeReset || previousQuery != query
            let resultsChanged = previousVersion != resultVersion
                || previousFilter != filter
                || previousGroupID != activeGroupID
                || previousQuery != query
                || previousPinnedFirst != pinnedFirst
                || previousPromotedPinnedCount != promotedPinnedCount
                || previousContentSearchTerms != contentSearchTerms
            let envChanged = previousEnv != environment
            let selectedItemChanged = previousSelectedID != selectedItemID
                || (previousSelectedID != nil && previousSelectedPinned != selectedItemPinned)
            let decorationChanged = previousBatchIDs != batchIDs
                || previousShowsQuick != showsQuickPasteNumbers
                || previousClickAction != clickAction
                || previousShowsRowButtons != showsRowButtons
                || previousContentSearchTerms != contentSearchTerms
                || previousKeepPlace != keepPlaceOnPaste
                || previousPastePlain != pastePlainByDefault
                || previousDisabled != isDisabled

            if envChanged, previousEnv?.dynamicTypeSize != environment.dynamicTypeSize {
                measuredHeights.removeAll(keepingCapacity: true)
                estimatedHeights.removeAll(keepingCapacity: true)
            }

            if scopeReset || storeRevision != model.store.revision {
                clearRecent()
                storeRevision = model.store.revision
            }
            var anchor: ScrollAnchor?
            if contextReset, !scopeReset, let id = model.scrollAnchor, id == selectedItemID,
               let clip = scrollView?.contentView, let oldIndex = descriptors.firstIndex(where: { $0.item.id == id }) {
                let oldDisplay = displayIndex(forLogical: oldIndex)
                if yOrigins.indices.contains(oldDisplay) {
                    anchor = ScrollAnchor(index: selection, offset: yOrigins[oldDisplay] - clip.bounds.minY)
                }
            }
            if resultsChanged {
                rebuildDescriptors(from: model.results)
            }

            if showsQuickPasteNumbers && !isDisabled {
                recomputeQuickPasteMap()
            } else if !quickPasteMap.isEmpty {
                quickPasteMap.removeAll(keepingCapacity: true)
            }

            if anchor != nil {
                needsEdgeSnap = false
                pendingSelectionScroll = false
            } else if contextReset {
                userHasScrolled = false
                needsEdgeSnap = selection == 0
                pendingSelectionScroll = selection > 0
                if previousOpensAbove != opensAbove {
                    recycleAllCells()
                }
            } else if selectedItemChanged {
                pendingSelectionScroll = true
            }

            guard let scrollView else { return }
            let viewport = scrollView.contentView.bounds.size
            if viewport.width <= 1 || viewport.height <= 1 {
                return
            }

            let wasAtBottom = opensAbove && isAtBottom(scrollView: scrollView)
            let widthChanged = abs(viewport.width - lastLayoutWidth) > 0.5
            let heightChanged = abs(viewport.height - lastLayoutHeight) > 0.5

            if resultsChanged || contextReset || widthChanged || heightChanged || envChanged || heights.count != descriptors.count {
                recomputeGeometry(viewportSize: viewport, preserveBottom: wasAtBottom && !contextReset, anchor: anchor)
            }

            if needsEdgeSnap && selection == 0 {
                pendingSelectionScroll = false
                snapToNearestEdgeAndMeasure()
            } else if pendingSelectionScroll {
                pendingSelectionScroll = false
                scrollSelectionIntoViewAndMeasure()
            } else if resultsChanged || contextReset || envChanged || decorationChanged || widthChanged || heightChanged {
                syncVisibleCells(forceRefreshPayloads: true, anchor: anchor)
            }
        }

        // MARK: - AppKit 回调

        private func handleViewportLayout() {
            guard !isUpdatingLayout, let scrollView else { return }
            let viewport = scrollView.contentView.bounds.size
            guard viewport.width > 1, viewport.height > 1 else { return }

            let widthChanged = abs(viewport.width - lastLayoutWidth) > 0.5
            let heightChanged = abs(viewport.height - lastLayoutHeight) > 0.5
            guard widthChanged || heightChanged || needsEdgeSnap || pendingSelectionScroll || heights.count != descriptors.count else { return }

            let wasAtBottom = opensAbove && (needsEdgeSnap || !userHasScrolled || isAtBottom(scrollView: scrollView))
            recomputeGeometry(viewportSize: viewport, preserveBottom: wasAtBottom)

            if (needsEdgeSnap || !userHasScrolled) && selection == 0 {
                pendingSelectionScroll = false
                snapToNearestEdgeAndMeasure()
            } else if pendingSelectionScroll {
                pendingSelectionScroll = false
                scrollSelectionIntoViewAndMeasure()
            } else {
                syncVisibleCells(forceRefreshPayloads: widthChanged)
            }
        }

        /// 连续滚动中换词时，尽量让仍命中的行留在指针附近。停稳后输入或切换分组仍回到首项。
        private struct ScrollAnchor {
            let index: Int
            let offset: CGFloat
        }

        private func scrollingCandidates() -> [UUID] {
            guard userHasScrolled, CACurrentMediaTime() - lastScrollTime < 0.18,
                  let rect = scrollView?.contentView.bounds, !descriptors.isEmpty,
                  abs(rect.minY - nearestEdgeOriginY(viewportHeight: rect.height)) > 1,
                  descriptors.count == heights.count, descriptors.count == yOrigins.count else { return [] }
            let range = displayIndexRange(intersectingMinY: rect.minY, maxY: rect.maxY)
            func distance(_ d: Int) -> CGFloat { abs(yOrigins[d] + heights[d] / 2 - rect.midY) }
            return range.sorted { distance($0) < distance($1) }
                .map { descriptor(atDisplay: $0).item.id }
                .filter(visibleIDs.contains)
        }

        private func handleScrollWheel() {
            lastScrollTime = CACurrentMediaTime()
            hoverHoldSettleWork?.cancel()
            hoverHoldSettleWork = nil
            userHasScrolled = true
            needsEdgeSnap = false
            if model.hoveredID != nil {
                model.hoveredID = nil
            }
        }

        private func handleBoundsDidChange() {
            guard !isUpdatingLayout, let scrollView else { return }
            let y = scrollView.contentView.bounds.origin.y
            let edgeY = nearestEdgeOriginY(viewportHeight: scrollView.contentView.bounds.height)
            if abs(y - edgeY) > 1 {
                lastScrollTime = CACurrentMediaTime()
                userHasScrolled = true
                needsEdgeSnap = false
            }
            syncVisibleCells(forceRefreshPayloads: false)
        }

        private func handleHover(at point: CGPoint?) {
            if point == nil, RunLoop.current.currentMode == .eventTracking { return }
            hoverHoldSettleWork?.cancel()
            hoverHoldSettleWork = nil
            guard !isDisabled, !model.searchPending, let scrollView, scrollView.window?.isVisible == true else {
                if model.hoveredID != nil { model.hoveredID = nil }
                return
            }
            guard let point, !descriptors.isEmpty else {
                if model.hoveredID != nil { model.hoveredID = nil }
                return
            }
            guard let displayIndex = displayIndex(containingY: point.y) else {
                if model.hoveredID != nil { model.hoveredID = nil }
                return
            }
            let id = descriptor(atDisplay: displayIndex).item.id
            let screenPoint = NSEvent.mouseLocation
            if model.hoveredID == id {
                model.recordHoverMotion(screenPoint)
                return
            }
            if model.hoveredID != nil, model.shouldHoldHover(screenPoint) {
                // 若指针停在路过的行上未继续移入浮窗，短暂稳定后切换到当前所在行。
                let work = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, !self.isDisabled,
                              let scrollView = self.scrollView,
                              let documentView = self.documentView,
                              let window = scrollView.window, window.isVisible else { return }
                        let loc = NSEvent.mouseLocation
                        let winPoint = window.convertPoint(fromScreen: loc)
                        let docPoint = documentView.convert(winPoint, from: nil)
                        guard documentView.visibleRect.contains(docPoint),
                              let idx = self.displayIndex(containingY: docPoint.y) else { return }
                        let settledID = self.descriptor(atDisplay: idx).item.id
                        if self.model.hoveredID != settledID {
                            self.model.hoveredID = settledID
                        }
                    }
                }
                hoverHoldSettleWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
                return
            }
            model.hoveredID = id
        }

        private func handleHoverStateChanged(_ newHover: UUID?) {
            let oldHover = hoveredID
            guard oldHover != newHover else { return }
            hoveredID = newHover
            // 只刷新失去或获得悬停的那一两行，不重建其余可见行。
            for (displayIndex, slot) in activeCells {
                let id = slot.payload.item.id
                if id == oldHover || id == newHover {
                    refreshCell(slot, atDisplay: displayIndex, measureHeight: false)
                }
            }
        }

        // MARK: - 描述符与几何计算

        private func rebuildDescriptors(from results: [ClipboardItem]) {
            let leadingPinnedCount: Int
            if activeGroupID == nil, filter != .pinned {
                if pinnedFirst {
                    leadingPinnedCount = results.prefix(while: \.pinned).count
                } else {
                    leadingPinnedCount = min(promotedPinnedCount, results.count)
                }
            } else {
                leadingPinnedCount = 0
            }
            var newDescriptors: [RowDescriptor] = []
            newDescriptors.reserveCapacity(results.count)
            for (index, item) in results.enumerated() {
                let title: String?
                if leadingPinnedCount > 0 {
                    if index == 0 {
                        title = L("已固定")
                    } else if index == leadingPinnedCount {
                        title = L("最近")
                    } else {
                        title = nil
                    }
                } else {
                    title = nil
                }

                let previewText: String
                switch item.kind {
                case _ where item.isMasked:
                    previewText = ""
                    previewCache[item.id] = nil
                case .text:
                    if !contentSearchTerms.isEmpty {
                        previewText = ""
                    } else if let cached = previewCache[item.id], cached.fingerprint == item.fingerprint {
                        previewText = cached.text
                    } else {
                        let collapsed = ClipboardRow.preview(item.text ?? "")
                        let display = collapsed.isEmpty && item.hasFormattedExtras ? L("空白表格") : collapsed
                        previewCache[item.id] = (item.fingerprint, display)
                        previewText = display
                    }
                case .files:
                    if let cached = previewCache[item.id], cached.fingerprint == item.fingerprint {
                        previewText = cached.text
                    } else {
                        let names = item.fileNames
                        let joined = names.count > 8
                            ? names.prefix(8).joined(separator: "、") + "…"
                            : names.joined(separator: "、")
                        previewCache[item.id] = (item.fingerprint, joined)
                        previewText = joined
                    }
                case .image:
                    previewText = ""
                }

                newDescriptors.append(RowDescriptor(
                    logicalIndex: index,
                    item: item,
                    groupTitle: title,
                    previewText: previewText,
                    matchedImageLine: nil,
                    needsSnippet: !item.isMasked && !contentSearchTerms.isEmpty && item.kind != .files
                ))
            }

            if previewCache.count > results.count * 2 + 64 {
                let ids = Set(results.map(\.id))
                previewCache = previewCache.filter { ids.contains($0.key) }
            }
            let cacheLimit = max(400, model.store.items.count * 2 + 64)
            if measuredHeights.count > cacheLimit || estimatedHeights.count > cacheLimit {
                measuredHeights.removeAll(keepingCapacity: true)
                estimatedHeights.removeAll(keepingCapacity: true)
            }
            descriptors = newDescriptors
        }

        // 搜索时仅在可见区域和预取区拆分正文与 OCR 行，离屏行沿用估高和原有锚点校正。
        private func prepareSnippet(atDisplay d: Int) {
            let i = logicalIndex(forDisplay: d)
            guard descriptors[i].needsSnippet else { return }
            descriptors[i].needsSnippet = false
            let item = descriptors[i].item
            if item.kind == .text {
                let snippet = TextHighlight.snippet(item.text ?? "", terms: contentSearchTerms,
                                                   maxLength: 260, leadIn: 24, includePinyin: true)
                if snippet.text.isEmpty && item.hasFormattedExtras {
                    descriptors[i].previewText = L("空白表格")
                } else {
                    descriptors[i].previewText = snippet.text
                    descriptors[i].previewSpans = snippet.spans
                }
            } else if let text = item.imageText {
                let lines = text.split(whereSeparator: \.isNewline)
                let line = lines.first {
                    !TextHighlight.ranges(in: String($0), terms: contentSearchTerms, includePinyin: true).isEmpty
                } ?? lines.first
                descriptors[i].matchedImageLine = line.map {
                    TextHighlight.centeredSnippet(String($0), terms: contentSearchTerms, maxLength: 260, includePinyin: true)
                }
            }
        }

        private func displayIndex(forLogical logicalIndex: Int) -> Int {
            opensAbove ? (descriptors.count - 1 - logicalIndex) : logicalIndex
        }

        private func logicalIndex(forDisplay displayIndex: Int) -> Int {
            opensAbove ? (descriptors.count - 1 - displayIndex) : displayIndex
        }

        private func descriptor(atDisplay displayIndex: Int) -> RowDescriptor {
            descriptors[logicalIndex(forDisplay: displayIndex)]
        }

        private func rowWidth(for viewportWidth: CGFloat) -> CGFloat {
            max(viewportWidth - Self.margin * 2, 1)
        }

        private func heightKey(for descriptor: RowDescriptor, rowWidth: CGFloat) -> RowHeightKey {
            RowHeightKey(
                id: descriptor.item.id,
                fingerprint: descriptor.item.fingerprint,
                note: descriptor.item.note,
                noteColor: descriptor.item.noteColor,
                isMasked: descriptor.item.isMasked,
                groupTitle: descriptor.groupTitle,
                isFirstRow: descriptor.logicalIndex == 0,
                matchedImageLine: descriptor.matchedImageLine,
                previewSnippet: contentSearchTerms.isEmpty ? nil : descriptor.previewText,
                widthTenths: Int((rowWidth * 10).rounded()),
                dynamicTypeSize: environment?.dynamicTypeSize ?? .large
            )
        }

        private func recomputeGeometry(viewportSize: CGSize, preserveBottom: Bool, anchor: ScrollAnchor? = nil) {
            guard let scrollView, let documentView else { return }
            isUpdatingLayout = true
            defer { isUpdatingLayout = false }

            let width = viewportSize.width
            let height = viewportSize.height
            let rWidth = rowWidth(for: width)
            let typeSize = environment?.dynamicTypeSize ?? .large
            let count = descriptors.count

            var newHeights = [CGFloat](repeating: 0, count: count)
            for d in 0..<count {
                let desc = descriptor(atDisplay: d)
                if desc.needsSnippet {
                    let lines: CGFloat = desc.item.kind == .text && (desc.item.text?.utf8.count ?? 0) > 64 ? 2 : 1
                    newHeights[d] = desc.item.kind == .image ? ClipboardRow.thumbnailSize(for: desc.item).height + 64 : 44 + lines * 17
                    continue
                }
                let key = heightKey(for: desc, rowWidth: rWidth)
                if let exact = measuredHeights[key] {
                    newHeights[d] = exact
                } else if let est = estimatedHeights[key] {
                    newHeights[d] = est
                } else {
                    let est = ClipboardRowHeightEstimator.estimateHeight(
                        descriptor: desc,
                        rowWidth: rWidth,
                        dynamicTypeSize: typeSize
                    )
                    estimatedHeights[key] = est
                    newHeights[d] = est
                }
            }
            heights = newHeights
            rebuildOffsets(viewportHeight: height)

            lastLayoutWidth = width
            lastLayoutHeight = height

            let clip = scrollView.contentView
            let oldOriginY = clip.bounds.origin.y
            documentView.frame = CGRect(x: 0, y: 0, width: width, height: documentHeight)

            let maxY = maxScrollOriginY(viewportHeight: height)
            let targetY: CGFloat
            if let anchor {
                let y = yOrigins[displayIndex(forLogical: anchor.index)] - anchor.offset
                targetY = min(max(y, 0), maxY)
            } else if preserveBottom {
                targetY = maxY
            } else {
                targetY = min(max(oldOriginY, 0), maxY)
            }
            if abs(clip.bounds.origin.y - targetY) > 0.5 {
                clip.scroll(to: CGPoint(x: 0, y: targetY))
                scrollView.reflectScrolledClipView(clip)
            }
        }

        private func rebuildOffsets(viewportHeight: CGFloat) {
            let count = heights.count
            guard count > 0 else {
                yOrigins = []
                totalContentHeight = 0
                topOffset = Self.margin
                documentHeight = viewportHeight
                return
            }

            var sum: CGFloat = 0
            for i in 0..<count {
                sum += heights[i]
                if i + 1 < count { sum += Self.rowSpacing }
            }
            totalContentHeight = sum

            let usableHeight = max(0, viewportHeight - Self.margin * 2)
            if sum < usableHeight {
                topOffset = opensAbove ? (viewportHeight - Self.margin - sum) : Self.margin
                documentHeight = viewportHeight
            } else {
                topOffset = Self.margin
                documentHeight = sum + Self.margin * 2
            }

            var origins = [CGFloat](repeating: 0, count: count)
            var y = topOffset
            for i in 0..<count {
                origins[i] = y
                y += heights[i] + Self.rowSpacing
            }
            yOrigins = origins
        }

        private func maxScrollOriginY(viewportHeight: CGFloat) -> CGFloat {
            max(0, documentHeight - viewportHeight)
        }

        private func nearestEdgeOriginY(viewportHeight: CGFloat) -> CGFloat {
            opensAbove ? maxScrollOriginY(viewportHeight: viewportHeight) : 0
        }

        private func isAtBottom(scrollView: ClipboardHistoryScrollView) -> Bool {
            let clip = scrollView.contentView
            let maxY = maxScrollOriginY(viewportHeight: clip.bounds.height)
            return clip.bounds.origin.y >= maxY - 2
        }

        // MARK: - 滚动定位

        private func snapToNearestEdgeAndMeasure() {
            guard let scrollView else { return }
            let clip = scrollView.contentView
            let viewportHeight = clip.bounds.height
            guard viewportHeight > 1 else { return }

            isUpdatingLayout = true
            let edgeY = nearestEdgeOriginY(viewportHeight: viewportHeight)
            clip.scroll(to: CGPoint(x: 0, y: edgeY))
            scrollView.reflectScrolledClipView(clip)
            isUpdatingLayout = false

            syncVisibleCells(forceRefreshPayloads: true)

            // 首屏实测行高可能修正 1–2pt，立刻补齐贴边位置。
            let settledEdgeY = nearestEdgeOriginY(viewportHeight: clip.bounds.height)
            if abs(clip.bounds.origin.y - settledEdgeY) > 0.5 {
                isUpdatingLayout = true
                clip.scroll(to: CGPoint(x: 0, y: settledEdgeY))
                scrollView.reflectScrolledClipView(clip)
                isUpdatingLayout = false
                syncVisibleCells(forceRefreshPayloads: false)
            }
            needsEdgeSnap = false
        }

        private func scrollSelectionIntoViewAndMeasure() {
            if selection == 0 {
                snapToNearestEdgeAndMeasure()
                return
            }
            _ = scrollSelectionIntoView()
            syncVisibleCells(forceRefreshPayloads: true)
            // 首次跳到未测量的行时，若实测行高略有变化，再补齐一次最小滚动确保整行可见。
            if scrollSelectionIntoView() {
                syncVisibleCells(forceRefreshPayloads: false)
            }
        }

        private func scrollSelectionIntoView() -> Bool {
            guard let scrollView, !descriptors.isEmpty else { return false }
            let clip = scrollView.contentView
            let viewportHeight = clip.bounds.height
            guard viewportHeight > 1 else { return false }

            guard descriptors.indices.contains(selection) else { return false }
            let d = displayIndex(forLogical: selection)
            guard heights.indices.contains(d), yOrigins.indices.contains(d) else { return false }

            let rowTop = yOrigins[d]
            let rowBottom = rowTop + heights[d]
            let visibleTop = clip.bounds.minY + Self.margin
            let visibleBottom = clip.bounds.maxY - Self.margin
            let maxY = maxScrollOriginY(viewportHeight: viewportHeight)

            var targetY = clip.bounds.origin.y
            if rowTop < visibleTop {
                targetY = rowTop - Self.margin
            } else if rowBottom > visibleBottom {
                targetY = rowBottom + Self.margin - viewportHeight
            }
            targetY = min(max(targetY, 0), maxY)
            if abs(targetY - clip.bounds.origin.y) > 0.5 {
                userHasScrolled = true
                needsEdgeSnap = false
                isUpdatingLayout = true
                clip.scroll(to: CGPoint(x: 0, y: targetY))
                scrollView.reflectScrolledClipView(clip)
                isUpdatingLayout = false
                return true
            }
            return false
        }

        // MARK: - 虚拟化与实测修正

        private func syncVisibleCells(forceRefreshPayloads: Bool, pass: Int = 0, anchor: ScrollAnchor? = nil) {
            guard let scrollView, let documentView else { return }
            let clip = scrollView.contentView
            let viewportSize = clip.bounds.size
            guard viewportSize.width > 1, viewportSize.height > 1 else { return }

            let count = descriptors.count
            guard count > 0, heights.count == count, yOrigins.count == count else {
                recycleAllCells()
                updateVisibleTracking(visibleRect: clip.bounds)
                return
            }

            let visibleRect = clip.bounds
            // 即使在触控板弹性越界期间，也保持边缘附近的行处于挂载状态，避免闪白或丢失锚点。
            let clampedMinY = min(max(visibleRect.minY, 0), maxScrollOriginY(viewportHeight: viewportSize.height))
            let clampedMaxY = clampedMinY + viewportSize.height
            // 搜索时只预热相邻一行，避免每次键入都对两侧整屏之外的内容做高亮和布局。
            let margin = contentSearchTerms.isEmpty ? Self.overscan : 84
            let overscanMinY = max(0, clampedMinY - margin)
            let overscanMaxY = min(documentHeight, clampedMaxY + margin)

            let activeRange = displayIndexRange(intersectingMinY: overscanMinY, maxY: overscanMaxY)
            if pass == 0 {
                let leading = opensAbove ? -activeRange.upperBound : activeRange.lowerBound
                if !forceRefreshPayloads, let previousLeadingRow {
                    let delta = leading - previousLeadingRow
                    if delta != 0 {
                        // 单向扫过只保留少量行。发生折返后按刚滑过的距离扩容，避免长列表持续创建宿主。
                        if rowTravel != 0 && delta.signum() != rowTravel.signum() {
                            recentLimit = max(recentLimit, min(Self.maxRecent, abs(rowTravel)))
                            rowTravel = 0
                        }
                        rowTravel += delta
                    }
                }
                previousLeadingRow = leading
            }

            // 1. 回收滑出缓冲区的单元。
            for existingIndex in Array(activeCells.keys) where !activeRange.contains(existingIndex) {
                guard let slot = activeCells.removeValue(forKey: existingIndex) else { continue }
                if !forceRefreshPayloads && slot.payload.item.kind == .text {
                    if let previous = recent.firstIndex(where: { $0.payload.item.id == slot.payload.item.id }) {
                        recycle(recent.remove(at: previous).view)
                    }
                    recent.append(slot)
                } else {
                    recycle(slot.view)
                }
            }

            // 2. 挂载新进入缓冲区的单元并按需测量真实高度。
            let rWidth = rowWidth(for: viewportSize.width)
            var measuredAdjustments: [(displayIndex: Int, oldOriginY: CGFloat, oldHeight: CGFloat, delta: CGFloat)] = []

            for d in activeRange {
                if !forceRefreshPayloads, let slot = activeCells[d], slot.payload.item.id == descriptor(atDisplay: d).item.id {
                    continue
                }
                prepareSnippet(atDisplay: d)
                let desc = descriptor(atDisplay: d)
                let key = heightKey(for: desc, rowWidth: rWidth)
                if activeCells[d] == nil, let i = recent.lastIndex(where: { $0.payload.item.id == desc.item.id }) {
                    activeCells[d] = recent.remove(at: i)
                }
                if let slot = activeCells[d] {
                    refreshCell(slot, atDisplay: d, measureHeight: measuredHeights[key] == nil)
                    if slot.view.isHidden { slot.view.isHidden = false }
                } else {
                    let payload = makePayload(for: desc, rowWidth: rWidth)
                    let view = dequeueCell(in: documentView)
                    view.rootView = ClipboardCellContainer(model: model, payload: payload)
                    if view.isHidden { view.isHidden = false }
                    let slot = CellSlot(view: view, payload: payload, heightKey: key)
                    activeCells[d] = slot

                    if measuredHeights[key] == nil {
                        view.frame = CGRect(x: Self.margin, y: yOrigins[d], width: rWidth, height: heights[d])
                        view.layoutSubtreeIfNeeded()
                        let measured = ceil(view.fittingSize.height)
                        if measured > 0, measured.isFinite {
                            measuredHeights[key] = measured
                        }
                    }
                }
                if let exact = measuredHeights[key], abs(exact - heights[d]) > 0.5 {
                    measuredAdjustments.append((d, yOrigins[d], heights[d], exact - heights[d]))
                }
            }

            while recent.count > recentLimit { recycle(recent.removeFirst().view) }
            // 同一轮立即改给别的行的宿主不必先隐藏再显示。
            for slot in recent.reversed() {
                if slot.view.isHidden { break }
                slot.view.isHidden = true
            }

            // 3. 若有实测高度偏差，一次性更新偏移并保持当前视口视觉锚点不动；若行高变矮露出了新行，补一轮挂载。
            if !measuredAdjustments.isEmpty {
                applyMeasuredAdjustments(measuredAdjustments, scrollView: scrollView, documentView: documentView, anchor: anchor)
                if pass == 0 {
                    let updatedRect = scrollView.contentView.bounds
                    let updatedMinY = min(max(updatedRect.minY, 0), maxScrollOriginY(viewportHeight: updatedRect.height))
                    let updatedRange = displayIndexRange(
                        intersectingMinY: max(0, updatedMinY - margin),
                        maxY: min(documentHeight, updatedMinY + updatedRect.height + margin)
                    )
                    if updatedRange != activeRange {
                        syncVisibleCells(forceRefreshPayloads: false, pass: 1, anchor: anchor)
                        return
                    }
                }
            }

            // 4. 对齐所有活跃单元的 frame（仅变更时赋值，避免触发重绘）。
            for (d, slot) in activeCells where d < yOrigins.count {
                let frame = CGRect(x: Self.margin, y: yOrigins[d], width: rWidth, height: heights[d])
                if slot.view.frame != frame {
                    slot.view.frame = frame
                }
            }

            // 5. 更新可见行集合与快速粘贴编号。
            updateVisibleTracking(visibleRect: scrollView.contentView.bounds)
        }

        private func applyMeasuredAdjustments(
            _ adjustments: [(displayIndex: Int, oldOriginY: CGFloat, oldHeight: CGFloat, delta: CGFloat)],
            scrollView: ClipboardHistoryScrollView,
            documentView: ClipboardHistoryDocumentView,
            anchor: ScrollAnchor?
        ) {
            let clip = scrollView.contentView
            let viewportHeight = clip.bounds.height
            let oldOriginY = clip.bounds.origin.y
            let oldMaxY = maxScrollOriginY(viewportHeight: viewportHeight)
            let wasAtBottom = opensAbove && oldOriginY >= oldMaxY - 1.5 && oldOriginY <= oldMaxY + 1.5
            let wasAtTop = oldOriginY >= -1.5 && oldOriginY <= 1.5
            let isOverscrolling = oldOriginY < -0.5 || oldOriginY > oldMaxY + 0.5

            var aboveDelta: CGFloat = 0
            let anchorIndex = anchor.map { displayIndex(forLogical: $0.index) }
            for adj in adjustments {
                heights[adj.displayIndex] = adj.oldHeight + adj.delta
                if anchorIndex.map({ adj.displayIndex < $0 }) ?? (adj.oldOriginY < oldOriginY + 0.5) {
                    aboveDelta += adj.delta
                }
            }

            rebuildOffsets(viewportHeight: viewportHeight)

            isUpdatingLayout = true
            defer { isUpdatingLayout = false }

            documentView.frame = CGRect(x: 0, y: 0, width: viewportSizeWidth(scrollView), height: documentHeight)
            let newMaxY = maxScrollOriginY(viewportHeight: viewportHeight)

            if !isOverscrolling {
                let targetY: CGFloat
                if wasAtBottom {
                    targetY = newMaxY
                } else if wasAtTop {
                    targetY = 0
                } else if abs(aboveDelta) > 0.5 {
                    targetY = min(max(oldOriginY + aboveDelta, 0), newMaxY)
                } else {
                    targetY = min(max(oldOriginY, 0), newMaxY)
                }
                if abs(clip.bounds.origin.y - targetY) > 0.5 {
                    clip.scroll(to: CGPoint(x: 0, y: targetY))
                    scrollView.reflectScrolledClipView(clip)
                }
            }
        }

        private func viewportSizeWidth(_ scrollView: ClipboardHistoryScrollView) -> CGFloat {
            scrollView.contentView.bounds.width
        }

        private func updateVisibleTracking(visibleRect: CGRect) {
            let count = descriptors.count
            var newVisible = Set<UUID>()

            if count > 0, heights.count == count, yOrigins.count == count {
                let range = displayIndexRange(intersectingMinY: visibleRect.minY, maxY: visibleRect.maxY)
                var bestFallback: (id: UUID, overlap: CGFloat)?
                for d in range {
                    let rowRect = CGRect(x: 0, y: yOrigins[d], width: 1, height: heights[d])
                    let overlap = visibleRect.intersection(CGRect(x: visibleRect.minX, y: rowRect.minY, width: max(visibleRect.width, 1), height: rowRect.height)).height
                    let id = descriptor(atDisplay: d).item.id
                    if rowRect.height > 0 && overlap >= rowRect.height / 2 {
                        newVisible.insert(id)
                    }
                    if overlap > (bestFallback?.overlap ?? 0) {
                        bestFallback = (id, overlap)
                    }
                }
                if newVisible.isEmpty, let fallback = bestFallback {
                    newVisible.insert(fallback.id)
                }
            }

            if newVisible != visibleIDs {
                visibleIDs = newVisible
                commitVisibleIDs()
            }

            if showsQuickPasteNumbers && !isDisabled {
                let oldMap = quickPasteMap
                recomputeQuickPasteMap()
                if quickPasteMap != oldMap {
                    for (displayIndex, slot) in activeCells {
                        let id = slot.payload.item.id
                        if oldMap[id] != quickPasteMap[id] {
                            refreshCell(slot, atDisplay: displayIndex, measureHeight: false)
                        }
                    }
                }
            } else if !quickPasteMap.isEmpty {
                quickPasteMap.removeAll(keepingCapacity: true)
            }
        }

        private func recomputeQuickPasteMap() {
            var newMap: [UUID: Int] = [:]
            var number = 1
            for index in activeCells.keys.map(logicalIndex(forDisplay:)).sorted() where descriptors.indices.contains(index) {
                let id = descriptors[index].item.id
                guard visibleIDs.contains(id) else { continue }
                newMap[id] = number
                number += 1
                if number > 9 { break }
            }
            quickPasteMap = newMap
        }

        private func commitVisibleIDs() {
            if isInSwiftUIUpdate {
                guard !pendingVisibleCommit else { return }
                pendingVisibleCommit = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.pendingVisibleCommit = false
                    self.model.updateVisibleRows(self.visibleIDs)
                }
            } else {
                model.updateVisibleRows(visibleIDs)
            }
        }

        // MARK: - 单元复用与更新

        private func clearRecent() {
            for slot in recent { recycle(slot.view) }
            recent.removeAll(keepingCapacity: true)
            recentLimit = 4
            previousLeadingRow = nil
            rowTravel = 0
        }

        private func dequeueCell(in documentView: NSView) -> NSHostingView<ClipboardCellContainer> {
            if recent.count > recentLimit { return recent.removeFirst().view }
            if let reused = reusePool.popLast() { return reused }
            let view = NSHostingView(rootView: ClipboardCellContainer(model: model, payload: nil))
            view.sizingOptions = []
            documentView.addSubview(view)
            return view
        }

        private func recycle(_ view: NSHostingView<ClipboardCellContainer>) {
            view.rootView = ClipboardCellContainer(model: model, payload: nil)
            if reusePool.count >= Self.maxReusePool {
                view.removeFromSuperview()
            } else {
                view.isHidden = true
                reusePool.append(view)
            }
        }

        private func recycleAllCells() {
            for slot in activeCells.values {
                recycle(slot.view)
            }
            activeCells.removeAll(keepingCapacity: true)
        }

        private func makePayload(for descriptor: RowDescriptor, rowWidth: CGFloat) -> CellPayload {
            let item = descriptor.item
            let quickActive = showsQuickPasteNumbers && !isDisabled
            let batchIndex = batchIDs.firstIndex(of: item.id).map { $0 + 1 }
            let badge = quickActive ? quickPasteMap[item.id] : batchIndex
            return CellPayload(
                item: item,
                previewText: descriptor.previewText,
                matchedImageLine: descriptor.matchedImageLine,
                groupTitle: descriptor.groupTitle,
                isFirstRow: descriptor.logicalIndex == 0,
                opensAbove: opensAbove,
                isSelected: descriptor.logicalIndex == selection,
                isHovered: hoveredID == item.id,
                badgeNumber: badge,
                badgeIsQuickPaste: quickActive,
                isBatchSelected: batchIndex != nil,
                clickAction: clickAction,
                showsRowButtons: showsRowButtons,
                // 不含备注、且高亮范围已知时，关键词改变但视觉结果相同的行不必重建。
                highlightTerms: descriptor.previewSpans != nil && item.note == nil ? [] : contentSearchTerms,
                previewSpans: descriptor.previewSpans,
                keepPlaceOnPaste: keepPlaceOnPaste,
                pastePlainByDefault: pastePlainByDefault,
                inGroupView: activeGroupID != nil,
                rowWidth: rowWidth,
                environment: environment ?? CellEnvironment(from: EnvironmentValues(), isEnabled: !isDisabled),
                timeEpoch: showToken
            )
        }

        private func refreshCell(_ slot: CellSlot, atDisplay displayIndex: Int, measureHeight: Bool) {
            guard let scrollView else { return }
            let rWidth = rowWidth(for: scrollView.contentView.bounds.width)
            let desc = descriptor(atDisplay: displayIndex)
            let newPayload = makePayload(for: desc, rowWidth: rWidth)
            let newKey = heightKey(for: desc, rowWidth: rWidth)
            if slot.payload != newPayload {
                slot.payload = newPayload
                slot.heightKey = newKey
                slot.view.rootView = ClipboardCellContainer(model: model, payload: newPayload)
            }
            if measureHeight, measuredHeights[newKey] == nil {
                slot.view.layoutSubtreeIfNeeded()
                let measured = ceil(slot.view.fittingSize.height)
                if measured > 0, measured.isFinite {
                    measuredHeights[newKey] = measured
                }
            }
        }

        // MARK: - 二分查找可见范围

        private func displayIndexRange(intersectingMinY minY: CGFloat, maxY: CGFloat) -> ClosedRange<Int> {
            let count = yOrigins.count
            guard count > 0 else { return 0...0 }

            // 找第一个 bottom > minY 的行。
            var lo = 0
            var hi = count - 1
            var first = count - 1
            while lo <= hi {
                let mid = (lo + hi) >> 1
                if yOrigins[mid] + heights[mid] > minY {
                    first = mid
                    hi = mid - 1
                } else {
                    lo = mid + 1
                }
            }

            // 找最后一个 top < maxY 的行。
            lo = first
            hi = count - 1
            var last = first
            while lo <= hi {
                let mid = (lo + hi) >> 1
                if yOrigins[mid] < maxY {
                    last = mid
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
            return first...max(first, last)
        }

        private func displayIndex(containingY y: CGFloat) -> Int? {
            let count = yOrigins.count
            guard count > 0 else { return nil }
            var lo = 0
            var hi = count - 1
            while lo <= hi {
                let mid = (lo + hi) >> 1
                let top = yOrigins[mid]
                let bottom = top + heights[mid]
                if y < top {
                    hi = mid - 1
                } else if y > bottom {
                    lo = mid + 1
                } else {
                    return mid
                }
            }
            return nil
        }
    }
}
