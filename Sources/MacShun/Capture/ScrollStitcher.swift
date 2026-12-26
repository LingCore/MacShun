// SPDX-License-Identifier: MIT

import CoreGraphics
import Foundation

/// 纵向滚动拼接。保留连续画布和最近定位成功的视口。只在越过画布边缘时写入像素。
struct ScrollStitcher {
    enum Progress: Equatable { case appended, refreshed, unchanged, backtracked, noOverlap, limit }
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    static let pixelLimit = 32_000_000
    static let heightLimit = 30_000
    static let minimumSide = 32

    private struct Frame {
        let width: Int
        let height: Int
        let pixels: Data
        /// 每行拆成 12 段，每段采 8 个亮度样本。固定侧栏与滚动正文可以分别参与匹配。
        let rows: [UInt8]
        static let bands = 12, samples = 8
        static let stride = bands * samples

        init?(_ image: CGImage) {
            let w = image.width, h = image.height
            guard w >= minimumSide, h >= minimumSide, w <= pixelLimit / h, h <= heightLimit else { return nil }
            var data = Data(count: w * h * 4)
            var signature = [UInt8](repeating: 0, count: h * Self.stride)
            let ok = data.withUnsafeMutableBytes { raw -> Bool in
                guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w * 4, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                ctx.setBlendMode(.copy)
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                let px = raw.bindMemory(to: UInt8.self)
                for y in 0..<h {
                    for s in 0..<Self.stride {
                        // 忽略最外缘的滚动条；保留靠左排版的文件名或聊天文字。
                        let x = min(w - 1, (2 * s + 1) * w / (2 * Self.stride))
                        let i = (y * w + x) * 4
                        signature[y * Self.stride + s] = UInt8((Int(px[i]) * 3 + Int(px[i + 1]) * 6 + Int(px[i + 2])) / 10)
                    }
                }
                return true
            }
            guard ok else { return nil }
            width = w
            height = h
            pixels = data
            rows = signature
        }
    }

    private struct Anchor {
        let row: Int, column: Int
    }

    /// 只建议裁掉边缘的静止文字。要求多帧确认，正文一侧留一列采样余量。
    private struct Sidebar {
        private var confirmations = 0
        private var inset = 0
        var pixels: Int { confirmations >= 2 ? inset : 0 }

        mutating func observe(_ frame: Frame, after previous: Frame, right: Bool) {
            let count = Frame.stride
            var stationary = 0
            for column in 0..<(count / 3) {
                let x = right ? count - 1 - column : column
                var changed = 0, edges = 0, fixed = 0
                for y in stride(from: frame.height / 5, to: frame.height * 4 / 5, by: max(1, frame.height / 480)) {
                    let i = y * count + x
                    let delta = abs(Int(previous.rows[i]) - Int(frame.rows[i]))
                    if delta > 12 { changed += 1 }
                    if abs(Int(previous.rows[i]) - Int(previous.rows[i - count])) > 14 {
                        edges += 1
                        if delta <= 10 { fixed += 1 }
                    }
                }
                if edges >= 6 && fixed * 10 >= edges * 7 {
                    stationary += 1
                } else if changed >= 8 {
                    guard stationary >= 4, column >= 7 else { return }
                    let margin = min(frame.width / 4, (column - 1) * frame.width / count)
                    inset = confirmations == 0 ? margin : min(inset, margin)
                    confirmations += 1
                    return
                }
            }
        }
    }

    private var left = Sidebar(), right = Sidebar()
    var bodyColumns: Range<Int>? {
        guard left.pixels + right.pixels > 0 else { return nil }
        return left.pixels..<(width - right.pixels)
    }

    private var reference: Int?
    // 位置数据短暂缺失时仅用于否决明显矛盾的候选，不用推算值引导拼接。
    private var estimatedReference: Int?
    private var previous: Frame
    private var priorRows: [UInt8] = []
    private var keyRows: [UInt8]
    private var keyPosition = 0
    private var canvasRows: [UInt8]
    private var grewUp = false
    private(set) var lastShift = 0
    private var misses = 0
    private var canvas: Data
    private var headroom = 0
    private var position = 0
    private let maximumHeight: Int
    let width: Int
    private(set) var height: Int

    init?(_ image: CGImage, maximumHeight: Int = heightLimit, reference: Int? = nil) {
        guard let frame = Frame(image) else { return nil }
        self.reference = reference
        estimatedReference = reference
        previous = frame
        canvas = frame.pixels
        keyRows = frame.rows
        canvasRows = frame.rows
        width = frame.width
        height = frame.height
        self.maximumHeight = min(maximumHeight, Self.heightLimit, Self.pixelLimit / width)
        guard height <= self.maximumHeight else { return nil }
    }

    private func distance(_ a: [UInt8], _ ai: Int, _ b: [UInt8], _ bi: Int) -> Int {
        var total = 0
        for i in 0..<Frame.samples { total += abs(Int(a[ai + i]) - Int(b[bi + i])) }
        return total
    }

    /// 只在相邻帧发生变化且纵向有细节的区域找特征，静止的表头、页脚和大片空白不投票。
    private func anchors(in frame: Frame, distributed: Bool = false) -> [Anchor] {
        var result: [Anchor] = []
        let step = max(2, frame.height / 48)
        for top in stride(from: 1, to: frame.height - 1, by: step) {
            // 首次匹配失败时分区取样，避免动画或高对比度侧栏占据整行的投票。
            let span = distributed ? Frame.bands / 4 : Frame.bands
            for left in stride(from: 0, to: Frame.bands, by: span) {
                var best = distributed ? 96 : 24
                var winner: Anchor?
                for y in top..<min(top + step, frame.height - 1) {
                    for band in left..<(left + span) {
                        let col = band * Frame.samples, i = y * Frame.stride + col
                        let change = distance(frame.rows, i, previous.rows, i)
                        guard change > best else { continue }
                        if distributed {
                            // 留白边缘容易与别处的空白误合，优先取有纹理的一侧。
                            let sample = frame.rows[i..<(i + Frame.samples)]
                            guard Int(sample.max()!) - Int(sample.min()!) > 24 else { continue }
                        }
                        let edge = max(distance(frame.rows, i, frame.rows, i - Frame.stride),
                                       distance(frame.rows, i, frame.rows, i + Frame.stride))
                        let score = min(change, edge * 3)
                        if score > best {
                            best = score
                            winner = Anchor(row: y, column: col)
                        }
                    }
                }
                if let winner { result.append(winner) }
            }
        }
        return result
    }

