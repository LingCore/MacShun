// SPDX-License-Identifier: MIT

import Foundation

/// 汉字转拼音，用于剪贴板历史的拼音搜索（C2）。
///
/// 用系统自带的 CFStringTransform 逐字转换。系统按字取最常见的读音，多音字常常转错，
/// 所以另外维护两张纠正表：单字的默认读音，和词语里的读音。
enum Pinyin {
    /// 系统默认读音不是最常用读音的字。
    static let charOverrides: [Character: String] = [
        "地": "di",     // 系统给 de，但“地方、地址、地图”更常见
        "长": "chang",  // 系统给 zhang，但“长度、很长、长期”更常见
    ]

    /// 词语里的读音。键是词语，值是逐字的拼音。
    static let phraseOverrides: [String: [String]] = [
        // 行 hang
        "银行": ["yin", "hang"], "行业": ["hang", "ye"], "行长": ["hang", "zhang"],
        "行情": ["hang", "qing"], "排行": ["pai", "hang"], "行列": ["hang", "lie"],
        "内行": ["nei", "hang"], "外行": ["wai", "hang"], "行家": ["hang", "jia"],
        "央行": ["yang", "hang"], "招行": ["zhao", "hang"], "建行": ["jian", "hang"],
        "工行": ["gong", "hang"], "农行": ["nong", "hang"], "商行": ["shang", "hang"],
        // 长 zhang
        "校长": ["xiao", "zhang"], "省长": ["sheng", "zhang"], "市长": ["shi", "zhang"],
        "县长": ["xian", "zhang"], "部长": ["bu", "zhang"], "院长": ["yuan", "zhang"],
        "组长": ["zu", "zhang"], "班长": ["ban", "zhang"], "家长": ["jia", "zhang"],
        "处长": ["chu", "zhang"], "局长": ["ju", "zhang"], "科长": ["ke", "zhang"],
        "队长": ["dui", "zhang"], "社长": ["she", "zhang"], "董事长": ["dong", "shi", "zhang"],
        "长大": ["zhang", "da"], "成长": ["cheng", "zhang"], "增长": ["zeng", "zhang"],
        "生长": ["sheng", "zhang"], "长辈": ["zhang", "bei"],
        // 重 chong
        "重新": ["chong", "xin"], "重复": ["chong", "fu"], "重庆": ["chong", "qing"],
        "重启": ["chong", "qi"], "重置": ["chong", "zhi"], "重做": ["chong", "zuo"],
        "重来": ["chong", "lai"], "重叠": ["chong", "die"], "重建": ["chong", "jian"],
        "重名": ["chong", "ming"], "重试": ["chong", "shi"], "重装": ["chong", "zhuang"],
        "重写": ["chong", "xie"], "重命名": ["chong", "ming", "ming"], "重播": ["chong", "bo"],
        "重组": ["chong", "zu"], "重逢": ["chong", "feng"], "重阳": ["chong", "yang"],
        "重连": ["chong", "lian"], "重发": ["chong", "fa"], "重定向": ["chong", "ding", "xiang"],
        // 乐 yue
        "音乐": ["yin", "yue"], "乐器": ["yue", "qi"], "乐队": ["yue", "dui"],
        "乐团": ["yue", "tuan"], "乐曲": ["yue", "qu"], "乐谱": ["yue", "pu"],
        "声乐": ["sheng", "yue"], "器乐": ["qi", "yue"], "乐清": ["yue", "qing"],
        // 都 du
        "首都": ["shou", "du"], "成都": ["cheng", "du"], "都市": ["du", "shi"],
        "京都": ["jing", "du"], "古都": ["gu", "du"], "都城": ["du", "cheng"],
        // 其他常见多音字
        "会计": ["kuai", "ji"],
        "了解": ["liao", "jie"], "了不起": ["liao", "bu", "qi"],
        "着急": ["zhao", "ji"], "睡着": ["shui", "zhao"], "着火": ["zhao", "huo"],
        "着凉": ["zhao", "liang"], "着迷": ["zhao", "mi"],
        "着装": ["zhuo", "zhuang"], "着手": ["zhuo", "shou"], "着陆": ["zhuo", "lu"],
        "着重": ["zhuo", "zhong"],
        "目的": ["mu", "di"], "的确": ["di", "que"], "的士": ["di", "shi"],
        "便宜": ["pian", "yi"],
        "弹琴": ["tan", "qin"], "弹性": ["tan", "xing"], "弹出": ["tan", "chu"],
        "弹窗": ["tan", "chuang"], "弹奏": ["tan", "zou"],
        "投降": ["tou", "xiang"],
        "人参": ["ren", "shen"], "海参": ["hai", "shen"],
        "率领": ["shuai", "ling"], "率先": ["shuai", "xian"], "坦率": ["tan", "shuai"],
        "直率": ["zhi", "shuai"], "草率": ["cao", "shuai"],
        "空调": ["kong", "tiao"], "调整": ["tiao", "zheng"], "调节": ["tiao", "jie"],
        "调试": ["tiao", "shi"], "协调": ["xie", "tiao"], "调和": ["tiao", "he"],
        "调皮": ["tiao", "pi"], "调解": ["tiao", "jie"], "调料": ["tiao", "liao"],
        "调剂": ["tiao", "ji"], "微调": ["wei", "tiao"],
        "出差": ["chu", "chai"], "参差": ["cen", "ci"],
        "厦门": ["xia", "men"],
        "薄荷": ["bo", "he"], "薄弱": ["bo", "ruo"], "单薄": ["dan", "bo"], "微薄": ["wei", "bo"],
        "传记": ["zhuan", "ji"], "自传": ["zi", "zhuan"],
        "还钱": ["huan", "qian"], "归还": ["gui", "huan"], "还款": ["huan", "kuan"],
        "退还": ["tui", "huan"], "偿还": ["chang", "huan"], "还原": ["huan", "yuan"],
        "给予": ["ji", "yu"], "供给": ["gong", "ji"],
        "角色": ["jue", "se"],
        "西藏": ["xi", "zang"], "宝藏": ["bao", "zang"],
        "校验": ["jiao", "yan"], "校对": ["jiao", "dui"], "校准": ["jiao", "zhun"],
        "校正": ["jiao", "zheng"],
        "模板": ["mu", "ban"], "模样": ["mu", "yang"], "模具": ["mu", "ju"],
        "蚌埠": ["beng", "bu"], "六安": ["lu", "an"],
        "反省": ["fan", "xing"],
    ]

