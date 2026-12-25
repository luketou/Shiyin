import XCTest
@testable import Shiyin

/// 即時逐字稿的專有名詞、填充詞、一個字的碎片（design §145.8）。例子都是編的
final class LiveTermsTests: ShiyinTestCase {
    private func terms(_ glossary: [String] = [], _ corrections: [(String, String, Int)] = []) -> LiveTerms {
        LiveTerms(.init(glossary: glossary, corrections: corrections.flatMap { pair in Array(repeating: (original: pair.0, suggestion: pair.1), count: pair.2) }))
    }

    // MARK: 英文

    func testEnglishSpellingFollowsTheGlossary() {
        let t = terms(["PyTorch", "ResNet", "GPT-4", "dropout"])
        XCTAssertEqual(t.apply("先用 py torch 跑 Res Net，再看pytorch的結果"), "先用 PyTorch 跑 ResNet，再看PyTorch的結果")
        XCTAssertEqual(t.apply("gpt 4 比較慢"), "GPT-4 比較慢")
        // 只差大小寫、詞彙表寫小寫的：句首大寫不動
        XCTAssertEqual(t.apply("Dropout 設 0.1"), "Dropout 設 0.1")
    }

    func testEnglishNearMissesAreFixedButRealWordsAndPluralsAreNot() {
        let t = terms(["FastAPI", "gradient", "tokenizer", "tensor"])
        XCTAssertEqual(t.apply("用 FastAPE 寫"), "用 FastAPI 寫")
        XCTAssertEqual(t.apply("tokenizar 的輸出"), "tokenizer 的輸出")
        for text in ["三個 tokenizers", "the censor", "gradient A 跟 gradient B", "a gradient", "is gradient", "FastAPI 2 和 FastAPI 3", "we can do it"] {
            XCTAssertEqual(t.apply(text), text)
        }
    }

    func testSeveralSpellingsOfOneTermAreAllLeftAlone() {
        let t = terms(["Wi-Fi", "WiFi"])
        XCTAssertEqual(t.apply("Wi-Fi 就是 WiFi"), "Wi-Fi 就是 WiFi")
    }

    func testLearnedEnglishPairNeedsContextWhenItIsAWord() {
        var t = terms([], [("cash", "cache", 3), ("grediant", "gradient", 1), ("tree", "trie", 1)])
        XCTAssertEqual(t.apply("grediant 的大小"), "gradient 的大小")
        XCTAssertEqual(t.apply("第一個 cash"), "第一個 cash")
        t.hear("每個 cache 都看")
        t.hear("trie 的 cache，trie")
        XCTAssertEqual(t.apply("第一個 cash"), "第一個 cache")
        XCTAssertEqual(t.apply("cash-out"), "cash-out")
        XCTAssertEqual(t.apply("tree 的高度"), "tree 的高度")   // 只改過一次的普通詞不換
    }

    // MARK: 中文

    func testChineseSoundAlikeThatIsNotAWord() {
        let t = terms(["濾波", "傅立葉轉換"])
        XCTAssertEqual(t.apply("先做綠波再加起來"), "先做濾波再加起來")
        XCTAssertEqual(t.apply("再做複利葉轉換"), "再做傅立葉轉換")
        XCTAssertEqual(t.apply("濾波和傅立葉轉換"), "濾波和傅立葉轉換")
    }

    func testOrdinaryChineseWordNeedsTheTermToBeSettledTwice() {
        var t = terms(["梯度"])
        XCTAssertEqual(t.apply("平均的剃度"), "平均的剃度")
        t.hear("梯度的分布")
        XCTAssertEqual(t.apply("平均的剃度"), "平均的剃度")
        t.hear("梯度集中")
        XCTAssertEqual(t.apply("平均的剃度"), "平均的梯度")
    }

    func testOneOffCorrectionsOfOrdinaryWordsTeachNothing() {
        let t = terms([], [("天氣", "電器", 1), ("海洋", "太陽", 1)])
        XCTAssertTrue(t.isEmpty)
        XCTAssertEqual(t.apply("天氣和海洋"), "天氣和海洋")
    }

    /// 讀音差一點的，不能跨過「是」「的」這種字
    func testSoundMatchDoesNotCrossFunctionWords() {
        let t = terms(["特徵值"])
        XCTAssertEqual(t.apply("這種特徵是可以的"), "這種特徵是可以的")
    }

    /// 幾個普通的詞接在一起，要改過三次才當成聽錯
    func testPhraseOfOrdinaryWordsNeedsRepeatedCorrections() {
        XCTAssertEqual(terms([], [("bad size", "batch size", 1)]).apply("可以 bad size 這個"), "可以 bad size 這個")
        XCTAssertEqual(terms([], [("bad size", "batch size", 3)]).apply("可以 bad size 這個"), "可以 batch size 這個")
    }

