import Foundation
import Testing
@testable import TokenEfficiencyCore

/// 手动评审（开发说明“手动触发 LLM 评审”，2026-11-08）：三张新表、读一轮的材料。
@Suite("手动评审")
struct ReviewTests {
    private func review(_ sid: String, _ episode: Int, at t: Double, verdict: String = "neutral", cost: Double? = 0.01,
                        suggestion: String = "") -> PromptReview {
        PromptReview(sessionId: sid, episode: episode, createdAt: Date(timeIntervalSince1970: t), promptId: "p\(episode)",
                     inputVersion: 1, model: "claude-haiku-5-5", verdict: verdict,
                     issues: [.init(type: "missing_context", evidence: "没说是哪个文件")], modelSideError: "", rewrite: "改写",
                     claudeMdSuggestion: suggestion, confidence: "medium",
                     usageByModel: ["claude-haiku-5-5": TokenUsage(input: 10, cacheWrite1h: 3000, output: 2000)], weighted: 1.5,
                     cost: cost, reportedCost: cost)
    }

    @Test("评审存进库、按轮取、每轮取最新一条、删掉一轮的全部；没成功的调用和累计")
    func storage() throws {
        let fx = try Fixture()
        let engine = try fx.engine()
        try engine.saveReview(review("s1", 2, at: 1_000))
        try engine.saveReview(review("s1", 2, at: 2_000, verdict: "misleading", suggestion: "先说要改哪个文件"))
        try engine.saveReview(review("s1", -1, at: 1_500))
        try engine.saveReview(review("s2", 0, at: 3_000, cost: nil))

        let all = engine.reviews(sessionId: "s1")
        #expect(all.map(\.episode) == [-1, 2, 2] && all.map { $0.createdAt.timeIntervalSince1970 } == [1_500, 1_000, 2_000])
        #expect(all.last?.issues == [.init(type: "missing_context", evidence: "没说是哪个文件")])
        #expect(all.last?.usageByModel["claude-haiku-5-5"]?.cacheWrite1h == 3000 && all.last?.promptId == "p2")
        let latest = engine.latestReviews(since: Date(timeIntervalSince1970: 0))
        #expect(latest.count == 3)                                   // s1 第 2 轮只取最新一条
        #expect(latest.first { $0.sessionId == "s1" && $0.episode == 2 }?.verdict == "misleading")
        #expect(engine.latestReviews(since: Date(timeIntervalSince1970: 2_500)).map(\.sessionId) == ["s2"])

        try engine.recordFailedCall(FailedLLMCall(createdAt: Date(timeIntervalSince1970: 1_200), kind: "review", sessionId: "s1",
                                                  episode: 2, outcome: "bad_output", message: "回答里没有 JSON",
                                                  usageByModel: ["claude-haiku-5-5": TokenUsage(input: 5, output: 9)],
                                                  cost: 0.002, reportedCost: 0.002))
        try engine.recordFailedCall(FailedLLMCall(createdAt: Date(timeIntervalSince1970: 1_300), kind: "summary", sessionId: "s1",
                                                  episode: nil, outcome: "cancelled", message: "已取消",
                                                  usageByModel: [:], cost: nil, reportedCost: nil))
        let t = engine.llmCallTotals(from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: 10_000))
        #expect(t.reviews == 4 && abs(t.reviewCost - 0.03) < 1e-12)  // 没有金额的那条算次数、不算钱
        #expect(t.summaries == 0 && t.failed == 2 && abs(t.failedCost - 0.002) < 1e-12 && t.failedUnknown == 1)
        #expect(t.count == 6 && abs(t.cost - 0.032) < 1e-12)
        let early = engine.llmCallTotals(from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: 1_250))
        #expect(early.reviews == 1 && early.failed == 1 && early.failedUnknown == 0)

        try engine.deleteReviews(sessionId: "s1", episode: 2)
        #expect(engine.reviews(sessionId: "s1").map(\.episode) == [-1])
        #expect(engine.reviews(sessionId: "s2").count == 1)
    }

    @Test("旧库打开后自动有三张新表；按结构版本 8 原来的建表 SQL 再打开（回退到旧版）不报错，评审和删掉的那条的花费还在")
    func oldDatabases() throws {
        let fx = try Fixture()
        do {
            let engine = try fx.engine()
            try engine.saveReview(review("s1", 1, at: 1_000))
        }
        try fx.downgradeToV7()
        do {
            let engine = try fx.engine()                              // 7 → 8 迁移，再跑一遍建表
            #expect(engine.reviews(sessionId: "s1").isEmpty)         // 降级时删了表：迁移后是空的新表
            try engine.saveReview(review("s1", 1, at: 2_000))
            try engine.saveReview(review("s1", 2, at: 3_000))
            try engine.deleteReviews(sessionId: "s1", episode: 2)    // 花费挪进 llm_cost_archive：第三张表也建出来了
            #expect(engine.llmCallTotals(from: .distantPast, to: .distantFuture).reviews == 2)
        }
        // 回退：结构版本 8 的旧引擎每次打开跑的是不带这三张表的建表 SQL，表在那里它不碰
        let db = try SQLiteDB(path: fx.dbURL.path)
        let oldSQL = Schema.sql.replacingOccurrences(of: Schema.reviewSQL, with: "")
        #expect(oldSQL != Schema.sql)
        try db.exec(oldSQL)
        try db.exec("INSERT OR REPLACE INTO meta(key, value) VALUES ('schema_version', '8')")
        let engine = try fx.engine()
        #expect(engine.reviews(sessionId: "s1").count == 1)
        let totals = engine.llmCallTotals(from: .distantPast, to: .distantFuture)
        #expect(totals.reviews == 2 && abs(totals.reviewCost - 0.02) < 1e-12)
    }

    /// 一个三轮的会话：第 2 轮是要评审的那条
    private func threeRounds(_ t: Transcript, lastEndsWithTool: Bool = false) {
        t.shape()
        let p1 = t.typed("先看看这个目录")
        let r1 = t.request(base: nil, keep: 0, tail: [p1])
        t.reply(blocks: [Transcript.text("好的，看完了")], usage: Transcript.usage(input: 10, output: 5), requestRef: r1)
        let body = "把导出改成 CSV\n不要动测试\n<pasted_content id=\"a\">" + String(repeating: "x", count: 50) + "</pasted_content id=\"a\">\n就这些"
        let p2 = t.userRecord([["type": "text", "text": body],
                               ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": "iVBORw0KGgo="]]],
                              extra: ["promptSource": "typed", "origin": ["kind": "human"], "promptId": "p-two"])
        let r2 = t.request(base: nil, keep: 0, tail: [p2])
        let a1 = t.reply(blocks: [["type": "thinking", "thinking": "先读导出的代码", "signature": "s"],
                                  Transcript.toolUse("t1", name: "Read", input: ["file_path": "/tmp/fixture/Export.swift"]),
                                  Transcript.toolUse("t2", name: "Bash", input: ["command": "swift   test\n--filter Export"]),
                                  Transcript.toolUse("t3", name: "Edit", input: ["file_path": "/tmp/fixture/Tests.swift"])],
                         usage: Transcript.usage(input: 20, output: 30), requestRef: r2)
        let e1 = t.toolResult("t1", "内容")
        let e2 = t.toolResult("t2", "error: 1 test failed\n  at Export", isError: true)
        let e3 = t.toolResult("t3", "The user doesn't want to proceed", isError: true, extra: ["toolDenialKind": "user_rejected"])
        let r3 = t.request(base: r2, keep: 1, tail: [a1, e1, e2, e3])
        t.reply(blocks: [Transcript.text("改好了：导出\n现在是 CSV。")], usage: Transcript.usage(input: 5, output: 8), requestRef: r3)
        let p3 = t.typed("不对，测试也要改")
        let r4 = t.request(base: nil, keep: 0, tail: [p3])
        if lastEndsWithTool {
            t.reply(blocks: [Transcript.toolUse("t4")], usage: Transcript.usage(input: 5, output: 8), requestRef: r4)
        } else {
            t.reply(blocks: [Transcript.toolUse("t4")], usage: Transcript.usage(input: 5, output: 8), requestRef: r4)
            t.userRecord("[Request interrupted by user for tool use]")
        }
    }

    @Test("一轮的材料：本条全文（粘贴换成字数、图片写张数、保留换行）、前后各一条、工具调用和结果、最后一段回复、思考的开头")
    func episodeMaterials() throws {
        let fx = try Fixture()
        let t = Transcript()
        threeRounds(t)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let eps = engine.episodes(sessionId: t.sessionId).filter { $0.start != .preamble }
        #expect(eps.count == 3)
        let second = try #require(eps.dropFirst().first)
        let input = try engine.reviewInput(sessionId: t.sessionId, episodeIndex: second.index).get()
        #expect(input.prompt == "把导出改成 CSV\n不要动测试\n[粘贴了 50 字]\n就这些\n[图片 1 张]")
        #expect(input.promptId == "p-two")
        #expect(input.previousPrompt == "先看看这个目录" && input.nextPrompt == "不对，测试也要改")
        #expect(input.steps == [
            .tool(ReviewToolLine(name: "Read", target: "/tmp/fixture/Export.swift", outcome: .ok, errorText: nil)),
            .tool(ReviewToolLine(name: "Bash", target: "swift test --filter Export", outcome: .error, errorText: "error: 1 test failed at Export")),
            .tool(ReviewToolLine(name: "Edit", target: "/tmp/fixture/Tests.swift", outcome: .denied, errorText: "The user doesn't want to proceed")),
        ])
        #expect(input.lastReply == "改好了：导出 现在是 CSV。" && input.thinking == "先读导出的代码" && input.finished)
        #expect(input.cwd == "/tmp/fixture")

        // 最后一轮：被中断（算结束了），没有下一条
        let third = try engine.reviewInput(sessionId: t.sessionId, episodeIndex: try #require(eps.last).index).get()
        #expect(third.nextPrompt == nil && third.finished && third.steps.last == .interrupted && third.lastReply.isEmpty)
        #expect(third.previousPrompt?.hasPrefix("把导出改成 CSV") == true)
        // 第一轮没有前一条
        #expect(try engine.reviewInput(sessionId: t.sessionId, episodeIndex: eps[0].index).get().previousPrompt == nil)
        // 没有这一轮、没有这个会话
        #expect(engine.reviewInput(sessionId: t.sessionId, episodeIndex: 99) == .failure(.noEpisode))
        #expect(engine.reviewInput(sessionId: "nope", episodeIndex: 0) == .failure(.noSession))
        // 会话文件被清理了
        try FileManager.default.removeItem(at: fx.mainURL(t.sessionId))
        #expect(engine.reviewInput(sessionId: t.sessionId, episodeIndex: second.index) == .failure(.fileGone))
    }

    @Test("最后一轮停在工具调用上（还没有最后的回复）：没结束；下一条输入已经写进文件、引擎还没读到时算结束")
    func unfinished() throws {
        let fx = try Fixture()
        let t = Transcript()
        threeRounds(t, lastEndsWithTool: true)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let eps = engine.episodes(sessionId: t.sessionId).filter { $0.start != .preamble }
        let last = try engine.reviewInput(sessionId: t.sessionId, episodeIndex: try #require(eps.last).index).get()
        #expect(!last.finished && last.steps == [.tool(ReviewToolLine(name: "Bash", target: "ls", outcome: .noResult, errorText: nil))])
        #expect(try engine.reviewInput(sessionId: t.sessionId, episodeIndex: eps[1].index).get().finished)
        // 下一条输入写进了文件、引擎还没读到（没有刷新）：最后一轮读到那一行就停，算结束了
        _ = t.typed("下一条")
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let stopped = try engine.reviewInput(sessionId: t.sessionId, episodeIndex: try #require(eps.last).index).get()
        #expect(stopped.finished && stopped.steps == last.steps && stopped.nextPrompt == "下一条")
    }

    @Test("删掉的评审、摘要：花费挪进 llm_cost_archive，累计和按会话的花费照算")
    func archivedCosts() throws {
        let fx = try Fixture()
        let engine = try fx.engine()
        try engine.saveReview(review("s1", 2, at: 1_000))
        try engine.saveReview(review("s1", 2, at: 2_000))
        try engine.saveReview(review("s1", -1, at: 3_000))
        try engine.saveSummary(GeneratedSummary(sessionId: "s1", createdAt: Date(timeIntervalSince1970: 4_000), model: "claude-haiku-5-5",
                                                text: "摘要", keywords: [], inputVersion: 2, usageByModel: [:], weighted: 0, cost: 0.002,
                                                reportedCost: 0.002))
        let range = (Date(timeIntervalSince1970: 0), Date(timeIntervalSince1970: 10_000))
        let before = engine.llmCallTotals(from: range.0, to: range.1)
        try engine.deleteReviews(sessionId: "s1", episode: 2)
        try engine.deleteSummary(sessionId: "s1", createdAt: Date(timeIntervalSince1970: 4_000))
        let after = engine.llmCallTotals(from: range.0, to: range.1)
        #expect(engine.reviews(sessionId: "s1").map(\.episode) == [-1] && engine.summaries(sessionId: "s1").isEmpty)
        #expect(after == before && after.reviews == 3 && abs(after.reviewCost - 0.03) < 1e-12 && after.summaries == 1)
        let by = try #require(engine.llmCostsBySession(sessionIds: ["s1", "s2"])["s1"])
        #expect(by.reviews == 3 && abs(by.reviewCost - 0.03) < 1e-12 && by.summaries == 1 && abs(by.summaryCost - 0.002) < 1e-12)
        #expect(engine.llmCostsBySession(sessionIds: ["s2"]).isEmpty)
        // 会话很多时分批查（一批 2,000 个），结果一样
        let many = engine.llmCostsBySession(sessionIds: (0..<4_500).map { "x\($0)" } + ["s1", "s2"])
        #expect(many.count == 1 && many["s1"]?.reviews == 3 && many["s1"]?.summaries == 1)
    }

    @Test("评审用的 prompt 全文（原文与改写）：粘贴写字数；中断没留标记的轮次过程里补一行、也算结束了")
    func promptsAndUnmarkedInterrupt() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p0 = t.typed("开头<pasted_content id=\"z\">abcdef</pasted_content id=\"z\">")
        let r0 = t.request(base: nil, keep: 0, tail: [p0])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, output: 5), requestRef: r0)
        // 第二轮：请求发出去以后没有回复、也没留中断的那行字（按了 Esc），接着就是第三轮
        let p1 = t.typed("第二轮")
        _ = t.request(base: nil, keep: 0, tail: [p1])
        let p2 = t.typed("第三轮")
        let r2 = t.request(base: nil, keep: 0, tail: [p2])
        t.reply(blocks: [Transcript.text("完成")], usage: Transcript.usage(input: 10, output: 5), requestRef: r2)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let a = try #require(engine.analysis(sessionId: t.sessionId))
        let eps = a.episodes.filter { $0.metrics.start != .preamble }
        #expect(eps.count == 3)
        let texts = engine.reviewPrompts(sessionId: t.sessionId, episodeIndices: Set(eps.map(\.metrics.index)))
        #expect(texts[eps[0].metrics.index] == "开头[粘贴了 6 字]" && texts[eps[2].metrics.index] == "第三轮")
        #expect(eps[1].interrupted)
        let second = try engine.reviewInput(sessionId: t.sessionId, episodeIndex: eps[1].metrics.index).get()
        #expect(second.steps.last == .interruptedUnmarked && second.finished)
    }

    @Test("文件被改写、引擎还没重新读（这一轮那一行的 promptId 对不上）：不拿别的记录当这一轮")
    func fileChanged() throws {
        let fx = try Fixture()
        func build(_ sid: String) -> Transcript {
            let t = Transcript(sessionId: sid)
            t.shape()
            let p = t.typed("同样长的一句")
            let r = t.request(base: nil, keep: 0, tail: [p])
            t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, output: 5), requestRef: r)
            return t
        }
        let t = build(UUID().uuidString.lowercased())
        let url = fx.mainURL(t.sessionId)
        try fx.write(url, t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let index = try #require(engine.analysis(sessionId: t.sessionId)?.episodes.first { $0.metrics.start == .typed }).metrics.index
        #expect((try? engine.reviewInput(sessionId: t.sessionId, episodeIndex: index).get()) != nil)
        // 结构一样、promptId 不一样的内容原地写回（没有刷新）
        try fx.write(url, build(t.sessionId).text)
        #expect(engine.reviewInput(sessionId: t.sessionId, episodeIndex: index) == .failure(.fileChanged))
    }

    @Test("文件路径：主目录换成 ~，太长时留结尾")
    func paths() {
        let home = NSHomeDirectory()
        #expect(ReviewText.path(home + "/a/b/c.swift", 80) == "~/a/b/c.swift")
        let long = home + "/" + String(repeating: "d/", count: 60) + "File.swift"
        let short = ReviewText.path(long, 80)
        #expect(short.count == 80 && short.hasPrefix("…") && short.hasSuffix("/File.swift"))
    }

    @Test("粘贴没有结束标签时到结尾都算粘贴；只有粘贴、只有图片")
    func pasteEdgeCases() {
        #expect(ReviewText.prompt(texts: ["看这个<pasted_content id=\"b\">abc"], images: 0) == "看这个[粘贴了 3 字]")
        #expect(ReviewText.prompt(texts: ["<pasted_content id=\"c\">abcd</pasted_content id=\"c\">"], images: 0) == "[粘贴了 4 字]")
        #expect(ReviewText.prompt(texts: [], images: 2) == "[图片 2 张]")
        #expect(ReviewText.flat("a\n\n b\tc", 3) == "a b")
    }
}
