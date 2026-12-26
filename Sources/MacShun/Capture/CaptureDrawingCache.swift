// SPDX-License-Identifier: MIT

import CoreGraphics

/// 连续采样只会修改末端的直线和相邻二次曲线。用控制点包围盒索引已经定形的段，
/// 回穿旧笔迹时也把相交段加入同一次 stroke，避免半透明荧光笔在交叉处加深。
struct CaptureStrokePreview {
    private static let stride = 32
    private var blocks: [CGRect] = []
    private var indexed = 0

    mutating func path(for points: [CGPoint], intersecting rect: CGRect) -> CGPath? {
        if indexed > points.count - 2 { self = Self() }
        guard points.count > Self.stride else { return nil }
        let last = points.count - 1
        func middle(_ i: Int) -> CGPoint {
            CGPoint(x: (points[i].x + points[i + 1].x) / 2, y: (points[i].y + points[i + 1].y) / 2)
        }
        // 第 i 段受 i-1、i、i+1 三个点约束。最后一小段直接画到最新点。
        while indexed < last - 1 {
            let i = indexed + 1
            if indexed.isMultiple(of: Self.stride) {
                blocks.append(CaptureImage.rect(from: points[i - 1], to: points[i]))
            }
            let b = blocks.count - 1
            blocks[b] = blocks[b].union(CGRect(origin: points[i + 1], size: .zero))
            indexed += 1
        }
        let path = CGMutablePath()
        var connected = false
        for (block, bounds) in blocks.enumerated() {
            guard bounds.intersects(rect) else { connected = false; continue }
            let first = block * Self.stride + 1
            if !connected { path.move(to: first == 1 ? points[0] : middle(first - 1)) }
            for i in first..<min(first + Self.stride, last) {
                path.addQuadCurve(to: middle(i), control: points[i])
            }
            connected = true
        }
        if !connected { path.move(to: middle(last - 1)) }
        path.addLine(to: points[last])
        return path
    }
}

/// 仅在拖动标注期间复用已完成标注的透明位图。导出始终从原始标注重新绘制。
struct CaptureDrawingCache {
    let rect: CGRect
    let scale: CGFloat
    let image: CGImage

    init?(rect: CGRect, scale: CGFloat, marks: [CaptureMark], excluding: Int?, photo: CaptureImage) {
        guard !rect.isEmpty, scale > 0 else { return nil }
        let w = Int(ceil(rect.width * scale)), h = Int(ceil(rect.height * scale))
        // 超长画布仅缓存可见部分，超过 40 MiB 则沿用直接绘制。
        guard w > 0, h > 0, w <= 10 * 1024 * 1024 / h,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.displayP3)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -rect.minX, y: -rect.minY)
        for (index, mark) in marks.enumerated() where index != excluding && mark.kind != .spotlight {
            if mark.selectionBounds.intersects(rect) { mark.draw(in: ctx, backdrop: photo) }
        }
        guard let image = ctx.makeImage() else { return nil }
        self.image = image
        self.rect = rect
        self.scale = scale
    }
}
