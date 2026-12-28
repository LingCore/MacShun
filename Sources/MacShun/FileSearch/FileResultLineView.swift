// SPDX-License-Identifier: MIT

import AppKit

/// 文件列表中复用的文字区。图标、选择、悬停和鼠标操作仍由外层结果行负责。
final class FileResultLineView: NSView {
    enum Layout: Equatable {
        case stacked(truncateHead: Bool)
        case columns(modified: String?, size: String?)
    }

    private(set) var title = NSAttributedString()
    private var highlights: [NSRange] = []
    private var highlightColor = NSColor.labelColor
    private var folder = ""
    private var arrangement: Layout = .stacked(truncateHead: true)

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private static let titleFont = NSFont.systemFont(ofSize: 14)
    private static let titleHighlightFont = NSFont.systemFont(ofSize: 14, weight: .semibold)
    private static let captionFont = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .caption1).pointSize)
    private static let pathFont = NSFont.systemFont(ofSize: 11)
    private static let pathHeight = ceil(pathFont.ascender - pathFont.descender)
    private static let titleHeight = ceil(titleFont.ascender - titleFont.descender)
    private static let captionHeight = ceil(captionFont.ascender - captionFont.descender)
    private static let titleAttributes: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        return [.font: titleFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
    }()

    private static func caption(numeric: Bool, alignment: NSTextAlignment = .left) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        paragraph.alignment = alignment
        return [.font: numeric ? NSFont.monospacedDigitSystemFont(ofSize: captionFont.pointSize, weight: .regular) : captionFont,
                .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph]
    }

    private static func pathStyle(_ mode: NSLineBreakMode) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = mode
        return [.font: pathFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style]
    }

    private static let fullPath = pathStyle(.byTruncatingHead)
    private static let distinctPath = pathStyle(.byTruncatingTail)
    private static let folderAttributes = caption(numeric: false)
    private static let dateAttributes = caption(numeric: true)
    private static let sizeAttributes = caption(numeric: true, alignment: .right)

    /// 预热 CoreText 中英文字体与高亮字重回退表，消除冷启动首屏行绘制时的字体加载毛刺。
    static func warmTextEngine() {
        let probe = "\u{4E2D}\u{6587} sample-2026.pdf"
        let sample = NSMutableAttributedString(string: probe, attributes: titleAttributes)
        sample.addAttributes([.font: titleHighlightFont], range: NSRange(location: 0, length: 2))
        _ = sample.boundingRect(with: NSSize(width: 400, height: 40), options: [.usesLineFragmentOrigin])
        _ = ("~/Documents" as NSString).boundingRect(with: NSSize(width: 200, height: 20), options: [], attributes: folderAttributes)
        _ = ("2026/01/01 12:00" as NSString).boundingRect(with: NSSize(width: 200, height: 20), options: [], attributes: dateAttributes)
    }

    func update(name: String, highlights: [NSRange], color: NSColor, folder: String, layout: Layout) {
        let titleChanged = !title.string.utf8.elementsEqual(name.utf8) || self.highlights != highlights || highlightColor != color
        guard titleChanged || self.folder != folder || arrangement != layout else { return }
        if titleChanged {
            self.highlights = highlights
            highlightColor = color
            let text = NSMutableAttributedString(string: name, attributes: Self.titleAttributes)
            for range in highlights {
                text.addAttributes([.foregroundColor: color, .font: Self.titleHighlightFont],
                                   range: range)
            }
            title = text
        }
        self.folder = folder
        arrangement = layout
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // 按字体行高居中，底部留出回退字体的下伸空间。
        func textRect(x: CGFloat, width: CGFloat, height: CGFloat) -> NSRect {
            NSRect(x: x, y: bounds.midY - height / 2, width: width, height: height + 2)
        }
        if case .stacked(let truncateHead) = arrangement {
            let gap: CGFloat = 2
            let top = bounds.midY - (Self.titleHeight + gap + Self.pathHeight) / 2
            let nameRect = NSRect(x: bounds.minX, y: top, width: bounds.width, height: Self.titleHeight + 2)
            let pathRect = NSRect(x: bounds.minX, y: top + Self.titleHeight + gap, width: bounds.width, height: Self.pathHeight + 2)
            title.draw(in: nameRect)
            (folder as NSString).draw(in: pathRect, withAttributes: truncateHead ? Self.fullPath : Self.distinctPath)
            return
        }

        // 从右向左排，与列标题共用列宽和间距。窗口缩放时只有名称列伸缩。
        guard case .columns(let modified, let size) = arrangement else { return }
        var right = bounds.maxX
        func drawColumn(_ value: String, width: CGFloat, attributes: [NSAttributedString.Key: Any]) {
            right -= width
            let rect = textRect(x: right, width: width, height: Self.captionHeight)
            (value as NSString).draw(in: rect, withAttributes: attributes)
            right -= FileSearchRowStyle.spacing
        }
        if let size { drawColumn(size, width: FileResultColumns.sizeWidth, attributes: Self.sizeAttributes) }
        if let modified { drawColumn(modified, width: FileResultColumns.dateWidth, attributes: Self.dateAttributes) }
        drawColumn(folder, width: FileResultColumns.folderWidth, attributes: Self.folderAttributes)
        // 同普通行的 Spacer，两侧各有一段间距。
        let width = max(0, right - FileSearchRowStyle.spacing - bounds.minX)
        title.draw(in: textRect(x: bounds.minX, width: width, height: Self.titleHeight))
    }
}
