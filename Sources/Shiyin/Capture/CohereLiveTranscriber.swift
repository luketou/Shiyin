import Foundation
import IOKit.ps

/// 用 Cohere Transcribe 2 做即時逐字稿（design §147.2）：聲音進 `LiveWindow` 算出要聽哪一段，一條背景佇列依序辨識，
/// `LiveCaptions` 把每次的結果分成定稿的行和還會變的字
@MainActor
final class CohereLiveTranscriber: LiveRecognizer {
    var onVolatile: ((String) -> Void)?
    var onFinal: ((Double, Double, String) -> Void)?
    var onEnded: ((Error?) -> Void)?
    let acceptsAudioWhileStarting = true
    private let listener: Listener
    private var finished = false
    /// 載入或辨識出過錯：之後的字都沒有（停止後收尾時出錯不會再叫 onEnded 的人）
    private(set) var failed = false
    /// 沒寫完整的時段（`LiveCaptions.gaps`）
    private(set) var gaps: [ClosedRange<Double>] = []

    init(language: MeetingLanguage, modelPath: String, terms: LiveTerms.Source) {
        listener = Listener(language: language, modelPath: modelPath, terms: terms)
    }

    deinit { listener.endInput() }

    /// 沒有人看得到字幕時設 false：只聽每個視窗最後一次，定稿照舊、沒有灰字（design §147.5）。看得到了馬上補聽
    var isShown: Bool {
        get { listener.isShown }
        set { listener.isShown = newValue }
    }

    nonisolated var feedHandler: ([Float]) -> Void {
        let listener = listener
        return { listener.feed($0) }
    }

    func start() async throws {
        listener.deliver = { [weak self] output in
            switch output {
            case .captions(let lines, let volatile, let gaps):
                self?.gaps = gaps
                for line in lines { self?.onFinal?(line.start, line.end, line.text) }
                if let volatile { self?.onVolatile?(volatile) }
            case .failed(let error):
                self?.failed = true
                self?.onEnded?(error)
            }
        }
        do { try await listener.load() } catch { failed = true; throw error }
    }

    func endInput() { listener.endInput() }

    func finish() async {
        let first = !finished
        finished = true
        listener.endInput()
        await listener.drained()
        #if DEBUG
        if first { DebugMetrics.bump("liveFinished") }
        #endif
    }
}

/// 收聲音、排辨識的工作。聲音和排隊的狀態用鎖保護；模型、字幕的狀態只在 worker 上用
private final class Listener: @unchecked Sendable {
    enum Output {
        case captions(lines: [TranscribedSegment], volatile: String?, gaps: [ClosedRange<Double>])
        case failed(Error)
    }

    /// 在主佇列上呼叫，順序跟辨識的順序一樣。load() 之前設好，之後不改
    var deliver: (@MainActor (Output) -> Void)?

    private let language: MeetingLanguage
    private let modelPath: String
    /// 每一場共用：停止後馬上又開始錄音時，上一場的收尾和這一場不會同時算（transcribe.cpp 0.x 不支援）
    private static let worker = DispatchQueue(label: "com.weiwei.shiyin.live-cohere", qos: .userInitiated)

    private let lock = NSLock()
    private var window = LiveWindow()
    private var pace = LivePace()
    private var audio: [Float] = []
    private var audioStart = 0          // audio[0] 是第幾個取樣
    private var waiting: [LiveWindow.Request] = []
    private var ended = false
    private var idle = false            // 模型載入好了、沒有在聽：可以中間先聽一次
    private var lastPowerCheck = 0.0    // 只在音訊寫檔執行緒讀寫，每 5 秒才問一次 IOKit
    private var cachedBattery = false
    private var shown = true

    var isShown: Bool {
        get { lock.withLock { shown } }
        set { lock.withLock { shown = newValue } }
    }

    // 只在 worker 上用
    private var engine: CohereEngine?
    /// 灰字用的（design §147.9）。nil：還沒載入好、沒有模型、或不能用了，灰字在 GPU 上跑
    private var gray: CohereANEEngine?
    private var slowGrays = 0
    private var captions: LiveCaptions
    private var heard = LiveWords()

