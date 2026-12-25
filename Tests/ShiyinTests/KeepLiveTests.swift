import XCTest
@testable import Shiyin

/// 錄完直接用即時逐字稿（design §145.10）：哪些會議可以、哪些段落留下來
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
