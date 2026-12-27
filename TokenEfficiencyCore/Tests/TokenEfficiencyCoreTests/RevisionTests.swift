import Foundation
import Testing
@testable import TokenEfficiencyCore

/// 2026-10-29 的修订：库的紧凑编码、被推翻编辑的两种情况、纠正规则（紧随中断、弱信号）。
@Suite("紧凑编码")
struct CompactEncodingTests {
    @Test("哈希和 ID 换成 64 位键：十六进制哈希取前 16 位；其他 ID 取 SHA-256 前 8 字节；两种算法对同一段文字一致")
    func keys() throws {
        #expect(Key.string(Key.id("abc")) == "ba7816bf8f01cfea")          // SHA-256("abc") 的前 8 字节
        #expect(Key.hex("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad") == Key.id("abc"))
        #expect(Key.hex("BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD") == Key.id("abc"))
        #expect(Key.hex("shape1") == Key.id("shape1"))                    // 不是 64 位十六进制：按普通 ID 处理
        let v: [Int64] = [1, -1, .min, .max, 0]
        #expect(Key.unblob(Key.blob(v)) == v)
        // 解析状态存成二进制 plist（键是整数的字典、Data 都能往返）
        var st = FileState()
        st.context = [1, -2, .max]
        st.callKinds = [Key.id("toolu_1"): "Read"]
        st.callKeys = [Key.id("toolu_1"): LineFingerprint.blob([.max, 3])]
        st.promptEpisodes = [Key.id("prompt"): 3]
        st.pendingCommand = PendingCommand(uuid: -5, name: "compact", ts: nil, hashes: [7], textHashes: [8], offset: 9)
        let back = try #require(FileState.decode(try st.encoded()))
        #expect(back.version == FileState().version && back.context == [1, -2, .max] && back.callKinds[Key.id("toolu_1")] == "Read")
        #expect(LineFingerprint.unblob(back.callKeys[Key.id("toolu_1")]) == [.max, 3])
        #expect(back.promptEpisodes[Key.id("prompt")] == 3 && back.pendingCommand?.uuid == -5)
        // 汇总的压缩存储；旧的未压缩 JSON 也能读
        #expect(PackedJSON.decode([String: Int].self, from: try PackedJSON.encode(["a": 1])) == ["a": 1])
        #expect(PackedJSON.decode([String: Int].self, from: try JSONEncoder().encode(["b": 2])) == ["b": 2])
    }

    @Test("旧版本的库（结构版本 3）：先备份成 .bak-v3，备份核对过才整个重建；旧表（含这一版不再用的 tail_entries）都删掉")
    func upgradeDropsOldTables() throws {
        let fx = try Fixture()
        do {
            let db = try SQLiteDB(path: fx.dbURL.path)
            try db.exec("""
                CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);
                INSERT INTO meta VALUES ('schema_version', '3');
                CREATE TABLE tail_entries(file_id INTEGER, seq INTEGER, pos INTEGER, hash TEXT);
                INSERT INTO tail_entries VALUES (1, 1, 0, 'abc');
                CREATE TABLE requests(id TEXT PRIMARY KEY, file_id INTEGER);
                """)
        }
        let t = Transcript()
        t.shape()
        let p = t.typed("你好")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        t.reply(id: "msg_01ABCDEF", blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 100),
                requestRef: r1)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()

        let db = try SQLiteDB(path: fx.dbURL.path)
        var tables: [String] = []
        try db.prepare("SELECT name FROM sqlite_master WHERE type = 'table'").rows { r in tables.append(r.string(0) ?? "") }
        #expect(!tables.contains("tail_entries"))
        var version = ""
        try db.prepare("SELECT value FROM meta WHERE key = 'schema_version'").rows { r in version = r.string(0) ?? "" }
        #expect(version == String(Schema.version))
        // 备份：原来的表和数据都在，结构版本还是 3；库里记下了备份的位置
        let backup = try SQLiteDB(path: fx.dbURL.path + ".bak-v3", readOnly: true)
        var oldRows = 0, oldVersion = ""
        try backup.prepare("SELECT COUNT(*) FROM tail_entries").rows { r in oldRows = r.int(0) }
        try backup.prepare("SELECT value FROM meta WHERE key = 'schema_version'").rows { r in oldVersion = r.string(0) ?? "" }
        #expect(oldRows == 1 && oldVersion == "3")
        var recorded = ""
        try db.prepare("SELECT value FROM meta WHERE key = 'last_backup'").rows { r in recorded = r.string(0) ?? "" }
        #expect(recorded == fx.dbURL.path + ".bak-v3")
        // 键存成整数；回复的 message.id 原文留一份给计费对账
        var types: [String] = []
        try db.prepare("SELECT typeof(id), typeof(tail_hashes) FROM requests").rows { r in
            types = [r.string(0) ?? "", r.string(1) ?? ""]
        }
        #expect(types == ["integer", "blob"])
        var messageTypes: [String] = []
        try db.prepare("SELECT typeof(hash) FROM messages LIMIT 1").rows { r in messageTypes.append(r.string(0) ?? "") }
        #expect(messageTypes == ["integer"])
        let replies = engine.replies(from: .distantPast, to: .distantFuture)
        #expect(replies.count == 1 && replies.first?.messageId == "msg_01ABCDEF" && replies.first?.requestId?.hasPrefix("req_") == true)
        #expect(engine.requests(sessionId: t.sessionId).first?.id == K(r1))
    }
}

