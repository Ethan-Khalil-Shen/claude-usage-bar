import Foundation
import Testing
@testable import TokenEfficiencyCore

/// fork 出来的子 agent 自己的回复：它的文件里不记 api-request，requestRef 指向的请求哪个文件里都没有（2026-10-29 定的规则）。
@Suite("fork 子 agent 自己的回复")
struct ForkReplyTests {
    /// 加权（Opus 5.5）：输入 1、5 分钟缓存写入 1.25、缓存读取 0.05、输出 5。
    static let wF1 = 20.0 + 300 * 1.25 + 40 * 5     // 595
    static let wF2 = 7.0 + 1000 * 0.05 + 9 * 5       // 102

    /// 主会话：A（派出 fork 的 Agent 调用）、B（工具报错，浪费）。fork f1：A 的副本 + 自己的两条回复 F1、F2。
    private func build(_ fx: Fixture, nestedCopy: Bool = false) throws -> String {
        let main = Transcript()
        main.shape()
        let p = main.typed("派一个 fork")
        let r1 = main.request(base: nil, keep: 0, tail: [p])
        let uA = Transcript.usage(input: 10, write1h: 100, output: 5)
        let a = main.reply(id: "msg_A", blocks: [Transcript.toolUse("toolu_fork", name: "Agent", input: ["prompt": "x"])],
                           usage: uA, requestRef: r1, extra: ["requestId": "req_A"])
        let tr = main.toolResult("toolu_fork", "已启动")
        let r2 = main.request(base: r1, keep: 2, tail: [a, tr])
        main.reply(id: "msg_B", blocks: [Transcript.toolUse("toolu_err", name: "Bash")], usage: Transcript.usage(input: 3, output: 7),
                   requestRef: r2, extra: ["requestId": "req_B"])
        main.toolResult("toolu_err", "失败", isError: true)
        try fx.write(fx.mainURL(main.sessionId), main.text)

        let f1 = Transcript(sessionId: main.sessionId, agentId: "f1", start: 1_800_000_100)
        f1.raw(["type": "fork-context-ref", "agentId": "f1", "parentSessionId": main.sessionId, "parentLastUuid": "u", "contextLength": 2])
        f1.reply(id: "msg_A", blocks: [Transcript.toolUse("toolu_fork", name: "Agent", input: ["prompt": "x"])], usage: uA,
                 requestRef: r1, extra: ["requestId": "req_A"])
        f1.reply(id: "msg_F1", blocks: [Transcript.toolUse("toolu_f_read", name: "Read", input: ["file_path": "/tmp/x"])],
                 usage: Transcript.usage(input: 20, write5m: 300, output: 40), requestRef: "missing-1", extra: ["requestId": "req_F1"])
        f1.toolResult("toolu_f_read", "内容")
        f1.reply(id: "msg_F2", blocks: [Transcript.text("完成")], usage: Transcript.usage(input: 7, read: 1000, output: 9),
                 requestRef: "missing-2", extra: ["requestId": "req_F2"])
        try fx.write(fx.subagentURL(main.sessionId, "f1"), f1.text)
        try fx.writeMeta(main.sessionId, "f1", ["toolUseId": "toolu_fork", "isFork": true, "agentType": "fork", "spawnDepth": 1])

        if nestedCopy {
            // f1 又 fork 出 f2：f2 带着 F1 的副本（同一个 message.id|requestId，请求同样哪里都没有）
            let f2 = Transcript(sessionId: main.sessionId, agentId: "f2", start: 1_800_000_200)
            f2.raw(["type": "fork-context-ref", "agentId": "f2", "parentSessionId": main.sessionId, "parentLastUuid": "v", "contextLength": 3])
            f2.reply(id: "msg_F1", blocks: [Transcript.toolUse("toolu_f_read", name: "Read", input: ["file_path": "/tmp/x"])],
                     usage: Transcript.usage(input: 20, write5m: 300, output: 40), requestRef: "missing-1", extra: ["requestId": "req_F1"])
            try fx.write(fx.subagentURL(main.sessionId, "f2"), f2.text)
            try fx.writeMeta(main.sessionId, "f2", ["toolUseId": "toolu_not_here", "parentAgentId": "f1", "isFork": true, "spawnDepth": 2])
        }
        return main.sessionId
    }

