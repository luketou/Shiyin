import Foundation

/// 即時逐字稿的滑動視窗（design §145.2、D281）：每次停頓（或講了 10 秒）從視窗開頭重聽到現在，最近的字幕跟著改正；
/// 視窗滿 25 秒、或安靜下來就定稿，下一句開新的視窗。一直講沒停時中間先聽最後幾秒，字早一點出現（不切段、不定稿）。
/// 只算要聽哪一段，不碰模型
struct LiveWindow {
    /// 要辨識的一段（秒，從第一個送進來的取樣算）。closes：這個視窗到這裡為止，結果就是定稿。
    /// interim：還沒到停頓、中間先聽最後一段，結果只更新還會變的字；keep 之前的字用前面幾次聽到的（`LiveWords`）
    struct Request: Equatable {
        var window: Int
        var start: Double
        var end: Double
        var closes: Bool
        var interim = false
        var keep = 0.0
        /// 從視窗開頭或一次停頓開始聽：前面接聽到那裡為止的字，不看每個字的時間
        var fromCut = false
        /// 聽到一次停頓為止（不是講到一半）：最後一個字是完整的
        var toCut = false
    }

    /// 一段話至少這麼長才切；停頓這麼久就切；講這麼久沒停也切（切在最後 3 秒最安靜的地方）
    static let minPiece = 3.0, pause = 0.5, maxPiece = 10.0
    /// 視窗滿這麼長就定稿。加上最長的一段是 35 秒，模型一次最多聽這麼長（再長它會自己切開）
    static let windowSeconds = 25.0
    /// 中間先聽時至少聽最後這麼長：太短的話沒有前文，容易聽錯
    static let tail = 5.0
    /// 安靜了這麼久、再安靜一下就是停頓：中間先不聽，等停頓那一次一起聽（省一次，灰字最多晚 0.3 秒）
    static let breath = 0.2

    private var detector = SpeechFrames()
    private var pieceStart = 0      // 音框的編號
    private var speechFrames = 0
    private var quietRun = 0
    private var window: (id: Int, start: Int, end: Int, requested: Int?, heard: Int)?
    private var cuts: [Int] = []    // 這個視窗聽過的停頓
    private var nextWindow = 0
    private var lastAsked = 0       // 上一次要求聽到哪一格（停頓的、中間先聽的都算）
    private var newSpeech = 0       // 那之後有聲音的格數

    /// 中間先聽的一次最多聽這麼長：從聽得下的最早一次停頓開始聽，不用每個字的時間也接得起來（Neural Engine，design §145.9）。
    /// nil：從最後 `tail` 秒開始聽（GPU，聽越短越省電）
    var reach: Double?

    /// 送進 16 kHz 單聲道的聲音。minInterval：同一個視窗兩次停頓至少隔幾秒才從視窗開頭重聽（用電池時少聽幾次），
    /// 還沒到的停頓、模型又閒著時只聽最後一段。
    /// interim：距離上一次幾秒就先聽一次，不等停頓；.infinity 是不要（模型還在忙，下一格再問）
    /// queuesCuts：模型在忙時，停頓的那一次也排著等。從停頓開始聽的（`reach`）要有每個停頓聽到為止的字，漏掉一個就接不起來
    mutating func append(_ samples: [Float], minInterval: @autoclosure () -> Double, interim: @autoclosure () -> Double = .infinity, queuesCuts: Bool = false) -> [Request] {
        var requests: [Request] = []
        let first = detector.isSpeech.count
        detector.append(samples)
        for i in first..<detector.isSpeech.count { step(i, minInterval: minInterval, interim: interim, queuesCuts: queuesCuts, into: &requests) }
        if requests.isEmpty, let request = early(interim) { requests.append(request) }
        return requests
    }

    /// 錄音停了：剩下的聲音聽完、定稿
    mutating func finish() -> [Request] {
        let end = detector.isSpeech.count
        if speechFrames >= SpeechFrames.minSpeech { extend(to: end) }
        pieceStart = end
        speechFrames = 0
        return close().map { [$0] } ?? []
    }

    /// 還會用到的聲音從哪裡開始（秒）：更早的可以丟掉
    var neededFrom: Double { Self.seconds(min(window?.start ?? pieceStart, pieceStart)) }

    /// 中間先聽一次最後一段。不動切段的狀態，之後的停頓、定稿跟沒聽這次一樣
    private mutating func early(_ interval: () -> Double) -> Request? {
        let now = detector.isSpeech.count
        guard newSpeech >= SpeechFrames.minSpeech, speechFrames >= SpeechFrames.minSpeech else { return nil }
        if Self.seconds(quietRun) >= Self.breath, Self.seconds(now - pieceStart) >= Self.minPiece - Self.pause { return nil }
        let interval = interval()
        // 安靜了一陣子才開口：至少講了間隔的一半再聽，不然只聽到一兩個字
        guard Self.seconds(now - max(lastAsked, window?.start ?? pieceStart)) >= interval, Self.seconds(newSpeech) * 2 >= interval else { return nil }
        lastAsked = now
        newSpeech = 0
        return last(to: now)
    }