    /// 按词语第一个字分组，查找更快。
    private static let phrasesByFirstChar: [Character: [(chars: [Character], syllables: [String])]] = {
        var map: [Character: [(chars: [Character], syllables: [String])]] = [:]
        for (phrase, syllables) in phraseOverrides {
            let chars = Array(phrase)
            guard chars.count == syllables.count, let first = chars.first else { continue }
            map[first, default: []].append((chars, syllables))
        }
        // 长的词优先匹配。
        for key in map.keys { map[key]?.sort { $0.chars.count > $1.chars.count } }
        return map
    }()

    /// 按首字 Unicode 标量分组的短语表 + 20,992 位起首快速位图，供零分配 UTF-8/Scalar 编码与实时匹配使用。
    struct PhraseEntry {
        let scalars: [UInt32]
        let syllables: [String]
        let utf8: [[UInt8]]
        let charMask: UInt32
        let initialMask: UInt32
    }

    static let phraseEntriesByScalar: [UInt32: [PhraseEntry]] = {
        var map: [UInt32: [PhraseEntry]] = [:]
        for (phrase, syllables) in phraseOverrides {
            let scalars = phrase.unicodeScalars.map(\.value)
            guard scalars.count == syllables.count, let first = scalars.first else { continue }
            let utf8 = syllables.map { Array($0.utf8) }
            var cMask: UInt32 = 0
            var iMask: UInt32 = 0
            for bytes in utf8 {
                if let b0 = bytes.first, b0 >= 0x61 && b0 <= 0x7A {
                    iMask |= 1 &<< (b0 &- 0x61)
                }
                for b in bytes where b >= 0x61 && b <= 0x7A {
                    cMask |= 1 &<< (b &- 0x61)
                    if b == 0x76 { cMask |= 1 &<< (0x75 &- 0x61) }
                }
            }
            map[first, default: []].append(
                PhraseEntry(scalars: scalars, syllables: syllables, utf8: utf8, charMask: cMask, initialMask: iMask)
            )
        }
        for key in map.keys { map[key]?.sort { $0.scalars.count > $1.scalars.count } }
        return map
    }()

    static let phraseStartBitmapPtr: UnsafePointer<UInt64> = {
        let count = Int(PinyinTable.lastHan - PinyinTable.firstHan + 1)
        let words = (count + 63) / 64
        let ptr = UnsafeMutablePointer<UInt64>.allocate(capacity: words)
        ptr.initialize(repeating: 0, count: words)
        for scalar in phraseEntriesByScalar.keys where scalar >= PinyinTable.firstHan && scalar <= PinyinTable.lastHan {
            let off = Int(scalar - PinyinTable.firstHan)
            ptr[off >> 6] |= 1 &<< (off & 63)
        }
        return UnsafePointer(ptr)
    }()

    @inline(__always)
    static func mayStartPhrase(_ scalar: UInt32) -> Bool {
        guard scalar >= PinyinTable.firstHan && scalar <= PinyinTable.lastHan else {
            return phraseEntriesByScalar[scalar] != nil
        }
        let off = Int(scalar &- PinyinTable.firstHan)
        return (phraseStartBitmapPtr[off >> 6] & (1 &<< (off & 63))) != 0
    }

    /// 从 UTF-8 位置 `pos` 开始匹配多音短语（所有短语均为 2–3 个 BMP 汉字，各占 3 字节）。
    @inline(__always)
    static func matchPhrase(in bytes: UnsafeBufferPointer<UInt8>, at pos: Int, firstScalar: UInt32) -> PhraseEntry? {
        guard let candidates = phraseEntriesByScalar[firstScalar] else { return nil }
        let count = bytes.count
        for candidate in candidates {
            let needed = candidate.scalars.count * 3
            guard pos + needed <= count else { continue }
            var ok = true
            for k in 1..<candidate.scalars.count {
                let p = pos + k * 3
                let b0 = bytes[p]
                guard (b0 & 0xF0) == 0xE0 else { ok = false; break }
                let sc = (UInt32(b0 & 0x0F) << 12) | (UInt32(bytes[p + 1] & 0x3F) << 6) | UInt32(bytes[p + 2] & 0x3F)
                if sc != candidate.scalars[k] { ok = false; break }
            }
            if ok { return candidate }
        }
        return nil
    }