    /// 在正反两个方向一起找位移。同样可信的多个周期（如重复表格）宁可等下一帧。
    private func alignment(_ frame: Frame, _ anchors: [Anchor], distributed: Bool = false) -> (shift: Int, seam: Int)? {
        // 两轮必须搜索相同范围，避免把跨过一个重复周期的大步下滚误判成小步上滚。
        let h = frame.height, maxShift = h - max(16, h / 10)
        let tolerance = distributed ? 96 : 48
        let weight = distributed ? 128 : 64
        // 同位置连续不变的上下边界往往是固定栏。旧帧落在这些区域的样本
        // 不能作反证（内容被遮挡），也不能用作拼接点（容易把固定栏拼进正文）。
        var top = 0, bottom = h
        func stationary(_ row: Int) -> Bool {
            let offset = row * Frame.stride
            if distributed {
                for i in offset..<(offset + Frame.stride) where abs(Int(frame.rows[i]) - Int(previous.rows[i])) > 12 {
                    return false
                }
                return true
            }
            return frame.rows[offset..<(offset + Frame.stride)].elementsEqual(previous.rows[offset..<(offset + Frame.stride)])
        }
        while top < h / 3 && stationary(top) { top += 1 }
        while bottom > h - h / 3 && stationary(bottom - 1) { bottom -= 1 }
        var candidates: [(shift: Int, quality: Double)] = []
        var sparseShifts: [Int] = []
        for shift in -maxShift...maxShift where shift != 0 {
            var total = 0, matches = 0, agreement = 0, first = h, last = 0
            for a in anchors {
                let old = a.row + shift
                guard old >= top, old < bottom else { continue }
                total += 1
                let delta = distance(frame.rows, a.row * Frame.stride + a.column,
                                     previous.rows, old * Frame.stride + a.column)
                if delta <= tolerance {
                    matches += 1
                    agreement += weight - delta
                    first = min(first, a.row)
                    last = max(last, a.row)
                }
            }
            let enough = distributed ? matches >= 10 && matches * 100 >= total * 55
                                     : matches >= 4 && matches * 5 >= total * 4
            if enough, last - first >= min(28, h / 5) {
                candidates.append((shift, Double(agreement) / Double(total * weight)))
            } else if !distributed, matches >= 2, matches == total, agreement >= matches * 56 {
                // 大片留白的重叠区可能只剩一行字。保留特征一致的位移，交给像素复核。
                sparseShifts.append(shift)
            }
        }
        let shift: Int
        if let strongest = candidates.map(\.quality).max() {
            let shifts = candidates.filter { $0.quality > strongest - 0.12 }.map(\.shift)
            guard shifts.count < 100 else { return nil }
            if shifts.count == 1 {
                shift = shifts[0]
            } else {
                // 等高的文件行可能只有末尾几位数字不同。用原尺寸的变化像素区分候选位移。
                guard let verified = verify(shifts, frame: frame, anchors: anchors) else { return nil }
                shift = verified
            }
        } else {
            // 重复的短文本行可以在不同位置对齐，只接受唯一的稀疏候选。
            guard sparseShifts.count == 1,
                  let verified = verify(sparseShifts, frame: frame, anchors: anchors, sparse: true) else { return nil }
            shift = verified
        }

        let matchingRows = anchors.compactMap { a -> Int? in
            let old = a.row + shift
            guard old >= top, old < bottom,
                  distance(frame.rows, a.row * Frame.stride + a.column,
                           previous.rows, old * Frame.stride + a.column) <= tolerance else { return nil }
            return a.row
        }
        let sorted = matchingRows.sorted()
        return (shift, sorted[sorted.count / 2])
    }

    /// 网页顶栏和目录可能先随正文滚动几像素再吸附。单独核对中央半屏，
    /// 用相邻两行的变化定位，在重叠区复核，避免把侧栏的位移当成正文位移。
    private func documentMatch(_ frame: Frame) -> (shift: Int, seam: Int)? {
        let h = frame.height
        let span = Frame.stride / 2
        func center(_ y: Int) -> Range<Int> {
            let start = y * Frame.stride + span / 2
            return start..<(start + span)
        }
        func signatures(_ frame: Frame) -> [Int] {
            (0..<h).map { y in
                frame.rows[center(y)].reduce(0) { $0 &* 31 &+ Int($1) }
            }
        }
        let old = signatures(previous), new = signatures(frame)
        var index = [Int: [Int]]()
        for y in 1..<h where old[y] != old[y - 1] {
            if (index[old[y]]?.count ?? 0) < 8 { index[old[y], default: []].append(y) }
        }
        var shifts = Set<Int>()
        let maxShift = h - max(16, h / 10)
        for y in 1..<h where new[y] != new[y - 1] {
            // 跳过高频重复行，限制长表格的复核成本。
            guard let positions = index[new[y]], positions.count < 8 else { continue }
            for p in positions where p != y && abs(p - y) <= maxShift && old[p - 1] == new[y - 1] {
                shifts.insert(p - y)
                if shifts.count > 64 { return nil }
            }
        }
        var header = 0, footer = 0
        while header < h / 4 && old[header] == new[header] { header += 1 }
        while footer < h / 4 && old[h - 1 - footer] == new[h - 1 - footer] { footer += 1 }
        var result: (shift: Int, seam: Int)?
        for shift in shifts {
            let lo = max(0, -shift), hi = min(h, h - shift)
            let overlap = hi - lo
            var matched = 0, edges = [Int]()
            for y in lo..<hi where new[y] == old[y + shift] {
                matched += 1
                if y > lo && new[y] != new[y - 1] && new[y - 1] == old[y + shift - 1] {
                    edges.append(y)
                }
            }
            guard matched >= max(16, (overlap - footer) / 3), overlap - matched <= max(h / 6, footer + h / 80),
                  let first = edges.first, let last = edges.last,
                  max(last, last + shift) >= h / 4, min(first, first + shift) < 3 * h / 4 else { continue }
            let seam = edges[edges.count / 2]
            if edges.count < 12 {
                // 中央只有分隔线或等距代码时，同时核对两侧；固定栏保持原位也视为一致。
                let radius = min(12, h / 30)
                if edges.count < 3 {
                    guard edges.count == 1, seam - radius >= lo, seam + radius <= hi,
                          new[seam - radius] != new[seam + radius - 1] else { continue }
                }
                let start = lo + header, end = hi - footer
                guard end - start >= 16 else { continue }
                var mismatches = 0
                for y in start..<end {
                    let offset = y * Frame.stride
                    for i in offset..<(offset + Frame.stride) {
                        let value = Int(frame.rows[i])
                        if abs(value - Int(previous.rows[i])) > 16 &&
                            abs(value - Int(previous.rows[i + shift * Frame.stride])) > 16 {
                            mismatches += 1
                            break
                        }
                    }
                }
                guard mismatches * (edges.count == 1 ? 3 : 4) <= end - start else { continue }
            }
            guard frame.rows[center(seam)].elementsEqual(previous.rows[center(seam + shift)]) else { continue }
            // 重复内容存在多个解时，留给原有的分区和像素匹配。
            guard result == nil else { return nil }
            result = (shift, seam)
        }
        return result
    }