    /// 最後一段：從上一次停頓聽到的地方（至少最後 `tail` 秒，不早於視窗開頭）聽到 end
    private func last(to end: Int) -> Request {
        let heard = window?.heard ?? pieceStart
        if let reach, let start = ([window?.start ?? pieceStart] + cuts).first(where: { Self.seconds(end - $0) <= reach }) {
            return Request(window: window?.id ?? nextWindow, start: Self.seconds(start), end: Self.seconds(end),
                           closes: false, interim: true, keep: Self.seconds(start), fromCut: true)
        }
        let start = max(reach.map { end - Int($0 * SpeechFrames.perSecond) } ?? 0, window?.start ?? pieceStart, min(heard, end - Int(Self.tail * SpeechFrames.perSecond)))
        return Request(window: window?.id ?? nextWindow, start: Self.seconds(start), end: Self.seconds(end),
                       closes: false, interim: true, keep: Self.seconds(heard))
    }

    private mutating func step(_ i: Int, minInterval: () -> Double, interim: () -> Double, queuesCuts: Bool, into requests: inout [Request]) {
        if detector.isSpeech[i] { quietRun = 0; speechFrames += 1; newSpeech += 1 } else { quietRun += 1 }
        let length = Self.seconds(i + 1 - pieceStart)
        let cut: Int
        if length >= Self.minPiece, Self.seconds(quietRun) >= Self.pause {
            cut = i + 1 - quietRun / 2
        } else if length >= Self.maxPiece {
            cut = detector.quietest(from: i - 30, through: i)
        } else {
            return
        }
        let nextStart: Int
        if speechFrames >= SpeechFrames.minSpeech {
            extend(to: cut)
            nextStart = cut
            let length = Self.seconds(window!.end - window!.start)
            if length >= Self.windowSeconds {
                if let request = close() { requests.append(request) }
            } else {
                if Self.seconds(i + 1 - (window!.requested ?? window!.start)) >= minInterval() {
                    window!.requested = i + 1
                    window!.heard = cut
                    requests.append(Request(window: window!.id, start: Self.seconds(window!.start), end: Self.seconds(cut), closes: false))
                    cuts.append(cut)
                } else if queuesCuts || interim().isFinite {
                    var request = last(to: cut)
                    request.toCut = true
                    requests.append(request)
                    window!.heard = cut
                    cuts.append(cut)
                }
            }
        } else {
            if let request = close() { requests.append(request) }   // 安靜下來了
            // 連續安靜時 pieceStart 不能留在 silence/2（不然會 O(N²) 且留住大量音訊）
            nextStart = max(cut, i + 1 - Int(Self.pause * SpeechFrames.perSecond))
        }
        pieceStart = nextStart
        speechFrames = detector.isSpeech[nextStart..<(i + 1)].count { $0 }
        if requests.last?.end == Self.seconds(cut) || window == nil { (lastAsked, newSpeech) = (nextStart, speechFrames) }
    }

    private mutating func extend(to end: Int) {
        if window == nil {
            window = (nextWindow, pieceStart, end, nil, pieceStart)
            nextWindow += 1
        }
        window!.end = end
    }

    private mutating func close() -> Request? {
        defer { window = nil; cuts = [] }
        return window.map { Request(window: $0.id, start: Self.seconds($0.start), end: Self.seconds($0.end), closes: true) }
    }

    private static func seconds(_ frames: Int) -> Double { Double(frames) / SpeechFrames.perSecond }
}

/// 照講話的速度決定隔幾秒先聽一次（design §145.9）：每次大約多出一樣多的字，講得快就聽得勤
struct LivePace {
    /// 每次大約多出幾個字（英文一個詞算 2 個）
    static let target = 9.0
    /// 再快也至少隔這麼久：更短的話灰字一直改，也更耗電
    static let shortest = 1.0

    /// 每秒幾個字，最近幾次的平均。0：還不知道
    private(set) var rate = 0.0

    /// 剛聽完的一段：太短的不準，不算
    mutating func heard(_ words: [TranscribedWord], seconds: Double) {
        guard seconds >= 4 else { return }
        let now = Double(Self.count(words.map(\.text).joined(separator: " "))) / seconds
        rate = rate == 0 ? now : (rate + now) / 2
    }

    /// 平常隔 `usual` 秒，講得快時縮短
    func interval(_ usual: Double) -> Double { rate > 0 ? min(usual, max(Self.shortest, Self.target / rate)) : usual }

    static func count(_ text: String) -> Int {
        var count = 0, inWord = false
        for c in text {
            let latin = c.isASCII && (c.isLetter || c.isNumber)
            if latin { if !inWord { count += 2 } } else if c.isLetter { count += 1 }
            inWord = latin
        }
        return count
    }
}

