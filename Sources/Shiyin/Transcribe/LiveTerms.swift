import Foundation

/// 即時逐字稿的專有名詞（design §147.8）：用詞彙表和使用者採納過的修正，把聽錯的寫法換回來。不用模型，同樣的字進來結果一樣。
/// 原本就是一個普通的詞（「剃度」）時，要這場錄音裡已經有正確的詞（「梯度」）定稿過幾次才換
struct LiveTerms {
    /// 詞彙表的詞、採納過的修正（聽錯的 → 對的）
    struct Source: Sendable {
        var glossary: [String] = []
        var corrections: [(original: String, suggestion: String)] = []
    }

    /// 正確的詞定稿過這麼多次，才換掉原本就是普通詞的寫法
    static let heardEnough = 2
    /// 改過這麼多次才算數：不在詞彙表裡的中文詞要當成專有名詞時、普通的詞要當成聽錯的寫法時
    private static let repeated = 3
    /// 只靠讀音比對時不能跨過這些字（「特徵是」不是「特徵值」）
    private static let functionWords: Set<Character> = Set("的是了在有我你他它這那就也不都要會說一和跟到把被讓很")  // l10n-skip

    private var names: Set<String> = []
    private var bySound: [[String]: String] = [:]                       // 讀音 → 詞
    private var longSounds: [(sound: [String], term: String)] = []      // 三個字以上的詞，可以差一點
    private var chinesePairs: [String: (term: String, count: Int)] = [:]    // 聽錯的寫法 → 詞、改過幾次
    private var bySpelling: [String: String] = [:]                      // 正規化的拼法 → 詞
    private var longSpellings: [(key: [UInt8], term: String)] = []      // 5 個字母以上的，可以差一點
    private var englishPairs: [String: (term: String, count: Int)] = [:]
    private var heard: [String: Int] = [:]                              // 這場已經定稿的詞，各幾次

    var isEmpty: Bool { names.isEmpty }

    init(_ source: Source) {
        // 同一個詞有好幾種寫法時：詞彙表的優先，再來是改成最多次的
        var written: [String: [String: Int]] = [:], total: [String: Int] = [:]
        for pair in source.corrections {
            written[Self.fold(pair.suggestion), default: [:]][pair.suggestion, default: 0] += 1
            total[Self.fold(pair.suggestion), default: 0] += 1
        }
        var spelling = written.mapValues(Self.mostVotes)
        for term in source.glossary { spelling[Self.fold(term)] = term }
        let own = Set(source.glossary.map(Self.fold))
        func trusted(_ term: String) -> Bool {
            let key = Self.fold(term)
            return own.contains(key) || !term.contains(where: Self.isHan) || total[key, default: 0] >= Self.repeated
        }

        for term in source.glossary + spelling.values.sorted() where trusted(term) && !Self.fold(term).isEmpty {
            if term.allSatisfy(Self.isHan) {
                guard term.count >= 2 else { continue }
                names.insert(term)
                bySound[Self.sound(term)] = term
            } else if !term.contains(where: Self.isHan) {
                names.insert(term)
                bySpelling[Self.fold(term)] = spelling[Self.fold(term)]
            }
        }
        longSpellings = bySpelling.map { (Array($0.key.utf8), $0.value) }.filter { $0.0.count >= 5 }
        longSounds = bySound.filter { $0.key.count >= 3 }.map { ($0.key, $0.value) }.sorted { $0.1 < $1.1 }

        var votes: [String: [String: Int]] = [:]
        for pair in source.corrections { votes[pair.original.lowercased(), default: [:]][spelling[Self.fold(pair.suggestion)]!, default: 0] += 1 }
        for (original, counts) in votes.sorted(by: { $0.key < $1.key }) {
            let term = Self.mostVotes(counts)
            guard names.contains(term) else { continue }
            if original.count >= 2, original.allSatisfy(Self.isHan), term.allSatisfy(Self.isHan) {
                chinesePairs[original] = (term, counts[term]!)
                // 聽錯的寫法跟對的聽起來也像：同音的別的寫法一樣換
                let sound = Self.sound(original)
                if bySound[sound] == nil, Self.distance(sound, Self.sound(term), limit: 0.5) != nil { bySound[sound] = term }
            } else if !original.contains(where: Self.isHan), !term.contains(where: Self.isHan) {
                let key = Self.fold(original)
                if key.count >= 3, bySpelling[key] == nil { englishPairs[key] = (term, counts[term]!) }
            }
        }
    }

    /// 定稿的一行（換好的字）：記下出現過哪些詞。只加不減，所以灰字換過的，定稿時也會換
    mutating func hear(_ line: String) {
        for name in names {
            let count = line.components(separatedBy: name).count - 1
            if count > 0 { heard[name, default: 0] += count }
        }
    }

    func apply(_ text: String) -> String {
        guard !isEmpty else { return text }
        let chars = Array(text), tokens = Self.tokens(text)
        var result = "", copied = 0, k = 0
        while k < tokens.count {
            let start = tokens[k].range.lowerBound
            if start >= copied, let (end, term) = tokens[k].sound.isEmpty ? english(chars, from: start) : chinese(chars, tokens, from: k) {
                if let term {
                    result += String(chars[copied..<start]) + term
                    copied = end
                }
                while k < tokens.count, tokens[k].range.lowerBound < end { k += 1 }
            } else {
                k += 1
            }
        }
        return result + String(chars[copied...])
    }

