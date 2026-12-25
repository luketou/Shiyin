import Foundation

/// 目前有幾個 whisper、llama、transcribe.cpp 的 context 還沒釋放（轉錄、語言偵測、即時逐字稿）。結束 app 時要等它歸零：
/// whisper.cpp 還在 GPU 上算的時候 exit，靜態解構會在 ggml_metal_device_free 裡 abort（design §20.12）
enum WhisperContexts {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var count = 0

    static func opened() { lock.withLock { count += 1 } }
    static func closed() { lock.withLock { count -= 1 } }
    static var active: Int { lock.withLock { count } }

    /// 正在結束 app：即時逐字稿不等這一次聽完，馬上停（正式轉錄由 JobRunner 取消）
    nonisolated(unsafe) private static var terminating = false
    static var isTerminating: Bool { lock.withLock { terminating } }
    static func terminate() { lock.withLock { terminating = true } }
}
