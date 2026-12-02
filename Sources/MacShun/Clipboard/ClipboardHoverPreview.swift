// SPDX-License-Identifier: MIT

import AppKit
import SwiftUI

/// 悬停预览浮窗：鼠标停在条目上短暂延时后弹出；移入浮窗可继续滚动阅读长文并拖选局部文字复制或粘贴。
@MainActor
final class ClipboardHoverPreview {
    private var pending: Task<Void, Never>?
    private var closeTask: Task<Void, Never>?
    private var panel: HoverPreviewPanel?
    private(set) var isPointerInside = false
    private(set) var selectedText: String?

    var isVisible: Bool { panel?.isVisible == true }

    func schedule(owner: NSPanel, content: @escaping () -> ClipboardHoverPayload?) {
        pending?.cancel()
        closeTask?.cancel()
        pending = Task { [weak self, weak owner] in
            try? await Task.sleep(for: .milliseconds(360))
            guard !Task.isCancelled, let self, let owner, owner.isVisible,
                  let area = owner.screen?.visibleFrame, let payload = content() else { return }
            let pointer = NSEvent.mouseLocation
            guard owner.frame.contains(pointer) || self.isPointerInside,
                  let frame = Self.frame(beside: owner.frame, pointerY: pointer.y, preferredSize: payload.preferredSize, in: area)
            else { return }

            self.selectedText = nil
            let card = ClipboardHoverCard(
                payload: payload,
                onSelectionChange: { [weak self] text in self?.selectedText = text }
            )
            if let existing = self.panel {
                existing.appearance = owner.effectiveAppearance
                if let host = existing.contentView as? NSHostingView<ClipboardHoverCard> {
                    host.rootView = card
                } else {
                    let host = NSHostingView(rootView: card)
                    host.sizingOptions = []
                    existing.contentView = host
                }
                existing.setFrame(frame, display: true)
                existing.orderFront(nil)
                return
            }

            let created = HoverPreviewPanel(contentRect: frame)
            created.level = owner.level
            created.appearance = owner.effectiveAppearance
            created.onMouseInsideChanged = { [weak self] inside in
                guard let self else { return }
                self.isPointerInside = inside
                if inside {
                    self.closeTask?.cancel()
                } else {
                    self.scheduleDismissIfOutside(owner: owner)
                }
            }
            let host = NSHostingView(rootView: card)
            host.sizingOptions = []
            created.contentView = host
            created.setFrame(frame, display: false)
            owner.addChildWindow(created, ordered: .above)
            created.orderFront(nil)
            self.panel = created
        }
    }

    /// 鼠标离开行时给短暂缓冲，方便移入浮窗阅读；若未移入浮窗则自动收起。
    func scheduleDismissIfOutside(owner: NSPanel?) {
        pending?.cancel()
        pending = nil
        closeTask?.cancel()
        closeTask = Task { [weak self, weak owner] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, let self else { return }
            let pointer = NSEvent.mouseLocation
            if self.isPointerInside, let panel = self.panel, panel.frame.contains(pointer) {
                return
            }
            if let owner, owner.isVisible, owner.frame.contains(pointer), let panel = self.panel, panel.frame.contains(pointer) {
                return
            }
            self.cancel()
        }
    }

    func cancel() {
        pending?.cancel()
        pending = nil
        closeTask?.cancel()
        closeTask = nil
        isPointerInside = false
        selectedText = nil
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            self.panel = nil
        }
    }

    static func frame(
        beside owner: CGRect,
        pointerY: CGFloat,
        preferredSize: CGSize = CGSize(width: 280, height: 168),
        in visible: CGRect
    ) -> CGRect? {
        let area = visible.insetBy(dx: 8, dy: 8)
        let gap: CGFloat = 8
        let right = area.maxX - owner.maxX - gap
        let left = owner.minX - area.minX - gap
        let maxW = min(max(preferredSize.width, 220), 380)
        let width = min(maxW, max(right, left))
        guard width >= 180, area.height > 0 else { return nil }
        let height = min(max(preferredSize.height, 96), min(320, area.height))
        let x = right >= width ? owner.maxX + gap : owner.minX - gap - width
        return WindowPlacement.fittedFrame(CGRect(x: x, y: pointerY - height / 2, width: width, height: height),
                                           in: area, centered: false)
    }
}

private final class HoverPreviewPanel: NSPanel {
    var onMouseInsideChanged: ((Bool) -> Void)?
    private var trackingView: HoverTrackingContentView?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = false
        isReleasedWhenClosed = false
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override var contentView: NSView? {
        didSet {
            installTracking()
        }
    }

    private func installTracking() {
        guard let contentView else { return }
        if let existing = trackingView {
            existing.removeFromSuperview()
            trackingView = nil
        }
        let overlay = HoverTrackingContentView(frame: contentView.bounds)
        overlay.autoresizingMask = [.width, .height]
        overlay.onInsideChanged = { [weak self] inside in
            self?.onMouseInsideChanged?(inside)
        }
        contentView.addSubview(overlay, positioned: .below, relativeTo: nil)
        trackingView = overlay
    }
}

private final class HoverTrackingContentView: NSView {
    var onInsideChanged: ((Bool) -> Void)?
    private var area: NSTrackingArea?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let next = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(next)
        area = next
    }

    override func mouseEntered(with event: NSEvent) { onInsideChanged?(true) }
    override func mouseExited(with event: NSEvent) { onInsideChanged?(false) }
}

struct ClipboardHoverPayload {
    let item: ClipboardItem
    let imageURL: URL?
    let cache: ClipboardImageCache
    let fileTextSnippet: String?

