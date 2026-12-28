// SPDX-License-Identifier: MIT

import AppKit
import Combine
import CoreServices
import IOKit
import IOKit.storage

/// 一个文件或文件夹。扫描时先这样拿到，再存进 FolderEntries；测试打分时也用它。
struct FileEntry {
    let name: String
    let isDirectory: Bool
    /// 应用程序（.app）等“包”：在访达里看起来是一个文件，不索引里面的内容
    let isPackage: Bool
    /// 访达里显示的名字和文件名不一样时（应用程序的中文名，例如 Notes.app 显示成“备忘录”）
    let displayName: String?

    init(name: String, isDirectory: Bool, isPackage: Bool, displayName: String? = nil) {
        self.name = name
        self.isDirectory = isDirectory
        self.isPackage = isPackage
        self.displayName = displayName
    }
}

/// 一个文件夹里的原始文件名（以及极少数需要 Unicode 折叠/NFC 的非 ASCII 小写副本）顺序存放。
/// 不在内存中常驻拼音字节，也不为纯 ASCII/中日韩混合名重复存储小写副本；每项仍严格保持 12 字节。
struct FolderEntries: Equatable {
    struct Item: Equatable {
        let nameStart: UInt32
        let nameLength: UInt16
        let lowerLength: UInt16
        /// 最后一个 `.` 之后的扩展名长度（目录、无扩展名、点开头隐藏文件或超过 255 字节为 0）。
        let extLength: UInt8
        /// 扩展名小写折叠后的 8 位散列，用于 `ext:` 查询在接触 bytes 前单周期剪枝。
        let extHash: UInt8
        let attributes: UInt8
        /// 排名只区分前 80 个 Unicode 标量。命中时不再重新遍历 UTF-8。
        let rankedLength: UInt8

        static let separateLowerFlag: UInt8 = 1 << 7
        static let nonASCIIFlag: UInt8 = 1 << 6
        static let hasHanFlag: UInt8 = 1 << 5

        var flags: UInt8 { attributes & 0x1F }
        var hasSeparateLower: Bool { attributes & Self.separateLowerFlag != 0 }
        var isASCII: Bool { attributes & Self.nonASCIIFlag == 0 }
        var hasHan: Bool { attributes & Self.hasHanFlag != 0 }
        var isDirectory: Bool { attributes & FolderEntries.directoryFlag != 0 }
        var isPackage: Bool { attributes & FolderEntries.packageFlag != 0 }
        var hasDisplayName: Bool { attributes & FolderEntries.hasDisplayNameFlag != 0 }
        var isDisplayName: Bool { attributes & FolderEntries.displayNameFlag != 0 }
        var isTraversable: Bool { attributes & FolderEntries.traversableFlag != 0 }

        var lowerStart: UInt32 {
            nameStart + (attributes & Self.separateLowerFlag == 0 ? 0 : UInt32(nameLength))
        }

        init(nameStart: UInt32, nameLength: UInt16, lowerLength: UInt16,
             extLength: UInt8, extHash: UInt8, attributes: UInt8, rankedLength: UInt8) {
            self.nameStart = nameStart
            self.nameLength = nameLength
            self.lowerLength = lowerLength
            self.extLength = extLength
            self.extHash = extHash
            self.attributes = attributes
            self.rankedLength = rankedLength
        }
    }

    static let directoryFlag: UInt8 = 1
    static let packageFlag: UInt8 = 2
    /// 下一个 Item 是这个文件在访达里显示的名字
    static let hasDisplayNameFlag: UInt8 = 4
    /// 这个 Item 是上一个文件的显示名字，不单独算一个文件
    static let displayNameFlag: UInt8 = 8
    /// 初扫时允许进入的真实文件夹；增量更新沿用同一决定。
    static let traversableFlag: UInt8 = 16

    private static let hasHanBit: UInt32 = 1 << 31

    private(set) var bytes: [UInt8] = []
    private(set) var items: [Item] = []
    /// 文件和文件夹的个数（不算显示名字）
    private var entryCount: UInt32 = 0
    var count: Int { Int(entryCount) }

    /// 折叠后相邻两字节散列位图（字面匹配目录级剪枝）。
    private var namePairs: UInt64 = 0
    /// 所有文件名折叠后的 ASCII 字符位图（字面与模糊过滤目录级剪枝）。
    private var literalCharMask: UInt64 = 0
    /// 仅含汉字文件名（其 ASCII 字符 + 汉字拼音字母，v 映射 u）的字符位图，避免英文文件污染拼音剪枝。
    private var hanNameCharMask: UInt64 = 0
    /// 非目录文件扩展名的 2-bit 布隆过滤器，供 `ext:` 查询 O(1) 跳过不含目标扩展名的目录。
    private var extBloom: UInt64 = 0
    /// 低 26 位为含汉字文件名的拼音首字母与内嵌 ASCII 字母位图，最高位（bit 31）标记本目录是否含汉字。
    private var hanInitialAndFlag: UInt32 = 0
    var pathTraits = FolderSearchTraits()
    /// 读取索引时的目录标记，只用于判断是否要再列一次，不参与名称结果比较。
    var directoryFingerprint = 0

