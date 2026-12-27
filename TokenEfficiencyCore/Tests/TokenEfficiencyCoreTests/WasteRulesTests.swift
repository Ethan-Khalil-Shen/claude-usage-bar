import Foundation
import Testing
@testable import TokenEfficiencyCore

/// 第 2 阶段：浪费分类规则（开发说明第 5 节）。
@Suite("浪费分类")
struct WasteRulesTests {
    private func analysis(_ fx: Fixture, _ sid: String) throws -> (SessionAnalysis, SessionSummary) {
        let engine = try fx.engine()
        engine.backfillSync()
        return (try #require(engine.analysis(sessionId: sid)), try #require(engine.session(id: sid)))
    }

    private func judgments(_ a: SessionAnalysis, _ c: WasteCategory) -> [WasteJudgment] {
        a.judgments.filter { $0.category == c }
    }

    @Test("报错重试和 API 重试；权限拒绝不算；各类别之和等于总量")
    func errorsAndRetries() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("列一下目录")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a1 = t.reply(blocks: [Transcript.toolUse("t1", input: ["command": "ls missing"])],
                         usage: Transcript.usage(input: 10, write1h: 1000, output: 20), requestRef: r1)
        let e1 = t.toolResult("t1", "Exit code 1\nls: missing: No such file", isError: true)
        let r2 = t.request(base: r1, keep: 1, tail: [a1, e1])
        let a2 = t.reply(blocks: [Transcript.toolUse("t2", input: ["command": "ls missing"])],
                         usage: Transcript.usage(input: 10, write1h: 100, read: 1000, output: 20), requestRef: r2)
        let o2 = t.toolResult("t2", "ok")
        let r3 = t.request(base: r2, keep: 3, tail: [a2, o2])
        let a3 = t.reply(blocks: [Transcript.toolUse("t3", input: ["command": "rm x"])],
                         usage: Transcript.usage(input: 10, write1h: 100, read: 1100, output: 20), requestRef: r3)
        let d3 = t.toolResult("t3", "The user doesn't want to proceed", isError: true, extra: ["toolDenialKind": "user_rejected"])
        let r4 = t.request(base: r3, keep: 5, tail: [a3, d3], digest: "D4")          // 没有回复，随后重发
        let r5 = t.request(base: r4, keep: 5, tail: [a3, d3], digest: "D4")
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 100, read: 1200, output: 20),
                requestRef: r5)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let (a, s) = try analysis(fx, t.sessionId)

        let errs = judgments(a, .toolError)
        #expect(errs.count == 1)
        #expect(errs.first?.requestId == K(r1))
        #expect(errs.first?.detail.contains("之后请求 #2 对同一目标重试，成功") == true)
        #expect(errs.first?.records.contains { $0.kind == .toolUse && $0.id == K("t1") } == true)
        // 权限拒绝不算报错重试；API 重试只计次数
        #expect(!errs.contains { $0.requestId == K(r3) })
        let retries = judgments(a, .apiRetry)
        #expect(retries.count == 1 && retries.first?.requestId == K(r4) && retries.first?.weighted == 0)
        // 各类别之和 = 会话加权合计
        #expect(abs(a.byCategory.values.reduce(0, +) - s.weighted) < 1e-6)
        #expect(abs(a.weighted - s.weighted) < 1e-6)
        let w = TokenWeights.standard
        let w1 = 10 * w.input + 1000 * w.cacheWrite1h + 20 * w.output
        #expect(abs((a.byCategory[.toolError] ?? 0) - w1) < 1e-6)
    }

    @Test("时间线的逐条请求（requestParts）：条数等于请求数、按时间先后；各请求的分量加起来等于各类别合计；没有回复的请求分量是空的")
    func requestPartsSumToCategories() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("列一下目录")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a1 = t.reply(blocks: [Transcript.toolUse("t1", input: ["command": "ls missing"])],
                         usage: Transcript.usage(input: 10, write1h: 1000, output: 20), requestRef: r1)
        let e1 = t.toolResult("t1", "Exit code 1\nls: missing: No such file", isError: true)
        let r2 = t.request(base: r1, keep: 1, tail: [a1, e1])
        let a2 = t.reply(blocks: [Transcript.toolUse("t2", name: "Read", input: ["file_path": "/src/Big.swift"])],
                         usage: Transcript.usage(input: 10, write1h: 100, read: 1000, output: 20), requestRef: r2)
        let o2 = t.toolResult("t2", String(repeating: "let value = computeSomething()\n", count: 600))
        let r3 = t.request(base: r2, keep: 3, tail: [a2, o2])
        let a3 = t.reply(blocks: [Transcript.toolUse("t3", input: ["command": "rm x"])],
                         usage: Transcript.usage(input: 10, write1h: 9000, read: 1100, output: 20), requestRef: r3)
        let d3 = t.toolResult("t3", "ok")
        let r4 = t.request(base: r3, keep: 5, tail: [a3, d3], digest: "D4")          // 没有回复，随后重发
        let r5 = t.request(base: r4, keep: 5, tail: [a3, d3], digest: "D4")
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 100, read: 10100, output: 20),
                requestRef: r5)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let (a, _) = try analysis(fx, t.sessionId)
        let engine = try fx.engine()
        let parts = try #require(a.requestParts)
        #expect(parts.count == engine.requests(sessionId: t.sessionId).count && parts.count == 5)
        let times = parts.compactMap { $0.timestamp?.timeIntervalSince1970 }
        #expect(times == times.sorted())
        for c in WasteCategory.allCases {
            let sum = parts.reduce(0.0) { $0 + ($1.parts[c] ?? 0) }
            #expect(abs(sum - (a.byCategory[c] ?? 0)) <= 1e-9 * max(1, abs(sum)), "\(c.rawValue)")
        }
        let empty = parts.filter { $0.status != .answered }
        #expect(!empty.isEmpty && empty.allSatisfy { $0.parts.isEmpty && $0.weighted == 0 })
        #expect(parts.filter { $0.status == .answered }.allSatisfy { $0.weighted > 0 })
        #expect(parts.contains { ($0.parts[.toolError] ?? 0) > 0 })
    }

    @Test("冗余读取：范围相同、结果相同、之前的结果还在上下文里；结果被 compact 去掉后再读不算")
    func redundantRead() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("看一下这个文件")
        let read = ["file_path": "/src/Engine.swift"]
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a1 = t.reply(blocks: [Transcript.toolUse("t1", name: "Read", input: read)],
                         usage: Transcript.usage(input: 10, write1h: 1000), requestRef: r1)
        let o1 = t.toolResult("t1", "1\tfinal class TokenEfficiencyEngine {}")
        let r2 = t.request(base: r1, keep: 1, tail: [a1, o1])
        let a2 = t.reply(blocks: [Transcript.toolUse("t2", name: "Read", input: read)],
                         usage: Transcript.usage(input: 10, write1h: 100, read: 1000), requestRef: r2)
        let o2 = t.toolResult("t2", "1\tfinal class TokenEfficiencyEngine {}")
        let r3 = t.request(base: r2, keep: 3, tail: [a2, o2])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 100, read: 1100), requestRef: r3)
        // compact 之后再读：新链，之前的结果不在上下文里
        t.system("compact_boundary", extra: ["compactMetadata": ["trigger": "auto", "preTokens": 1200, "postTokens": 100]])
        let sum = t.userRecord("摘要", extra: ["isCompactSummary": true])
        let r4 = t.request(base: nil, keep: 0, tail: [sum])
        let a4 = t.reply(blocks: [Transcript.toolUse("t4", name: "Read", input: read)],
                         usage: Transcript.usage(input: 10, write1h: 500), requestRef: r4)
        let o4 = t.toolResult("t4", "1\tfinal class TokenEfficiencyEngine {}")
        let r5 = t.request(base: r4, keep: 1, tail: [a4, o4])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 100, read: 500), requestRef: r5)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let (a, s) = try analysis(fx, t.sessionId)

        let red = judgments(a, .redundantRead)
        #expect(red.contains { $0.requestId == K(r2) && $0.records.contains { $0.id == K("t1") } })
        #expect(!red.contains { $0.requestId == K(r4) })              // compact 之后的再读不算
        #expect(abs(a.byCategory.values.reduce(0, +) - s.weighted) < 1e-6)
    }

    @Test("上下文携带：用相邻两次请求的实际输入差实测大结果的 token，按之后带着它的请求数计")
    func contextCarry() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("跑一下")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a1 = t.reply(blocks: [Transcript.toolUse("t1")], usage: Transcript.usage(input: 10, write1h: 1000), requestRef: r1)
        let big = String(repeating: "x", count: 20_000)
        let o1 = t.toolResult("t1", big)
        // 第二次请求比第一次多 7000 token：这就是新加入的回复和大结果的实测 token
        let r2 = t.request(base: r1, keep: 1, tail: [a1, o1])
        let a2 = t.reply(blocks: [Transcript.text("看完了")], usage: Transcript.usage(input: 10, write1h: 7000, read: 1000),
                         requestRef: r2)
        let p3 = t.typed("继续")
        let r3 = t.request(base: r2, keep: 3, tail: [a2, p3])
        let a3 = t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 50, read: 8000),
                         requestRef: r3)
        let p4 = t.typed("再继续")
        let r4 = t.request(base: r3, keep: 5, tail: [a3, p4])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 50, read: 8050), requestRef: r4)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let (a, s) = try analysis(fx, t.sessionId)

        let carry = judgments(a, .contextCarry)
        #expect(carry.count == 1)
        let c = try #require(carry.first)
        #expect(c.requestId == K(r1))                                  // 记在产生大结果的请求名下
        #expect(c.detail.contains("之后 2 次有回复的请求"))
        // 实测约 7000 token（大结果占了绝大部分），带了 2 次，按这个模型的缓存读取权重（Opus 5.5 是 0.05）
        #expect(c.tokens > 13_800 && c.tokens < 14_001)
        #expect(abs(c.weighted - Double(c.tokens) * WeightTable.standard.weights(for: "claude-opus-5-5").cacheRead) < 1)
        #expect(abs(a.byCategory.values.reduce(0, +) - s.weighted) < 1e-6)
    }

    @Test("缓存重建：闲置超过 1 小时有效期，cache_read 降到 0；被迫重写的部分按 1 小时写入权重计")
    func cacheRebuild() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("开始")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a1 = t.reply(blocks: [Transcript.text("一")], usage: Transcript.usage(input: 10, write1h: 50_000), requestRef: r1)
        let p2 = t.typed("二")
        let r2 = t.request(base: r1, keep: 1, tail: [a1, p2])
        let a2 = t.reply(blocks: [Transcript.text("二")], usage: Transcript.usage(input: 10, write1h: 500, read: 50_000),
                         requestRef: r2)
        t.advance(7200)
        let p3 = t.typed("三")
        let r3 = t.request(base: r2, keep: 3, tail: [a2, p3])
        t.reply(blocks: [Transcript.text("三")], usage: Transcript.usage(input: 10, write1h: 50_600, read: 0), requestRef: r3)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let (a, s) = try analysis(fx, t.sessionId)

        let rb = judgments(a, .cacheRebuild)
        #expect(rb.count == 1)
        let j = try #require(rb.first)
        #expect(j.requestId == K(r3))
        // min(上次输入总量 50510 − 本次 cache_read 0, 本次缓存写入 50600) = 50510，按 1 小时写入权重 2
        #expect(j.tokens == 50_510)
        #expect(abs(j.weighted - 101_020) < 1e-6)
        #expect(j.detail.contains("超过缓存有效期"))
        #expect(abs(a.byCategory.values.reduce(0, +) - s.weighted) < 1e-6)
    }

    @Test("用户中断：被中断的请求计 0 并给记录外估算；同一 episode 里结果被下一条请求去掉的请求计全部 token")
    func userInterrupt() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("改一下配置")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a1 = t.reply(blocks: [Transcript.toolUse("t1")], usage: Transcript.usage(input: 10, write1h: 2000), requestRef: r1)
        let o1 = t.toolResult("t1", "ok")
        let r2 = t.request(base: r1, keep: 1, tail: [a1, o1])        // 没有回复：被中断
        let p2 = t.typed("我是说另一个配置")
        let r3 = t.request(base: r2, keep: 1, tail: [p2])            // 去掉了被中断的那一轮（回复 a1 不在了）
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 100, read: 2000), requestRef: r3)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let (a, s) = try analysis(fx, t.sessionId)

        let ui = judgments(a, .userInterrupt)
        let interrupted = try #require(ui.first { $0.requestId == K(r2) })
        #expect(interrupted.weighted == 0 && !interrupted.countedInTotals)
        #expect(interrupted.detail.contains("以前一条有回复请求的实际 token 为基准"))
        #expect(a.offRecordTokens > 2010)                           // 基准是 r1 的实际输入 2010，再加上新增部分
        let removed = try #require(ui.first { $0.requestId == K(r1) })
        let w = TokenWeights.standard
        #expect(abs(removed.weighted - (10 * w.input + 2000 * w.cacheWrite1h + 50 * w.output)) < 1e-6)
        // 下一条 prompt 紧随中断：episode 0 被纠正，也被中断，标为可疑
        let e0 = try #require(a.episodes.first { $0.metrics.index == 0 })
        #expect(e0.corrected && e0.interrupted && e0.suspicious)
        #expect(e0.correction?.reasons.contains(.afterInterrupt) == true)
        #expect(e0.correction?.reasons.contains(.keyword) == true)  // “我是说”
        #expect(abs(a.byCategory.values.reduce(0, +) - s.weighted) < 1e-6)
    }

    @Test("被推翻的编辑、产出保留率、纠正（下一个 episode 推翻了本 episode 的编辑）")
    func overturnedEdits() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("加两个计算")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let e1 = ["file_path": "/src/Calc.swift", "old_string": "// TODO",
                  "new_string": "let alpha = computeAlpha()\nlet beta = computeBeta()"]
        let a1 = t.reply(blocks: [Transcript.toolUse("e1", name: "Edit", input: e1)],
                         usage: Transcript.usage(input: 10, write1h: 1000), requestRef: r1)
        let o1 = t.toolResult("e1", "The file has been updated")
        let r2 = t.request(base: r1, keep: 1, tail: [a1, o1])
        let a2 = t.reply(blocks: [Transcript.text("好了")], usage: Transcript.usage(input: 10, write1h: 100, read: 1000),
                         requestRef: r2)
        let p2 = t.typed("换成 gamma")
        let r3 = t.request(base: r2, keep: 3, tail: [a2, p2])
        let e2 = ["file_path": "/src/Calc.swift", "old_string": "let alpha = computeAlpha()\nlet beta = computeBeta()",
                  "new_string": "let gamma = computeGamma()"]
        let a3 = t.reply(blocks: [Transcript.toolUse("e2", name: "Edit", input: e2)],
                         usage: Transcript.usage(input: 10, write1h: 100, read: 1100), requestRef: r3)
        let o3 = t.toolResult("e2", "The file has been updated")
        let r4 = t.request(base: r3, keep: 5, tail: [a3, o3])
        t.reply(blocks: [Transcript.text("好了")], usage: Transcript.usage(input: 10, write1h: 100, read: 1200), requestRef: r4)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let (a, s) = try analysis(fx, t.sessionId)

        let ov = judgments(a, .overturnedEdit)
        #expect(ov.count == 1 && ov.first?.requestId == K(r1))
        #expect(ov.first?.records.contains { $0.id == K("e2") && $0.role == "推翻它的编辑" } == true)
        let e0 = try #require(a.episodes.first { $0.metrics.index == 0 })
        let ep1 = try #require(a.episodes.first { $0.metrics.index == 1 })
        #expect(e0.editsApplied == 1 && e0.editsRetained == 0 && e0.retention == 0)
        #expect(ep1.editsApplied == 1 && ep1.retention == 1)
        #expect(e0.corrected && e0.correction?.reasons == [.editsOverturned])
        #expect(abs(a.byCategory.values.reduce(0, +) - s.weighted) < 1e-6)
    }

    @Test("被推翻的编辑：几处编辑改掉的行一样多时，“推翻它的编辑”取最早的那次（不跟着字典顺序变）；同一份数据跑两次，判定逐条相同")
    func overturnedByTieIsFixed() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let names = ["alpha", "beta", "gamma", "delta", "epsilon"]
        let lines = names.map { "let \($0)Value = 1" }
        func edit(_ id: String, _ old: String, _ new: String) -> [String: Any] {
            Transcript.toolUse(id, name: "Edit", input: ["file_path": "/src/Consts.swift", "old_string": old, "new_string": new])
        }
        let p = t.typed("加五个常量")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a1 = t.reply(blocks: [edit("e1", "// TODO", lines.joined(separator: "\n"))],
                         usage: Transcript.usage(input: 10, write1h: 1000), requestRef: r1)
        let o1 = t.toolResult("e1", "The file has been updated")
        // 同一个 episode 里，e2 改掉 e1 写的第一行
        let r2 = t.request(base: r1, keep: 1, tail: [a1, o1])
        let a2 = t.reply(blocks: [edit("e2", lines[0], "let alphaValue = 10")],
                         usage: Transcript.usage(input: 10, write1h: 100, read: 1000), requestRef: r2)
        let o2 = t.toolResult("e2", "The file has been updated")
        let r3 = t.request(base: r2, keep: 3, tail: [a2, o2])
        let a3 = t.reply(blocks: [Transcript.text("好了")], usage: Transcript.usage(input: 10, write1h: 100, read: 1100),
                         requestRef: r3)
        // 下一个 episode 里，e3–e6 各改掉 e1 写的一行：和 e2 一样多（各 1 行），五个打平
        let p2 = t.typed("继续下一个功能")
        let r4 = t.request(base: r3, keep: 5, tail: [a3, p2])
        let a4 = t.reply(blocks: (1..<5).map { edit("e\($0 + 2)", lines[$0], "let \(names[$0])Value = 20") },
                         usage: Transcript.usage(input: 10, write1h: 100, read: 1200), requestRef: r4)
        let o4 = (3...6).map { t.toolResult("e\($0)", "The file has been updated") }
        let r5 = t.request(base: r4, keep: 7, tail: [a4] + o4)
        t.reply(blocks: [Transcript.text("好了")], usage: Transcript.usage(input: 10, write1h: 100, read: 1300), requestRef: r5)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let (a, _) = try analysis(fx, t.sessionId)

        let ov = judgments(a, .overturnedEdit)
        #expect(ov.count == 1)
        let j = try #require(ov.first)
        #expect(j.requestId == K(r1))
        // 打平时取最早的 e2（同一 episode），不是之后 episode 里的 e3–e6；“在哪里被推翻”跟着它定
        #expect(j.records.filter { $0.role == "推翻它的编辑" }.map(\.id) == [K("e2")])
        #expect(j.overturnScope == .sameEpisode)
        // 所以下一个 episode 没有推翻本 episode 的编辑，不算纠正
        let e0 = try #require(a.episodes.first { $0.metrics.index == 0 })
        #expect(!e0.corrected)
        // 同一份数据再跑一次（新的引擎，没有缓存）：判定逐条相同，整个分析结果也逐字节相同
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let again = try #require(try fx.engine().analysis(sessionId: t.sessionId))
        #expect(try enc.encode(again.judgments) == enc.encode(a.judgments))
        #expect(try enc.encode(again) == enc.encode(a))
    }

    @Test("死路探索：读了之后再没提到（路径、文件名、标识符）才算；不计入合计；读图片不算")
    func deadEnd() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("看看这两个文件")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a1 = t.reply(blocks: [Transcript.toolUse("u1", name: "Read", input: ["file_path": "/src/Unused.swift"]),
                                  Transcript.toolUse("u2", name: "Read", input: ["file_path": "/src/Used.swift"])],
                         usage: Transcript.usage(input: 10, write1h: 1000), requestRef: r1)
        let o1 = t.toolResult("u1", "1\tstruct OrphanHelperThing {}")
        let o2 = t.toolResult("u2", "1\tstruct MainEngineCore {}")
        let r2 = t.request(base: r1, keep: 1, tail: [a1, o1, o2])
        let a2 = t.reply(blocks: [Transcript.toolUse("u3", name: "Read", input: ["file_path": "/src/Other.swift"])],
                         usage: Transcript.usage(input: 10, write1h: 100, read: 1000), requestRef: r2)
        let o3 = t.toolResult("u3", "1\tstruct NeverMentionedAgain {}")
        let r3 = t.request(base: r2, keep: 4, tail: [a2, o3])
        let a3 = t.reply(blocks: [Transcript.text("问题在 MainEngineCore 里"),
                                  Transcript.toolUse("u4", input: ["command": "grep -c Engine /src/*.swift"])],
                         usage: Transcript.usage(input: 10, write1h: 100, read: 1100), requestRef: r3)
        // 结果只有一个数字：取不出路径和标识符，没法判断后来有没有用到，不算候选
        t.toolResult("u4", "3")
        let p2 = t.typed("好的，下一个问题")               // episode 结束：之前没被引用的探索定为死路
        let r4 = t.request(base: r3, keep: 6, tail: [a3, p2])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 100, read: 1200), requestRef: r4)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let (a, s) = try analysis(fx, t.sessionId)

        let dead = judgments(a, .deadEnd)
        // r1 的回复里有一个被引用的读取（Used.swift 的标识符被提到），整条请求不算死路；r2 只读了 Other.swift，没再被提到；
        // r3 的 grep 只输出一个数字，不判
        #expect(dead.count == 1 && dead.first?.requestId == K(r2))
        #expect(!dead.contains { $0.requestId == K(r3) })
        #expect(dead.first?.countedInTotals == false)
        #expect(a.byCategory[.deadEnd] == nil)
        #expect(abs(a.byCategory.values.reduce(0, +) - s.weighted) < 1e-6)
    }
}