    /// 图片刚填入占位区时，整行和高对比度锚点可能一起失效。只用同一列内唯一、
    /// 相邻两行完全相同的局部边缘投票。新图片不参与，不能仅靠一条横线接图。
    private func stableMatch(_ frame: Frame) -> (shift: Int, seam: Int)? {
        let h = frame.height, step = Frame.stride
        let maxShift = h - max(16, h / 10)
        var votes = [Int](repeating: 0, count: 2 * h)
        var bands = [Int](repeating: 0, count: 2 * h)
        var hits = [(index: Int, row: Int)]()
        for band in 0..<Frame.bands {
            let column = band * Frame.samples
            func key(_ rows: [UInt8], _ y: Int) -> Int? {
                let start = y * step + column
                var edge = 0, code = 0
                for i in start..<(start + Frame.samples) {
                    let value = Int(rows[i]), above = Int(rows[i - step])
                    edge += abs(value - above)
                    code = code &* 31 &+ (value | (above << 8))
                }
                return edge >= 32 ? code : nil
            }
            var index = [Int: Int]()
            for y in 1..<h {
                if let k = key(previous.rows, y) { index[k] = index[k] == nil ? y : -1 }
            }
            for y in 1..<h {
                guard let k = key(frame.rows, y), let p = index[k], p > 0, p != y, abs(p - y) <= maxShift else { continue }
                let a = y * step + column, b = p * step + column
                guard frame.rows[a..<(a + Frame.samples)].elementsEqual(previous.rows[b..<(b + Frame.samples)]),
                      frame.rows[(a - step)..<(a - step + Frame.samples)].elementsEqual(
                        previous.rows[(b - step)..<(b - step + Frame.samples)]) else { continue }
                let i = p - y + h
                votes[i] += 1
                bands[i] |= 1 << band
                hits.append((i, y))
            }
        }
        guard let best = votes.indices.max(by: { votes[$0] < votes[$1] }),
              votes[best] >= 16, bands[best].nonzeroBitCount >= 2 else { return nil }
        for i in votes.indices where i != best && votes[i] >= 4 {
            if votes[i] * 3 >= votes[best] || (bands[i].nonzeroBitCount >= 6 && votes[i] >= 24) { return nil }
        }
        let rows = hits.compactMap { $0.index == best ? $0.row : nil }.sorted()
        guard let first = rows.first, let last = rows.last, last - first >= min(24, h / 6) else { return nil }
        let shift = best - h
        // 侧栏单独移动不足以证明正文也滚了。若中央没有命中，必须能确认空白已填入图片。
        let mask = bands[best]
        let span = Int.bitWidth - mask.leadingZeroBitCount - mask.trailingZeroBitCount
        let acrossBody = span >= Frame.bands / 3 && (mask >> 3) & 0b111111 != 0
        guard acrossBody || fillsPlaceholder(frame, shift: shift, rows: (first - 1)..<(last + 1)) else { return nil }
        // 取最靠近重叠区外沿的已核对行，避免在接缝前留下半张占位图。
        return (shift, shift > 0 ? first - 1 : last + 1)
    }

