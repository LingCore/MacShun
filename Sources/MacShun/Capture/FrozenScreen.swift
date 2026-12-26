// SPDX-License-Identifier: MIT

import AppKit
import ScreenCaptureKit

struct FrozenScreen {
    let frame: CGRect
    let photo: CaptureImage
    let windowRects: [CGRect]
    let windowTargets: [CaptureWindowTarget]
    let axFrame: CGRect
    var displayID: CGDirectDisplayID = 0
    var capturedCursor: CapturedCursorOverlay? = nil

    init(
        frame: CGRect,
        photo: CaptureImage,
        windowRects: [CGRect],
        windowTargets: [CaptureWindowTarget] = [],
        axFrame: CGRect? = nil,
        displayID: CGDirectDisplayID = 0,
        capturedCursor: CapturedCursorOverlay? = nil
    ) {
        self.frame = frame
        self.photo = photo
        self.windowRects = windowRects
        self.windowTargets = windowTargets.isEmpty
            ? windowRects.enumerated().map { CaptureWindowTarget.synthetic($0.element, id: CGWindowID($0.offset + 1)) }
            : windowTargets
        self.axFrame = axFrame ?? frame
        self.displayID = displayID
        self.capturedCursor = capturedCursor
    }

    // 只复用显示器描述，不留窗口、冻结像素或授权状态。热插拔、切换空间和睡眠时失效。
    @MainActor private static var recent: (screens: [ScreenGeometry.Screen], displays: [SCDisplay], expiry: ContinuousClock.Instant)?
    @MainActor private static var generation = 0

    @MainActor static func invalidateDisplays() {
        generation &+= 1
        recent = nil
    }

    private static func displays(_ cached: [SCDisplay]?) async throws -> [SCDisplay] {
        if let cached { return cached }
        return try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true).displays
    }

    /// 首次主动截图时系统请求权限。所有屏幕并行取图，选区面板在最后一张完成后才出现。
    @MainActor static func captureAll(excludingWindowIDs: Set<CGWindowID> = []) async throws -> [FrozenScreen] {
        // 冻结前立刻快照系统光标位置与图像，供本次截图按需切换显示光标（M / 工具栏按钮）。
        let pointerScreenLoc = NSEvent.mouseLocation
        let systemCursor = NSCursor.currentSystem
        let cursorScale = CaptureCursorImage.magnification(in: UserDefaults(suiteName: "com.apple.universalaccess"))
        let screens = ScreenGeometry.screens()
        guard !screens.isEmpty else { throw CaptureError.noDisplay }
        let allScreenAXFrames = screens.map(\.frame)
        let epoch = generation
        let cached = recent.flatMap { $0.screens == screens && $0.expiry > .now ? $0.displays : nil }
        let start = ProcessInfo.processInfo.systemUptime
        async let lookup = displays(cached)
        let (rawWindows, dockPID) = CaptureWindowSnapshot.rawWindows()
        // Dock 是辅助命中信息，慢响应不能拖住整组截图。过期结果只写本轮的临时容器。
        let dock = Locked<CGRect?>(nil)
        if let dockPID {
            Task.detached(priority: .userInitiated) {
                dock.set(CaptureWindowSnapshot.fetchDockBarRect(pid: dockPID))
            }
        }
        var available = try await lookup
        let ready = ProcessInfo.processInfo.systemUptime
        guard epoch == generation else { throw CaptureError.noDisplay }
        let captured: [(ScreenGeometry.Screen, CGRect, CaptureImage)]
        do {
            captured = try await capture(screens, using: available)
        } catch {
            guard cached != nil, epoch == generation, !Task.isCancelled, CGPreflightScreenCaptureAccess() else { throw error }
            recent = nil
            available = try await displays(nil)
            guard epoch == generation else { throw CaptureError.noDisplay }
            captured = try await capture(screens, using: available)
        }
        guard epoch == generation else { throw CaptureError.noDisplay }
        if cached == nil || recent == nil {
            recent = (screens, available, .now + .seconds(45))
        }
        let lookupMs = Int((ready - start) * 1000)
        let grabMs = Int((ProcessInfo.processInfo.systemUptime - ready) * 1000)
        Log.capture.info("capture.freeze cached=\(cached != nil, privacy: .public) lookupMs=\(lookupMs, privacy: .public) grabMs=\(grabMs, privacy: .public)")
        let dockBarRect = dock.get()
        let ownPID = getpid()
        return captured.map { screen, frame, photo in
            let targets = CaptureWindowSnapshot.targets(
                from: rawWindows,
                in: screen.frame,
                allScreens: allScreenAXFrames,
                excludedWindowIDs: excludingWindowIDs,
                ownPID: ownPID,
                dockBarRect: dockBarRect
            )
            let cursorOverlay: CapturedCursorOverlay?
            if let systemCursor, frame.contains(pointerScreenLoc) {
                let backingScale = max(1, CGFloat(photo.image.width) / max(1, frame.width))
                if let cursorImg = CaptureCursorImage(cursor: systemCursor, magnification: cursorScale, backingScale: backingScale) {
                    let localX = pointerScreenLoc.x - frame.minX
                    let localY = pointerScreenLoc.y - frame.minY
                    let drawRect = CGRect(
                        x: localX - cursorImg.anchor.x * cursorImg.size.width,
                        y: localY - cursorImg.anchor.y * cursorImg.size.height,
                        width: cursorImg.size.width,
                        height: cursorImg.size.height
                    )
                    cursorOverlay = CapturedCursorOverlay(image: cursorImg.bitmap, drawRect: drawRect)
                } else {
                    cursorOverlay = nil
                }
            } else {
                cursorOverlay = nil
            }
            return FrozenScreen(
                frame: frame,
                photo: photo,
                windowRects: targets.map(\.localRect),
                windowTargets: targets,
                axFrame: screen.frame,
                displayID: screen.id,
                capturedCursor: cursorOverlay
            )
        }
    }

    @MainActor private static func capture(_ screens: [ScreenGeometry.Screen], using displays: [SCDisplay]) async throws
        -> [(ScreenGeometry.Screen, CGRect, CaptureImage)] {
        return try await withThrowingTaskGroup(
            of: (ScreenGeometry.Screen, CGRect, CaptureImage).self
        ) { group in
            for screen in screens {
                guard let display = displays.first(where: { $0.displayID == screen.id }) else {
                    throw CaptureError.noDisplay
                }
                let frame = ScreenGeometry.appKitRect(screen.frame)
                let filter = SCContentFilter(display: display, excludingWindows: [])
                if #available(macOS 14.2, *) { filter.includeMenuBar = true }
                let config = SCStreamConfiguration()
                config.width = Int((frame.width * CGFloat(filter.pointPixelScale)).rounded())
                config.height = Int((frame.height * CGFloat(filter.pointPixelScale)).rounded())
                config.showsCursor = false
                group.addTask {
                    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    return (screen, frame, CaptureImage(image: image, size: frame.size))
                }
            }
            var result: [(ScreenGeometry.Screen, CGRect, CaptureImage)] = []
            for try await item in group { result.append(item) }
            return result
        }
    }

    private enum CaptureError: LocalizedError {
        case noDisplay
        var errorDescription: String? { L("显示器已更改，请重新截图。") }
    }
}
