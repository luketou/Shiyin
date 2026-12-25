import CoreML
import Foundation
import Observation

/// 灰字在 Neural Engine 上跑的模型（design §145.9）：下載、驗證、編譯、刪除。
/// 一個資料夾 25 個檔，每個檔各自比對 SHA-256；一塊下載完就在這台 Mac 上編譯、刪掉原檔。全部好了才搬到正式的位置，所以那裡有就是完整的
@MainActor
@Observable
final class GrayModelStore {
    struct File: Sendable {
        let path: String
        let size: Int64
        let sha256: String
    }

    /// 一個 .mlpackage 的三個檔
    struct Package: Sendable {
        let name: String
        let files: [File]

        init(_ name: String, model: (Int64, String), weights: (Int64, String), manifest: String) {
            self.name = name
            let data = name + ".mlpackage/Data/com.apple.CoreML/"
            files = [File(path: name + ".mlpackage/Manifest.json", size: 617, sha256: manifest),
                     File(path: data + "model.mlmodel", size: model.0, sha256: model.1),
                     File(path: data + "weights/weight.bin", size: weights.0, sha256: weights.1)]
        }

        var size: Int64 { files.reduce(0) { $0 + $1.size } }
    }

    nonisolated static let name = String(localized: "Cohere Transcribe 2（Neural Engine，int8）")

    /// ultragtx 轉檔的 2b-int8，固定 commit
    nonisolated static let source = URL(string: "https://huggingface.co/ultragtx/cohere-transcribe-coreml-ane/resolve/e8ff9736a50af973b7e3526ac028992fc098ec8e/2b-int8/")!
    nonisolated static let packages = [
        Package("encoder_1200_p0of6", model: (348_707, "6b618a7b3af44af6cda0ef8de763cc983002088dd00e861e999bb7ce32b898c4"),
                weights: (334_174_016, "b995318faa7d8bfbdbb7a476a449de4669c55ac1768cbbe2f2bcf94e58e66488"),
                manifest: "dbadc19015338c91f712a5ad202f4f4656f59f862f2f5e7df3adadb3c0451ea4"),
        Package("encoder_1200_p1of6", model: (324_655, "d49235fa2b60a82e49cb68e53d2d62100468e78b0d231f5b8391b465fab6dc5d"),
                weights: (328_779_072, "232458f49a3cbf10e210168d96371f1b21ac1cd2769318b0d3350d6dc1ddae34"),
                manifest: "37ba67b4d7201d901180944bebdeb276e3d55ec69bb706cee5bb9a6ae1b19756"),
        Package("encoder_1200_p2of6", model: (324_817, "0a88e62eac1a062cc61f6b2688a60f5eaaa6bce7a2946851014049754c5d0192"),
                weights: (328_779_072, "fed1de3a15504072dccfc1d8d64ceadd8768439294afecc5bedb210324466df4"),
                manifest: "a05ae7992564ca4949ba1ffbe7f10fcc4903aa6c8bc2faa2b923a6214bf9f948"),
        Package("encoder_1200_p3of6", model: (324_817, "b775d96f86099983500a8ad413f4d660c493a4be51dc8a799231dbdef4cc3e8c"),
                weights: (328_779_072, "144231b147a0cade95ea433a678502ea900bd97a8562f34e7e80f96071613310"),
                manifest: "31b4390c607647f6b6f761c5256d4ddeb6b2530cdb3ca9366d11da868bbbd790"),
        Package("encoder_1200_p4of6", model: (324_817, "a1d5587138baaf3509e4e4f5a88da56090646ff392bf52c1de36730475cbb66c"),
                weights: (328_779_072, "8582143bff16abb5107156a443ea5e6c3b7190be14b13865e1408e693b650ba1"),
                manifest: "c797e8d7d45229b02699d187aba6d9181f8116d4c3725d03066c701c63fcfcfe"),
        Package("encoder_1200_p5of6", model: (370_588, "0167812ae582b21590170c266b3c604392303056c4487355aa9e0e35035a3b78"),
                weights: (346_912_384, "109c08fce1576a4df084d2b8c2decb8593e432b56df42687e66dc76dbd3dc7eb"),
                manifest: "cb8739772b23389eeebe5e0bd3bfbed987577ece484b1b64a2b781c11f3e20aa"),
        Package("decoder_q16_c128_f150", model: (284_501, "4abe91efafb15ef3f1ca3dab6b8aff08881f38e0b1fac9b4e4c56d4ac9673370"),
                weights: (134_846_976, "b30df3f851a4a78400a23e480062e8860d642f01d835e1b64d36ffe6bd253f2e"),
                manifest: "750103ac17a0e20b3bf532d6af4f5f8eca306080f76b11ab5d236d17c9bd3b7c"),
        Package("decoder_q1_c128_f150", model: (284_712, "a582f5944cba6d360c92c7912b1d53c9a1945b439d4b05e460848bf71c4561f7"),
                weights: (134_846_976, "b30df3f851a4a78400a23e480062e8860d642f01d835e1b64d36ffe6bd253f2e"),
                manifest: "a9faef9157021014b7b5ee7cc7c1c0b1425c888c0ee668d107c04dad06e17849"),
    ]
    nonisolated static let vocabulary = File(path: "vocab.json", size: 305_745, sha256: "6789f3c260661ac352b06d88c68430256bb85d9f0a9e09ae94f016dd9d36b455")
    nonisolated static let size = packages.reduce(vocabulary.size) { $0 + $1.size }