    @Test("按 message.id|requestId 只算一次；归“未分析”，不算有效；各类别 + 未分析 = 加权合计；浪费占比的分母不含未分析；episode 沿 Agent 调用往上找")
    func countedOnceAsUnanalyzed() throws {
        let fx = try Fixture()
        let sid = try build(fx)
        let engine = try fx.engine()
        engine.backfillSync()

        let s = try #require(engine.session(id: sid))
        #expect(s.copiedReplies == 1)                              // 只有 A 的副本
        #expect(s.reconciliation.claudeReplies == 4)               // A、B、F1、F2
        #expect(s.reconciliation.repliesWithRequest == 2)
        #expect(s.reconciliation.repliesWithoutRequest == 2)
        #expect(s.reconciliation.holds)
        #expect(s.subagents.usage.input == 27)
        #expect(s.subagents.usage.cacheWrite5m == 300)
        #expect(s.subagents.toolCalls == 1)                        // fork 自己的 Read；副本里的 Agent 调用不算

        let an = try #require(engine.analysis(sessionId: sid))
        #expect(an.unanalyzedReplies == 2)
        #expect(abs(an.unanalyzedWeighted - (Self.wF1 + Self.wF2)) < 1e-9)
        let categories = an.byCategory.values.reduce(0, +)
        #expect(abs(categories + an.unanalyzedWeighted - s.weighted) < 1e-9)   // 各类别 + 未分析 = 加权合计
        #expect(abs(an.weighted - s.weighted) < 1e-9)
        #expect(abs(categories - (s.weighted - Self.wF1 - Self.wF2)) < 1e-9)    // 有效、浪费都只来自主线程
        #expect(an.wasteWeighted > 0)
        #expect(abs(an.wasteRatio - an.wasteWeighted / (s.weighted - Self.wF1 - Self.wF2)) < 1e-12)

        #expect(an.episodes.filter { $0.metrics.start == .typed }.count == 1)
        let ep = try #require(an.episodes.first { $0.metrics.start == .typed })
        #expect(abs(ep.unanalyzedWeighted - (Self.wF1 + Self.wF2)) < 1e-9)
        #expect(ep.metrics.subagents.count == 1)
        #expect(abs(ep.wasteRatio - ep.wasteWeighted / (ep.metrics.weighted - Self.wF1 - Self.wF2)) < 1e-12)
    }

    @Test("嵌套 fork 带来的同一条回复（同一个 message.id|requestId）也只算一次，其余的算副本")
    func nestedCopyCountedOnce() throws {
        let fx = try Fixture()
        let sid = try build(fx, nestedCopy: true)
        let engine = try fx.engine()
        engine.backfillSync()
        let s = try #require(engine.session(id: sid))
        #expect(s.reconciliation.repliesWithoutRequest == 2)
        #expect(s.copiedReplies == 2)                              // A 的副本、F1 的副本
        #expect(s.reconciliation.holds)
        let an = try #require(engine.analysis(sessionId: sid))
        #expect(abs(an.unanalyzedWeighted - (Self.wF1 + Self.wF2)) < 1e-9)
        let ep = try #require(an.episodes.first { $0.metrics.start == .typed })
        #expect(abs(ep.unanalyzedWeighted - (Self.wF1 + Self.wF2)) < 1e-9)            // f2 沿 parentAgentId 找到 f1，再到 Agent 调用
    }

    @Test("先读到副本、后读到请求：读到请求后副本改回不算，结果和处理顺序无关；只改了归属的会话，分析结果也会更新")
    func orderIndependent() throws {
        let fx = try Fixture()
        // 会话 Y：请求 r1 和回复 A 稍后才写进主文件
        let y = Transcript()
        y.shape()
        let p = y.typed("开始")
        let prefix = y.text
        let r1 = y.request(base: nil, keep: 0, tail: [p])
        let uA = Transcript.usage(input: 10, write1h: 100, output: 5)
        y.reply(id: "msg_A", blocks: [Transcript.text("答")], usage: uA, requestRef: r1, extra: ["requestId": "req_A"])
        try fx.write(fx.mainURL(y.sessionId), prefix)
        // 会话 X：文件里已经有 A 的副本（请求在 Y 里）
        let x = Transcript()
        x.typed("另一个会话")
        x.reply(id: "msg_A", blocks: [Transcript.text("答")], usage: uA, requestRef: r1, extra: ["requestId": "req_A"])
        try fx.write(fx.mainURL(x.sessionId), x.text)

        let engine = try fx.engine()
        engine.backfillSync()
        // 这时哪个文件都没有 r1：X 里的 A 当成没有请求记录，算一次
        #expect(engine.session(id: x.sessionId)?.reconciliation.repliesWithoutRequest == 1)
        #expect(engine.analysis(sessionId: x.sessionId)?.unanalyzedReplies == 1)

        try fx.write(fx.mainURL(y.sessionId), y.text)
        engine.refreshSync()
        // 读到 r1 以后：A 只算在 Y；X 里的是副本。X 的文件没变，分析结果也要跟着变
        let sx = try #require(engine.session(id: x.sessionId))
        let sy = try #require(engine.session(id: y.sessionId))
        #expect(sx.reconciliation.repliesWithoutRequest == 0)
        #expect(sx.reconciliation.claudeReplies == 0)
        #expect(sx.copiedReplies == 1)
        #expect(sy.reconciliation.claudeReplies == 1)
        #expect(sy.reconciliation.repliesWithRequest == 1)
        #expect(sy.reconciliation.holds && sx.reconciliation.holds)
        #expect(engine.analysis(sessionId: x.sessionId)?.unanalyzedReplies == 0)
        #expect((engine.analysis(sessionId: x.sessionId)?.weighted ?? -1) == 0)
    }
}
