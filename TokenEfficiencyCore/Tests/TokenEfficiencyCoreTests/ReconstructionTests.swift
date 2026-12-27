import Foundation
import Testing
@testable import TokenEfficiencyCore

extension Transcript {
    /// 只写回复的一行（测试交错写入时用）。
    func replyLine(id: String, index: Int, block: [String: Any], usage: [String: Any], requestRef: String) {
        raw(["type": "assistant", "uuid": UUID().uuidString.lowercased(), "sessionId": sessionId,
             "timestamp": "2027-01-01T00:00:0\(index).000Z", "requestRef": requestRef, "apiBlockIndex": index,
             "requestId": "req_x", "isSidechain": false,
             "message": ["id": id, "type": "message", "role": "assistant", "model": "claude-opus-5-5",
                         "content": [block], "usage": usage, "stop_reason": "tool_use"]])
    }
}

@Suite("上下文还原")
struct ReconstructionTests {
    /// 一段确定的“随机”文字（只用 ASCII，字符数等于字节数）。
    private func filler(_ n: Int, seed: Int) -> String {
        let words = ["alpha", "beta", "gamma", "delta", "token", "cache", "read", "write", "file", "line"]
        var s = ""
        var x = UInt64(seed &* 2_654_435_761 &+ 1)
        while s.count < n {
            x = x &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            s += words[Int(x >> 33) % words.count] + " "
        }
        return String(s.prefix(n))
    }