@Suite("额度权重")
struct WeightTableTests {
    @Test("缓存读取按模型区分（官方定价页 2026-10-29）：Opus 5.5、Sonnet 5.5 是 0.05，Fable 5.1、Mythos 5.1 是 0.025，其他 0.1；其余权重不变")
    func perModelCacheRead() {
        let t = WeightTable.standard
        #expect(t.weights(for: "claude-opus-5-5").cacheRead == 0.05)
        #expect(t.weights(for: "claude-opus-5-5[1m]").cacheRead == 0.05)
        #expect(t.weights(for: "claude-sonnet-5-5").cacheRead == 0.05)
        #expect(t.weights(for: "claude-fable-5-1").cacheRead == 0.025)
        #expect(t.weights(for: "claude-mythos-5-1").cacheRead == 0.025)
        for m in ["claude-opus-5", "claude-opus-4-8", "claude-fable-5", "claude-sonnet-5", "claude-haiku-5-5", "claude-haiku-4-5"] {
            #expect(t.weights(for: m) == .standard)
        }
        let o = t.weights(for: "claude-opus-5-5")
        #expect(o.input == 1 && o.cacheWrite5m == 1.25 && o.cacheWrite1h == 2 && o.output == 5)
        // 10×1 + 100×1.25 + 200×2 + 1000×0.05 + 50×5 = 835
        let u = TokenUsage(input: 10, cacheWrite5m: 100, cacheWrite1h: 200, cacheRead: 1000, output: 50)
        #expect(abs(t.weighted(["claude-opus-5-5": u]) - 835) < 1e-9)
    }
}

@Suite("被推翻的编辑：同一 episode 和跨 episode")
struct OverturnScopeTests {
    private func analysis(_ fx: Fixture, _ sid: String) throws -> (SessionAnalysis, SessionSummary) {
        let engine = try fx.engine()
        engine.backfillSync()
        return (try #require(engine.analysis(sessionId: sid)), try #require(engine.session(id: sid)))
    }

    private let edit: [String: Any] = ["file_path": "/src/Calc.swift", "old_string": "// TODO",
                                       "new_string": "let alpha = computeAlpha()\nlet beta = computeBeta()"]
    private let write: [String: Any] = ["file_path": "/src/Calc.swift",
                                        "content": "let config = loadConfiguration()\nlet result = config.compute()"]

    @Test("跨 episode、被整文件 Write 覆盖：单独一类，可靠度“低”，不计入浪费合计；依据标注“可能是需求变化”；纠正的依据也标出来")
    func crossEpisodeWrite() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("加两个计算")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a1 = t.reply(blocks: [Transcript.toolUse("e1", name: "Edit", input: edit)],
                         usage: Transcript.usage(input: 10, write1h: 1000), requestRef: r1)
        let o1 = t.toolResult("e1", "The file has been updated")
        let r2 = t.request(base: r1, keep: 1, tail: [a1, o1])
        let a2 = t.reply(blocks: [Transcript.text("好了")], usage: Transcript.usage(input: 10, write1h: 100, read: 1000),
                         requestRef: r2)
        let p2 = t.typed("现在改成从配置文件读")
        let r3 = t.request(base: r2, keep: 3, tail: [a2, p2])
        let a3 = t.reply(blocks: [Transcript.toolUse("w1", name: "Write", input: write)],
                         usage: Transcript.usage(input: 10, write1h: 100, read: 1100), requestRef: r3)
        let o3 = t.toolResult("w1", "File created successfully")
        let r4 = t.request(base: r3, keep: 5, tail: [a3, o3])
        t.reply(blocks: [Transcript.text("好了")], usage: Transcript.usage(input: 10, write1h: 100, read: 1200), requestRef: r4)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let (a, s) = try analysis(fx, t.sessionId)

        #expect(!a.judgments.contains { $0.category == .overturnedEdit })
        let ov = a.judgments.filter { $0.category == .overwrittenLater }
        #expect(ov.count == 1 && ov.first?.requestId == K(r1) && ov.first?.overturnScope == .laterByWrite)
        #expect(ov.first?.reliability == "低" && ov.first?.countedInTotals == false && (ov.first?.weighted ?? 0) > 0)
        #expect(ov.first?.detail.contains("在第 1 个 episode 被整文件 Write 覆盖（跨 episode），可能是需求变化") == true)
        #expect(ov.first?.records.contains { $0.id == K("w1") && $0.role == "推翻它的编辑" } == true)
        // 不计入合计：这条请求的 token 回到“有效”，各类别之和仍等于会话合计
        #expect(a.byCategory[.overturnedEdit] == nil && a.byCategory[.overwrittenLater] == nil)
        #expect(abs(a.byCategory.values.reduce(0, +) - s.weighted) < 1e-6)
        let e0 = try #require(a.episodes.first { $0.metrics.index == 0 })
        #expect(e0.wasteWeighted == 0 && abs(e0.overwrittenLaterWeighted - (ov.first?.weighted ?? 0)) < 1e-6)
        #expect(e0.corrected && e0.correction?.detail.contains("其中 1 处是被整文件 Write 覆盖，可能是需求变化") == true)
    }