    /// 渐显图片和视频中，整行颜色可能变了，但边缘的位置和明暗方向还在。
    /// 每列只保留局部极值，跳过纹理过密的列，限制失配时的计算量。
    private func edgeMatch(_ frame: Frame) -> (shift: Int, seam: Int)? {
        let h = frame.height, step = Frame.stride
        let limit = h - max(16, h / 10)
        var votes = [Int](repeating: 0, count: 2 * h)
        var first = [Int](repeating: h, count: 2 * h)
        var last = [Int](repeating: 0, count: 2 * h)
        var bands = [Int](repeating: 0, count: 2 * h)
        func edges(_ rows: [UInt8], _ x: Int) -> [Int] {
            var result = [Int]()
            for y in 2..<(h - 2) {
                let i = y * step + x
                let diff = abs(Int(rows[i]) - Int(rows[i - step]))
                if diff >= 5, diff > abs(Int(rows[i - step]) - Int(rows[i - 2 * step])),
                   diff >= abs(Int(rows[i + step]) - Int(rows[i])) {
                    result.append(y)
                    if result.count > 96 { return [] }
                }
            }
            return result
        }
        let old = previous.rows, new = frame.rows
        for x in 1..<(step - 1) {
            let candidates = edges(old, x)
            guard !candidates.isEmpty else { continue }
            for y in edges(new, x) {
                let n = y * step + x
                let delta = Int(new[n]) - Int(new[n - step])
                let still = Int(old[n]) - Int(old[n - step])
                if abs(delta - still) <= max(2, abs(still) / 6),
                   abs(Int(old[n]) - Int(new[n])) <= 12 { continue }
                for p in candidates where p != y && abs(p - y) <= limit {
                    let o = p * step + x
                    let prior = Int(old[o]) - Int(old[o - step])
                    guard abs(delta - prior) <= max(2, abs(prior) / 6),
                          abs(Int(old[o]) - Int(new[n])) <= 12,
                          abs(Int(old[o + step]) - Int(new[n + step])) <= 12,
                          abs(Int(old[o - 2 * step]) - Int(new[n - 2 * step])) <= 12 else { continue }
                    let i = h + p - y
                    votes[i] += 1
                    first[i] = min(first[i], y)
                    last[i] = max(last[i], y)
                    bands[i] |= 1 << (x / Frame.samples)
                }
            }
        }
        guard let best = votes.indices.max(by: { votes[$0] < votes[$1] }), votes[best] >= 16,
              bands[best].nonzeroBitCount >= 3, (bands[best] >> 3) & 0b111111 != 0,
              last[best] - first[best] >= min(28, h / 5) else { return nil }
        let overlap = h - abs(best - h)
        for i in votes.indices where i != best && votes[i] >= 6 {
            // 不同长度的重叠区都可能完整对齐重复表格，不能只选票数更多的那个。
            if votes[i] * 3 >= votes[best] * 2 { return nil }
            if last[i] - first[i] >= 24 && votes[i] * overlap * 4 >= votes[best] * (h - abs(i - h)) * 3 {
                return nil
            }
        }
        // 排除仅少量边缘巧合、其余内容明显不相干的候选。
        let shift = best - h
        var compared = 0, aligned = 0, sampled = 0, conflicts = 0
        for y in stride(from: max(0, -shift), to: min(h, h - shift), by: max(1, h / 128)) {
            for x in (step / 6)..<(step * 5 / 6) {
                let i = y * step + x
                let j = i + shift * step
                sampled += 1
                if abs(Int(new[i]) - Int(old[j])) > 44 { conflicts += 1 }
                guard abs(Int(new[i]) - Int(old[i])) > 12 else { continue }
                compared += 1
                if abs(Int(new[i]) - Int(old[j])) <= 8 { aligned += 1 }
            }
        }
        guard compared > 0, aligned * 5 >= compared, conflicts * 20 < sampled * 7 else { return nil }
        return (shift, (first[best] + last[best]) / 2)
    }

    private func match(_ frame: Frame) -> (shift: Int, seam: Int)? {
        if let result = documentMatch(frame) { return result }
        let points = anchors(in: frame)
        guard points.count >= 2 else { return nil }
        if let result = alignment(frame, points) { return result }
        let spread = anchors(in: frame, distributed: true)
        guard spread.count >= 10 else { return nil }
        return alignment(frame, spread, distributed: true)
    }

    private func verify(_ shifts: [Int], frame: Frame, anchors: [Anchor], sparse: Bool = false) -> Int? {
        let first = sparse ? 0 : max(0, (anchors.map(\.row).min() ?? 0) - frame.height / 48)
        let last = sparse ? frame.height : min(frame.height, (anchors.map(\.row).max() ?? frame.height) + frame.height / 48 + 1)
        return previous.pixels.withUnsafeBytes { oldRaw in
            frame.pixels.withUnsafeBytes { newRaw in
                let old = oldRaw.bindMemory(to: UInt8.self), new = newRaw.bindMemory(to: UInt8.self)
                let rowBytes = width * 4
                func difference(_ a: Int, _ b: Int) -> Int {
                    abs(Int(old[a]) - Int(new[b])) + abs(Int(old[a + 1]) - Int(new[b + 1]))
                        + abs(Int(old[a + 2]) - Int(new[b + 2]))
                }
                var changed: [Int] = []
                for y in stride(from: first, to: last, by: max(1, (last - first) / 192)) {
                    for x in stride(from: 1, to: width - 1, by: max(1, width / 384)) {
                        let i = y * rowBytes + x * 4
                        if difference(i, i) > 36 { changed.append(i) }
                    }
                }
                var scores: [(shift: Int, error: Double)] = []
                for shift in shifts {
                    let lower = max(first, first - shift) * rowBytes, upper = min(last, last - shift) * rowBytes
                    let offset = shift * rowBytes
                    var count = 0, error = 0
                    for i in changed where i >= lower && i < upper {
                        error += min(120, difference(i + offset, i))
                        count += 1
                    }
                    guard count >= 12 else { continue }
                    if sparse {
                        // 分别核对两帧重叠区里的变化像素，避免只对上某一侧的空白。
                        var oldCount = 0
                        for i in changed where i >= lower + offset && i < upper + offset {
                            error += min(120, difference(i, i - offset))
                            oldCount += 1
                        }
                        guard oldCount >= 12 else { continue }
                        count += oldCount
                    }
                    scores.append((shift, Double(error) / Double(count)))
                }
                guard let best = scores.min(by: { $0.error < $1.error }), best.error <= (sparse ? 12 : 22),
                      !scores.contains(where: { $0.shift != best.shift && $0.error <= best.error * 1.5 + 0.4 })
                else { return nil }
                return best.shift
            }
        }
    }

    /// 只有局部播放器在动时，同一高度的其余正文仍有大量静止纹理。
    /// 留白不算静止证据，否则窄列文字、稀疏聊天记录会被误判。
    private func hasOnlyLocalMotion(_ frame: Frame) -> Bool {
        var active = 0, stationary = 0, moving = 0, first = frame.height, last = 0
        for y in stride(from: 1, to: frame.height, by: max(1, frame.height / 64)) {
            var changed = 0, still = 0
            for col in stride(from: 0, to: Frame.stride, by: Frame.samples) {
                let i = y * Frame.stride + col
                if distance(frame.rows, i, previous.rows, i) > 96 {
                    changed += 1
                } else if distance(frame.rows, i, frame.rows, i - Frame.stride) > 96 {
                    still += 1
                }
            }
            guard changed > 0 else { continue }
            first = min(first, y)
            last = y
            active += 1
            moving += changed
            stationary += still
        }
        return active > 0 && (last - first) * 3 < frame.height * 2 && moving <= active * 5 && stationary >= active * 4
    }

