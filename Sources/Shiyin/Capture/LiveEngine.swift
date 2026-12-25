import Foundation

/// 即時逐字稿用哪個引擎（R175、design §147.4、D291）。設定存 rawValue
enum LiveEngine: String {
    case system, cohere

    /// 這場錄音實際用哪個：選了 Cohere、會議語言可以用、模型下載好了才用它，其他用 macOS 內建
    static func current(for language: MeetingLanguage) -> LiveEngine {
        resolve(setting: AppSettings.liveEngine, language: language, downloaded: cohereModel != nil)
    }

    static func resolve(setting: LiveEngine, language: MeetingLanguage, downloaded: Bool) -> LiveEngine {
        setting == .cohere && downloaded && cohereLanguages.contains(language) ? .cohere : .system
    }

    /// 模型會的語言都用。中文在會議錄音上評估過；其他是實驗性的，只在公開錄音上比過（design §147.11）。模型不會廣東話
    static let cohereLanguages: Set<MeetingLanguage> = [.zh, .en, .ja, .ko]

    /// 用這台 Mac 的會議微調過的模型（design §147.6）：有這個檔就先用它。自己放進去的，不下載、不在模型清單裡刪
    static var tunedModel: URL { Paths.modelsDir.appendingPathComponent("cohere-transcribe-2.0-tuned.gguf") }

    static var cohereModel: URL? {
        if FileManager.default.fileExists(atPath: tunedModel.path) { return tunedModel }
        return ModelStore.isDownloaded(.cohere) ? ModelStore.path(.cohere) : nil
    }

    /// 灰字用 Neural Engine 跑的模型（design §147.9）：下載好才用，沒有就都在 GPU 上跑
    static var grayModel: URL? { GrayModelStore.isDownloaded ? GrayModelStore.folder : nil }
}

/// 一個即時辨識：macOS 內建（`LiveTranscriber`）或 Cohere Transcribe 2（`CohereLiveTranscriber`）
@MainActor
protocol LiveRecognizer: AnyObject {
    /// 還會變的文字；空字串是都定稿了
    var onVolatile: ((String) -> Void)? { get set }
    /// 定稿的一行：開始、結束（秒，從第一個送進來的取樣算）、文字
    var onFinal: ((Double, Double, String) -> Void)? { get set }
    /// 辨識自己中斷了，不是呼叫的人 finish() 的：之後不會再有字
    var onEnded: ((Error?) -> Void)? { get set }
    /// 送 16 kHz 單聲道的聲音，可以從寫檔的執行緒呼叫
    nonisolated var feedHandler: ([Float]) -> Void { get }
    /// start() 還沒回來就可以送聲音，會先留著、準備好再補聽
    var acceptsAudioWhileStarting: Bool { get }
    func start() async throws
    /// 不再有聲音了。馬上回來；結束 app 時主佇列不會再執行別的工作，靠這個讓模型自己收掉
    func endInput()
    /// 聽完剩下的、送出最後幾行才回來
    func finish() async
}