    @Test("同一 episode 里被推翻：维持原来的判定（可靠度“中”，计入合计），不加标注")
    func sameEpisode() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("加两个计算")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a1 = t.reply(blocks: [Transcript.toolUse("e1", name: "Edit", input: edit)],
                         usage: Transcript.usage(input: 10, write1h: 1000), requestRef: r1)
        let o1 = t.toolResult("e1", "The file has been updated")
        let r2 = t.request(base: r1, keep: 1, tail: [a1, o1])
        let a2 = t.reply(blocks: [Transcript.toolUse("w1", name: "Write", input: write)],
                         usage: Transcript.usage(input: 10, write1h: 100, read: 1000), requestRef: r2)
        let o2 = t.toolResult("w1", "File created successfully")
        let r3 = t.request(base: r2, keep: 3, tail: [a2, o2])
        t.reply(blocks: [Transcript.text("好了")], usage: Transcript.usage(input: 10, write1h: 100, read: 1100), requestRef: r3)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let (a, s) = try analysis(fx, t.sessionId)

        let ov = a.judgments.filter { $0.category == .overturnedEdit }
        #expect(ov.count == 1 && ov.first?.requestId == K(r1) && ov.first?.overturnScope == .sameEpisode)
        #expect(ov.first?.reliability == "中" && ov.first?.countedInTotals == true)
        #expect(ov.first?.detail.contains("需求变化") == false)
        #expect((a.byCategory[.overturnedEdit] ?? 0) > 0 && !a.judgments.contains { $0.category == .overwrittenLater })
        #expect(abs(a.byCategory.values.reduce(0, +) - s.weighted) < 1e-6)
    }
}

@Suite("保留策略：会话文件的行")
struct RetentionFileRowTests {
    private func oldSession(start: Double) -> Transcript {
        let t = Transcript(start: start)
        t.shape()
        let p = t.typed("很久以前的任务")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 1000, output: 30), requestRef: r1)
        return t
    }

    private func fileRows(_ fx: Fixture, _ sid: String) throws -> Int {
        let db = try SQLiteDB(path: fx.dbURL.path, readOnly: true)
        var n = 0
        try db.prepare("SELECT COUNT(*) FROM files WHERE session_id = ?").bind(sid).rows { r in n = r.int(0) }
        return n
    }

    @Test("转成汇总时会话文件已经不在：files 表的行删掉；文件还在的保留；会话、分析、按天用量、基准照常")
    func dropRowsOfDeletedFiles() throws {
        let fx = try Fixture()
        let gone = oldSession(start: Date().timeIntervalSince1970 - 100 * 86_400)
        let kept = oldSession(start: Date().timeIntervalSince1970 - 100 * 86_400)
        try fx.write(fx.mainURL(gone.sessionId), gone.text)
        try fx.write(fx.mainURL(kept.sessionId), kept.text)
        let full = try fx.engine()
        full.backfillSync()
        let before = try #require(full.session(id: gone.sessionId))
        let beforeAnalysis = try #require(full.analysis(sessionId: gone.sessionId))
        let beforeDaily = full.dailyUsage(days: 120).flatMap { $0.usageByModel.values }.reduce(TokenUsage.zero, +)
        let beforeBaseline = try #require(full.suspicionBaseline())

        try FileManager.default.removeItem(at: fx.mainURL(gone.sessionId))      // Claude Code 已经清理了这个会话文件
        fx.retentionDays = 90
        let engine = try fx.engine()
        #expect(engine.pruneExpiredDetails() == 2)
        #expect(try fileRows(fx, gone.sessionId) == 0)
        #expect(try fileRows(fx, kept.sessionId) == 1)
        let after = try #require(engine.session(id: gone.sessionId))
        #expect(after.totalUsage == before.totalUsage && after.episodes == before.episodes)
        let a = try #require(engine.analysis(sessionId: gone.sessionId))
        #expect(a.isRollup && a.byCategory == beforeAnalysis.byCategory)
        #expect(engine.sessions().contains { $0.sessionId == gone.sessionId })
        let afterDaily = engine.dailyUsage(days: 120).flatMap { $0.usageByModel.values }.reduce(TokenUsage.zero, +)
        #expect(afterDaily == beforeDaily)
        #expect(engine.suspicionBaseline()?.episodes == beforeBaseline.episodes)
        engine.refreshSync()                                                       // 之后刷新不会把它当新文件
        #expect(try fileRows(fx, gone.sessionId) == 0 && engine.session(id: gone.sessionId)?.totalUsage == before.totalUsage)
    }
}

