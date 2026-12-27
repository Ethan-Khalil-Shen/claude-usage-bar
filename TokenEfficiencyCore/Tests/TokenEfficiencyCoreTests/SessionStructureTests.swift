import Foundation
import Testing
@testable import TokenEfficiencyCore

@Suite("子 agent")
struct SubagentTests {
    @Test("子 agent 和嵌套子 agent 通过 Agent 调用归到 episode；还原时到同会话其他文件找消息；fork 副本不计")
    func linking() throws {
        let fx = try Fixture()
        let main = Transcript()
        main.shape()
        let p = main.typed("派两个子 agent")
        let shared = main.blob(["role": "system", "content": [Transcript.text("只在主会话文件里的 system reminder")]])
        let r1 = main.request(base: nil, keep: 0, tail: [p, shared])
        let uA = Transcript.usage(input: 10, write1h: 100, output: 5)
        let a = main.reply(blocks: [Transcript.toolUse("toolu_agent1", name: "Agent", input: ["prompt": "x"])],
                           usage: uA, requestRef: r1)
        let tr = main.toolResult("toolu_agent1", "已启动", extra: ["toolUseResult": ["agentId": "a1", "status": "async_launched"]])
        let r2 = main.request(base: r1, keep: 2, tail: [a, tr])
        main.reply(blocks: [Transcript.text("等结果")], usage: Transcript.usage(input: 1, output: 1), requestRef: r2)
        try fx.write(fx.mainURL(main.sessionId), main.text)

        // 子 agent a1：第一条请求引用了主会话文件里的 blob（fork 继承上下文）
        let a1 = Transcript(sessionId: main.sessionId, agentId: "a1", start: 1_800_000_100)
        let task = a1.userRecord("子任务")
        let s1 = a1.request(base: nil, keep: 0, tail: [shared, task], ttl1h: false, querySource: "agent:builtin:general-purpose")
        let uX = Transcript.usage(input: 20, write5m: 300, output: 40)
        a1.reply(blocks: [Transcript.toolUse("toolu_agent2", name: "Agent", input: ["prompt": "y"])], usage: uX, requestRef: s1)
        try fx.write(fx.subagentURL(main.sessionId, "a1"), a1.text)
        try fx.writeMeta(main.sessionId, "a1", ["toolUseId": "toolu_agent1", "agentType": "general-purpose", "spawnDepth": 1])

        // 嵌套子 agent a2：由 a1 派生；文件里还有主会话回复 A 的副本
        let a2 = Transcript(sessionId: main.sessionId, agentId: "a2", start: 1_800_000_200)
        a2.raw(["type": "fork-context-ref", "agentId": "a2", "parentSessionId": main.sessionId, "contextLength": 2])
        a2.reply(id: "msg_copy", blocks: [Transcript.toolUse("toolu_agent1", name: "Agent", input: ["prompt": "x"])],
                 usage: uA, requestRef: r1)
        let t2 = a2.userRecord("孙任务")
        let s2 = a2.request(base: nil, keep: 0, tail: [t2], ttl1h: false)
        let uY = Transcript.usage(input: 30, write5m: 50, output: 60)
        a2.reply(blocks: [Transcript.text("孙完成")], usage: uY, requestRef: s2)
        try fx.write(fx.subagentURL(main.sessionId, "a2"), a2.text)
        try fx.writeMeta(main.sessionId, "a2", ["toolUseId": "toolu_agent2", "parentAgentId": "a1", "spawnDepth": 2])

        let engine = try fx.engine()
        engine.backfillSync()
        let s = try #require(engine.session(id: main.sessionId))
        #expect(s.subagents.count == 2)
        #expect(s.subagents.usage.input == 50)
        #expect(s.subagents.usage.cacheWrite5m == 350)
        #expect(s.copiedReplies == 1)
        #expect(s.reconciliation.holds)
        let eps = engine.episodes(sessionId: main.sessionId)
        #expect(eps.count == 1)
        #expect(eps[0].subagents.count == 2)
        #expect(eps[0].subagents.usage.output == 100)
        #expect(eps[0].subagents.requests.total == 2)
        let d = engine.diagnostics()
        #expect(d.unresolvedMessages == 0)
        #expect(d.unknownRecordTypes == 0)
        let sub = engine.requests(sessionId: main.sessionId).filter { $0.agentId == "a1" }
        #expect(sub.first?.cacheTTLSeconds == 300)
        #expect(sub.first?.unresolvedMessages == 0)
    }
}

