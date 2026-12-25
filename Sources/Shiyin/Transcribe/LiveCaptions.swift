import Foundation

/// 每次重聽一個視窗的結果，分成定稿的行和還會變的字（design §147.2）。離現在 `settle` 秒以上的整句先定稿，
/// 之後同一個視窗再聽到的那一段就不要了；視窗結束時全部定稿。中間先聽的（interim）只更新還會變的字，不定稿
struct LiveCaptions {
    /// 後面至少再聽這麼久才定稿：後文會改正前面的字
    static let settle = 12.0
    /// 一行超過這麼長就在逗號斷開；沒有逗號時超過 maxLine 才在停頓最久的地方斷
    static let longLine = 8.0, maxLine = 15.0

    private let language: MeetingLanguage
    /// 專有名詞；第一次有字時才建（在辨識的執行緒，不擋開始錄音）
    private let source: LiveTerms.Source
    private lazy var terms = LiveTerms(source)
    /// 定稿到哪裡（秒）
    private var settledThrough = 0.0
    /// 視窗最後一次聽的時候寫壞的（跳針、寫到一半停住）：這一段的字不完整，之後也不會再聽（design §147.10）
    private(set) var gaps: [ClosedRange<Double>] = []

    init(language: MeetingLanguage, terms: LiveTerms.Source = .init()) {
        self.language = language
        source = terms
    }

    /// volatile 是 nil：畫面上的字留著
    mutating func update(_ words: [TranscribedWord], request: LiveWindow.Request, truncated: Bool = false) -> (lines: [TranscribedSegment], volatile: String?) {
        if words.isEmpty && !request.closes { return ([], nil) }
        let fresh = Self.withoutLeftover(words.filter { ($0.start + $0.end) / 2 > settledThrough }, of: words)
        // 跳針或輸出被截斷：還會再聽就先不更新，最後一次就修剪
        let broken = QwenEngine.looksBad(fresh.map(\.text).joined(), truncated: truncated)
        if broken && !request.closes { return ([], nil) }
        if broken, settledThrough < request.end { gaps.append(max(settledThrough, request.start)...request.end) }
        var lines = Self.lines(fresh, periods: language == .en || language == .ko)
        var rest: [ArraySlice<TranscribedWord>] = []
        if !request.closes {
            let settled = request.interim ? 0 : lines.prefix { $0.last!.end <= request.end - Self.settle }.count
            rest = Array(lines[settled...])
            lines = Array(lines[..<settled])
        }
        if let last = lines.last?.last { settledThrough = last.end }
        if request.closes { settledThrough = max(settledThrough, request.end) }
        return (lines.compactMap { line in
            let text = display(line, trimming: broken)
            terms.hear(text)
            return text.isEmpty ? nil : TranscribedSegment(start: line.first!.start, end: line.last!.end, text: text, lowConfidence: broken)
        }, rest.map { display($0, trimming: false) }.joined(separator: language.profile.spaced || language == .ko ? " " : ""))   // 韓文也用空格分詞
    }

    private mutating func display(_ words: ArraySlice<TranscribedWord>, trimming: Bool) -> String {
        var text = Self.withoutLeadingMarks(words.map(\.text).joined())
        if trimming { text = QwenEngine.trimRepeats(text) }
        guard language.profile.transcription.traditional else { return text }
        return terms.apply(Self.withoutFillers(language.profile.fixScript(ChineseScript.toTaiwan(Self.tidyChinese(text)))))
    }

    /// 前一行已經定稿，剩下的標點
    private static func withoutLeadingMarks(_ text: String) -> String {
        String(text.drop { $0.isWhitespace || "，。？！、；：,.?!;:".contains($0) }).trimmingCharacters(in: .whitespacesAndNewlines)  // l10n-skip
    }

    /// 已經定稿的那句重聽時，最後一個字的時間會往後挪，變成單獨一行（「分。」）：前一個字不是句尾，剩下的又只有一個字，就是它
    private static func withoutLeftover(_ fresh: [TranscribedWord], of words: [TranscribedWord]) -> [TranscribedWord] {
        guard fresh.count < words.count, !fresh.isEmpty, !endsSentence(words[words.count - fresh.count - 1].text),
              let end = fresh.firstIndex(where: { endsSentence($0.text) }),
              fresh[...end].map(\.text).joined().filter({ $0.isLetter || $0.isNumber }).count <= 1 else { return fresh }
        return Array(fresh[(end + 1)...])
    }

