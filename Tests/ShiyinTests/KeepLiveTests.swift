import XCTest
@testable import Shiyin

/// 錄完直接用即時逐字稿（design §147.10）：哪些會議可以、哪些段落留下來
@MainActor
final class KeepLiveTests: ShiyinTestCase {
    private func line(_ start: Double, _ end: Double, _ text: String, kind: String = "live") -> Segment {
        Segment(meetingId: 1, seq: 0, start: start, end: end, text: text, lowConfidence: false, speaker: nil, kind: kind)
    }

    func testLinesKept() {
        let lines = [line(0, 4, "第一句"), line(4, 6, "  "), line(6, 12, " 第二句 "), line(12, 20, "第三句")]
        let all = JobRunner.liveTranscript(lines, gaps: [], until: nil)?.lines
        XCTAssertEqual(all?.map(\.text), ["第一句", "第二句", "第三句"])
        XCTAssertEqual(all?.map(\.start), [0, 6, 12])
        // 自動停止的錄音：之後才開始的不要，跨過去的截短
        let cut = JobRunner.liveTranscript(lines, gaps: [], until: 10)?.lines
        XCTAssertEqual(cut?.map(\.text), ["第一句", "第二句"])
        XCTAssertEqual(cut?.last?.end, 10)
    }

    /// 沒有字、已經是正式逐字稿的：照舊正式轉錄
    func testNothingToKeep() {
        XCTAssertNil(JobRunner.liveTranscript([], gaps: [], until: nil))
        XCTAssertNil(JobRunner.liveTranscript([line(0, 1, " ")], gaps: [], until: nil))
        XCTAssertNil(JobRunner.liveTranscript([line(0, 1, "正式", kind: "final")], gaps: [], until: nil))
        XCTAssertNil(JobRunner.liveTranscript([line(20, 21, "太晚")], gaps: [], until: 10))
    }

    /// 要補聽的時段：照 until 截短；超過四分之一就整場正式轉錄
    func testGaps() {
        let lines = [line(0, 50, "前面"), line(50, 100, "後面")]
        XCTAssertEqual(JobRunner.liveTranscript(lines, gaps: [40...60, 95...120], until: 100)?.gaps, [40...60, 95...100])
        XCTAssertEqual(JobRunner.liveTranscript(lines, gaps: [110...120], until: 100)?.gaps, [])
        XCTAssertNil(JobRunner.liveTranscript(lines, gaps: [40...66], until: nil))
    }

    /// 錄音中換過會議語言：換之前整段補聽，之後的時段加上換的時候錄到幾秒。換得太晚就整場正式轉錄
    func testLanguageSwitchedWhileRecording() {
        XCTAssertEqual(Recorder.gaps([3...5], switchedAt: 0), [3...5])
        XCTAssertEqual(Recorder.gaps([], switchedAt: 80), [0...80])
        XCTAssertEqual(Recorder.gaps([3...5], switchedAt: 80), [0...80, 83...85])
        let lines = [line(17, 28, "用錯的語言"), line(96, 107, "換好了"), line(500, 518, "後面")]
        XCTAssertEqual(JobRunner.liveTranscript(lines, gaps: Recorder.gaps([], switchedAt: 80), until: nil)?.gaps, [0...80])
        XCTAssertNil(JobRunner.liveTranscript(lines, gaps: Recorder.gaps([], switchedAt: 300), until: nil))
    }