    /// 宽幅轮播切换时左右没有静止区。仅在未能定位时检查其上下是否仍是同一段正文。
    private func stationaryAroundAnimation(_ frame: Frame) -> Bool {
        // 上下两段必须在上次已确认的滚动中移动过，固定栏不能证明正文还在原位。
        guard !priorRows.isEmpty else { return false }
        let h = frame.height
        var first = h, last = 0, above = 0, below = 0
        for y in 1..<h {
            let start = y * Frame.stride + Frame.stride / 4
            let columns = start..<(start + Frame.stride / 2)
            if !frame.rows[columns].elementsEqual(previous.rows[columns]) {
                first = min(first, y)
                last = y
                below = 0
                if (last - first) * 5 > h * 3 { return false }
            } else if !frame.rows[columns].elementsEqual(priorRows[columns]),
                      columns.contains(where: { abs(Int(frame.rows[$0]) - Int(frame.rows[$0 - Frame.stride])) > 24 }) {
                if first == h { above += 1 } else { below += 1 }
            }
        }
        return first < h && above >= 12 && below >= 12
    }

    /// 光标和滚动条的闪动只改变少量像素列。找不到位移时，检查其余内容是否留在原位。
    private func hasOnlyNarrowChanges(_ frame: Frame) -> Bool {
        let columnLimit = min(24, max(4, width / 50))
        let rowBytes = width * 4
        return previous.pixels.withUnsafeBytes { oldRaw in
            frame.pixels.withUnsafeBytes { newRaw in
                guard let oldBase = oldRaw.baseAddress, let newBase = newRaw.baseAddress else { return false }
                let old = oldRaw.bindMemory(to: UInt8.self), new = newRaw.bindMemory(to: UInt8.self)
                var changedColumns = [Bool](repeating: false, count: width)
                var changedCount = 0
                for row in 0..<frame.height {
                    let rowStart = row * rowBytes
                    if memcmp(oldBase + rowStart, newBase + rowStart, rowBytes) == 0 { continue }
                    for x in 0..<width where !changedColumns[x] {
                        let i = rowStart + x * 4
                        let difference = abs(Int(old[i]) - Int(new[i])) + abs(Int(old[i + 1]) - Int(new[i + 1]))
                            + abs(Int(old[i + 2]) - Int(new[i + 2]))
                        guard difference > 12 else { continue }
                        changedColumns[x] = true
                        changedCount += 1
                        if changedCount > columnLimit { return false }
                    }
                }
                return true
            }
        }
    }

    /// 新增细节要来自原先的平坦区域，已有纹理大量消失时不能当作加载完成。
    private func fillsPlaceholder(_ frame: Frame, shift: Int, rows: Range<Int>) -> Bool {
        let step = Frame.stride, offset = shift * step
        var changed = 0, oldEdges = 0, newEdges = 0
        for y in rows.dropFirst() {
            let start = y * step
            for i in start..<(start + step) where abs(Int(frame.rows[i]) - Int(previous.rows[i + offset])) > 12 {
                changed += 1
                if abs(Int(previous.rows[i + offset]) - Int(previous.rows[i + offset - step])) > 10 { oldEdges += 1 }
                if abs(Int(frame.rows[i]) - Int(frame.rows[i - step])) > 10 { newEdges += 1 }
            }
            if oldEdges > 2 * step && oldEdges * 8 > changed { return false }
        }
        return changed >= 96 && newEdges >= 24 && newEdges > oldEdges * 5 && oldEdges * 16 <= changed
    }

    /// 不移动视口，直接用加载好的图片补齐空白。用曾随正文移动的纹理确认位置，
    /// 首屏尚无滚动历史时只信任中部。跨过旧接缝的区域不回写。
    private mutating func stationaryUpdate(_ frame: Frame, stationaryReference: Bool) -> Progress? {
        let h = frame.height, step = Frame.stride
        var first = h, last = 0, stable = 0, centerDetail = 0
        var centerChanged = false
        let center = (h / 5)..<(h - h / 5)
        for y in 0..<h {
            let start = y * step
            let row = start..<(start + step)
            if previous.rows[row].elementsEqual(frame.rows[row]) {
                let anchor = priorRows.isEmpty ? (h / 4..<(h * 3 / 4)).contains(y) : !frame.rows[row].elementsEqual(priorRows[row])
                if y > 0, anchor, row.contains(where: { abs(Int(frame.rows[$0]) - Int(frame.rows[$0 - step])) > 24 }) {
                    stable += 1
                    if center.contains(y) { centerDetail += 1 }
                }
            } else {
                first = min(first, y)
                last = y
                if center.contains(y) { centerChanged = true }
            }
            if y == h / 2 && stable == 0 && first == 0 && last == y { return nil }
        }
        // 页顶促销条、页底浮动按钮变化，不能让静止的正文重复增长。
        // 首次滚动前没有历史行，此时需位置参照和静止正文同时确认。
        if stationaryReference || !priorRows.isEmpty, !centerChanged, centerDetail >= max(24, h / 16) {
            return .unchanged
        }
        guard stable >= max(16, h / 40), last - first >= 12,
              fillsPlaceholder(frame, shift: 0, rows: first..<(last + 1)) else { return nil }
        let stride = width * 4
        let src = (first * stride)..<((last + 1) * stride)
        let offset = (headroom + position) * stride
        let dst = (offset + src.lowerBound)..<(offset + src.upperBound)
        guard canvas[dst] == previous.pixels[src] else { return nil }
        canvas.replaceSubrange(dst, with: frame.pixels[src])
        writeRows(frame, at: headroom + position, range: first..<(last + 1))
        if keyPosition == position { keyRows = frame.rows }
        previous = frame
        return .refreshed
    }

    /// 识别大块纯色区域，收尾和自动滚动时给图片留出加载时间。
    var mayBeLoading: Bool {
        let step = Frame.stride
        for x in [step / 4, step / 2, step * 3 / 4] {
            var run = 0
            for y in 1..<previous.height {
                let i = y * step + x
                let value = Int(previous.rows[i - step])
                if (i - 8..<(i + 8)).allSatisfy({ abs(Int(previous.rows[$0]) - value) <= 2 }) {
                    run += 1
                    if run >= max(32, previous.height / 5) { return true }
                } else { run = 0 }
            }
        }
        return false
    }

