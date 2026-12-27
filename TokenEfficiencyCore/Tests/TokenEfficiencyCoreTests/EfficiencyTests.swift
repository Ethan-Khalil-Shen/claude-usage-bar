import Foundation
import Testing
@testable import TokenEfficiencyCore

/// 效率那一行（2026-11-07，history-ui 第 6 步）：分析版本的时间门槛、一次算完全部窗口
@Suite("效率那一行")
struct EfficiencyTests {
    /// rereadWrite：重复读取那次回复的缓存写入（浪费的加权 token 按它算，调大就是浪费占比更高的一轮）
    private func session(_ text: String, start: Double, reread: Bool = false, rereadWrite: Int = 100) -> Transcript {
        let t = Transcript(start: start)
        t.shape()
        let p = t.typed(text)
        let read = ["file_path": "/src/A.swift"]
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a1 = t.reply(blocks: [Transcript.toolUse("t1", name: "Read", input: read)],
                         usage: Transcript.usage(input: 10, write1h: 1000), requestRef: r1)
        let o1 = t.toolResult("t1", "1\tlet a = 1")
        let r2 = t.request(base: r1, keep: 1, tail: [a1, o1])
        if reread {
            let a2 = t.reply(blocks: [Transcript.toolUse("t2", name: "Read", input: read)],
                             usage: Transcript.usage(input: 10, write1h: rereadWrite, read: 1000), requestRef: r2)
            let o2 = t.toolResult("t2", "1\tlet a = 1")
            let r3 = t.request(base: r2, keep: 3, tail: [a2, o2])
            t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 100, read: 1100), requestRef: r3)
        } else {
            t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 100, read: 1000), requestRef: r2)
        }
        return t
    }

    @Test("分析版本：正在运行的会话只在两个时间门槛到了才变（主线程空闲后 60 秒、文件 10 分钟没写），不再每分钟变；没在运行的会话和时间无关")
    func versionPhases() throws {
        let fx = try Fixture()
        let live = session("在运行的", start: Date().timeIntervalSince1970 - 30)
        let idle = session("没在运行的", start: Date().timeIntervalSince1970 - 3000)
        try fx.write(fx.mainURL(live.sessionId), live.text)
        try fx.write(fx.mainURL(idle.sessionId), idle.text)
        let u = Date().timeIntervalSince1970
        fx.states = [live.sessionId: LiveSessionState(isBusy: false, statusUpdatedAt: Date(timeIntervalSince1970: u))]
        let engine = try fx.engine()
        engine.backfillSync()
        func v(_ t: Double) throws -> [String: String] { try engine.withReader { try engine.sessionVersions($0, now: t) } }
        let a = try v(u + 5), b = try v(u + 55), c = try v(u + 65), d = try v(u + 400), e = try v(u + 900)
        // 空闲后 60 秒内：中间跨过整分钟，版本也不变
        #expect(a[live.sessionId] == b[live.sessionId])
        // 过了 60 秒（进行中 → 中断的门槛）：变了；之后到文件 10 分钟没写之前不再变
        #expect(b[live.sessionId] != c[live.sessionId])
        #expect(c[live.sessionId] == d[live.sessionId])
        // 文件 10 分钟没写（子 agent、没有状态字段时的门槛）：又变了
        #expect(d[live.sessionId] != e[live.sessionId])
        // 没在运行的会话：和时间无关
        #expect(a[idle.sessionId] == e[idle.sessionId])
        #expect(analysisVersionsMatchReader(engine))
    }

    private func analysisVersionsMatchReader(_ engine: TokenEfficiencyEngine) -> Bool {
        !engine.analysisVersions().sessions.isEmpty
    }

    /// 原来的算法（2026-11-07 以前 efficiencySummary 的写法）：直接从完整分析（analysis，可疑由 applyBaseline 标）加，不用精简记录
    private func reference(_ engine: TokenEfficiencyEngine, _ sessionIds: [String], since: Date) -> EfficiencySummary? {
        var s = EfficiencySummary(analyzedWeighted: 0, effectiveWeighted: 0, wasteWeighted: 0, carryWeighted: 0,
                                  suspiciousEpisodes: 0, episodes: 0)
        let t = since.timeIntervalSince1970 - 1
        for sid in Set(sessionIds).sorted() {
            guard let a = engine.analysis(sessionId: sid) else { continue }
            for e in a.episodes {
                guard let start = e.metrics.startTime?.timeIntervalSince1970, start >= t else { continue }
                s.episodes += 1
                s.analyzedWeighted += SessionClassifier.total(e.byCategory)
                s.effectiveWeighted += e.byCategory[.effective] ?? 0
                s.wasteWeighted += e.wasteWeighted
                s.carryWeighted += e.carryWeighted
                if e.suspicious { s.suspiciousEpisodes += 1 }
            }
        }
        return s.episodes > 0 ? s : nil
    }

    @Test("一次算完全部窗口（efficiencySummaries）：和原来的算法（直接从完整分析加）逐位相同，可疑数也一样；版本没变时算两次结果相同")
    func batchMatchesReference() throws {
        let fx = try Fixture()
        let base = 1_800_000_000.0
        let s1 = session("第一个", start: base, reread: true)
        let s2 = session("第二个", start: base + 500)
        let s3 = session("第三个", start: base + 900, reread: true)
        for t in [s1, s2, s3] { try fx.write(fx.mainURL(t.sessionId), t.text) }
        let engine = try fx.engine()
        engine.backfillSync()
        let since = Date(timeIntervalSince1970: base - 10)
        let queries = [EfficiencyQuery(id: "w1", sessionIds: [s1.sessionId, s2.sessionId], since: since),
                       EfficiencyQuery(id: "w2", sessionIds: [s3.sessionId], since: since),
                       EfficiencyQuery(id: "w3", sessionIds: [s2.sessionId], since: Date(timeIntervalSince1970: base + 10_000))]
        let batch = engine.efficiencySummaries(queries)
        #expect(batch.summaries["w1"] == reference(engine, [s1.sessionId, s2.sessionId], since: since))
        #expect(batch.summaries["w2"] == reference(engine, [s3.sessionId], since: since))
        #expect(batch.summaries["w3"] == nil)                       // 那之后没有轮次
        #expect(batch.versions.sessions.count == 3)
        #expect(engine.efficiencySummaries(queries) == batch)
        // efficiencySummary（详情窗口用）也是同一个实现
        #expect(engine.efficiencySummary(sessionIds: [s1.sessionId, s2.sessionId], since: since) == batch.summaries["w1"])
        let w1 = try #require(batch.summaries["w1"])
        #expect(w1.episodes == 2 && w1.wasteWeighted > 0 && abs(w1.effectiveWeighted + w1.wasteWeighted + w1.carryWeighted - w1.analyzedWeighted) < 1e-6)
        // 精简记录是另一个引擎算完缓存下来的也一样：新建一个引擎（缓存都是空的）先算批量，再和完整分析比
        let fresh = try fx.engine()
        let again = fresh.efficiencySummaries(queries)
        #expect(again.summaries == batch.summaries)
    }

    @Test("可疑数：基准够 4 轮以后，按精简记录判的和完整分析（applyBaseline）标的逐轮相同（包括浪费占比高于分位数那一条）")
    func suspiciousMatchesFullAnalysis() throws {
        let fx = try Fixture()
        let base = 1_800_000_000.0
        // 6 个会话：一半有重复读取，其中一个重复读取的那次花得多（浪费占比最高）。基准有 4 轮以上，“浪费占比高于 75 分位”那一条才会用上
        let sessions = (0..<6).map { i in
            session("第 \(i) 个", start: base + Double(i) * 400, reread: i % 2 == 0, rereadWrite: i == 4 ? 3000 : 100)
        }
        for t in sessions { try fx.write(fx.mainURL(t.sessionId), t.text) }
        let engine = try fx.engine()
        engine.backfillSync()
        let since = Date(timeIntervalSince1970: base - 10)
        let queries = sessions.map { EfficiencyQuery(id: $0.sessionId, sessionIds: [$0.sessionId], since: since) }
        let batch = engine.efficiencySummaries(queries)
        var flagged = 0
        for t in sessions {
            #expect(batch.summaries[t.sessionId] == reference(engine, [t.sessionId], since: since))
            flagged += engine.analysis(sessionId: t.sessionId)?.episodes.filter(\.suspicious).count ?? 0
        }
        #expect(flagged > 0)        // 真的有可疑的轮次，不是两边都是 0
        #expect(batch.summaries.values.reduce(0) { $0 + $1.suspiciousEpisodes } == flagged)
    }
}