/// 第 3 阶段：纠正检测和可疑标记（开发说明第 6 节）。
@Suite("纠正和可疑标记")
struct CorrectionTests {
    @Test("纠正关键词：开头的纠正词、句中的强纠正词；去掉粘贴标签；“不要忘了”这类不算")
    func keywords() {
        let r = AnalysisRules.standard
        #expect(CorrectionMatcher.match("不对，应该用另一个文件", rules: r) == "不对")
        #expect(CorrectionMatcher.match("<pasted_content id=\"ab12\"> 不要改这个文件，改那个", rules: r) == "不要")
        #expect(CorrectionMatcher.match("  我刚才说错了，是第二个", rules: r) == "错了")
        #expect(CorrectionMatcher.match("停止 (c) 的测量，不用再测了", rules: r) == "停")
        #expect(CorrectionMatcher.match("No, use the other one", rules: r) == "no")
        #expect(CorrectionMatcher.match("不要忘了提交", rules: r) == nil)
        #expect(CorrectionMatcher.match("now do the next step", rules: r) == nil)
        #expect(CorrectionMatcher.match("请加一个功能，不要改动现有接口", rules: r) == nil)   // 句中的“不要”是约束，不算
        #expect(PromptText.clean("<pasted_content id=\"x\">\n 你好") == "你好")
    }