    @inline(__always)
    static func isUnicodeWhitespace(_ scalar: UInt32) -> Bool {
        scalar == 0x3000 || scalar == 0x00A0 || scalar == 0x0085
            || (scalar >= 0x2000 && scalar <= 0x200A)
            || scalar == 0x2028 || scalar == 0x2029 || scalar == 0x202F || scalar == 0x205F
    }

    /// 零分配扫描 UTF-8 字节中的汉字拼音掩码，用于目录级 O(1) 拼音剪枝（不存任何拼音字节）。
    static func scanUTF8PinyinMasks(_ bytes: UnsafeBufferPointer<UInt8>) -> (charMask: UInt64, initialMask: UInt32, hasHan: Bool) {
        let hanIndices = PinyinTable.hanIndicesPtr
        let sylCharMasks = PinyinTable.syllableCharMasksPtr
        let sylInitBits = PinyinTable.syllableInitialBitsPtr
        let phraseBits = phraseStartBitmapPtr
        let firstHan = PinyinTable.firstHan
        let lastHan = PinyinTable.lastHan

        var asciiCharMask: UInt64 = 0
        var asciiInitMask: UInt32 = 0
        var hanCharMask: UInt32 = 0
        var hanInitMask: UInt32 = 0
        var hasHan = false

        let count = bytes.count
        var pos = 0
        var chars = 0
        while pos < count && chars < PinyinIndex.maxIndexedCharacters {
            let b0 = bytes[pos]
            if b0 < 0x80 {
                pos += 1
                chars += 1
                if b0 == 0x20 || b0 == 0x09 || b0 == 0x0A || b0 == 0x0D || b0 == 0x0B || b0 == 0x0C { continue }
                let lb = (b0 >= 0x41 && b0 <= 0x5A) ? (b0 | 0x20) : b0
                if lb >= 0x61 && lb <= 0x7A {
                    let bit = UInt32(1) &<< (lb &- 0x61)
                    asciiCharMask |= UInt64(bit)
                    asciiInitMask |= bit
                } else if lb >= 0x30 && lb <= 0x39 {
                    asciiCharMask |= 1 &<< UInt64(26 + (lb &- 0x30))
                } else if lb == 0x2E {
                    asciiCharMask |= 1 &<< 36
                } else if lb == 0x2D {
                    asciiCharMask |= 1 &<< 37
                } else if lb == 0x5F {
                    asciiCharMask |= 1 &<< 38
                }
                continue
            }
            if (b0 & 0xF0) == 0xE0 && pos + 2 < count {
                let scalar = (UInt32(b0 & 0x0F) << 12) | (UInt32(bytes[pos + 1] & 0x3F) << 6) | UInt32(bytes[pos + 2] & 0x3F)
                if scalar >= firstHan && scalar <= lastHan {
                    hasHan = true
                    let off = Int(scalar &- firstHan)
                    if (phraseBits[off >> 6] & (1 &<< (off & 63))) != 0,
                       let phrase = matchPhrase(in: bytes, at: pos, firstScalar: scalar) {
                        hanCharMask |= phrase.charMask
                        hanInitMask |= phrase.initialMask
                        pos += phrase.scalars.count * 3
                        chars += phrase.scalars.count
                        continue
                    }
                    let idx = Int(hanIndices[off])
                    if idx > 0 {
                        hanCharMask |= sylCharMasks[idx]
                        hanInitMask |= sylInitBits[idx]
                    }
                    pos += 3
                    chars += 1
                    continue
                }
                if isHanScalar(scalar) {
                    hasHan = true
                    if let us = UnicodeScalar(scalar) {
                        let syl = syllable(for: Character(us))
                        if let firstByte = syl.utf8.first, firstByte >= 0x61 && firstByte <= 0x7A {
                            hanInitMask |= 1 &<< (firstByte &- 0x61)
                        }
                        for b in syl.utf8 where b >= 0x61 && b <= 0x7A {
                            hanCharMask |= 1 &<< (b &- 0x61)
                            if b == 0x76 { hanCharMask |= 1 &<< (0x75 &- 0x61) }
                        }
                    }
                }
                pos += 3
                chars += 1
            } else if (b0 & 0xE0) == 0xC0 && pos + 1 < count {
                pos += 2
                chars += 1
            } else if (b0 & 0xF8) == 0xF0 && pos + 3 < count {
                let scalar = (UInt32(b0 & 0x07) << 18)
                    | (UInt32(bytes[pos + 1] & 0x3F) << 12)
                    | (UInt32(bytes[pos + 2] & 0x3F) << 6)
                    | UInt32(bytes[pos + 3] & 0x3F)
                if isHanScalar(scalar) {
                    hasHan = true
                    if let us = UnicodeScalar(scalar) {
                        let syl = syllable(for: Character(us))
                        if let firstByte = syl.utf8.first, firstByte >= 0x61 && firstByte <= 0x7A {
                            hanInitMask |= 1 &<< (firstByte &- 0x61)
                        }
                        for b in syl.utf8 where b >= 0x61 && b <= 0x7A {
                            hanCharMask |= 1 &<< (b &- 0x61)
                            if b == 0x76 { hanCharMask |= 1 &<< (0x75 &- 0x61) }
                        }
                    }
                }
                pos += 4
                chars += 1
            } else {
                pos += 1
            }
        }
        guard hasHan else { return (0, 0, false) }
        return (asciiCharMask | UInt64(hanCharMask), asciiInitMask | hanInitMask, true)
    }