    init(language: MeetingLanguage, modelPath: String, terms: LiveTerms.Source) {
        self.language = language
        self.modelPath = modelPath
        captions = LiveCaptions(language: language, terms: terms)
    }

    func load() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Self.worker.async { [self] in
                if WhisperContexts.isTerminating || lock.withLock({ ended && waiting.isEmpty }) {
                    continuation.resume()
                    return
                }
                continuation.resume(with: Result { engine = try CohereEngine(modelPath: modelPath) })
            }
        }
        // 載入期間送進來的先聽；已經停止了就聽完收掉
        Self.worker.async { [self] in work() }
        loadGray()
    }

    /// 第一次載入要等系統替 Neural Engine 編譯（約半分鐘），不擋字幕：還沒好之前灰字先在 GPU 上跑
    private func loadGray() {
        guard let folder = LiveEngine.grayModel else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                let gray = try CohereANEEngine(directory: folder)
                // 剛載入的前幾次特別慢：先空跑一次再換過去
                _ = try gray.transcribe([Float](repeating: 0, count: Int(CaptureFormat.sampleRate))[...], language: "zh", window: -1, start: 0, end: 1, toCut: false)
                Self.worker.async {
                    guard let self, self.engine != nil else { return }
                    self.gray = gray
                    self.lock.withLock { self.window.reach = CohereANEEngine.maxSeconds }
                    #if DEBUG
                    DispatchQueue.main.async { DebugMetrics.bump("liveGrayLoaded") }
                    #endif
                }
            } catch {
                log.error("live transcription: Neural Engine model failed to load: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Neural Engine 不能用了：這場之後的灰字都在 GPU 上跑
    private func dropGray(_ reason: String) {
        log.error("live transcription: gray text back to the GPU: \(reason, privacy: .public)")
        gray = nil
        lock.withLock { window.reach = nil }
        #if DEBUG
        DispatchQueue.main.async { DebugMetrics.bump("liveGrayDropped") }
        #endif
    }

    /// 灰字在 Neural Engine 上聽；不行就回傳 nil，改在 GPU 上聽
    private func hearGray(_ request: LiveWindow.Request, _ samples: [Float]) -> (words: [TranscribedWord], truncated: Bool)? {
        guard request.interim, request.end - request.start <= CohereANEEngine.maxSeconds, let gray else { return nil }
        let began = ProcessInfo.processInfo.systemUptime
        do {
            let result = try gray.transcribe(samples[...], language: language.rawValue, window: request.window,
                                             start: request.start, end: request.end, toCut: request.toCut)
            // 平常 0.2～0.4 秒。連續幾次都很慢，多半不是真的在 Neural Engine 上跑，反而更耗電
            let seconds = ProcessInfo.processInfo.systemUptime - began
            slowGrays = seconds > Self.slowGray ? slowGrays + 1 : 0
            lock.withLock { pace.heard(result.words, seconds: request.end - request.start) }
            if slowGrays >= 3 { dropGray("slow") }
            #if DEBUG
            DispatchQueue.main.async {
                DebugMetrics.bump("liveGrayPasses")
                DebugMetrics.timings["liveGray"] = seconds * 1000
                DebugMetrics.timings["liveGrayMax"] = max(DebugMetrics.timings["liveGrayMax"] ?? 0, seconds * 1000)
            }
            #endif
            return result
        } catch {
            dropGray(error.localizedDescription)
            return nil
        }
    }

    private static let slowGray = 1.5

    func feed(_ samples: [Float]) {
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastPowerCheck >= 5 {
            lastPowerCheck = now
            cachedBattery = Self.onBattery
        }
        let battery = cachedBattery
        let busy = lock.withLock { () -> Bool in
            guard !ended, !samples.isEmpty else { return false }
            audio += samples
            // 先算好再送：append 正在改 window，裡面不能再讀 window（會當掉）
            let interim = shown && idle && waiting.isEmpty ? interval(battery) : .infinity
            enqueue(window.append(samples, minInterval: battery || !shown ? .infinity : 0, interim: interim, queuesCuts: shown && window.reach != nil))
            let needed = Int(min(window.neededFrom, waiting.first?.start ?? .infinity) * CaptureFormat.sampleRate)
            // 丟掉用不到的聲音：積到 10 秒才搬一次
            if needed - audioStart > Int(CaptureFormat.sampleRate) * 10 {
                audio.removeFirst(needed - audioStart)
                audioStart = needed
            }
            return !waiting.isEmpty
        }
        if busy { Self.worker.async { [self] in work() } }
    }

    func endInput() {
        let first = lock.withLock { () -> Bool in
            guard !ended else { return false }
            ended = true
            enqueue(window.finish())
            return true
        }
        guard first else { return }
        Self.worker.async { [self] in work() }
    }

    /// 前面排的辨識都做完、結果都送到主佇列之後才回來
    func drained() async {
        await withCheckedContinuation { continuation in
            Self.worker.async { DispatchQueue.main.async { continuation.resume() } }
        }
    }

    /// 一直講沒停時，距離上一次幾秒先聽一次（design §147.5）
    private static let interim = 1.5, interimOnBattery = 2.0

    /// 灰字在 Neural Engine 上聽時，講得快就聽得勤一點；在 GPU 上聽一次比較耗電，不縮短。已經拿著鎖
    private func interval(_ battery: Bool) -> Double {
        let usual = battery ? Self.interimOnBattery : Self.interim
        return window.reach == nil ? usual : pace.interval(usual)
    }

    /// 用電池、低耗電模式時少聽幾次：停頓時只聽最後一段，視窗結束才從頭重聽一次（design §147.5）
    private static var onBattery: Bool {
        ProcessInfo.processInfo.isLowPowerModeEnabled || IOPSGetTimeRemainingEstimate() != kIOPSTimeRemainingUnlimited
    }

    /// 同一個視窗還沒開始聽的舊要求換成新的（新的涵蓋舊的）。已經拿著鎖
    private func enqueue(_ requests: [LiveWindow.Request]) {
        for request in requests {
            if let last = waiting.last, last.window == request.window { waiting.removeLast() }
            waiting.append(request)
        }
    }

    /// 照順序聽排好的每一段。不會再有聲音、都聽完了就把模型放掉
    private func work() {
        while let engine, let (request, samples) = next() {
            do {
                let result = try hearGray(request, samples) ?? engine.transcribe(samples[...], language: language.rawValue)
                let words = result.words.map {
                    TranscribedWord(start: $0.start + request.start, end: $0.end + request.start, text: $0.text)
                }
                let (lines, volatile) = captions.update(heard.join(words, request), request: request, truncated: result.truncated)
                send(.captions(lines: lines, volatile: volatile, gaps: captions.gaps))
            } catch {
                log.error("live transcription (cohere) failed: \(error.localizedDescription, privacy: .public)")
                lock.withLock { ended = true; waiting = [] }
                self.engine = nil
                gray = nil
                send(.failed(error))
            }
        }
        if lock.withLock({ ended && waiting.isEmpty }) { engine = nil; gray = nil }
    }

    private func next() -> (LiveWindow.Request, [Float])? {
        lock.withLock {
            guard !waiting.isEmpty else { idle = true; return nil }
            idle = false
            let request = waiting.removeFirst()
            let rate = CaptureFormat.sampleRate
            let from = max(0, Int(request.start * rate) - audioStart), to = min(audio.count, Int(request.end * rate) - audioStart)
            var samples = from < to ? Array(audio[from..<to]) : []
            // 視窗剛結束又說一個字就停止：不到半秒模型不收，後面補安靜
            let shortest = Int(rate / 2)
            if request.closes, !samples.isEmpty, samples.count < shortest { samples += [Float](repeating: 0, count: shortest - samples.count) }
            return (request, samples)
        }
    }

    private func send(_ output: Output) {
        let deliver = deliver
        DispatchQueue.main.async { MainActor.assumeIsolated { deliver?(output) } }
    }
}
