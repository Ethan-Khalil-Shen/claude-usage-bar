import Foundation
import Testing
@testable import TokenEfficiencyCore

/// 按会话刷新（`refreshSync(sessions:)`）：窗口面板每次刷新只读开着的窗口用到的会话。
@Suite("按会话刷新")
struct SessionRefreshTests {
    private func session(_ text: String, id: String) -> Transcript {
        let t = Transcript()
        t.shape()
        let p = t.typed(text)
        let r = t.request(base: nil, keep: 0, tail: [p])
        t.reply(id: id, blocks: [Transcript.text("答")], usage: Transcript.usage(input: 1, output: 2), requestRef: r,
                extra: ["requestId": "req_" + id])
        return t
    }

    @Test("按会话找到的文件和全量扫描里这些会话的文件逐项相同（含 fork 子 agent、meta、没有主记录的会话；跳过 memory、隐藏文件、不是 agent- 开头的）")
    func sameFilesAsFullScan() throws {
        let fx = try Fixture()
        let proj = fx.projects.appendingPathComponent(fx.project)
        let other = fx.projects.appendingPathComponent("-tmp-other-project")
        try fx.write(proj.appendingPathComponent("S1.jsonl"), "{}\n")
        try fx.write(fx.subagentURL("S1", "a1"), "{}\n")
        try fx.writeMeta("S1", "a1", ["toolUseId": "t1"])
        try fx.write(fx.subagentURL("S1", "f1"), "{}\n")
        try fx.writeMeta("S1", "f1", ["toolUseId": "t2", "isFork": true])
        try fx.write(proj.appendingPathComponent("S1/subagents/notes.jsonl"), "{}\n")          // 不是 agent- 开头：不算
        try fx.write(proj.appendingPathComponent("S1/subagents/.agent-x.jsonl"), "{}\n")
        try fx.write(proj.appendingPathComponent("S2/subagents/agent-b1.jsonl"), "{}\n")     // 只有子 agent、没有主记录
        try fx.write(proj.appendingPathComponent("memory/subagents/agent-m.jsonl"), "{}\n")  // memory 目录：不算
        try fx.write(proj.appendingPathComponent(".hidden.jsonl"), "{}\n")
        try fx.write(other.appendingPathComponent("S3.jsonl"), "{}\n")
        try fx.write(other.appendingPathComponent("S3/subagents/agent-c1.jsonl"), "{}\n")

        let full = Discovery.scan(roots: [fx.projects]).sorted { $0.path < $1.path }
        let sessions = Set(full.map(\.sessionId))
        #expect(sessions == ["S1", "S2", "S3"])
        let located = Discovery.locate(sessions: sessions.union(["S9"]), roots: [fx.projects])
        #expect(located["S9"] == nil)                                                     // 还没有文件的会话
        let partial = Discovery.scan(sessions: sessions, projects: located).sorted { $0.path < $1.path }
        #expect(partial == full)
        #expect(full.filter { $0.kind == .subagent }.count == 4)
        #expect(full.first { $0.agentId == "f1" }?.metaPath != nil)
    }

    @Test("只读指定会话的新内容；别的会话等全量刷新再读")
    func onlyGivenSessions() throws {
        let fx = try Fixture()
        let a = session("A", id: "msg_a1"), b = session("B", id: "msg_b1")
        try fx.write(fx.mainURL(a.sessionId), a.text)
        try fx.write(fx.mainURL(b.sessionId), b.text)
        let engine = try fx.engine()
        engine.backfillSync()

        for (t, id) in [(a, "msg_a2"), (b, "msg_b2")] {
            let r = t.request(base: nil, keep: 0, tail: [t.typed("再来")])
            t.reply(id: id, blocks: [Transcript.text("答")], usage: Transcript.usage(input: 1, output: 3), requestRef: r,
                    extra: ["requestId": "req_" + id])
            try fx.write(fx.mainURL(t.sessionId), t.text)
        }
        let c = engine.refreshSync(sessions: [a.sessionId])
        #expect(c.sessionIds == [a.sessionId])
        #expect(engine.session(id: a.sessionId)?.reconciliation.claudeReplies == 2)
        #expect(engine.session(id: b.sessionId)?.reconciliation.claudeReplies == 1)     // B 还没读

        engine.refreshSync()
        #expect(engine.session(id: b.sessionId)?.reconciliation.claudeReplies == 2)
        #expect(engine.session(id: b.sessionId)?.reconciliation.holds == true)
    }