    private func supportsVisualShift(_ frame: Frame, shift: Int) -> Bool {
        var matched = 0, moving = 0
        let h = frame.height
        for y in stride(from: max(0, -shift), to: min(h, h - shift), by: max(1, h / 128)) {
            let start = y * Frame.stride
            for i in (start + Frame.stride / 4)..<(start + 3 * Frame.stride / 4) {
                let value = Int(frame.rows[i])
                guard abs(value - Int(previous.rows[i])) > 20 else { continue }
                moving += 1
                if abs(value - Int(previous.rows[i + shift * Frame.stride])) <= 5 { matched += 1 }
            }
        }
        return matched >= 32 && matched * 5 >= moving * 4
    }

    /// 两个独立的页面元素确认了移动距离时，在真实重叠区找接缝。避开固定栏，
    /// 用局部相似度选择画面变化小的行，不合成或拉伸任何像素。
    private func guidedMatch(_ frame: Frame, shift: Int) -> (shift: Int, seam: Int)? {
        let h = frame.height, step = Frame.stride
        guard shift != 0, abs(shift) <= h - max(16, h / 10) else { return nil }
        let lo = max(0, -shift), hi = min(h, h - shift)
        var top = 0, bottom = 0
        func stationary(_ y: Int) -> Bool {
            let row = (y * step)..<((y + 1) * step)
            return frame.rows[row].elementsEqual(previous.rows[row])
        }
        while top < h / 4 && stationary(top) { top += 1 }
        while bottom < h / 4 && stationary(h - 1 - bottom) { bottom += 1 }
        let start = lo + top, end = hi - bottom
        guard end - start >= 16 else { return nil }
        var best = Int.max, seam = 0, agreeing = 0, active = 0
        let pad = max(2, (end - start) / 10)
        for y in (start + pad)..<(end - pad) {
            let offset = shift * step
            let mid = y * step
            var error = 0, movement = 0
            for i in (mid - step)..<(mid + step) {
                let value = Int(frame.rows[i])
                error += min(40, abs(value - Int(previous.rows[i + offset])))
                if abs(value - Int(previous.rows[i])) > 12 { movement += 1 }
                if abs(Int(frame.rows[i + offset]) - Int(previous.rows[i + offset])) > 12 { movement += 1 }
            }
            if error <= 28 * step { agreeing += 1 }
            if movement >= 8 { active += 1 }
            guard movement >= 4 else { continue }
            let score = error + abs(2 * y - start - end) * step / (end - start)
            if score < best { best = score; seam = y }
        }
        guard best != Int.max, active >= 6, agreeing >= max(4, (end - start) / 12) else { return nil }
        return (shift, seam)
    }

    /// 位置参照确认没有滚动时，用分散在正文里的静止纹理排除视频播放和局部重绘。
    /// 要求整段确实有细节，不能只看白底、页眉或页脚。
    private func stableBody(_ frame: Frame, at start: Int) -> Bool {
        let h = frame.height, step = Frame.stride
        var first = h, last = 0, count = 0, central = 0
        for y in (h / 6)..<(h - h / 6) {
            var bands = 0
            for column in stride(from: Frame.samples * 2, to: step - Frame.samples * 2, by: Frame.samples) {
                let i = y * step + column
                if distance(frame.rows, i, frame.rows, i - step) >= 40,
                   distance(frame.rows, i, canvasRows, i + start * step) <= 12 {
                    bands += 1
                }
            }
            if bands >= 2 {
                first = min(first, y)
                last = y
                count += 1
                if (h / 3..<(h * 2 / 3)).contains(y) { central += 1 }
            }
        }
        return central >= 8 && count >= max(24, h / 24) && last - first >= h / 6
    }

    /// 为当前帧的左、中、右分别建索引。只索引纵向有细节的两行。
    /// 遍历已截行时只累计候选位置，不对每个位置做整屏比较。
    private struct RowVotes {
        let rows: [UInt8]
        let height: Int
        private var index = [Int: (first: Int, second: Int)]()
        private static let columns = [16, 40, 64]

        private static func key(_ rows: [UInt8], _ row: Int, _ column: Int) -> Int? {
            let i = row * Frame.stride + column
            var hash = column, change = 0
            for x in stride(from: i, to: i + 16, by: 2) {
                let a = Int(rows[x]), b = Int(rows[x - Frame.stride])
                change += abs(a - b)
                hash = hash &* 31 &+ a &+ (b << 8)
            }
            return change >= 32 ? hash : nil
        }

        init(_ frame: Frame) {
            rows = frame.rows
            height = frame.height
            for y in 1..<height {
                for x in Self.columns {
                    guard let key = Self.key(rows, y, x) else { continue }
                    // 保留第二次命中，防止长重叠吞掉另一方向的短重叠。高频图案不投票。
                    if let hit = index[key] {
                        index[key] = hit.second == 0 ? (hit.first, y) : (-1, -1)
                    } else {
                        index[key] = (y, 0)
                    }
                }
            }
        }

        /// 返回新帧顶边相对于待查区域的行号。第二个有竞争力的峰意味着无法可靠定位。
        func locate(in old: [UInt8], range: Range<Int>) -> (offset: Int, seam: Int)? {
            guard index.count >= 32 else { return nil }
            var votes = [Int](repeating: 0, count: range.count + height)
            for p in range.dropFirst() {
                for x in Self.columns {
                    guard let key = Self.key(old, p, x), let hit = index[key], hit.first > 0 else { continue }
                    votes[p - range.lowerBound - hit.first + height] += 1
                    if hit.second > 0 { votes[p - range.lowerBound - hit.second + height] += 1 }
                }
            }
            guard let peak = votes.indices.max(by: { votes[$0] < votes[$1] }), votes[peak] >= 32 else { return nil }
            for i in votes.indices where i != peak && votes[i] >= 12 {
                let overlap = min(height, range.count - (i - height)) - max(0, height - i)
                let bestOverlap = min(height, range.count - (peak - height)) - max(0, height - peak)
                if votes[i] * 5 >= votes[peak] * 2 ||
                    votes[i] * bestOverlap * 4 >= votes[peak] * overlap * 3 { return nil }
            }
            let offset = peak - height
            let lo = max(0, -offset), hi = min(height, range.count - offset)
            guard hi - lo >= max(40, height / 6) else { return nil }
            // 逐行复核：动态区域可以弃权，单列动画、空白和固定侧栏不能决定整屏位置。
            var agreed = [Int](), informative = 0, support = 0
            for y in (lo + 1)..<hi {
                let start = y * Frame.stride
                let distance = (range.lowerBound + offset) * Frame.stride
                var detail = 0, matched = 0, central = false
                for band in 1..<(Frame.bands - 1) {
                    let i = start + band * Frame.samples
                    var error = 0, edges = 0
                    for x in i..<(i + Frame.samples) {
                        let a = Int(rows[x]), b = Int(rows[x - Frame.stride])
                        edges += abs(a - b)
                        error += abs(a - Int(old[x + distance])) + abs(b - Int(old[x + distance - Frame.stride]))
                    }
                    if edges < 32 { continue }
                    detail += 1
                    if error <= 48 {
                        matched += 1
                        if (3...8).contains(band) { central = true }
                    }
                }
                if detail >= 2 { informative += 1 }
                if central, matched >= 2, matched * 4 >= detail * 3 {
                    agreed.append(y)
                    support += matched
                }
            }
            guard agreed.count >= 32, agreed.count * 2 >= informative, support >= 160,
                  let first = agreed.first, let last = agreed.last, last - first >= max(32, (hi - lo) / 4) else { return nil }
            return (offset, agreed[agreed.count / 2])
        }
    }