    /// 直接把原始 UTF-8 字节编码为紧凑的 `0` 分隔 ASCII 拼音字节（供罕见同音词回退与超长查询使用）。
    static func encodeUTF8(_ bytes: UnsafeBufferPointer<UInt8>, maxCharacters: Int, into out: inout [UInt8]) {
        let hanIndices = PinyinTable.hanIndices
        let spans = PinyinTable.syllableSpans
        let sylBytes = PinyinTable.syllableBytes
        let firstHan = PinyinTable.firstHan
        let lastHan = PinyinTable.lastHan

        var first = true
        @inline(__always) func separate() {
            if first { first = false } else { out.append(0) }
        }

        let count = bytes.count
        var pos = 0
        var chars = 0
        while pos < count && chars < maxCharacters {
            let b0 = bytes[pos]
            if b0 < 0x80 {
                pos += 1
                chars += 1
                if b0 == 0x20 || b0 == 0x09 || b0 == 0x0A || b0 == 0x0D || b0 == 0x0B || b0 == 0x0C { continue }
                separate()
                out.append((b0 >= 0x41 && b0 <= 0x5A) ? (b0 | 0x20) : b0)
                continue
            }
            if (b0 & 0xF0) == 0xE0 && pos + 2 < count {
                let scalar = (UInt32(b0 & 0x0F) << 12) | (UInt32(bytes[pos + 1] & 0x3F) << 6) | UInt32(bytes[pos + 2] & 0x3F)
                if scalar >= firstHan && scalar <= lastHan {
                    if mayStartPhrase(scalar), let phrase = matchPhrase(in: bytes, at: pos, firstScalar: scalar) {
                        for pBytes in phrase.utf8 {
                            separate()
                            out.append(contentsOf: pBytes)
                        }
                        pos += phrase.scalars.count * 3
                        chars += phrase.scalars.count
                        continue
                    }
                    let idx = Int(hanIndices[Int(scalar &- firstHan)])
                    separate()
                    if idx > 0 {
                        let meta = spans[idx]
                        let start = Int(meta >> 8)
                        let len = Int(meta & 0xFF)
                        out.append(contentsOf: sylBytes[start..<(start + len)])
                    } else {
                        out.append(0xFF)
                    }
                    pos += 3
                    chars += 1
                    continue
                }
                if isUnicodeWhitespace(scalar) { pos += 3; chars += 1; continue }
                if isHanScalar(scalar), let us = UnicodeScalar(scalar) {
                    let syl = syllable(for: Character(us))
                    separate()
                    if !syl.isEmpty && syl.utf8.allSatisfy({ $0 > 0 && $0 < 0x80 }) {
                        out.append(contentsOf: syl.utf8)
                    } else {
                        out.append(0xFF)
                    }
                } else {
                    separate()
                    out.append(0xFF)
                }
                pos += 3
                chars += 1
            } else if (b0 & 0xE0) == 0xC0 && pos + 1 < count {
                let scalar = (UInt32(b0 & 0x1F) << 6) | UInt32(bytes[pos + 1] & 0x3F)
                if !isUnicodeWhitespace(scalar) {
                    separate()
                    out.append(0xFF)
                }
                pos += 2
                chars += 1
            } else if (b0 & 0xF8) == 0xF0 && pos + 3 < count {
                let scalar = (UInt32(b0 & 0x07) << 18)
                    | (UInt32(bytes[pos + 1] & 0x3F) << 12)
                    | (UInt32(bytes[pos + 2] & 0x3F) << 6)
                    | UInt32(bytes[pos + 3] & 0x3F)
                if isHanScalar(scalar), let us = UnicodeScalar(scalar) {
                    let syl = syllable(for: Character(us))
                    separate()
                    if !syl.isEmpty && syl.utf8.allSatisfy({ $0 > 0 && $0 < 0x80 }) {
                        out.append(contentsOf: syl.utf8)
                    } else {
                        out.append(0xFF)
                    }
                } else {
                    separate()
                    out.append(0xFF)
                }
                pos += 4
                chars += 1
            } else {
                pos += 1
            }
        }
    }

    private static let cache = Locked<[Character: String]>([:])

    @inline(__always)
    static func isHanScalar(_ value: UInt32) -> Bool {
        (value >= 0x4E00 && value <= 0x9FFF)
            || (value >= 0x3400 && value <= 0x4DBF)
            || (value >= 0x20000 && value <= 0x2A6DF)
            || (value >= 0xF900 && value <= 0xFAFF)
    }

    static func isHan(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        return isHanScalar(scalar.value)
    }