    func testRepeatedCorrectionsTeachTheTermAndItsSoundAlikes() {
        let t = terms([], [("濾坡", "濾波", 3)])
        XCTAssertEqual(t.apply("看綠波的結果"), "看濾波的結果")
    }

    func testSameInputSameOutput() {
        let pairs = [("甲", "JSON", 2), ("jsn", "json", 2), ("jsn", "JSON", 2)]
        let first = terms(["梯度", "損失函數", "擬合"], pairs).apply("jsn 和 JSON")
        for _ in 0..<20 { XCTAssertEqual(terms(["梯度", "損失函數", "擬合"], pairs).apply("jsn 和 JSON"), first) }
    }

    func testFastEnoughForEveryUpdate() {
        let t = terms((0..<30).map { "Term\($0)x" } + ["傅立葉轉換", "損失函數", "梯度"], [("grediant", "gradient", 2)])
        let text = String(repeating: "那我們看不同的複利葉轉換的結果，用 fast api 跟 grediant 算。", count: 8)
        _ = t.apply(text)
        let start = ProcessInfo.processInfo.systemUptime
        for _ in 0..<10 { _ = t.apply(text) }
        XCTAssertLessThan((ProcessInfo.processInfo.systemUptime - start) / 10, 0.3)   // 正式版約 0.004；DEBUG 沒有最佳化、機器忙時放寬
    }

    // MARK: 字幕

    /// 一個字 0.5 秒
    private func words(_ text: String, from: Double = 0) -> [TranscribedWord] {
        CohereEngine.cover(text, with: text.filter { !"，。, ".contains($0) }.enumerated().map {
            TranscribedWord(start: from + Double($0.offset) * 0.5, end: from + Double($0.offset) * 0.5 + 0.5, text: String($0.element))
        }, duration: 30)
    }

    func testGreyTextAndSettledTextGetTheSameReplacement() {
        var captions = LiveCaptions(language: .zh, terms: .init(glossary: ["濾波"]))
        let grey = captions.update(words("先做綠波。再相加"), request: .init(window: 0, start: 0, end: 5, closes: false, interim: true))
        XCTAssertEqual(grey.volatile, "先做濾波。再相加")
        let settled = captions.update(words("先做綠波。再相加"), request: .init(window: 0, start: 0, end: 15, closes: false))
        XCTAssertEqual(settled.lines.map(\.text), ["先做濾波。"])
        XCTAssertEqual(settled.lines[0].start, 0)
        XCTAssertEqual(settled.lines[0].end, 2)
    }

    func testFillersAreHidden() {
        XCTAssertEqual(LiveCaptions.withoutFillers("那呃，我們呃先看，呃，結果。"), "那，我們先看，結果。")
        XCTAssertEqual(LiveCaptions.withoutFillers("呃，好，嗯。下一個"), "好。下一個")
        XCTAssertEqual(LiveCaptions.withoutFillers("用 呃 model 跑"), "用 model 跑")
        XCTAssertEqual(LiveCaptions.withoutFillers("嗯嗯。"), "")
        XCTAssertEqual(LiveCaptions.withoutFillers("他一直呃逆，嗯哼"), "他一直呃逆，嗯哼")
        var captions = LiveCaptions(language: .zh)
        XCTAssertEqual(captions.update(words("嗯。好的。"), request: .init(window: 0, start: 0, end: 5, closes: true)).lines.map(\.text), ["好的。"])
    }

    /// 重聽時最後一個字的時間往後挪：不能變成單獨一行。真的只講一個字的照樣留
    func testLastCharacterOfASettledSentenceDoesNotComeBack() {
        var captions = LiveCaptions(language: .zh)
        XCTAssertEqual(captions.update(words("我們看十分。"), request: .init(window: 0, start: 0, end: 16, closes: false)).lines.count, 1)
        var again = words("我們看十分。對。後面")
        for i in 4..<again.count { again[i].start += 0.4; again[i].end += 0.4 }
        XCTAssertEqual(captions.update(again, request: .init(window: 0, start: 0, end: 18, closes: true)).lines.map(\.text), ["對。", "後面"])
    }

    /// 「只有」「只是」的「只」前面剛好是「這、有」時，不能當成一隻的「隻」
    func testOnlyIsNotTheMeasureWord() {
        XCTAssertEqual(ChineseScript.toTaiwan("这只有两个"), "這只有兩個")
        XCTAssertEqual(ChineseScript.toTaiwan("所有只是参考"), "所有只是參考")
        XCTAssertEqual(ChineseScript.toTaiwan("这只猫很小"), "這隻貓很小")
    }
}