    var preferredSize: CGSize {
        if item.isMasked { return CGSize(width: 240, height: 96) }
        if item.colorInfo != nil { return CGSize(width: 260, height: 152) }
        switch item.kind {
        case .image:
            let w = CGFloat(max(item.imageWidth ?? 280, 1))
            let h = CGFloat(max(item.imageHeight ?? 200, 1))
            let scale = min(340 / w, 260 / h, 1)
            return CGSize(width: max(w * scale + 24, 220), height: max(h * scale + 36, 130))
        case .text:
            let text = item.text ?? ""
            let lines = text.prefix(2000).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            let estLines = min(max(lines.count + text.prefix(1200).count / 42, 3), 14)
            let width: CGFloat = text.count > 80 ? 340 : 280
            return CGSize(width: width, height: min(CGFloat(estLines) * 19 + 30, 290))
        case .files:
            if let snippet = fileTextSnippet, !snippet.isEmpty {
                return CGSize(width: 340, height: 260)
            }
            let rows = min(max(item.fileCount, 2), 8)
            return CGSize(width: 300, height: CGFloat(rows) * 20 + 36)
        }
    }

    /// 读取单个本地纯文本/代码文件开头片段（仅限 256 KB 以内的常见文本后缀）。
    static func readTextFileSnippet(for item: ClipboardItem) -> String? {
        guard item.kind == .files, !item.isPendingRemoteFiles,
              let urls = item.fileURLs, urls.count == 1,
              let url = urls.first, !url.hasDirectoryPath else { return nil }
        let ext = url.pathExtension.lowercased()
        let allowed: Set<String> = [
            "txt", "md", "markdown", "json", "yaml", "yml", "toml", "xml", "csv", "log", "ini", "conf",
            "swift", "py", "js", "ts", "tsx", "jsx", "c", "cc", "cpp", "h", "hpp", "rs", "go", "java",
            "kt", "rb", "php", "sh", "zsh", "bash", "sql", "html", "css", "scss", "env", "gitignore",
        ]
        guard allowed.contains(ext) else { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber, size.intValue > 0, size.intValue <= 512 * 1024,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 4096)) ?? Data()
        guard let str = String(data: head, encoding: .utf8), !str.isEmpty else { return nil }
        return str
    }
}

struct ClipboardHoverCard: View {
    let payload: ClipboardHoverPayload
    let onSelectionChange: (String?) -> Void

    var body: some View {
        Group {
            if payload.item.isMasked {
                VStack(spacing: 6) {
                    Image(systemName: "eye.slash")
                        .font(.system(size: 20))
                        .foregroundStyle(.secondary)
                    Text("••••••••")
                        .font(.system(size: 14, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text(L("内容已遮住"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let color = payload.item.colorInfo {
                VStack(alignment: .leading, spacing: 8) {
                    ClipboardColorSwatch(color: color, cornerRadius: 7)
                        .frame(height: 54)
                    ForEach(color.notations.prefix(3)) { n in
                        HStack(spacing: 6) {
                            Text(n.label).font(.caption).foregroundStyle(.secondary).frame(width: 34, alignment: .leading)
                            Text(n.value).font(.system(size: 12, design: .monospaced)).lineLimit(1)
                        }
                    }
                }
            } else {
                switch payload.item.kind {
                case .text:
                    let text = String((payload.item.text ?? "").prefix(6_000))
                    HoverSelectableText(text: text, onSelection: onSelectionChange)
                case .image:
                    VStack(spacing: 6) {
                        ClipboardImageView(url: payload.imageURL, cache: payload.cache)
                        if let w = payload.item.imageWidth, let h = payload.item.imageHeight {
                            Text(payload.item.isAnimatedImage ? L("动图 %@×%@", "\(w)", "\(h)") : L("图片 %@×%@", "\(w)", "\(h)"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                case .files:
                    if let snippet = payload.fileTextSnippet {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(payload.item.fileNames.first ?? "")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Divider().opacity(0.6)
                            HoverSelectableText(text: snippet, onSelection: onSelectionChange)
                        }
                    } else if payload.item.isImageFilesOnly, let first = payload.item.fileURLs?.first {
                        VStack(spacing: 6) {
                            ClipboardImageView(url: first, cache: payload.cache)
                            Text(payload.item.fileNames.prefix(3).joined(separator: "、"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    } else {
                        ScrollView {
                            Text(payload.item.fileNames.prefix(16).joined(separator: "\n"))
                                .font(.callout)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: payload.item.kind == .image ? .center : .topLeading)
        .padding(12)
        .background(VisualEffectBackground())
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        }
    }
}

private struct HoverSelectableText: NSViewRepresentable {
    let text: String
    let onSelection: (String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSelection: onSelection) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = ClipboardPreviewTextView()
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 0, height: 1)
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.delegate = context.coordinator
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.onSelection = onSelection
        guard let view = scroll.documentView as? ClipboardPreviewTextView, view.string != text else { return }
        context.coordinator.isUpdating = true
        view.string = text
        view.font = .systemFont(ofSize: 12.5)
        view.textColor = .labelColor
        view.setSelectedRange(NSRange(location: 0, length: 0))
        context.coordinator.isUpdating = false
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onSelection: (String?) -> Void
        var isUpdating = false
        init(onSelection: @escaping (String?) -> Void) { self.onSelection = onSelection }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isUpdating else { return }
            onSelection((notification.object as? ClipboardPreviewTextView)?.selectedText)
        }
    }
}