    /// 一个汉字的拼音，不带声调，小写。ü 写成 v（和输入法的习惯一致）。
    static func syllable(for ch: Character) -> String {
        if let first = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 {
            let v = first.value
            if v >= PinyinTable.firstHan && v <= PinyinTable.lastHan {
                return PinyinTable.syllable(forScalar: v) ?? String(ch)
            }
        }
        if let override = charOverrides[ch] { return override }
        if let cached = cache.withLock({ $0[ch] }) { return cached }
        let result = computeSyllable(for: ch)
        cache.update { $0[ch] = result }
        return result
    }

    private static func computeSyllable(for ch: Character) -> String {
        let s = NSMutableString(string: String(ch))
        CFStringTransform(s, nil, kCFStringTransformMandarinLatin, false)
        var latin = (s as String).lowercased()
        // 逐个 Unicode 码位比较：默认的比较会把 “uō” 当成 “ǖ”（都是 u 加符号），“缩 suō” 就成了 “sv”
        for u in ["ü", "ǖ", "ǘ", "ǚ", "ǜ"] {
            latin = latin.replacingOccurrences(of: u, with: "v", options: .literal)
        }
        let plain = NSMutableString(string: latin)
        CFStringTransform(plain, nil, kCFStringTransformStripDiacritics, false)
        return (plain as String).filter { $0.isLetter }
    }

    /// 常见 ASCII + BMP 汉字全部走零锁静态表；仅扩展区/罕见汉字回退系统转换并缓存。
    static func syllables(of chars: [Character]) -> [String] {
        var result = [String](repeating: "", count: chars.count)
        var rareIndices: [Int] = []
        var hasPhraseCandidate = false
        for i in chars.indices {
            let ch = chars[i]
            let scalars = ch.unicodeScalars
            guard let first = scalars.first else { continue }
            let v = first.value
            if scalars.count == 1 {
                if v < 0x80 {
                    let lower = (v >= 65 && v <= 90) ? v + 32 : v
                    result[i] = String(UnicodeScalar(lower)!)
                    continue
                }
                if v >= PinyinTable.firstHan && v <= PinyinTable.lastHan {
                    result[i] = PinyinTable.syllable(forScalar: v) ?? String(ch)
                    if mayStartPhrase(v) { hasPhraseCandidate = true }
                    continue
                }
            }
            if !isHanScalar(v) {
                result[i] = String(ch).lowercased()
            } else if let override = charOverrides[ch] {
                result[i] = override
                if mayStartPhrase(v) { hasPhraseCandidate = true }
            } else {
                rareIndices.append(i)
                if mayStartPhrase(v) { hasPhraseCandidate = true }
            }
        }
        if !rareIndices.isEmpty {
            var missingIndices: [Int] = []
            cache.withLock { map in
                for i in rareIndices {
                    let ch = chars[i]
                    if let cached = map[ch] { result[i] = cached }
                    else { missingIndices.append(i) }
                }
            }
            if !missingIndices.isEmpty {
                var computed: [Character: String] = [:]
                for i in missingIndices {
                    let ch = chars[i]
                    if let existing = computed[ch] {
                        result[i] = existing
                    } else {
                        let s = computeSyllable(for: ch)
                        computed[ch] = s
                        result[i] = s
                    }
                }
                cache.update { map in
                    for (ch, s) in computed { map[ch] = s }
                }
            }
        }
        if hasPhraseCandidate {
            var i = 0
            while i < chars.count {
                var advanced = false
                if let first = chars[i].unicodeScalars.first?.value, mayStartPhrase(first),
                   let candidates = phrasesByFirstChar[chars[i]] {
                    for (phrase, syllables) in candidates where i + phrase.count <= chars.count {
                        if chars[i..<(i + phrase.count)].elementsEqual(phrase) {
                            for (k, s) in syllables.enumerated() { result[i + k] = s }
                            i += phrase.count
                            advanced = true
                            break
                        }
                    }
                }
                if !advanced { i += 1 }
            }
        }
        return result
    }