    @Test("中断后原样重发同一条 prompt：是重试，不算纠正；“不用，……”算纠正")
    func resentAfterInterrupt() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("把面板宽度改成 300")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a1 = t.reply(blocks: [Transcript.toolUse("t1")], usage: Transcript.usage(input: 10, write1h: 1000), requestRef: r1)
        let o1 = t.toolResult("t1", "ok")
        t.request(base: r1, keep: 1, tail: [a1, o1])                    // 被中断
        let p2 = t.typed("把面板宽度改成 300")                            // 原样重发
        let r3 = t.request(base: nil, keep: 0, tail: [p2])
        let a3 = t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 500), requestRef: r3)
        let p3 = t.typed("不用，我自己来")
        let r4 = t.request(base: r3, keep: 2, tail: [a3, p3])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 100, read: 500), requestRef: r4)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let a = try #require(engine.analysis(sessionId: t.sessionId))
        let e0 = try #require(a.episodes.first { $0.metrics.index == 0 })
        #expect(e0.interrupted && !e0.corrected)
        let e1 = try #require(a.episodes.first { $0.metrics.index == 1 })
        #expect(e1.corrected && e1.correction?.keyword == "不用")
    }

    @Test("进程状态：busy 算进行中（即使 10 分钟没写入）；idle 超过 60 秒算中断；刚变成 idle 先算进行中")
    func liveStatus() {
        let now = 2_000_000_000.0
        let stale = now - 3600
        func r(_ s: LiveSessionState?) -> RequestStatus {
            StatusResolver(live: s.map { ["S": $0] } ?? [:], now: now).resolve("open", session: "S", subagent: false,
                                                                               fileMtime: stale)
        }
        #expect(r(LiveSessionState(isBusy: true)) == .inFlight)
        #expect(r(LiveSessionState(isBusy: false, statusUpdatedAt: Date(timeIntervalSince1970: now - 600))) == .interrupted)
        #expect(r(LiveSessionState(isBusy: false, statusUpdatedAt: Date(timeIntervalSince1970: now - 10))) == .inFlight)
        #expect(r(LiveSessionState()) == .interrupted)            // 没有状态字段：看文件 10 分钟内有没有写入
        #expect(r(nil) == .interrupted)                           // 进程已退出
        // 子 agent：主线程空闲时后台子 agent 可能还在跑，文件最近写过就算进行中
        let sub = StatusResolver(live: ["S": LiveSessionState(isBusy: false)], now: now)
        #expect(sub.resolve("open", session: "S", subagent: true, fileMtime: now - 30) == .inFlight)
        #expect(sub.resolve("answered", session: "S", subagent: true, fileMtime: stale) == .answered)
    }

    @Test("进程 busy 时，最后一条请求即使 10 分钟没写入也算进行中，不会被当成中断")
    func busyKeepsInFlight() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("开始")
        t.request(base: nil, keep: 0, tail: [p])
        let url = fx.mainURL(t.sessionId)
        try fx.write(url, t.text)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-1800)], ofItemAtPath: url.path)
        fx.states = [t.sessionId: LiveSessionState(isBusy: true, statusUpdatedAt: Date().addingTimeInterval(-1800))]
        let engine = try fx.engine()
        engine.backfillSync()
        let c = try #require(engine.session(id: t.sessionId)).reconciliation.requests
        #expect(c.inFlight == 1 && c.interrupted == 0)
        #expect(try #require(engine.analysis(sessionId: t.sessionId)).judgments.isEmpty)
    }
}