    /// 「直接用即時逐字稿」記在工作裡；取消之後按「重新轉錄」就不是了，原本的工作不多寫這一項
    func testUseLivePayload() throws {
        func decode(_ s: String?) throws -> TranscribePayload { try JSONDecoder().decode(TranscribePayload.self, from: Data((s ?? "{}").utf8)) }
        let payload = String(decoding: try JSONEncoder().encode(TranscribePayload(until: 60, useLive: true)), as: UTF8.self)
        XCTAssertEqual(try decode(payload).useLive, true)
        let again = try decode(TranscribePayload.retrying(payload, cancelled: true, languageChosen: false))
        XCTAssertNil(again.useLive)
        XCTAssertEqual(again.until, 60)
        XCTAssertEqual(try decode(TranscribePayload.retrying(payload, cancelled: false, languageChosen: false)).useLive, true)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(TranscribePayload(until: 60)), as: UTF8.self).contains("useLive"))
    }

    /// 取消轉錄不動即時逐字稿；正式的存好了才拿掉
    func testCancellingKeepsLiveLines() throws {
        let db = try makeDatabase(), id = try insertMeeting(db)
        try db.appendLiveSegment(id, start: 0, end: 2, text: "第一句")
        try db.enqueue(id, kind: .transcribe)
        _ = try db.cancelJobs(id)
        XCTAssertEqual(try db.latestJob(id)?.status, .cancelled)
        XCTAssertEqual(try db.segments(id, kind: "live").map(\.text), ["第一句"])
        XCTAssertTrue(try db.segments(id).isEmpty)
        let final = Segment(meetingId: id, seq: 0, start: 0, end: 2, text: "第一句", lowConfidence: false, speaker: nil, kind: "final")
        try db.saveTranscript(id, segments: [final], duration: 2, speakerCount: 0)
        XCTAssertTrue(try db.segments(id, kind: "live").isEmpty)
    }

    /// 補聽到的字換掉那一段的行，順序照時間；沒聽到就留著原本的
    func testFillingGap() {
        func s(_ start: Double, _ end: Double, _ text: String) -> TranscribedSegment {
            TranscribedSegment(start: start, end: end, text: text, lowConfidence: false)
        }
        let lines = [s(0, 10, "甲"), s(10, 14, "停住"), s(30, 40, "乙")]
        XCTAssertEqual(TranscriptionPipeline.fill(10...30, of: lines, with: [s(10, 20, "一"), s(20, 30, "二")]).map(\.text), ["甲", "一", "二", "乙"])
        let kept = TranscriptionPipeline.fill(10...30, of: lines, with: [])
        XCTAssertEqual(kept.map(\.text), ["甲", "停住", "乙"])
        XCTAssertEqual(kept.map(\.lowConfidence), [false, true, false])
    }

    /// 視窗最後一次寫到一半停住：從定稿到的地方到視窗結尾都要補聽；中間聽的不算（之後還會再聽）
    func testCutOffWindowIsAGap() {
        var captions = LiveCaptions(language: .zh)
        let words = [TranscribedWord(start: 1, end: 2, text: "今天"), TranscribedWord(start: 2, end: 3, text: "開會。")]
        _ = captions.update(words, request: .init(window: 0, start: 0, end: 20, closes: false), truncated: true)
        XCTAssertEqual(captions.gaps, [])
        _ = captions.update(words, request: .init(window: 0, start: 0, end: 25, closes: true), truncated: true)
        XCTAssertEqual(captions.gaps, [0...25])
        _ = captions.update([TranscribedWord(start: 26, end: 27, text: "好。")], request: .init(window: 1, start: 25, end: 50, closes: true))
        XCTAssertEqual(captions.gaps, [0...25])
    }

    /// 英文、韓文在句點斷行；小數、縮寫不斷
    func testPeriodsEndLines() {
        func w(_ texts: [String]) -> [TranscribedWord] {
            texts.enumerated().map { TranscribedWord(start: Double($0.offset), end: Double($0.offset) + 0.9, text: $0.element) }
        }
        func lines(_ texts: [String], periods: Bool = true) -> [String] {
            LiveCaptions.lines(w(texts), periods: periods).map { $0.map(\.text).joined().trimmingCharacters(in: .whitespaces) }
        }
        XCTAssertEqual(lines(["We ", "agreed. ", "Dr. ", "Lee ", "left."]), ["We agreed.", "Dr. Lee left."])
        XCTAssertEqual(lines(["Up ", "3.", "5 ", "at ", "U.S. ", "sites."]), ["Up 3.5 at U.S. sites."])
        XCTAssertEqual(lines(["예산입니다. ", "다음은."]), ["예산입니다.", "다음은."])
        XCTAssertEqual(lines(["We ", "agreed. ", "Next."], periods: false).count, 1)
    }

    /// 停頓前後分兩次聽的字接起來要有空格；中文不加
    func testSpaceBetweenTwoPasses() {
        func joined(_ first: String, _ second: String) -> String {
            var words = LiveWords()
            _ = words.join([TranscribedWord(start: 0, end: 1, text: first)], .init(window: 0, start: 0, end: 2, closes: false))
            return words.join([TranscribedWord(start: 2, end: 3, text: second)], .init(window: 0, start: 2, end: 4, closes: false, fromCut: true)).map(\.text).joined()
        }
        XCTAssertEqual(joined("Second,", "the"), "Second, the")
        XCTAssertEqual(joined("예정입니다.", "민수"), "예정입니다. 민수")
        XCTAssertEqual(joined("今天開會，", "先講預算"), "今天開會，先講預算")
        XCTAssertEqual(joined("決めました。", "次に"), "決めました。次に")
    }

    func testWhichMeetings() {
        func meeting(_ source: String, _ language: MeetingLanguage) -> Meeting {
            Meeting(meetingDate: "2026-12-25", sourceFilename: "測試", source: source, language: language.rawValue)
        }
        XCTAssertTrue(JobRunner.keepsLive(meeting("recording", .zh)))
        XCTAssertFalse(JobRunner.keepsLive(meeting("import", .zh)))
        XCTAssertTrue(JobRunner.keepsLive(meeting("recording", .ja)))
        XCTAssertFalse(JobRunner.keepsLive(meeting("recording", MeetingLanguage(rawValue: "yue")!)))
        UserDefaults.standard.set(false, forKey: AppSettings.keepLiveTranscriptKey)
        defer { UserDefaults.standard.removeObject(forKey: AppSettings.keepLiveTranscriptKey) }
        XCTAssertFalse(JobRunner.keepsLive(meeting("recording", .zh)))
    }
}
