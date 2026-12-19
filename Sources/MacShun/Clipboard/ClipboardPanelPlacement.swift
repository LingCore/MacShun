// SPDX-License-Identifier: MIT

import AppKit

struct ClipboardPanelPlacement {
    static let screenInset: CGFloat = 8
    private static let minimumHeight: CGFloat = 240

    let frame: CGRect
    let opensAbove: Bool

    init(frame: CGRect, opensAbove: Bool) {
        self.frame = frame
        self.opensAbove = opensAbove
    }

    init(
        anchor: CGRect,
        gap: CGFloat,
        visibleFrame: CGRect,
        panelSize: NSSize = ClipboardPanel.size,
        flipAbove: Bool = true
    ) {
        let area = visibleFrame.insetBy(dx: Self.screenInset, dy: Self.screenInset)
        let size = panelSize
        let below = anchor.minY - gap
        let above = anchor.maxY + gap
        let roomBelow = min(size.height, below - area.minY)
        let roomAbove = min(size.height, area.maxY - above)

        // 有足够空间时优先向下；允许翻转时底部空间不足则向上展开，否则保持向下并贴边避让。
        opensAbove = flipAbove && roomAbove > roomBelow
        let room = opensAbove ? roomAbove : (flipAbove ? roomBelow : min(size.height, area.height))
        let height = min(max(room, Self.minimumHeight), area.height)
        let width = min(size.width, area.width)
        let proposed = CGRect(x: anchor.minX, y: opensAbove ? above : below - height,
                              width: width, height: height)
        frame = WindowPlacement.fittedFrame(proposed, in: area, centered: false)
    }
}
