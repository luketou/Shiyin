import CoreML
import FluidAudio
import Foundation

/// Cohere Transcribe 2 在 Neural Engine 上跑（Core ML，design §145.9）：即時逐字稿的灰字用，比 GPU 省電。一次最多聽 `maxSeconds`。
/// 編碼器分成 6 塊依序跑；解碼器一次核對上次寫過的 16 個字，不一樣的地方才一個一個寫。
/// 模型和做法來自 ultragtx/cohere-transcribe-coreml-ane（Apache-2.0）。同一時間只能有一條執行緒用
final class CohereANEEngine {
    /// 編碼器一次處理 12 秒，不管聽多長都一樣久
    static let maxSeconds = 11.9
    /// 停掉前最多寫幾個字：每秒 8 個，再加 12 個
    private static let tokensPerSecond = 8.0, spareTokens = 12
    private static let melFrames = 1200, encoderFrames = 150, melBins = 128
    private static let slots = 128, batch = 16, kvHeads = 4, headDim = 128
    private static let end = 3, masked = Float16(-1e4)

    enum Failure: Error { case model, output }

    private let encoder: [MLModel]
    private let verifier: MLModel, writer: MLModel
    private let layers: Int
    private let mel = CohereMelSpectrogram()
    private let pieces: [Int: String]
    private let ids: [String: Int]
    private var draft = Draft()