    var hasHan: Bool { (hanInitialAndFlag & Self.hasHanBit) != 0 }
    private var hanInitialMask: UInt32 { hanInitialAndFlag & 0x03FF_FFFF }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.entryCount == rhs.entryCount && lhs.items == rhs.items && lhs.bytes == rhs.bytes
    }

    /// 两个相邻字节（ASCII 在线折小写）散列为一位。缺位可确定排除，碰撞仍交由完整匹配核实。
    static func pairMask(_ bytes: ArraySlice<UInt8>) -> UInt64 {
        guard bytes.count >= 2 else { return 0 }
        var mask: UInt64 = 0
        var prev = bytes[bytes.startIndex]
        if prev >= 0x41 && prev <= 0x5A { prev |= 0x20 }
        var i = bytes.index(after: bytes.startIndex)
        while i < bytes.endIndex {
            var cur = bytes[i]
            if cur >= 0x41 && cur <= 0x5A { cur |= 0x20 }
            let pair = (UInt32(prev) << 8) | UInt32(cur)
            mask |= 1 &<< ((pair &* 2_654_435_761) >> 26)
            prev = cur
            bytes.formIndex(after: &i)
        }
        return mask
    }

    /// 将 ASCII 字母/数字/点号等常用字符（在线折小写）映射为 64 位位图；拼音里的 `v` 同时点亮 `u`。
    static func charMask<S: Sequence>(_ bytes: S, mapVToU: Bool = false) -> UInt64 where S.Element == UInt8 {
        var mask: UInt64 = 0
        for raw in bytes {
            let b = (raw >= 0x41 && raw <= 0x5A) ? (raw | 0x20) : raw
            if b >= 0x61 && b <= 0x7A { // a-z -> bits 0...25
                mask |= 1 &<< UInt64(b &- 0x61)
                if mapVToU && b == 0x76 { mask |= 1 &<< UInt64(0x75 &- 0x61) } // 'v' -> 'u'
            } else if b >= 0x30 && b <= 0x39 { // 0-9 -> bits 26...35
                mask |= 1 &<< UInt64(26 + (b &- 0x30))
            } else if b == 0x2E { // '.' -> bit 36
                mask |= 1 &<< 36
            } else if b == 0x2D { // '-' -> bit 37
                mask |= 1 &<< 37
            } else if b == 0x5F { // '_' -> bit 38
                mask |= 1 &<< 38
            } else if b == 0x20 { // ' ' -> bit 39
                mask |= 1 &<< 39
            }
        }
        return mask
    }

    @inline(__always)
    private static func rawExtensionFNV(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt32 {
        var h: UInt32 = 2_166_136_261
        for raw in bytes {
            let b = (raw >= 0x41 && raw <= 0x5A) ? (raw | 0x20) : raw
            h = (h ^ UInt32(b)) &* 16_777_619
        }
        return h
    }

    @inline(__always)
    static func extensionHash(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt8 {
        let h = rawExtensionFNV(bytes)
        let mixed = (h ^ (h >> 16)) &* 2_654_435_761
        let byte = UInt8(truncatingIfNeeded: mixed >> 24)
        return byte == 0 ? 1 : byte
    }

    @inline(__always)
    static func extensionBloom(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt64 {
        let h = rawExtensionFNV(bytes)
        let b1 = (h &* 2_654_435_761) >> 26
        let b2 = ((h ^ 0x9E37_79B9) &* 2_246_822_519) >> 26
        return (UInt64(1) &<< b1) | (UInt64(1) &<< b2)
    }

    /// 当前目录中是否存在汉字文件名可能通过拼音命中该 ASCII 词。
    /// 若返回 false，则目录内所有汉字文件可直接跳过拼音匹配，避免英文查询白跑拼音状态机。
    @inline(__always)
    func mightMatchPinyin(_ term: FileMatcher.Term) -> Bool {
        guard term.isASCII && hasHan else { return false }
        guard (hanNameCharMask & term.asciiCharMask) == term.asciiCharMask else { return false }
        if term.firstLetterBit != 0 && (hanInitialMask & term.firstLetterBit) == 0 { return false }
        return true
    }

    @inline(__always)
    func mightMatch(_ term: FileMatcher.Term) -> Bool {
        if term.pronunciation != nil { return hasHan }
        if !term.isASCII {
            return (namePairs & term.namePairs) == term.namePairs
                && (literalCharMask & term.asciiCharMask) == term.asciiCharMask
        }
        if (literalCharMask & term.asciiCharMask) == term.asciiCharMask
            && (namePairs & term.namePairs) == term.namePairs {
            return true
        }
        return mightMatchPinyin(term)
    }

    @inline(__always)
    func mightMatch(filters: FileSearchFilters) -> Bool {
        (literalCharMask & filters.requiredFuzzyMask) == filters.requiredFuzzyMask
            && filters.matchesExtBloom(extBloom)
    }

    struct SerializedFields {
        let bytes: [UInt8]
        let items: [Item]
        let count: Int
        let namePairs: UInt64
        let literalCharMask: UInt64
        let hanNameCharMask: UInt64
        let extBloom: UInt64
        let hanInitialAndFlag: UInt32
    }

    init() {}

    init(_ entries: [FileEntry]) {
        items.reserveCapacity(entries.count)
        entries.forEach { append($0) }
    }

    init(restoring fields: SerializedFields) {
        bytes = fields.bytes
        items = fields.items
        entryCount = UInt32(fields.count)
        namePairs = fields.namePairs
        literalCharMask = fields.literalCharMask
        hanNameCharMask = fields.hanNameCharMask
        extBloom = fields.extBloom
        hanInitialAndFlag = fields.hanInitialAndFlag
    }

    func serializedFields() -> SerializedFields {
        SerializedFields(
            bytes: bytes,
            items: items,
            count: Int(entryCount),
            namePairs: namePairs,
            literalCharMask: literalCharMask,
            hanNameCharMask: hanNameCharMask,
            extBloom: extBloom,
            hanInitialAndFlag: hanInitialAndFlag
        )
    }

    mutating func reserveCapacity(_ count: Int) {
        items.reserveCapacity(count)
    }

    mutating func append(_ entry: FileEntry, mayDescend: Bool = true) {
        var flags: UInt8 = 0
        if entry.isDirectory { flags |= Self.directoryFlag }
        if entry.isPackage { flags |= Self.packageFlag }
        if entry.isDirectory && !entry.isPackage && mayDescend { flags |= Self.traversableFlag }
        if entry.displayName != nil { flags |= Self.hasDisplayNameFlag }
        items.append(store(entry.name, flags: flags))
        entryCount += 1
        if let display = entry.displayName { items.append(store(display, flags: Self.displayNameFlag)) }
    }

    /// 存完以后去掉多预留的空间（数组按两倍增长，最多会空一半）。
    /// Array(bytes) 和 Array(bytes[...]) 都会直接共用原来的存储，从指针复制才会建一个刚好大小的新数组
    mutating func compact() {
        if bytes.capacity > bytes.count + 64 { bytes = bytes.withUnsafeBufferPointer { Array($0) } }
        if items.capacity > items.count + 4 { items = items.withUnsafeBufferPointer { Array($0) } }
    }

    func name(at index: Int) -> String {
        let item = items[index]
        let start = Int(item.nameStart)
        return String(decoding: bytes[start ..< start + Int(item.nameLength)], as: UTF8.self)
    }

    func displayName(at index: Int) -> String? {
        items[index].flags & Self.hasDisplayNameFlag != 0 ? name(at: index + 1) : nil
    }

    /// 直接比较扫描时存好的小写/可折叠字节，包含访达显示名，零分配。
    func hasFullName(_ name: FileMatcher.Term, at index: Int) -> Bool {
        bytes.withUnsafeBufferPointer { buffer in
            hasFullName(name, at: index, in: buffer)
        }
    }

    @inline(__always)
    func hasFullName(_ name: FileMatcher.Term, at index: Int, in buffer: UnsafeBufferPointer<UInt8>) -> Bool {
        let target = name.bytes
        @inline(__always) func equals(_ item: Item) -> Bool {
            guard Int(item.lowerLength) == target.count else { return false }
            let start = Int(item.lowerStart)
            let slice = UnsafeBufferPointer(rebasing: buffer[start ..< start + target.count])
            return FileMatcher.asciiFoldedEqual(slice, lower: target)
        }
        let item = items[index]
        if equals(item) || (item.hasDisplayName && equals(items[index + 1])) { return true }
        // 访达通常省略 .app；这个显示名没有重复存进索引。
        guard item.isPackage, !target.isEmpty, Int(item.lowerLength) == target.count + 4 else { return false }
        let start = Int(item.lowerStart), stemEnd = start + target.count
        let stem = UnsafeBufferPointer(rebasing: buffer[start ..< stemEnd])
        let ext = UnsafeBufferPointer(rebasing: buffer[stemEnd ..< stemEnd + 4])
        return FileMatcher.asciiFoldedEqual(ext, lower: FileMatcher.appSuffixBytes)
            && FileMatcher.asciiFoldedEqual(stem, lower: target)
    }

    func isDirectory(at index: Int) -> Bool { items[index].isDirectory }

    func isTraversable(at index: Int) -> Bool { items[index].isTraversable }

    /// 外接盘没有单独的访达显示名。逐字节比较，大小写或 Unicode 拼写变化也要重新收录。
    func matchesDriveEntry(_ entry: FileEntry, at index: Int, mayDescend: Bool) -> Bool {
        guard index < items.count else { return false }
        let item = items[index]
        let flags = (entry.isDirectory ? Self.directoryFlag : 0) | (entry.isPackage ? Self.packageFlag : 0)
            | (mayDescend ? Self.traversableFlag : 0)
        let start = Int(item.nameStart)
        return item.flags == flags && bytes[start..<start + Int(item.nameLength)].elementsEqual(entry.name.utf8)
    }

    /// 这个名字是不是允许扫描的子文件夹
    func containsFolder(named name: String) -> Bool {
        index(ofName: name, requiring: Self.traversableFlag) != nil
    }

    /// 精确比较磁盘名字的原始字节，跳过仅用于搜索的访达显示名。
    func index(ofName name: String, requiring flags: UInt8 = 0) -> Int? {
        let target = Array(name.utf8)
        var i = 0
        while i < items.count {
            let item = items[i]
            if item.flags & flags == flags, Int(item.nameLength) == target.count {
                let start = Int(item.nameStart)
                if bytes[start ..< start + target.count].elementsEqual(target) { return i }
            }
            i += item.hasDisplayName ? 2 : 1
        }
        return nil
    }

    /// 每个文件（不含显示名字）的位置
    var indices: some Sequence<Int> {
        items.indices.lazy.filter { !items[$0].isDisplayName }
    }

    /// 字面相邻字节或字符掩码已确定不存在，仍可能命中汉字拼音。
    @inline(__always)
    private func requiresPinyin(_ term: FileMatcher.Term) -> Bool {
        term.isASCII && ((namePairs & term.namePairs) != term.namePairs
            || (literalCharMask & term.asciiCharMask) != term.asciiCharMask)
    }

    /// 单词补字时只复查上一次命中的原名及其显示名。上一次的位图在排名和截断前生成。
    func forEachPrefixMatch(_ term: FileMatcher.Term, depth: Int, previous: [UInt64]?, offset: Int,
                            isCancelled: () -> Bool, _ body: (Int, Double) -> Void) {
        let onlyPinyin = requiresPinyin(term)
        let allowPinyin = onlyPinyin || mightMatchPinyin(term)
        bytes.withUnsafeBufferPointer { buffer in
            var i = 0
            var nextCheck = 512
            let itemCount = items.count
            while i < itemCount {
                if i >= nextCheck {
                    if isCancelled() { return }
                    nextCheck = i + 512
                }
                if let previous {
                    let position = offset + i
                    let word = position >> 6
                    guard word < previous.count else { break }
                    let remaining = previous[word] &>> position
                    if remaining == 0 { i += 64 - (position & 63); continue }
                    i += remaining.trailingZeroBitCount
                    guard i < itemCount else { break }
                }
                let index = i
                let item = items[i]
                let display = item.hasDisplayName ? items[i + 1] : nil
                i += display == nil ? 1 : 2
                if onlyPinyin && !item.hasHan && !(display?.hasHan ?? false) { continue }
                let score = FileMatcher.singleScore(term, item: item, display: display, in: buffer, depth: depth,
                                                    onlyPinyin: onlyPinyin, allowPinyin: allowPinyin)
                if score > 0 { body(index, score) }
            }
        }
    }

    /// 和查询匹配的文件，回调位置和得分。
    func forEachMatch(_ terms: [FileMatcher.Term], depth: Int, folderTerms: [Bool] = [], filters: FileSearchFilters = .init(), allowEmpty: Bool = false,
                      itemRange: Range<Int>? = nil, cancelCheckInterval: Int = 512, isCancelled: () -> Bool = { false }, _ body: (Int, Double) -> Void) {
        // 单独输入点号时只列点号开头的名字，避免把所有带扩展名的文件都列出来。
        let dotNamesOnly = terms.count == 1 && terms[0].bytes == [0x2E]
        let step = max(1, cancelCheckInterval)
        let filtersNames = filters.filtersNames
        guard mightMatch(filters: filters) else { return }
        let acceptsAllTerms = terms.isEmpty && (allowEmpty || !filters.isEmpty)
        let hasNameConstraint = filters.hasNameConstraint
        let isSinglePlain = terms.count == 1 && folderTerms.isEmpty
        let onlyPinyin = isSinglePlain && requiresPinyin(terms[0])
        let singleAllowPinyin = isSinglePlain && (onlyPinyin || mightMatchPinyin(terms[0]))
        var multiAllowPinyinMask: UInt64 = 0
        var multiOnlyPinyinMask: UInt64 = 0
        if !acceptsAllTerms && !isSinglePlain {
            for (idx, term) in terms.enumerated() where idx < 64 {
                if mightMatchPinyin(term) { multiAllowPinyinMask |= 1 &<< UInt64(idx) }
                if requiresPinyin(term) { multiOnlyPinyinMask |= 1 &<< UInt64(idx) }
            }
        }
        let hasSuffixPrecheck = !filters.suffixSpecs.isEmpty
        bytes.withUnsafeBufferPointer { buffer in
            let end = itemRange?.upperBound ?? items.count
            var i = itemRange?.lowerBound ?? 0
            // 显示名跟随前一个分片里的原名，不能单独作为候选。
            if i < end && items[i].isDisplayName { i += 1 }
            var nextCheck = i + step
            while i < end {
                if i >= nextCheck {
                    if isCancelled() { return }
                    nextCheck = i + step
                }
                let index = i
                let item = items[index]
                let hasDisplay = item.hasDisplayName
                let display = hasDisplay ? items[index + 1] : nil
                i += hasDisplay ? 2 : 1
                if hasSuffixPrecheck && !filters.quickAcceptsExtension(extLength: item.extLength, extHash: item.extHash, isDirectory: item.isDirectory) {
                    continue
                }
                if onlyPinyin && !item.hasHan && !(display?.hasHan ?? false) { continue }
                if dotNamesOnly && (item.nameLength == 0 || buffer[Int(item.nameStart)] != 0x2E) { continue }
                var bonus = 0.0
                if filtersNames {
                    @inline(__always) func lower(_ value: Item) -> UnsafeBufferPointer<UInt8> {
                        let start = Int(value.lowerStart)
                        return UnsafeBufferPointer(rebasing: buffer[start ..< start + Int(value.lowerLength)])
                    }
                    let name = lower(item)
                    var label = display.map(lower)
                    var labelNeedsFold = display.map { !$0.hasSeparateLower } ?? false
                    if label == nil, !filters.patterns.isEmpty || !filters.fuzzy.isEmpty, item.isPackage,
                       name.count > 4, FileMatcher.asciiFoldedSuffixEqual(name, suffix: FileMatcher.appSuffixBytes) {
                        label = UnsafeBufferPointer(rebasing: name.dropLast(4))
                        labelNeedsFold = !item.hasSeparateLower
                    }
                    guard let value = filters.nameBonus(name, display: label, isDirectory: item.isDirectory,
                                                        needsASCIIFold: !item.hasSeparateLower,
                                                        displayNeedsASCIIFold: labelNeedsFold) else { continue }
                    bonus = value
                }
                if acceptsAllTerms { body(index, 1 + bonus); continue }
                let score: Double
                if isSinglePlain {
                    score = FileMatcher.singleScore(terms[0], item: item, display: display, in: buffer, depth: depth,
                                                    onlyPinyin: onlyPinyin, allowPinyin: singleAllowPinyin)
                } else {
                    score = FileMatcher.score(query: terms, item: item, display: display, in: buffer, depth: depth,
                                              folderTerms: folderTerms, matchedExtension: hasNameConstraint,
                                              allowPinyinMask: multiAllowPinyinMask, onlyPinyinMask: multiOnlyPinyinMask)
                }
                if score > 0 { body(index, score + bonus) }
            }
        }
    }

    private mutating func store(_ text: String, flags: UInt8) -> Item {
        let limit = Int(UInt16.max)
        let nameStart = bytes.count
        bytes.append(contentsOf: text.utf8.prefix(limit))
        let nameEnd = bytes.count
        let nameLength = nameEnd - nameStart

        // 单遍扫描：同时检测纯 ASCII / knownNFC、计算标量长度，尽量完全跳过 String.lowercased 与 NFC 分配。
        var isASCII = true
        var isKnownNFC = true
        var scalarCount = 0
        var p = nameStart
        while p < nameEnd {
            let b = bytes[p]
            if b < 0x80 {
                scalarCount += 1
                p += 1
            } else {
                isASCII = false
                if isKnownNFC {
                    if (0xE4...0xE9).contains(b), nameEnd - p >= 3,
                       (bytes[p + 1] & 0xC0) == 0x80, (bytes[p + 2] & 0xC0) == 0x80,
                       b != 0xE4 || bytes[p + 1] >= 0xB8 {
                        scalarCount += 1
                        p += 3
                        continue
                    } else {
                        isKnownNFC = false
                    }
                }
                if (b & 0xC0) != 0x80 { scalarCount += 1 }
                p += 1
            }
        }

        var separateLower = false
        var lowerStart = nameStart
        var lowerEnd = nameEnd
        var lowerIsASCII = isASCII

        if !isASCII && !isKnownNFC {
            let folded = Self.matchForm(text, isASCII: false)
            let foldedUTF8 = folded.utf8.prefix(limit)
            // 仅当折叠/NFC 后的字节与“仅折 ASCII 大写”后的原字节不同时，才追加 separateLower。
            var matchesASCIIFolded = foldedUTF8.count == nameLength
            if matchesASCIIFolded {
                var idx = nameStart
                for fb in foldedUTF8 {
                    let rb = bytes[idx]
                    let foldedRB = (rb >= 0x41 && rb <= 0x5A) ? (rb | 0x20) : rb
                    if foldedRB != fb { matchesASCIIFolded = false; break }
                    idx += 1
                }
            }
            if !matchesASCIIFolded {
                separateLower = true
                lowerStart = nameEnd
                bytes.append(contentsOf: foldedUTF8)
                lowerEnd = bytes.count
                lowerIsASCII = true
                scalarCount = 0
                for q in lowerStart..<lowerEnd {
                    let b = bytes[q]
                    if b >= 0x80 { lowerIsASCII = false }
                    if (b & 0xC0) != 0x80 { scalarCount += 1 }
                }
            }
        }

        let lowerLen = lowerEnd - lowerStart
        namePairs |= Self.pairMask(bytes[lowerStart..<lowerEnd])
        literalCharMask |= Self.charMask(bytes[lowerStart..<lowerEnd])

        var itemHasHan = false
        if !lowerIsASCII {
            let scanned = bytes.withUnsafeBufferPointer { buf -> (charMask: UInt64, initialMask: UInt32, hasHan: Bool) in
                let slice = UnsafeBufferPointer(rebasing: buf[lowerStart..<lowerEnd])
                return Pinyin.scanUTF8PinyinMasks(slice)
            }
            if scanned.hasHan {
                itemHasHan = true
                hanNameCharMask |= scanned.charMask
                hanInitialAndFlag |= Self.hasHanBit | scanned.initialMask
            }
        }

        var extLength: UInt8 = 0
        var extHash: UInt8 = 0
        if (flags & Self.directoryFlag) == 0 && lowerLen > 2 {
            var dot = lowerEnd - 1
            while dot > lowerStart && bytes[dot] != 0x2E { dot -= 1 }
            if dot > lowerStart && dot < lowerEnd - 1 {
                let len = lowerEnd - (dot + 1)
                if len <= 255 {
                    extLength = UInt8(len)
                    let (h, bloom) = bytes.withUnsafeBufferPointer { buf -> (UInt8, UInt64) in
                        let extSlice = UnsafeBufferPointer(rebasing: buf[(dot + 1)..<lowerEnd])
                        return (Self.extensionHash(extSlice), Self.extensionBloom(extSlice))
                    }
                    extHash = h
                    extBloom |= bloom
                }
            }
        }

        let attrs = flags
            | (separateLower ? Item.separateLowerFlag : 0)
            | (lowerIsASCII ? 0 : Item.nonASCIIFlag)
            | (itemHasHan ? Item.hasHanFlag : 0)
        return Item(
            nameStart: UInt32(nameStart),
            nameLength: UInt16(nameLength),
            lowerLength: UInt16(lowerLen),
            extLength: extLength,
            extHash: extHash,
            attributes: attrs,
            rankedLength: UInt8(min(scalarCount, 80))
        )
    }

    /// 比较用的形式：小写，非 ASCII 的再转成合成形式（NFC）
    static func matchForm(_ text: String, isASCII: Bool) -> String {
        isASCII ? text.lowercased() : SearchPathNormalization.key(text).lowercased()
    }

    /// 逐字的拼音，字之间用 0 隔开：汉字是拼音，ASCII 字符是它自己（小写），其他字符记成 0xFF（对不上任何 ASCII 查询）。
    static func encodePinyin(_ text: String) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(min(text.utf8.count, PinyinIndex.maxIndexedCharacters) * 2)
        Pinyin.encodeUTF8(text, maxCharacters: PinyinIndex.maxIndexedCharacters, into: &out)
        return out
    }
}

/// 一条搜索结果。
struct FileSearchResult: Identifiable, Equatable {
    enum NameRank: Int { case partial, exact, exactInFinder }

    let path: String
    /// 显示的名字（应用程序用访达里的名字）
    let name: String
    let isDirectory: Bool
    let score: Double
    /// 按内容搜到的：匹配处附近的一段文字
    var snippet: String? = nil

    var nameRank: NameRank = .partial
    var canSearchInside = false
    var metadata: FileSearchMetadata? = nil
    var isHomophone = false
    /// 仅在工作线程按所在目录排名期间使用，交付结果前清空。
    var sortFolder: String? = nil

    var id: String { path }
    var fileURL: URL { URL(fileURLWithPath: path, isDirectory: isDirectory) }
}

/// 打分和排序。纯函数，方便测试。
enum FileMatcher {
    static let appSuffixBytes: [UInt8] = [0x2E, 0x61, 0x70, 0x70] // ".app"

    @inline(__always)
    static func asciiFoldedEqual(_ raw: UnsafeBufferPointer<UInt8>, lower: [UInt8]) -> Bool {
        guard raw.count == lower.count else { return false }
        for i in 0..<lower.count {
            let b = raw[i]
            let lb = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
            if lb != lower[i] { return false }
        }
        return true
    }

    @inline(__always)
    static func asciiFoldedSuffixEqual(_ raw: UnsafeBufferPointer<UInt8>, suffix: [UInt8]) -> Bool {
        let sLen = suffix.count
        guard raw.count >= sLen else { return false }
        let offset = raw.count - sLen
        for i in 0..<sLen {
            let b = raw[offset + i]
            let lb = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
            if lb != suffix[i] { return false }
        }
        return true
    }

    /// 一个搜索词和一个名字的匹配程度，0 表示不匹配。
    /// 全名一样 > 去掉扩展名后一样 > 点号后缀精确匹配 > 开头一样 > 某个词的开头 > 名字里包含 > 拼音或首字母。
    private static func score(term: Term, lower: UnsafeBufferPointer<UInt8>, hasHan: Bool,
                              onlyPinyin: Bool = false, allowPinyin: Bool = true) -> Double {
        if !onlyPinyin {
            if lower.count == term.bytes.count && asciiFoldedEqual(lower, lower: term.bytes) { return 100 }
            // 点号后缀查询（如 `.ts`、`.md`）：精确匹配末尾扩展名优先排在前缀或子串匹配之前（#751）。
            if term.isDottedSuffix, lower.count > term.bytes.count,
               asciiFoldedSuffixEqual(lower, suffix: term.bytes) {
                return 90
            }
            if let position = findFolded(term.bytes, in: lower) {
                if position == 0 {
                    let end = term.bytes.count
                    if end > 0, end < lower.count, lower[end] == 0x2E, !lower[(end + 1)...].contains(0x2E) { return 95 }
                    return 80
                }
                return isWordStart(lower, at: position) ? 60 : 40
            }
        }
        guard hasHan else { return 0 }
        if let pronunciation = term.pronunciation {
            var encoded: [UInt8] = []
            encoded.reserveCapacity(lower.count * 2)
            Pinyin.encodeUTF8(lower, maxCharacters: PinyinIndex.maxIndexedCharacters, into: &encoded)
            if encoded.count >= pronunciation.count {
                var offset = 0
                while offset <= encoded.count - pronunciation.count {
                    let end = offset + pronunciation.count
                    if (end == encoded.count || encoded[end] == 0), encoded[offset..<end].elementsEqual(pronunciation) { return 28 }
                    repeat { offset += 1 } while offset < encoded.count && encoded[offset - 1] != 0
                }
            }
        } else if allowPinyin && term.isASCII {
            if let pattern = term.pattern {
                if pattern.matchesUTF8(lower) { return 30 }
            } else {
                var encoded: [UInt8] = []
                encoded.reserveCapacity(lower.count * 2)
                Pinyin.encodeUTF8(lower, maxCharacters: PinyinIndex.maxIndexedCharacters, into: &encoded)
                let matched = encoded.withUnsafeBufferPointer { PinyinIndex.syllableMatch(term.bytes, encoded: $0) }
                if matched { return 30 }
            }
        }
        return 0
    }

    /// 文件名和显示的名字，取匹配得好的那个。
    private static func score(term: Term, item: FolderEntries.Item, display: FolderEntries.Item?,
                              in buffer: UnsafeBufferPointer<UInt8>,
                              onlyPinyin: Bool = false, allowPinyin: Bool = true) -> Double {
        @inline(__always) func one(_ item: FolderEntries.Item) -> Double {
            if !term.isASCII && item.isASCII && term.pronunciation == nil { return 0 }
            if onlyPinyin && !item.hasHan { return 0 }
            let start = Int(item.lowerStart)
            let lower = UnsafeBufferPointer(rebasing: buffer[start ..< start + Int(item.lowerLength)])
            return score(term: term, lower: lower, hasHan: item.hasHan, onlyPinyin: onlyPinyin, allowPinyin: allowPinyin)
        }
        let byName = one(item)
        guard let display else { return byName }
        return max(byName, one(display))
    }

    static func singleScore(_ term: Term, item: FolderEntries.Item, display: FolderEntries.Item?,
                            in buffer: UnsafeBufferPointer<UInt8>, depth: Int,
                            onlyPinyin: Bool = false, allowPinyin: Bool = true) -> Double {
        let value = score(term: term, item: item, display: display, in: buffer,
                          onlyPinyin: onlyPinyin, allowPinyin: allowPinyin)
        return value > 0 ? adjusted(value, item: item, in: buffer, depth: depth) : 0
    }

    /// 整个查询（空格分开的几个词都要匹配）的得分，再加上类型、长度、深度的微调。0 表示不匹配。
    static func score(query terms: [Term], item: FolderEntries.Item, display: FolderEntries.Item?,
                      in buffer: UnsafeBufferPointer<UInt8>, depth: Int, folderTerms: [Bool], matchedExtension: Bool,
                      allowPinyinMask: UInt64 = .max, onlyPinyinMask: UInt64 = 0) -> Double {
        var total = 0.0
        var matchedName = matchedExtension
        for (i, term) in terms.enumerated() {
            let allowPinyin = i >= 64 || (allowPinyinMask & (1 &<< UInt64(i))) != 0
            let onlyPinyin = i < 64 && (onlyPinyinMask & (1 &<< UInt64(i))) != 0
            let byName = score(term: term, item: item, display: display, in: buffer,
                               onlyPinyin: onlyPinyin, allowPinyin: allowPinyin)
            if byName > 0 {
                matchedName = true
                total += byName
            } else if !folderTerms.isEmpty && folderTerms[i] {
                total += 15
            } else {
                return 0
            }
        }
        guard matchedName else { return 0 }
        return adjusted(total, item: item, in: buffer, depth: depth)
    }

    private static func adjusted(_ score: Double, item: FolderEntries.Item, in buffer: UnsafeBufferPointer<UInt8>, depth: Int) -> Double {
        var total = score
        if item.isPackage {
            let start = Int(item.lowerStart)
            let lower = UnsafeBufferPointer(rebasing: buffer[start ..< start + Int(item.lowerLength)])
            if lower.count > 4 && asciiFoldedSuffixEqual(lower, suffix: appSuffixBytes) {
                total += 8
            } else if item.isDirectory {
                total += 2
            }
        } else if item.isDirectory {
            total += 2
        }
        total -= Double(item.rankedLength) * 0.05
        total -= Double(min(depth, 12)) * 0.4
        return total
    }

    /// 测试用：给一个文件打分
    static func score(query terms: [Term], entry: FileEntry, depth: Int) -> Double {
        let folder = FolderEntries([entry])
        var result = 0.0
        folder.forEachMatch(terms, depth: depth) { _, score in result = score }
        return result
    }

    struct Term {
        let text: String
        private(set) var bytes: [UInt8]
        let isASCII: Bool
        let namePairs: UInt64
        let asciiCharMask: UInt64
        /// 首字母为 a-z 时的单比特掩码，用于目录级 hanInitialMask 剪枝。
        let firstLetterBit: UInt32
        /// 类似 `.ts` / `.md` 的扩展名后缀查询（点号开头且后接合法扩展名字符）。
        let isDottedSuffix: Bool
        private(set) var pronunciation: [UInt8]?
        private(set) var pattern: PinyinIndex.SyllablePattern?

        let isQuoted: Bool

        init(_ text: String, pronunciation: [UInt8]? = nil, isQuoted: Bool = false) {
            self.isQuoted = isQuoted
            self.text = FolderEntries.matchForm(text, isASCII: text.utf8.allSatisfy { $0 < 0x80 })
            let rawBytes = Array(self.text.utf8)
            bytes = rawBytes
            namePairs = FolderEntries.pairMask(rawBytes[...])
            asciiCharMask = FolderEntries.charMask(rawBytes)
            let ascii = rawBytes.allSatisfy { $0 < 0x80 }
            isASCII = ascii
            if let b0 = rawBytes.first, b0 >= 0x61 && b0 <= 0x7A {
                firstLetterBit = UInt32(1) &<< (b0 &- 0x61)
            } else {
                firstLetterBit = 0
            }
            isDottedSuffix = rawBytes.count >= 2 && rawBytes[0] == 0x2E
                && rawBytes.dropFirst().allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D || $0 == 0x2B }
            self.pronunciation = pronunciation
            if ascii && pronunciation == nil {
                pattern = PinyinIndex.SyllablePattern(rawBytes)
            } else {
                pattern = nil
            }
        }

        func workerCopy(preparePinyin: Bool = true) -> Self {
            var copy = self
            copy.bytes = bytes.withUnsafeBufferPointer { Array($0) }
            copy.pronunciation = pronunciation?.withUnsafeBufferPointer { Array($0) }
            if preparePinyin && isASCII && pronunciation == nil {
                copy.pattern = pattern?.workerCopy() ?? PinyinIndex.SyllablePattern(copy.bytes)
            }
            return copy
        }
    }

    static func terms(of query: String) -> [Term] {
        query.split(whereSeparator: { $0.isWhitespace }).map { Term(String($0)) }
    }

    /// 一次搜索。查询里带 /（或 Windows 的 \）就当成路径，例如 “art/gpt/style_reference.png”：
    /// 最后一段按名字搜，前面的文件夹对上得越多排得越前，对不上也照样列出名字对上的文件。
    /// 文件夹可以写访达里显示的名字（“桌面/…”）或 Windows 的叫法（“文档”“视频”）；“~/” 是个人文件夹；
    /// Windows 的盘符（“D:\”）去掉，旧硬盘上的路径照样找得到；两边的引号（Windows“复制为路径”会带上）和 file:// 去掉。
    struct Query {
        struct DirectoryInput {
            let folder: String
            /// 末尾的 / 明确要求列出子项。否则最后一段是本层的文件名。
            let listsChildren: Bool
        }

        /// 仅在有独立竖线时保存各分支（包括首个）。所有分支必须共享同一搜索范围。
        private(set) var alternatives: [Query] = []
        var branches: [Query] { alternatives.isEmpty ? [self] : alternatives }
        var needsMetadata: Bool {
            alternatives.isEmpty ? filters.needsMetadata : alternatives.contains { $0.filters.needsMetadata }
        }
        var matchesByName: Bool {
            alternatives.isEmpty ? terms.isEmpty : alternatives.allSatisfy { $0.terms.isEmpty }
        }
        var usesFolderWords: Bool { isPlainName && (terms.count > 1 || filters.hasNameConstraint) }
        var contentTerms: [String] {
            isPlainName ? terms.map(\.text) : contentText.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        }

        let filters: FileSearchFilters
        let contentText: String
        let fullName: Term
        let isPlainName: Bool
        private let isLiteral: Bool
        let directoryInput: DirectoryInput?
        /// 路径后接空格与多词（例如 `~/Desktop 报告 2025`）时，限定递归搜索的根目录。
        let scopedDirectory: String?
        /// 在主线程构建查询且路径未以 `/` 结尾时，先保存候选路径，交由后台搜索线程验证是否存在，避免主线程 `stat()` 阻塞。
        let pendingScopedPath: (folder: String, rest: String)?
        let terms: [Term]
        /// 路径里的文件夹，一段一段（比较用的形式），每段是能对上的写法（本来的、对应的真名）
        let folders: [Set<String>]
        /// 写的是完整路径（/ 开头）：存在的话直接放在最前面，没收录的位置（例如“资源库”里）也能打开
        let absolutePath: String?
        /// 带 / 但不像完整路径时，也可能是名字里的 /（访达把名字里的 : 显示成 /，例如“AC/DC”）：
        /// 整个查询再按名字搜一遍，取好的那个
        let nameTerms: [Term]?

        private static func looksLikeCopiedPath(_ value: String) -> Bool {
            if value.hasPrefix("/") || value.hasPrefix("~/") || value == "~" || value.hasPrefix("\\\\") || value.hasPrefix("file://") {
                return true
            }
            let chars = Array(value.prefix(3))
            return chars.count >= 2 && chars[0].isASCII && chars[0].isLetter && chars[1] == ":" && (chars.count == 2 || chars[2] == "\\" || chars[2] == "/")
        }

        /// 识别 `~/Desktop 报告 2025` 或 `/Users/me/Desktop/ 报告 2025`：
        /// 路径以 `/` 结尾时直接确认；否则优先查内存索引，仅在后台线程执行磁盘目录检测，绝不在主线程同步 `stat()`。
        private static func splitScopedPath(_ text: String, allowDiskStat: Bool) -> (folder: String, rest: String, confirmed: Bool)? {
            guard text.hasPrefix("/") || text.hasPrefix("~/") || text.hasPrefix("~ ") else { return nil }
            var splitIndex: String.Index?
            var i = text.startIndex
            var escaped = false
            while i < text.endIndex {
                let ch = text[i]
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch.isWhitespace {
                    splitIndex = i
                    break
                }
                i = text.index(after: i)
            }
            guard let splitIndex else { return nil }
            let rawHead = String(text[..<splitIndex])
            let rest = String(text[splitIndex...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rest.isEmpty else { return nil }
            let unescaped = rawHead.replacingOccurrences(of: #"\\(.)"#, with: "$1", options: .regularExpression)
            let endsWithSlash = unescaped.hasSuffix("/")
            let expanded = (unescaped == "~" || unescaped.hasPrefix("~/")) ? (NSHomeDirectory() + unescaped.dropFirst()) : unescaped
            var parts: [String] = []
            for raw in expanded.split(separator: "/") {
                let p = String(raw)
                if p == ".." { _ = parts.popLast() } else if !p.isEmpty && p != "." { parts.append(p) }
            }
            let normalized = parts.isEmpty ? "/" : "/" + parts.joined(separator: "/")
            if endsWithSlash || FileIndex.shared.hasIndexedDirectory(normalized) {
                return (normalized, rest, true)
            }
            if allowDiskStat {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: normalized, isDirectory: &isDir), isDir.boolValue else {
                    return nil
                }
                return (normalized, rest, true)
            }
            return (normalized, rest, false)
        }

        private init(scopedFolder: String, rest: String) {
            let parsed = FileSearchFilters.parseTokens(rest, literal: false)
            filters = parsed.filters
            contentText = parsed.words
            fullName = Term(parsed.words)
            isPlainName = true
            isLiteral = false
            directoryInput = nil
            scopedDirectory = scopedFolder
            pendingScopedPath = nil
            terms = parsed.tokens.map { Term($0.text, isQuoted: $0.isQuoted) }
            folders = []
            absolutePath = nil
            nameTerms = nil
            formAlternatives(rest)
        }

        private mutating func formAlternatives(_ text: String) {
            guard !isLiteral, text.contains("|") else { return }
            let parts = FileSearchFilters.alternatives(text)
            guard !parts.isEmpty else { return }
            let queries = parts.map { part in
                scopedDirectory.map { Self(scopedFolder: $0, rest: part) } ?? Self(part)
            }
            guard queries.allSatisfy({ $0.isPlainName && $0.scopedDirectory == scopedDirectory
                && (!$0.terms.isEmpty || !$0.filters.isEmpty) }) else { return }
            self = queries[0]
            alternatives = queries
        }

        /// 在后台搜索线程解析主线程延后的候选目录作用域。
        func resolvingScopedDirectory(in folders: IndexedFolders?) -> Self {
            guard scopedDirectory == nil, let candidate = pendingScopedPath else { return self }
            if folders?[candidate.folder] != nil {
                return Self(scopedFolder: candidate.folder, rest: candidate.rest)
            }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.folder, isDirectory: &isDir), isDir.boolValue {
                return Self(scopedFolder: candidate.folder, rest: candidate.rest)
            }
            return self
        }

        init(_ query: String) {
            var text = query.trimmingCharacters(in: .whitespacesAndNewlines)
            var literal = false
            // 仅当整段查询被一对完整外层引号包裹（内部不含闭合引号）时才按整体字面量剥离，
            // 避免把 `"annual report" "!draft"` 这类多段引号误剥成单个含引号的字面量。
            if let first = text.first, let last = text.last, text.count >= 2,
               ["\"": "\"", "'": "'", "“": "”", "‘": "’"][String(first)] == String(last) {
                let inner = String(text.dropFirst().dropLast())
                if !inner.contains(last) {
                    text = inner
                    literal = true
                }
            }
            if literal && !Self.looksLikeCopiedPath(text) {
                filters = FileSearchFilters()
                contentText = text
                fullName = Term(text)
                isPlainName = true
                isLiteral = true
                directoryInput = nil
                scopedDirectory = nil
                pendingScopedPath = nil
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                terms = trimmed.isEmpty ? [] : [Term(trimmed, isQuoted: true)]
                folders = []
                absolutePath = nil
                nameTerms = nil
                return
            }
            // 检查 `~/Desktop 报告 2025`（路径 + 空格 + 多词，递归搜索该目录）。
            var deferredScoped: (folder: String, rest: String)?
            if !literal, let scoped = Self.splitScopedPath(text, allowDiskStat: !Thread.isMainThread) {
                if scoped.confirmed {
                    self = Self(scopedFolder: scoped.folder, rest: scoped.rest)
                    return
                }
                deferredScoped = (scoped.folder, scoped.rest)
            }
            let rawTokens = literal ? [FileSearchFilters.Token(text: text, isQuoted: false)] : FileSearchFilters.tokenize(text)
            let hasUnquotedSlash = rawTokens.contains { !$0.isQuoted && ($0.text.contains("/") || $0.text.contains("\\")) }
            isPlainName = !hasUnquotedSlash
            isLiteral = literal
            scopedDirectory = nil
            pendingScopedPath = deferredScoped
            if isPlainName {
                let parsed = FileSearchFilters.parseTokens(text, literal: literal)
                filters = parsed.filters
                contentText = parsed.words
                fullName = Term(parsed.words)
                directoryInput = nil
                (terms, folders, absolutePath, nameTerms) = (parsed.tokens.map { Term($0.text, isQuoted: $0.isQuoted) }, [], nil, nil)
                formAlternatives(text)
                return
            }
            var endsInSlash = text.hasSuffix("/")
            if text.hasPrefix("file://"), let url = URL(string: text), url.isFileURL {
                text = url.path
                literal = true
                endsInSlash = url.hasDirectoryPath
            }
            let nativePath = text.hasPrefix("/") || text.hasPrefix("~/")
            if text.contains("/") {
                // Mac 的路径：\ 是终端里的转义（“My\ Project”）
                text = text.replacingOccurrences(of: #"\\(.)"#, with: "$1", options: .regularExpression)
            } else {
                // Windows 的路径；\\服务器\共享 是网络上的共享文件夹，接上以后在 /Volumes/共享 里
                text = text.replacingOccurrences(of: "\\", with: "/")
                if text.hasPrefix("//") {
                    let parts = text.split(separator: "/", omittingEmptySubsequences: true)
                    text = parts.count >= 2 ? "/Volumes/" + parts.dropFirst().joined(separator: "/") : text
                }
            }
            let looksAbsolute = text.hasPrefix("/") || text.hasPrefix("~")
            if text == "~" || text.hasPrefix("~/") { text = NSHomeDirectory() + text.dropFirst() }
            let chars = Array(text.prefix(3))
            if chars.count >= 2, chars[0].isASCII, chars[0].isLetter, chars[1] == ":", chars.count == 2 || chars[2] == "/" {
                text.removeFirst(2)
            }
            // 一段一段，去掉每段两边的空格（“桌面 / 塔防游戏”）和 “.”，“..” 回到上一层
            var parts: [String] = []
            for raw in text.split(separator: "/") {
                let part = raw.trimmingCharacters(in: .whitespaces)
                if part == ".." { _ = parts.popLast() } else if !part.isEmpty && part != "." { parts.append(part) }
            }
            let absolute = text.hasPrefix("/") ? "/" + parts.joined(separator: "/") : nil
            let parsed = FileSearchFilters.parseTokens(parts.last ?? "", literal: literal || endsInSlash)
            filters = parsed.filters
            contentText = filters.isEmpty ? query : parsed.words
            absolutePath = filters.isEmpty ? absolute.flatMap { $0.count > 1 ? $0 : nil } : nil
            fullName = Term(parsed.words)
            if nativePath, let absolute {
                let folder = endsInSlash ? absolute : (absolute as NSString).deletingLastPathComponent
                directoryInput = DirectoryInput(folder: folder, listsChildren: endsInSlash)
            } else {
                directoryInput = nil
            }
            nameTerms = !filters.isEmpty || looksAbsolute || query.contains("\\") ? nil : FileMatcher.terms(of: text.replacingOccurrences(of: "/", with: ":"))
            terms = parsed.tokens.map { Term($0.text, isQuoted: $0.isQuoted) }
            folders = parts.dropLast().map { part in
                let form = FolderEntries.matchForm(part, isASCII: part.utf8.allSatisfy { $0 < 0x80 })
                return Set([form] + (FileMatcher.folderAliases[form].map { [$0] } ?? []))
            }
        }

        func withHomophones() -> Self? {
            if !alternatives.isEmpty {
                let spoken = alternatives.compactMap { $0.withHomophones() }
                guard var first = spoken.first else { return nil }
                if spoken.count > 1 { first.alternatives = spoken }
                return first
            }
            guard isPlainName, !isLiteral, terms.flatMap({ $0.text.filter(Pinyin.isHan) }).count >= 2 else { return nil }
            let spoken = terms.map { term -> Term in
                guard term.text.contains(where: Pinyin.isHan) else { return term }
                let encoded = FolderEntries.encodePinyin(term.text)
                guard !encoded.isEmpty, !encoded.contains(0xFF) else { return term }
                return Term(term.text, pronunciation: encoded)
            }
            guard spoken.contains(where: { $0.pronunciation != nil }) else { return nil }
            return Self(copying: self, terms: spoken)
        }

        /// 各个工作线程反复读取词的字节与过滤器数组，独立存储避免在每条记录上争用同一引用计数。
        func workerCopy(preparePinyin: Bool = true) -> Self {
            var copy = Self(copying: self, terms: terms.map { $0.workerCopy(preparePinyin: preparePinyin) },
                            filters: filters.workerCopy())
            if !alternatives.isEmpty { copy.alternatives = alternatives.map { $0.workerCopy(preparePinyin: preparePinyin) } }
            return copy
        }

        private init(copying query: Self, terms: [Term], filters: FileSearchFilters? = nil) {
            self.filters = filters ?? query.filters
            contentText = query.contentText
            fullName = query.fullName
            isPlainName = query.isPlainName
            isLiteral = query.isLiteral
            directoryInput = query.directoryInput
            scopedDirectory = query.scopedDirectory
            pendingScopedPath = query.pendingScopedPath
            self.terms = terms
            folders = query.folders
            absolutePath = query.absolutePath
            nameTerms = query.nameTerms
        }

        /// 按文件所在的文件夹加的分：写的那几段连着对上，正好是这个文件夹 40、在它下面更深的地方 30；
        /// 没有连着对上时，对上几段给几分（最多 20）。没写文件夹时 0。
        func folderBonus(_ folder: String) -> Double {
            guard !folders.isEmpty else { return 0 }
            let parts = FolderEntries.matchForm(folder, isASCII: folder.utf8.allSatisfy { $0 < 0x80 })
                .split(separator: "/").map(String.init)
            let n = folders.count
            if parts.count >= n {
                for end in stride(from: parts.count, through: n, by: -1)
                where (0 ..< n).allSatisfy({ folders[$0].contains(parts[end - n + $0]) }) {
                    return end == parts.count ? 40 : 30
                }
            }
            let matched = folders.filter { forms in parts.contains { forms.contains($0) } }.count
            return 20 * Double(matched) / Double(n)
        }
    }

    /// 前一个字符是分隔符，这里算一个词的开头（“my-report” 里的 “report”）。
    private static func isWordStart(_ name: UnsafeBufferPointer<UInt8>, at position: Int) -> Bool {
        let previous = name[position - 1]
        if previous == 0x20 || previous == 0x2D || previous == 0x5F || previous == 0x2E || previous == 0x28 || previous == 0x5B {
            return true   // 空格 - _ . ( [
        }
        // 中文标点：U+3000–303F（、。「」【】《》）是 E3 80 xx，全角的 ！（）＿－ 等是 EF BC 81–8F
        guard position >= 3 else { return false }
        let lead = (name[position - 3], name[position - 2])
        return lead == (0xE3, 0x80) || (lead == (0xEF, 0xBC) && (0x81...0x8F).contains(previous))
    }

    /// ASCII 大小写折叠子串查找（ARM64 NEON SIMD16 + SIMD8 向量化扫描首尾字节，非字母首位走 memchr）。
    /// `needle` 须已转为小写 NFC 字节；`haystack` 可含未折叠的 ASCII 大写。
    static func findFolded(_ needle: [UInt8], in haystack: UnsafeBufferPointer<UInt8>) -> Int? {
        let n = needle.count, h = haystack.count
        guard n > 0, n <= h else { return n == 0 ? 0 : nil }
        guard let base = haystack.baseAddress else { return nil }
        let rawBase = UnsafeRawPointer(base)
        let first = needle[0]
        let firstIsAlpha = first >= 0x61 && first <= 0x7A
        let last = needle[n - 1]
        let lastIsAlpha = last >= 0x61 && last <= 0x7A
        let limit = h - n

        var start = 0
        if n == 1 {
            if !firstIsAlpha {
                guard let hit = memchr(base, Int32(first), h) else { return nil }
                return rawBase.distance(to: hit)
            }
            if h >= 16 {
                let firstVec = SIMD16<UInt8>(repeating: first)
                let mask20 = SIMD16<UInt8>(repeating: 0x20)
                while start + 16 <= h {
                    let chunk = rawBase.loadUnaligned(fromByteOffset: start, as: SIMD16<UInt8>.self)
                    let eq = (chunk | mask20) .== firstVec
                    let bits = unsafeBitCast(eq, to: SIMD2<UInt64>.self)
                    if bits[0] != 0 { return start + (bits[0].trailingZeroBitCount >> 3) }
                    if bits[1] != 0 { return start + 8 + (bits[1].trailingZeroBitCount >> 3) }
                    start += 16
                }
            }
            if start + 8 <= h {
                let chunk = rawBase.loadUnaligned(fromByteOffset: start, as: SIMD8<UInt8>.self)
                let eq = (chunk | SIMD8<UInt8>(repeating: 0x20)) .== SIMD8<UInt8>(repeating: first)
                let bits = unsafeBitCast(eq, to: UInt64.self)
                if bits != 0 { return start + (bits.trailingZeroBitCount >> 3) }
                start += 8
            }
            while start < h {
                if (haystack[start] | 0x20) == first { return start }
                start += 1
            }
            return nil
        }

        let lastOffset = n - 1
        // 非字母首位（如中文 UTF-8 首字节 0xE4...0xE9、数字、点号）：Apple memchr 已内置手写 NEON 汇编。
        if !firstIsAlpha {
            while start <= limit {
                guard let hit = memchr(base + start, Int32(first), limit - start + 1) else { return nil }
                let i = rawBase.distance(to: hit)
                let lbLast = haystack[i + lastOffset]
                let foldedLast = lastIsAlpha ? (lbLast | 0x20) : lbLast
                if foldedLast == last {
                    var j = 1
                    while j < lastOffset {
                        let b = haystack[i + j]
                        let lb = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                        if lb != needle[j] { break }
                        j += 1
                    }
                    if j == lastOffset { return i }
                }
                start = i + 1
            }
            return nil
        }

        // 多字节且首位为 ASCII 字母：SIMD16 + SIMD8 覆盖绝大多数真实文件名长度（含 10-24B 常见名）。
        if start + 16 <= limit + 1 {
            let firstVec = SIMD16<UInt8>(repeating: first)
            let lastVec = SIMD16<UInt8>(repeating: last)
            let mask20 = SIMD16<UInt8>(repeating: 0x20)
            while start + 16 <= limit + 1 {
                let c0 = rawBase.loadUnaligned(fromByteOffset: start, as: SIMD16<UInt8>.self)
                let eq0 = (c0 | mask20) .== firstVec
                let c1 = rawBase.loadUnaligned(fromByteOffset: start + lastOffset, as: SIMD16<UInt8>.self)
                let eq1 = lastIsAlpha ? ((c1 | mask20) .== lastVec) : (c1 .== lastVec)
                let both = eq0 .& eq1
                let bits = unsafeBitCast(both, to: SIMD2<UInt64>.self)
                var lo = bits[0]
                while lo != 0 {
                    let lane = lo.trailingZeroBitCount >> 3
                    lo &= ~(UInt64(0xFF) &<< (lane << 3))
                    let pos = start + lane
                    var j = 1
                    while j < lastOffset {
                        let b = haystack[pos + j]
                        let lb = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                        if lb != needle[j] { break }
                        j += 1
                    }
                    if j == lastOffset { return pos }
                }
                var hi = bits[1]
                while hi != 0 {
                    let lane = hi.trailingZeroBitCount >> 3
                    hi &= ~(UInt64(0xFF) &<< (lane << 3))
                    let pos = start + 8 + lane
                    var j = 1
                    while j < lastOffset {
                        let b = haystack[pos + j]
                        let lb = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                        if lb != needle[j] { break }
                        j += 1
                    }
                    if j == lastOffset { return pos }
                }
                start += 16
            }
        }
        if start + 8 <= limit + 1 {
            let firstVec = SIMD8<UInt8>(repeating: first)
            let lastVec = SIMD8<UInt8>(repeating: last)
            let mask20 = SIMD8<UInt8>(repeating: 0x20)
            let c0 = rawBase.loadUnaligned(fromByteOffset: start, as: SIMD8<UInt8>.self)
            let eq0 = (c0 | mask20) .== firstVec
            let c1 = rawBase.loadUnaligned(fromByteOffset: start + lastOffset, as: SIMD8<UInt8>.self)
            let eq1 = lastIsAlpha ? ((c1 | mask20) .== lastVec) : (c1 .== lastVec)
            var bits = unsafeBitCast(eq0 .& eq1, to: UInt64.self)
            while bits != 0 {
                let lane = bits.trailingZeroBitCount >> 3
                bits &= ~(UInt64(0xFF) &<< (lane << 3))
                let pos = start + lane
                var j = 1
                while j < lastOffset {
                    let b = haystack[pos + j]
                    let lb = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                    if lb != needle[j] { break }
                    j += 1
                }
                if j == lastOffset { return pos }
            }
            start += 8
        }

        while start <= limit {
            if (haystack[start] | 0x20) == first {
                let lbLast = haystack[start + lastOffset]
                let foldedLast = lastIsAlpha ? (lbLast | 0x20) : lbLast
                if foldedLast == last {
                    var j = 1
                    while j < lastOffset {
                        let b = haystack[start + j]
                        let lb = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                        if lb != needle[j] { break }
                        j += 1
                    }
                    if j == lastOffset { return start }
                }
            }
            start += 1
        }
        return nil
    }

    /// 子串第一次出现的位置（保留供测试及已折叠输入调用）。
    static func find(_ needle: [UInt8], in haystack: UnsafeBufferPointer<UInt8>) -> Int? {
        findFolded(needle, in: haystack)
    }

    static func find(_ needle: [UInt8], in haystack: [UInt8]) -> Int? {
        haystack.withUnsafeBufferPointer { findFolded(needle, in: $0) }
    }
}

/// 文件名索引（F1）：第一次扫描一遍，之后用 FSEvents 跟着文件变化更新。只存在内存里，不联网。
///
/// 搜索范围：个人文件夹（不含“资源库”）、应用程序、系统自带的应用程序、共享文件夹，以及外接硬盘。
/// 点号开头的用户文件也按名称收录；跳过系统杂项、应用包内部及工具缓存。
/// 外接硬盘可能很大、读起来很慢（例如 macOS 只读挂载的 NTFS 盘），放在第二轮后台扫，不耽误搜索。
/// NTFS 驱动（FSKit）查每个文件的属性很慢，而且一次只处理一个，所以外接硬盘只读目录（readdir），
/// 只给文件夹查隐藏标记，几块盘一起用几个线程扫：实测 6 万个文件从 10 秒降到 0.5 秒。
///
/// queue 合并扫描结果、处理 FSEvents。搜索在独立队列读取快照，状态在主线程发布。
final class FileIndex: ObservableObject {
    static let shared = FileIndex()

    @Published private(set) var fileCount = 0
    /// 第一轮（个人文件夹、应用程序）还没扫完
    @Published private(set) var isIndexing = false
    /// 第二轮：正在扫描外接硬盘
    @Published private(set) var isScanningDrives = false
    @Published private(set) var lastIndexed: Date?
    /// 没有权限读的文件夹（例如用户在系统询问时点了“不允许”的“桌面”）
    @Published private(set) var deniedFolders: [String] = []
    @Published private(set) var locationStatuses: [UUID: FileSearchLocationStatus] = [:]

    /// 是否包括外接硬盘。改了之后要重新建立索引才生效。只在主线程上改。
    var includeExternalDrives = true

    /// 文件内容索引（F2）。扫描完、文件有变化时，把要读内容的文件交给它。只在 queue 上读写，用 setContentIndex 设置
    private var contentIndex: ContentIndex?
    /// 这次要扫描的位置（包括还没扫到的外接硬盘），只在 queue 上读写
    private var plannedRoots: [String] = []

    private let queue: DispatchQueue
    private let scanQueue: DispatchQueue
    private let previewQueue = DispatchQueue(label: "MacShun.FileIndex.preview", qos: .userInitiated)
    private let watchQueue = DispatchQueue(label: "MacShun.FileIndex.watches", qos: .utility)
    // FSEvents 不能排在一次长时间的目录遍历之后。回调只合并路径，读盘、更新快照另行调度。
    private let deliveryQueue = DispatchQueue(label: "MacShun.FileIndex.events", qos: .utility)
    private let driveQueue: DispatchQueue
    private let driveCacheQueue = DispatchQueue(label: "MacShun.FileIndex.driveCache", qos: .background)
    private let networkQueue = DispatchQueue(label: "MacShun.FileIndex.network", qos: .utility, attributes: .concurrent)
    private let temporaryNetworkSearchQueue = DispatchQueue(label: "MacShun.FileIndex.networkSearch", qos: .utility)

    /// 以下只在 queue 上读写
    /// 文件夹路径 → 里面的文件
    private var folders = IndexedFolders()
    /// 这次扫描的位置（判断 FSEvents 的变化在不在范围里时用）
    private var scannedRoots: [String] = []
    /// 第几次建立索引。重新建立后，上一次还没扫完的结果作废
    private var activeGeneration = 0
    /// 正在扫描、还没并进索引的位置。这期间这些位置下的变化先记下来，扫完再处理，免得漏掉或被扫描结果盖掉
    private var pendingRoots: [String] = []
    private var deferredChanges: [String: Bool] = [:]
    private var scanningLocalRoots: [String] = []
    private var localPreview: LocalScanPreview?
    private var pendingLocalChanges: [String: Bool] = [:]
    private var pendingLocalFlushWork: DispatchWorkItem?
    private var scheduledLocalDebounce: TimeInterval = 0
    private var localPacing = LocalChangePacing()
    private var stormGuard = EventStormGuard()
    private var pendingDriveChanges = FileIndexChanges()
    private var driveIdentities: [String: DriveIdentity] = [:]
    /// 初扫或完整核对开始前的保守断点。安静的卷可能一直没有回调，不能写入 SinceNow 或 0。
    private var fullScanStarts: [String: FSEventStreamEventId] = [:]
    private var dirtyDriveRoots: Set<String> = []
    private var driveCacheGate = DriveCacheSaveGate()
    private var driveCacheFlushWork: DispatchWorkItem?
    private var driveCacheFlushDeadline: TimeInterval = 0
    /// 非阻塞运行健康快照（在 queue 上更新，主线程/排错摘要随时读取，绝不阻塞主线程）。
    private let healthMetrics = Locked<(health: RuntimeDiagnostics.FileIndexHealth, lastStormEventAt: TimeInterval?)>(
        (RuntimeDiagnostics.FileIndexHealth(), nil)
    )
    /// 搜索面板是否处于显示状态（主线程写，索引队列读）。
    private let isPanelActive = Locked(false)
    /// 睡眠、息屏或锁屏时暂存本地目录变化，醒来后统一合并刷新。
    private let isBackgroundPaused = Locked(false)
    /// 搜索只读一次快照，避免匹配和后台索引更新互相占住队列。
    private let nameCache = FileNameCache()
    private let searchQueue = DispatchQueue(label: "MacShun.FileIndex.search", qos: .userInitiated)
    /// 仅在 searchQueue 上缓存已读过的直系子项。事件发布新快照时也会重新核对。
    private var recentListings: [String: (stamp: DirectoryStamp, indexed: FolderEntries, listing: FolderEntries)] = [:]
    /// 缓存基于同一基础快照版本叠加后的 `IndexedFolders`，避免 FSEvents 到达前每次按键都生成新 Version 清空 FileNameCache。
    private var recentOverlay: (baseVersion: IndexedFolders.Version, stamps: [(String, DirectoryStamp)], folders: IndexedFolders)?
    private var finderTitleMatches: (title: String, setID: UUID, revisions: [UInt64], paths: [[String]])?
    /// 查询先看到了索引之外的变化。文件事件到达后要核对已经显示的结果。
    private let pendingRecentFolders = Locked(Set<String>())

    /// 文件名查询读取最近发布的完整批次。文件系统事件可能花几秒读盘，不能占住查询入口。
    private struct SearchSnapshot {
        var generation = 0
        var localRoots: [String] = []
        var folders = IndexedFolders()
        var network: [UUID: NetworkSearchSnapshot] = [:]
        var routes: [(location: FileSearchLocation, mounted: String?)] = []
        var failedShares: Set<UUID> = []
    }
    private let searchable = Locked(SearchSnapshot())

    /// Stream 持有回调上下文。晚到的回调通过弱引用访问索引，关停后不会访问已释放的对象。
    private final class WatchContext {
        weak var index: FileIndex?
        let generation: Int
        let roots: [String]
        let watchPaths: LocalWatchPaths
        private let pending = Locked(FileIndexChanges())

        init(_ index: FileIndex, roots: [String]) {
            self.index = index
            generation = index.searchable.withLock { $0.generation }
            self.roots = roots
            watchPaths = LocalWatchPaths(roots)
        }

        func submit(_ batch: FileIndexChanges) {
            guard !batch.isEmpty, let index else { return }
            let schedule = pending.update { pending in
                if pending.isEmpty { pending = batch; return true }
                pending.merge(batch)
                return false
            }
            guard schedule else { return }
            index.queue.async { [self, weak index] in
                guard let index, index.activeGeneration == generation else { return }
                let changes = pending.update { value in
                    let taken = value
                    value = FileIndexChanges()
                    return taken
                }
                if roots.first?.hasPrefix("/Volumes/") == true || !changes.files.isEmpty { index.enqueueDriveChanges(changes) }
                else { index.enqueueLocalChanges(watchPaths.directories(changes.directories)) }
            }
        }
    }

    /// 只在 watchQueue 上启动、冲刷及关闭，回调由 deliveryQueue 处理。
    private var localStreams: [FSEventStreamRef] = []
    private var externalStreamsByRoot: [String: FSEventStreamRef] = [:]

    /// 以下只在主线程上读写
    private var generation = 0
    private var started = false
    private var asleep = false
    private var screenAsleep = false
    private var screenLocked = false
    private var suspended: Bool { asleep || screenAsleep || screenLocked }
    private var activeDriveScans = 0
    private let driveRootTokens = Locked<(next: Int, byRoot: [String: Int])>((0, [:]))
    private var volumeObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    /// 这次扫描的外接硬盘
    private var currentDrives: [String] = []
    private var indexedLocations: [FileSearchLocation] = []
    private var networkPaths: [UUID: String] = [:]
    private var networkJobs: [UUID: Locked<Bool>] = [:]
    private var networkPoll: Timer?

    private let mainRoots: [String]
    private let recentFolders: [String]
    private let externalRoots: () -> [String]
    private let mountedVolumes: () -> [SearchVolume]
    private let driveCache: DriveIndexCache?
    private let driveIdentity: (String) -> DriveIdentity?

    init(mainRoots: [String] = FileIndex.defaultRoots, mountedVolumes: @escaping () -> [SearchVolume] = SearchVolume.mounted,
         externalRoots: @escaping () -> [String] = FileIndex.driveRoots,
         recentFolders: [String] = FileIndex.defaultRecentFolders,
         indexQueue: DispatchQueue = DispatchQueue(label: "MacShun.FileIndex", qos: .utility),
         scanQueue: DispatchQueue = DispatchQueue(label: "MacShun.FileIndex.scan", qos: .utility),
         driveQueue: DispatchQueue = DispatchQueue(label: "MacShun.FileIndex.drives", qos: .background),
         driveCache: DriveIndexCache? = DriveIndexCache(),
         driveIdentity: @escaping (String) -> DriveIdentity? = DriveIdentity.current(for:)) {
        queue = indexQueue
        self.scanQueue = scanQueue
        self.driveQueue = driveQueue
        self.externalRoots = externalRoots
        self.mainRoots = mainRoots
        self.recentFolders = recentFolders
        self.mountedVolumes = mountedVolumes
        self.driveCache = driveCache
        self.driveIdentity = driveIdentity
    }

    deinit {
        volumeObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        distributedObservers.forEach { DistributedNotificationCenter.default().removeObserver($0) }
        networkPoll?.invalidate()
        networkJobs.values.forEach { $0.set(true) }
        let existing = localStreams + Array(externalStreamsByRoot.values)
        if !existing.isEmpty {
            watchQueue.async {
                for stream in existing {
                    FSEventStreamStop(stream)
                    FSEventStreamInvalidate(stream)
                    FSEventStreamRelease(stream)
                }
            }
        }
    }

    static let home = FileManager.default.homeDirectoryForCurrentUser.path

    private static let defaultRecentFolders = ["Desktop", "Documents", "Downloads"].map { home + "/" + $0 }

    /// 第一轮扫描的位置。Safari 的真身在 Cryptexes 里，“应用程序”里只有一个带隐藏标记的替身
    private static let defaultRoots = [
        home, "/Applications", "/System/Applications", "/System/Cryptexes/App/System/Applications", "/Users/Shared",
    ]

    /// 判断挂载点是不是虚拟磁盘映像（.dmg 等）：安装包挂载时不该触发整盘扫描。
    private static func isDiskImage(mountPath: String) -> Bool {
        var info = statfs()
        guard statfs(mountPath, &info) == 0 else { return false }
        let device = withUnsafePointer(to: info.f_mntfromname) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        guard device.hasPrefix("/dev/") else { return false }
        let bsdName = String(device.dropFirst(5))
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else { return false }
        var service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        while service != 0 {
            let current = service
            if IOObjectConformsTo(current, "IOHDIXHDDrive") != 0
                || IOObjectConformsTo(current, "AppleDiskImageDevice") != 0 {
                IOObjectRelease(current)
                return true
            }
            var parent: io_registry_entry_t = 0
            let status = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent)
            IOObjectRelease(current)
            guard status == KERN_SUCCESS else { break }
            service = parent
        }
        return false
    }

    /// 外接硬盘（本地的、在访达里能看到的，不含系统盘和临时挂载的 .dmg 映像）
    private static func driveRoots() -> [String] {
        let keys: [URLResourceKey] = [.volumeIsRootFileSystemKey, .volumeIsLocalKey, .volumeIsBrowsableKey]
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        let local = Set(SearchVolume.mounted().lazy.filter(\.isLocal).map(\.path))
        return volumes.compactMap { volume in
            guard local.contains(volume.path), let values = try? volume.resourceValues(forKeys: Set(keys)),
                  values.volumeIsRootFileSystem != true, values.volumeIsLocal == true, values.volumeIsBrowsable == true,
                  volume.path.hasPrefix("/Volumes/"), !Self.isDiskImage(mountPath: volume.path)
            else { return nil }
            return volume.path
        }.sorted()
    }

    func setIndexedLocations(_ locations: [FileSearchLocation]) {
        guard indexedLocations != locations else { return }
        let localsChanged = indexedLocations.filter { $0.share == nil } != locations.filter { $0.share == nil }
        indexedLocations = locations
        guard started else { return }
        if localsChanged { rebuild() }
        pollNetworkLocations()
    }

    func makeLocation(for path: String) -> FileSearchLocation? {
        FileSearchLocation(path: path, mounts: mountedVolumes())
    }

    /// 开始建立索引并跟踪变化。已经开始过就不再重复。只在主线程上调用。
    func start() {
        guard !started else { return }
        started = true
        asleep = false
        screenAsleep = false
        screenLocked = false
        isBackgroundPaused.set(false)
        rebuild()
        pollNetworkLocations()
        // 接上或拔掉外接硬盘时只增量增删变化的那块盘，不重扫整个个人文件夹。
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            self.volumeObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.started else { return }
                self.pollNetworkLocations()
                if self.includeExternalDrives || self.indexedLocations.contains(where: { $0.share == nil && $0.path.hasPrefix("/Volumes/") }) {
                    self.reconcileDrives()
                }
            })
        }
        volumeObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.setSuspendedFlag { $0.asleep = true }
        })
        volumeObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.setSuspendedFlag { $0.asleep = false }
        })
        volumeObservers.append(center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.setSuspendedFlag { $0.screenAsleep = true }
        })
        volumeObservers.append(center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.setSuspendedFlag { $0.screenAsleep = false }
        })
        let distributed = DistributedNotificationCenter.default()
        distributedObservers.append(distributed.addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            self?.setSuspendedFlag { $0.screenLocked = true }
        })
        distributedObservers.append(distributed.addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in
            self?.setSuspendedFlag { $0.screenLocked = false }
        })
    }

    private func setSuspendedFlag(_ update: (FileIndex) -> Void) {
        guard started else { return }
        let wasSuspended = suspended
        update(self)
        let nowSuspended = suspended
        guard wasSuspended != nowSuspended else { return }
        isBackgroundPaused.set(nowSuspended)
        if nowSuspended {
            networkPoll?.invalidate()
            networkPoll = nil
        } else {
            flushPendingLocalChanges()
            pollNetworkLocations()
            if includeExternalDrives || indexedLocations.contains(where: { $0.share == nil && $0.path.hasPrefix("/Volumes/") }) {
                reconcileDrives()
            }
        }
    }

    /// 面板打开时立即冲刷 FSEvents 与合并中的本地变化；收起后恢复后台合并，降低常驻唤醒。
    func setPanelVisible(_ visible: Bool) {
        let changed = isPanelActive.update { old in
            guard old != visible else { return false }
            old = visible
            return true
        }
        if !visible {
            searchQueue.async {
                self.nameCache.reset()
                self.recentOverlay = nil
            }
        }
        guard changed, visible, started else { return }
        watchQueue.async {
            for stream in self.localStreams { FSEventStreamFlushAsync(stream) }
            for stream in self.externalStreamsByRoot.values { FSEventStreamFlushAsync(stream) }
        }
        flushPendingLocalChanges()
    }

    /// 供搜索过滤的用户排除文件夹（标准化路径，主线程更新，搜索线程只读）。
    private let excludedFoldersLock = Locked<[String]>([])

    func setExcludedFolders(_ paths: [String]) {
        let normalized = Array(Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })).sorted()
        let changed = excludedFoldersLock.update { old in
            guard old != normalized else { return false }
            old = normalized
            return true
        }
        if changed {
            queue.async {
                self.contentIndex?.setExcludedFolders(normalized)
            }
        }
    }

    var excludedFolders: [String] { excludedFoldersLock.get() }

    /// 纯内存判断路径是否已在当前索引快照中，避免在主线程触发磁盘 `stat()`。
    func hasIndexedDirectory(_ path: String) -> Bool {
        let snapshot = searchable.get()
        if snapshot.folders[path] != nil { return true }
        return snapshot.network.values.contains { $0.folders[path] != nil }
    }

    private func flushPendingLocalChanges() {
        let gen = generation
        let qos: DispatchQoS = isPanelActive.get() ? .userInitiated : .utility
        queue.async(qos: qos) {
            guard self.activeGeneration == gen else { return }
            self.previewLocalChanges(self.deferredChanges)
            self.applyPendingLocalChanges()
            self.applyPendingDriveChanges()
            if !self.dirtyDriveRoots.isEmpty && self.driveCacheFlushWork == nil {
                self.scheduleDriveCacheFlush(delay: DriveCacheSaveGate.quietDebounce)
            }
        }
    }

    /// 停止并清空，释放内存。关闭文件搜索时可一并清理外接盘磁盘缓存。
    func stop(clearDriveCache: Bool = false) {
        if clearDriveCache { self.clearDriveCache() }
        guard started else { return }
        started = false
        asleep = false
        screenAsleep = false
        screenLocked = false
        isBackgroundPaused.set(false)
        activeDriveScans = 0
        generation += 1
        let gen = generation
        searchable.set(SearchSnapshot(generation: gen))
        searchQueue.async {
            self.nameCache.reset()
            self.recentListings.removeAll()
            self.recentOverlay = nil
            self.finderTitleMatches = nil
            self.pendingRecentFolders.set([])
        }
        watchQueue.async { self.stopWatching() }
        volumeObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        volumeObservers = []
        distributedObservers.forEach { DistributedNotificationCenter.default().removeObserver($0) }
        distributedObservers = []
        networkPoll?.invalidate()
        networkPoll = nil
        networkJobs.values.forEach { $0.set(true) }
        networkJobs.removeAll()
        networkPaths = [:]
        locationStatuses = [:]
        queue.async {
            self.activeGeneration = gen
            self.folders = IndexedFolders()
            self.scannedRoots = []
            self.pendingRoots = []
            self.scanningLocalRoots = []
            self.localPreview = nil
            self.deferredChanges = [:]
            self.pendingLocalFlushWork?.cancel()
            self.pendingLocalFlushWork = nil
            self.scheduledLocalDebounce = 0
            self.pendingLocalChanges = [:]
            self.stormGuard.reset()
            self.localPacing = LocalChangePacing()
            self.pendingDriveChanges = FileIndexChanges()
            self.driveIdentities = [:]
            self.fullScanStarts = [:]
            self.dirtyDriveRoots = []
            self.driveCacheGate.reset()
            self.driveCacheFlushWork?.cancel()
            self.driveCacheFlushWork = nil
            self.driveCacheFlushDeadline = 0
            self.plannedRoots = []
            self.syncHealthMetrics()
        }
        fileCount = 0
        isIndexing = false
        isScanningDrives = false
        lastIndexed = nil
        deniedFolders = []
    }

    /// 清理所有外接硬盘磁盘缓存文件。
    func clearDriveCache() {
        guard let cache = driveCache else { return }
        driveCacheQueue.async { cache.clearAll() }
    }

    /// 退出时尽力保存小盘。监听、索引、写盘共用同一个期限，不能在主线程同步等扫描或 FSEvents 冲刷。
    func prepareForQuit() {
        guard let cache = driveCache else { return }
        let deadline = DispatchTime.now() + .milliseconds(600)
        let group = DispatchGroup()
        watchQueue.async(group: group) {
            guard DispatchTime.now() < deadline else { return }
            // 先取事件断点，再排队读快照。宁可重放少量事件，也不能让断点越过尚未应用的变化。
            let eventIDs = self.latestExternalEventIDs()
            self.queue.async(group: group) {
                guard DispatchTime.now() < deadline else { return }
                self.driveCacheFlushWork?.cancel()
                self.driveCacheFlushWork = nil
                self.driveCacheFlushDeadline = 0
                guard self.pendingDriveChanges.isEmpty else { return }
                for root in self.dirtyDriveRoots {
                    guard DispatchTime.now() < deadline else { return }
                    guard let identity = self.driveIdentities[root], let eventID = eventIDs[root] ?? self.fullScanStarts[root],
                          self.canSaveDrive(root),
                          !self.driveCacheGate.defersQuitSave(root: root, now: ProcessInfo.processInfo.systemUptime) else { continue }
                    let snapshot = self.folders
                    self.driveCacheQueue.async(group: group) {
                        cache.save(root: root, identity: identity, eventID: eventID, index: snapshot, fileLimit: 50_000,
                                   isCancelled: { DispatchTime.now() >= deadline })
                    }
                }
            }
        }
        _ = group.wait(timeout: deadline)
    }

    private func assignDriveToken(for roots: [String]) -> Int {
        driveRootTokens.update { state in
            state.next &+= 1
            let token = state.next
            for root in roots { state.byRoot[root] = token }
            return token
        }
    }

    private func revokeDriveTokens(under removedRoots: [String]) {
        guard !removedRoots.isEmpty else { return }
        driveRootTokens.update { state in
            for key in Array(state.byRoot.keys) where removedRoots.contains(where: { SearchVolume.contains(key, under: $0) }) {
                state.byRoot.removeValue(forKey: key)
            }
        }
    }

    private func activeDriveRoots(_ roots: [String], token: Int) -> [String] {
        driveRootTokens.withLock { state in
            roots.filter { state.byRoot[$0] == token }
        }
    }

    /// 接上或拔掉外接硬盘时只增删对应外接盘，不重扫个人文件夹和应用程序。
    private func reconcileDrives() {
        let newVolumes = includeExternalDrives ? externalRoots() : []
        let locals = indexedLocations.filter { $0.share == nil }
        let configured = Self.uniquePaths(self.mainRoots + locals.map(\.path))
        let mountedExplicit = configured.filter { path in
            newVolumes.contains { SearchVolume.contains(path, under: $0) }
                || (path.hasPrefix("/Volumes/") && FileManager.default.fileExists(atPath: path))
        }
        let allNewDrives = Self.uniquePaths(newVolumes + mountedExplicit)
        guard allNewDrives != currentDrives else { return }
        // 主盘初扫还没完成时直接重扫，保持状态简单一致。
        guard !isIndexing, lastIndexed != nil else { rebuild(); return }
        let oldDrives = currentDrives
        currentDrives = allNewDrives
        func isVolumePath(_ path: String) -> Bool {
            path.hasPrefix("/Volumes/") || newVolumes.contains { SearchVolume.contains(path, under: $0) }
        }
        let addedRoots = allNewDrives.filter { !oldDrives.contains($0) }
        let removedRoots = oldDrives.filter { !allNewDrives.contains($0) }
        let addedLocations = locals.filter { loc in addedRoots.contains { SearchVolume.contains(loc.path, under: $0) } }
        let removedLocations = locals.filter { loc in removedRoots.contains { SearchVolume.contains(loc.path, under: $0) } }
        revokeDriveTokens(under: removedRoots)
        let driveToken = addedRoots.isEmpty ? 0 : assignDriveToken(for: addedRoots)
        let gen = generation
        let mainRoots = configured.filter { !isVolumePath($0) }
        let allRoots = Self.uniquePaths(mainRoots + allNewDrives)
        searchable.update {
            $0.localRoots = allRoots
        }
        if !removedLocations.isEmpty { updateLocalStatuses(removedLocations, available: []) }
        if !addedLocations.isEmpty { updateLocalStatuses(addedLocations, available: nil) }
        if !addedRoots.isEmpty {
            activeDriveScans += 1
            isScanningDrives = true
        }
        if !removedRoots.isEmpty {
            searchQueue.async { self.recentOverlay = nil }
        }
        queue.async {
            guard self.activeGeneration == gen else { return }
            self.plannedRoots = allRoots
            self.contentIndex?.setSearchRoots(allRoots)
            if !removedRoots.isEmpty {
                self.scannedRoots.removeAll { r in removedRoots.contains { SearchVolume.contains(r, under: $0) } }
                self.pendingRoots.removeAll { r in removedRoots.contains { SearchVolume.contains(r, under: $0) } }
                self.deferredChanges = self.deferredChanges.filter { path, _ in
                    !removedRoots.contains { SearchVolume.contains(path, under: $0) }
                }
                for root in removedRoots {
                    self.driveIdentities[root] = nil
                    self.fullScanStarts[root] = nil
                    self.dirtyDriveRoots.remove(root)
                    self.driveCacheGate.remove(root: root)
                }
                self.syncHealthMetrics()
                var removedAny = false
                for (folder, _) in self.folders where removedRoots.contains(where: { SearchVolume.contains(folder, under: $0) }) {
                    self.folders[folder] = nil
                    removedAny = true
                }
                if removedAny { self.publishCount() }
            }
            if !addedRoots.isEmpty {
                self.pendingRoots.append(contentsOf: addedRoots.filter { !self.pendingRoots.contains($0) })
            }
            let watchExternal = allNewDrives.filter { $0.hasPrefix("/Volumes/") }
            let unvisited = Set(self.folders.lazy.map(\.key).filter { path in
                addedRoots.contains { SearchVolume.contains(path, under: $0) }
            })
            self.watchQueue.async {
                guard self.isCurrentScan(gen) else { return }
                self.restartExternalWatching(watchExternal)
                guard !addedRoots.isEmpty else { return }
                self.driveQueue.async {
                    self.scanDrives(addedRoots, unvisited: unvisited, locations: addedLocations, generation: gen, driveToken: driveToken, useCache: true)
                }
            }
        }
    }

    /// 重新扫描一遍：先扫个人文件夹和应用程序，扫完就能搜；再在后台加载/扫描外接硬盘。只在主线程上调用。
    /// `ignoreDriveCache` 为 true 时（用户手动点“重新建立索引”）强制全盘重扫外接硬盘并刷新磁盘缓存。
    func rebuild(ignoreDriveCache: Bool = false) {
        generation += 1
        let gen = generation
        let locals = indexedLocations.filter { $0.share == nil }
        let configured = Self.uniquePaths(self.mainRoots + locals.map(\.path))
        let volumes = includeExternalDrives ? externalRoots() : []
        func onDrive(_ path: String) -> Bool {
            path.hasPrefix("/Volumes/") || volumes.contains { SearchVolume.contains(path, under: $0) }
        }
        let mainRoots = configured.filter { !onDrive($0) }
        let mountedExplicit = configured.filter { path in
            volumes.contains { SearchVolume.contains(path, under: $0) }
                || (path.hasPrefix("/Volumes/") && FileManager.default.fileExists(atPath: path))
        }
        let drives = Self.uniquePaths(volumes + mountedExplicit)
        let mainLocations = locals.filter { !onDrive($0.path) }
        let driveLocations = locals.filter { onDrive($0.path) }
        searchable.update {
            $0.generation = gen
            $0.localRoots = Self.uniquePaths(mainRoots + drives)
        }
        currentDrives = drives
        driveRootTokens.update { $0.byRoot.removeAll() }
        let driveToken = drives.isEmpty ? 0 : assignDriveToken(for: drives)
        updateLocalStatuses(locals, available: nil)
        let isFirstScan = lastIndexed == nil
        isIndexing = true
        activeDriveScans = drives.isEmpty ? 0 : 1
        isScanningDrives = !drives.isEmpty
        let keepDrives = includeExternalDrives
        searchQueue.async { self.recentOverlay = nil }
        queue.async {
            self.activeGeneration = gen
            let roots = mainRoots + drives
            let retired = self.plannedRoots.filter { old in !roots.contains { SearchVolume.contains(old, under: $0) } }
            self.plannedRoots = roots
            self.pendingRoots = roots
            self.scanningLocalRoots = mainRoots
            self.localPreview = nil
            self.deferredChanges = [:]
            self.pendingLocalFlushWork?.cancel()
            self.pendingLocalFlushWork = nil
            self.scheduledLocalDebounce = 0
            self.pendingLocalChanges = [:]
            self.stormGuard.reset()
            self.localPacing = LocalChangePacing()
            self.pendingDriveChanges = FileIndexChanges()
            self.driveCacheFlushWork?.cancel()
            self.driveCacheFlushWork = nil
            self.driveCacheFlushDeadline = 0
            self.driveIdentities = [:]
            self.fullScanStarts = [:]
            self.dirtyDriveRoots.removeAll()
            self.driveCacheGate.reset()
            self.contentIndex?.setSearchRoots(roots)
            self.syncHealthMetrics()
            if !retired.isEmpty || isFirstScan {
                var pruned = false
                for (folder, _) in self.folders where !roots.contains(where: { SearchVolume.contains(folder, under: $0) })
                    || (isFirstScan && mainRoots.contains(where: { SearchVolume.contains(folder, under: $0) })) {
                    self.folders[folder] = nil
                    pruned = true
                }
                if pruned { self.publishCount() }
            }
            // 关掉了“包括外接硬盘”时，内容索引里外接硬盘上的文件也去掉；只是拔掉了的留着，插回来不用重新读
            self.contentIndex?.prune(keeping: configured + (keepDrives ? ["/Volumes"] : []))
        }
        scanQueue.async {
            self.watchQueue.sync {
                if self.isCurrentScan(gen) { self.restartWatching(mainRoots + drives) }
            }
            let begin = Date()
            // 首次冷扫直接流式并入 self.folders，不再额外堆积一份全量 Dictionary 造成双倍峰值内存。
            var result: [String: FolderEntries] = [:]
            var streamedCount = 0
            var denied: [String] = []
            let cancelled = { !self.isCurrentScan(gen) }
            Self.scanLocalRoots(mainRoots, denied: &denied, isCancelled: cancelled, canReadInParallel: {
                let device = ProcessInfo.processInfo
                return isFirstScan && device.activeProcessorCount >= 4 && !device.isLowPowerModeEnabled
                    && device.thermalState == .nominal
            }) { batch in
                if isFirstScan {
                    streamedCount += batch.values.reduce(0) { $0 + $1.count }
                    // 冷启动还没有上一轮快照。已经读完的目录先供查询，正文仍在主盘扫描结束后统一核对。
                    self.queue.sync {
                        guard self.isCurrentScan(gen) else { return }
                        self.folders.merge(batch)
                        self.localPreview?.merge(batch)
                        self.publishCount()
                    }
                } else {
                    result.merge(batch) { _, new in new }
                }
            }
            guard !cancelled() else { return }
            let scannedTotal = isFirstScan ? streamedCount : result.values.reduce(0) { $0 + $1.count }
            Log.app.notice("文件索引：第一轮 \(scannedTotal, privacy: .public) 个，用时 \(Date().timeIntervalSince(begin), format: .fixed(precision: 2), privacy: .public) 秒")
            self.queue.async {
                guard self.isCurrentScan(gen) else { return }
                var unvisited = Set<String>()
                if !isFirstScan {
                    if drives.isEmpty {
                        self.folders = IndexedFolders(result)
                    } else {
                        // 主盘扫描结束时，外接盘的旧目录仍可搜索。扫描批次会逐项核销。
                        for (path, _) in self.folders where result[path] == nil {
                            if drives.contains(where: { SearchVolume.contains(path, under: $0) }) { unvisited.insert(path) }
                            else { self.folders[path] = nil }
                        }
                        self.folders.merge(result)
                    }
                } else if !drives.isEmpty {
                    for (path, _) in self.folders where drives.contains(where: { SearchVolume.contains(path, under: $0) }) {
                        unvisited.insert(path)
                    }
                }
                self.scannedRoots = mainRoots
                self.scanningLocalRoots = []
                self.localPreview = nil
                let scopes = mainRoots.map { ContentIndex.Scope(folder: $0, recursive: true) }
                if isFirstScan {
                    self.sendContent(
                        self.folders.lazy.filter { path, _ in mainRoots.contains { SearchVolume.contains(path, under: $0) } },
                        scopes: scopes
                    )
                } else {
                    self.sendContent(result, scopes: scopes)
                }
                self.finishedScanning(mainRoots)
                let available = Set(mainLocations.lazy.map(\.path).filter { isFirstScan ? (self.folders[$0] != nil) : (result[$0] != nil) })
                self.publishCount { _ in
                    self.isIndexing = false
                    self.lastIndexed = Date()
                    self.deniedFolders = denied
                    self.updateLocalStatuses(mainLocations, available: available)
                }
                malloc_zone_pressure_relief(nil, 0)
                guard !drives.isEmpty else { return }
                self.driveQueue.async {
                    self.scanDrives(drives, unvisited: unvisited, locations: driveLocations, generation: gen, driveToken: driveToken, useCache: !ignoreDriveCache)
                }
            }
        }
    }

    private static func uniquePaths(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    private func updateLocalStatuses(_ locals: [FileSearchLocation], available: Set<String>?) {
        var statuses = locationStatuses.filter { id, _ in indexedLocations.contains { $0.id == id } }
        for location in locals {
            statuses[location.id] = available.map { $0.contains(location.path) ? .ready : .unavailable } ?? .indexing
        }
        if locationStatuses != statuses { locationStatuses = statuses }
    }

    /// SMB changes are reconciled off the local scan queue. A stalled share keeps at most one scan in flight.
    func pollNetworkLocations(forceRefresh: Bool = false) {
        guard started, !suspended else { return }
        let locations = indexedLocations.filter { $0.share != nil }
        if locations.isEmpty {
            networkPoll?.invalidate()
            networkPoll = nil
        } else if networkPoll == nil {
            let timer = Timer(timeInterval: 300, repeats: true) { [weak self] _ in
                self?.pollNetworkLocations()
            }
            timer.tolerance = 30
            RunLoop.main.add(timer, forMode: .default)
            networkPoll = timer
        }
        let mounts = locations.isEmpty ? [] : mountedVolumes()
        let routes = locations.map { (location: $0, mounted: $0.mountedPath(in: mounts)) }
        let paths = Dictionary(routes.compactMap { route in route.mounted.map { (route.location.id, $0) } },
                               uniquingKeysWith: { first, _ in first })
        for id in networkJobs.keys where networkPaths[id] != paths[id] { networkJobs[id]?.set(true) }
        var statuses = locationStatuses.filter { id, _ in indexedLocations.contains { $0.id == id } }
        for location in locations {
            let id = location.id
            if paths[id] == nil { statuses[id] = .offline }
            else if paths[id] != networkPaths[id] { statuses[id] = .indexing }
        }
        networkPaths = paths
        if statuses != locationStatuses { locationStatuses = statuses }
        let removed = searchable.update { state in
            state.routes = routes
            let stale = state.network.keys.filter { state.network[$0]?.root != paths[$0] }
            for id in stale { state.network[id] = nil }
            state.failedShares.formIntersection(Set(paths.keys))
            return !stale.isEmpty
        }
        if removed { queue.async { self.publishCount() } }
        for route in routes {
            guard let path = route.mounted, networkJobs[route.location.id] == nil else { continue }
            startNetworkScan(id: route.location.id, path: path, forceRefresh: forceRefresh)
        }
    }

    private func startNetworkScan(id: UUID, path: String, forceRefresh: Bool = false) {
        let cancelled = Locked(false)
        networkJobs[id] = cancelled
        if locationStatuses[id] != .ready { locationStatuses[id] = .indexing }
        let previous = forceRefresh ? nil : searchable.update { $0.network[id] }
        networkQueue.async {
            let snapshot = NetworkSearchSnapshot.read(path, reusing: previous, cancelled: { cancelled.get() })
            DispatchQueue.main.async {
                self.networkJobs[id] = nil
                guard self.started else { return }
                guard !cancelled.get(), self.networkPaths[id] == path else {
                    if !self.suspended, let replacement = self.networkPaths[id] { self.startNetworkScan(id: id, path: replacement) }
                    return
                }
                self.locationStatuses[id] = snapshot == nil ? .offline : .ready
                self.searchable.update { state in
                    state.network[id] = snapshot
                    if snapshot == nil { state.failedShares.insert(id) }
                    else { state.failedShares.remove(id) }
                }
                self.queue.async { self.publishCount() }
            }
        }
    }

    func isMountedLocation(_ path: String) -> Bool {
        mountedVolumes().contains { $0.path.hasPrefix("/Volumes/") && $0.contains(path) }
    }

    @MainActor func isAvailableDrive(_ path: String) -> Bool {
        !includeExternalDrives && mountedVolumes().contains { $0.isLocal && $0.path == path }
            && !indexedLocations.contains { $0.path == path }
            && !excludedFolders.contains { SearchVolume.contains(path, under: $0) }
    }

    /// 空结果页才查询可选的本地外接盘。只读取挂载信息，不枚举盘内文件。
    @MainActor func unindexedDrives() async -> [String] {
        guard !includeExternalDrives else { return [] }
        let roots = externalRoots
        let drives = await Task.detached(priority: .utility) { roots() }.value
        guard !Task.isCancelled, !includeExternalDrives else { return [] }
        let snapshot = searchable.get()
        let omitted = excludedFoldersLock.get() + indexedLocations.map(\.path)
        return drives.filter { drive in
            snapshot.folders[drive] == nil && !omitted.contains { SearchVolume.contains(drive, under: $0) }
        }
    }

    func isFolderIndexed(_ path: String, completion: @escaping (Bool) -> Void) {
        let snapshot = searchable.get()
        let indexed = snapshot.folders[path] != nil || snapshot.network.values.contains { $0.folders[path] != nil }
            || snapshot.routes.contains { route in
                SearchVolume.contains(path, under: route.location.path)
                    || route.mounted.map { SearchVolume.contains(path, under: $0) } == true
            }
        DispatchQueue.main.async { completion(indexed) }
    }

    func activePath(for location: FileSearchLocation) -> String {
        networkPaths[location.id] ?? location.path
    }

    func resolvedLocationPath(_ path: String) -> String {
        guard let location = indexedLocations.filter({ networkPaths[$0.id] != nil && SearchVolume.contains(path, under: $0.path) })
            .max(by: { $0.path.count < $1.path.count }) else { return path }
        return activePath(for: location) + path.dropFirst(location.path.count)
    }

    private func isCurrentScan(_ gen: Int) -> Bool {
        searchable.update { $0.generation == gen }
    }

    /// 第二轮：外接硬盘优先从本地磁盘缓存秒级恢复并由 FSEvents 追赶增量；无缓存或强制重建时再多线程扫盘并落盘。
    private func scanDrives(_ drives: [String], unvisited: Set<String>, locations: [FileSearchLocation],
                            generation gen: Int, driveToken: Int, useCache: Bool) {
        let begin = Date()
        var remaining = unvisited
        let isStillActive: () -> Bool = {
            self.isCurrentScan(gen) && !self.activeDriveRoots(drives, token: driveToken).isEmpty
        }

        var identities: [String: DriveIdentity] = [:]
        var cachedRoots: [String] = []
        var resumeEvents: [String: FSEventStreamEventId] = [:]
        var toScan: [String] = []
        var scanStartEventIDs: [String: FSEventStreamEventId] = [:]

        for root in drives {
            guard isStillActive() else { break }
            guard !self.activeDriveRoots([root], token: driveToken).isEmpty else { continue }
            let identity = driveIdentity(root)
            if let identity { identities[root] = identity }
            if useCache, let cache = driveCache, let identity {
                let loadBegin = Date()
                if var snapshot = cache.load(root: root, identity: identity, isCancelled: { !isStillActive() }) {
                    cachedRoots.append(root)
                    if let eventID = identity.resumableEventID(from: snapshot.header, currentEventID: FSEventsGetCurrentEventId()) {
                        resumeEvents[root] = eventID
                    }
                    let durable = resumeEvents[root] != nil && snapshot.header.fseventsUUID != nil
                    let cacheBytes = durable ? cache.storedSize(for: identity.volumeID) : 0
                    self.queue.sync {
                        guard self.isCurrentScan(gen) else { return }
                        let allowed = self.activeDriveRoots([root], token: driveToken).filter { self.plannedRoots.contains($0) }
                        guard !allowed.isEmpty else { return }
                        self.driveIdentities[root] = identity
                        if durable {
                            let age = max(0, Date().timeIntervalSince1970 - snapshot.header.savedAt)
                            self.driveCacheGate.noteJournaledCache(root: root, bytes: cacheBytes,
                                                                  savedAt: ProcessInfo.processInfo.systemUptime - age)
                        }
                        // 大盘直接接管已经分区的快照，只复制较小的一侧。缓存恢复不再枚举全部正文属性。
                        if !remaining.isEmpty { remaining = remaining.filter { snapshot.folders[$0] == nil } }
                        self.folders.adopt(&snapshot.folders)
                        self.publishCount()
                    }
                    Log.app.notice("文件索引：外接硬盘从缓存恢复 \(root, privacy: .public)（\(snapshot.header.fileCount, privacy: .public) 个），用时 \(Date().timeIntervalSince(loadBegin), format: .fixed(precision: 2), privacy: .public) 秒")
                    continue
                }
            }
            scanStartEventIDs[root] = FSEventsGetCurrentEventId()
            toScan.append(root)
        }

        // 已从缓存恢复的外接盘若具备连续的 FSEvents 断点，按各自的 eventID 重启监听以追赶退出期间的变动。
        if !resumeEvents.isEmpty && isStillActive() {
            watchQueue.sync {
                guard self.isCurrentScan(gen) else { return }
                for (root, sinceWhen) in resumeEvents where root.hasPrefix("/Volumes/") {
                    guard !self.activeDriveRoots([root], token: driveToken).isEmpty else { continue }
                    self.restartExternalStream(for: root, sinceWhen: sinceWhen)
                }
            }
        }

        if !toScan.isEmpty && isStillActive() {
            Self.scanTreesInParallel(toScan, threads: 4, previous: { path in
                self.searchable.update { $0.folders[path] }
            }, isCancelled: { !isStillActive() }) { batch in
                // 等这一批并入后才继续读盘，限制排队的批次，同时保留独立的查询队列。
                self.queue.sync {
                    guard self.isCurrentScan(gen) else { return }
                    let allowed = self.activeDriveRoots(toScan, token: driveToken).filter { self.plannedRoots.contains($0) }
                    guard !allowed.isEmpty else { return }
                    self.mergeDriveBatch(batch, allowedRoots: allowed, remaining: &remaining)
                }
            }
        }
        // 等待扫描期间或历史重放中已发生的文件事件送达索引队列，再合并其最终状态。
        let latestEvents = watchQueue.sync { () -> [String: FSEventStreamEventId] in
            self.flushWatchedChanges(gen)
            return self.latestExternalEventIDs()
        }
        // 在 driveQueue 上刷新初扫时尚未拿到 fseventsUUID 的外接卷身份，避免在主索引串行队列上执行外接卷 I/O。
        for root in toScan where isStillActive() {
            if let initial = identities[root], initial.fseventsUUID == nil,
               let refreshed = self.driveIdentity(root),
               refreshed.volumeID == initial.volumeID {
                identities[root] = refreshed
            }
        }
        queue.async {
            guard self.isCurrentScan(gen) else { return }
            let stillPlanned = self.activeDriveRoots(drives, token: driveToken).filter { self.plannedRoots.contains($0) }
            for root in stillPlanned {
                if !self.scannedRoots.contains(root) { self.scannedRoots.append(root) }
                if let identity = identities[root] { self.driveIdentities[root] = identity }
            }
            self.applyPendingDriveChanges()
            if !stillPlanned.isEmpty {
                let scannedNow = stillPlanned.filter { toScan.contains($0) }
                // 设备日志已重置或断点无效时，先显示旧索引，再按当前挂载位置核对一次。
                for root in stillPlanned where root.hasPrefix("/Volumes/") && cachedRoots.contains(root) && resumeEvents[root] == nil {
                    self.deferredChanges[root] = true
                }
                let validRemaining = remaining.filter { path in stillPlanned.contains { SearchVolume.contains(path, under: $0) } }
                self.finishDriveScan(stillPlanned, remaining: validRemaining, pruneContentRoots: scannedNow)
                self.finishedScanning(stillPlanned)
                for root in scannedNow {
                    if let start = scanStartEventIDs[root], start > 0 { self.fullScanStarts[root] = start }
                    guard let identity = identities[root] else { continue }
                    guard self.canSaveDrive(root) else {
                        self.markDriveDirty(for: root)
                        continue
                    }
                    let eventID = max(scanStartEventIDs[root] ?? 0, latestEvents[root] ?? 0)
                    self.driveCacheGate.noteSaved(root: root, now: ProcessInfo.processInfo.systemUptime)
                    self.enqueueDriveCacheSave(root: root, identity: identity, eventID: eventID)
                }
                self.syncHealthMetrics()
            }
            let count = self.folders.fileCount
            Log.app.notice("文件索引：外接硬盘就绪（缓存 \(cachedRoots.count, privacy: .public) 块、扫描 \(toScan.count, privacy: .public) 块），共 \(count, privacy: .public) 个，用时 \(Date().timeIntervalSince(begin), format: .fixed(precision: 1), privacy: .public) 秒")
            malloc_zone_pressure_relief(nil, 0)
            let activeLocations = locations.filter { loc in stillPlanned.contains { SearchVolume.contains(loc.path, under: $0) } }
            let available = Set(activeLocations.lazy.map(\.path).filter { self.folders[$0] != nil })
            self.publishCount { _ in
                self.activeDriveScans = max(0, self.activeDriveScans - 1)
                self.isScanningDrives = self.activeDriveScans > 0
                if !activeLocations.isEmpty { self.updateLocalStatuses(activeLocations, available: available) }
            }
        }
    }

    private func mergeDriveBatch(_ batch: [String: FolderEntries], allowedRoots: [String], remaining: inout Set<String>) {
        var changed = false
        var accepted: [String: FolderEntries] = [:]
        let collectContent = contentIndex != nil
        for (path, entries) in batch {
            guard allowedRoots.contains(where: { SearchVolume.contains(path, under: $0) }) else { continue }
            remaining.remove(path)
            if collectContent { accepted[path] = entries }
            if folders[path] != entries {
                folders[path] = entries
                changed = true
            }
        }
        if changed { publishCount() }
        if !accepted.isEmpty { contentIndex?.sync(folders: accepted, driveScan: true) }
    }

    private func finishDriveScan(_ roots: [String], remaining: Set<String>, pruneContentRoots: [String]? = nil) {
        for path in remaining { folders[path] = nil }
        if !remaining.isEmpty { publishCount() }
        let contentRoots = pruneContentRoots ?? roots
        if !contentRoots.isEmpty {
            contentIndex?.removeMissing(in: folders, scopes: contentRoots.map { .init(folder: $0, recursive: true) })
        }
    }

    private func enqueueDriveCacheSave(root: String, identity: DriveIdentity, eventID: UInt64) {
        guard let cache = driveCache, let token = driveRootTokens.withLock({ $0.byRoot[root] }) else { return }
        let snapshot = folders
        let gen = activeGeneration
        driveCacheQueue.async {
            let begin = Date()
            let cancelled = {
                !self.isCurrentScan(gen) || self.driveRootTokens.withLock { $0.byRoot[root] != token }
            }
            if cache.save(root: root, identity: identity, eventID: eventID, index: snapshot, isCancelled: cancelled) {
                if identity.fseventsUUID != nil && eventID > 0 {
                    let size = cache.storedSize(for: identity.volumeID)
                    self.queue.async {
                        guard !cancelled() else { return }
                        self.driveCacheGate.noteJournaledCache(root: root, bytes: size, savedAt: ProcessInfo.processInfo.systemUptime)
                    }
                }
                Log.app.notice("文件索引：已保存外接盘缓存，用时 \(Date().timeIntervalSince(begin), format: .fixed(precision: 2), privacy: .public) 秒")
            }
        }
    }

    /// 整盘与单独收录的子目录可能重叠。任何一侧还在核对时，双方都不能保存更新的断点。
    private func canSaveDrive(_ root: String) -> Bool {
        !pendingRoots.contains { SearchVolume.contains(root, under: $0) || SearchVolume.contains($0, under: root) }
    }

    private func markDriveDirty(for folder: String, recursive: Bool = false) {
        guard driveCache != nil else { return }
        var changed = false
        for root in driveIdentities.keys where SearchVolume.contains(folder, under: root)
            || (recursive && SearchVolume.contains(root, under: folder)) {
            dirtyDriveRoots.insert(root)
            driveCacheGate.recordDirty(root: root)
            changed = true
        }
        guard changed else { return }
        syncHealthMetrics()
        scheduleDriveCacheFlush(delay: DriveCacheSaveGate.quietDebounce)
    }

    private func scheduleDriveCacheFlush(delay: TimeInterval) {
        let clampedDelay = max(1.0, delay)
        let now = ProcessInfo.processInfo.systemUptime
        let targetDeadline = now + clampedDelay
        if driveCacheFlushWork != nil && targetDeadline >= driveCacheFlushDeadline {
            return
        }
        driveCacheFlushWork?.cancel()
        driveCacheFlushDeadline = targetDeadline
        let gen = activeGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.activeGeneration == gen else { return }
            self.driveCacheFlushWork = nil
            self.driveCacheFlushDeadline = 0
            guard !self.isBackgroundPaused.get() else { return }
            // 先取断点再排队读快照。若还有未处理的变化，不能把断点写到快照之前。
            self.watchQueue.async {
                let events = self.latestExternalEventIDs()
                self.queue.async {
                    guard self.isCurrentScan(gen), !self.isBackgroundPaused.get() else { return }
                    self.flushDriveCache(eventIDs: events)
                }
            }
        }
        driveCacheFlushWork = work
        queue.asyncAfter(deadline: .now() + clampedDelay, execute: work)
    }

    private func flushDriveCache(eventIDs: [String: FSEventStreamEventId]) {
        guard pendingDriveChanges.isEmpty else {
            scheduleDriveCacheFlush(delay: DriveCacheSaveGate.quietDebounce)
            return
        }
        let (readyRoots, retry) = driveCacheGate.evaluateFlush(now: ProcessInfo.processInfo.systemUptime) { root in
            (eventIDs[root] != nil || self.fullScanStarts[root] != nil) && self.canSaveDrive(root)
        }
        if let retry { scheduleDriveCacheFlush(delay: retry) }
        for root in readyRoots {
            guard let identity = driveIdentities[root], let eventID = eventIDs[root] ?? fullScanStarts[root] else { continue }
            dirtyDriveRoots.remove(root)
            enqueueDriveCacheSave(root: root, identity: identity, eventID: eventID)
        }
        syncHealthMetrics()
    }

    /// 丢失事件时必须完整核对受影响的子树。用外接盘队列读盘，索引队列只分批合并。
    /// 同一监视根下的改动在此期间按目录合并，扫完再核对，避免旧批次覆盖刚到的变动。
    private func rescanDriveSubtree(_ root: String) {
        guard let anchor = scannedRoots.filter({ $0.hasPrefix("/Volumes/") && SearchVolume.contains(root, under: $0) })
                .min(by: { $0.count < $1.count }),
              let token = driveRootTokens.withLock({ $0.byRoot[anchor] }) else { return }
        let gen = activeGeneration
        let roots = [root] + scannedRoots.filter { $0 != root && SearchVolume.contains($0, under: root) }
        pendingRoots.append(anchor)
        DispatchQueue.main.async {
            guard self.generation == gen else { return }
            self.activeDriveScans += 1
            self.isScanningDrives = true
        }
        driveQueue.async {
            let begin = ContinuousClock.now
            defer {
                DispatchQueue.main.async {
                    guard self.generation == gen else { return }
                    self.activeDriveScans = max(0, self.activeDriveScans - 1)
                    self.isScanningDrives = self.activeDriveScans > 0
                }
            }
            let cancelled = {
                !self.isCurrentScan(gen) || self.driveRootTokens.withLock { $0.byRoot[anchor] != token }
            }
            guard !cancelled() else { return }
            let startEventID = FSEventsGetCurrentEventId()
            var remaining = Set<String>()
            for (i, pair) in self.searchable.get().folders.enumerated() {
                if i.isMultiple(of: 512), cancelled() { return }
                if SearchVolume.contains(pair.key, under: root) { remaining.insert(pair.key) }
            }
            Self.scanTreesInParallel(roots, threads: 1, previous: { path in
                self.searchable.withLock { $0.folders[path] }
            }, isCancelled: cancelled) { batch in
                self.queue.sync {
                    guard !cancelled() else { return }
                    self.mergeDriveBatch(batch, allowedRoots: [root], remaining: &remaining)
                }
            }
            guard !cancelled() else { return }
            self.watchQueue.sync { self.flushWatchedChanges(gen) }
            self.queue.sync {
                guard !cancelled() else { return }
                self.applyPendingDriveChanges()
                if self.isMountedLocation(root) {
                    self.finishDriveScan([root], remaining: remaining)
                    // 只推进完整走过的收录根。子树重扫不能改变它的祖先卷的断点。
                    if startEventID > 0 {
                        for path in roots where self.scannedRoots.contains(path) && self.folders[path] != nil {
                            self.fullScanStarts[path] = startEventID
                        }
                    }
                    self.markDriveDirty(for: root, recursive: true)
                    let elapsed = begin.duration(to: .now).components.seconds
                    if elapsed >= 1 { Log.app.notice("文件索引：外接盘递归核对完成，用时 \(elapsed, privacy: .public) 秒") }
                }
                self.finishedScanning([anchor])
            }
        }
    }

    /// 接上或断开内容索引。接上时把已经扫到的文件都交给它。哪个线程都可以调用。
    func setContentIndex(_ index: ContentIndex?) {
        queue.async {
            guard self.contentIndex !== index else { return }
            self.contentIndex = index
            guard let index else { return }
            index.setSearchRoots(self.plannedRoots)
            index.setExcludedFolders(self.excludedFoldersLock.get())
            if !self.scannedRoots.isEmpty {
                self.sendContent(self.folders, scopes: self.scannedRoots.map { ContentIndex.Scope(folder: $0, recursive: true) })
            }
        }
    }

    /// 内容索引不读的文件夹：程序的依赖包，成千上万个 json、txt，都不是用户自己的文件
    private static let skippedForContent: Set<String> = [
        "node_modules", "site-packages", "dist-packages", "__pycache__", "bower_components", "Pods", "DerivedData",
        // 编译、打包、测试覆盖率生成的文件，和第三方依赖
        "dist", "build", "coverage", "vendor", "venv", "target", "Carthage",
        // 装在个人文件夹里的 Python 发行版、第三方源码
        "anaconda3", "miniconda3", "miniforge3", "third_party",
    ]

    /// 这些位置只按名字搜，不读内容
    private static let systemContentRoots = ["/Applications", "/System"]

    /// 把这些文件夹里要读内容的文件交给内容索引（在 queue 上）。
    private func sendContent<S: Sequence>(_ folders: S, scopes: [ContentIndex.Scope]) where S.Element == (key: String, value: FolderEntries) {
        guard let contentIndex else { return }
        contentIndex.sync(folders: folders)
        if !scopes.isEmpty { contentIndex.removeMissing(in: self.folders, scopes: scopes) }
    }

    static func indexesContents(in folder: String) -> Bool {
        guard !systemContentRoots.contains(where: { folder == $0 || folder.hasPrefix($0 + "/") }) else { return false }
        return !folder.split(separator: "/").contains { part in
            part.hasPrefix(".") || skippedForContent.contains(String(part)) || part.lowercased().contains("cache")
        }
    }

    private static func collectContentFiles(_ folder: String, _ entries: FolderEntries, into files: inout [String]) {
        forEachContentName(in: folder, entries: entries) { name, _ in
            files.append(folder == "/" ? "/" + name : folder + "/" + name)
        }
    }

    static func forEachContentName(in folder: String, entries: FolderEntries, _ body: (String, ContentExtractor.Kind) throws -> Void) rethrows {
        guard indexesContents(in: folder) else { return }
        for index in entries.indices where !entries.isDirectory(at: index) {
            let name = entries.name(at: index)
            if !name.hasPrefix("."), let kind = ContentExtractor.kind(ofFileNamed: name) { try body(name, kind) }
        }
    }

    private func publishSearchSnapshot() {
        let visible = localPreview?.folders ?? folders
        searchable.update { state in
            if state.generation == activeGeneration { state.folders = visible }
        }
    }

    /// 在 queue 上数一下总数，回到主线程更新界面。
    private func publishCount(then: @escaping (Int) -> Void = { _ in }) {
        var networkFolders = Set<String>()
        let networkCount = searchable.get().network.values.reduce(0) { total, snapshot in
            total + snapshot.folders.reduce(0) { $0 + (networkFolders.insert($1.key).inserted ? $1.value.count : 0) }
        }
        let count = (localPreview?.folders ?? folders).fileCount + networkCount
        publishSearchSnapshot()
        syncHealthMetrics()
        let gen = activeGeneration
        DispatchQueue.main.async {
            guard self.generation == gen else { return }
            self.fileCount = count
            then(count)
        }
    }

    private func syncHealthMetrics() {
        let folderTotal = folders.folderCount
        let storm = stormGuard.telemetry
        let lastStormEventAt = stormGuard.lastEventAt
        let pendingLocal = pendingLocalChanges.count
        let flushed = driveCacheGate.flushedSaves
        let deferred = driveCacheGate.deferredSaves
        let dirtyDrives = driveCacheGate.dirtyRootCount
        healthMetrics.update { state in
            state.health.folderCount = folderTotal
            state.health.stormLevel = storm.level
            state.health.stormEpisodes = storm.stormEpisodes
            state.health.collapsedBatches = storm.collapsedBatches
            state.health.peakPendingChanges = storm.peakPendingCount
            state.health.pendingLocalCount = pendingLocal
            state.health.driveCacheFlushedSaves = flushed
            state.health.driveCacheDeferredSaves = deferred
            state.health.pendingDriveDirtyCount = dirtyDrives
            state.lastStormEventAt = lastStormEventAt
        }
    }

    /// 脱敏运行状态快照（非阻塞，供设置页排错摘要使用）。
    @MainActor
    func healthSnapshot() -> RuntimeDiagnostics.FileIndexHealth {
        let cached = healthMetrics.get()
        var snapshot = cached.health
        if snapshot.stormLevel > 0, snapshot.pendingLocalCount == 0,
           let lastAt = cached.lastStormEventAt,
           ProcessInfo.processInfo.systemUptime - lastAt >= EventStormGuard.calmResetDuration {
            snapshot.stormLevel = 0
        }
        snapshot.fileCount = fileCount
        snapshot.externalDriveCount = currentDrives.count
        snapshot.networkLocationCount = indexedLocations.filter { $0.share != nil }.count
        snapshot.isIndexing = isIndexing
        snapshot.isScanningDrives = isScanningDrives
        snapshot.deniedFolderCount = deniedFolders.count
        return snapshot
    }

    /// 空访达窗口有时只有标题。保留所有同名目录；有歧义时不指定排序优先位置。
    private func foldersWithFinderTitle(_ title: String, in snapshot: SearchSnapshot,
                                        isCancelled: () -> Bool) -> [String] {
        let folders = snapshot.folders
        let previous = finderTitleMatches.flatMap { $0.title == title && $0.setID == folders.directorySetID ? $0 : nil }
        var paths = previous?.paths ?? Array(repeating: [], count: folders.partitions.count)
        let suffix = "/" + title
        // 文件内容变化不改变目录位置；目录被增删时也只核对相应分区。
        for i in folders.partitions.indices where previous?.revisions[i] != folders.pathRevisions[i] {
            var matches: [String] = []
            for (offset, path) in folders.partitions[i].paths.enumerated() {
                if offset.isMultiple(of: 256), isCancelled() { return [] }
                if path.hasSuffix(suffix) { matches.append(path) }
            }
            paths[i] = matches
        }
        finderTitleMatches = (title, folders.directorySetID, folders.pathRevisions, paths)
        return paths.flatMap { $0 }
    }

    /// 受关注的访达目录可能比快照更新，甚至初扫还没发布。只在配置范围内沿可进入的目录查找。
    private func canReadFinderFolder(_ path: String, in snapshot: SearchSnapshot, isCancelled: () -> Bool) -> Bool {
        guard let root = snapshot.localRoots.filter({ SearchVolume.contains(path, under: $0) }).max(by: { $0.count < $1.count })
        else { return false }
        var folder = path
        while folder != root && snapshot.folders[folder] == nil {
            guard !isCancelled(), FileSearchDirectory.mayReadNewFolder(folder) else { return false }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return true
    }

    /// 常用目录和呼出面板时的访达目录都只核对直接子项。只读取收录范围内的本地目录，
    /// 并将改动用于本次查询；主索引和全文更新继续由文件事件维护。
    private func withRecentListings(_ snapshot: SearchSnapshot, finderPaths: [String], within requested: String?,
                                    isCancelled: () -> Bool) -> IndexedFolders {
        var paths = Set(recentFolders.filter { snapshot.folders[$0] != nil })
        if !finderPaths.isEmpty {
            let mounts = mountedVolumes()
            let remote = mounts.filter { !$0.isLocal }
            for finder in finderPaths {
                if isCancelled() { return snapshot.folders }
                if let requested, requested != finder { continue }
                if remote.contains(where: { $0.contains(finder) }) { continue }
                guard canReadFinderFolder(finder, in: snapshot, isCancelled: isCancelled) else { continue }
                paths.insert(finder)
            }
            pendingRecentFolders.update { $0.formIntersection(paths) }
        }
        // 切换搜索上下文时释放旧列表。待核对标记独立于缓存，索引事件仍能刷新结果。
        for old in recentListings.keys where !paths.contains(old) {
            recentListings.removeValue(forKey: old)
        }
        var overlays: [(path: String, stamp: DirectoryStamp, listing: FolderEntries)] = []
        for path in paths.sorted() {
            if isCancelled() { break }
            if let requested, requested != path { continue }
            guard let stamp = DirectoryStamp(path: path) else {
                recentListings[path] = nil
                continue
            }
            let indexed = snapshot.folders[path] ?? FolderEntries()
            if finderPaths.count > 1 && !recentFolders.contains(path),
               indexed.directoryFingerprint != 0 && indexed.directoryFingerprint == stamp.hashValue {
                recentListings[path] = nil
                continue
            }
            let listing: FolderEntries
            if let cached = recentListings[path], cached.stamp == stamp, cached.indexed == indexed {
                listing = cached.listing
            } else {
                guard let entries = autoreleasepool(invoking: { FileSearchDirectory.read(path, isCancelled: isCancelled)?.entries }),
                      !isCancelled(), DirectoryStamp(path: path) == stamp else { continue }
                listing = entries == indexed ? indexed : entries
                // 变化再多也逐个核对；只留少量访达目录的完整列表供连续输入复用。
                if recentFolders.contains(path) || recentListings[path] != nil || recentListings.count < recentFolders.count + 4 {
                    recentListings[path] = (stamp, indexed, listing)
                }
            }
            // 在记录待核对目录的同时确认它仍然是刚读过的状态，避免错过并行发布的文件事件。
            if listing != indexed {
                let fresh = pendingRecentFolders.update { pending -> Bool? in
                    guard DirectoryStamp(path: path) == stamp else { return nil }
                    return pending.insert(path).inserted
                }
                guard let fresh else { continue }
                overlays.append((path, stamp, listing))
                // 查询可能先于文件事件发现新分支。只触发一次，后续由目录事件及初扫收尾核对。
                if fresh, isPanelActive.get() {
                    let gen = snapshot.generation
                    queue.async {
                        guard self.activeGeneration == gen,
                              self.scanningLocalRoots.contains(where: { SearchVolume.contains(path, under: $0) })
                        else { return }
                        self.apply([path: false])
                    }
                }
            }
        }
        guard !overlays.isEmpty else {
            recentOverlay = nil
            return snapshot.folders
        }
        let stamps = overlays.map { ($0.path, $0.stamp) }
        if let cached = recentOverlay,
           cached.baseVersion === snapshot.folders.version,
           cached.stamps.count == stamps.count,
           zip(cached.stamps, stamps).allSatisfy({ $0.0 == $1.0 && $0.1 == $1.1 }) {
            return cached.folders
        }
        var current = snapshot.folders
        for item in overlays { current[item.path] = item.listing }
        recentOverlay = (snapshot.folders.version, stamps, current)
        return current
    }

    /// 搜索，结果在主线程上回调。boosts：常打开的文件加的分（见 OpenHistory）
    func search(_ query: String, limit: Int = 60, boosts: [String: Double] = [:],
                isCancelled: @escaping () -> Bool = { false }, completion: @escaping ([FileSearchResult]) -> Void) {
        searchPage(FileMatcher.Query(query), limit: limit, boosts: boosts, isCancelled: isCancelled) {
            completion($0.results)
        }
    }

    func searchPage(_ query: FileMatcher.Query, limit: Int = 60, boosts: [String: Double] = [:],
                    preferredFolder: String? = nil, finderTitle: String? = nil, within: FileSearchFolder? = nil, options: FileSearchOptions = .init(),
                    isCancelled: @escaping () -> Bool = { false }, beginFallback: (() -> Bool)? = nil,
                    completion: @escaping (FileNameSearch.Page) -> Void) {
        guard limit > 0, !query.terms.isEmpty || !query.filters.isEmpty || query.directoryInput != nil || within != nil || options.hasFilters else {
            completion(.init(results: []))
            return
        }
        let snapshot = searchable.get()
        let requested = within?.path ?? query.directoryInput?.folder
        let route = requested.flatMap { path in
            snapshot.routes.filter { route in
                SearchVolume.contains(path, under: route.location.path) ||
                    route.mounted.map { SearchVolume.contains(path, under: $0) } == true
            }.max { $0.location.path.count < $1.location.path.count }
        }
        var effectiveFolder = within
        if let route {
            guard let mounted = route.mounted, snapshot.network[route.location.id] != nil else {
                let status: FileNameSearch.DirectoryStatus = route.mounted == nil || snapshot.failedShares.contains(route.location.id)
                    ? .offline : .indexing
                DispatchQueue.main.async { if !isCancelled() { completion(.init(results: [], directory: status)) } }
                return
            }
            if let within, mounted != route.location.path, SearchVolume.contains(within.path, under: route.location.path) {
                effectiveFolder = FileSearchFolder(path: mounted + within.path.dropFirst(route.location.path.count))
            }
        }
        let folder = effectiveFolder
        let isTemporaryNetworkSearch = route == nil && requested.map { path in
            mountedVolumes().contains { !$0.isLocal && $0.contains(path) }
        } == true
        let worker = isTemporaryNetworkSearch ? temporaryNetworkSearchQueue : searchQueue
        worker.async {
            guard !isCancelled() else { return }
            var finderPaths = preferredFolder.map { [$0] } ?? []
            var folders = snapshot.folders
            if route == nil && !isTemporaryNetworkSearch {
                if preferredFolder == nil, let finderTitle, requested == nil {
                    finderPaths = self.foldersWithFinderTitle(finderTitle, in: snapshot, isCancelled: isCancelled)
                }
                folders = self.withRecentListings(snapshot, finderPaths: finderPaths, within: requested, isCancelled: isCancelled)
            }
            let preferred = finderPaths.count == 1 ? finderPaths.first : nil
            let excluded = self.excludedFoldersLock.get()
            // 连续滚动时多取一个批次，下一页直接切片。首屏、路径和元数据排序不增加工作量。
            let lookAhead = limit > 61 && limit <= 1801 && limit % 60 == 1 && folder == nil
                && query.isPlainName && query.scopedDirectory == nil && snapshot.network.isEmpty
                && !options.needsMetadata && !query.needsMetadata
            let search = FileNameSearch(query: query, limit: lookAhead ? limit + 60 : limit, boosts: boosts, preferredFolder: preferred,
                                        within: folder, options: options, network: Array(snapshot.network.values),
                                        excludedFolders: excluded, visibleLimit: lookAhead ? limit : nil, beginFallback: beginFallback)
            guard let page = search.run(in: folders, cache: isTemporaryNetworkSearch ? nil : self.nameCache, isCancelled: isCancelled) else { return }
            let visible = lookAhead ? FileNameSearch.Page(results: Array(page.results.prefix(limit)), directory: page.directory) : page
            DispatchQueue.main.async { if !isCancelled() { completion(visible) } }
        }
    }

    /// 写的是完整路径而且存在：放在最前面。索引里已经搜到的（大小写可能和写的不一样）拿出来，用索引里的写法。
    static func existingFile(_ path: String, among matches: inout [FileSearchResult]) -> FileSearchResult? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return nil }
        var foundIndex = matches.firstIndex { $0.path == path }
        if foundIndex == nil, !matches.isEmpty,
           (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) == false {
            let key = FolderEntries.matchForm(path, isASCII: false)
            foundIndex = matches.firstIndex { FolderEntries.matchForm($0.path, isASCII: false) == key }
        }
        if let i = foundIndex {
            let found = matches.remove(at: i)
            return FileSearchResult(path: found.path, name: found.name, isDirectory: found.isDirectory, score: 1000, canSearchInside: found.canSearchInside)
        }
        return FileSearchResult(path: path, name: (path as NSString).lastPathComponent,
                                isDirectory: isDirectory.boolValue, score: 1000)
    }

    // MARK: - 扫描（不碰索引数据，哪个队列都可以）

    /// 几个线程一起扫这些位置（外接硬盘）。每个线程攒够一批（或达到时间上限）就交给 onBatch，可能在不同线程上调用。
    static func scanTreesInParallel(_ roots: [String], threads: Int,
                                    previous: (String) -> FolderEntries? = { _ in nil }, isCancelled: () -> Bool,
                                    onBatch: @escaping ([String: FolderEntries]) -> Void) {
        let condition = NSCondition()
        let explicitRoots = Set(roots)
        var pending = roots
        var busy = 0
        DispatchQueue.concurrentPerform(iterations: threads) { _ in
            var local: [String: FolderEntries] = [:]
            var entryCount = 0
            var lastFlush = Date()
            while !isCancelled() {
                if !local.isEmpty && (local.count >= 256 || entryCount >= 8192 || Date().timeIntervalSince(lastFlush) > 0.5) {
                    onBatch(local)
                    local = [:]
                    entryCount = 0
                    lastFlush = Date()
                }
                condition.lock()
                while pending.isEmpty && busy > 0 && !isCancelled() {
                    condition.wait(until: Date().addingTimeInterval(0.05))
                }
                guard !isCancelled(), let folder = pending.popLast() else {
                    condition.broadcast()
                    condition.unlock()
                    break
                }
                busy += 1
                condition.unlock()
                let listed = autoreleasepool {
                    FileSearchDirectory.readDrive(folder, reusing: previous(folder), recordStamp: true, isCancelled: isCancelled)
                }
                if let listed {
                    local[folder] = listed.entries
                    entryCount += listed.entries.count
                }
                condition.lock()
                if let listed {
                    // 单独收录的子根已在初始队列中，包括不从父根自动进入的目录。
                    if explicitRoots.count == 1 { pending.append(contentsOf: listed.subfolders) }
                    else { pending.append(contentsOf: listed.subfolders.lazy.filter { !explicitRoots.contains($0) }) }
                }
                busy -= 1
                if !pending.isEmpty || busy == 0 { condition.broadcast() }
                condition.unlock()
            }
            if !isCancelled(), !local.isEmpty { onBatch(local) }
        }
    }

    static func scanTree(_ root: String, into result: inout [String: FolderEntries], denied: inout [String], isCancelled: () -> Bool) {
        var stack = [root]
        while !isCancelled(), let folder = stack.popLast() {
            guard let listing = readLocalFolder(folder, denied: &denied, isCancelled: isCancelled) else { continue }
            result[folder] = listing.entries
            stack.append(contentsOf: listing.subfolders)
        }
    }

    private static func readLocalFolder(_ folder: String, denied: inout [String], isCancelled: () -> Bool) -> FileSearchDirectory? {
        // 每个目录读完就释放 FileManager 的临时对象。
        let listing = autoreleasepool { FileSearchDirectory.read(folder, recordStamp: true, isCancelled: isCancelled) }
        if listing == nil, !isCancelled(), (folder as NSString).deletingLastPathComponent == home {
            denied.append(FileManager.default.displayName(atPath: folder))
        }
        return listing
    }

    /// 冷启动的下一层在 8 核及以上正常温控设备最多 4 路并行读盘（4–7 核为 2 路），仍按输入顺序归并发布。
    /// 限制每组目录数，避免囤积整层的结果或让小目录一直等到整层扫完。
    private static func readLocalGroup(_ folders: ArraySlice<String>, isCancelled: () -> Bool)
        -> [(listing: FileSearchDirectory?, denied: String?)] {
        let cursor = Locked(folders.startIndex)
        let rows = Locked(Array<(FileSearchDirectory?, String?)>(repeating: (nil, nil), count: folders.count))
        let width = ProcessInfo.processInfo.activeProcessorCount >= 8 ? 4 : 2
        DispatchQueue.concurrentPerform(iterations: min(width, folders.count)) { _ in
            while !isCancelled() {
                let index = cursor.update { value in
                    defer { value += 1 }
                    return value
                }
                guard index < folders.endIndex else { return }
                var denied: [String] = []
                let listing = readLocalFolder(folders[index], denied: &denied, isCancelled: isCancelled)
                rows.update { $0[index - folders.startIndex] = (listing, denied.first) }
            }
        }
        return rows.get()
    }

    /// 逐层扫描常用目录，再扫描隐藏目录和依赖。首层可立即搜索，后续限频发布。
    static func scanLocalRoots(_ roots: [String], denied: inout [String], isCancelled: () -> Bool,
                               canReadInParallel: () -> Bool, onBatch: ([String: FolderEntries]) -> Void) {
        let explicitRoots = Set(roots)
        var level = uniquePaths(roots)
        var deferred: [String] = []
        var batch: [String: FolderEntries] = [:]
        var firstLevel = true
        var lastPublish = ContinuousClock.now
        func publish() {
            guard !batch.isEmpty, !isCancelled() else { return }
            onBatch(batch)
            batch.removeAll(keepingCapacity: true)
            lastPublish = .now
        }

        while !level.isEmpty {
            var next: [String] = []
            func accept(_ folder: String, _ listed: FileSearchDirectory) {
                batch[folder] = listed.entries
                for child in listed.subfolders where !explicitRoots.contains(child) {
                    let name = (child as NSString).lastPathComponent
                    if name.hasPrefix(".") || skippedForContent.contains(name) { deferred.append(child) }
                    else { next.append(child) }
                }
            }
            if !firstLevel && level.count >= 8 && canReadInParallel() {
                for start in stride(from: 0, to: level.count, by: 16) {
                    guard !isCancelled() else { return }
                    let chunk = level[start..<min(start + 16, level.count)]
                    let rows = readLocalGroup(chunk, isCancelled: isCancelled)
                    guard !isCancelled() else { return }
                    for (folder, row) in zip(chunk, rows) {
                        if let name = row.denied { denied.append(name) }
                        if let listing = row.listing { accept(folder, listing) }
                    }
                    // 整组都读完了，达到发布间隔时一起可搜，不把后几项拖到下一组。
                    if lastPublish.duration(to: .now) >= .milliseconds(150) { publish() }
                }
            } else {
                for folder in level {
                    guard !isCancelled() else { return }
                    if let listed = readLocalFolder(folder, denied: &denied, isCancelled: isCancelled) { accept(folder, listed) }
                    if lastPublish.duration(to: .now) >= .milliseconds(150) { publish() }
                }
            }
            if firstLevel { publish(); firstLevel = false }
            if next.isEmpty { swap(&next, &deferred) }
            level = next
        }
        publish()
    }

    // MARK: - 跟踪变化

    private func flushWatchedChanges(_ gen: Int) {
        guard isCurrentScan(gen) else { return }
        for stream in localStreams { FSEventStreamFlushSync(stream) }
        for stream in externalStreamsByRoot.values { FSEventStreamFlushSync(stream) }
    }

    /// 读取当前各外接卷 FSEvents 流已经处理到的最新 eventID（仅在 watchQueue 上调用）。
    private func latestExternalEventIDs() -> [String: FSEventStreamEventId] {
        // 流在调用回调前更新 latest；与回调串行，确保对应事件已排入索引队列。
        deliveryQueue.sync {
            var result: [String: FSEventStreamEventId] = [:]
            for (root, stream) in externalStreamsByRoot {
                let latest = FSEventStreamGetLatestEventId(stream)
                if latest > 0 && latest != FSEventStreamEventId(kFSEventStreamEventIdSinceNow) {
                    result[root] = latest
                }
            }
            return result
        }
    }

    private func stopStream(_ stream: FSEventStreamRef) {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    private func stopStreams(_ list: inout [FSEventStreamRef]) {
        for stream in list { stopStream(stream) }
        list.removeAll()
    }

    private func stopExternalStreams() {
        for stream in externalStreamsByRoot.values { stopStream(stream) }
        externalStreamsByRoot.removeAll()
    }

    private func stopWatching() {
        stopStreams(&localStreams)
        stopExternalStreams()
    }

    private func restartExternalStream(for root: String, sinceWhen: FSEventStreamEventId) {
        if let existing = externalStreamsByRoot.removeValue(forKey: root) {
            stopStream(existing)
        }
        // APFS 的大量原子保存或改名会挤满逐文件事件队列，丢失一次就需要核对整卷。
        // 按目录合并时只重读受影响目录。NTFS 等列目录昂贵的卷仍优先接收单文件变化。
        let fileEvents = !SearchVolume.coalescesDirectoryEvents(at: root, mounts: mountedVolumes())
        if let stream = startWatching([root], fileEvents: fileEvents, latency: fileEvents ? 0.2 : 0.1, sinceWhen: sinceWhen)
            ?? startWatching([root], fileEvents: !fileEvents, latency: 0.2, sinceWhen: sinceWhen) {
            externalStreamsByRoot[root] = stream
        } else {
            Log.app.error("文件索引：无法跟踪外接盘变化：\(root, privacy: .public)")
        }
    }

    private func restartExternalWatching(_ external: [String]) {
        // 新增或移除一块盘时保留其他卷的断点和待交付事件。
        for root in Array(externalStreamsByRoot.keys) where !external.contains(root) {
            if let stream = externalStreamsByRoot.removeValue(forKey: root) { stopStream(stream) }
        }
        for root in external where externalStreamsByRoot[root] == nil {
            restartExternalStream(for: root, sinceWhen: FSEventStreamEventId(kFSEventStreamEventIdSinceNow))
        }
    }

    private func restartWatching(_ roots: [String]) {
        stopWatching()
        let external = roots.filter { $0.hasPrefix("/Volumes/") }
        // 主盘仍按目录合并通知。缩短这条流的等待，让已经打开的面板更快刷新。
        let directories = roots.filter { !$0.hasPrefix("/Volumes/") }
        restartExternalWatching(external)
        if !directories.isEmpty {
            if let stream = startWatching(directories, fileEvents: false, latency: 0.02) {
                localStreams.append(stream)
            } else {
                Log.app.error("文件索引：无法跟踪文件变化")
            }
        }
    }

    private func startWatching(_ roots: [String], fileEvents: Bool, latency: TimeInterval,
                               sinceWhen: FSEventStreamEventId = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)) -> FSEventStreamRef? {
        let owner = WatchContext(self, roots: roots)
        defer { withExtendedLifetime(owner) {} }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(owner).toOpaque(),
            retain: { info in
                if let info { _ = Unmanaged<WatchContext>.fromOpaque(info).retain() }
                return info
            },
            release: { info in
                if let info { Unmanaged<WatchContext>.fromOpaque(info).release() }
            },
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let context = Unmanaged<WatchContext>.fromOpaque(info).takeUnretainedValue()
            let list = paths.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
            var changes = FileIndexChanges()
            for i in 0..<count { changes.recordEvent(list[i], flags: flags[i], roots: context.roots) }
            context.submit(changes)
        }
        // 空闲后第一批变化立即交付，持续写入仍由系统按窗口合并。
        var flags = UInt32(kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer)
        if fileEvents { flags |= UInt32(kFSEventStreamCreateFlagFileEvents) }
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, owner.watchPaths.roots as CFArray,
            sinceWhen, latency, FSEventStreamCreateFlags(flags)
        ) else { return nil }
        if !fileEvents && roots.contains(Self.home) {
            let excluded = [Self.home + "/Library", Self.home + "/.Trash", Self.home + "/.cache"]
                .filter { excl in !roots.contains { SearchVolume.contains($0, under: excl) } }
            if !excluded.isEmpty {
                FSEventStreamSetExclusionPaths(stream, excluded as CFArray)
            }
        }
        FSEventStreamSetDispatchQueue(stream, deliveryQueue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        return stream
    }

    private func enqueueLocalChanges(_ directories: [String: Bool]) {
        guard !directories.isEmpty else { return }
        nameCache.attributes.invalidate()
        var recursiveCount = 0
        for (folder, recursive) in directories {
            if recursive { recursiveCount += 1 }
            pendingLocalChanges[folder] = (pendingLocalChanges[folder] ?? false) || recursive
        }
        if pendingLocalChanges.count > EventStormGuard.defaultCollapseThreshold {
            let (collapsed, didCollapse) = EventStormGuard.collapsePending(pendingLocalChanges)
            if didCollapse {
                pendingLocalChanges = collapsed
                stormGuard.noteCollapsedBatch()
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        let previousLevel = stormGuard.level
        let wasQuiet = stormGuard.lastEventAt.map { now - $0 >= 1 } ?? true
        let stormDelay = stormGuard.record(
            directoryCount: directories.count,
            recursiveCount: recursiveCount,
            pendingTotal: pendingLocalChanges.count,
            now: now
        )
        if stormGuard.level > previousLevel {
            Log.app.notice("文件索引：检测到目录事件风暴，后台合并防抖升至 \(stormDelay, format: .fixed(precision: 0), privacy: .public) 秒（档位 \(self.stormGuard.level, privacy: .public)）")
        }
        syncHealthMetrics()
        if isBackgroundPaused.get() {
            pendingLocalFlushWork?.cancel()
            pendingLocalFlushWork = nil
            scheduledLocalDebounce = 0
            return
        }
        let visible = isPanelActive.get()
        let small = pendingLocalChanges.count <= 8 && !pendingLocalChanges.values.contains(true)
        // 连续新增少量文件也要及时可查。已收录且合计不超过 512 项的常见目录（如桌面、下载）
        // 使用短合并窗口（120ms），避免大目录持续刷日志时频繁枚举，同时保证连续保存新文件实时可查。
        let inexpensive = !visible && small && stormGuard.level == 0
            && pendingLocalChanges.keys.reduce(0) { $0 + (folders[$1]?.count ?? 513) } <= 512
        let debounce = localPacing.delay(
            visible: visible, quiet: wasQuiet, small: small, stormLevel: stormGuard.level,
            stormDelay: inexpensive ? 0.12 : stormDelay, scheduled: pendingLocalFlushWork != nil
        )
        if pendingLocalFlushWork != nil {
            // 首批通知决定期限，连续保存不能反复续期。仅在显示面板或风暴升级时重新调度。
            let expedite = visible && scheduledLocalDebounce > debounce
            let backOff = !visible && stormGuard.level > previousLevel && debounce > scheduledLocalDebounce
            guard expedite || backOff else { return }
        }
        pendingLocalFlushWork?.cancel()
        scheduledLocalDebounce = debounce
        let gen = activeGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.activeGeneration == gen else { return }
            self.pendingLocalFlushWork = nil
            self.scheduledLocalDebounce = 0
            guard !self.isBackgroundPaused.get() else { return }
            self.applyPendingLocalChanges()
        }
        pendingLocalFlushWork = work
        queue.asyncAfter(deadline: .now() + debounce, execute: work)
    }

    private func applyPendingLocalChanges() {
        pendingLocalFlushWork?.cancel()
        pendingLocalFlushWork = nil
        scheduledLocalDebounce = 0
        let changes = pendingLocalChanges
        pendingLocalChanges = [:]
        stormGuard.noteFlush(now: ProcessInfo.processInfo.systemUptime)
        syncHealthMetrics()
        if !changes.isEmpty { apply(changes) }
    }

    /// 本程序自己动了这个文件夹里的文件（右键“移到废纸篓”）：马上重新列出来，不等 FSEvents。
    func refresh(folder: String, recursive: Bool = false) {
        nameCache.attributes.invalidate()
        queue.async { self.apply([folder: recursive]) }
    }

    /// 使用从第一条通知算起的固定窗口；连续写入也不会一直推迟搜索结果更新。
    /// 休眠/息屏/锁屏时暂存，唤醒后统一合并。
    private func enqueueDriveChanges(_ batch: FileIndexChanges) {
        nameCache.attributes.invalidate()
        let schedule = pendingDriveChanges.isEmpty
        pendingDriveChanges.merge(batch)
        if isBackgroundPaused.get() { return }
        guard schedule, !pendingDriveChanges.isEmpty else { return }
        let gen = activeGeneration
        let delay = isPanelActive.get() ? 16 : 60
        queue.asyncAfter(deadline: .now() + .milliseconds(delay)) {
            guard self.activeGeneration == gen, !self.isBackgroundPaused.get() else { return }
            self.applyPendingDriveChanges()
        }
    }

    private func applyPendingDriveChanges() {
        let changes = pendingDriveChanges
        pendingDriveChanges = FileIndexChanges()
        if !changes.isEmpty { applyDriveChanges(changes) }
    }

    private func applyDriveChanges(_ batch: FileIndexChanges) {
        let gen = activeGeneration
        var modifiedContent: [String] = []
        var changes = batch.directories
        var probes: [String: Int] = [:]
        for (path, change) in batch.files {
            guard isCurrentScan(gen) else { return }
            let folder = (path as NSString).deletingLastPathComponent
            guard changes[folder] == nil else { continue }
            if pendingRoots.contains(where: { SearchVolume.contains(folder, under: $0) }) {
                // 初扫结果可能尚未发布。扫完后按该目录的最终状态核对。
                if deferredChanges[folder] == nil { deferredChanges[folder] = false }
                continue
            }
            guard let entries = folders[folder] else {
                if isIndexed(folder) { changes[folder] = false }
                continue
            }
            let name = (path as NSString).lastPathComponent
            if change == .checkName {
                // 原子保存也会产生改名事件。少量路径直接核实；批量变动只列一次父目录。
                probes[folder, default: 0] += 1
                if probes[folder, default: 0] > 8 || !FileSearchDirectory.matchesDriveFile(at: path, name: name, in: entries) {
                    changes[folder] = false
                    continue
                }
            }
            if contentIndex != nil, !name.hasPrefix("."), ContentExtractor.kind(ofFileNamed: name) != nil,
               Self.indexesContents(in: folder), FileSearchDirectory.includesDriveFile(name, in: folder) {
                modifiedContent.append(path)
            }
        }

        // 单文件通知不描述目录的完整内容。随后目录核对的 present 只能包含实际列到的文件。
        if !modifiedContent.isEmpty { contentIndex?.sync(files: modifiedContent, scopes: []) }
        if !changes.isEmpty { apply(changes) }
    }

    private func previewLocalChanges(_ changes: [String: Bool]) {
        guard !changes.isEmpty, !scanningLocalRoots.isEmpty, isPanelActive.get(), !isBackgroundPaused.get() else { return }
        let preview = localPreview ?? LocalScanPreview(roots: scanningLocalRoots, folders: folders)
        for (path, recursive) in changes { preview.enqueue(path, recursive: recursive) }
        localPreview = preview
        advancePreview(preview, generation: activeGeneration)
    }

    /// 每次只发出一个目录读取，巨大目录或慢盘不会占住索引写队列，也不和输入共用查询队列。
    private func advancePreview(_ preview: LocalScanPreview, generation gen: Int) {
        guard !preview.reading, isPanelActive.get(), !isBackgroundPaused.get(), let request = preview.next() else { return }
        preview.reading = true
        previewQueue.async {
            var interrupted = false
            let listing = autoreleasepool {
                request.read {
                    interrupted = interrupted || !self.isCurrentScan(gen) || !self.isPanelActive.get() || self.isBackgroundPaused.get()
                    return interrupted
                }
            }
            let wasInterrupted = interrupted
            self.queue.async {
                guard self.localPreview === preview, self.isCurrentScan(gen) else { return }
                preview.reading = false
                if wasInterrupted {
                    preview.enqueue(request.path, recursive: request.recursive)
                } else if preview.accept(request, listing: listing), !preview.publicationPending {
                    preview.publicationPending = true
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(80)) {
                        guard self.localPreview === preview, self.isCurrentScan(gen) else { return }
                        preview.publicationPending = false
                        self.publishCount()
                    }
                }
                self.advancePreview(preview, generation: gen)
            }
        }
    }

    private func apply(_ changes: [String: Bool]) {
        previewLocalChanges(changes)
        let gen = activeGeneration
        let cancelled = { !self.isCurrentScan(gen) }
        var touched = false
        var contentFiles: [String] = []
        var contentScopes: [ContentIndex.Scope] = []
        var mounts: [SearchVolume]?
        // 优先处理非递归的小目录，避免同一批次里的大目录/递归重扫延误新文件可查。
        let orderedChanges: [(String, Bool)] = changes.count > 1
            ? changes.sorted { lhs, rhs in
                if lhs.value != rhs.value { return !lhs.value }
                return (folders[lhs.key]?.count ?? 0) < (folders[rhs.key]?.count ?? 0)
            }
            : Array(changes)
        for (folder, recursive) in orderedChanges {
            guard !cancelled() else { return }
            if pendingRoots.contains(where: { folder == $0 || folder.hasPrefix($0 + "/") }) {
                deferredChanges[folder] = (deferredChanges[folder] ?? false) || recursive
                continue
            }
            guard isIndexed(folder) else { continue }
            // 在目录事件上核销查询提前显示的变化。创建和删除可能被合并，最终快照数量不变。
            let hadPendingRecent = pendingRecentFolders.update { $0.remove(folder) } != nil
            if hadPendingRecent { touched = true }
            if recursive, folder.hasPrefix("/Volumes/") {
                // 外接盘卸载时仅清内存目录，不触发内容索引删库，重新接回时保留正文索引。
                if !isMountedLocation(folder) {
                    if folders[folder] != nil { touched = true }
                    removeSubtree(folder)
                } else {
                    rescanDriveSubtree(folder)
                }
                continue
            }
            let coalesced: Bool
            if folder.hasPrefix("/Volumes/") {
                if mounts == nil { mounts = mountedVolumes() }
                coalesced = SearchVolume.coalescesDirectoryEvents(at: folder, mounts: mounts ?? [])
            } else { coalesced = false }
            // 目录元数据（mtime/ctime）未变化说明仅有已有文件原地改写，无增删改名：
            // 仅在具备亚秒级时间戳精度时复用现有目录清单跳过整目录枚举，同时交给内容索引复核原地改写的文件。
            if !recursive, !hadPendingRecent,
               let existing = folders[folder], existing.directoryFingerprint != 0,
               let stamp = DirectoryStamp(path: folder), stamp.hasSubsecondPrecision,
               stamp.hashValue == existing.directoryFingerprint {
                if contentIndex != nil, Self.indexesContents(in: folder) {
                    if coalesced, existing.count >= 128 {
                        contentIndex?.syncChangedDirectory(folder, entries: existing)
                    } else {
                        Self.collectContentFiles(folder, existing, into: &contentFiles)
                        contentScopes.append(ContentIndex.Scope(folder: folder, recursive: false))
                    }
                }
                continue
            }
            // 主盘沿用整树替换
            let nestedRoots = recursive ? scannedRoots.filter { $0 != folder && SearchVolume.contains($0, under: folder) } : []
            if recursive {
                touched = true
                removeSubtree(folder)
                for nested in nestedRoots { removeSubtree(nested) }
            }
            let listing = autoreleasepool {
                if coalesced {
                    return FileSearchDirectory.readDrive(folder, reusing: folders[folder], recordStamp: true, isCancelled: cancelled)
                }
                return FileSearchDirectory.read(folder, recordStamp: true, isCancelled: cancelled)
            }
            guard let listed = listing else {
                if cancelled() { return }
                if folders[folder] != nil {
                    touched = true
                    markDriveDirty(for: folder)
                }
                removeSubtree(folder)   // 文件夹被删了，或外接卷已弹出
                if !folder.hasPrefix("/Volumes/") || isMountedLocation(folder) {
                    contentScopes.append(ContentIndex.Scope(folder: folder, recursive: true))
                }
                continue
            }
            // 消失的子文件夹（被删除、改名或移走）：和原来列着的子文件夹比
            let current = Set(listed.subfolders)
            var gone: [String] = []
            if let old = folders[folder] {
                for index in old.indices where old.isTraversable(at: index) {
                    let name = old.name(at: index)
                    let child = folder == "/" ? "/" + name : folder + "/" + name
                    if !current.contains(child) && folders[child] != nil {
                        removeSubtree(child)
                        gone.append(child)
                    }
                }
            }
            // 只改正文时仍同步内容；通常不必刷新文件名。
            if folders[folder] != listed.entries {
                touched = true
                folders[folder] = listed.entries
                markDriveDirty(for: folder)
            }
            if coalesced, !recursive, listed.entries.count >= 128, Self.indexesContents(in: folder) {
                contentIndex?.syncChangedDirectory(folder, entries: listed.entries)
            } else {
                if contentIndex != nil { Self.collectContentFiles(folder, listed.entries, into: &contentFiles) }
                contentScopes.append(ContentIndex.Scope(folder: folder, recursive: recursive))
            }
            var denied: [String] = []
            for sub in listed.subfolders + nestedRoots where folders[sub] == nil {
                var scanned: [String: FolderEntries] = [:]
                Self.scanTree(sub, into: &scanned, denied: &denied, isCancelled: cancelled)
                guard !cancelled() else { return }
                if !scanned.isEmpty {
                    touched = true
                    markDriveDirty(for: folder)
                }
                folders.merge(scanned)
                if contentIndex != nil {
                    for (path, entries) in scanned { Self.collectContentFiles(path, entries, into: &contentFiles) }
                }
                if !recursive { contentScopes.append(ContentIndex.Scope(folder: sub, recursive: true)) }
            }
            if !recursive { contentScopes += gone.map { ContentIndex.Scope(folder: $0, recursive: true) } }
        }
        if touched { publishCount() }
        // 只收名称的位置经常有日志和缓存写入，不能因此让全文索引逐条检查已有文档。
        let scopes = contentScopes.filter { Self.indexesContents(in: $0.folder) }
        if !scopes.isEmpty { contentIndex?.sync(files: contentFiles, scopes: scopes) }
    }

    /// 这个文件夹在索引范围里吗：是扫描根目录，或者上一级扫描时明确允许进入。
    /// 上一级也是新的时不用管：处理上一级时会把它整个扫一遍。
    private func isIndexed(_ folder: String) -> Bool {
        if scannedRoots.contains(folder) { return true }
        guard scannedRoots.contains(where: { folder.hasPrefix($0 + "/") }) else { return false }
        let parent = (folder as NSString).deletingLastPathComponent
        return folders[parent]?.containsFolder(named: (folder as NSString).lastPathComponent) == true
    }

    /// 这些位置扫完、并进索引了：处理扫描期间记下来的变化。
    private func finishedScanning(_ roots: [String]) {
        pendingRoots.removeAll { roots.contains($0) }
        let changes = deferredChanges.filter { change in roots.contains { change.key == $0 || change.key.hasPrefix($0 + "/") } }
        guard !changes.isEmpty else { return }
        changes.keys.forEach { deferredChanges[$0] = nil }
        apply(changes)
    }

    /// 去掉这个文件夹和它下面所有的文件夹（按列着的子文件夹往下找，不用把所有文件夹比一遍）。
    private func removeSubtree(_ folder: String) {
        guard let entries = folders[folder] else { return }
        folders[folder] = nil
        for index in entries.indices where entries.isTraversable(at: index) {
            let name = entries.name(at: index)
            removeSubtree(folder == "/" ? "/" + name : folder + "/" + name)
        }
    }
}
