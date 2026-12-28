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

    private static let cache = Locked<[Character: String]>([:])

    static func isHan(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0x20000...0x2A6DF, 0xF900...0xFAFF:
            return true
        default:
            return false
        }
    }

    /// 一个汉字的拼音，不带声调，小写。ü 写成 v（和输入法的习惯一致）。
    static func syllable(for ch: Character) -> String {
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

    /// 文字逐字对应的拼音。汉字给出拼音，其他字符原样（小写）。
    /// 批量查缓存以减少并发扫盘时的锁争用。
    static func syllables(of chars: [Character]) -> [String] {
        var result = [String](repeating: "", count: chars.count)
        var missingIndices: [Int] = []
        cache.withLock { map in
            for i in chars.indices {
                let ch = chars[i]
                if !isHan(ch) {
                    result[i] = String(ch).lowercased()
                } else if let override = charOverrides[ch] {
                    result[i] = override
                } else if let cached = map[ch] {
                    result[i] = cached
                } else {
                    missingIndices.append(i)
                }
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
        var i = 0
        while i < chars.count {
            var advanced = false
            if let candidates = phrasesByFirstChar[chars[i]] {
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
        return result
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
        let chars = Array(text.prefix(Self.maxIndexedCharacters)).filter { !$0.isWhitespace }
        guard !chars.isEmpty else { return [] }
        var out: [UInt8] = []
        out.reserveCapacity(chars.count * 4)
        for (position, syllable) in Pinyin.syllables(of: chars).enumerated() {
            if position > 0 { out.append(0) }
            if !syllable.isEmpty && syllable.utf8.allSatisfy({ $0 > 0 && $0 < 0x80 }) {
                out.append(contentsOf: syllable.utf8)
            } else {
                out.append(0xFF)
            }
        }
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

        init?(_ word: [UInt8]) {
            guard (1...UInt64.bitWidth).contains(word.count), word.allSatisfy({ $0 < 128 }) else { return nil }
            var map = [UInt64](repeating: 0, count: 256)
            for i in word.indices { map[Int(word[i])] |= 1 << i }
            map[0x76] |= map[0x75] // 拼音中的 v 同时接受用户输入的 u
            positions = map
            last = 1 << (word.count - 1)
        }

        func matches(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
            var current: UInt64 = 1
            var next: UInt64 = 1
            for byte in bytes {
                if byte == 0 {
                    // 允许从任何音节开始，也允许在前一个音节的任意非空前缀后转到这里。
                    current = next
                    next = 1
                } else {
                    let matched = current & positions[Int(byte)]
                    if matched & last != 0 { return true }
                    current = matched << 1
                    next |= current
                }
            }
            return false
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