@Suite("compact 和中断")
struct CompactInterruptTests {
    @Test("compact：边界、摘要、之后的新请求链")
    func compact() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("开始")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a = t.reply(blocks: [Transcript.text("长回答")], usage: Transcript.usage(input: 5, write1h: 9000, output: 50),
                        requestRef: r1)
        t.system("compact_boundary", extra: ["compactMetadata": ["trigger": "auto", "preTokens": 9000, "postTokens": 300]])
        let summary = t.userRecord("This session is being continued from a previous conversation…",
                                   extra: ["isCompactSummary": true, "isVisibleInTranscriptOnly": true])
        let p2 = t.typed("继续")
        let r2 = t.request(base: nil, keep: 0, tail: [summary, p2])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 5, write1h: 400, output: 5), requestRef: r2)
        _ = a
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let s = try #require(engine.session(id: t.sessionId))
        #expect(s.compacts == 1)
        #expect(s.episodes == 2)                      // compact 不开新 episode；“继续”是新的亲手输入
        let reqs = engine.requests(sessionId: t.sessionId)
        #expect(reqs.last?.messageCount == 2)
        #expect(reqs.last?.droppedFromBase == 0)
        #expect(reqs.allSatisfy { $0.unresolvedMessages == 0 })
        let trigger = try engine.withReader { r -> String? in
            var out: String?
            try r.db.prepare("SELECT trigger FROM compacts").rows { out = $0.string(0) }
            return out
        }
        #expect(trigger == "auto")
    }

    @Test("中断（实测的样子）：没有回复，后面既不是重发也不是报错")
    func interruptedLikeRealTest() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p1 = t.typed("第一条")
        t.request(base: nil, keep: 0, tail: [p1])                       // 模型输出时按了 Esc：没有回复
        let p2hash = Transcript.hash(["role": "user", "content": "第二条"])
        t.request(base: nil, keep: 0, tail: [p2hash])                   // 第二条请求从新链开始，写在输入记录之前
        t.typed("第二条")                                                 // Bash 运行时按了 Esc：也没有回复
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let s = try #require(engine.session(id: t.sessionId))
        #expect(s.reconciliation.requests.interrupted == 2)
        #expect(s.reconciliation.claudeReplies == 0)
        #expect(s.reconciliation.holds)
        // 输入记录写在请求之后：迟到的消息补算进请求大小
        #expect(engine.requests(sessionId: t.sessionId).allSatisfy { $0.unresolvedMessages == 0 })
        let eps = engine.episodes(sessionId: t.sessionId)
        #expect(eps.map(\.requests.interrupted) == [1, 1])
    }

    @Test("会话中途中断：下一条请求去掉被中断的那一轮")
    func interruptedMidSession() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p1 = t.typed("第一条")
        let r1 = t.request(base: nil, keep: 0, tail: [p1])
        let a = t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 3, output: 3), requestRef: r1)
        let p2 = t.typed("第二条")
        let r2 = t.request(base: r1, keep: 1, tail: [a, p2])              // 被中断
        let p3 = t.typed("改主意了")
        let r3 = t.request(base: r2, keep: 1, tail: [a, p3])              // 去掉末尾 2 条，再接新的
        t.reply(blocks: [Transcript.text("行")], usage: Transcript.usage(input: 3, output: 3), requestRef: r3)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let reqs = engine.requests(sessionId: t.sessionId)
        #expect(reqs.map(\.status) == [.answered, .interrupted, .answered])
        #expect(reqs[2].droppedFromBase == 2)
        #expect(reqs[2].messageCount == 3)
    }
}

