#if DEBUG
import Foundation

/// 即時逐字稿的評估（design §145.5）：跟錄音時同一份程式（`LiveWindow` → `CohereEngine` → `LiveCaptions`），不等真實時間
enum LiveEval {
    /// liveeval <音檔> <輸出.tsv> [from=秒] [to=秒] [interval=秒] [interim=秒] [model=路徑] [lang=代碼]：每行「類別、開始、結束、文字」。
    /// final 是定稿的一行；shown 是每次更新後畫面上還會變的字；最後一行 done 是辨識幾次、花幾秒
    static func run(audio: String, output: String, options: [String: String]) async throws {
        let samples = try await AudioDecoder.decode(URL(fileURLWithPath: audio))
        let rate = AudioDecoder.sampleRate
        let from = options["from"].flatMap(Double.init) ?? 0
        let to = min(options["to"].flatMap(Double.init) ?? .infinity, Double(samples.count) / rate)
        let interval = options["interval"].flatMap(Double.init) ?? 0, interim = options["interim"].flatMap(Double.init) ?? .infinity
        guard let model = options["model"] ?? LiveEngine.cohereModel?.path else { throw WhisperError.modelMissing }
        let engine = try CohereEngine(modelPath: model)
        let language = MeetingLanguage(rawValue: options["lang"] ?? "zh") ?? .zh
        var window = LiveWindow(), captions = LiveCaptions(language: language), heard = LiveWords()
        var rows: [String] = [], decodes = 0, busy = 0.0
        func handle(_ requests: [LiveWindow.Request]) throws {
            for request in requests {
                let started = ProcessInfo.processInfo.systemUptime
                let part = samples[Int((from + request.start) * rate)..<Int((from + request.end) * rate)]
                let result = try engine.transcribe(part, language: language.rawValue)
                let words = result.words.map {
                    TranscribedWord(start: $0.start + request.start, end: $0.end + request.start, text: $0.text)
                }
                busy += ProcessInfo.processInfo.systemUptime - started
                decodes += 1
                let (lines, volatile) = captions.update(heard.join(words, request), request: request, truncated: result.truncated)
                func row(_ kind: String, _ start: Double, _ end: Double, _ text: String) {
                    rows.append("\(kind)\t\(String(format: "%.3f\t%.3f", from + start, from + end))\t\(text)")
                }
                for line in lines { row("final", line.start, line.end, line.text) }
                if let volatile, !volatile.isEmpty { row("shown", request.start, request.end, volatile) }
            }
        }
        var position = Int(from * rate)
        while position < Int(to * rate) {
            let next = min(position + Int(rate / 10), Int(to * rate))
            try handle(window.append(Array(samples[position..<next]), minInterval: interval, interim: interim))
            position = next
        }
        try handle(window.finish())
        rows.append(String(format: "done\t%.3f\t%.3f\t%d decodes %.1f s", from, to, decodes, busy))
        try (rows.joined(separator: "\n") + "\n").write(toFile: output, atomically: true, encoding: .utf8)
    }
}
#endif