    init(directory: URL) throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        func load(_ name: String) throws -> MLModel {
            try MLModel(contentsOf: directory.appendingPathComponent(name + ".mlmodelc"), configuration: configuration)
        }
        encoder = try (0..<6).map { try load("encoder_1200_p\($0)of6") }
        verifier = try load("decoder_q16_c128_f150")
        writer = try load("decoder_q1_c128_f150")
        layers = verifier.modelDescription.inputDescriptionsByName.keys.count { $0.hasPrefix("k_cache_") }
        let vocabulary = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: directory.appendingPathComponent("vocab.json")))
        pieces = Dictionary(uniqueKeysWithValues: vocabulary.compactMap { key, piece in Int(key).map { ($0, piece) } })
        ids = Dictionary(pieces.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
        guard layers > 0, !pieces.isEmpty else { throw Failure.model }
    }

    /// 聽一段 16 kHz 單聲道的聲音。模型不給時間：每個詞照字數平均分配。
    /// 同一個視窗（window）裡，上次寫的字當草稿；連續兩次一樣、或聽到停頓為止的字固定下來，灰字才不會一直改；聽錯的等定稿改正
    func transcribe(_ samples: ArraySlice<Float>, language: String, window: Int, start: Double, end: Double, toCut: Bool) throws -> (words: [TranscribedWord], truncated: Bool) {
        let seconds = Double(samples.count) / CaptureFormat.sampleRate
        guard seconds >= 0.5, let code = ids["<|\(language)|>"] else { return ([], false) }
        let prompt = [13764, 7, 4, 5, 221, code]   // ▁ startofcontext startoftranscript pnc verbatim 語言
        let limit = min(Int(seconds * Self.tokensPerSecond) + Self.spareTokens, Self.slots - prompt.count - 1)
        let (cross, frames) = try autoreleasepool { try encode(Array(samples.prefix(Int(Self.maxSeconds * CaptureFormat.sampleRate)))) }
        draft.move(window: window, start: start) { text([$0]).allSatisfy { !$0.isLetter && !$0.isNumber } }
        let tokens = try decode(cross: cross, frames: frames, prompt: prompt, guess: draft.tokens, fixed: draft.fixed, limit: limit)
        draft.heard(tokens, end: end, toCut: toCut) { text([$0]).allSatisfy { !$0.isLetter && !$0.isNumber } }
        // 跳針或寫到上限的不能當草稿：固定下來的話，之後每次都壞
        let written = text(tokens)
        if QwenEngine.looksBad(written, truncated: tokens.count >= limit) { draft = Draft() }
        var words = Self.spread(written, over: seconds)
        if !toCut, words.count > 1 { words.removeLast() }   // 聲音停在一個字中間，最後那個字多半是猜的
        return (words, tokens.count >= limit)
    }

    /// 同一個視窗上一次寫的字
    struct Draft {
        /// 換了開頭重聽時，接過來的最後幾個字還可以改
        private static let loose = 3
        private(set) var tokens: [Int] = []
        /// 前幾個字不再改：連續兩次都一樣，或已經聽到停頓
        private(set) var fixed = 0
        private var window: Int?, start = 0.0
        /// 從這個開頭聽到每個地方為止時寫的字
        private var heardTo: [Double: [Int]] = [:]

        /// 這次從哪裡開始聽。開頭往後移到一次停頓時，停頓之後的字留著當草稿；接不上就從頭來
        mutating func move(window: Int, start: Double, isMark: (Int) -> Bool) {
            guard window != self.window || start != self.start else { return }
            var before = window == self.window ? heardTo[start] : nil
            while let last = before?.last, isMark(last) { before!.removeLast() }
            if let before, tokens.starts(with: before) {
                let rest = tokens[before.count...].drop(while: isMark)
                (tokens, fixed) = (Array(rest), max(rest.count - Self.loose, fixed - (tokens.count - rest.count)))
            } else {
                (tokens, fixed) = ([], 0)
            }
            (self.window, self.start, heardTo) = (window, start, [:])
        }

        mutating func heard(_ new: [Int], end: Double, toCut: Bool, isMark: (Int) -> Bool) {
            fixed = max(fixed, zip(tokens, new).prefix { $0 == $1 }.count)
            tokens = new
            fixed = min(fixed, new.count)
            if toCut { fixed = max(fixed, new.count - new.reversed().prefix(while: isMark).count) }
            heardTo[end] = new
        }
    }

    // MARK: 編碼器

    private func encode(_ samples: [Float]) throws -> (cross: [MLMultiArray], frames: Int) {
        let output = mel.compute(audio: samples)
        let count = min(Self.melFrames, output.validFrames, output.mel.first?.count ?? 0)
        let features = try MLMultiArray(shape: [1, Self.melFrames as NSNumber, Self.melBins as NSNumber], dataType: .float32)
        features.withUnsafeMutableBufferPointer(ofType: Float.self) { target, _ in
            target.update(repeating: 0)
            for bin in 0..<Self.melBins { for frame in 0..<count { target[frame * Self.melBins + bin] = output.mel[bin][frame] } }
        }
        let length = try MLMultiArray(shape: [1], dataType: .int32)
        length[0] = count as NSNumber
        var input: [String: Any] = ["input_features": features, "feature_length": length]
        var result: MLFeatureProvider?
        for part in encoder {
            let next = try part.prediction(from: MLDictionaryFeatureProvider(dictionary: input))
            if let hidden = next.featureValue(for: "hidden_out")?.multiArrayValue { input = ["hidden": hidden, "feature_length": length] }
            result = next
        }
        let cross = try (0..<layers).flatMap { layer in
            try ["k", "v"].map { kind in
                guard let value = result?.featureValue(for: "cross_\(kind)_\(layer)")?.multiArrayValue else { throw Failure.output }
                return value
            }
        }
        return (cross, (0..<3).reduce(count) { frames, _ in (frames - 1) / 2 + 1 })
    }

    // MARK: 解碼器

    private func decode(cross: [MLMultiArray], frames: Int, prompt: [Int], guess: [Int], fixed: Int, limit: Int) throws -> [Int] {
        var cache = try (0..<(2 * layers)).map { _ in
            try Self.zeros([1, Self.kvHeads, Self.slots, Self.headDim])
        }
        let crossMask = try Self.zeros([1, 1, 1, Self.encoderFrames])
        crossMask.withUnsafeMutableBufferPointer(ofType: Float16.self) { mask, _ in
            for frame in frames..<Self.encoderFrames { mask[frame] = Self.masked }
        }
        var used = 0

        /// 從第 used 格開始餵 tokens，回傳每一格的下一個字；accept 決定留幾格
        func step(_ tokens: [Int], accept: ([Int]) -> Int) throws -> [Int] {
            try autoreleasepool {
                let width = tokens.count == 1 ? 1 : Self.batch
                let input = try MLMultiArray(shape: [1, width as NSNumber], dataType: .int32)
                let position = try MLMultiArray(shape: [1, width as NSNumber], dataType: .int32)
                for i in 0..<width {
                    input[i] = (i < tokens.count ? tokens[i] : 0) as NSNumber
                    position[i] = (used + i) as NSNumber
                }
                let columns = Self.slots + width
                let mask = try Self.zeros([1, 1, width, columns])
                mask.withUnsafeMutableBufferPointer(ofType: Float16.self) { mask, _ in
                    for row in 0..<width {
                        for column in 0..<columns where !(column < used || (column >= Self.slots && column <= Self.slots + row)) {
                            mask[row * columns + column] = Self.masked
                        }
                    }
                }
                var features: [String: Any] = ["input_ids": input, "position_ids": position, "self_mask": mask, "cross_mask": crossMask]
                for layer in 0..<layers {
                    features["cross_k_\(layer)"] = cross[2 * layer]
                    features["cross_v_\(layer)"] = cross[2 * layer + 1]
                    features["k_cache_\(layer)"] = cache[2 * layer]
                    features["v_cache_\(layer)"] = cache[2 * layer + 1]
                }
                let output = try (width == 1 ? writer : verifier).prediction(from: MLDictionaryFeatureProvider(dictionary: features))
                guard let token = output.featureValue(for: "token")?.multiArrayValue else { throw Failure.output }
                let next = (0..<tokens.count).map { token[$0].intValue }
                guard next.allSatisfy(pieces.keys.contains) else { throw Failure.output }
                let kept = accept(next)
                for layer in 0..<layers {
                    for (offset, kind) in ["k", "v"].enumerated() {
                        guard let new = output.featureValue(for: "new_\(kind)_\(layer)")?.multiArrayValue else { throw Failure.output }
                        Self.copy(new, count: kept, into: cache[2 * layer + offset], at: used)
                    }
                }
                used += kept
                return Array(next.prefix(kept))
            }
        }

        let sequence = prompt + guess.prefix(limit)
        let settled = min(prompt.count + fixed, sequence.count)   // 到這裡為止不核對
        var written: [Int] = [], next = Self.end, fed = 0
        while fed < sequence.count {
            let chunk = Array(sequence[fed..<min(fed + Self.batch, sequence.count)])
            // 只有一個字時補一格，走一次核對 16 個的那條路
            let answers = try step(chunk.count == 1 ? chunk + [0] : chunk) { next in
                for i in chunk.indices where fed + i + 1 >= settled {
                    if fed + i + 1 >= sequence.count || next[i] != sequence[fed + i + 1] { return i + 1 }
                }
                return chunk.count
            }
            fed += answers.count
            next = answers[answers.count - 1]
            if fed == sequence.count || (fed >= settled && next != sequence[fed]) { break }
        }
        written = Array(sequence[prompt.count..<max(prompt.count, fed)])
        while next != Self.end, written.count < limit, used < Self.slots {
            written.append(next)
            next = try step([next]) { _ in 1 }[0]
        }
        return written
    }

    private static func zeros(_ shape: [Int]) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape.map { $0 as NSNumber }, dataType: .float16)
        array.withUnsafeMutableBufferPointer(ofType: Float16.self) { buffer, _ in buffer.update(repeating: 0) }
        return array
    }

    /// 把新算好的前 count 格抄到快取的第 position 格。Core ML 給的陣列每列後面可能有空隙，照它的間距抄
    private static func copy(_ new: MLMultiArray, count: Int, into cache: MLMultiArray, at position: Int) {
        new.withUnsafeBufferPointer(ofType: Float16.self) { source in
            cache.withUnsafeMutableBufferPointer(ofType: Float16.self) { target, targetStrides in
                let strides = new.strides.map(\.intValue)
                for head in 0..<kvHeads {
                    for row in 0..<count {
                        let from = source.baseAddress! + head * strides[1] + row * strides[2]
                        (target.baseAddress! + head * targetStrides[1] + (position + row) * targetStrides[2]).update(from: from, count: headDim)
                    }
                }
            }
        }
    }

    // MARK: 文字

    private func text(_ tokens: [Int]) -> String {
        var bytes: [UInt8] = []
        for token in tokens {
            guard let piece = pieces[token], !(piece.hasPrefix("<|") && piece.hasSuffix("|>")) else { continue }
            if piece.count == 6, piece.hasPrefix("<0x"), let byte = UInt8(piece.dropFirst(3).prefix(2), radix: 16) {
                bytes.append(byte)
            } else {
                bytes += piece.replacingOccurrences(of: "\u{2581}", with: " ").utf8
            }
        }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    /// 切成一個漢字或假名、一個英文詞（標點和空白跟著前一個），時間照個數平均分配
    static func spread(_ text: String, over seconds: Double) -> [TranscribedWord] {
        var units: [String] = [], latin = false
        for character in text {
            let isLatin = character.isASCII && (character.isLetter || character.isNumber)
            if character.isLetter || character.isNumber, !(isLatin && latin) || units.isEmpty {
                units.append(String(character))
            } else if units.isEmpty {
                units = [String(character)]
            } else {
                units[units.count - 1].append(character)
            }
            latin = isLatin
        }
        let length = seconds / Double(max(1, units.count))
        return units.enumerated().map { TranscribedWord(start: Double($0) * length, end: Double($0 + 1) * length, text: $1) }
    }
}