@Suite("斜杠命令和 episode")
struct EpisodeTests {
    @Test("斜杠命令分两类：触发了模型请求的开 episode 并记命令名；没触发的排除")
    func slashCommands() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p1 = t.typed("第一条")
        let r1 = t.request(base: nil, keep: 0, tail: [p1])
        let a = t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 1, output: 1), requestRef: r1)
        // 没有触发请求：/clear
        t.userRecord("<command-name>/clear</command-name>\n<command-message>clear</command-message>\n<command-args></command-args>")
        t.userRecord("<local-command-stdout></local-command-stdout>")
        // 命令原文 + <command-name> 两条记录算一条命令：/compact
        t.userRecord("/compact")
        t.system("compact_boundary", extra: ["compactMetadata": ["trigger": "manual", "preTokens": 100, "postTokens": 10]])
        let summary = t.userRecord("This session is being continued…", extra: ["isCompactSummary": true])
        t.userRecord("<command-name>/compact</command-name>\n<command-message>compact</command-message>")
        // 触发了请求：skill（展开出的内容是 isMeta 记录，请求里直接带上了它）
        let cmd = t.userRecord("<command-message>my-skill is running…</command-message>\n<command-name>/my-skill</command-name>\n<command-args>x</command-args>")
        let expansion = t.userRecord("Base directory for this skill: …", isMeta: true)
        let r2 = t.request(base: nil, keep: 0, tail: [summary, cmd, expansion])
        let b = t.reply(blocks: [Transcript.text("技能完成")], usage: Transcript.usage(input: 2, output: 2), requestRef: r2)
        // 触发了请求：展开内容和 system reminder 合在一个 blob 里发出去
        t.userRecord("<command-name>/other-skill</command-name>")
        t.userRecord("Other skill body", isMeta: true)
        let merged = t.blob(["role": "user", "content": [Transcript.text("<system-reminder>r</system-reminder>"),
                                                          Transcript.text("Other skill body")]])
        let r3 = t.request(base: r2, keep: 3, tail: [b, merged])
        t.reply(blocks: [Transcript.text("另一个技能完成")], usage: Transcript.usage(input: 3, output: 3), requestRef: r3)
        _ = a
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let s = try #require(engine.session(id: t.sessionId))
        #expect(s.slashCommandsTriggered == 2)
        #expect(s.slashCommandsExcluded == 2)
        let eps = engine.episodes(sessionId: t.sessionId)
        #expect(eps.map(\.start) == [.typed, .slashCommand, .slashCommand])
        #expect(eps.map(\.commandName) == [nil, "my-skill", "other-skill"])
        #expect(eps.map(\.requests.total) == [1, 1, 1])
    }

    @Test("episode：亲手输入开新 episode；系统注入并入当前 episode；排队输入算插话；报错和权限拒绝分开数")
    func segmentation() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p1 = t.typed("第一条")
        let r1 = t.request(base: nil, keep: 0, tail: [p1])
        let a = t.reply(blocks: [Transcript.toolUse("t1"), Transcript.toolUse("t2")],
                        usage: Transcript.usage(input: 1, output: 1), requestRef: r1)
        let e1 = t.toolResult("t1", "Exit code 1", isError: true)
        let e2 = t.toolResult("t2", "denied", isError: true, extra: ["toolDenialKind": "automode-blocked"])
        let merged = Transcript.hash(["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": "t1", "content": "Exit code 1", "is_error": true],
            ["type": "tool_result", "tool_use_id": "t2", "content": "denied", "is_error": true]]])
        let r2 = t.request(base: r1, keep: 1, tail: [a, merged])           // 并行工具结果合成一条消息
        let b = t.reply(blocks: [Transcript.text("看看")], usage: Transcript.usage(input: 1, output: 1), requestRef: r2)
        let n = t.typed("<task-notification>done</task-notification>", promptId: "sys-1", source: "system",
                        originKind: "task-notification")
        let r3 = t.request(base: r2, keep: 3, tail: [b, n])
        let c = t.reply(blocks: [Transcript.text("收到")], usage: Transcript.usage(input: 1, output: 1), requestRef: r3)
        let q = t.typed("排队输入", source: "queued", originKind: "human")
        let r4 = t.request(base: r3, keep: 5, tail: [c, q])
        let d = t.reply(blocks: [Transcript.text("处理排队")], usage: Transcript.usage(input: 1, output: 1), requestRef: r4)
        let p2 = t.typed("第二条")
        let r5 = t.request(base: r4, keep: 7, tail: [d, p2])
        t.reply(blocks: [Transcript.text("完")], usage: Transcript.usage(input: 1, output: 1), requestRef: r5)
        _ = (e1, e2)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let eps = engine.episodes(sessionId: t.sessionId)
        #expect(eps.map(\.start) == [.typed, .queued, .typed])
        #expect(eps.map(\.requests.total) == [3, 1, 1])
        #expect(eps[0].systemTriggeredTurns == 1)
        #expect(eps[0].interjections == 1)
        #expect(eps[0].toolCalls == 2)
        #expect(eps[0].toolErrors == 1)
        #expect(eps[0].permissionDenials == 1)
        #expect(engine.requests(sessionId: t.sessionId).allSatisfy { $0.unresolvedMessages == 0 })
    }
}