    private func isActive(_ term: String) -> Bool { heard[term, default: 0] >= Self.heardEnough }

    // MARK: 中文

    /// 從第 k 個詞開始、對得上的最長一段。term 是 nil：已經是對的寫法，整段跳過
    private func chinese(_ chars: [Character], _ tokens: [Token], from k: Int) -> (end: Int, term: String?)? {
        let start = tokens[k].range.lowerBound
        var spans: [(end: Int, sound: [String])] = []
        for token in tokens[k...] {
            guard !token.sound.isEmpty, token.range.lowerBound == spans.last?.end ?? start, token.range.upperBound - start <= 8 else { break }
            spans.append((token.range.upperBound, (spans.last?.sound ?? []) + token.sound))
        }
        for (i, span) in spans.enumerated().reversed() where span.sound.count >= 2 {
            let written = String(chars[start..<span.end])
            if names.contains(written) { return (span.end, nil) }
            // i == 0：這一段本來就是一個普通的詞
            if let pair = chinesePairs[written], i > 0 || (pair.count >= Self.repeated && isActive(pair.term)) { return (span.end, pair.term) }
            if let term = bySound[span.sound] ?? nearest(span.sound), i == 0 ? isActive(term) : !written.contains(where: { Self.functionWords.contains($0) && !term.contains($0) }) {
                return (span.end, term)
            }
        }
        return nil
    }

    /// 三個字以上，讀音只差一點的詞
    private func nearest(_ sound: [String]) -> String? {
        guard sound.count >= 3 else { return nil }
        var best: (term: String, distance: Double)?
        for candidate in longSounds {
            if let d = Self.distance(sound, candidate.sound, limit: Double(min(sound.count, 5) - 2) * 0.25), d < best?.distance ?? .infinity {
                best = (candidate.term, d)
            }
        }
        return best?.term
    }

    private struct Token {
        var range: Range<Int>       // 第幾個字
        var sound: [String]         // 每個字的讀音；不是中文時是空的
    }

