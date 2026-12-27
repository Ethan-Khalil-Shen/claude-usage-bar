import Foundation
import Testing
@testable import TokenEfficiencyCore

@Suite("规范化哈希和 token 口径")
struct CanonicalTests {
    @Test("和独立实现（Python json.dumps(sort_keys, ensure_ascii=False)）算出的哈希一致")
    func knownVector() {
        let line = #"{"role":"user","content":[{"type":"text","text":"你好 \"quoted\" \n tab\t slash/ 1.5 \u0001"},{"type":"tool_result","tool_use_id":"toolu_1","is_error":false,"content":[{"type":"text","text":"ok"}]}],"extra":{"z":1,"a":[true,null,2.5,-3],"B":"大写排在小写前"}}"#
        #expect(TokenEfficiencyDebug.canonicalHash(jsonLine: Array(line.utf8))
                == "78713bd7e919f0fa0f32e43f032b93f01c687a87a937501e78a6720fa43f9ec4")
    }

    @Test("字符串开头的 BOM 原样保留（JSONSerialization 会把它去掉）")
    func bomPreserved() {
        let line = "{\"a\":\"\u{FEFF}hello\",\"b\":\"x\u{FEFF}\"}"
        #expect(TokenEfficiencyDebug.canonicalBytes(jsonLine: Array(line.utf8)) == Array(line.utf8))
    }

    @Test("图片尺寸从 base64 开头读出，token 按缩放后的像素数估算")
    func imageTokens() {
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
        let info = ImageSizer.info(base64: ArraySlice(Array(png.utf8)))
        #expect(info.width == 1 && info.height == 1)
        #expect(ImageSizer.tokens(width: 1000, height: 1000) == 1334)
        #expect(ImageSizer.tokens(width: 3136, height: 1568) == 1534)
    }

    @Test("两种口径：原始 token 直接相加，加权按默认权重")
    func twoMeasures() {
        let u = TokenUsage(input: 10, cacheWrite5m: 100, cacheWrite1h: 200, cacheRead: 1000, output: 50)
        #expect(u.raw == 1360)
        // 10×1 + 100×1.25 + 200×2 + 1000×0.1 + 50×5 = 10 + 125 + 400 + 100 + 250 = 885
        #expect(abs(u.weighted(.standard) - 885) < 1e-9)
        // 只把输出权重改成 4：10 + 125 + 400 + 100 + 50×4 = 835
        let table = WeightTable(byModelPrefix: ["claude-haiku": TokenWeights(output: 4)])
        #expect(table.weights(for: "claude-haiku-5-5") == TokenWeights(output: 4))
        #expect(table.weights(for: "claude-opus-5-5") == .standard)
        // 两个模型分别检查，避免两项误差正负抵消
        #expect(abs(table.weighted(["claude-haiku-5-5": u]) - 835) < 1e-9)
        #expect(abs(table.weighted(["claude-opus-5-5": u]) - 885) < 1e-9)
        #expect(abs(table.weighted(["claude-haiku-5-5": u, "claude-opus-5-5": u]) - (835 + 885)) < 1e-9)
    }
}