    /// 小步滚动以约三分之一屏为间隔的关键帧校正。跨屏回看或失配时再查整张画布。
    /// 画布只存已写入行的亮度样本，最多约 2.9 MB，不保留历史截图。
    private func relocate(_ frame: Frame, movement: Int?, near: Int?) -> (shift: Int, seam: Int)? {
        let h = frame.height
        if let movement, abs(movement) >= h {
            let target = position + movement
            if target >= 0, target + h <= height, stableBody(frame, at: headroom + target) {
                return (movement, h / 2)
            }
        }
        let votes = RowVotes(frame)
        if keyPosition != position, abs(position - keyPosition) < h / 2,
           let hit = votes.locate(in: keyRows, range: 0..<h) {
            let shift = keyPosition + hit.offset - position
            if shift != 0, abs(shift) <= h / 2, (0..<h).contains(hit.seam + shift),
               near.map({ abs($0 - shift) <= 2 }) ?? true,
               movement.map({ abs($0 - shift) <= 1 }) ?? true {
                return (shift, hit.seam)
            }
        }
        guard near == nil, let hit = votes.locate(in: canvasRows, range: headroom..<(headroom + height)) else { return nil }
        let shift = hit.offset - position
        guard shift != 0, movement.map({ abs($0 - shift) <= 1 }) ?? true else { return nil }
        // 无位置参照且突然逆向时，要求正文大部分可辨认，防止骨架屏重复卡片误定位。
        if movement == nil, shift * lastShift < 0 {
            var verified = 0
            let start = max(0, -hit.offset), end = min(h, height - hit.offset)
            for y in start..<end {
                let i = y * Frame.stride + Frame.stride / 4
                let j = i + (headroom + hit.offset) * Frame.stride
                if frame.rows[i..<(i + Frame.stride / 2)].elementsEqual(canvasRows[j..<(j + Frame.stride / 2)]),
                   frame.rows[i..<(i + Frame.stride / 2)].contains(where: { abs(Int($0) - Int(frame.rows[i])) > 18 }) {
                    verified += 1
                }
            }
            guard verified * 3 >= end - start else { return nil }
        }
        return (shift, hit.seam)
    }

    var pastView: Int {
        guard misses == 0, height > 0 else { return 0 }
        return grewUp ? position : height - position - previous.height
    }

    /// 只裁最近扩展的那端。在视口中间交接，恢复当前页眉或页脚，另一端的固定栏不写入正文。
    @discardableResult mutating func cutAtView() -> Int {
        let removed = pastView
        guard removed > 0 else { return 0 }
        let h = previous.height
        let range = grewUp ? 0..<(h / 2) : (h / 2)..<h
        let start = headroom + position
        height -= removed
        if grewUp {
            headroom += removed
            position = 0
        } else {
            canvas.removeLast(removed * width * 4)
            canvasRows.removeLast(removed * Frame.stride)
        }
        let step = width * 4
        canvas.replaceSubrange(((start + range.lowerBound) * step)..<((start + range.upperBound) * step),
                               with: previous.pixels[(range.lowerBound * step)..<(range.upperBound * step)])
        writeRows(previous, at: start, range: range)
        keyRows = previous.rows
        keyPosition = position
        return removed
    }

    private mutating func writeRows(_ frame: Frame, at start: Int, range: Range<Int>) {
        let step = Frame.stride
        let lower = (start + range.lowerBound) * step, upper = (start + range.upperBound) * step
        canvasRows.replaceSubrange(lower..<min(upper, canvasRows.count),
                                   with: frame.rows[(range.lowerBound * step)..<(range.upperBound * step)])
    }