    /// 系統的斷詞，同時給詞的界線和看前後文的讀音（多音字）
    private static func tokens(_ text: String) -> [Token] {
        var index: [Int] = []       // UTF-16 → 第幾個字
        for (i, c) in text.enumerated() { index += Array(repeating: i, count: c.utf16.count) }
        index.append(text.count)
        let chars = Array(text)
        let tokenizer = CFStringTokenizerCreate(nil, text as CFString, CFRange(location: 0, length: index.count - 1), kCFStringTokenizerUnitWord,
                                                Locale(identifier: "zh_Hant_TW") as CFLocale)
        var result: [Token] = []
        while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
            let found = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            let range = index[found.location]..<index[found.location + found.length]
            guard !range.isEmpty else { continue }
            guard chars[range].allSatisfy(isHan) else { result.append(Token(range: range, sound: [])); continue }
            let latin = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String ?? ""
            var syllables = latin.split { " '’-".contains($0) }.map(String.init)
            if syllables.count != range.count { syllables = chars[range].map { String($0).applyingTransform(.mandarinToLatin, reverse: false) ?? "" } }
            result.append(Token(range: range, sound: syllables.map(plain)))
        }
        return result
    }

    private static func sound(_ term: String) -> [String] { tokens(term).flatMap(\.sound) }

    /// 去掉聲調；台灣口音分不清的（ㄓㄗ、ㄔㄘ、ㄕㄙ、ㄣㄥ、ㄧㄣㄧㄥ）當成一樣
    private static func plain(_ syllable: String) -> String {
        var s = syllable.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        if ["zh", "ch", "sh"].contains(s.prefix(2)) { s.remove(at: s.index(after: s.startIndex)) }
        if s.hasSuffix("ing") || s.hasSuffix("eng") { s.removeLast() }
        return s
    }

    /// 聽起來差多少：聲母、韻母各算，相近的 0.25、不像的 1。超過 limit 是 nil
    private static func distance(_ a: [String], _ b: [String], limit: Double) -> Double? {
        guard a.count == b.count else { return nil }
        var total = 0.0
        for (x, y) in zip(a, b) where x != y {
            let i = x.firstIndex(where: "aeiouwy".contains) ?? x.endIndex, j = y.firstIndex(where: "aeiouwy".contains) ?? y.endIndex
            for (p, q) in [(x[..<i], y[..<j]), (x[i...], y[j...])] where p != q {
                total += near.contains(p < q ? "\(p) \(q)" : "\(q) \(p)") ? 0.25 : 1
            }
            if total > limit { return nil }
        }
        return total
    }

    private static let near: Set<String> = [
        "b p", "d t", "g k", "j q", "j x", "q x", "c z", "c s", "s z", "l n", "l r", "f h", "h k",
        "an ang", "ian iang", "uan uang", "ian ie", "ian in", "ie in", "i in", "yi yin", "yan yin", "en un", "en ong", "o uo", "e uo", "ai ei", "e ei", "ei ie", "iu ou",
    ]

    // MARK: 英文

    /// 從這裡開始的 1～4 個英文詞，長的先。term 是 nil：已經是對的寫法，整段跳過
    private func english(_ chars: [Character], from start: Int) -> (end: Int, term: String?)? {
        func isLetter(_ i: Int) -> Bool { i < chars.count && chars[i].isASCII && (chars[i].isLetter || chars[i].isNumber || chars[i] == "+") }
        guard isLetter(start) else { return nil }
        var ends: [Int] = [], next = start
        while ends.count < 4, isLetter(next) {
            while isLetter(next) { next += 1 }
            ends.append(next)
            if next < chars.count, " -/.".contains(chars[next]) { next += 1 }
        }
        for (i, end) in ends.enumerated().reversed() {
            let written = String(chars[start..<end]), key = Self.fold(written)
            guard key.count >= 3 else { continue }
            if let term = bySpelling[key] {
                return (end, names.contains(written) || written.lowercased() == term ? nil : term)
            }
            let parts = written.split { " -/.".contains($0) }.map { Self.fold(String($0)) }
            if let pair = englishPairs[key] {
                let enough = pair.count >= Self.repeated
                if isEnglishWord(key) {
                    // 一個普通的詞：還要這場出現過正確的詞，「post-train」的 post 不算
                    if enough, isActive(pair.term), end == chars.count || chars[end] != "-" { return (end, pair.term) }
                } else if enough || !parts.allSatisfy(isEnglishWord) {
                    return (end, pair.term)
                }
            }
            // 去掉頭或尾的一個詞就對（「tensor A」）：不是拼錯
            if let term = nearest(key), !isEnglishWord(key), !parts.contains(where: { bySpelling[$0] != nil }),
               bySpelling[parts.dropFirst().joined()] == nil, bySpelling[parts.dropLast().joined()] == nil { return (end, term) }
        }
        return nil
    }

    /// 只差一個字母的詞（都有 8 個字母以上時兩個），數字要一樣
    private func nearest(_ key: String) -> String? {
        let a = Array(key.utf8)
        guard a.count >= 5 else { return nil }
        var best: (distance: Int, term: String)?
        for (b, term) in longSpellings {
            let limit = min(a.count, b.count) >= 8 ? 2 : 1
            guard abs(a.count - b.count) <= limit, a.filter(Self.isDigit) == b.filter(Self.isDigit) else { continue }
            let d = Self.edits(a, b)
            if d <= limit, best.map({ (d, term) < $0 }) ?? true { best = (d, term) }
        }
        return best?.term
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (48...57).contains(byte) }

    private static func edits(_ a: [UInt8], _ b: [UInt8]) -> Int {
        var row = Array(0...b.count)
        for i in 1...a.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...b.count { (diagonal, row[j]) = (row[j], min(row[j] + 1, row[j - 1] + 1, diagonal + (a[i - 1] == b[j - 1] ? 0 : 1))) }
        }
        return row[b.count]
    }

    /// 普通的英文詞，或專有名詞的複數、過去式：不能當成拼錯
    private func isEnglishWord(_ key: String) -> Bool {
        var forms = [key]
        for ending in ["s", "es", "d", "ed", "ing"] where key.hasSuffix(ending) && key.count > ending.count + 2 { forms.append(String(key.dropLast(ending.count))) }
        if key.hasSuffix("ing") { forms.append(key.dropLast(3) + "e") }
        return forms.contains { bySpelling[$0] != nil || EnglishWords.contains($0) }
    }

    // MARK: 共用

    private static func isHan(_ c: Character) -> Bool { c.unicodeScalars.first!.properties.isIdeographic }

    /// 比對用的拼法：小寫，拿掉空格和標點（C++ 的 + 要留）
    private static func fold(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "+" } }

    private static func mostVotes(_ votes: [String: Int]) -> String { votes.max { ($0.value, $1.key) < ($1.value, $0.key) }!.key }
}

/// macOS 內建的英文單字表（一行一個字，不分大小寫照字母排），直接在檔案裡二分搜尋，不整份載入
private enum EnglishWords {
    private static let file = (try? Data(contentsOf: URL(fileURLWithPath: "/usr/share/dict/words"), options: .alwaysMapped)) ?? Data()

    /// 沒有這個檔時每個字都當成普通的詞（寧可不換）
    static func contains(_ word: String) -> Bool {
        guard !file.isEmpty else { return true }
        let target = Array(word.utf8), newline = UInt8(ascii: "\n")
        return file.withUnsafeBytes { bytes in
            var low = 0, high = bytes.count      // 都是一行的開頭
            while low < high {
                var start = (low + high) / 2
                while start > low, bytes[start - 1] != newline { start -= 1 }
                var end = start
                while end < bytes.count, bytes[end] != newline { end += 1 }
                let line = bytes[start..<end].map { (65...90).contains($0) ? $0 + 32 : $0 }
                if line == target { return true }
                if line.lexicographicallyPrecedes(target) { low = end + 1 } else { high = start }
            }
            return false
        }
    }
}