    @Test("还原出的上下文大小和 usage 输入 token 高度相关；每条请求的消息数和 base/keep/tail 一致")
    func chainCorrelation() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let shapeChars = Transcript.json(["system": [["type": "text", "text": "You are Claude Code."]],
                                          "tools": [["name": "Bash", "description": "run"]]]).utf8.count
        var ctx: [[String: Any]] = []          // 测试自己记账的消息列表
        func size(_ msgs: [[String: Any]]) -> Int { msgs.reduce(shapeChars) { $0 + Transcript.json($1).utf8.count } }
        let firstPrompt = "start " + filler(200, seed: 0)
        let p = t.typed(firstPrompt)
        let firstSys: [String: Any] = ["role": "system", "content": [Transcript.text(filler(300, seed: 1))]]
        let sys = t.blob(firstSys)
        var prev = t.request(base: nil, keep: 0, tail: [p, sys])
        ctx = [["role": "user", "content": firstPrompt], firstSys]
        var expectedCounts = [ctx.count]
        for i in 1..<40 {
            // 回复：输入 token = 上下文字符数 ÷ 2.8，带 ±0.5% 的噪声
            let noise = 1 + Double((i * 37) % 11 - 5) / 1000
            let tokens = Int(Double(size(ctx)) / 2.8 * noise)
            let blocks: [[String: Any]] = [Transcript.text(filler(50 + (i * 97) % 900, seed: i)),
                                           Transcript.toolUse("toolu_\(i)", input: ["command": filler(40, seed: i + 1000)])]
            let reply = t.reply(blocks: blocks, usage: Transcript.usage(input: 3, write1h: 100, read: tokens - 103, output: 20),
                                requestRef: prev)
            let resultText = filler(100 + (i * 131) % 3000, seed: i + 2000)
            let tr = t.toolResult("toolu_\(i)", resultText)
            let sysMsg: [String: Any] = ["role": "system", "content": [Transcript.text(filler(80 + i * 7, seed: i + 3000))]]
            let sb = t.blob(sysMsg)
            let replyMsg: [String: Any] = ["role": "assistant", "content": blocks]
            let trMsg: [String: Any] = ["role": "user", "content": [["type": "tool_result", "tool_use_id": "toolu_\(i)", "content": resultText]]]
            if i == 25 {
                // compact 之后从新链开始
                prev = t.request(base: nil, keep: 0, tail: [reply, tr, sb])
                ctx = [replyMsg, trMsg, sysMsg]
            } else if i % 10 == 0 {
                // 去掉上一条末尾的 system 消息再接新的
                prev = t.request(base: prev, keep: ctx.count - 1, tail: [reply, tr, sb])
                ctx = Array(ctx.dropLast()) + [replyMsg, trMsg, sysMsg]
            } else {
                prev = t.request(base: prev, keep: ctx.count, tail: [reply, tr, sb])
                ctx += [replyMsg, trMsg, sysMsg]
            }
            expectedCounts.append(ctx.count)
        }
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let reqs = engine.requests(sessionId: t.sessionId)
        #expect(reqs.map(\.messageCount) == expectedCounts)
        #expect(reqs.allSatisfy { $0.unresolvedMessages == 0 && $0.cacheBreakpointsValid })
        let d = engine.diagnostics()
        #expect(d.sizeTokenSamples == 39)
        #expect((d.sizeTokenCorrelation ?? 0) >= 0.999)
        #expect(abs((d.charactersPerToken ?? 0) - 2.8) < 0.1)
    }

    @Test("并行工具调用：调用和结果交错写入，结果合成一条消息也能对上")
    func interleavedToolResults() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("并行读两个文件")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let u = Transcript.usage(input: 1, output: 1)
        let b1 = Transcript.toolUse("t1", name: "Read", input: ["file_path": "/a"])
        let b2 = Transcript.toolUse("t2", name: "Read", input: ["file_path": "/b"])
        t.replyLine(id: "msg_par", index: 0, block: b1, usage: u, requestRef: r1)
        t.toolResult("t1", "内容一")
        t.replyLine(id: "msg_par", index: 1, block: b2, usage: u, requestRef: r1)
        t.toolResult("t2", "内容二")
        let assistant = Transcript.hash(["role": "assistant", "content": [b1, b2]])
        let merged = Transcript.hash(["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": "t1", "content": "内容一"],
            ["type": "tool_result", "tool_use_id": "t2", "content": "内容二"]]])
        t.request(base: r1, keep: 1, tail: [assistant, merged])
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let reqs = engine.requests(sessionId: t.sessionId)
        #expect(reqs.count == 2)
        #expect(reqs[1].unresolvedMessages == 0)
        #expect(reqs[1].messageCount == 3)
    }

    @Test("tool_result 后面注入的 isMeta 文字和它合成一条消息")
    func segmentMerge() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("用一下技能")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a = t.reply(blocks: [Transcript.toolUse("t1", name: "Skill", input: ["skill": "x"])],
                        usage: Transcript.usage(input: 1, output: 1), requestRef: r1)
        t.toolResult("t1", "Launching skill")
        t.userRecord("Base directory for this skill", isMeta: true)
        let merged = Transcript.hash(["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": "t1", "content": "Launching skill"],
            ["type": "text", "text": "Base directory for this skill"]]])
        t.request(base: r1, keep: 1, tail: [a, merged])
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        #expect(engine.requests(sessionId: t.sessionId).allSatisfy { $0.unresolvedMessages == 0 })
    }

    /// 用本机真实的会话记录核对（只看数字）。运行：TEC_REAL_DATA=1 scripts/test.sh
    @Test("真实数据：还原完整、以前一条为基准的估算误差在门槛内、对账全部成立",
          .enabled(if: ProcessInfo.processInfo.environment["TEC_REAL_DATA"] == "1"))
    func realData() throws {
        let fx = try Fixture()
        var c = TokenEfficiencyEngine.Configuration.standard()
        if let root = ProcessInfo.processInfo.environment["TEC_REAL_ROOT"] { c.projectRoots = [URL(fileURLWithPath: root)] }
        c.databaseURL = fx.dbURL
        c.pauseBetweenFiles = 0
        c.backfillQoS = .userInitiated
        let engine = try TokenEfficiencyEngine(configuration: c)
        engine.backfillSync()
        let d = engine.diagnostics()
        #expect(d.requests > 0)
        #expect(d.badLines == 0)
        #expect(d.unknownRecordTypes == 0)
        // 门槛（2026-10-30 起，为什么从相关系数换成这些见开发说明“分期计划与验收标准”）：
        // 1. 还原完整：没还原的哈希不超过请求数的 0.1%，缓存断点都落在还原结果内
        #expect(d.unresolvedMessages * 1000 <= d.requests)
        #expect(d.requestsWithInvalidCacheBreakpoints == 0)
        // 相关系数（还原出的字符数 vs 输入 token）只写进报告，不作门槛：它受内容构成（PDF、图片、代码和中文的比例）影响
        print("真实数据：相关系数按文件最低 \(d.perFileCorrelationMinimum ?? 0)、加权平均 \(d.perFileCorrelationMean ?? 0)"
              + "（\(d.perFileCorrelationFiles) 个文件），合在一起 \(d.sizeTokenCorrelation ?? 0)（只作参考）")
        #expect(d.sessionsWithBrokenReconciliation.isEmpty)
        // 浪费分类：每个会话的各类别 + 未分析 = 加权合计（未分析：fork 子 agent 自己的回复，没有请求记录）
        var unanalyzed = 0
        for s in engine.sessions() {
            let a = try #require(engine.analysis(sessionId: s.sessionId))
            #expect(abs(a.byCategory.values.reduce(0, +) + a.unanalyzedWeighted - s.weighted) <= max(1e-6, s.weighted * 1e-9))
            #expect(abs(a.weighted - s.weighted) <= max(1e-6, s.weighted * 1e-9))
            #expect(a.unanalyzedReplies == s.reconciliation.repliesWithoutRequest)
            unanalyzed += a.unanalyzedReplies
        }
        print("真实数据：未分析（没有请求记录）的回复 \(unanalyzed) 条")
        // 2. 以前一条有回复请求为基准的估算误差，全部请求合在一起：不含图片和 PDF、含图片或 PDF 两组（结构版本 7 起 PDF 和图片
        //    一样分组），各自中位数 ≤ 1%、90 分位 ≤ 5%。新建的库没有 PDF 块数未知的请求
        let acc = engine.estimateAccuracy()
        #expect(acc.anchoredWithoutImages.samples > 0)
        #expect(acc.anchoredUnknownDocuments?.samples == 0)
        print("真实数据：上下文里有 PDF 的请求 \(d.requestsWithDocuments) 条，PDF 块数未知的 \(d.requestsWithUnknownDocuments) 条")
        #expect(d.unknownDocumentRowsInExistingFiles == 0, "文件还在、PDF 块数却未知的行")
        for (name, g) in [("不含图片和 PDF", acc.anchoredWithoutImages), ("含图片或 PDF", acc.anchoredWithImages)] where g.samples > 0 {
            #expect((g.medianError ?? 1) <= 0.01, "以前一条为基准（\(name)）：误差中位数")
            #expect((g.p90Error ?? 1) <= 0.05, "以前一条为基准（\(name)）：误差 90 分位")
            print("真实数据：以前一条为基准（\(name)）\(g.samples) 条，误差中位数 \(g.medianError ?? -1)，90 分位 \(g.p90Error ?? -1)")
        }
        // 3. 每个会话（以前一条为基准、不含图片和 PDF，样本不少于 20 条）：误差中位数 ≤ 2%
        var checked = 0, worst = 0.0
        for s in engine.sessions() {
            guard let g = engine.analysis(sessionId: s.sessionId)?.estimates.anchoredWithoutImages, g.samples >= 20 else { continue }
            checked += 1
            worst = max(worst, g.medianError ?? 1)
            #expect((g.medianError ?? 1) <= 0.02, "会话 \(s.sessionId.prefix(8))：以前一条为基准的误差中位数")
        }
        print("真实数据：按会话核对 \(checked) 个，误差中位数最大 \(worst)")
        // 以前一条有回复请求为基准的估算，比纯估算准
        #expect((acc.anchoredWithImages.medianError ?? 1) <= (acc.pureWithImages.medianError ?? 0))
    }
}