    /// 直接把文本编码为紧凑的 `0` 分隔 ASCII 拼音字节（跳过空白），零 `[Character]` / `[String]` 分配、零锁争用。
    static func encodeUTF8(_ text: String, maxCharacters: Int, into out: inout [UInt8]) {
        let hanIndices = PinyinTable.hanIndices
        let spans = PinyinTable.syllableSpans
        let sylBytes = PinyinTable.syllableBytes
        let firstHan = PinyinTable.firstHan
        let lastHan = PinyinTable.lastHan

        var first = true
        @inline(__always) func separate() {
            if first { first = false } else { out.append(0) }
        }
        @inline(__always) func appendSyllableIndex(_ idx: Int) {
            separate()
            if idx > 0 {
                let meta = spans[idx]
                let start = Int(meta >> 8)
                let len = Int(meta & 0xFF)
                out.append(contentsOf: sylBytes[start..<(start + len)])
            } else {
                out.append(0xFF)
            }
        }

        // 快速路径：先检查整串是否需要多音词匹配；绝大多数文件名不含短语起首字，直接流式扫标量即可。
        // 为保持与 Character 级截断/空白跳过完全一致，仅对纯单标量字符（ASCII + BMP 汉字，无组合符/代理对异常）走直通扫描。
        var scalars: [UInt32] = []
        scalars.reserveCapacity(min(text.utf8.count, maxCharacters))
        var hasPhraseStart = false
        var hasComplexGrapheme = false
        var charCount = 0
        for ch in text {
            if charCount >= maxCharacters { break }
            charCount += 1
            if ch.isWhitespace { continue }
            let sc = ch.unicodeScalars
            if sc.count != 1 {
                hasComplexGrapheme = true
                break
            }
            let v = sc.first!.value
            if v >= firstHan && v <= lastHan {
                if mayStartPhrase(v) { hasPhraseStart = true }
            }
            scalars.append(v)
        }
        if hasComplexGrapheme {
            let chars = Array(text.prefix(maxCharacters)).filter { !$0.isWhitespace }
            guard !chars.isEmpty else { return }
            for syllable in syllables(of: chars) {
                separate()
                if !syllable.isEmpty && syllable.utf8.allSatisfy({ $0 > 0 && $0 < 0x80 }) {
                    out.append(contentsOf: syllable.utf8)
                } else {
                    out.append(0xFF)
                }
            }
            return
        }

        var i = 0
        let count = scalars.count
        while i < count {
            let v = scalars[i]
            if v < 0x80 {
                separate()
                out.append(UInt8((v >= 65 && v <= 90) ? v + 32 : v))
                i += 1
                continue
            }
            if hasPhraseStart, mayStartPhrase(v), let candidates = phraseEntriesByScalar[v] {
                var matchedPhrase = false
                for candidate in candidates where i + candidate.scalars.count <= count {
                    var ok = true
                    for k in 1..<candidate.scalars.count where scalars[i + k] != candidate.scalars[k] {
                        ok = false
                        break
                    }
                    if ok {
                        for bytes in candidate.utf8 {
                            separate()
                            out.append(contentsOf: bytes)
                        }
                        i += candidate.scalars.count
                        matchedPhrase = true
                        break
                    }
                }
                if matchedPhrase { continue }
            }
            if v >= firstHan && v <= lastHan {
                appendSyllableIndex(Int(hanIndices[Int(v - firstHan)]))
            } else if isHanScalar(v) {
                let syl = syllable(for: Character(UnicodeScalar(v)!))
                separate()
                if !syl.isEmpty && syl.utf8.allSatisfy({ $0 > 0 && $0 < 0x80 }) {
                    out.append(contentsOf: syl.utf8)
                } else {
                    out.append(0xFF)
                }
            } else {
                separate()
                out.append(0xFF)
            }
            i += 1
        }
    }
}

/// 一段文字的搜索索引。
struct PinyinIndex {
    /// 原文（小写），用于直接包含匹配
    let lowercased: String
    /// 去掉空白后逐字的紧凑 ASCII 拼音（字间 0 分隔，非 ASCII 记为 0xFF），单块连续内存。
    let encodedSyllables: [UInt8]

    /// 兼容需要按音节读取的调用方（例如 SystemFeature 启动时生成别名）。
    var syllables: [[Character]] {
        guard !encodedSyllables.isEmpty else { return [] }
        return encodedSyllables.split(separator: 0, omittingEmptySubsequences: false).compactMap { slice in
            guard slice.count != 1 || slice.first != 0xFF else { return nil }
            return slice.map { Character(UnicodeScalar($0)) }
        }
    }

    /// 只索引前面这么多字，太长的文字后面部分只能按原文搜。
    static let maxIndexedCharacters = 1000

    init(text: String) {
        lowercased = text.lowercased()
        encodedSyllables = Self.encodeSyllables(text)
    }