    nonisolated static var folder: URL { Paths.modelsDir.appendingPathComponent("cohere-transcribe-2.0-ane", isDirectory: true) }
    /// 下載到一半的放這裡：暫停、失敗、關掉 app 之後，做好的那幾塊不用重來
    nonisolated private static var partial: URL { Paths.modelsDir.appendingPathComponent(".cohere-transcribe-2.0-ane.download", isDirectory: true) }

    nonisolated static var isDownloaded: Bool { exists(folder.appendingPathComponent(vocabulary.path)) }

    private(set) var state: ModelStore.State = .missing
    /// 下載成功（false）或連不上（true）：設定頁提示改用鏡像
    @ObservationIgnored var onConnectivity: ((Bool) -> Void)?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var rate = DownloadRate()

    init() { refresh() }

    func refresh() {
        guard !state.isBusy else { return }
        if Self.isDownloaded { state = .installed } else if case .failed = state { return } else {
            state = Self.exists(Self.partial) ? .paused(received: Self.finished, total: Self.size) : .missing
        }
    }

    var speed: Double? {
        guard case .downloading = state else { return nil }
        return rate.bytesPerSecond(at: ProcessInfo.processInfo.systemUptime)
    }

    func start() {
        guard !state.isBusy, state != .installed else { return }
        try? Paths.ensureDirectories()
        rate = DownloadRate()
        state = .downloading(received: Self.finished, total: Self.size)
        let before = work
        work = Task {
            await before?.value   // 剛暫停或刪除的那一次先收完，不要兩個同時寫同一個資料夾
            await run()
        }
        log.info("model download started: cohere-ane source=\(AppSettings.modelSource.rawValue, privacy: .public)")
    }

    func pause() {
        guard state.isBusy else { return }
        work?.cancel()
        state = .paused(received: Self.finished, total: Self.size)
    }

    func delete() {
        let before = work
        before?.cancel()
        try? FileManager.default.removeItem(at: Self.folder)
        state = .missing
        work = Task {
            await before?.value
            try? FileManager.default.removeItem(at: Self.partial)
        }
    }

    /// 換了下載來源：下載中、失敗的從新的來源接著下載
    func sourceChanged() {
        if case .downloading = state { pause() } else if case .failed = state {} else { return }
        start()
    }

    private func run() async {
        do {
            try Task.checkCancellation()
            for package in Self.packages {
                let compiled = Self.partial.appendingPathComponent(package.name + ".mlmodelc", isDirectory: true)
                if Self.exists(compiled) { continue }
                for file in package.files { try await fetch(file) }
                state = .verifying
                try await Self.compile(Self.partial.appendingPathComponent(package.name + ".mlpackage", isDirectory: true), to: compiled)
                try Task.checkCancellation()
                state = .downloading(received: Self.finished, total: Self.size)
            }
            try await fetch(Self.vocabulary)
            try? FileManager.default.removeItem(at: Self.folder)
            try FileManager.default.moveItem(at: Self.partial, to: Self.folder)
            state = .installed
            onConnectivity?(false)
            log.info("model installed: cohere-ane")
        } catch {
            guard !Task.isCancelled else { return }   // 暫停、刪除：狀態已經改好了
            log.error("cohere-ane download failed: \(error.localizedDescription, privacy: .public)")
            onConnectivity?(ModelSource.isConnectivityError(error))
            state = .failed(error.localizedDescription)
        }
    }

    /// 下載一個檔、比對 SHA-256、放好；已經有的不重下載
    private func fetch(_ file: File) async throws {
        let place = Self.partial.appendingPathComponent(file.path)
        if Self.exists(place) { return }
        let done = Self.finished, probe = TaskProbe()
        let progress = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(300))
                guard let self, !Task.isCancelled, case .downloading = state else { return }   // 剛按了暫停
                let received = done + probe.received
                rate.record(received, at: ProcessInfo.processInfo.systemUptime)
                state = .downloading(received: received, total: Self.size)
            }
        }
        defer { progress.cancel() }
        let (temporary, response) = try await URLSession.shared.download(from: AppSettings.modelSource.url(Self.source.appendingPathComponent(file.path)), delegate: probe)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()
        let code = (response as? HTTPURLResponse)?.statusCode ?? 200
        guard code == 200 else { throw Failure.http(code) }
        guard try await Task.detached(priority: .utility, operation: { try ModelStore.sha256(temporary) }).value == file.sha256 else { throw Failure.checksum }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: temporary, to: place)
    }

    nonisolated private static func compile(_ package: URL, to place: URL) async throws {
        let compiled = try await MLModel.compileModel(at: package)
        try FileManager.default.moveItem(at: compiled, to: place)
        try? FileManager.default.removeItem(at: package)
    }

    /// 已經下載好的位元組：編譯好的整塊，加上還沒編譯的檔
    nonisolated private static var finished: Int64 {
        packages.reduce(exists(partial.appendingPathComponent(vocabulary.path)) ? vocabulary.size : 0) { sum, package in
            exists(partial.appendingPathComponent(package.name + ".mlmodelc")) ? sum + package.size
                : sum + package.files.filter { exists(partial.appendingPathComponent($0.path)) }.reduce(0) { $0 + $1.size }
        }
    }

    nonisolated private static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    enum Failure: LocalizedError {
        case http(Int), checksum

        var errorDescription: String? {
            switch self {
            case .http(let code): return String(localized: "下載失敗：伺服器回傳 HTTP \(code)，請稍後再試")
            case .checksum: return String(localized: "下載的模型檔驗證失敗（SHA-256 不符），請重新下載")
            }
        }
    }
}

/// `download(from:delegate:)` 不回報進度：拿到它的工作，自己讀收到多少
private final class TaskProbe: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    var received: Int64 { lock.withLock { task?.countOfBytesReceived ?? 0 } }
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) { lock.withLock { self.task = task } }
}
