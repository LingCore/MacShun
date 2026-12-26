// SPDX-License-Identifier: MIT

import AppKit

@MainActor
final class CaptureCodeHints {
    private static let queue = DispatchQueue(label: "MacShun.QR", qos: .utility)
    private var work: DispatchWorkItem?
    private var request: CGRect?
    private var queuedImage: Locked<CGImage?>?
    private var buttons: [NSButton] = []
    private var matches: [CaptureCodes.Match] = []
    private weak var canvas: CaptureCanvas?

    func cancel() {
        work?.cancel()
        work = nil
        queuedImage?.set(nil)
        queuedImage = nil
        request = nil
        matches.removeAll()
        buttons.forEach { $0.removeFromSuperview() }
        buttons.removeAll()
    }

    func update(canvas: CaptureCanvas, rect: CGRect) {
        let pixels = canvas.photo.pixelRect(rect)
        guard min(pixels.width, pixels.height) >= 40 else { cancel(); return }
        if request == pixels {
            if !matches.isEmpty { placeButtons(in: canvas) }
            return
        }
        cancel()
        self.canvas = canvas
        request = pixels
        // 延时期间不持有冻结图。选区失效时也不在串行队列上堆积大图。
        let delayed = DispatchWorkItem { [weak self, weak canvas] in
            guard let self, let canvas, self.request == pixels, canvas.window?.isVisible == true,
                  let crop = canvas.photo.image.cropping(to: pixels) else { return }
            let origin = canvas.photo.id
            let pending = Locked<CGImage?>(crop)
            self.queuedImage = pending
            let job = DispatchWorkItem { [weak self, weak canvas] in
                guard let input = pending.update({ image in
                    defer { image = nil }
                    return image
                }) else { return }
                let results = (try? CaptureCodes.quickScan(input)) ?? []
                DispatchQueue.main.async { [weak self, weak canvas] in
                    guard let self, let canvas, canvas.window?.isVisible == true,
                          canvas.photo.id == origin, self.request == pixels, self.queuedImage === pending else { return }
                    self.queuedImage = nil
                    self.work = nil
                    self.matches = results
                    self.placeButtons(in: canvas)
                }
            }
            self.work = job
            Self.queue.async(execute: job)
        }
        work = delayed
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300), execute: delayed)
    }

    private func placeButtons(in canvas: CaptureCanvas) {
        guard let request else { return }
        let rect = canvas.photo.pointRect(request)
        var blocked = canvas.codeObstacles
        var shown = 0
        for (index, result) in matches.enumerated() {
            let x = rect.minX + result.box.maxX * rect.width
            let y = rect.minY + result.box.maxY * rect.height
            let candidates = [CGPoint(x: x + 6, y: y - 28), CGPoint(x: x - 28, y: y + 6),
                              CGPoint(x: x - 30, y: y - 30), CGPoint(x: x - result.box.width * rect.width - 34, y: y - 28)]
            guard let frame = candidates.map({ CGRect(origin: $0, size: CGSize(width: 28, height: 28)).integral })
                .first(where: { f in canvas.bounds.insetBy(dx: 4, dy: 4).contains(f) &&
                    !blocked.contains(where: { $0.insetBy(dx: -5, dy: -5).intersects(f) }) }) else { continue }
            if shown == buttons.count {
                let button = NSButton(image: NSImage(systemSymbolName: "qrcode", accessibilityDescription: nil)!,
                                      target: self, action: #selector(copyCode(_:)))
                button.image = button.image?.withSymbolConfiguration(.init(pointSize: 16, weight: .medium))
                button.bezelStyle = .regularSquare
                button.isBordered = false
                button.wantsLayer = true
                button.layer?.backgroundColor = CGColor(gray: 0.09, alpha: 0.91)
                button.layer?.cornerRadius = 7
                button.contentTintColor = .white
                button.toolTip = L("复制二维码内容")
                button.setAccessibilityLabel(L("复制二维码内容"))
                buttons.append(button)
                canvas.addSubview(button)
            }
            let button = buttons[shown]
            button.tag = index
            button.frame = frame
            button.isHidden = false
            blocked.append(frame)
            shown += 1
        }
        for button in buttons.dropFirst(shown) { button.isHidden = true }
    }

    @objc private func copyCode(_ sender: NSButton) {
        guard let canvas, canvas.window?.isVisible == true, buttons.contains(sender),
              !sender.isHidden, matches.indices.contains(sender.tag) else { return }
        let board = canvas.imagePasteboard
        board.clearContents()
        canvas.showNotice(board.setString(matches[sender.tag].text, forType: .string) ? L("已复制码内容") : L("未能写入剪贴板"))
    }
}