    @Test("回填之后才出现的会话（新开的窗口、/clear 后的新会话）：主记录、子 agent、fork 子 agent 都读到；还没有文件的会话先跳过")
    func newSessionWithSubagents() throws {
        let fx = try Fixture()
        let a = session("已有的会话", id: "msg_a1")
        try fx.write(fx.mainURL(a.sessionId), a.text)
        let engine = try fx.engine()
        engine.backfillSync()

        // 新会话 N：派出普通子 agent n1 和 fork 子 agent nf
        let n = Transcript(start: 1_800_001_000)
        n.shape()
        let p = n.typed("派两个子 agent")
        let r1 = n.request(base: nil, keep: 0, tail: [p])
        let a1 = n.reply(id: "msg_n1", blocks: [Transcript.toolUse("toolu_n1", name: "Agent", input: ["prompt": "x"])],
                         usage: Transcript.usage(input: 5, output: 5), requestRef: r1, extra: ["requestId": "req_n1"])
        let tr1 = n.toolResult("toolu_n1", "已启动")
        let r2 = n.request(base: r1, keep: 1, tail: [a1, tr1])
        n.reply(id: "msg_n2", blocks: [Transcript.toolUse("toolu_nf", name: "Agent", input: ["prompt": "y"])],
                usage: Transcript.usage(input: 6, output: 6), requestRef: r2, extra: ["requestId": "req_n2"])
        let sub = Transcript(sessionId: n.sessionId, agentId: "n1", start: 1_800_001_100)
        let s1 = sub.request(base: nil, keep: 0, tail: [sub.userRecord("子任务")])
        sub.reply(id: "msg_s1", blocks: [Transcript.text("完成")], usage: Transcript.usage(input: 7, output: 7), requestRef: s1,
                  extra: ["requestId": "req_s1"])
        let fork = Transcript(sessionId: n.sessionId, agentId: "nf", start: 1_800_001_200)
        fork.raw(["type": "fork-context-ref", "agentId": "nf", "parentSessionId": n.sessionId, "parentLastUuid": "u", "contextLength": 1])
        fork.reply(id: "msg_f1", blocks: [Transcript.text("fork 自己的回复")], usage: Transcript.usage(input: 8, output: 8),
                   requestRef: "missing-f1", extra: ["requestId": "req_f1"])
        try fx.write(fx.mainURL(n.sessionId), n.text)
        try fx.write(fx.subagentURL(n.sessionId, "n1"), sub.text)
        try fx.writeMeta(n.sessionId, "n1", ["toolUseId": "toolu_n1", "agentType": "general-purpose", "spawnDepth": 1])
        try fx.write(fx.subagentURL(n.sessionId, "nf"), fork.text)
        try fx.writeMeta(n.sessionId, "nf", ["toolUseId": "toolu_nf", "isFork": true, "spawnDepth": 1])

        // 还没发第一条消息的窗口：会话没有文件，跳过，不报错
        engine.refreshSync(sessions: [n.sessionId, "no-file-yet"])
        let s = try #require(engine.session(id: n.sessionId))
        #expect(s.subagents.count == 2)
        #expect(s.subagents.usage.input == 15)                  // n1 的 7 + fork 自己的 8
        #expect(s.reconciliation.repliesWithoutRequest == 1)     // fork 自己的回复：没有请求记录，只算一次
        #expect(s.reconciliation.holds)
        let eps = engine.episodes(sessionId: n.sessionId)
        #expect(eps.first { $0.start == .typed }?.subagents.count == 2)

        // 那个窗口后来发了第一条消息：下一次按会话刷新就找到它的文件
        let late = session("后来才有文件", id: "msg_l1")
        try fx.write(fx.mainURL(late.sessionId), late.text)
        engine.refreshSync(sessions: [late.sessionId])
        #expect(engine.session(id: late.sessionId)?.reconciliation.claudeReplies == 1)
    }
}
