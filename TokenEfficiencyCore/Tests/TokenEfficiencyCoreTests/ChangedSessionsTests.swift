import Foundation
import Testing
@testable import TokenEfficiencyCore

/// 宿主只重取有变化的会话（开发笔记 2.10，2026-11-08）：引擎记下最近的变化通知里是哪些会话，计费用的行和账本能按会话文件取。
@Suite("按会话增量重取")
struct ChangedSessionsTests {
    /// 一轮：输入、请求、回复
    private func oneRound(_ t: Transcript, _ text: String, input: Int = 10) {
        let p = t.typed(text)
        let r = t.request(base: nil, keep: 0, tail: [p])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: input, output: 5), requestRef: r)
    }

    @Test("变化通知按文件所在的会话报：主会话的文件、子 agent 的文件都报主会话；没变化时是空的；范围不对时是 nil")
    func fromRefresh() throws {
        let fx = try Fixture()
        let a = Transcript(), b = Transcript()
        a.shape(); b.shape()
        oneRound(a, "甲")
        oneRound(b, "乙")
        try fx.write(fx.mainURL(a.sessionId), a.text)
        try fx.write(fx.mainURL(b.sessionId), b.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let c0 = engine.changeCount

        // 主会话 a 的文件多了一轮
        let a2 = Transcript(sessionId: a.sessionId, start: 1_800_000_100)
        oneRound(a2, "甲又来")
        try fx.write(fx.mainURL(a.sessionId), a2.text, append: true)
        _ = engine.refreshSync()
        let c1 = engine.changeCount
        #expect(c1 > c0)
        #expect(engine.changedSessions(after: c0, upTo: c1) == [a.sessionId])

        // 会话 b 新开了一个子 agent 的文件
        let sub = Transcript(sessionId: b.sessionId, agentId: "x1", start: 1_800_000_200)
        sub.shape()
        oneRound(sub, "子任务")
        try fx.write(fx.subagentURL(b.sessionId, "x1"), sub.text)
        _ = engine.refreshSync()
        let c2 = engine.changeCount
        #expect(c2 > c1)
        #expect(engine.changedSessions(after: c1, upTo: c2) == [b.sessionId])
        #expect(engine.changedSessions(after: c0, upTo: c2) == [a.sessionId, b.sessionId])

        // 没有新的通知：空集合（不是 nil，宿主不用重取）
        #expect(engine.changedSessions(after: c2, upTo: c2) == [])
        // 范围不对：nil（宿主整个重取）
        #expect(engine.changedSessions(after: c2, upTo: c1) == nil)
        #expect(engine.changedSessions(after: -1, upTo: c2) == nil)
        #expect(engine.changedSessions(after: c0, upTo: c2 + 1) == nil)
    }

    @Test("通知没说是哪些会话、或者记录已经不全（只留最近 256 次）时是 nil")
    func logLimits() throws {
        let fx = try Fixture()
        let engine = try fx.engine()
        let c0 = engine.changeCount
        var one = ChangeSet()
        one.sessionIds = ["s1"]
        engine.notify(one)
        #expect(engine.changedSessions(after: c0, upTo: c0 + 1) == ["s1"])

        var anonymous = ChangeSet()
        anonymous.newReplies = 1                      // 有新回复，但没说是哪个会话
        engine.notify(anonymous)
        #expect(engine.changedSessions(after: c0, upTo: c0 + 2) == nil)
        #expect(engine.changedSessions(after: c0, upTo: c0 + 1) == ["s1"])   // 在它之前的那段照常

        engine.notify(ChangeSet())                    // 空的通知不算一次
        #expect(engine.changeCount == c0 + 2)

        var two = ChangeSet()
        two.sessionIds = ["s2"]
        for _ in 0..<TokenEfficiencyEngine.changeLogLimit { engine.notify(two) }
        let n = engine.changeCount
        #expect(n == c0 + 2 + TokenEfficiencyEngine.changeLogLimit)
        #expect(engine.changedSessions(after: n - TokenEfficiencyEngine.changeLogLimit, upTo: n) == ["s2"])  // 最近 256 次都在
        #expect(engine.changedSessions(after: n - TokenEfficiencyEngine.changeLogLimit - 1, upTo: n) == nil) // 再早一次已经丢了
        #expect(engine.changedSessions(after: c0, upTo: n) == nil)
    }

    @Test("保留期清理删了会话的明细（回复、账本）：通知里有这些会话，按会话取也取不到了")
    func pruneNotifies() throws {
        let fx = try Fixture()
        fx.retentionDays = 90
        let old = Transcript(start: 1_800_000_000), recent = Transcript(start: 1_800_000_000 + 150 * 86_400)
        old.shape(); recent.shape()
        oneRound(old, "很久以前")
        oneRound(recent, "最近")
        try fx.write(fx.mainURL(old.sessionId), old.text)
        try fx.write(fx.mainURL(recent.sessionId), recent.text)
        let engine = try fx.engine()
        engine.backfillSync()
        #expect(engine.billingReplies(fileSessions: [old.sessionId], from: .distantPast, to: .distantFuture)?.isEmpty == false)
        let c0 = engine.changeCount
        #expect(engine.pruneExpiredDetails(now: Date(timeIntervalSince1970: 1_800_000_000 + 200 * 86_400)) == 1)
        #expect(engine.changedSessions(after: c0, upTo: engine.changeCount) == [old.sessionId])
        #expect(engine.billingReplies(fileSessions: [old.sessionId], from: .distantPast, to: .distantFuture) == [])
        // 没有要清理的：不通知
        let c1 = engine.changeCount
        #expect(engine.pruneExpiredDetails(now: Date(timeIntervalSince1970: 1_800_000_000 + 201 * 86_400)) == 0)
        #expect(engine.changeCount == c1)
    }

    @Test("按会话文件取计费的行和账本：和整个取再按文件所在的会话滤出来的逐条相同、顺序相同；按记录上的会话 ID 不算")
    func billingByFileSession() throws {
        let fx = try Fixture()
        let a = Transcript(), b = Transcript()        // 两个会话起点相同：同一时刻的行在不同文件里，先后按文件定
        a.shape(); b.shape()
        oneRound(a, "甲", input: 11)
        oneRound(b, "乙", input: 22)
        // a 的文件里一条带别的会话 ID 的回复（fork 的副本那类）
        a.raw(["type": "assistant", "uuid": "u-other", "sessionId": "other-session", "timestamp": "2027-01-01T00:00:00.000Z",
               "isSidechain": false, "requestId": "req_O",
               "message": ["id": "msg_O", "role": "assistant", "model": "claude-opus-5-5",
                           "content": [["type": "text", "text": "x"]], "usage": Transcript.usage(input: 1, output: 2)]])
        for t in [a, b] {
            t.raw(["type": "cost-state", "sessionId": t.sessionId, "startTime": 1_800_000_000_000.0, "totalCostUSD": 0.5,
                   "modelUsage": ["claude-opus-5-5": ["inputTokens": 1, "outputTokens": 2, "cacheReadInputTokens": 3,
                                                      "cacheCreationInputTokens": 4, "costUSD": 0.5]]])
        }
        try fx.write(fx.mainURL(a.sessionId), a.text)
        try fx.write(fx.mainURL(b.sessionId), b.text)
        let sub = Transcript(sessionId: a.sessionId, agentId: "x1")
        sub.shape()
        oneRound(sub, "子任务", input: 33)
        try fx.write(fx.subagentURL(a.sessionId, "x1"), sub.text)
        let engine = try fx.engine()
        engine.backfillSync()

        let all = engine.billingReplies(from: .distantPast, to: .distantFuture)
        // 整个取的顺序是确定的：（时间、文件、文件里第几条）
        #expect(zip(all, all.dropFirst()).allSatisfy { ($0.timestamp, $0.fileId, $0.mid) < ($1.timestamp, $1.fileId, $1.mid) })
        #expect(Set(all.map(\.fileId)).count == 3)

        let onlyA = try #require(engine.billingReplies(fileSessions: [a.sessionId], from: .distantPast, to: .distantFuture))
        #expect(onlyA == all.filter { $0.fileSessionId == a.sessionId })
        #expect(onlyA.contains { $0.isSubagentFile && $0.input == 33 })                 // 子 agent 的文件算主会话的
        #expect(onlyA.first { $0.messageId == "msg_O" }?.sessionId == "other-session")  // 记录上的会话 ID 照旧
        #expect(!onlyA.contains { $0.input == 22 })
        let both = try #require(engine.billingReplies(fileSessions: [a.sessionId, b.sessionId], from: .distantPast, to: .distantFuture))
        #expect(both == all)
        #expect(engine.billingReplies(fileSessions: ["other-session"], from: .distantPast, to: .distantFuture) == [])
        #expect(engine.billingReplies(fileSessions: [], from: .distantPast, to: .distantFuture) == [])
        // 时间范围照样起作用
        let cut = try #require(all.last?.timestamp)
        #expect(engine.billingReplies(fileSessions: [a.sessionId, b.sessionId], from: .distantPast, to: cut)
                == all.filter { $0.timestamp < cut })

        let ledgers = engine.ledgers(writtenSince: .distantPast)
        #expect(ledgers.count == 2)
        let ledgersA = try #require(engine.ledgers(fileSessions: [a.sessionId], writtenSince: .distantPast))
        #expect(ledgersA == ledgers.filter { $0.fileSessionId == a.sessionId } && ledgersA.count == 1)
        #expect(engine.ledgers(fileSessions: [], writtenSince: .distantPast) == [])
    }
}
