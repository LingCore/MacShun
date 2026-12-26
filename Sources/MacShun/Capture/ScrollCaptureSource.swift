// SPDX-License-Identifier: MIT

import AppKit
import CoreImage
import ScreenCaptureKit

/// 长截图只取一块屏幕内的选区。输出尺寸和第一个冻结选区使用同一套像素换算。
struct ScrollCaptureRegion {
    let display: CGDirectDisplayID
    let screen: CGRect
    let area: CGRect            // 全局 AppKit 点，用于放置提示和选区框
    let source: CGRect          // ScreenCaptureKit 显示器内左上原点的点
    let width: Int
    let height: Int

    init(display: CGDirectDisplayID, screen: CGRect, photo: CaptureImage, selection: CGRect) {
        self.display = display
        self.screen = screen
        let pixel = photo.pixelRect(selection)
        let sx = screen.width / CGFloat(photo.image.width), sy = screen.height / CGFloat(photo.image.height)
        source = CGRect(x: pixel.minX * sx, y: pixel.minY * sy, width: pixel.width * sx, height: pixel.height * sy)
        area = CGRect(x: screen.minX + source.minX, y: screen.maxY - source.maxY, width: source.width, height: source.height)
        width = Int(pixel.width)
        height = Int(pixel.height)
    }
}

enum ScrollCaptureError: LocalizedError {
    case screenChanged, windowChanged, noImage
    var errorDescription: String? {
        switch self {
        case .screenChanged: L("显示器已更改，请重新截图。")
        case .windowChanged: L("选区里的窗口已改变。")
        case .noImage: L("无法生成图片，请重新选择区域。")
        }
    }
}

struct ScrollCaptureSource {
    struct Sample {
        let image: CGImage
        let reference: Int?
        let capturedAt: TimeInterval

        init(_ image: CGImage, reference: Int? = nil, capturedAt: TimeInterval = ProcessInfo.processInfo.systemUptime) {
            self.capturedAt = capturedAt
            self.image = image
            self.reference = reference
        }
    }
    typealias Frames = AsyncThrowingStream<Sample, Error>
    typealias Factory = @MainActor (ScrollCaptureRegion, Set<CGWindowID>) async throws -> ScrollCaptureSource

    let frames: Frames
    var scrollBy: (@MainActor (Int) -> Bool)?
    let stop: @MainActor () -> Void

    static func buffer(width: Int, height: Int) -> (stream: Frames, continuation: Frames.Continuation) {
        // 保留最近的中间帧。大选区按内存预算缩短队列，仍可留下一帧等待拼接。
        let capacity = max(1, min(12, (64 * 1024 * 1024) / (width * height * 4)))
        return Frames.makeStream(bufferingPolicy: .bufferingNewest(capacity))
    }

    private struct Target: Equatable {
        let id: CGWindowID
        let pid: pid_t
        let bounds: CGRect
    }

    @MainActor static func stream(for region: ScrollCaptureRegion, excluding ids: Set<CGWindowID>) async throws -> Self {
        guard region.width >= ScrollStitcher.minimumSide, region.height >= ScrollStitcher.minimumSide,
              region.height <= ScrollStitcher.heightLimit,
              region.width <= ScrollStitcher.pixelLimit / region.height else { throw ScrollCaptureError.noImage }
        let center = ScreenGeometry.axPoint(CGPoint(x: region.area.midX, y: region.area.midY))
        let target = window(at: center)
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == region.display }) else { throw ScrollCaptureError.screenChanged }
        // 排除本程序的取景窗和操作条；本程序里其他正在截图的窗口仍可见。
        guard let app = content.applications.first(where: { $0.processID == getpid() }) else { throw ScrollCaptureError.noImage }
        let retained = content.windows.filter { $0.owningApplication?.processID == app.processID && !ids.contains($0.windowID) }
        let filter = SCContentFilter(display: display, excludingApplications: [app], exceptingWindows: retained)
        if #available(macOS 14.2, *) { filter.includeMenuBar = true }
        let config = SCStreamConfiguration()
        config.sourceRect = region.source
        config.width = region.width
        config.height = region.height
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        // 图片在两帧之间加载完时，过渡帧可能是唯一可用的重叠。每帧不超过
        // 16 MiB 时队列能保留至少四帧；大选区沿用 30 Hz，避免内存和处理延迟陡增。
        let smallFrame = region.width * region.height <= 4 * 1024 * 1024
        config.minimumFrameInterval = CMTime(value: 1, timescale: smallFrame ? 60 : 30)
        let buffer = buffer(width: region.width, height: region.height)
        let receiver = ScrollFrameReceiver(width: region.width, height: region.height, frames: buffer.continuation) {
            Self.window(at: center) == target
        }
        if let target {
            let area = CGRect(x: center.x - region.area.width / 2, y: center.y - region.area.height / 2,
                              width: region.area.width, height: region.area.height)
            let scale = CGFloat(region.height) / region.area.height
            receiver.queue.async { receiver.prepareProbe(pid: target.pid, area: area, scale: scale) }
        }
        let stream = SCStream(filter: filter, configuration: config, delegate: receiver)
        try stream.addStreamOutput(receiver, type: .screen, sampleHandlerQueue: receiver.queue)
        do {
            try await stream.startCapture()
            try Task.checkCancellation()
        } catch {
            buffer.continuation.finish()
            try? stream.removeStreamOutput(receiver, type: .screen)
            try? await stream.stopCapture()
            throw error
        }
        // 等待首帧时显示器可能休眠或拒绝输出，避免控制条一直停在准备中。
        receiver.queue.asyncAfter(deadline: .now() + 3) {
            if !receiver.hasFrame { buffer.continuation.finish(throwing: ScrollCaptureError.noImage) }
        }
        // 只向取景开始时的目标进程发送滚轮。无需移动指针、激活窗口或全局投递。
        let scroll: @MainActor (Int) -> Bool = { pixels in
            guard let target, target.pid > 0, target.pid != getpid(),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid,
                  NSEvent.pressedMouseButtons == 0,
                  NSEvent.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  CGPreflightPostEventAccess(), window(at: center) == target else { return false }
            let points = Double(pixels) * region.area.height / Double(region.height)
            let delta = -pixels.signum() * max(1, Int(abs(points).rounded()))
            let local = CGPoint(x: center.x - target.bounds.minX, y: center.y - target.bounds.minY)
            guard let event = scrollEvent(window: target.id, point: local, delta: Int32(delta)) else { return false }
            event.postToPid(target.pid)
            return true
        }
        return Self(frames: buffer.stream, scrollBy: scroll) {
            buffer.continuation.finish()
            try? stream.removeStreamOutput(receiver, type: .screen)
            Task { try? await stream.stopCapture() }
        }
    }

    /// 跨进程直接发送裸滚轮时 AppKit 会收到窗口号 0。借用带窗口号的事件构造器，
    /// 仅发送转换后的滚轮。目标窗口左上角为原点，不能再写全局 location（会清除局部坐标）。
    @MainActor static func scrollEvent(window: CGWindowID, point: CGPoint, delta: Int32) -> CGEvent? {
        guard let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                  wheel1: delta, wheel2: 0, wheel3: 0),
              let event = NSEvent.mouseEvent(with: .mouseMoved, location: ScreenGeometry.axPoint(point),
                                             modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: Int(window), context: nil, eventNumber: 0,
                                             clickCount: 0, pressure: 0)?.cgEvent?.copy() else { return nil }
        event.type = .scrollWheel
        event.flags = []
        for field: CGEventField in [.scrollWheelEventIsContinuous, .scrollWheelEventDeltaAxis1,
                                    .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventPointDeltaAxis1] {
            event.setIntegerValueField(field, value: wheel.getIntegerValueField(field))
        }
        event.setIntegerValueField(.eventSourceUserData, value: Synthetic.marker)
        return event
    }

    private static func window(at point: CGPoint) -> Target? {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        for row in rows ?? [] {
            guard row[kCGWindowLayer as String] as? Int == 0,
                  (row[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let id = row[kCGWindowNumber as String] as? CGWindowID,
                  let dict = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict), rect.contains(point) else { continue }
            return Target(id: id, pid: row[kCGWindowOwnerPID as String] as? pid_t ?? 0, bounds: rect)
        }
        return nil
    }
}