/// 中間先聽的只有最後幾秒：前面接上同一個視窗前面幾次聽到的字，變成整個視窗的字
struct LiveWords {
    /// 中間先聽的聲音停在一個字中間時，最後那個字多半是錯的：離結尾這麼近的先不要
    static let cutOff = 0.1

    private var window: Int?
    private var heard: [TranscribedWord] = []
    /// 每次聽到停頓為止時整個視窗的字：之後從那個停頓開始聽，前面就接這些
    private var atCut: [Double: [TranscribedWord]] = [:]

    mutating func join(_ words: [TranscribedWord], _ request: LiveWindow.Request) -> [TranscribedWord] {
        var words = words
        if window != request.window { atCut = [:] }
        if request.fromCut, let before = atCut[request.start] {
            words = Self.spaced(before, words)
        } else if request.interim {
            if words.count > 1, words.last!.end > request.end - Self.cutOff { words.removeLast() }
            let before = window == request.window ? heard.filter { ($0.start + $0.end) / 2 < request.keep } : []
            words = Self.spaced(before, words.filter { ($0.start + $0.end) / 2 >= request.keep })
        }
        (window, heard) = (request.window, words)
        atCut[request.end] = words
        return words
    }

    /// 接起來的地方補空格：每次聽到的字頭尾沒有空格，英文、韓文直接接會黏在一起（「Second,the」）。中文、日文不用
    private static func spaced(_ before: [TranscribedWord], _ after: [TranscribedWord]) -> [TranscribedWord] {
        guard let last = before.last?.text, let first = after.first?.text.first, usesSpaces(first),
              let mark = last.last, usesSpaces(mark) || ",.?!;:%)".contains(mark),
              let letter = last.last(where: { $0.isLetter || $0.isNumber }), usesSpaces(letter) else { return before + after }
        var before = before
        before[before.count - 1].text += " "
        return before + after
    }

    private static func usesSpaces(_ character: Character) -> Bool {
        guard character.isLetter || character.isNumber, let scalar = character.unicodeScalars.first?.value else { return false }
        return scalar < 0x250 || (0xAC00...0xD7A3).contains(scalar)   // 拉丁字母、數字、韓文
    }
}

/// 每 0.1 秒有沒有人在說話：說話頻段（150～3800 Hz）的音量比底噪高 3 dB。底噪是最近 30 秒第 10 百分位。
/// 不用 Silero：遠距收音的會議它預設只留 20% 的字，這個留 99.5%（D281）
struct SpeechFrames {
    static let perSecond = 10.0
    /// 一段話至少幾格有聲音才算有人說話
    static let minSpeech = 3
    private static let hop = 1600
    private static let above: Float = 3

    private(set) var isSpeech: [Bool] = []
    private var db: [Float] = []
    private var filter = BandPass()
    private var pending: [Float] = []

    mutating func append(_ samples: [Float]) {
        pending += samples
        var offset = 0
        while pending.count - offset >= Self.hop {
            var sum = 0.0
            for i in offset..<(offset + Self.hop) {
                let y = filter.step(Double(pending[i]))
                sum += y * y
            }
            offset += Self.hop
            db.append(Float(20 * log10((sum / Double(Self.hop)).squareRoot() + 1e-7)))
            isSpeech.append(db[db.count - 1] > floor() + Self.above)
        }
        pending.removeFirst(offset)
    }

    /// 最近 30 秒的第 10 百分位（線性內插，同 numpy）
    private func floor() -> Float {
        let recent = db.suffix(301).sorted()
        let position = Double(recent.count - 1) * 0.1
        let low = Int(position), high = min(low + 1, recent.count - 1)
        return recent[low] + (recent[high] - recent[low]) * Float(position - Double(low))
    }

    /// 3 格平均最安靜的地方，回傳它後面的分界
    func quietest(from: Int, through: Int) -> Int {
        var best = from + 1, bestLevel = Float.infinity
        for i in (from + 1)..<through {
            let level = db[i - 1] + db[i] + db[i + 1]
            if level < bestLevel { bestLevel = level; best = i }
        }
        return best + 1
    }
}

/// 150～3800 Hz 四階 Butterworth 帶通（16 kHz），係數同 scipy 的 butter(4, [150, 3800], 'bp', output='sos')
private struct BandPass {
    private static let sections: [(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double)] = [
        (0.07049444039913075, 0.1409888807982615, 0.07049444039913075, -0.12763992368250648, 0.4700198561086357),
        (1.0, 2.0, 1.0, -0.140794564919694, 0.04964039938051594),
        (1.0, -2.0, 1.0, -1.9544805093823383, 0.9579339989733531),
        (1.0, -2.0, 1.0, -1.8886545225698972, 0.8923275528708621),
    ]
    private var state = [(Double, Double)](repeating: (0, 0), count: 4)

    mutating func step(_ x: Double) -> Double {
        var x = x
        for (i, s) in Self.sections.enumerated() {
            let y = s.b0 * x + state[i].0
            state[i] = (s.b1 * x - s.a1 * y + state[i].1, s.b2 * x - s.a2 * y)
            x = y
        }
        return x
    }
}
