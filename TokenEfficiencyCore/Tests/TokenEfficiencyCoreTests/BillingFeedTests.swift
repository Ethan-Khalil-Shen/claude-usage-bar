import Foundation
import Testing
@testable import TokenEfficiencyCore

/// 接入 ClaudeUsageBar 第 2 步：给它计费用的原始数据（回复记录、cost-state 账本）。
@Suite("计费用的原始数据")
struct BillingFeedTests {
    private func iso(_ s: String) -> Date { ISO8601DateFormatter.withFraction.date(from: s)! }

    @Test("计费记录：每条回复一行，含 API 报错的占位回复和带别的会话 ID 的副本；没有 usage 的行标出来")
    func billingFeed() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("你好")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        t.reply(id: "msg_A", blocks: [Transcript.text("好")],
                usage: Transcript.usage(input: 10, write5m: 30, write1h: 70, read: 500, output: 20), requestRef: r1)
        t.apiErrorReply()
        t.raw(["type": "assistant", "uuid": "u-copy", "sessionId": "other-session", "timestamp": "2027-01-01T00:00:00.000Z",
               "isSidechain": false, "requestId": "req_B",
               "message": ["id": "msg_B", "role": "assistant", "model": "claude-opus-5-5",
                           "content": [["type": "text", "text": "x"]], "usage": Transcript.usage(input: 1, output: 2)]])
        t.raw(["type": "assistant", "uuid": "u-nousage", "sessionId": t.sessionId, "timestamp": "2027-01-01T00:00:01.000Z",
               "requestId": "req_C",
               "message": ["id": "msg_C", "role": "assistant", "model": "claude-opus-5-5",
                           "content": [["type": "text", "text": "y"]]]])
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()

        let rows = engine.billingReplies(from: .distantPast, to: .distantFuture)
        let a = try #require(rows.first { $0.messageId == "msg_A" })
        #expect(a.isOwned && a.family == "claude" && a.hasUsage && a.sessionId == t.sessionId && a.model == "claude-opus-5-5")
        #expect(a.input == 10 && a.output == 20 && a.cacheRead == 500 && a.cacheWrite == 100 && a.cacheWrite1h == 70)
        #expect(a.requestId?.hasPrefix("req_") == true && !a.isSidechain && a.agentId == nil)
        #expect(rows.contains { $0.family == "synthetic" })
        #expect(rows.first { $0.messageId == "msg_B" }?.sessionId == "other-session")
        #expect(rows.first { $0.messageId == "msg_C" }?.hasUsage == false)
        // 对外的 replies() 照旧：不含 API 报错的占位回复，messageId 没变
        let replies = engine.replies(from: .distantPast, to: .distantFuture)
        #expect(!replies.contains { $0.model == "<synthetic>" } && replies.contains { $0.messageId == "msg_A" })
    }

    @Test("cost-state 账本：写入时间上界是之后第一条带时间的记录（ai-title 不算）；在文件最后时用文件修改时间；缺字段的不记")
    func ledgers() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        t.typed("开始")
        t.raw(["type": "cost-state", "sessionId": t.sessionId, "startTime": 1_800_000_000_000.0, "totalCostUSD": 1.5,
               "modelUsage": ["claude-opus-5-5[1m]": ["inputTokens": 10, "outputTokens": 20, "cacheReadInputTokens": 30,
                                                      "cacheCreationInputTokens": 40, "costUSD": 1.5]]])
        t.raw(["type": "ai-title", "sessionId": t.sessionId, "aiTitle": "标题", "timestamp": "2027-01-01T00:00:00.000Z"])
        t.raw(["type": "user", "uuid": "u-next", "sessionId": t.sessionId, "timestamp": "2027-01-02T03:04:05.000Z",
               "message": ["role": "user", "content": "下一条"]])
        t.raw(["type": "cost-state", "sessionId": t.sessionId, "startTime": 1_800_000_000_000.0,
               "modelUsage": ["claude-opus-5-5": ["inputTokens": 1, "outputTokens": 2, "cacheReadInputTokens": 3,
                                                  "cacheCreationInputTokens": 4, "costUSD": 2.0]]])
        t.raw(["type": "cost-state", "sessionId": t.sessionId, "startTime": 1.0])          // 缺 modelUsage：不记
        let url = fx.mainURL(t.sessionId)
        try fx.write(url, t.text)
        let mtime = Date(timeIntervalSince1970: 1_900_000_000)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
        let engine = try fx.engine()
        engine.backfillSync()

        let l = engine.ledgers(writtenSince: .distantPast)
        #expect(l.count == 2)
        #expect(l.first?.writtenBefore == iso("2027-01-02T03:04:05.000Z"))     // 跳过了 ai-title
        #expect(l.first?.totalCost == 1.5 && l.first?.models.first?.model == "claude-opus-5-5[1m]")
        #expect(l.first?.models.first?.cacheWrite == 40 && l.first?.startTime == 1_800_000_000_000)
        #expect(l.last?.writtenBefore == mtime)                                  // 后面没有带时间的记录
        #expect(l.last?.totalCost == 2.0)                                        // 没有 totalCostUSD：各模型相加
        #expect(engine.ledgers(writtenSince: Date(timeIntervalSince1970: 1_850_000_000)).count == 1)
        #expect(engine.sessionTitles()[t.sessionId] == "标题")
    }
}

extension ISO8601DateFormatter {
    static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}
