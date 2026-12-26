// SPDX-License-Identifier: MIT

import AppKit

/// 每次输出拥有独立的不可变像素。并发复制、存盘共享同一编码，提供数据时只填充原来的
/// NSPasteboardItem，不会把迟到的结果写到用户下一次复制的剪贴板上。
final class PreparedPNG: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private static let queue = DispatchQueue(label: "MacShun.output.png", qos: .userInitiated)
    private static let requested = DispatchQueue(label: "MacShun.output.requested", qos: .userInitiated)
    private let condition = NSCondition()
    private var pending: CGImage?
    private var completed = false
    private var bytes: Data?

    init(data: Data) {
        bytes = data
        completed = true
        super.init()
    }

    init(_ image: CGImage) {
        pending = image
        super.init()
        Self.queue.async { [weak self] in
            guard let self, let image = self.claim() else { return }
            self.encode(image)
        }
    }

    // 连续截图时，已被请求但还未开始的图片可以越过旧任务。两条串行队列共用一次认领，
    // 最多两张同时编码，同一张始终只编码一次。
    private func claim() -> CGImage? {
        condition.lock()
        defer { pending = nil; condition.unlock() }
        return pending
    }

    private func encode(_ image: CGImage) {
        let data = CaptureImage.pngData(image)
        condition.lock()
        bytes = data
        completed = true
        condition.broadcast()
        condition.unlock()
    }

    var isComplete: Bool {
        condition.lock()
        defer { condition.unlock() }
        return completed
    }

    func data() -> Data? {
        if let image = claim() { Self.requested.async { self.encode(image) } }
        condition.lock()
        defer { condition.unlock() }
        while !completed { condition.wait() }
        return bytes
    }

    // 贴图复制也需要在退出前兑现，但不应触发截图专属的 Ctrl+V。
    private static let pendingGeneral = Locked<Int?>(nil)

    static func finishPendingCopy() {
        guard let count = pendingGeneral.get(), NSPasteboard.general.changeCount == count else { return }
        _ = NSPasteboard.general.data(forType: .png)
    }

    func write(to board: NSPasteboard) -> Int? {
        let item = NSPasteboardItem()
        guard offer(to: item) else { return nil }
        let count = board.clearContents()
        guard board.writeObjects([item]) else { return nil }
        if board === NSPasteboard.general { Self.pendingGeneral.set(count) }
        return count
    }

    private func offer(to item: NSPasteboardItem) -> Bool {
        condition.lock()
        let data = bytes
        let done = completed
        condition.unlock()
        if let data { return item.setData(data, forType: .png) }
        if done { return false }
        return item.setDataProvider(self, forTypes: [.png])
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        if type == .png, let data = data() { item.setData(data, forType: type) }
    }
}
