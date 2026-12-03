import XCTest

@testable import SimiGoRuntimeContract

/// L44 机械摘要档：确定性、零模型调用、输出即落库形态。
/// 同输入恒同输出——它是渲染前缀与检索词表的字节稳定源。
final class TurnDigestMechanicalTests: XCTestCase {
    func testDeterministicSameInputSameOutput() {
        let q = "为什么压实边界移动会导致冷重建？"
        let a = "检查点处边界跳变，有界 brief 前缀冷重建一次，按间隔摊薄。其余轮次边界固定。"
        let first = TurnDigestText.mechanical(question: q, answer: a)
        let second = TurnDigestText.mechanical(question: q, answer: a)
        XCTAssertEqual(first.digest, second.digest)
        XCTAssertEqual(first.keywords, second.keywords)
        XCTAssertFalse(first.digest.isEmpty)
        XCTAssertTrue(first.digest.hasPrefix("问题："))
        XCTAssertTrue(first.digest.contains("回答要点"))
    }

    func testKeywordsBoundedAndStable() {
        let q = "信息空间的内容寻址结算怎么保证新鲜度"
        let a = "结算绑定 model 身份与 payload 摘要，源变更即失效。依赖闭包声明随之提交。"
        let keywords = TurnDigestText.mechanicalKeywords(question: q, answer: a)
        XCTAssertFalse(keywords.isEmpty)
        XCTAssertLessThanOrEqual(keywords.count, 8)
        XCTAssertEqual(Set(keywords).count, keywords.count, "关键词不得重复")
        for term in keywords {
            XCTAssertLessThanOrEqual(term.count, 8)
        }
        let again = TurnDigestText.mechanicalKeywords(question: q, answer: a)
        XCTAssertEqual(keywords, again)
    }

    func testKeywordExcludesStopwordFragments() {
        let keywords = TurnDigestText.mechanicalKeywords(
            question: "这个可以吗",
            answer: "没有其他需要。")
        XCTAssertFalse(keywords.contains("这个"))
        XCTAssertFalse(keywords.contains("没有"))
    }

    func testLatinTokensEnterKeywords() {
        let q = "How does RTK fix initialization work?"
        let a = "Carrier phase ambiguity resolution enables centimeter positioning with base rover correction."
        let keywords = TurnDigestText.mechanicalKeywords(question: q, answer: a)
        XCTAssertTrue(keywords.contains("carrier") || keywords.contains("ambiguity"),
                      "拉丁词应入关键词：\(keywords)")
    }

    func testLongAnswerTruncatedBounded() {
        let a = String(repeating: "这是一段很长的回答内容，用于验证截断有界。", count: 500)
        let out = TurnDigestText.mechanical(question: "长轮截断", answer: a)
        XCTAssertLessThan(out.digest.count, 500)
    }

    func testEmptyAnswerStillProducesQuestionDigest() {
        let out = TurnDigestText.mechanical(question: "只有问题的轮次", answer: "   ")
        XCTAssertFalse(out.digest.isEmpty)
        XCTAssertTrue(out.digest.contains("只有问题的轮次"))
    }

    /// 元素摘要：短元素恒等（不做无收益改写），长元素有界，同输入恒同输出。
    /// 这三条是「元素键账本」按构造成立的前提：账 = 元素数，前缀字节稳定。
    func testElementDigestIdentityForShortText() {
        let short = "完整性已确认——clone 完整：115 个 .bas 拆分文件。"
        XCTAssertEqual(TurnDigestText.elementDigest(role: "assistant", text: short), short)
        XCTAssertEqual(TurnDigestText.elementDigest(role: "tool", text: short), short)
    }

    /// 结论不进摘要：真实的最终答复（千字以内）必须逐字保留，只有工具读数
    /// 和超过 4000 字的文档级答案才折。云端审核 2026-12-02 点出的「中段不可
    /// 恢复」在这里被挡住，而不是靠检索去补。
    func testAssistantConclusionKeptVerbatim() {
        let answer = String(repeating: "先给结论：替换成立，前缀稳定。", count: 80)  // ~1280 字
        XCTAssertEqual(TurnDigestText.elementDigest(role: "assistant", text: answer), answer)
        let doc = String(repeating: "这是一份很长的方案正文，段落编号会一直被引用。", count: 200)  // ~5200 字
        let folded = TurnDigestText.elementDigest(role: "assistant", text: doc)
        XCTAssertTrue(folded.contains("元素摘要"))
        XCTAssertTrue(folded.contains(String(doc.prefix(3000))))
    }

    func testElementDigestBoundedAndDeterministic() {
        let long = String(repeating: "drwxr-xr-x  27 user staff 864 Dec 2 02:47 .\n", count: 2000)
        let first = TurnDigestText.elementDigest(role: "tool", text: long)
        let second = TurnDigestText.elementDigest(role: "tool", text: long)
        XCTAssertEqual(first, second)
        XCTAssertLessThan(first.count, 2000, "工具读数必须被折掉才是摘要")
        // 2026-12-03 起工具腿走分段机械摘要：同形重复行折成一条并记规模，
        // 不再靠「头 900 + 尾 240」保位置。
        XCTAssertTrue(first.contains("drwxr-xr-x"), "要留住这条腿吐了什么")
        XCTAssertTrue(first.contains("×2000"), "要说明重复规模")
    }

    // MARK: - 2026-12-03 三处实测缺陷的回归

    /// 拉丁标点只在后随空白/结尾时才算句末：`127.0.0.1:8000`、`config.toml`
    /// 不能被当成两句话。中文句号仍要断。
    func testLatinSentenceBoundaryNeedsWhitespace() {
        let out = TurnDigestText.mechanical(
            question: "看看 127.0.0.1:8000 和 config.toml 是不是同一处",
            answer: "是的。")
        XCTAssertTrue(out.digest.contains("127.0.0.1:8000"), "点不能切断地址：\(out.digest)")
        XCTAssertTrue(out.digest.contains("config.toml"), "点不能切断文件名：\(out.digest)")
        XCTAssertTrue(out.digest.hasSuffix("回答要点：是的。"), "中文句号仍然断句：\(out.digest)")
    }

    /// 关键词必须能在原文里找到：不得跨 Q/A 接缝，也不得跨标点拼接。
    func testKeywordsAreSubstringsOfSource() {
        let q = "第一问：只回答两个字"
        let a = "收到。收到。"
        let keywords = TurnDigestText.mechanicalKeywords(question: q, answer: a)
        for term in keywords {
            let lower = term.lowercased()
            XCTAssertTrue(
                q.lowercased().contains(lower) || a.lowercased().contains(lower),
                "\(term) 不是原文子串：\(keywords)")
        }
        XCTAssertFalse(keywords.contains("问只"))
        XCTAssertFalse(keywords.contains("到收"))
    }

    /// 「简报未注入」也是我们自己的回执行，不能当成答案写进摘要。
    func testMissingBriefReceiptStripped() {
        let out = TurnDigestText.mechanical(
            question: "cli", answer: "简报未注入\n真正的回答在这里。")
        XCTAssertFalse(out.digest.contains("简报未注入"))
        XCTAssertTrue(out.digest.contains("真正的回答"))
    }
}
