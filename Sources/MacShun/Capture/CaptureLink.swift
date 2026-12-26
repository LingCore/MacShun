// SPDX-License-Identifier: MIT

import Foundation

/// 只将整段文字为单个网站地址的 OCR 结果作为候选。用户点击后才打开。
enum CaptureLink {
    static func parse(_ text: String) -> URL? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.utf8.count <= 4096, !raw.contains(where: \.isWhitespace),
              !raw.contains("\\"), raw.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        let input = raw.contains("://") ? raw : "https://" + raw
        guard let parts = URLComponents(string: input), ["http", "https"].contains(parts.scheme?.lowercased()),
              parts.user == nil, parts.password == nil, let host = parts.host, !host.contains("%"),
              host.contains("."), host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  !label.isEmpty && label.first != "-" && label.last != "-" &&
                      label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
              }), host.split(separator: ".").last?.count ?? 0 >= 2,
              parts.url?.host != nil else { return nil }
        return parts.url
    }
}
