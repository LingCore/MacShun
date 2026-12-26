// SPDX-License-Identifier: MIT

import Vision

enum CaptureCodes {
    static func read(_ image: CGImage) throws -> [String] {
        let request = VNDetectBarcodesRequest()
        try VNImageRequestHandler(cgImage: image).perform([request])
        var seen = Set<String>()
        return (request.results ?? []).sorted {
            if $0.boundingBox.midY != $1.boundingBox.midY { return $0.boundingBox.midY > $1.boundingBox.midY }
            return $0.boundingBox.midX < $1.boundingBox.midX
        }.compactMap {
            guard let text = $0.payloadStringValue, !text.isEmpty, seen.insert(text).inserted else { return nil }
            return text
        }
    }
}

extension CaptureCodes {
    struct Match {
        let text: String
        let box: CGRect
    }

    /// 自动提示只查 QR，缩小大选区。Q 键仍在完整导出图上识别所有码。
    static func quickScan(_ image: CGImage) throws -> [Match] {
        let factor = min(1, 1600 / CGFloat(max(image.width, image.height)))
        var source = image
        if factor < 1 {
            let w = max(1, Int(CGFloat(image.width) * factor)), h = max(1, Int(CGFloat(image.height) * factor))
            guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return [] }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let smaller = context.makeImage() else { return [] }
            source = smaller
        }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: source).perform([request])
        return Array((request.results ?? []).compactMap { item -> Match? in
            guard let value = item.payloadStringValue, !value.isEmpty else { return nil }
            return Match(text: value, box: item.boundingBox)
        }.prefix(5))
    }
}
