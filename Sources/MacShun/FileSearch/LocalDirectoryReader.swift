// SPDX-License-Identifier: MIT

import Darwin
import Foundation

/// 批量读取本地目录，普通文件不必逐条创建 URL 和读取属性。包、目录、链接和带访达
/// 特殊标志的文件仍由 Foundation 判断。遇到不支持的卷或不完整数据，调用方整目录回退。
enum LocalDirectoryReader {
    private static let requested = UInt32(ATTR_CMN_RETURNED_ATTRS) | UInt32(ATTR_CMN_ERROR)
        | UInt32(ATTR_CMN_NAME) | UInt32(ATTR_CMN_OBJTYPE) | UInt32(ATTR_CMN_FNDRINFO) | UInt32(ATTR_CMN_FLAGS)

    // getattrlistbulk 按 4 字节对齐，记录头依次为长度、已返回属性、错误、文件名引用、
    // 文件类型、32 字节 FinderInfo 和 BSD flags。PACK_INVAL_ATTRS 保证未填的字段也占位。
    private static let returnedOffset = MemoryLayout<UInt32>.size
    private static let errorOffset = returnedOffset + MemoryLayout<attribute_set_t>.size
    private static let nameOffset = errorOffset + MemoryLayout<UInt32>.size
    private static let typeOffset = nameOffset + MemoryLayout<attrreference_t>.size
    private static let finderOffset = typeOffset + MemoryLayout<fsobj_type_t>.size
    private static let flagsOffset = finderOffset + 32
    private static let fixedSize = flagsOffset + MemoryLayout<UInt32>.size

    struct Entry {
        let name: String
        let plainFile: Bool
    }

    static func read(_ folder: String, isCancelled: () -> Bool, visit: (Entry) -> Void) -> Bool {
        let fd = open(folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = requested
        let bytes = UnsafeMutableRawBufferPointer.allocate(byteCount: 32 * 1024, alignment: 8)
        defer { bytes.deallocate() }

        while !isCancelled() {
            let count = getattrlistbulk(fd, &attributes, bytes.baseAddress!, bytes.count, UInt64(FSOPT_PACK_INVAL_ATTRS))
            if count <= 0 { return count == 0 }
            var offset = 0
            for index in 0..<count {
                if index.isMultiple(of: 128), isCancelled() { return false }
                guard bytes.count - offset >= fixedSize else { return false }
                let size = Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                guard size >= fixedSize, size <= bytes.count - offset else { return false }
                let record = UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + size)])
                guard let entry = decode(record) else { return false }
                visit(entry)
                offset += size
            }
        }
        return false
    }

    private static func decode(_ record: UnsafeRawBufferPointer) -> Entry? {
        let mask = record.loadUnaligned(fromByteOffset: returnedOffset, as: attribute_set_t.self).commonattr
        let error = record.loadUnaligned(fromByteOffset: errorOffset, as: UInt32.self)
        guard error == 0, mask & UInt32(ATTR_CMN_NAME) != 0 else { return nil }
        let ref = record.loadUnaligned(fromByteOffset: nameOffset, as: attrreference_t.self)
        let start = nameOffset + Int(ref.attr_dataoffset)
        let end = start + Int(ref.attr_length) - 1
        guard start >= fixedSize, end > start, end < record.count, record[end] == 0,
              let name = String(bytes: record[start..<end], encoding: .utf8) else { return nil }
        let type = record.loadUnaligned(fromByteOffset: typeOffset, as: fsobj_type_t.self)
        let flags = record.loadUnaligned(fromByteOffset: flagsOffset, as: UInt32.self)
        let finderFlags = record.loadUnaligned(fromByteOffset: finderOffset + 8, as: UInt16.self)
        let plain = mask & requested == requested && type == VREG.rawValue && flags & UInt32(UF_HIDDEN) == 0 && finderFlags == 0
        return Entry(name: name, plainFile: plain)
    }
}