    private static func endsSentence(_ text: String) -> Bool {
        "。？！?!".contains(text.trimmingCharacters(in: .whitespaces).last ?? " ")  // l10n-skip：句尾標點
    }

    /// 拿掉「呃」「嗯」，前後都有標點時留一個（有句尾的留句尾）；「呃逆」「嗯哼」是詞，留著
    static func withoutFillers(_ text: String) -> String {
        let chars = Array(text)
        var out: [Character] = [], afterFiller = false
        for (i, c) in chars.enumerated() {
            let next = i + 1 < chars.count ? chars[i + 1] : " "
            if (c == "呃" && next != "逆") || (c == "嗯" && next != "哼") {  // l10n-skip
                afterFiller = true
                continue
            }
            if afterFiller, let last = out.last, c == " " || c.isPunctuation, last == " " || last.isPunctuation {
                if c != " ", last == " " || (endsSentence(String(c)) && !endsSentence(String(last))) { out[out.count - 1] = c }
                continue
            }
            afterFiller = false
            out.append(c)
        }
        return withoutLeadingMarks(String(out))
    }

    /// 模型的標點兩種都會寫、中文字中間偶爾有空格：緊鄰中文字的半形標點換成全形，兩個中文字中間的空格拿掉
    static func tidyChinese(_ text: String) -> String {
        let chars = Array(text)
        func isChinese(_ i: Int) -> Bool {
            chars.indices.contains(i) && chars[i].unicodeScalars.first!.properties.isIdeographic
        }
        return String(chars.indices.compactMap { i -> Character? in
            if chars[i] == " " { return isChinese(i - 1) && isChinese(i + 1) ? nil : " " }
            guard isChinese(i - 1) || isChinese(i + 1) else { return chars[i] }
            return [",": "，", "?": "？", "!": "！", ":": "："][chars[i]] ?? chars[i]  // l10n-skip
        })
    }

    /// 半形句點是不是句尾（英文、韓文）：小數、縮寫、名字的縮寫、行首的編號不是
    private static func endsWithPeriod(_ words: [TranscribedWord], _ i: Int, lineStart: Int) -> Bool {
        let text = words[i].text
        guard text.trimmingCharacters(in: .whitespaces).last == "." else { return false }
        if i + 1 < words.count, text.last == ".", words[i + 1].text.first?.isWhitespace == false { return false }   // 「3.」「5」
        let word = (text.split(separator: " ").last ?? "").dropLast().lowercased()
        if word.contains(".") || (word.count == 1 && word.first!.isASCII && word.first!.isLetter && word != "i") { return false }
        if i == lineStart, !word.isEmpty, word.allSatisfy(\.isNumber) { return false }
        return !["mr", "mrs", "ms", "dr", "prof", "st", "vs", "jr", "sr", "approx", "dept", "fig"].contains(word)
    }

    /// 在句尾斷行；太長的在逗號、停頓最久的地方斷。periods：半形句點也是句尾（中文會議不算，沿用原本的斷法）
    static func lines(_ words: [TranscribedWord], periods: Bool = false) -> [ArraySlice<TranscribedWord>] {
        var result: [ArraySlice<TranscribedWord>] = []
        var start = words.startIndex
        for i in words.indices {
            let last = words[i].text.trimmingCharacters(in: .whitespaces).last ?? " "
            let length = words[i].end - words[start].start
            if endsSentence(words[i].text) || (periods && endsWithPeriod(words, i, lineStart: start)) || (length >= longLine && "，,；;".contains(last)) {  // l10n-skip：句中標點
                result.append(words[start...i])
                start = i + 1
            } else if length >= maxLine, i > start {
                // 避免在開頭或結尾的零碎時間誤差切成兩個字的碎片（只在中間找停頓最久的地方）
                let interior = (start..<i).filter { words[$0].end - words[start].start >= 3.0 && words[i].end - words[$0 + 1].start >= 2.0 }
                let candidates = interior.isEmpty ? Array(start..<i) : interior
                let gap = candidates.max { words[$0 + 1].start - words[$0].end < words[$1 + 1].start - words[$1].end }!
                result.append(words[start...gap])
                start = gap + 1
            }
        }
        if start < words.endIndex { result.append(words[start...]) }
        return result
    }
}
