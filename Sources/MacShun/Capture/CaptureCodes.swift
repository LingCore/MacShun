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
