import Foundation
import Testing
@testable import TokenEfficiencyCore

/// 生成摘要（2026-11-07，history-ui 第 7 步）：引擎这一半——摘要临时目录的兜底排除、输入包
@Suite("生成摘要（引擎）")
struct SummaryTests {
    @Test("项目目录名的编码：ASCII 字母、数字以外的字符都换成 -（/、.、_、空格、中文）")
    func encoding() {
        #expect(TokenEfficiencyEngine.projectDirectoryName(forPath: "/private/var/folders/kz/0s_3/T/ClaudeUsageBar-summary/AB12")
                == "-private-var-folders-kz-0s-3-T-ClaudeUsageBar-summary-AB12")
        #expect(TokenEfficiencyEngine.projectDirectoryName(forPath: "/Users/me/文件 a.b") == "-Users-me----a-b")
    }

    @Test("找会话文件时跳过排除的项目目录：回填、全部刷新、按会话刷新都不读；名字里只是含 ClaudeUsageBar-summary 的照常读")
    func excludedProjectDirectories() throws {
        let fx = try Fixture()
        let prefix = TokenEfficiencyEngine.projectDirectoryName(forPath: "/var/folders/x/T/ClaudeUsageBar-summary/")
        func session(_ dir: String, _ text: String) throws -> String {
            let t = Transcript(start: 1_800_000_000)
            t.shape()
            let p = t.typed(text)
            let r = t.request(base: nil, keep: 0, tail: [p])
            t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 100), requestRef: r)
            try fx.write(fx.projects.appendingPathComponent(dir).appendingPathComponent("\(t.sessionId).jsonl"), t.text)
            return t.sessionId
        }
        let excluded = try session(prefix + "0F6A2C", "摘要的调用")
        let lookalike = try session("-Users-me-ClaudeUsageBar-summary-notes", "我自己的文件夹")
        let normal = try session(fx.project, "平常的会话")
        var c = TokenEfficiencyEngine.Configuration.standard()
        c.projectRoots = [fx.projects]
        c.databaseURL = fx.dbURL
        c.sessionsDirectory = fx.root.appendingPathComponent("sessions")
        c.pauseBetweenFiles = 0
        c.liveSessions = { [] }
        c.autoStartPDFScan = false
        c.autoStartHistoryBackfill = false
        c.excludedProjectDirectoryPrefixes = [prefix]
        let engine = try TokenEfficiencyEngine(configuration: c)
        engine.backfillSync()
        engine.refreshSync()
        engine.refreshSync(sessions: [excluded, lookalike, normal])
        let ids = Set(engine.sessions().map(\.sessionId))
        #expect(!ids.contains(excluded))
        #expect(ids.contains(lookalike) && ids.contains(normal))
        #expect(engine.billingReplies(from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: 2_000_000_000))
            .allSatisfy { $0.sessionId != excluded })
        // 不排除时三个都读（同一份文件，换一个库）
        var c2 = c
        c2.databaseURL = fx.root.appendingPathComponent("db2.sqlite")
        c2.excludedProjectDirectoryPrefixes = []
        let all = try TokenEfficiencyEngine(configuration: c2)
        all.backfillSync()
        #expect(Set(all.sessions().map(\.sessionId)) == [excluded, lookalike, normal])
    }

    @Test("摘要的输入：每轮 prompt 的开头（粘贴的内容整段去掉、截到给的字数）、这一轮主线程最后一段回复的开头；标题、改过的文件、工具统计、字符 / token")
    func input() throws {
        let fx = try Fixture()
        let t = Transcript(start: 1_800_000_000)
        t.shape()
        // 第 1 轮：带粘贴内容的 prompt → 读文件 → 一条回复两段文字（最后一段是结论）
        let p1 = t.typed("<pasted_content id=\"p\">\n很长的日志\n</pasted_content id=\"p\">\n请看看这个报错，\n顺便检查 A.swift")
        let r1 = t.request(base: nil, keep: 0, tail: [p1])
        let a1 = t.reply(blocks: [Transcript.toolUse("t1", name: "Read", input: ["file_path": "/src/A.swift"])],
                         usage: Transcript.usage(input: 10, write1h: 300), requestRef: r1)
        let o1 = t.toolResult("t1", "1\tlet a = 1")
        let r2 = t.request(base: r1, keep: 1, tail: [a1, o1])
        let fin1 = t.reply(blocks: [Transcript.text("先读了 A.swift。"), Transcript.text("结论：第 1 行没问题，报错来自别处。")],
                           usage: Transcript.usage(input: 10, write1h: 50, read: 300), requestRef: r2)
        // 第 2 轮：很长的 prompt、很长的结论（看截断）
        let p2 = t.typed(String(repeating: "很长的第二轮。", count: 60))
        let r3 = t.request(base: r2, keep: 3, tail: [fin1, p2])
        let a3 = t.reply(blocks: [Transcript.toolUse("t2", name: "Read", input: ["file_path": "/src/B.swift"])],
                         usage: Transcript.usage(input: 10, write1h: 300, read: 350), requestRef: r3)
        let o3 = t.toolResult("t2", "1\tlet b = 2")
        let r4 = t.request(base: r3, keep: 5, tail: [a3, o3])
        t.reply(blocks: [Transcript.text("第二轮中间的话"), Transcript.text(String(repeating: "第二轮的结论很长。", count: 60))],
                usage: Transcript.usage(input: 10, write1h: 20, read: 650), requestRef: r4)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let input = try #require(engine.summaryInput(sessionId: t.sessionId, promptChars: 200, replyChars: 30))
        #expect(input.episodes.count == 2)
        #expect(input.episodes[0].prompt == "请看看这个报错， 顺便检查 A.swift")
        #expect(input.episodes[0].reply == "结论：第 1 行没问题，报错来自别处。")
        #expect(input.episodes[1].prompt?.count == 200 && input.episodes[1].reply?.count == 30)
        #expect(input.episodes.allSatisfy { !($0.prompt ?? "").contains("很长的日志") })
        #expect(input.tools["Read"]?.calls == 2)
        // 读不到会话文件（被清理了）：各轮的文字是 nil，固定部分还在
        try FileManager.default.removeItem(at: fx.mainURL(t.sessionId))
        let gone = try #require(engine.summaryInput(sessionId: t.sessionId))
        #expect(gone.episodes.count == 2 && gone.episodes.allSatisfy { $0.prompt == nil && $0.reply == nil })
        #expect(engine.summaryInput(sessionId: "no-such-session") == nil)
    }
}