// 可变状态只在 sampleHandlerQueue 上访问。停止回调只结束线程安全的 continuation。
private final class ScrollFrameReceiver: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "MacShun.ScrollCapture.Frames", qos: .userInitiated)
    private let width: Int
    private let height: Int
    private let frames: ScrollCaptureSource.Frames.Continuation
    private let targetIsUnchanged: @Sendable () -> Bool
    private let context = CIContext(options: [.cacheIntermediates: false])
    private(set) var hasFrame = false  // 只在 queue 上访问
    private var probe: ScrollReferenceProbe?
    private var lastTargetCheck: Double = 0  // 只在 queue 上访问

    init(width: Int, height: Int, frames: ScrollCaptureSource.Frames.Continuation,
         targetIsUnchanged: @escaping @Sendable () -> Bool) {
        self.width = width
        self.height = height
        self.frames = frames
        self.targetIsUnchanged = targetIsUnchanged
    }

    func prepareProbe(pid: pid_t, area: CGRect, scale: CGFloat) {
        probe = ScrollReferenceProbe(pid: pid, area: area, scale: scale)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        autoreleasepool {
            guard type == .screen, sampleBuffer.isValid, let pixels = sampleBuffer.imageBuffer,
                  let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]],
                  let rawStatus = attachments.first?[.status] as? Int,
                  let status = SCFrameStatus(rawValue: rawStatus),
                  status == .complete || status == .started else { return }
            // 每秒核对 4 次目标窗口，避免 30Hz 频繁向 WindowServer 拉取全系统窗口列表。
            let now = ProcessInfo.processInfo.systemUptime
            if lastTargetCheck == 0 || now - lastTargetCheck >= 0.25 {
                lastTargetCheck = now
                guard targetIsUnchanged() else { frames.finish(throwing: ScrollCaptureError.windowChanged); return }
            }
            guard CVPixelBufferGetWidth(pixels) == width, CVPixelBufferGetHeight(pixels) == height else {
                frames.finish(throwing: ScrollCaptureError.screenChanged)
                return
            }
            // 积压帧不匹配更晚的元素位置；读不到或权限未授予时沿用图像匹配。
            var reference: Int?
            var capturedAt = now
            if let stamp = attachments.first?[.displayTime] as? UInt64 {
                let time = CMClockMakeHostTimeFromSystemUnits(stamp)
                let elapsed = CMClockGetTime(CMClockGetHostTimeClock()) - time
                if elapsed.seconds.isFinite { capturedAt -= max(0, elapsed.seconds) }
                if (0...0.016).contains(elapsed.seconds) { reference = probe?.read() }
            }
            let input = CIImage(cvPixelBuffer: pixels)
            guard let image = context.createCGImage(input, from: input.extent) else {
                frames.finish(throwing: ScrollCaptureError.noImage)
                return
            }
            hasFrame = true
            frames.yield(.init(image, reference: reference, capturedAt: capturedAt))
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        frames.finish(throwing: error)
    }
}
