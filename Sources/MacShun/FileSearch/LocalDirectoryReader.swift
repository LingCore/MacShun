// SPDX-License-Identifier: MIT

import Darwin
import Foundation

/// 批量读取本地目录，普通文件不必逐条创建 URL 和读取属性。包、目录、链接和带访达
/// 特殊标志的文件仍由 Foundation 判断。遇到不支持的卷或不完整数据，调用方整目录回退。
enum LocalDirectoryReader {
    private static let base = UInt32(ATTR_CMN_RETURNED_ATTRS) | UInt32(ATTR_CMN_ERROR)
        | UInt32(ATTR_CMN_NAME) | UInt32(ATTR_CMN_OBJTYPE)
    private static let listing = base | UInt32(ATTR_CMN_FNDRINFO) | UInt32(ATTR_CMN_FLAGS)
    private static let metadata = base | UInt32(ATTR_CMN_MODTIME)

    // getattrlistbulk 按 4 字节对齐，记录头依次为长度、已返回属性、错误、文件名引用、文件类型。
    // PACK_INVAL_ATTRS 保证未填的公共字段也占位。仅文件有的数据长度不能按公共字段读取。
    private static let returnedOffset = MemoryLayout<UInt32>.size
    private static let errorOffset = returnedOffset + MemoryLayout<attribute_set_t>.size
    private static let nameOffset = errorOffset + MemoryLayout<UInt32>.size
    private static let typeOffset = nameOffset + MemoryLayout<attrreference_t>.size
    private static let extraOffset = typeOffset + MemoryLayout<fsobj_type_t>.size
    private static let flagsOffset = extraOffset + 32   // FinderInfo 占 32 字节
    private static let lengthOffset = extraOffset + MemoryLayout<timespec>.size

    struct Entry {
        let name: String
        let plainFile: Bool
    }

    static func read(_ folder: String, isCancelled: () -> Bool, visit: (Entry) -> Void) -> Bool {
        // 连续都是目录、包和链接时，Foundation 一次预取整批属性更快。短暂保留开头
        // 这一段，首个普通文件出现就转为流式处理，不为普通大目录再分配全量名称表。
        var special: [Entry] = []
        var streaming = false
        func flushSpecial() -> Bool {
            for (i, entry) in special.enumerated() {
                if i.isMultiple(of: 64), isCancelled() { return false }
                visit(entry)
            }
            special.removeAll()
            return !isCancelled()
        }
        let complete = enumerate(folder, common: listing, file: 0, fixedSize: flagsOffset + MemoryLayout<UInt32>.size,
                                 isCancelled: isCancelled) { record, bytes, mask in
            guard let name = String(bytes: bytes, encoding: .utf8) else { return false }
            let type = record.loadUnaligned(fromByteOffset: typeOffset, as: fsobj_type_t.self)
            let flags = record.loadUnaligned(fromByteOffset: flagsOffset, as: UInt32.self)
            let finderFlags = record.loadUnaligned(fromByteOffset: extraOffset + 8, as: UInt16.self)
            let plain = mask.commonattr & listing == listing && type == VREG.rawValue && flags & UInt32(UF_HIDDEN) == 0 && finderFlags == 0
            let entry = Entry(name: name, plainFile: plain)
            if !streaming {
                if !plain, special.count < 512 {
                    special.append(entry)
                    return true
                }
                streaming = true
                if !special.isEmpty, !flushSpecial() { return false }
            }
            visit(entry)
            return true
        }
        // 仅在已经见到目录结尾、确定只有 24…512 个特殊项时交给 Foundation 预取。
        // 更大的目录保持逐批读取和取消，不能根据一个前缀决定整个目录的开销。
        guard complete, special.count < 24, !isCancelled() else { return false }
        return special.isEmpty || flushSpecial()
    }

    /// 大量文件需要排序或筛选属性时批量读取。只把原始名字逐字节相同的普通文件写回
    /// 对应索引位置；顺序不同、被移动、缺字段、挂载点或链接均交给原来的 lstat。
    static func fillMetadata(in folder: String, entries: FolderEntries, values: inout [Int: FileSearchMetadata],
                             isCancelled: () -> Bool) {
        let sizeField = UInt32(ATTR_FILE_DATALENGTH)
        let prefixBytes = folder.utf8.count + (folder == "/" ? 0 : 1)
        var next = 0, missed = 0
        _ = enumerate(folder, common: metadata, file: sizeField, fixedSize: lengthOffset,
                      isCancelled: isCancelled) { record, bytes, mask in
            guard next < entries.items.count else { return false }
            let item = entries.items[next]
            let start = Int(item.nameStart), end = start + Int(item.nameLength)
            guard bytes.elementsEqual(entries.bytes[start..<end]) else {
                // 目录里可能还有 .DS_Store 等被排除项。若快照已经错位，不再继续枚举。
                missed += 1
                return missed <= 32
            }
            let index = next
            next += item.flags & FolderEntries.hasDisplayNameFlag == 0 ? 1 : 2
            // 通过目录描述符能看到的条目，完整路径仍可能超过 lstat 的长度上限。
            guard prefixBytes + bytes.count < Int(PATH_MAX), values[index] == nil,
                  mask.commonattr & metadata == metadata, mask.fileattr & sizeField != 0,
                  record.count >= lengthOffset + MemoryLayout<off_t>.size,
                  record.loadUnaligned(fromByteOffset: typeOffset, as: fsobj_type_t.self) == VREG.rawValue,
                  !entries.isDirectory(at: index) else { return true }
            let modified = record.loadUnaligned(fromByteOffset: extraOffset, as: timespec.self)
            let length = record.loadUnaligned(fromByteOffset: lengthOffset, as: off_t.self)
            if length >= 0 {
                values[index] = FileSearchMetadata(modified: Double(modified.tv_sec) + Double(modified.tv_nsec) / 1e9, size: length)
            }
            return true
        }
    }

    private static func enumerate(_ folder: String, common: UInt32, file: UInt32, fixedSize: Int,
                                  isCancelled: () -> Bool,
                                  visit: (UnsafeRawBufferPointer, UnsafeRawBufferPointer, attribute_set_t) -> Bool) -> Bool {
        guard !isCancelled() else { return false }
        let fd = open(folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = common
        attributes.fileattr = file
        // 使用 16KB 8 字节对齐栈临时缓冲替代每目录 32KB 堆分配，避免高频扫盘触发 libmalloc 大块锁争用与 mmap。
        return withUnsafeTemporaryAllocation(byteCount: 16 * 1024, alignment: 8) { bytes in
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
                    let mask = record.loadUnaligned(fromByteOffset: returnedOffset, as: attribute_set_t.self)
                    let error = record.loadUnaligned(fromByteOffset: errorOffset, as: UInt32.self)
                    guard error == 0, mask.commonattr & UInt32(ATTR_CMN_NAME) != 0 else { return false }
                    let ref = record.loadUnaligned(fromByteOffset: nameOffset, as: attrreference_t.self)
                    let start = nameOffset + Int(ref.attr_dataoffset)
                    let end = start + Int(ref.attr_length) - 1
                    let required = file != 0 && mask.fileattr & file != 0 ? fixedSize + MemoryLayout<off_t>.size : fixedSize
                    guard start >= required, end > start, end < size, record[end] == 0,
                          visit(record, UnsafeRawBufferPointer(rebasing: record[start..<end]), mask) else { return false }
                    offset += size
                }
            }
            return false
        }
    }
}
