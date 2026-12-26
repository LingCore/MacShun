// SPDX-License-Identifier: MIT

import AppKit
import SwiftUI
import Testing
@testable import MacShun

@Suite("纵向长截图", .serialized)
struct ScrollStitcherTests {
    /// 有留白的文本行、不能随文档移动的多行表头和底栏，颜色可用全页坐标再次生成。
    private func image(top: Int, height: Int, header: Int = 0, footer: Int = 0,
                       repeatEvery: Int? = nil, redraw: Int? = nil) throws -> CGImage {
        let width = 220
        var data = Data(count: width * height * 4)
        data.withUnsafeMutableBytes { buffer in
            let px = buffer.bindMemory(to: UInt8.self)
            for y in 0..<height {
                var pageY = y + top
                if y < header { pageY = y + 100_000 }
                else if y >= height - footer { pageY = y - height + 200_000 }
                if let repeatEvery { pageY %= repeatEvery }
                for x in 0..<width {
                    let n = (pageY &* 7771 ^ (x / 5 &* 1129)) &* 2617
                    var value: UInt8 = pageY % 19 < 6 ? 248 : UInt8(truncatingIfNeeded: n >> (x % 3 + 3))
                    if let redraw {
                        value = UInt8(min(255, Int(value) + redraw % 2 * 9))
                        if x < 80, (110..<330).contains(y) {
                            value = UInt8(truncatingIfNeeded: y * 199 + x * 31 + redraw * 117)
                        }
                    }
                    let i = (y * width + x) * 4
                    px[i] = value; px[i + 1] = value; px[i + 2] = value; px[i + 3] = 255
                }
            }
        }
        let provider = try #require(CGDataProvider(data: data as CFData))
        return try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    @Test func severalOverlapsArePixelExactIncludingFixedChrome() throws {
        let h = 191
        func frame(_ top: Int) throws -> CGImage { try image(top: top, height: h, header: 22, footer: 17) }
        var stitch = try #require(ScrollStitcher(try frame(0)))
        for offset in [37, 86, 140, 147, 203] { #expect(try stitch.append(frame(offset)) == .appended) }
        #expect(try stitch.append(frame(203)) == .unchanged)
        let result = try #require(stitch.result())
        let expected = try image(top: 0, height: h + 203, header: 22, footer: 17)
        #expect(result.height == expected.height && result.width == expected.width)
        #expect(result.dataProvider?.data as Data? == expected.dataProvider?.data as Data?)
    }

    @Test func tallStickyFooterMustNotVoteAgainstMovingRows() throws {
        let h = 360
        func frame(_ y: Int) throws -> CGImage { try image(top: y, height: h, header: 62, footer: 98) }
        var stitch = try #require(ScrollStitcher(try frame(0)))
        for y in [73, 147, 229] { #expect(try stitch.append(frame(y)) == .appended) }
        let expected = try image(top: 0, height: h + 229, header: 62, footer: 98)
        #expect(stitch.result()?.dataProvider?.data as Data? == expected.dataProvider?.data as Data?)
    }

    @Test func backingUpAndMissingOverlapKeepLastConfirmedImage() throws {
        var stitch = try #require(ScrollStitcher(try image(top: 0, height: 200)))
        #expect(try stitch.append(image(top: 50, height: 200)) == .appended)
        #expect(try stitch.append(image(top: 20, height: 200)) == .backtracked)
        #expect(try stitch.append(image(top: 650, height: 200)) == .noOverlap)
        #expect(stitch.height == 250)
        #expect(try stitch.append(image(top: 90, height: 200)) == .appended)
        let expected = try image(top: 0, height: 290)
        #expect(stitch.result()?.dataProvider?.data as Data? == expected.dataProvider?.data as Data?)
    }

    @Test func growsAtBothEndsWithoutDuplicatingChromeOrRetracedRows() throws {
        func view(_ offset: Int) throws -> CGImage { try image(top: offset, height: 320, header: 51, footer: 47) }
        var stitch = try #require(ScrollStitcher(try view(310), maximumHeight: 980))
        for offset in [190, 60, 0, 102, 223, 354, 493, 618, 660] {
            let expected: ScrollStitcher.Progress = [102, 223].contains(offset) ? .backtracked : .appended
            #expect(try stitch.append(view(offset)) == expected)
        }
        let full = try image(top: 0, height: 980, header: 51, footer: 47)
        #expect(try stitch.append(view(661)) == .limit)
        #expect(stitch.takeResult()?.dataProvider?.data as Data? == full.dataProvider?.data as Data?)
    }

    @Test func fastScrollCanRecoverWithLessThanQuarterOverlap() throws {
        var stitch = try #require(ScrollStitcher(try image(top: 390, height: 480)))
        #expect(try stitch.append(image(top: 0, height: 480)) == .appended)
        let expected = try image(top: 0, height: 870)
        #expect(stitch.result()?.dataProvider?.data as Data? == expected.dataProvider?.data as Data?)
    }

    @Test func localAnimationAndBrightnessChangesDoNotBlockScrolling() throws {
        func view(_ offset: Int, _ phase: Int) throws -> CGImage {
            try image(top: offset, height: 480, header: 60, footer: 50, redraw: phase)
        }
        var stitch = try #require(ScrollStitcher(try view(0, 0)))
        #expect(try stitch.append(view(0, 1)) == .unchanged)
        for (index, y) in [49, 141, 284, 360].enumerated() { _ = try stitch.append(view(y, index + 1)) }
        #expect(stitch.height == 840)
        let thumbnail = try #require(stitch.thumbnail())
        #expect(thumbnail.height == 128 && thumbnail.width <= 112)
    }

    /// 两侧目录先随页面小幅移动，再吸附。中间正文和两侧各有独立的位移。
    private func columns(body: Int, sidebar: Int, height: Int = 480) throws -> CGImage {
        let center = try image(top: body, height: height)
        let sides = try image(top: sidebar + 10000, height: height)
        let context = try #require(CGContext(data: nil, width: center.width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: center.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let rect = CGRect(x: 0, y: 0, width: center.width, height: height)
        context.draw(sides, in: rect)
        context.clip(to: rect.insetBy(dx: 42, dy: 0))
        context.draw(center, in: rect)
        return try #require(context.makeImage())
    }

    @Test func stickyColumnsDoNotOverrideFastBodyOrCropWithoutConsent() throws {
        var stitch = try #require(ScrollStitcher(try columns(body: 0, sidebar: 0)))
        #expect(try stitch.append(columns(body: 382, sidebar: 8)) == .appended)
        #expect(stitch.height == 862)
        #expect(try stitch.append(columns(body: 625, sidebar: 8)) == .appended)
        #expect(stitch.bodyColumns == nil)
        #expect(try stitch.append(columns(body: 982, sidebar: 8)) == .appended)
        let range = try #require(stitch.bodyColumns)
        #expect(range.lowerBound > 0 && range.lowerBound <= 42)
        #expect(range.upperBound < 220 && range.upperBound >= 178)
        #expect(stitch.result()?.width == 220)
        let cropped = stitch.takeResult(columns: range)
        let trimmed = try #require(cropped)
        #expect(trimmed.width == range.count && trimmed.height == 1462)
        let expected = try image(top: 0, height: 1462)
        func center(_ image: CGImage, left: Int) throws -> Data {
            let crop = try #require(image.cropping(to: CGRect(x: left, y: 0, width: 136, height: image.height)))
            return try #require(ScrollStitcher(crop)?.result()?.dataProvider?.data as Data?)
        }
        #expect(try center(trimmed, left: 42 - range.lowerBound) == center(expected, left: 42))
    }

    @Test func wideCarouselAtRestDoesNotReportLostOverlap() throws {
        let first = try image(top: 50, height: 480)
        let context = try #require(CGContext(data: nil, width: first.width, height: first.height, bitsPerComponent: 8,
                                             bytesPerRow: first.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(first, in: CGRect(x: 0, y: 0, width: first.width, height: first.height))
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 100, width: first.width, height: 250))
        var stitch = try #require(ScrollStitcher(try image(top: 0, height: 480)))
        #expect(stitch.append(first) == .appended)
        let change = try #require(context.makeImage())
        #expect(stitch.append(change) == .unchanged)
        #expect(stitch.height == 530)
        #expect(try stitch.append(image(top: 280, height: 480)) == .appended)
        #expect(stitch.height == 760 && stitch.bodyColumns == nil)
    }

    @Test func fixedBarsAndOneRuleCannotHideAGap() throws {
        func fixed(_ top: Int) throws -> CGImage { try image(top: top, height: 480, header: 100, footer: 100) }
        var stitch = try #require(ScrollStitcher(try fixed(0)))
        #expect(try stitch.append(fixed(500)) == .noOverlap)
        #expect(try stitch.append(fixed(60)) == .appended)
        #expect(try stitch.append(fixed(600)) == .noOverlap)
        #expect(stitch.height == 540)

        func ruled(_ top: Int, _ line: Int) throws -> CGImage {
            let context = try #require(CGContext(data: nil, width: 220, height: 480, bitsPerComponent: 8,
                                                 bytesPerRow: 880, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(try image(top: top, height: 480), in: CGRect(x: 0, y: 0, width: 220, height: 480))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 50, y: 0, width: 170, height: 480))
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(CGRect(x: 50, y: line, width: 170, height: 1))
            return try #require(context.makeImage())
        }
        var rule = try #require(ScrollStitcher(try ruled(0, 180)))
        #expect(try rule.append(ruled(600, 220)) == .noOverlap)
        #expect(rule.height == 480)
    }

    private func placeholder(top: Int, rows: Range<Int>) throws -> CGImage {
        let photo = try image(top: top, height: 480)
        let context = try #require(CGContext(data: nil, width: photo.width, height: photo.height, bitsPerComponent: 8,
                                             bytesPerRow: photo.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(photo, in: CGRect(x: 0, y: 0, width: photo.width, height: photo.height))
        context.setFillColor(CGColor(gray: 0.91, alpha: 1))
        context.fill(CGRect(x: 0, y: photo.height - rows.upperBound, width: photo.width, height: rows.count))
        return try #require(context.makeImage())
    }

    @Test func loadedImageReplacesPlaceholderWithoutChangingScrollPosition() throws {
        var first = try #require(ScrollStitcher(try placeholder(top: 0, rows: 220..<460)))
        #expect(first.mayBeLoading)
        #expect(try first.append(image(top: 0, height: 480)) == .refreshed)
        #expect(!first.mayBeLoading)
        var gap = try #require(ScrollStitcher(try columns(body: 0, sidebar: 0)))
        #expect(try gap.append(columns(body: 700, sidebar: 8)) == .noOverlap)
        #expect(try gap.append(columns(body: 840, sidebar: 8)) == .noOverlap)
        #expect(try gap.append(columns(body: 290, sidebar: 0)) == .appended)
        #expect(gap.height == 770)
        var stitch = try #require(ScrollStitcher(try image(top: 0, height: 480)))
        let pending = try placeholder(top: 250, rows: 270..<460)
        #expect(stitch.append(pending) == .appended)
        let ready = try image(top: 250, height: 480)
        #expect(stitch.append(ready) == .refreshed)
        #expect(stitch.height == 730)
        #expect(stitch.append(ready) == .unchanged)
        #expect(try stitch.append(image(top: 620, height: 480)) == .appended)
        let expected = try image(top: 0, height: 1100)
        #expect(stitch.result()?.dataProvider?.data as Data? == expected.dataProvider?.data as Data?)
    }

    @Test func pictureAppearingDuringScrollUsesRemainingText() throws {
        // 中间图片从占位符变成实图，只剩两侧文字可用于定位。
        let photo = try image(top: 0, height: 480)
        let context = try #require(CGContext(data: nil, width: photo.width, height: photo.height, bitsPerComponent: 8,
                                             bytesPerRow: photo.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(photo, in: CGRect(x: 0, y: 0, width: 220, height: 480))
        context.setFillColor(CGColor(gray: 0.95, alpha: 1))
        context.fill(CGRect(x: 42, y: 0, width: 136, height: 160))
        let pending = try #require(context.makeImage())
        var stitch = try #require(ScrollStitcher(pending))
        #expect(try stitch.append(image(top: 320, height: 480)) == .appended)
        #expect(stitch.height == 800)
        let expected = try image(top: 0, height: 800)
        #expect(stitch.result()?.dataProvider?.data as Data? == expected.dataProvider?.data as Data?)
        #expect(try stitch.append(image(top: 1120, height: 480)) == .noOverlap)
        #expect(stitch.height == 800)
    }

    @Test func documentOffsetRequiresAgreementAndHandlesRetina() throws {
        let area = CGRect(x: 0, y: 0, width: 640, height: 400)
        let page = CGRect(x: 0, y: -200, width: 640, height: 3600)
        let card = CGRect(x: 80, y: 180, width: 400, height: 80)
        #expect(ScrollLandmarks(frames: [page], area: area, scale: 2) == nil)
        let anchors = try #require(ScrollLandmarks(frames: [page, card], area: area, scale: 2))
        let moved = page.offsetBy(dx: 0, dy: -108.5)
        #expect(anchors.offset([moved, card.offsetBy(dx: 0, dy: -108.5)]) == 217)
        #expect(anchors.offset([moved, card]) == nil)
        #expect(anchors.offset([moved, nil]) == nil)
        #expect(anchors.offset([moved, card.offsetBy(dx: 20, dy: -108.5)]) == nil)
        #expect(anchors.offset([moved, card.offsetBy(dx: 0, dy: -90)]) == nil)
    }

    @Test func geometryDisambiguatesRepeatedCardsButCannotBridgeAnEntirePage() throws {
        let first = try image(top: 0, height: 480, repeatEvery: 230)
        let second = try image(top: 270, height: 480, repeatEvery: 230)
        var stitch = try #require(ScrollStitcher(first, reference: 0))
        #expect(stitch.append(second, reference: 270) == .appended)
        let expected = try image(top: 0, height: 750, repeatEvery: 230)
        #expect(stitch.result()?.dataProvider?.data as Data? == expected.dataProvider?.data as Data?)
        #expect(try stitch.append(image(top: 1150, height: 480), reference: 1150) == .noOverlap)
        #expect(stitch.height == 750)
    }

    @Test func staleReferenceCannotMoveAClearSeam() throws {
        var stitch = try #require(ScrollStitcher(try image(top: 800, height: 480), reference: 0))
        #expect(try stitch.append(image(top: 640, height: 480), reference: -180) == .appended)
        #expect(stitch.height == 640)
        let expected = try image(top: 640, height: 640)
        #expect(stitch.result()?.dataProvider?.data as Data? == expected.dataProvider?.data as Data?)
    }

    @Test func landmarksCannotBridgeFixedBarsOrWholeScreenJumps() throws {
        func bars(_ shade: CGFloat) throws -> CGImage {
            let ctx = try #require(CGContext(data: nil, width: 220, height: 480, bitsPerComponent: 8,
                                             bytesPerRow: 880, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 220, height: 480))
            ctx.setFillColor(CGColor(gray: shade, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 100, width: 220, height: 280))
            return try #require(ctx.makeImage())
        }
        var chrome = try #require(ScrollStitcher(try bars(0.45), reference: 0))
        #expect(try chrome.append(bars(0.3), reference: 380) == .noOverlap)
        #expect(chrome.height == 480)
        var repeated = try #require(ScrollStitcher(try image(top: 0, height: 480, repeatEvery: 700), reference: 0))
        #expect(try repeated.append(image(top: 740, height: 480, repeatEvery: 700), reference: 740) == .noOverlap)
        #expect(repeated.height == 480)
    }

    @Test func stationaryCardsChangingBrightnessCannotGrowTheCanvas() throws {
        func cards(_ bright: Bool) throws -> CGImage {
            let ctx = try #require(CGContext(data: nil, width: 220, height: 480, bitsPerComponent: 8,
                                             bytesPerRow: 880, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            func draw(_ y: Int, _ height: Int, _ shade: CGFloat) {
                ctx.setFillColor(CGColor(gray: shade / 255, alpha: 1))
                ctx.fill(CGRect(x: 0, y: y, width: 220, height: height))
            }
            draw(0, 480, bright ? 249 : 240)
            draw(330, 50, bright ? 129 : 120)
            draw(130, 50, bright ? 80 : 120)
            return try #require(ctx.makeImage())
        }
        var stitch = try #require(ScrollStitcher(try cards(false)))
        _ = try stitch.append(cards(true))
        #expect(stitch.height == 480)
    }

    @Test func repeatPatternsAndSizeLimitNeverInventRows() throws {
        var repeated = try #require(ScrollStitcher(try image(top: 0, height: 200, repeatEvery: 22)))
        #expect(try repeated.append(image(top: 7, height: 200, repeatEvery: 22)) == .noOverlap)
        #expect(repeated.height == 200)
        // 下滚 390 与上滚 60 完全相同，不知道方向时两个边缘都不应增长。
        var periodic = try #require(ScrollStitcher(try image(top: 0, height: 480, repeatEvery: 450)))
        #expect(try periodic.append(image(top: 390, height: 480, repeatEvery: 450)) == .noOverlap)
        #expect(periodic.height == 480)
        var limited = try #require(ScrollStitcher(try image(top: 0, height: 200), maximumHeight: 235))
        #expect(try limited.append(image(top: 35, height: 200)) == .appended)
        #expect(try limited.append(image(top: 40, height: 200)) == .limit)
        #expect(limited.height == 235)
    }

    @MainActor @Test func fileListWithRepeatedNamesKeepsDistinctLineNumbers() throws {
        _ = NSApplication.shared
        let w = 1024, h = 1072
        let context = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        for i in 0..<44 {
            let name = String(format: "Report - 2026 - revision %04d.txt", 1085 + i) as NSString
            name.draw(at: CGPoint(x: 20, y: h - 24 - 24 * i),
                      withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 16, weight: .regular), .foregroundColor: NSColor.black])
        }
        NSGraphicsContext.restoreGraphicsState()
        let source = try #require(context.makeImage())
        func part(_ y: Int, _ height: Int = 680) throws -> CGImage {
            try #require(source.cropping(to: CGRect(x: 0, y: y, width: w, height: height)))
        }
        var stitch = try #require(ScrollStitcher(try part(0)))
        for offset in [96, 131, 221] {
            let progress = try stitch.append(part(offset))
            #expect(progress == .appended, "offset \(offset)")
        }
        #expect(stitch.height == 901)
        let expected = try #require(ScrollStitcher(try part(0, 901))?.result())
        #expect(stitch.result()?.dataProvider?.data as Data? == expected.dataProvider?.data as Data?)
    }

    @MainActor
    private func sparseTextPage(repeated: Bool = false, retina: Bool = false) throws -> CGImage {
        let width = retina ? 1032 : 1000, height = 1500
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let labels = ["Maple", "Cedar", "Aspen", "Birch", "Spruce", "Willow"]
        let spacing = repeated ? 180 : 250
        let font = retina ? NSFont.systemFont(ofSize: 38, weight: .medium) : NSFont.systemFont(ofSize: 20)
        let left = retina ? 24 : 12
        let firstBaseline = retina ? 55 : 26
        for (index, label) in labels.enumerated() {
            let row = retina ? String(format: "ROW %03d", index + 1) : "Row \(index + 1)"
            let value = (index + 7) * 2419
            let text = repeated ? "Repeated row" : "\(row)  \(label)\(retina ? "  " : "   ")\(value)"
            (text as NSString).draw(at: CGPoint(x: left, y: height - firstBaseline - index * spacing),
                                    withAttributes: [.font: font, .foregroundColor: NSColor.black])
        }
        NSGraphicsContext.restoreGraphicsState()
        return try #require(context.makeImage())
    }

    @MainActor @Test(arguments: [[270], [330], [420], [270, 600, 850]])
    func sparseTextStitchesAcrossBlankSpace(offsets: [Int]) throws {
        let viewport = 630
        let source = try sparseTextPage()
        func crop(at y: Int, height: Int = viewport) throws -> CGImage {
            try #require(source.cropping(to: CGRect(x: 0, y: y, width: source.width, height: height)))
        }
        var stitch = try #require(ScrollStitcher(try crop(at: 0)))
        for offset in offsets {
            try #require(stitch.append(crop(at: offset)) == .appended)
            #expect(stitch.height == viewport + offset)
        }
        let lastOffset = try #require(offsets.last)
        let expected = try #require(ScrollStitcher(try crop(at: 0, height: viewport + lastOffset))?.result())
        #expect(stitch.result()?.dataProvider?.data as Data? == expected.dataProvider?.data as Data?)
    }

    @MainActor @Test func sparseRepeatedTextCannotBridgeMissingOverlap() throws {
        let source = try sparseTextPage(repeated: true)
        func crop(at y: Int) throws -> CGImage {
            try #require(source.cropping(to: CGRect(x: 0, y: y, width: source.width, height: 630)))
        }
        var stitch = try #require(ScrollStitcher(try crop(at: 0)))
        #expect(try stitch.append(crop(at: 750)) == .noOverlap)
        #expect(stitch.height == 630)
    }

    @MainActor @Test(arguments: [10, 45])
    func smallScrollStepsKeepTheSeamAcrossBlankSpace(step: Int) throws {
        let source = try sparseTextPage(retina: true)
        let viewport = 640, end = 800
        func crop(at offset: Int, height: Int = viewport) throws -> CGImage {
            try #require(source.cropping(to: CGRect(x: 0, y: offset, width: source.width, height: height)))
        }
        var stitch = try #require(ScrollStitcher(try crop(at: 0)))
        let offsets = Array(stride(from: step, to: end, by: step)) + [end]
        for offset in offsets {
            _ = try stitch.append(crop(at: offset))
        }
        #expect(stitch.height == viewport + end)
        let expected = try #require(ScrollStitcher(try crop(at: 0, height: viewport + end))?.result())
        #expect(stitch.result()?.dataProvider?.data as Data? == expected.dataProvider?.data as Data?)
    }

    @MainActor @Test func blinkingCaretAndScrollbarKeepTheFirstFrame() throws {
        let source = try sparseTextPage()
        let viewport = CGRect(x: 0, y: 0, width: source.width, height: 630)
        let first = try #require(source.cropping(to: viewport))
        let context = try #require(CGContext(data: nil, width: first.width, height: first.height, bitsPerComponent: 8,
                                             bytesPerRow: first.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setBlendMode(.copy)
        context.draw(first, in: viewport)
        context.setFillColor(CGColor(gray: 0.4, alpha: 1))
        context.fill(CGRect(x: 57, y: 517, width: 3, height: 24))
        context.fill(CGRect(x: 986, y: 289, width: 12, height: 200))

        let changed = try #require(context.makeImage())
        var stitch = try #require(ScrollStitcher(first))
        let baseline = try #require(stitch.result())
        #expect(stitch.append(changed) == .unchanged)
        #expect(stitch.result()?.dataProvider?.data as Data? == baseline.dataProvider?.data as Data?)

        let scrolled = try #require(source.cropping(to: viewport.offsetBy(dx: 0, dy: 270)))
        #expect(stitch.append(scrolled) == .appended)
        #expect(stitch.height == 900)
    }

    @Test(arguments: [true, false])
    func jumpingAcrossCapturedPagesResumesAtTheVerifiedEdge(assisted: Bool) throws {
        func view(_ y: Int) throws -> CGImage { try image(top: y, height: 320, header: 32, footer: 28) }
        func reference(_ y: Int) -> Int? { assisted ? y : nil }
        var stitch = try #require(ScrollStitcher(try view(0), reference: reference(0)))
        for y in stride(from: 150, through: 900, by: 150) {
            #expect(try stitch.append(view(y), reference: reference(y)) == .appended)
        }
        #expect(try stitch.append(view(1850), reference: reference(1850)) == .noOverlap)
        #expect(try stitch.append(view(171), reference: reference(171)) == .backtracked)
        #expect(stitch.height == 1220 && stitch.pastView == 729)
        #expect(try stitch.append(view(1000), reference: reference(1000)) == .appended)
        let expected = try image(top: 0, height: 1320, header: 32, footer: 28)
        #expect(stitch.result()?.dataProvider?.data as Data? == expected.dataProvider?.data as Data?)
    }

    @Test(arguments: [true, false])
    func trimRestoresOneStickyEndAndCanGrowAgain(up: Bool) throws {
        func view(_ y: Int) throws -> CGImage { try image(top: y, height: 360, header: 50, footer: 80) }
        var stitch = try #require(ScrollStitcher(try view(up ? 310 : 0)))
        for y in (up ? [210, 100, 0] : [100, 210, 310]) {
            #expect(try stitch.append(view(y)) == .appended)
        }
        #expect(stitch.cutAtView() == 0)
        let target = up ? 100 : 210
        #expect(try stitch.append(view(target)) == .backtracked)
        #expect(stitch.pastView == 100)
        #expect(try stitch.append(view(1900)) == .noOverlap)
        #expect(stitch.cutAtView() == 0)
        #expect(try stitch.append(view(target)) == .unchanged)
        #expect(stitch.cutAtView() == 100)
        #expect(stitch.pastView == 0 && stitch.height == 570)
        let trimmed = try image(top: up ? 100 : 0, height: 570, header: 50, footer: 80)
        #expect(stitch.result()?.dataProvider?.data as Data? == trimmed.dataProvider?.data as Data?)
        #expect(try stitch.append(view(up ? 0 : 310)) == .appended)
        let full = try image(top: 0, height: 670, header: 50, footer: 80)
        #expect(stitch.result()?.dataProvider?.data as Data? == full.dataProvider?.data as Data?)
    }

    @Test func relayoutCannotTurnIntoAShortAnimationOrFalseReversal() throws {
        var stitch = try #require(ScrollStitcher(try image(top: 0, height: 480), reference: 0))
        #expect(try stitch.append(image(top: 210, height: 480), reference: 210) == .appended)
        #expect(try stitch.append(image(top: 232, height: 480), reference: 450) == .noOverlap)
        #expect(try stitch.append(image(top: 70, height: 480), reference: 460) == .noOverlap)
        #expect(stitch.height == 690)
        #expect(try stitch.append(image(top: 320, height: 480), reference: 320) == .appended)
        #expect(stitch.height == 800)
    }

    @Test func animatedBannerBeforeFirstScrollCannotGrowTheCanvas() throws {
        let initial = try image(top: 0, height: 480)
        let ctx = try #require(CGContext(data: nil, width: 220, height: 480, bitsPerComponent: 8,
                                         bytesPerRow: 880, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(initial, in: CGRect(x: 0, y: 0, width: 220, height: 480))
        ctx.clip(to: CGRect(x: 0, y: 398, width: 220, height: 50))
        ctx.draw(try image(top: 8, height: 480), in: CGRect(x: 0, y: 0, width: 220, height: 480))
        var stitch = try #require(ScrollStitcher(initial, reference: 0))
        let animated = try #require(ctx.makeImage())
        #expect(stitch.append(animated, reference: 0) == .unchanged)
        #expect(stitch.height == 480)
        #expect(try stitch.append(image(top: 52, height: 480), reference: 52) == .appended)
        #expect(stitch.height == 532)
    }

    @Test func stationaryBarsCannotOverrideTheMovingBody() throws {
        func view(_ y: Int) throws -> CGImage { try image(top: y, height: 480, header: 110, footer: 110) }
        var stitch = try #require(ScrollStitcher(try view(0), reference: 0))
        #expect(try stitch.append(view(100), reference: 0) == .appended)
        #expect(stitch.height == 580)
    }

    @Test func tinyTrackpadStepsAccumulateButJitterDoesNotReverseDirection() {
        var direction = ScrollAutoController.Direction()
        for shift in [4, -3, -3, 0, -3, 2] { direction.record(shift) }
        #expect(direction.lastShift == -9)
        direction.record(6)
        #expect(direction.lastShift == 8)
    }

    @Test func autoWaitsForLoadingAndAcknowledgementThenRecoversOnce() {
        var auto = ScrollAutoController(viewport: 800, lastShift: 0, loading: true, now: 0)
        #expect(auto.next(now: 0.2) == .wait)
        #expect(auto.next(now: 0.4) == .scroll(80))
        #expect(auto.next(now: 0.6) == .wait)
        auto.observe(.appended, shift: 80, loading: true, capturedAt: 0.61, now: 0.61)
        #expect(auto.next(now: 0.8) == .wait)
        #expect(auto.next(now: 1.0) == .scroll(80))
        auto.observe(.noOverlap, shift: 0, loading: false, capturedAt: 1.06, now: 1.06)
        #expect(auto.next(now: 1.35) == .wait)
        #expect(auto.next(now: 1.4) == .scroll(-40))
        #expect(auto.next(now: 1.53) == .wait)
        auto.observe(.backtracked, shift: -18, loading: false, capturedAt: 1.55, now: 1.55)
        #expect(auto.next(now: 1.72) == .wait)
        #expect(auto.next(now: 1.8) == .scroll(60))
        auto.observe(.noOverlap, shift: 0, loading: false, capturedAt: 1.9, now: 1.9)
        #expect(auto.next(now: 2.25) == .stop)
    }

    @Test func autoFollowsDirectionAndStopsOnNoResponseOrTakeover() {
        var auto = ScrollAutoController(viewport: 600, lastShift: -12, loading: false, now: 0)
        #expect(auto.next(now: 0.14) == .scroll(-60))
        var uncertain = auto
        uncertain.observe(.noOverlap, shift: 0, loading: false, capturedAt: 0.2, now: 0.2)
        #expect(uncertain.next(now: 0.6) == .stop)
        var idle = auto
        #expect(idle.next(now: 0.81) == .stop)
        auto.observe(.appended, shift: -200, loading: false, capturedAt: 0.3, now: 0.3)
        #expect(auto.next(now: 0.4) == .scroll(-45))
        auto.observe(.backtracked, shift: 50, loading: false, capturedAt: 0.5, now: 0.5)
        #expect(auto.next(now: 0.6) == .stop)
    }

    @Test func queuedFramesAndStationaryAnimationCannotAcknowledgeAutoScroll() {
        var auto = ScrollAutoController(viewport: 600, lastShift: 0, loading: false, now: 1)
        #expect(auto.next(now: 1.15) == .scroll(60))
        auto.observe(.appended, shift: 40, loading: false, capturedAt: 1.1, now: 1.2)
        #expect(auto.next(now: 1.3) == .wait)
        auto.observe(.noOverlap, shift: 0, loading: false, capturedAt: 1.35, now: 1.4)
        auto.observe(.unchanged, shift: 0, loading: false, capturedAt: 1.45, now: 1.5)
        #expect(auto.next(now: 1.7) == .wait)
        #expect(auto.next(now: 1.85) == .stop)
    }

    @MainActor @Test func autoStartsOffAndConstructsOnlyTaggedVerticalWheelEvents() throws {
        #expect(!ScrollCaptureStatus(height: 480).isAuto)
        let event = try #require(ScrollCaptureSource.scrollEvent(window: 991234, point: CGPoint(x: 120, y: 200), delta: -48))
        #expect(event.type == .scrollWheel && Synthetic.isSynthetic(event))
        #expect(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == -48)
        #expect(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == 0)
        #expect(NSEvent(cgEvent: event)?.windowNumber == 991234)
    }

    @Test func warnsAfterThreeMissesAndClearsWhenOverlapReturns() {
        var overlap = ScrollCaptureOverlap()
        overlap.recordFrame(.noOverlap)
        #expect(!overlap.needsBacktrack)
        overlap.recordFrame(.noOverlap)
        #expect(!overlap.needsBacktrack)
        overlap.recordFrame(.noOverlap)
        #expect(overlap.needsBacktrack)
        overlap.recordFrame(.appended)
        #expect(!overlap.needsBacktrack)
        overlap.recordFrame(.noOverlap)
        #expect(!overlap.needsBacktrack)
    }

    /// 从选区的快捷键进入、完成和取消，都使用独立剪贴板与合成画面。
    @MainActor @Test func captureEntryPreviewAndCancellation() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let first = try image(top: 0, height: 160)
        let middle = try image(top: 100, height: 160)
        let last = try image(top: 200, height: 160)
        var withoutMiddle = try #require(ScrollStitcher(first))
        #expect(withoutMiddle.append(last) == .noOverlap)
        let rect = CGRect(x: -18000, y: -17000, width: first.width, height: first.height)
        let photo = CaptureImage(image: first, size: rect.size)
        var producer: ScrollCaptureSource.Frames.Continuation?
        var stopped = 0
        let clipboard = CaptureClipboard(pasteboard: board)
        let controller = ScreenCaptureController(clipboard: clipboard, makeScrollSource: { region, _ in
            let buffer = ScrollCaptureSource.buffer(width: region.width, height: region.height)
            producer = buffer.continuation
            buffer.continuation.yield(.init(first))
            return ScrollCaptureSource(frames: buffer.stream) {
                stopped += 1
                if (2...5).contains(stopped) { buffer.continuation.yield(.init(last)) }
                if stopped == 5 {
                    board.clearContents()
                    board.setString("newer", forType: .string)
                }
                buffer.continuation.finish()
            }
        }, freeze: { [FrozenScreen(frame: rect, photo: photo, windowRects: [photo.bounds])] })
        defer { controller.cancel() }

        func waitUntil(_ label: String, sourceLocation: SourceLocation = #_sourceLocation, _ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline {
                if ready() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(ready(), "\(label) (stopped=\(stopped), producer=\(producer != nil))", sourceLocation: sourceLocation)
        }
        func start() async throws {
            producer = nil
            controller.start(.image)
            func window() -> NSWindow? { NSApp.windows.first(where: { $0.isVisible && $0.frame == rect && $0.contentView is CaptureCanvas }) }
            try await waitUntil("capture window visible") { window() != nil }
            let panel = try #require(window())
            let canvas = try #require(panel.contentView as? CaptureCanvas)
            let center = CGPoint(x: rect.width / 2, y: rect.height / 2)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let e = try #require(NSEvent.mouseEvent(with: type, location: center, modifierFlags: [], timestamp: 1,
                    windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                panel.sendEvent(e)
            }
            let e = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: 1, windowNumber: panel.windowNumber, context: nil, characters: "l", charactersIgnoringModifiers: "l",
                isARepeat: false, keyCode: KeyCode.l))
            #expect(canvas.handleKey(e))
            try await waitUntil("scroll producer started") { producer != nil }
        }
        board.setString("original", forType: .string)
        let count = board.changeCount
        try await start()
        controller.cancelScrolling()
        #expect(!FrontAppTracker.shared.scrollingCaptureActive.get() && board.changeCount == count)
        #expect(stopped == 1)
        try await start()
        producer?.yield(.init(middle))
        // 模拟点击完成后最后一张画面才抵达，缓冲区应先排空再打开预览。
        try await waitUntil("scroll finished") {
            controller.finishScrolling(.preview)
            return stopped == 2
        }
        func preview() -> ScrollCapturePreview? {
            NSApp.windows.compactMap { w in
                w.isVisible ? (w.contentView as? NSHostingView<ScrollCapturePreview>)?.rootView : nil
            }.first { $0.image.width == first.width }
        }
        try await waitUntil("scroll preview visible") { preview() != nil }
        let result = try #require(preview())
        let expected = try image(top: 0, height: 360)
        #expect(result.image.height == 360 && result.message == nil && board.changeCount == count)
        #expect(result.image.dataProvider?.data as Data? == expected.dataProvider?.data as Data?)
        #expect(stopped == 2)
        result.copy()
        let data = try #require(board.data(forType: .png))
        #expect(NSBitmapImageRep(data: data)?.pixelsHigh == 360 && preview() == nil)
        #expect(clipboard.containsScreenshot)

        // 默认完成直接复制，排空最后一帧后关闭控制条，不创建预览。
        let previousCount = board.changeCount
        try await start()
        producer?.yield(.init(middle))
        try await waitUntil("copied without preview") {
            controller.finishScrolling()
            return board.changeCount != previousCount
        }
        let direct = try #require(board.data(forType: .png))
        #expect(NSBitmapImageRep(data: direct)?.pixelsHigh == 360)
        #expect(stopped == 3 && preview() == nil && !FrontAppTracker.shared.scrollingCaptureActive.get())

        // 结束时才发现最后一帧跨过了整屏，原图留在控制条供选择。
        try await start()
        producer?.yield(.init(last))
        producer?.finish()
        try await waitUntil("stopped on partial capture") { stopped == 4 }
        #expect(preview() == nil && board.data(forType: .png) == direct)
        try await waitUntil("copy confirmed part") {
            controller.finishScrolling()
            return !FrontAppTracker.shared.scrollingCaptureActive.get()
        }
        let partial = try #require(board.data(forType: .png))
        #expect(NSBitmapImageRep(data: partial)?.pixelsHigh == 160 && preview() == nil)

        // 用户在编码前已另行复制。迟到的长图不能覆盖这次复制。
        try await start()
        producer?.yield(.init(middle))
        try await waitUntil("other copy while draining") {
            if stopped < 5 { controller.finishScrolling() }
            return stopped == 5
        }
        try await waitUntil("preview preserved image") {
            controller.finishScrolling(.preview)
            return preview() != nil
        }
        #expect(board.string(forType: .string) == "newer")
        #expect(preview()?.image.height == 360)
        controller.cancel()

        // 等待末帧的图片加载。首个失配帧不应让完成操作过早丢弃稍后抵达的画面。
        try await start()
        producer?.yield(.init(last))
        let beforeRetry = board.changeCount
        try await Task.sleep(for: .milliseconds(100))
        controller.finishScrolling()
        try await Task.sleep(for: .milliseconds(250))
        producer?.yield(.init(middle))
        producer?.yield(.init(last))
        try await waitUntil("late repaint after finish") { board.changeCount != beforeRetry }
        let reconnected = try #require(board.data(forType: .png))
        #expect(NSBitmapImageRep(data: reconnected)?.pixelsHigh == 360)
        #expect(stopped == 6 && preview() == nil)
    }

    @MainActor @Test func lastFrameInvalidatesEarlyCopy() async throws {
        _ = NSApplication.shared
        let first = try image(top: 0, height: 160)
        let final = try image(top: 100, height: 160)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let frame = CGRect(x: -20000, y: -18000, width: 220, height: 160)
        let photo = CaptureImage(image: first, size: frame.size)
        let region = ScrollCaptureRegion(display: 0, screen: frame, photo: photo, selection: photo.bounds)
        let buffer = ScrollCaptureSource.buffer(width: 220, height: 160)
        var closed = false
        let flow = ScrollingCapture(region: region, clipboard: CaptureClipboard(pasteboard: board)) { closed = true }
        defer { flow.close() }
        flow.start { _, _ in
            ScrollCaptureSource(frames: buffer.stream, stop: {
                buffer.continuation.yield(.init(final))
                buffer.continuation.finish()
            })
        }
        buffer.continuation.yield(.init(first))
        try await Task.sleep(for: .milliseconds(300))
        let deadline = ContinuousClock.now + .seconds(5)
        while !closed && ContinuousClock.now < deadline {
            flow.requestFinish()
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(closed)
        let bytes = try #require(board.data(forType: .png))
        let result = try #require(NSBitmapImageRep(data: bytes)?.cgImage)
        let expected = try image(top: 0, height: 260)
        #expect(ScrollStitcher(result)?.result()?.dataProvider?.data as Data? == expected.dataProvider?.data as Data?)
    }

    @MainActor @Test func finishWaitsForPhotoAfterSuccessfulOverlap() async throws {
        _ = NSApplication.shared
        let first = try image(top: 0, height: 480)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let area = CGRect(x: -19000, y: -18000, width: 220, height: 480)
        let region = ScrollCaptureRegion(display: 0, screen: area, photo: CaptureImage(image: first, size: area.size),
                                         selection: CGRect(origin: .zero, size: area.size))
        let buffer = ScrollCaptureSource.buffer(width: 220, height: 480)
        var closed = false
        let flow = ScrollingCapture(region: region, clipboard: CaptureClipboard(pasteboard: board)) { closed = true }
        defer { flow.close() }
        flow.start { _, _ in
            ScrollCaptureSource(frames: buffer.stream, stop: { buffer.continuation.finish() })
        }
        buffer.continuation.yield(.init(first))
        buffer.continuation.yield(.init(try placeholder(top: 250, rows: 270..<460)))
        try await Task.sleep(for: .milliseconds(140))
        flow.requestFinish()
        try await Task.sleep(for: .milliseconds(250))
        buffer.continuation.yield(.init(try image(top: 250, height: 480)))
        let deadline = ContinuousClock.now + .seconds(4)
        while !closed && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(closed)
        let png = try #require(board.data(forType: .png))
        let finished = try #require(NSBitmapImageRep(data: png)?.cgImage)
        let expected = try image(top: 0, height: 730)
        #expect(ScrollStitcher(finished)?.result()?.dataProvider?.data as Data? == expected.dataProvider?.data as Data?)
    }

    @Test func regionUsesDisplayLocalPointsForScreenCaptureKit() throws {
        let cg = try image(top: 0, height: 180)
        let photo = CaptureImage(image: cg, size: CGSize(width: 110, height: 90))
        let frame = CGRect(x: -110, y: 170, width: 110, height: 90)
        let region = ScrollCaptureRegion(display: 2, screen: frame, photo: photo,
                                        selection: CGRect(x: 10.25, y: 20.25, width: 31.25, height: 45))
        #expect(region.source == CGRect(x: 10, y: 24.5, width: 31.5, height: 45.5))
        #expect(region.area == CGRect(x: -100, y: 190, width: 31.5, height: 45.5))
        #expect(region.width == 63 && region.height == 91)
    }

    @Test func takeResultResetsHeightAndReleasesBuffer() throws {
        let first = try image(top: 0, height: 160)
        let second = try image(top: 100, height: 160)
        var stitch = try #require(ScrollStitcher(first))
        #expect(stitch.append(second) == .appended)
        #expect(stitch.height == 260)
        let rawTaken = stitch.takeResult()
        let taken = try #require(rawTaken)
        #expect(taken.height == 260)
        #expect(stitch.height == 0)
        #expect(stitch.result() == nil)
    }
}
