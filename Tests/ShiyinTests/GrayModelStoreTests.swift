import XCTest
@testable import Shiyin

/// 灰字的 Neural Engine 模型（design §145.9）：檔案清單
final class GrayModelStoreTests: ShiyinTestCase {
    func testFileListMatchesWhatTheEngineLoads() {
        let names = Set(GrayModelStore.packages.map(\.name))
        XCTAssertEqual(names, Set((0..<6).map { "encoder_1200_p\($0)of6" } + ["decoder_q16_c128_f150", "decoder_q1_c128_f150"]))
        let files = GrayModelStore.packages.flatMap(\.files) + [GrayModelStore.vocabulary]
        XCTAssertEqual(files.count, 25)
        XCTAssertEqual(Set(files.map(\.path)).count, files.count)
        XCTAssertTrue(files.allSatisfy { $0.sha256.count == 64 && $0.size > 0 })
        XCTAssertEqual(GrayModelStore.size, 2_268_794_935)
    }

    func testMirrorKeepsThePinnedPath() {
        let file = GrayModelStore.source.appendingPathComponent(GrayModelStore.packages[0].files[2].path)
        XCTAssertEqual(ModelSource.hfMirror.url(file).absoluteString,
                       "https://hf-mirror.com/ultragtx/cohere-transcribe-coreml-ane/resolve/e8ff9736a50af973b7e3526ac028992fc098ec8e/2b-int8/encoder_1200_p0of6.mlpackage/Data/com.apple.CoreML/weights/weight.bin")
    }
}