@Suite("去重和对账")
struct DedupTests {
    /// 主会话：A（3 行）、重试、B、API 报错、中断、C、最后一条没回复；另有非 Claude 回复和 fork 副本。
    private func build(_ fx: Fixture) throws -> (sid: String, expected: TokenUsage) {
        let t = Transcript()
        t.shape()
        let p1 = t.typed("第一条输入")
        let sys = t.blob(["role": "system", "content": [Transcript.text("reminder")]])
        let r1 = t.request(base: nil, keep: 0, tail: [p1, sys])
        let uA = Transcript.usage(input: 100, write1h: 1000, read: 0, output: 30)
        let a = t.reply(blocks: [["type": "thinking", "thinking": "", "signature": "sig"], Transcript.text("好"),
                                 Transcript.toolUse("t1")], usage: uA, requestRef: r1)
        let tr1 = t.toolResult("t1", "输出")
        let r2 = t.request(base: r1, keep: 2, tail: [a, tr1], digest: "D2")          // 没有回复，随后重发
        let r3 = t.request(base: r2, keep: 2, tail: [a, tr1], digest: "D2")          // 重发：requestDigest 相同
        let uB = Transcript.usage(input: 5, write1h: 200, read: 1000, output: 20)
        let b = t.reply(blocks: [Transcript.text("继续"), Transcript.toolUse("t2")], usage: uB, requestRef: r3)
        let tr2 = t.toolResult("t2", "结果")
        let r4 = t.request(base: r3, keep: 4, tail: [b, tr2])                        // 随后是 API 报错
        t.apiErrorReply()
        let r5 = t.request(base: r4, keep: 6, tail: [])                              // 中断：后面是另一条请求
        let p2 = t.typed("第二条输入")
        let r6 = t.request(base: r5, keep: 6, tail: [p2])
        let uC = Transcript.usage(input: 7, write1h: 50, read: 1500, output: 10)
        let c = t.reply(blocks: [Transcript.text("完成")], usage: uC, requestRef: r6)
        t.reply(blocks: [Transcript.text("deepseek")], usage: Transcript.usage(input: 999, output: 999), requestRef: nil,
                model: "deepseek-v4-pro")
        _ = t.request(base: r6, keep: 7, tail: [c])                                  // 文件里最后一条，没有回复
        try fx.write(fx.mainURL(t.sessionId), t.text)
        // fork 出来的子 agent 带着父会话回复 A 的副本（requestRef 指向主会话的请求）
        let fork = Transcript(sessionId: t.sessionId, agentId: "f1")
        fork.raw(["type": "fork-context-ref", "agentId": "f1", "parentSessionId": t.sessionId, "contextLength": 3])
        fork.reply(id: "msg_copy_of_A", blocks: [Transcript.text("副本")], usage: uA, requestRef: r1)
        try fx.write(fx.subagentURL(t.sessionId, "f1"), fork.text)
        _ = r5
        return (t.sessionId, TokenUsage(input: 112, cacheWrite5m: 0, cacheWrite1h: 1250, cacheRead: 2500, output: 60))
    }

    @Test("同一条回复多行只计一次；请求按状态归类；对账公式成立")
    func reconciliation() throws {
        let fx = try Fixture()
        let (sid, expected) = try build(fx)
        let engine = try fx.engine()
        engine.backfillSync()
        let s = try #require(engine.session(id: sid))
        #expect(s.mainUsage.input == expected.input)
        #expect(s.mainUsage.cacheWrite1h == expected.cacheWrite1h)
        #expect(s.mainUsage.cacheRead == expected.cacheRead)
        #expect(s.mainUsage.output == expected.output)
        let r = s.reconciliation
        #expect(r.claudeReplies == 3)
        #expect(r.repliesWithRequest == 3)
        #expect(r.requests.total == 7)
        #expect(r.requests.answered == 3)
        #expect(r.requests.retry == 1)
        #expect(r.requests.apiError == 1)
        #expect(r.requests.interrupted == 2)          // 中断 1 条 + 会话已结束时的最后一条
        #expect(r.requests.inFlight == 0)
        #expect(r.holds)
        #expect(s.nonClaudeReplies == 1)
        #expect(s.copiedReplies == 1)
        #expect(s.subagents.usage.raw == 0)          // 副本不计
        #expect(engine.diagnostics().unknownRecordTypes == 0)
    }

    @Test("文件里最后一条请求后面紧跟 API 报错（子 agent 被限流后停下）：记为 API 报错，不算中断")
    func lastRequestApiError() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("开始")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a = t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(), requestRef: r1)
        t.request(base: r1, keep: 1, tail: [a])
        t.apiErrorReply()
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let r = try #require(engine.session(id: t.sessionId)).reconciliation
        #expect(r.requests.apiError == 1)
        #expect(r.requests.interrupted == 0)
        #expect(r.holds)
    }

    @Test("会话还在运行、文件刚写过：最后一条没回复的请求算“进行中”")
    func inFlightWhenLive() throws {
        let fx = try Fixture()
        let (sid, _) = try build(fx)
        fx.live = [sid]
        let engine = try fx.engine()
        engine.backfillSync()
        let r = try #require(engine.session(id: sid)).reconciliation
        #expect(r.requests.interrupted == 1)
        #expect(r.requests.inFlight == 1)
        #expect(r.holds)
    }
}
