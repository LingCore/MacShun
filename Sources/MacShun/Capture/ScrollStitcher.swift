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

    private var previous: Frame
    private var priorRows: [UInt8] = []
    private var misses = 0
    private var canvas: Data
    private var headroom = 0
    private var position = 0
    private let maximumHeight: Int
    let width: Int
    private(set) var height: Int

    init?(_ image: CGImage, maximumHeight: Int = heightLimit) {
        guard let frame = Frame(image) else { return nil }
        previous = frame
        canvas = frame.pixels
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
    private mutating func stationaryUpdate(_ frame: Frame) -> Progress? {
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
        if !priorRows.isEmpty, !centerChanged, centerDetail >= max(24, h / 16) { return .unchanged }
        guard stable >= max(16, h / 40), last - first >= 12,
              fillsPlaceholder(frame, shift: 0, rows: first..<(last + 1)) else { return nil }
        let stride = width * 4
        let src = (first * stride)..<((last + 1) * stride)
        let offset = (headroom + position) * stride
        let dst = (offset + src.lowerBound)..<(offset + src.upperBound)
        guard canvas[dst] == previous.pixels[src] else { return nil }
        canvas.replaceSubrange(dst, with: frame.pixels[src])
        previous = frame
        return .refreshed
    }

    /// 仅在收尾时检查大块纯色区域，避免每帧都做一次占位图检测。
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

    mutating func append(_ image: CGImage) -> Progress {
        guard image.width == width, image.height == previous.height, let frame = Frame(image) else { return .noOverlap }
        guard height > 0 else { return .noOverlap }
        if frame.rows == previous.rows {
            misses = 0
            return .unchanged
        }
        if let update = stationaryUpdate(frame) {
            misses = 0
            return update
        }
        if hasOnlyLocalMotion(frame) { return .unchanged }
        let ordinary = match(frame)
        // 连续丢失重叠后，重复商品卡片可能与很早的画面对齐。再次核对不同区域的位移，
        // 不能只凭同一套占位图清除提示。
        let recovery = ordinary == nil || misses >= 2 ? stableMatch(frame) : nil
        guard let match = ordinary ?? recovery, misses < 2 || recovery?.shift == match.shift else {
            if hasOnlyNarrowChanges(frame) || stationaryAroundAnimation(frame) { return .unchanged }
            misses = min(misses + 1, 2)
            return .noOverlap
        }
        misses = 0
        let next = position + match.shift
        let above = max(0, -next), below = max(0, next + frame.height - height)
        let growth = above + below
        guard height + growth <= maximumHeight else { return .limit }
        if growth >= 4, width >= 192 {
            left.observe(frame, after: previous, right: false)
            right.observe(frame, after: previous, right: true)
        }
        priorRows = previous.rows
        previous = frame
        position = max(0, next)
        guard growth > 0 else { return .backtracked }

        let stride = width * 4
        let cut = match.seam * stride
        if above > 0 {
            // 预留头部空间，连续向上滚动时无需每帧搬移整幅长图。
            if headroom < above {
                let reserve = min(maximumHeight - height, max(above, height))
                var expanded = Data(count: reserve * stride)
                expanded.append(canvas[(headroom * stride)...])
                canvas = expanded
                headroom = reserve
            }
            headroom -= above
            let start = headroom * stride
            canvas.replaceSubrange(start..<(start + cut), with: frame.pixels[..<cut])
        } else {
            if headroom + height + below > maximumHeight {
                canvas = Data(canvas.dropFirst(headroom * stride))
                headroom = 0
            }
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
