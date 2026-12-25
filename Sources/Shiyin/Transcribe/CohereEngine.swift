import CTranscribe
import Foundation

/// Cohere Transcribe 2（transcribe.cpp，design §147.3、D291）：即時逐字稿用。一次聽最多 35 秒，回傳每個詞和它的時間。
/// 同一時間只能有一條執行緒在算（transcribe.cpp 0.x 的限制），由 `CohereLiveTranscriber` 的佇列保證
final class CohereEngine {
    enum Failure: LocalizedError {
        case load(String)
        case run(String)

        var errorDescription: String? {
            switch self {
            case .load(let reason): return String(localized: "載入模型失敗：\(reason)")
            case .run(let reason): return String(localized: "辨識失敗：\(reason)")
            }
        }
    }

    private let session: OpaquePointer

    init(modelPath: String) throws {
        // 先算進結束 app 時要等的 context（design §20.12）：載入模型期間 exit 也會在 ggml_metal 裡 abort
        WhisperContexts.opened()
        var session: OpaquePointer?
        let status = transcribe_open(modelPath, nil, nil, &session)
        guard status == TRANSCRIBE_OK, let session else {
            WhisperContexts.closed()
            throw Failure.load(String(cString: transcribe_status_string(Int32(status.rawValue))))
        }
        self.session = session
        transcribe_set_abort_callback(session, { _ in WhisperContexts.isTerminating }, nil)
    }

    deinit {
        transcribe_close(session)
        WhisperContexts.closed()
    }

    /// 聽一段 16 kHz 單聲道的聲音。詞的時間從這段的開頭算（秒）；結束 app、沒有說話時是空的。
    /// truncated：輸出到達上限或因重複被中止（已截斷）
    func transcribe(_ samples: ArraySlice<Float>, language: String) throws -> (words: [TranscribedWord], truncated: Bool) {
        guard !WhisperContexts.isTerminating, Double(samples.count) >= CaptureFormat.sampleRate / 2 else { return ([], false) }   // 太短的模型不收
        var params = transcribe_run_params()
        transcribe_run_params_init(&params)
        params.timestamps = TRANSCRIBE_TIMESTAMPS_WORD
        params.transcript_style = TRANSCRIBE_TRANSCRIPT_STYLE_VERBATIM
        let status = language.withCString { code in
            params.language = code
            return samples.withUnsafeBufferPointer { transcribe_run(session, $0.baseAddress, Int32($0.count), &params) }
        }
        if status == TRANSCRIBE_ERR_ABORTED || status == TRANSCRIBE_ERR_INPUT_TOO_SHORT { return ([], false) }
        // 寫到長度上限（多半是跳針）：前面寫出來的還是拿得到，由 LiveCaptions 修剪
        let truncated = status == TRANSCRIBE_ERR_OUTPUT_TRUNCATED || status == TRANSCRIBE_ERR_OUTPUT_REPETITION
        guard status == TRANSCRIBE_OK || truncated else {
            throw Failure.run(String(cString: transcribe_status_string(Int32(status.rawValue))))
        }
        let text = String(cString: transcribe_full_text(session))
        let words = (0..<transcribe_n_words(session)).compactMap { i -> TranscribedWord? in
            var word = transcribe_word()
            transcribe_word_init(&word)
            guard transcribe_get_word(session, i, &word) == TRANSCRIBE_OK, let text = word.text else { return nil }
            return TranscribedWord(start: Double(word.t0_ms) / 1000, end: Double(word.t1_ms) / 1000, text: String(cString: text))
        }
        return (Self.cover(text, with: words, duration: Double(samples.count) / CaptureFormat.sampleRate), truncated)
    }

    /// 詞的時間表沒有標點和空白，補回來：每個詞帶著到下一個詞之前的字，接起來就是整段文字。
    /// 排不出時間（模型的時間表是空的、對不上）時整段當成一個詞
    static func cover(_ text: String, with words: [TranscribedWord], duration: Double) -> [TranscribedWord] {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        var result: [TranscribedWord] = []
        var rest = text[...]
        var skippedChars = 0
        for word in words {
            let piece = word.text.trimmingCharacters(in: .whitespaces)
            guard !piece.isEmpty else { continue }
            let maxOffset = min(24 + skippedChars + piece.count, rest.count)
            let head = rest[..<rest.index(rest.startIndex, offsetBy: maxOffset)]
            guard let range = head.range(of: piece, options: .caseInsensitive) else {
                skippedChars += piece.count + 4
                continue
            }
            skippedChars = 0
            let before = rest[..<range.lowerBound]
            let matched = String(rest[range])
            if result.isEmpty {
                result.append(TranscribedWord(start: word.start, end: word.end, text: String(before) + matched))
            } else {
                result[result.count - 1].text += before
                result.append(TranscribedWord(start: word.start, end: word.end, text: matched))
            }
            rest = rest[range.upperBound...]
        }
        guard !result.isEmpty else { return [TranscribedWord(start: 0, end: duration, text: text)] }
        result[result.count - 1].text += rest
        return result
    }
}
