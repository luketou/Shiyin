import XCTest
@testable import Shiyin

/// 即時逐字稿的滑動視窗、定稿規則、引擎的選擇（design §145）
final class LiveWindowTests: ShiyinTestCase {
    /// 說話：1 kHz 的音，一個字 0.3 秒、字間 0.1 秒（一直不斷的音會被當成底噪）；安靜：很小的底噪
    private func sound(_ parts: [(speech: Bool, seconds: Double)]) -> [Float] {
        var out: [Float] = [], seed: UInt32 = 1
        for part in parts {
            for i in 0..<Int(part.seconds * 16_000) {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                let noise = (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.002
                out.append(noise + (part.speech && i % 6400 < 4800 ? 0.2 * sin(2 * .pi * 1000 * Float(i) / 16_000) : 0))
            }
        }
        return out
    }

    /// 一次送 0.1 秒，跟錄音時一樣
    private func requests(_ samples: [Float], interval: Double = 0, interim: Double = .infinity, finish: Bool = true) -> [LiveWindow.Request] {
        var window = LiveWindow(), out: [LiveWindow.Request] = []
        for start in stride(from: 0, to: samples.count, by: 1600) {
            out += window.append(Array(samples[start..<min(start + 1600, samples.count)]), minInterval: interval, interim: interim)
        }
        return finish ? out + window.finish() : out
    }

    func testPauseAsksForAnUpdateFromTheWindowStart() {
        let out = requests(sound([(false, 1), (true, 4), (false, 0.8), (true, 4), (false, 0.8), (true, 1)]))
        XCTAssertEqual(out.count, 3)
        XCTAssertEqual(Set(out.map(\.window)).count, 1)
        XCTAssertEqual(Set(out.map(\.start)).count, 1)
        XCTAssertEqual(out.map(\.closes), [false, false, true])
        XCTAssertEqual(out[0].end, 5.2, accuracy: 0.31)   // 停頓的中間
        XCTAssertTrue(out[0].end < out[1].end && out[1].end < out[2].end)
    }

    func testLongTalkClosesWindowsTheModelCanHearInOnePiece() {
        let out = requests(sound([(false, 1), (true, 120)]))
        let closed = out.filter(\.closes)
        XCTAssertGreaterThanOrEqual(closed.count, 4)
        for request in out { XCTAssertLessThanOrEqual(request.end - request.start, 35.01) }
        // 一個接一個，中間沒有漏掉
        for (a, b) in zip(closed, closed.dropFirst()) { XCTAssertEqual(a.end, b.start, accuracy: 0.001) }
        XCTAssertEqual(closed.last!.end, 121, accuracy: 0.11)
    }

    func testSilenceClosesTheWindowAndAsksNothingMore() {
        let out = requests(sound([(false, 1), (true, 5), (false, 30)]))
        XCTAssertEqual(out.filter(\.closes).count, 1)
        XCTAssertEqual(out.last?.closes, true)
        XCTAssertLessThan(out.last!.end, 7)
        XCTAssertEqual(requests(sound([(false, 30)])), [])
    }

    func testIntervalSkipsUpdatesButNeverTheLastOne() {
        let talk = sound([(false, 1)] + Array(repeating: [(true, 3.0), (false, 0.7)], count: 6).flatMap { $0 })
        let every = requests(talk), sparse = requests(talk, interval: 8)
        XCTAssertLessThan(sparse.count, every.count)
        XCTAssertEqual(sparse.filter(\.closes), every.filter(\.closes))
    }

    /// 中間先聽的只是多出來的：停頓、定稿的要求一個都沒變。只聽最後一段，前面的字上一次停頓都聽過
    func testInterimUpdatesDoNotChangeTheCuts() {
        for talk in [sound([(false, 1), (true, 60)]), sound([(false, 1), (true, 7), (false, 0.8), (true, 9), (false, 6), (true, 5)])] {
            let plain = requests(talk), early = requests(talk, interim: 3)
            XCTAssertEqual(early.filter { !$0.interim }, plain)
            XCTAssertGreaterThan(early.count, plain.count)
            for (i, request) in early.enumerated() where request.interim {
                let next = early[i...].first { !$0.interim }!
                XCTAssertEqual(request.window, next.window)
                XCTAssertFalse(request.closes)
                let heard = early[..<i].last { !$0.interim && $0.window == request.window }?.end ?? next.start
                XCTAssertEqual(request.keep, heard)
                XCTAssertEqual(request.start, max(next.start, min(heard, request.end - LiveWindow.tail)), accuracy: 0.001)
                XCTAssertLessThanOrEqual(request.end - request.start, LiveWindow.maxPiece + 3.01)
            }
        }
    }

    func testInterimUpdatesComeEveryFewSecondsOfTalk() {
        let ends = requests(sound([(false, 1), (true, 60)]), interim: 3, finish: false).map(\.end)
        for (a, b) in zip(ends, ends.dropFirst()) { XCTAssertLessThanOrEqual(b - a, 6.01) }
        XCTAssertLessThanOrEqual(ends[0], 4.5)
        // 安靜時不問
        XCTAssertEqual(requests(sound([(false, 30)]), interim: 3), [])
        XCTAssertLessThan(requests(sound([(false, 1), (true, 5), (false, 30)]), interim: 3).last!.end, 7)
    }

    func testNeededAudioMovesForward() {
        var window = LiveWindow()
        _ = window.append(sound([(false, 1), (true, 60)]), minInterval: 0)
        XCTAssertGreaterThan(window.neededFrom, 20)
    }

    func testLongSilenceAdvancesNeededFromAndResumesCleanly() {
        var window = LiveWindow(), out: [LiveWindow.Request] = []
        let silence = sound([(false, 600)])
        for start in stride(from: 0, to: silence.count, by: 1600) {
            out += window.append(Array(silence[start..<min(start + 1600, silence.count)]), minInterval: 0, interim: 3)
        }
        XCTAssertEqual(out, [])
        XCTAssertGreaterThan(window.neededFrom, 595)
        let resumed = sound([(true, 5), (false, 1)])
        for start in stride(from: 0, to: resumed.count, by: 1600) {
            out += window.append(Array(resumed[start..<min(start + 1600, resumed.count)]), minInterval: 0, interim: 3)
        }
        out += window.finish()
        XCTAssertFalse(out.isEmpty)
        XCTAssertGreaterThan(out[0].start, 595)
        for request in out { XCTAssertLessThanOrEqual(request.end - request.start, 35.01) }
    }

    /// 用電池：從頭重聽至少隔 8 秒，中間的停頓只聽最後一段，下一次從那個停頓接下去
    func testBatteryPausesInBetweenOnlyHearTheLastPart() {
        let talk = sound([(false, 1)] + Array(repeating: [(true, 3.0), (false, 0.7)], count: 8).flatMap { $0 })
        let plain = requests(talk, interval: 8), out = requests(talk, interval: 8, interim: 8)
        XCTAssertEqual(out.filter { !$0.interim }, plain)
        let early = out.filter(\.interim)
        XCTAssertGreaterThan(early.count, 1)
        for request in early { XCTAssertLessThanOrEqual(request.end - request.start, 6.01) }
        for (a, b) in zip(out, out.dropFirst()) where b.interim && a.window == b.window { XCTAssertEqual(b.keep, a.end) }
        // 模型在忙（interim 是 .infinity）就不多聽
        XCTAssertEqual(requests(talk, interval: 8).filter(\.interim), [])
    }

    /// 停頓就快到了：中間先不聽，等停頓那一次。停頓、定稿的要求不變
    func testInterimWaitsForAPauseThatIsAboutToCome() {
        // 第 3.7 秒停下來：間隔 4 秒到的時候已經安靜 0.2 秒以上
        let talk = sound([(false, 1), (true, 2.7), (false, 1.5), (true, 4)])
        let out = requests(talk, interim: 4)
        XCTAssertEqual(out.filter { !$0.interim }, requests(talk))
        XCTAssertFalse(out.first!.interim)
    }

    /// 沒有人看字幕（兩個間隔都是 .infinity）：只剩每個視窗最後一次，跟平常的一樣；又看得到時從還沒聽過的地方補聽
    func testNobodyWatchingOnlyHearsClosingPassesAndCatchesUp() {
        let talk = sound([(false, 1)] + Array(repeating: [(true, 3.0), (false, 0.7)], count: 12).flatMap { $0 })
        XCTAssertEqual(requests(talk, interval: .infinity), requests(talk).filter(\.closes))
        var window = LiveWindow(), caught: LiveWindow.Request?
        for start in stride(from: 0, to: 14 * 16_000, by: 1600) where caught == nil {
            let shown = start >= 12 * 16_000
            caught = window.append(Array(talk[start..<(start + 1600)]), minInterval: shown ? 8 : .infinity, interim: shown ? 4 : .infinity).first
        }
        XCTAssertEqual(caught?.start, requests(talk).first?.start)
        XCTAssertLessThan(caught?.end ?? 99, 13)
    }

    func testFinishHandlesShortAndSilentInput() {
        XCTAssertEqual(requests(sound([(false, 2)])), [])
        let short = requests(sound([(false, 0.5), (true, 1.2)]))
        XCTAssertEqual(short.count, 1)
        XCTAssertTrue(short[0].closes)
    }

    // MARK: 接上前面聽到的字

    func testLastPartIsJoinedToWhatWasHeardBefore() {
        var heard = LiveWords()
        let full = words("今天先講預算。")   // 0～3 秒
        XCTAssertEqual(heard.join(full, .init(window: 0, start: 0, end: 3, closes: false)).count, full.count)
        // 從 1 秒開始聽當前文：3 秒之前的用原來的
        func hear(_ text: String, end: Double, keep: Double = 3, window: Int = 0) -> String {
            heard.join(words(text, from: 1), .init(window: window, start: 1, end: end, closes: false, interim: true, keep: keep)).map(\.text).joined()
        }
        XCTAssertEqual(hear("線將玉蒜再講", end: 5), "今天先講預算。再講")
        // 停在一個字中間：最後那個字先不要
        XCTAssertEqual(hear("線將玉蒜再講十", end: 4.5), "今天先講預算。再講")
        // 下一次的取代上一次的，不會重複
        XCTAssertEqual(hear("線將玉蒜再將時程", end: 6), "今天先講預算。再將時程")
        // 停頓往後挪了：接在上一次的後面
        XCTAssertEqual(hear("線將玉蒜在這時程表", end: 6, keep: 4), "今天先講預算。再將時程表")
        // 新的視窗不接舊的
        XCTAssertEqual(hear("換人說話", end: 5, keep: 1, window: 1), "換人說話")
    }

    // MARK: 定稿

    /// 一個字 0.5 秒
    private func words(_ text: String, from: Double = 0) -> [TranscribedWord] {
        CohereEngine.cover(text, with: text.filter { !"，。, ".contains($0) }.enumerated().map {
            TranscribedWord(start: from + Double($0.offset) * 0.5, end: from + Double($0.offset) * 0.5 + 0.5, text: String($0.element))
        }, duration: 30)
    }

    func testOldSentencesSettleAndAreNotRepeated() {
        var captions = LiveCaptions(language: .zh)
        let first = captions.update(words("今天先講預算。再講時程"), request: .init(window: 0, start: 0, end: 16, closes: false))
        XCTAssertEqual(first.lines.map(\.text), ["今天先講預算。"])
        XCTAssertEqual(first.volatile, "再講時程")
        // 重聽時前面那句的字變了也不再出現；後面的照新的
        let second = captions.update(words("今天先講預選。再講十成的事。"), request: .init(window: 0, start: 0, end: 24, closes: true))
        XCTAssertEqual(second.lines.map(\.text), ["再講十成的事。"])
        XCTAssertEqual(second.volatile, "")
    }

    /// 中間先聽的不定稿，後面停頓的那次才定稿
    func testInterimResultsOnlyChangeTheVolatileText() {
        var captions = LiveCaptions(language: .zh)
        let early = captions.update(words("今天先講預算。再講"), request: .init(window: 0, start: 0, end: 16, closes: false, interim: true))
        XCTAssertEqual(early.lines.count, 0)
        XCTAssertEqual(early.volatile, "今天先講預算。再講")
        let paused = captions.update(words("今天先講預算。再講時程"), request: .init(window: 0, start: 0, end: 16, closes: false))
        XCTAssertEqual(paused.lines.map(\.text), ["今天先講預算。"])
    }

    func testRecentSentencesStayVolatile() {
        var captions = LiveCaptions(language: .zh)
        let out = captions.update(words("今天先講預算。"), request: .init(window: 0, start: 0, end: 4, closes: false))
        XCTAssertEqual(out.lines.count, 0)
        XCTAssertEqual(out.volatile, "今天先講預算。")
    }

    func testRunawayRepeatsKeepTheScreenThenGetTrimmed() {
        var captions = LiveCaptions(language: .zh)
        let loop = words(String(repeating: "對", count: 40))
        XCTAssertNil(captions.update(loop, request: .init(window: 0, start: 0, end: 21, closes: false)).volatile)
        let last = captions.update(loop, request: .init(window: 0, start: 0, end: 21, closes: true)).lines
        XCTAssertLessThan(last.map(\.text).joined().count, 15)
    }

    func testTruncatedOutputIsHeldBackUntilClose() {
        var captions = LiveCaptions(language: .zh)
        let sample = words("今天先講預算")
        XCTAssertNil(captions.update(sample, request: .init(window: 0, start: 0, end: 16, closes: false), truncated: true).volatile)
        let closed = captions.update(sample, request: .init(window: 0, start: 0, end: 16, closes: true), truncated: true)
        XCTAssertEqual(closed.lines.map(\.text), ["今天先講預算"])
        XCTAssertEqual(closed.lines.first?.lowConfidence, true)
    }

    func testMaxLineSplitAvoidsTinyLeadingStub() {
        // 16 秒沒標點，第 0.8 秒有個大間隔、第 8 秒有個次大間隔：不能把前面 2 個字單獨切掉
        var ws: [TranscribedWord] = [
            TranscribedWord(start: 0.4, end: 0.6, text: "玩"),
            TranscribedWord(start: 0.6, end: 0.8, text: "汽"),
        ]
        for k in 0..<28 {
            let t = 1.6 + Double(k) * 0.5 + (k >= 13 ? 0.5 : 0)
            ws.append(TranscribedWord(start: t, end: t + 0.45, text: "字"))
        }
        let lines = LiveCaptions.lines(ws)
        XCTAssertGreaterThanOrEqual(lines.count, 2)
        XCTAssertGreaterThan(lines[0].last!.end - lines[0].first!.start, 3.0)
    }

    func testEmptyUpdateKeepsVolatileAndLeadingPunctuationIsStripped() {
        var captions = LiveCaptions(language: .zh)
        XCTAssertNil(captions.update([], request: .init(window: 0, start: 0, end: 5, closes: false)).volatile)
        let out = captions.update([TranscribedWord(start: 1, end: 2, text: "； 下一句")], request: .init(window: 0, start: 0, end: 5, closes: true))
        XCTAssertEqual(out.lines.map(\.text), ["下一句"])
    }

    func testCoverKeepsPunctuationAndEveryCharacter() {
        let text = " 他有一些paper,他就。"
        let timed = ["他", "有", "一", "些", "p", "aper", "他", "就"].enumerated().map {
            TranscribedWord(start: Double($0.offset), end: Double($0.offset) + 1, text: $0.element)
        }
        XCTAssertEqual(CohereEngine.cover(text, with: timed, duration: 9).map(\.text).joined(), text)
        XCTAssertEqual(CohereEngine.cover("好。", with: [], duration: 2).map(\.end), [2])
        XCTAssertEqual(CohereEngine.cover("  ", with: [], duration: 2).count, 0)
        // 大小寫不同仍能對上，且不被後面更遠的完全符合蓋掉
        let mixed = CohereEngine.cover("OK 今天我們討論了這個問題，最後大家決定還是 ok 的", with: [
            TranscribedWord(start: 0, end: 1, text: "ok"),
            TranscribedWord(start: 1, end: 2, text: "今天"),
            TranscribedWord(start: 8, end: 9, text: "ok"),
        ], duration: 10)
        XCTAssertEqual(mixed.count, 3)
        XCTAssertEqual(mixed[0].start, 0)
        XCTAssertEqual(mixed[1].start, 1)
        XCTAssertEqual(mixed.map(\.text).joined(), "OK 今天我們討論了這個問題，最後大家決定還是 ok 的")
        // 中間有超過 24 字對不上的片段時，後面仍能重新對回時間戳
        let gap = CohereEngine.cover("開頭 https://example.com/very/long/url/path 結尾", with: [
            TranscribedWord(start: 0, end: 1, text: "開頭"),
            TranscribedWord(start: 1, end: 4, text: "some-completely-different-long-url-token"),
            TranscribedWord(start: 4, end: 5, text: "結尾"),
        ], duration: 5)
        XCTAssertEqual(gap.count, 2)
        XCTAssertEqual(gap[1].start, 4)
        XCTAssertEqual(gap.map(\.text).joined(), "開頭 https://example.com/very/long/url/path 結尾")
    }

    func testChinesePunctuationAndSpaces() {
        XCTAssertEqual(LiveCaptions.tidyChinese("好,用 PyTorch, ok? 對嗎?"), "好，用 PyTorch, ok? 對嗎？")
        XCTAssertEqual(LiveCaptions.tidyChinese("一些paper,它把 blade,beam 的條件 下"), "一些paper，它把 blade,beam 的條件下")
    }

    // MARK: 用哪個引擎

    func testCohereNeedsSettingLanguageAndModel() {
        XCTAssertEqual(LiveEngine.resolve(setting: .cohere, language: .zh, downloaded: true), .cohere)
        XCTAssertEqual(LiveEngine.resolve(setting: .cohere, language: .zh, downloaded: false), .system)
        for lang in MeetingLanguage.allCases where lang != .zh {
            XCTAssertEqual(LiveEngine.resolve(setting: .cohere, language: lang, downloaded: true), .system)
        }
        XCTAssertEqual(LiveEngine.resolve(setting: .system, language: .zh, downloaded: true), .system)
    }

    // MARK: 灰字用 Neural Engine（design §145.9）

    /// 灰字從聽得下的最早一次停頓開始聽；停頓的那次、講到一半的那次都一樣，定稿不受影響
    func testGrayPassesStartAtTheEarliestPauseWithinReach() {
        func run(_ reach: Double?) -> [LiveWindow.Request] {
            var window = LiveWindow(), all: [LiveWindow.Request] = []
            window.reach = reach
            let sound = self.sound((0..<5).flatMap { _ in [(speech: true, seconds: 4.0), (speech: false, seconds: 0.8)] } + [(speech: false, seconds: 3.0)])
            for i in stride(from: 0, to: sound.count, by: 1600) {
                all += window.append(Array(sound[i..<min(i + 1600, sound.count)]), minInterval: .infinity, interim: 2)
            }
            return all + window.finish()
        }
        let gpu = run(nil), gray = run(11.9)
        XCTAssertEqual(gpu.filter(\.closes), gray.filter(\.closes))
        XCTAssertEqual(gpu.map(\.end), gray.map(\.end))
        XCTAssertFalse(gpu.contains(where: \.fromCut))
        let cuts = Set(gray.filter(\.toCut).map(\.end))
        XCTAssertFalse(cuts.isEmpty)
        for request in gray where request.interim {
            XCTAssertTrue(request.fromCut)
            XCTAssertLessThanOrEqual(request.end - request.start, 11.9)
            XCTAssertTrue(request.start == gray[0].start || cuts.contains(request.start), "\(request)")
        }
        XCTAssertTrue(gray.contains { cuts.contains($0.start) })
    }

    /// 從一次停頓開始聽的，前面接聽到那裡為止的字，不看每個字的時間
    func testWordsFromAPauseFollowWhatWasHeardUpToIt() {
        func word(_ text: String, _ start: Double) -> TranscribedWord { .init(start: start, end: start + 1, text: text) }
        var words = LiveWords()
        _ = words.join([word("甲", 0), word("乙", 1)], .init(window: 0, start: 0, end: 5, closes: false, interim: true, fromCut: true, toCut: true))
        _ = words.join([word("甲", 0), word("乙", 1), word("丙", 5)], .init(window: 0, start: 0, end: 8, closes: false, interim: true, fromCut: true))
        let joined = words.join([word("丁", 5)], .init(window: 0, start: 5, end: 13, closes: false, interim: true, keep: 5, fromCut: true))
        XCTAssertEqual(joined.map(\.text), ["甲", "乙", "丁"])
    }

    func testGrayDraftKeepsWordsHeardTwiceOrUpToAPause() {
        let mark = { (token: Int) in token == 9 }   // 9 是標點
        var draft = CohereANEEngine.Draft()
        draft.move(window: 0, start: 0, isMark: mark)
        draft.heard([1, 2, 3], end: 2, toCut: false, isMark: mark)
        XCTAssertEqual(draft.fixed, 0)
        draft.heard([1, 2, 4, 5], end: 4, toCut: false, isMark: mark)
        XCTAssertEqual(draft.fixed, 2)
        draft.heard([1, 2, 4, 6, 9], end: 5, toCut: true, isMark: mark)
        XCTAssertEqual(draft.fixed, 4)
        draft.move(window: 0, start: 0, isMark: mark)
        XCTAssertEqual(draft.tokens, [1, 2, 4, 6, 9])
        // 從停頓開始聽：停頓後面的字留著，最後 3 個還可以改
        draft.heard([1, 2, 4, 6, 9, 11, 12, 13, 14, 15], end: 9, toCut: false, isMark: mark)
        draft.move(window: 0, start: 5, isMark: mark)
        XCTAssertEqual(draft.tokens, [11, 12, 13, 14, 15])
        XCTAssertEqual(draft.fixed, 2)
        // 新的視窗、沒聽過的開頭：從頭來
        draft.move(window: 0, start: 7, isMark: mark)
        XCTAssertEqual(draft.tokens, [])
        XCTAssertEqual(draft.fixed, 0)
    }

    func testGrayWordsShareTheTimeEvenly() {
        let words = CohereANEEngine.spread("用 PyTorch 跑，好。", over: 8)
        XCTAssertEqual(words.map(\.text), ["用 ", "PyTorch ", "跑，", "好。"])
        XCTAssertEqual(words.map(\.start), [0, 2, 4, 6])
        XCTAssertEqual(words.last?.end, 8)
        XCTAssertTrue(CohereANEEngine.spread("", over: 3).isEmpty)
    }

    /// 一直講沒停、模型又一直在忙：切點那次也要排著等，不然之後接不起來
    func testCutsAreHeardEvenWhenTheModelIsBusy() {
        func cuts(_ queues: Bool) -> [LiveWindow.Request] {
            var window = LiveWindow(), all: [LiveWindow.Request] = []
            window.reach = 11.9
            let sound = self.sound([(speech: true, seconds: 24.0)])
            for i in stride(from: 0, to: sound.count, by: 1600) {
                all += window.append(Array(sound[i..<min(i + 1600, sound.count)]), minInterval: .infinity, interim: .infinity, queuesCuts: queues)
            }
            return all.filter(\.toCut)
        }
        XCTAssertTrue(cuts(false).isEmpty)
        let heard = cuts(true)
        XCTAssertEqual(heard.count, 2)
        XCTAssertTrue(heard.allSatisfy(\.fromCut))
        XCTAssertEqual(heard.last?.start, heard.first?.end)
    }

    // MARK: 照講話的速度調整間隔

    private func piece(_ text: String) -> [TranscribedWord] { [TranscribedWord(start: 0, end: 10, text: text)] }

    func testPaceKeepsTheUsualIntervalForNormalSpeechAndShortensForFastSpeech() {
        var pace = LivePace()
        XCTAssertEqual(pace.interval(2), 2)   // 還不知道多快
        pace.heard(piece(String(repeating: "字", count: 30)), seconds: 10)
        XCTAssertEqual(pace.interval(2), 2)   // 每秒 3 個字：不縮短
        pace = LivePace()
        pace.heard(piece(String(repeating: "字", count: 60)), seconds: 10)
        XCTAssertEqual(pace.interval(2), LivePace.target / 6, accuracy: 0.001)
        for _ in 0..<5 { pace.heard(piece(String(repeating: "字", count: 200)), seconds: 10) }
        XCTAssertEqual(pace.interval(2), LivePace.shortest)   // 再快也有下限
        for _ in 0..<8 { pace.heard([], seconds: 10) }
        XCTAssertEqual(pace.interval(2), 2)   // 慢下來就恢復
    }

    func testPaceIgnoresShortPieces() {
        var pace = LivePace()
        pace.heard(piece(String(repeating: "字", count: 30)), seconds: 1)
        XCTAssertEqual(pace.rate, 0)
    }

    func testPaceCountsAnEnglishWordAsTwo() {
        XCTAssertEqual(LivePace.count("用 GPU 跑 model 2，好。"), 9)
    }
}