    mutating func append(_ image: CGImage, reference current: Int? = nil) -> Progress {
        guard image.width == width, image.height == previous.height, let frame = Frame(image) else {
            misses = min(2, misses + 1)
            return .noOverlap
        }
        guard height > 0 else { return .noOverlap }
        let movement = reference.flatMap { previous in current.map { $0 - previous } }
        // 两个位置参照均表明已经跨屏时，重复卡片不能证明中间内容被截到。
        if let movement, abs(movement) >= frame.height {
            if position + movement < height, position + movement + frame.height > 0,
               let hit = relocate(frame, movement: movement, near: nil) {
                return accept(frame, match: hit, reference: current)
            }
            misses = min(2, misses + 1)
            return .noOverlap
        }
        if frame.rows == previous.rows {
            misses = 0
            if movement == nil, let current { reference = current; estimatedReference = current }
            return .unchanged
        }
        // 元素可能先于屏幕更新，画面能独立确定位置时优先采用图像证据。
        let guided = movement.flatMap { guidedMatch(frame, shift: $0) }
        if guided == nil, let update = stationaryUpdate(frame, stationaryReference: movement == 0) {
            misses = 0
            if movement == nil, let current { reference = current; estimatedReference = current }
            return update
        }
        if guided == nil, hasOnlyLocalMotion(frame) { return misses > 0 ? .noOverlap : .unchanged }
        let ordinary = match(frame)
        let fallback = ordinary == nil || misses >= 2 ? stableMatch(frame) ?? edgeMatch(frame) : nil
        var match = ordinary ?? fallback
        // 连续丢失重叠后，重复卡片可能与很早的画面对齐。再次核对不同区域的位移。
        if misses >= 2, fallback?.shift != match?.shift { match = nil }
        // 布局重排时两张相似的卡片可能造成一次反向跳动。只在边缘和像素都支持
        // 另一种位移时纠正，不能仅凭上次滚动方向推测下一帧。
        if let visual = match, visual.shift * lastShift < 0, !supportsVisualShift(frame, shift: visual.shift),
           let edge = edgeMatch(frame), edge.shift != visual.shift, supportsVisualShift(frame, shift: edge.shift) {
            match = edge
        }
        if let guided, match?.shift != guided.shift {
            if let visual = match {
                // 明显重排和重复骨架屏都可能给出错误的图像位移。两者冲突时，
                // 用分散在重叠区内的实际像素决定是否保留图像解。
                if !supportsVisualShift(frame, shift: visual.shift) { match = guided }
            } else {
                match = guided
            }
        }
        if let shift = match?.shift, abs(shift) <= max(8, frame.height / 32), position != keyPosition {
            if let hit = relocate(frame, movement: movement, near: shift) { match = hit }
        } else if match == nil {
            if movement == 0, stableBody(frame, at: headroom + position) {
                misses = 0
                return .unchanged
            }
            match = relocate(frame, movement: movement, near: nil)
        }
        // 滚动驱动的全屏动画会只移动一小段就吸附。大幅矛盾时保留已确认部分，
        // 不把视频内部位移或重排后的旧商品当成一次新的滚动。
        if let visual = match, let base = estimatedReference {
            if let current, abs(current - base - visual.shift) > frame.height / 5, current != base {
                misses = min(2, misses + 1)
                return .noOverlap
            }
            if current == nil, misses > 0, visual.shift * lastShift < 0 {
                match = relocate(frame, movement: nil, near: nil)
            }
        }
        if let hit = match, !(0...height).contains(position + hit.shift + hit.seam) {
            misses = min(2, misses + 1)
            return .noOverlap
        }
        guard let match else {
            if hasOnlyNarrowChanges(frame) || stationaryAroundAnimation(frame) {
                misses = 0
                return .unchanged
            }
            misses = min(misses + 1, 2)
            return .noOverlap
        }
        return accept(frame, match: match, reference: movement == nil || movement == match.shift ? current : nil)
    }

    private mutating func accept(_ frame: Frame, match: (shift: Int, seam: Int), reference current: Int?) -> Progress {
        misses = 0
        let next = position + match.shift
        let above = max(0, -next), below = max(0, next + frame.height - height)
        let growth = above + below
        guard height + growth <= maximumHeight else { misses = 1; return .limit }
        if growth >= 4, width >= 192 {
            left.observe(frame, after: previous, right: false)
            right.observe(frame, after: previous, right: true)
        }
        // 已被画面否定的位置不能成为下一次计算的基准。
        lastShift = match.shift
        reference = current
        estimatedReference = current ?? estimatedReference.map { $0 + match.shift }
        priorRows = previous.rows
        previous = frame
        position = max(0, next)
        keyPosition += above
        if abs(position - keyPosition) >= min(320, max(48, frame.height / 3)) {
            keyRows = frame.rows
            keyPosition = position
        }
        guard growth > 0 else { return .backtracked }
        grewUp = above > 0

        let stride = width * 4
        let cut = match.seam * stride
        if above > 0 {
            // 预留头部空间，连续向上滚动时无需每帧搬移整幅长图。
            if headroom < above {
                let reserve = min(maximumHeight - height, max(above, height))
                var expanded = Data(count: reserve * stride)
                expanded.append(canvas[(headroom * stride)...])
                canvasRows.replaceSubrange(0..<(headroom * Frame.stride), with: repeatElement(0, count: reserve * Frame.stride))
                canvas = expanded
                headroom = reserve
            }
            headroom -= above
            writeRows(frame, at: headroom, range: 0..<match.seam)
            let start = headroom * stride
            canvas.replaceSubrange(start..<(start + cut), with: frame.pixels[..<cut])
        } else {
            if headroom + height + below > maximumHeight {
                canvas = Data(canvas.dropFirst(headroom * stride))
                canvasRows.removeFirst(headroom * Frame.stride)
                headroom = 0
            }
            writeRows(frame, at: headroom + next, range: match.seam..<frame.height)
            let start = (headroom + next) * stride + cut
            canvas.replaceSubrange(start..<canvas.count, with: frame.pixels[cut...])
        }
        height += growth
        return .appended
    }

    /// 从画布直接抽样，避免实时缩略图持有整张画布并引发下一帧写时复制。
    func thumbnail() -> CGImage? {
        guard height > 0 else { return nil }
        let scale = min(1, 112.0 / Double(width), 128.0 / Double(height))
        let w = max(1, Int(Double(width) * scale)), h = max(1, Int(Double(height) * scale))
        var data = Data(count: w * h * 4)
        canvas.withUnsafeBytes { src in
            data.withUnsafeMutableBytes { dst in
                for y in 0..<h {
                    let row = (headroom + y * height / h) * width
                    for x in 0..<w {
                        let color = src.loadUnaligned(fromByteOffset: (row + x * width / w) * 4, as: UInt32.self)
                        dst.storeBytes(of: color, toByteOffset: (y * w + x) * 4, as: UInt32.self)
                    }
                }
            }
        }
        return makeImage(from: data, width: w, height: h)
    }

    func result() -> CGImage? {
        guard height > 0 else { return nil }
        return makeImage(from: canvas[(headroom * width * 4)...], width: width, height: height)
    }

    mutating func takeResult(columns: Range<Int>? = nil) -> CGImage? {
        let image = result()
        let rows = height
        canvas = Data()
        canvasRows = []
        height = 0
        guard let columns else { return image }
        return image?.cropping(to: CGRect(x: columns.lowerBound, y: 0, width: columns.count, height: rows))
    }

    private func makeImage(from data: Data, width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: Self.colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
