// SPDX-License-Identifier: MIT

import CoreGraphics

/// 只保存取景开始时的矩形。首项为长文档，另取最多两个不同位置的局部元素。
struct ScrollLandmarks {
    let indices: [Int]
    private let initial: [CGRect]
    private let scale: CGFloat

    init?(frames: [CGRect], area: CGRect, scale: CGFloat) {
        guard area.height > 0, scale.isFinite, scale > 0 else { return nil }
        let visible = frames.indices.filter {
            let rect = frames[$0]
            return rect.isFiniteRect && rect.intersects(area) && rect.width >= 24 && rect.height >= 18
        }
        guard let root = visible.max(by: { frames[$0].height < frames[$1].height }),
              frames[root].height >= area.height * 1.5, frames[root].width >= area.width * 0.45 else { return nil }
        var selected = [root]
        for i in visible where frames[i].height <= area.height * 1.2 {
            guard selected.dropFirst().allSatisfy({ abs(frames[$0].midY - frames[i].midY) >= area.height * 0.2 }) else { continue }
            selected.append(i)
            if selected.count == 3 { break }
        }
        guard selected.count >= 2 else { return nil }
        self.indices = selected
        self.initial = selected.map { frames[$0] }
        self.scale = scale
    }

    /// 文档与至少一个独立元素必须同向等距移动。位置变化不一致时不参与拼接。
    func offset(_ current: [CGRect?]) -> Int? {
        guard current.count == initial.count else { return nil }
        var distance: CGFloat?
        for i in initial.indices {
            guard let rect = current[i], rect.isFiniteRect,
                  abs(rect.minX - initial[i].minX) <= 1, abs(rect.width - initial[i].width) <= 1,
                  i == 0 || abs(rect.height - initial[i].height) <= 1 else {
                if i == 0 { return nil }
                continue
            }
            let delta = (initial[i].minY - rect.minY) * scale
            guard abs(delta) <= CGFloat(ScrollStitcher.heightLimit) else { return nil }
            if let distance {
                if abs(distance - delta) <= 1 { return Int(distance.rounded()) }
            } else { distance = delta }
        }
        return nil
    }
}

private extension CGRect {
    var isFiniteRect: Bool {
        !isEmpty && !isInfinite && minX.isFinite && minY.isFinite && width.isFinite && height.isFinite
    }
}
