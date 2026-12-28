// SPDX-License-Identifier: MIT

import AppKit

/// 展开列表中复用的文字区。图标、选择、悬停和鼠标操作仍由外层结果行负责。
final class FileResultLineView: NSView {
    private(set) var title = NSAttributedString()
    private var highlights: [NSRange] = []
    private var highlightColor = NSColor.labelColor
    private var folder = ""
    private var modified: String?
    private var size: String?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private static let titleFont = NSFont.systemFont(ofSize: 14)
    private static let captionFont = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .caption1).pointSize)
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

    private static let folderAttributes = caption(numeric: false)
    private static let dateAttributes = caption(numeric: true)
    private static let sizeAttributes = caption(numeric: true, alignment: .right)

    func update(name: String, highlights: [NSRange], color: NSColor, folder: String, modified: String?, size: String?) {
        let titleChanged = !title.string.utf8.elementsEqual(name.utf8) || self.highlights != highlights || highlightColor != color
        guard titleChanged || self.folder != folder || self.modified != modified || self.size != size else { return }
        if titleChanged {
            self.highlights = highlights
            highlightColor = color
            let text = NSMutableAttributedString(string: name, attributes: Self.titleAttributes)
            for range in highlights {
                text.addAttributes([.foregroundColor: color, .font: NSFont.systemFont(ofSize: Self.titleFont.pointSize, weight: .semibold)],
                                   range: range)
            }
            title = text
        }
        self.folder = folder
        self.modified = modified
        self.size = size
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // 从右向左排，与列标题共用列宽和间距。窗口缩放时只有名称列伸缩。
        // 按字体行高居中，底部留出回退字体的下伸空间。
        func textRect(x: CGFloat, width: CGFloat, height: CGFloat) -> NSRect {
            NSRect(x: x, y: bounds.midY - height / 2, width: width, height: height + 2)
        }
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