@Suite("纠正：紧随中断和弱信号")
struct CorrectionRevisionTests {
    @Test("只是紧随中断、没有命中关键词也没有编辑被推翻：不算纠正（中断本身仍标为可疑）")
    func interruptAlone() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("改一下配置")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a1 = t.reply(blocks: [Transcript.toolUse("t1")], usage: Transcript.usage(input: 10, write1h: 1000), requestRef: r1)
        let o1 = t.toolResult("t1", "ok")
        t.request(base: r1, keep: 1, tail: [a1, o1])                    // 被中断
        let p2 = t.typed("继续做下一步")
        let r3 = t.request(base: nil, keep: 0, tail: [p2])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 500), requestRef: r3)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let a = try #require(engine.analysis(sessionId: t.sessionId))
        let e0 = try #require(a.episodes.first { $0.metrics.index == 0 })
        #expect(e0.interrupted && !e0.corrected && a.corrections.isEmpty)
        #expect(e0.suspicious && e0.suspiciousReasons.contains("被中断") && !e0.suspiciousReasons.contains("被纠正"))
    }

    @Test("弱信号的匹配：整条扫描；引号里只是提到、代码块、固定搭配不算；英文整词；较长的说法优先")
    func weakMatcher() {
        let r = AnalysisRules.standard
        #expect(CorrectionMatcher.weakSignals("阶段 1 检查通过。1. 三处和计划不一致，请改回来", rules: r) == ["和计划不一", "改回"])
        #expect(CorrectionMatcher.match("阶段 1 检查通过。1. 三处和计划不一致，请修改", rules: r) == nil)   // 正式规则不判
        #expect(CorrectionMatcher.match("阶段 1 检查通过。1. 三处和计划不一致，请改回来", rules: r) == "改回")  // 前 40 字里有“改回”
        #expect(CorrectionMatcher.weakSignals("新增一类“不一致”的弱信号，“没有按”也算，'不对'呢", rules: r) == ["不对"])
        #expect(CorrectionMatcher.weakSignals("这样理解对不对？", rules: r).isEmpty)
        #expect(CorrectionMatcher.weakSignals("```\nerror: 不对\n```\n继续", rules: r).isEmpty)
        #expect(CorrectionMatcher.weakSignals("I said use tabs", rules: r) == ["i said"])
        #expect(CorrectionMatcher.weakSignals("Hi saida, the build is inconsistently fast", rules: r).isEmpty)
        let long = "“" + String(repeating: "长", count: 40) + "不对”"            // 引号里的长段落不当作“提到”
        #expect(CorrectionMatcher.weakSignals(long, rules: r) == ["不对"])
        #expect(CorrectionMatcher.weakSignals("<pasted_content id=\"x\">\n结果和要求不一样", rules: r) == ["和要求不一"])
    }

    @Test("弱信号单独一层：不计入被纠正，不触发可疑标记，只列出来")
    func weakLayer() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("实现第一阶段")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a1 = t.reply(blocks: [Transcript.text("完成")], usage: Transcript.usage(input: 10, write1h: 1000), requestRef: r1)
        let p2 = t.typed("阶段 1 检查通过。1. 三处和计划不一致，请修改")
        let r2 = t.request(base: r1, keep: 2, tail: [a1, p2])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 100, read: 1000), requestRef: r2)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let a = try #require(engine.analysis(sessionId: t.sessionId))
        let e0 = try #require(a.episodes.first { $0.metrics.index == 0 })
        #expect(!e0.corrected && a.corrections.isEmpty)
        #expect(e0.weakSignal?.phrases == ["和计划不一"] && e0.weakSignal?.alsoCorrected == false)
        #expect(e0.weakSignal?.correctingEpisode == 1 && a.weakSignals.count == 1)
        #expect(!e0.suspiciousReasons.contains("被纠正"))
    }
}
