// SPDX-License-Identifier: MIT

import AppKit
import ImageIO

/// 展开面板画廊视图的异步缩略图缓存：
/// - 使用 `CGImageSourceCreateThumbnailAtIndex` 直接按目标像素降采样并自动应用 EXIF 方向，不整图解码；
/// - 跳过 iCloud 占位文件（`SF_DATALESS`）、超 128 MB 或超 1 亿像素大图及非本地卷，防止意外触发云盘下载或 OOM；
/// - 采用 LIFO 栈调度，快速滚动时优先渲染当前视口内的图片，离屏请求立刻取消。
@MainActor
final class FileThumbnailCache {
    nonisolated static let maxFileBytes: Int64 = 128 * 1024 * 1024
    private static let rasterExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "tiff", "tif", "bmp", "avif", "ico", "icns", "dng", "raw",
    ]
    private static let maxNegativeCache = 2_000
    private static let maxConcurrentWorkers = 3

    private final class PendingRequest {
        let id = UUID()
        let path: String
        let maxPixelSize: Int
        let completion: @MainActor (NSImage?) -> Void
        let cancelled = Locked(false)

        init(path: String, maxPixelSize: Int, completion: @escaping @MainActor (NSImage?) -> Void) {
            self.path = path
            self.maxPixelSize = maxPixelSize
            self.completion = completion
        }
    }

    final class Token {
        fileprivate let cancelled: Locked<Bool>
        fileprivate init(cancelled: Locked<Bool>) { self.cancelled = cancelled }
        func cancel() { cancelled.set(true) }
    }

    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 240
        c.totalCostLimit = 48 * 1024 * 1024
        return c
    }()
    private var misses = Set<String>()
    private var stack: [PendingRequest] = []
    private var activeWorkers = 0
    private let workerQueue = DispatchQueue(label: "MacShun.FileSearch.thumbnails", qos: .utility, attributes: .concurrent)

    static func isSupportedImage(path: String, isDirectory: Bool) -> Bool {
        guard !isDirectory else { return false }
        let ext = (path as NSString).pathExtension.lowercased()
        return rasterExtensions.contains(ext)
    }

    static func bucketPixelSize(for tilePoints: CGFloat, scale: CGFloat = NSScreen.main?.backingScaleFactor ?? 2) -> Int {
        let raw = Int(ceil(tilePoints * min(max(scale, 1), 2)))
        let clamped = min(max(raw, 128), 512)
        // 按 64px 分桶，拖动滑块时尽量复用已有缩略图。
        return ((clamped + 63) / 64) * 64
    }

    private static func cacheKey(path: String, maxPixelSize: Int) -> String {
        "\(maxPixelSize)|\(path)"
    }

    func cachedImage(for path: String, maxPixelSize: Int) -> NSImage? {
        cache.object(forKey: Self.cacheKey(path: path, maxPixelSize: maxPixelSize) as NSString)
    }

    @discardableResult
    func requestThumbnail(for path: String, maxPixelSize: Int, completion: @escaping @MainActor (NSImage?) -> Void) -> Token? {
        let key = Self.cacheKey(path: path, maxPixelSize: maxPixelSize)
        if let hit = cache.object(forKey: key as NSString) {
            completion(hit)
            return nil
        }
        if misses.contains(key) {
            completion(nil)
            return nil
        }
        let req = PendingRequest(path: path, maxPixelSize: maxPixelSize, completion: completion)
        stack.append(req)
        drainQueue()
        return Token(cancelled: req.cancelled)
    }

    func clear() {
        for req in stack { req.cancelled.set(true) }
        stack.removeAll()
        cache.removeAllObjects()
        misses.removeAll()
    }

    private func drainQueue() {
        while activeWorkers < Self.maxConcurrentWorkers, let req = popNextLiveRequest() {
            activeWorkers += 1
            let path = req.path
            let maxPx = req.maxPixelSize
            let cancelled = req.cancelled
            let completion = req.completion
            workerQueue.async { [weak self] in
                let image: NSImage? = cancelled.get() ? nil : Self.decodeThumbnail(at: path, maxPixelSize: maxPx)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.activeWorkers = max(0, self.activeWorkers - 1)
                    if !cancelled.get() {
                        let key = Self.cacheKey(path: path, maxPixelSize: maxPx)
                        if let image {
                            let cost = max(32_768, Int(image.size.width * image.size.height * 4))
                            self.cache.setObject(image, forKey: key as NSString, cost: cost)
                        } else {
                            if self.misses.count >= Self.maxNegativeCache { self.misses.removeAll(keepingCapacity: true) }
                            self.misses.insert(key)
                        }
                        completion(image)
                    }
                    self.drainQueue()
                }
            }
        }
    }

    private func popNextLiveRequest() -> PendingRequest? {
        while let req = stack.popLast() {
            if !req.cancelled.get() { return req }
        }
        return nil
    }

    nonisolated static func decodeThumbnail(at path: String, maxPixelSize: Int) -> NSImage? {
        var st = stat()
        guard lstat(path, &st) == 0,
              st.st_mode & S_IFMT == S_IFREG,
              st.st_size > 0,
              st.st_size <= maxFileBytes,
              st.st_flags & 0x4000_0000 == 0 else { return nil } // SF_DATALESS（iCloud 未下载占位）
        let url = URL(fileURLWithPath: path)
        if path.hasPrefix("/Volumes/"),
           (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false {
            return nil
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              ClipboardImage.withinPixelLimit(source) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}