    /// 只生成紧凑拼音字节，不额外复制一份整段小写原文（供剪贴板长文本缓存用）。
    static func encodeSyllables(_ text: String) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(min(text.utf8.count, Self.maxIndexedCharacters) * 2)
        Pinyin.encodeUTF8(text, maxCharacters: Self.maxIndexedCharacters, into: &out)
        return out
    }

    struct Query {
        let lower: String
        private let compact: String
        let letters: [Character]?
        let asciiBytes: [UInt8]?

        init(_ text: String) {
            lower = text.lowercased()
            compact = lower.filter { !$0.isWhitespace }
            if compact.utf8.allSatisfy({ $0 < 0x80 }) {
                letters = Array(compact)
                asciiBytes = Array(compact.utf8)
            } else {
                letters = nil
                asciiBytes = nil
            }
        }

        func matchesText(_ lowercased: String) -> Bool {
            compact.isEmpty || lowercased.contains(lower) || (compact != lower && lowercased.contains(compact))
        }

        /// 直接在原文上做大小写不敏感查找，避免把超大文本再复制成一份 lowercased String。
        func matchesOriginal(_ text: String) -> Bool {
            compact.isEmpty
                || text.range(of: lower, options: .caseInsensitive) != nil
                || (compact != lower && text.range(of: compact, options: .caseInsensitive) != nil)
        }
    }

    func matches(_ query: String) -> Bool { matches(Query(query)) }

    func matches(_ query: Query) -> Bool {
        if query.matchesText(lowercased) { return true }
        return Self.matchesEncoded(query, encoded: encodedSyllables)
    }

    static func matchesEncoded(_ query: Query, encoded: [UInt8]) -> Bool {
        guard let bytes = query.asciiBytes, !encoded.isEmpty else { return false }
        return encoded.withUnsafeBufferPointer { Self.syllableMatch(bytes, encoded: $0) }
    }

    /// can[i] 表示从下一个音节起能否拼完查询的第 i 个字符及其后缀。
    /// 在当前音节内从小到大写 i，只读取尚未覆盖的 i+k，不需要二维表。
    static func syllableMatch(_ q: [Character], _ s: [[Character]]) -> Bool {
        let n = q.count
        guard n > 0 else { return true }
        guard n <= s.reduce(0, { $0 + $1.count }) else { return false }
        var can = Array(repeating: false, count: n + 1)
        can[n] = true
        for syllable in s.reversed() {
            for i in 0..<n {
                can[i] = false
                var k = 0
                while k < syllable.count && i + k < n && charMatches(q[i + k], syllable[k]) {
                    k += 1
                    if can[i + k] { can[i] = true; break }
                }
            }
            if can[0] { return true }
        }
        return false
    }

    /// 拼音里的 v（ü）也可以用 u 搜。
    private static func charMatches(_ q: Character, _ s: Character) -> Bool {
        q == s || (s == "v" && q == "u")
    }

    /// 每个查询线程只构建一次。第 i 位表示这个字节能否接在已匹配的 i 个字母之后。
    struct SyllablePattern {
        private let positions: [UInt64]
        private let last: UInt64
        /// 首字母为 a-z 时记录对应位，用于在 current == 1 时单周期跳过无关汉字音节。
        private let firstLetterBit: UInt32

        init?(_ word: [UInt8]) {
            guard (1...UInt64.bitWidth).contains(word.count), word.allSatisfy({ $0 < 128 }) else { return nil }
            var map = [UInt64](repeating: 0, count: 128)
            for i in word.indices { map[Int(word[i])] |= 1 &<< i }
            map[0x76] |= map[0x75] // 拼音中的 v 同时接受用户输入的 u
            positions = map
            last = 1 &<< (word.count - 1)
            let b0 = word[0]
            firstLetterBit = (b0 >= 0x61 && b0 <= 0x7A) ? (UInt32(1) &<< (b0 &- 0x61)) : 0
        }

        func workerCopy() -> Self {
            Self(positions: positions.withUnsafeBufferPointer { Array($0) }, last: last, firstLetterBit: firstLetterBit)
        }

        private init(positions: [UInt64], last: UInt64, firstLetterBit: UInt32) {
            self.positions = positions
            self.last = last
            self.firstLetterBit = firstLetterBit
        }

        func matches(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
            var current: UInt64 = 1
            var next: UInt64 = 1
            for byte in bytes {
                if byte == 0 {
                    // 允许从任何音节开始，也允许在前一个音节的任意非空前缀后转到这里。
                    current = next
                    next = 1
                } else if byte < 128 {
                    let matched = current & positions[Int(byte)]
                    if matched & last != 0 { return true }
                    current = matched &<< 1
                    next |= current
                } else {
                    current = 0
                }
            }
            return false
        }

        /// 直接在原始 UTF-8 文件名上执行零分配位并行拼音匹配（WinShun 式无存储拼音查表 + 1 周期首字母跳过）。
        func matchesUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
            let count = bytes.count
            guard count > 0 else { return false }
            let hanIndices = PinyinTable.hanIndicesPtr
            let sylInitBits = PinyinTable.syllableInitialBitsPtr
            let sylSpans = PinyinTable.syllableSpansPtr
            let sylBytes = PinyinTable.syllableBytesPtr
            let phraseBits = Pinyin.phraseStartBitmapPtr
            let firstHan = PinyinTable.firstHan
            let lastHan = PinyinTable.lastHan
            let lastMask = last
            let initBit = firstLetterBit

            return positions.withUnsafeBufferPointer { posMap in
                var current: UInt64 = 1
                var pos = 0
                var chars = 0

                @inline(__always) func feedASCII(_ lb: UInt8) -> Bool {
                    let m = current & posMap[Int(lb)]
                    if (m & lastMask) != 0 { return true }
                    current = (m &<< 1) | 1
                    return false
                }

                @inline(__always) func feedBytes(_ slice: [UInt8]) -> Bool {
                    var state = current
                    var next: UInt64 = 1
                    for b in slice {
                        guard b < 128 else { current = 1; return false }
                        let m = state & posMap[Int(b)]
                        if (m & lastMask) != 0 { return true }
                        state = m &<< 1
                        if state == 0 { break }
                        next |= state
                    }
                    current = next
                    return false
                }

                @inline(__always) func feedRareHan(_ scalar: UInt32) -> Bool {
                    guard let us = UnicodeScalar(scalar) else { current = 1; return false }
                    let syl = Pinyin.syllable(for: Character(us))
                    guard !syl.isEmpty else { current = 1; return false }
                    var state = current
                    var next: UInt64 = 1
                    for b in syl.utf8 {
                        guard b < 128 else { current = 1; return false }
                        let m = state & posMap[Int(b)]
                        if (m & lastMask) != 0 { return true }
                        state = m &<< 1
                        if state == 0 { break }
                        next |= state
                    }
                    current = next
                    return false
                }

                while pos < count && chars < PinyinIndex.maxIndexedCharacters {
                    let b0 = bytes[pos]
                    if b0 < 0x80 {
                        pos += 1
                        chars += 1
                        if b0 == 0x20 || b0 == 0x09 || b0 == 0x0A || b0 == 0x0D || b0 == 0x0B || b0 == 0x0C { continue }
                        let lb = (b0 >= 0x41 && b0 <= 0x5A) ? (b0 | 0x20) : b0
                        if feedASCII(lb) { return true }
                        continue
                    }
                    if (b0 & 0xF0) == 0xE0 && pos + 2 < count {
                        let scalar = (UInt32(b0 & 0x0F) << 12)
                            | (UInt32(bytes[pos + 1] & 0x3F) << 6)
                            | UInt32(bytes[pos + 2] & 0x3F)
                        if scalar >= firstHan && scalar <= lastHan {
                            let off = Int(scalar &- firstHan)
                            if (phraseBits[off >> 6] & (1 &<< (off & 63))) != 0,
                               let phrase = Pinyin.matchPhrase(in: bytes, at: pos, firstScalar: scalar) {
                                for syl in phrase.utf8 {
                                    if feedBytes(syl) { return true }
                                }
                                pos += phrase.scalars.count * 3
                                chars += phrase.scalars.count
                                continue
                            }
                            let idx = Int(hanIndices[off])
                            if idx > 0 {
                                if current == 1 && (sylInitBits[idx] & initBit) == 0 {
                                    pos += 3
                                    chars += 1
                                    continue
                                }
                                let meta = sylSpans[idx]
                                let start = Int(meta >> 8)
                                let sLen = Int(meta & 0xFF)
                                var state = current
                                var next: UInt64 = 1
                                for k in start..<(start + sLen) {
                                    let m = state & posMap[Int(sylBytes[k])]
                                    if (m & lastMask) != 0 { return true }
                                    state = m &<< 1
                                    if state == 0 { break }
                                    next |= state
                                }
                                current = next
                            } else {
                                current = 1
                            }
                            pos += 3
                            chars += 1
                            continue
                        }
                        if Pinyin.isUnicodeWhitespace(scalar) { pos += 3; chars += 1; continue }
                        if Pinyin.isHanScalar(scalar) {
                            if feedRareHan(scalar) { return true }
                        } else {
                            current = 1
                        }
                        pos += 3
                        chars += 1
                    } else if (b0 & 0xE0) == 0xC0 && pos + 1 < count {
                        let scalar = (UInt32(b0 & 0x1F) << 6) | UInt32(bytes[pos + 1] & 0x3F)
                        if !Pinyin.isUnicodeWhitespace(scalar) { current = 1 }
                        pos += 2
                        chars += 1
                    } else if (b0 & 0xF8) == 0xF0 && pos + 3 < count {
                        let scalar = (UInt32(b0 & 0x07) << 18)
                            | (UInt32(bytes[pos + 1] & 0x3F) << 12)
                            | (UInt32(bytes[pos + 2] & 0x3F) << 6)
                            | UInt32(bytes[pos + 3] & 0x3F)
                        if Pinyin.isHanScalar(scalar) {
                            if feedRareHan(scalar) { return true }
                        } else {
                            current = 1
                        }
                        pos += 4
                        chars += 1
                    } else {
                        current = 1
                        pos += 1
                    }
                }
                return false
            }
        }
    }

    /// 和上面一样，只是查询和拼音都是字节：拼音逐字存成 ASCII，字之间用 0 隔开（文件名索引的存法）。
    /// 用临时缓冲区代替二维数组，搜几十万个文件名时少分配很多内存。
    static func syllableMatch(_ q: [UInt8], encoded s: UnsafeBufferPointer<UInt8>) -> Bool {
        let n = q.count
        guard n > 0 else { return true }
        guard n <= s.count else { return false }
        // 短词的所有可达前缀用一个整数表示，每个音节只尝试上一步可达的位置。
        // 0 位始终为 1，允许从任一音节开头起拼。跨音节时只保留匹配的前缀，不能跳字。
        if n <= UInt64.bitWidth {
            var reachable: UInt64 = 1
            var start = 0
            while start < s.count {
                var next: UInt64 = 1
                var pending = reachable
                while pending != 0 {
                    let i = pending.trailingZeroBitCount
                    pending &= pending - 1
                    var k = 0
                    while start + k < s.count && s[start + k] != 0 {
                        let letter = s[start + k]
                        guard q[i + k] == letter || (letter == 0x76 && q[i + k] == 0x75) else { break }
                        k += 1
                        if i + k == n { return true }
                        next |= 1 << (i + k)
                    }
                }
                reachable = next
                while start < s.count && s[start] != 0 { start += 1 }
                start += 1
            }
            return false
        }
        return withUnsafeTemporaryAllocation(of: Bool.self, capacity: n + 1) { can in
            can.initialize(repeating: false)
            can[n] = true
            var end = s.count
            while end > 0 {
                var start = end
                while start > 0 && s[start - 1] != 0 { start -= 1 }
                for i in 0..<n {
                    can[i] = false
                    var k = 0
                    while start + k < end && i + k < n {
                        let letter = s[start + k]
                        guard q[i + k] == letter || (letter == 0x76 && q[i + k] == 0x75) else { break }
                        k += 1
                        if can[i + k] { can[i] = true; break }
                    }
                }
                if can[0] { return true }
                end = start - 1
            }
            return false
        }
    }
}