/// 保留策略：请求级明细保留 90 天，更早的只留会话级和 episode 级汇总。
@Suite("保留策略")
struct RetentionTests {
    private func oldSession(start: Double) -> Transcript {
        let t = Transcript(start: start)
        t.shape()
        let p = t.typed("很久以前的任务")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a1 = t.reply(blocks: [Transcript.toolUse("t1", input: ["command": "ls nope"])],
                         usage: Transcript.usage(input: 10, write1h: 1000, output: 30), requestRef: r1)
        let e1 = t.toolResult("t1", "Exit code 1", isError: true)
        let r2 = t.request(base: r1, keep: 1, tail: [a1, e1])
        t.reply(blocks: [Transcript.text("找不到")], usage: Transcript.usage(input: 10, write1h: 100, read: 1000, output: 20),
                requestRef: r2)
        return t
    }

    @Test("超过保留期的会话：明细删掉，会话、episode、浪费分类和按天用量都还在；之后又有新数据时从头解析")
    func pruneAndResume() throws {
        let fx = try Fixture()
        let old = oldSession(start: Date().timeIntervalSince1970 - 100 * 86_400)
        let url = fx.mainURL(old.sessionId)
        try fx.write(url, old.text)
        let recent = oldSession(start: Date().timeIntervalSince1970 - 86_400)
        try fx.write(fx.mainURL(recent.sessionId), recent.text)

        // 先不清理：记下完整数据
        let full = try fx.engine()
        full.backfillSync()
        let before = try #require(full.session(id: old.sessionId))
        let beforeAnalysis = try #require(full.analysis(sessionId: old.sessionId))
        let beforeDaily = full.dailyUsage(days: 120).flatMap { $0.usageByModel.values }.reduce(TokenUsage.zero, +)
        #expect(!full.requests(sessionId: old.sessionId).isEmpty)

        // 保留 90 天
        fx.retentionDays = 90
        let engine = try fx.engine()
        #expect(engine.pruneExpiredDetails() == 1)
        #expect(engine.requests(sessionId: old.sessionId).isEmpty)
        #expect(!engine.requests(sessionId: recent.sessionId).isEmpty)
        let after = try #require(engine.session(id: old.sessionId))
        #expect(after.totalUsage == before.totalUsage)
        #expect(after.reconciliation == before.reconciliation)
        #expect(after.episodes == before.episodes)
        let a = try #require(engine.analysis(sessionId: old.sessionId))
        #expect(a.isRollup && a.judgments.isEmpty)
        #expect(a.requestParts == nil)                              // 时间线的逐条请求是明细，转成汇总时清掉
        #expect(a.byCategory == beforeAnalysis.byCategory)
        #expect(a.episodes.count == beforeAnalysis.episodes.count)
        #expect(engine.episodes(sessionId: old.sessionId).count == before.episodes)
        let afterDaily = engine.dailyUsage(days: 120).flatMap { $0.usageByModel.values }.reduce(TokenUsage.zero, +)
        #expect(afterDaily == beforeDaily)

        // 隔了很久又 resume：撤掉汇总，从头解析
        let mark = old.lines.count
        old.advance(99 * 86_400)
        let p = old.typed("又回来了")
        let r = old.request(base: nil, keep: 0, tail: [p])
        old.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 5, output: 5), requestRef: r)
        try fx.write(url, old.lines[mark...].map { $0 + "\n" }.joined(), append: true)
        engine.refreshSync()
        engine.backfillSync()
        let resumed = try #require(engine.session(id: old.sessionId))
        #expect(resumed.reconciliation.claudeReplies == before.reconciliation.claudeReplies + 1)
        #expect(!engine.requests(sessionId: old.sessionId).isEmpty)
        #expect(engine.analysis(sessionId: old.sessionId)?.isRollup == false)
        let resumedDaily = engine.dailyUsage(days: 120).flatMap { $0.usageByModel.values }.reduce(TokenUsage.zero, +)
        #expect(resumedDaily.input == beforeDaily.input + 5)
    }
}
