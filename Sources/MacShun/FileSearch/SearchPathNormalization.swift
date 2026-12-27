// SPDX-License-Identifier: MIT

import Foundation

/// SQLite 的 BINARY 逐字节比较，查找键统一使用 NFC，保留原始拼写供文件系统访问。
enum SearchPathNormalization {
    /// 纯 ASCII 与基本汉字区 U+4E00…U+9FFF 的任意组合已经是 NFC。
    /// 只认这两类完整 UTF-8 序列；其他字符一律交给系统，尤其是组合符号、假名与韩文。
    static func knownNFC(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var i = 0
        while i < bytes.count {
            let first = bytes[i]
            if first < 0x80 { i += 1; continue }
            guard (0xE4...0xE9).contains(first), bytes.count - i >= 3,
                  bytes[i + 1] & 0xC0 == 0x80, bytes[i + 2] & 0xC0 == 0x80,
                  first != 0xE4 || bytes[i + 1] >= 0xB8 else { return false }
            i += 3
        }
        return true
    }

    static func key(_ path: String) -> String {
        if path.utf8.withContiguousStorageIfAvailable(knownNFC) == true { return path }
        return path.precomposedStringWithCanonicalMapping
    }
}
