import Foundation
import Testing
@testable import TokenEfficiencyCore

/// 会话历史（结构版本 8，2026-10-31）：窗口记录、窗口打开期间的用量、活跃时长、会话概要、7→8 迁移和后台补。
@Suite("会话历史")
struct HistoryTests {
    private let T = 1_800_000_000.0

    private func strings(_ fx: Fixture, _ sql: String) throws -> [String?] {
        let db = try SQLiteDB(path: fx.dbURL.path, readOnly: true)
        var out: [String?] = []
        try db.prepare(sql).rows { out.append($0.string(0)) }
        return out
    }

    private func ints(_ fx: Fixture, _ sql: String) throws -> [Int?] {
        let db = try SQLiteDB(path: fx.dbURL.path, readOnly: true)
        var out: [Int?] = []
        try db.prepare(sql).rows { out.append($0.optInt(0)) }
        return out
    }

    private func firstPrompt(_ fx: Fixture, _ sid: String) throws -> String? {
        try strings(fx, "SELECT first_prompt FROM sessions WHERE session_id = '\(sid)'").first ?? nil
    }

    /// 会话：第一条亲手输入带粘贴内容；改两个文件（其中一次 Edit 报错），跑一次报错的 Bash；然后第二条亲手输入。
    private func sessionWithEdits(_ fx: Fixture, start: Double) throws -> Transcript {
        let t = Transcript(start: start)
        t.shape()
        let p1 = t.typed("<pasted_content id=\"x1\">\n很长的日志\n第二行\n</pasted_content id=\"x1\">\n请修这个\n问题")
        var prev = t.request(base: nil, keep: 0, tail: [p1])
        var keep = 1
        let calls: [(String, String, [String: Any], Bool)] = [
            ("te1", "Edit", ["file_path": "/p/src/Foo.swift", "old_string": "let alpha = 1", "new_string": "let alpha = 2"], false),
            ("tw1", "Write", ["file_path": "/p/docs/Bar.md", "content": "# 说明\n这里是正文内容"], false),
            ("te2", "Edit", ["file_path": "/p/src/Foo.swift", "old_string": "let beta = 1", "new_string": "let beta = 2"], true),
            ("tb1", "Bash", ["command": "make"], true),
        ]
        for (id, name, input, isError) in calls {
            let a = t.reply(blocks: [Transcript.toolUse(id, name: name, input: input)],
                            usage: Transcript.usage(input: 10, write1h: 200), requestRef: prev)
            let o = t.toolResult(id, isError ? "失败" : "好了", isError: isError)
            prev = t.request(base: prev, keep: keep, tail: [a, o])
            keep += 2
        }
        let fin = t.reply(blocks: [Transcript.text("改好了")], usage: Transcript.usage(input: 10, write1h: 50, read: 800), requestRef: prev)
        let p2 = t.typed("第二条输入")
        let r = t.request(base: prev, keep: keep, tail: [fin, p2])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 20, read: 900), requestRef: r)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        return t
    }

    private func snapshot(_ e: TokenEfficiencyEngine, _ sid: String) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        var d = try enc.encode(e.session(id: sid))
        d += try enc.encode(e.episodes(sessionId: sid))
        return d
    }

    // MARK: 规则

    @Test("详情窗口 ③ 每轮的预览（promptPreview）和库里存的第一条 prompt 同一个截法：粘贴的内容整段去掉（2026-11-07）")
    func previewStripsPaste() throws {
        let fx = try Fixture()
        let t = try sessionWithEdits(fx, start: 1_800_000_000)
        let engine = try fx.engine()
        engine.backfillSync()
        let first = try #require(engine.episodes(sessionId: t.sessionId).first { $0.start == .typed })
        let preview = engine.promptPreview(sessionId: t.sessionId, episodeIndex: first.index, maxCharacters: 60)
        #expect(preview == "请修这个 问题")
        #expect(preview == (try firstPrompt(fx, t.sessionId)))
        let all = engine.promptPreviews(sessionId: t.sessionId)
        #expect(all.count == 2 && all.values.allSatisfy { !$0.contains("很长的日志") && !$0.contains("pasted") })
    }

    @Test("第一条 prompt 的截法：粘贴内容整段去掉、空白合成一个空格、取前 60 个字")
    func firstPromptRules() {
        #expect(FirstPrompt.extract(["帮我看看\n这个   bug"]) == "帮我看看 这个 bug")
        #expect(FirstPrompt.extract(["<pasted_content id=\"a1\">\n第一行\n第二行\n</pasted_content id=\"a1\">\n照这个改"]) == "照这个改")
        #expect(FirstPrompt.extract(["<pasted_content id=\"b\">\n全是粘贴\n</pasted_content id=\"b\">"]) == FirstPrompt.pastedOnly)
        #expect(FirstPrompt.extract(["前面的话 <pasted_content id=\"c\">没有结束标签"]) == "前面的话")
        #expect(FirstPrompt.extract([]) == FirstPrompt.noText)
        #expect(FirstPrompt.extract([String(repeating: "长", count: 100)]) == String(repeating: "长", count: 60))
    }

    @Test("活跃时长：超过 5 分钟的间隔只算 5 分钟；轮次重叠时结束在下一轮开始前的最后一个时间点")
    func activeTimeFormula() {
        let eps = [ActiveTime.Episode(index: 0, start: 0, end: 1000),
                   ActiveTime.Episode(index: 1, start: 2000, end: 2500),      // 下一轮 2300 就开始了
                   ActiveTime.Episode(index: 2, start: 2300, end: 2400)]
        let r = ActiveTime.perEpisode(eps, points: [1000, 10, 20, 900, 2100, 2350, 2380])
        // 第 0 轮：0→10→20→900（880 只算 300）→1000 = 420
        // 第 1 轮：只到 2300 之前的最后一个时间点 2100 = 100（2100 到 2500 不算）
        // 第 2 轮：2300→2350→2380→2400 = 100
        #expect(r.map(\.seconds) == [420, 100, 100])
        #expect(r.map(\.index) == [0, 1, 2])
        // 没有别的时间点：开始到最后一条记录（超过 5 分钟也只算 5 分钟）
        #expect(ActiveTime.perEpisode([ActiveTime.Episode(index: 0, start: 0, end: 50)], points: []).map(\.seconds) == [50])
        #expect(ActiveTime.perEpisode([ActiveTime.Episode(index: 0, start: 0, end: 5000)], points: []).map(\.seconds) == [300])
    }

    // MARK: 解析时存

    @Test("解析时存改过的文件名和第一条亲手输入的开头；会话概要只数生效的编辑，工具报错不含权限拒绝")
    func parseTimeCapture() throws {
        let fx = try Fixture()
        let t = try sessionWithEdits(fx, start: T)
        let engine = try fx.engine()
        engine.backfillSync()
        #expect(try firstPrompt(fx, t.sessionId) == "请修这个 问题")
        #expect(try strings(fx, "SELECT file_name FROM edits ORDER BY ts") == ["Foo.swift", "Bar.md", "Foo.swift"])
        let d = try #require(engine.sessionDigest(sessionId: t.sessionId))
        #expect(d.firstPrompt == "请修这个 问题")
        #expect(d.editedFiles == ["Foo.swift": 1, "Bar.md": 1])        // 报错的那次 Edit 不算
        #expect(d.editsWithoutName == 0)
        #expect(d.tools["Edit"] == ToolStat(calls: 2, errors: 1))
        #expect(d.tools["Write"] == ToolStat(calls: 1, errors: 0))
        #expect(d.tools["Bash"] == ToolStat(calls: 1, errors: 1))
        #expect(!d.isRollup)
        #expect(d.episodes.count == 2)
        #expect(d.activeSeconds > 0)
        // 之后的亲手输入不会改第一条
        let n = t.lines.count
        let p3 = t.typed("第三条")
        t.request(base: nil, keep: 0, tail: [p3])
        try fx.write(fx.mainURL(t.sessionId), t.lines[n...].map { $0 + "\n" }.joined(), append: true)
        engine.refreshSync()
        #expect(try firstPrompt(fx, t.sessionId) == "请修这个 问题")
    }

    // MARK: 迁移

    @Test("7→8 迁移：先备份、已有统计不变；文件名和第一条 prompt 由后台补；迁移后才解析的输入不会被当成第一条")
    func migrationAndBackfill() throws {
        let fx = try Fixture()
        fx.autoStartHistoryBackfill = false
        let a = try sessionWithEdits(fx, start: T)
        let b = try sessionWithEdits(fx, start: T + 10_000)
        var before: [String: Data] = [:]
        do {
            let engine = try fx.engine()
            engine.backfillSync()
            for sid in [a.sessionId, b.sessionId] { before[sid] = try snapshot(engine, sid) }
        }
        try fx.downgradeToV7()
        try FileManager.default.removeItem(at: fx.mainURL(b.sessionId))     // B 的会话文件被 Claude Code 删掉了

        let engine = try fx.engine()
        let backup = fx.dbURL.path + ".bak-v7"
        #expect(FileManager.default.fileExists(atPath: backup))
        do {
            let old = try SQLiteDB(path: backup, readOnly: true)
            var v = ""
            try old.prepare("SELECT value FROM meta WHERE key = 'schema_version'").rows { v = $0.string(0) ?? "" }
            #expect(v == "7")
        }
        #expect(try ints(fx, "SELECT value FROM meta WHERE key = 'schema_version'") == [8])
        #expect(engine.historyBackfillPending)
        #expect(try ints(fx, "SELECT COUNT(*) FROM sessions WHERE first_prompt IS NOT NULL") == [0])
        #expect(try ints(fx, "SELECT COUNT(*) FROM edits WHERE file_name IS NULL") == [6])
        for sid in [a.sessionId, b.sessionId] { #expect(try snapshot(engine, sid) == before[sid]) }

        // 补之前，A 又来了一条亲手输入：它不是第一条，不能存
        let n = a.lines.count
        let p = a.typed("迁移之后的一条")
        a.request(base: nil, keep: 0, tail: [p])
        try fx.write(fx.mainURL(a.sessionId), a.lines[n...].map { $0 + "\n" }.joined(), append: true)
        engine.refreshSync()
        #expect(try firstPrompt(fx, a.sessionId) == nil)

        let rep = engine.historyBackfillSync()
        #expect(try firstPrompt(fx, a.sessionId) == "请修这个 问题")
        #expect(try firstPrompt(fx, b.sessionId) == nil)                    // 文件删了，补不上
        #expect(try strings(fx, """
            SELECT e.file_name FROM edits e JOIN files f ON f.id = e.file_id WHERE f.session_id = '\(a.sessionId)' ORDER BY e.ts
            """) == ["Foo.swift", "Bar.md", "Foo.swift"])
        #expect(rep.promptsFilled == 1 && rep.promptsMissing == 1)
        #expect(rep.editsFilled == 3 && rep.editsMissing == 3)
        #expect(rep.isFinished && !engine.historyBackfillPending)
        #expect(rep.sessionsAtStart == 2 && rep.sessionsDone == 2)
    }

    // MARK: 窗口

    @Test("记录窗口：新窗口、/clear 换会话、/resume 回到旧会话、关掉；windows.json 只导入一次")
    func recordWindows() throws {
        let fx = try Fixture()
        let engine = try fx.engine()
        engine.backfillSync()
        let t0 = Date(timeIntervalSince1970: T)
        var w = WindowRecord(id: "123-1800000000000", pid: 123, openedAt: t0, cwd: "/tmp/p", kind: "interactive",
                             entrypoint: "cli", sessions: ["s1"])
        try engine.recordWindowsSync([w], at: t0)
        w.sessions = ["s1", "s2"]                                       // /clear
        try engine.recordWindowsSync([w], at: t0 + 100)
        w.sessions = ["s2", "s1"]                                       // /resume 回到 s1
        try engine.recordWindowsSync([w], at: t0 + 200)
        w.closedAt = t0 + 300
        w.closeObserved = true
        try engine.recordWindowsSync([w], at: t0 + 305)

        #expect(try ints(fx, "SELECT CAST(closed_at - \(T) AS INTEGER) FROM windows") == [300])
        #expect(try ints(fx, "SELECT close_observed FROM windows") == [1])
        #expect(try strings(fx, "SELECT session_id FROM window_sessions ORDER BY position") == ["s2", "s1"])
        #expect(try ints(fx, "SELECT CAST(first_seen - \(T) AS INTEGER) FROM window_sessions ORDER BY position") == [100, 0])
        #expect(try ints(fx, "SELECT CAST(last_seen - \(T) AS INTEGER) FROM window_sessions ORDER BY position") == [200, 300])

        let h = engine.windowHistory(from: t0 - 10, to: t0 + 1000, now: t0 + 1000)
        #expect(h.count == 1)
        #expect(h.first?.sessions.map(\.sessionId) == ["s2", "s1"])
        #expect(h.first?.duration == 300)
        #expect(h.first?.imported == false)

        let imp = WindowRecord(id: "456-1800000050000", pid: 456, openedAt: t0 + 50, closedAt: t0 + 80, closeObserved: true,
                               lastSeenAt: t0 + 80, sessions: ["s3"])
        #expect(try engine.importWindowsOnce([imp, w]) == 1)           // w 已经记过，不重复
        #expect(try engine.importWindowsOnce([imp]) == 0)              // 只导入一次
        let h2 = engine.windowHistory(from: t0 - 10, to: t0 + 1000, now: t0 + 1000)
        #expect(h2.map(\.id) == ["456-1800000050000", "123-1800000000000"])     // 最近打开的在前
        #expect(h2.first { $0.id == "456-1800000050000" }?.imported == true)
    }

    /// 一个会话：三段对话，相隔 1000 秒；第二段里还派了子 agent。返回会话 ID。
    private func threePartSession(_ fx: Fixture) throws -> String {
        let t = Transcript(start: T)
        t.shape()
        let p1 = t.typed("第一段")                                      // T+1
        let r1 = t.request(base: nil, keep: 0, tail: [p1])
        let a1 = t.reply(blocks: [Transcript.text("一")], usage: Transcript.usage(input: 1000, output: 10), requestRef: r1)
        t.advance(1000)
        let p2 = t.typed("第二段")                                      // T+1004
        let r2 = t.request(base: r1, keep: 2, tail: [a1, p2])
        let a2 = t.reply(blocks: [Transcript.toolUse("toolu_sub", name: "Agent", input: ["prompt": "x"])],
                         usage: Transcript.usage(input: 2000, output: 20), requestRef: r2)
        let o2 = t.toolResult("toolu_sub", "完成")
        let r2b = t.request(base: r2, keep: 4, tail: [a2, o2])
        let a2b = t.reply(blocks: [Transcript.text("二")], usage: Transcript.usage(input: 100, output: 5), requestRef: r2b)
        t.advance(1000)
        let p3 = t.typed("第三段")                                      // 约 T+2010
        let r3 = t.request(base: r2b, keep: 6, tail: [a2b, p3])
        t.reply(blocks: [Transcript.text("三")], usage: Transcript.usage(input: 4000, output: 40), requestRef: r3)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let sub = Transcript(sessionId: t.sessionId, agentId: "s1", start: T + 1006)
        let task = sub.userRecord("子任务")
        let s1 = sub.request(base: nil, keep: 0, tail: [task], ttl1h: false, querySource: "agent:builtin:general-purpose")
        sub.reply(blocks: [Transcript.text("子 agent 完成")], usage: Transcript.usage(input: 300, output: 3), requestRef: s1)
        try fx.write(fx.subagentURL(t.sessionId, "s1"), sub.text)
        try fx.writeMeta(t.sessionId, "s1", ["toolUseId": "toolu_sub", "agentType": "general-purpose", "spawnDepth": 1])
        return t.sessionId
    }

    @Test("窗口的用量只算窗口打开期间的回复（含子 agent）；同一个会话先后在两个窗口里，各算各的")
    func windowUsageWithinPeriod() throws {
        let fx = try Fixture()
        let sid = try threePartSession(fx)
        let engine = try fx.engine()
        engine.backfillSync()
        let w1 = WindowRecord(id: "1-1", pid: 1, openedAt: Date(timeIntervalSince1970: T + 500),
                              closedAt: Date(timeIntervalSince1970: T + 1500), closeObserved: true, sessions: [sid])
        let w2 = WindowRecord(id: "2-2", pid: 2, openedAt: Date(timeIntervalSince1970: T + 1800), sessions: [sid])
        try engine.recordWindowsSync([w1, w2], at: Date(timeIntervalSince1970: T + 1800))
        let now = Date(timeIntervalSince1970: T + 3000)
        let h = engine.windowHistory(from: Date(timeIntervalSince1970: T), to: now, now: now)
        let e1 = try #require(h.first { $0.id == "1-1" }), e2 = try #require(h.first { $0.id == "2-2" })
        // 第一个窗口：第二段的两条主线程回复 + 子 agent 的回复
        #expect(e1.sessions.first?.mainUsageByModel["claude-opus-5-5"]?.input == 2100)
        #expect(e1.sessions.first?.subagentUsageByModel["claude-opus-5-5"]?.input == 300)
        #expect(e1.usageByModel["claude-opus-5-5"]?.input == 2400)
        // 第二个窗口（还开着）：只有第三段
        #expect(e2.usageByModel["claude-opus-5-5"]?.input == 4000)
        #expect(e2.closedAt == nil && e2.duration == 1200)
        #expect(e1.primaryModel == "claude-opus-5-5")
        #expect(e1.weighted > 0 && e2.weighted > 0)
        // 活跃时长：各算窗口打开期间开始的那一轮
        let d = try #require(engine.sessionDigest(sessionId: sid))
        #expect(d.episodes.count == 3)
        #expect(e1.activeSeconds == d.episodes[1].seconds)
        #expect(e2.activeSeconds == d.episodes[2].seconds)
        // 会话的活跃时长不超过总时长
        let s = try #require(engine.session(id: sid))
        let span = (s.lastActivity?.timeIntervalSince1970 ?? 0) - (s.firstActivity?.timeIntervalSince1970 ?? 0)
        #expect(d.activeSeconds <= span)
        // 没有窗口的会话
        #expect(engine.sessionsWithoutWindow(from: Date(timeIntervalSince1970: T), to: now).isEmpty)
    }

    @Test("效率那一行（efficiencySummary）：分母是各类别之和，整个会话时等于分析的“加权合计 − 未分析”；只算 since 以后开始的轮次；会话按 ID 排序后加，顺序不同、算两次都逐位相同")
    func efficiencySummaryDefinition() throws {
        let fx = try Fixture()
        let sid = try threePartSession(fx)
        let t = Transcript(start: T + 100)
        t.shape()
        let p = t.typed("另一个会话")
        let r = t.request(base: nil, keep: 0, tail: [p])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 700, output: 30), requestRef: r)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let a = try #require(engine.analysis(sessionId: sid))
        let all = try #require(engine.efficiencySummary(sessionIds: [sid], since: Date(timeIntervalSince1970: 0)))
        #expect(all.episodes == a.episodes.count)
        let sumCats = a.episodes.reduce(0.0) { acc, e in acc + WasteCategory.allCases.reduce(0.0) { $0 + (e.byCategory[$1] ?? 0) } }
        #expect(all.analyzedWeighted == sumCats)
        #expect(abs(all.analyzedWeighted - a.analyzedWeighted) <= 1e-9 * max(1, a.analyzedWeighted))
        #expect(all.effectiveRatio.map { $0 > 0 && $0 <= 1 } == true)
        // 只算 since 以后开始的：第三轮开始以后只剩一轮
        let third = try #require(a.episodes.last?.metrics.startTime)
        let last = try #require(engine.efficiencySummary(sessionIds: [sid], since: third))
        #expect(last.episodes == 1)
        // 两个会话：顺序不同、重复、算两次都逐位相同
        let x = try #require(engine.efficiencySummary(sessionIds: [sid, t.sessionId], since: Date(timeIntervalSince1970: 0)))
        let y = try #require(engine.efficiencySummary(sessionIds: [t.sessionId, sid, sid], since: Date(timeIntervalSince1970: 0)))
        #expect(x == y)
        #expect(x == engine.efficiencySummary(sessionIds: [sid, t.sessionId], since: Date(timeIntervalSince1970: 0)))
        #expect(x.episodes == all.episodes + 1)
    }

    @Test("共用会话、打开期间又重叠的两个窗口：重叠那段的回复和轮次只算给后打开的（和 App 的窗口金额一样）；转成汇总以后冻结的也一样")
    func overlappingWindowsAssignToLater() throws {
        let fx = try Fixture()
        fx.retentionDays = 90
        let sid = try threePartSession(fx)
        let engine = try fx.engine()
        engine.backfillSync()
        // 前一个窗口关得晚（App 发现它关掉的时候），后一个窗口在那之前就打开了，用同一个会话
        let w1 = WindowRecord(id: "1-1", pid: 1, openedAt: Date(timeIntervalSince1970: T + 500),
                              closedAt: Date(timeIntervalSince1970: T + 2500), closeObserved: true, sessions: [sid])
        let w2 = WindowRecord(id: "2-2", pid: 2, openedAt: Date(timeIntervalSince1970: T + 1500), sessions: [sid])
        try engine.recordWindowsSync([w1, w2], at: Date(timeIntervalSince1970: T + 2500))
        let from = Date(timeIntervalSince1970: T), now = Date(timeIntervalSince1970: T + 3000)
        let h = engine.windowHistory(from: from, to: now, now: now)
        let e1 = try #require(h.first { $0.id == "1-1" }), e2 = try #require(h.first { $0.id == "2-2" })
        // 第二段（T+1004 起，只在第一个窗口里）算给第一个；第三段（约 T+2010，两个窗口都开着）只算给后打开的第二个
        #expect(e1.usageByModel["claude-opus-5-5"]?.input == 2400)
        #expect(e2.usageByModel["claude-opus-5-5"]?.input == 4000)
        let d = try #require(engine.sessionDigest(sessionId: sid))
        #expect(e1.activeSeconds == d.episodes[1].seconds)
        #expect(e2.activeSeconds == d.episodes[2].seconds)
        // 两个窗口加起来不重复：等于这两段的合计
        let total = (e1.usageByModel["claude-opus-5-5"]?.input ?? 0) + (e2.usageByModel["claude-opus-5-5"]?.input ?? 0)
        #expect(total == 6400)
        // 转成汇总以后，冻结的用量和活跃时长照样只算一次
        let later = Date(timeIntervalSince1970: T + 200 * 86_400)
        #expect(engine.pruneExpiredDetails(now: later) == 1)
        let after = engine.windowHistory(from: from, to: now, now: now)
        #expect(after.first { $0.id == "1-1" }?.usageByModel == e1.usageByModel)
        #expect(after.first { $0.id == "2-2" }?.usageByModel == e2.usageByModel)
        #expect(after.first { $0.id == "1-1" }?.activeSeconds == e1.activeSeconds)
    }

    @Test("效率那一行的窗口查询（efficiencySummaries）：关掉的窗口只算到关掉的时候；共用会话、打开期间又重叠的轮次只算给后打开的，和窗口历史同一条规则；窗口表的版本跟着变")
    func efficiencyWindowsAssignToLater() throws {
        let fx = try Fixture()
        fx.retentionDays = 90
        let sid = try threePartSession(fx)
        let engine = try fx.engine()
        engine.backfillSync()
        let w1 = WindowRecord(id: "1-1", pid: 1, openedAt: Date(timeIntervalSince1970: T + 500),
                              closedAt: Date(timeIntervalSince1970: T + 2500), closeObserved: true, sessions: [sid])
        var w2 = WindowRecord(id: "2-2", pid: 2, openedAt: Date(timeIntervalSince1970: T + 1500), sessions: [sid])
        try engine.recordWindowsSync([w1, w2], at: Date(timeIntervalSince1970: T + 2500))
        let starts = try #require(engine.analysis(sessionId: sid)).episodes.compactMap { e in
            e.metrics.startTime.map { (index: e.metrics.index, start: $0.timeIntervalSince1970) }
        }
        // 第二段（T+1004 起，只在第一个窗口里）算给第一个；第三段（约 T+2010，两个窗口都开着）只算给后打开的第二个；第一段在两个窗口打开以前
        let second = try #require(starts.first { $0.start >= T + 1000 && $0.start < T + 1500 }).index
        let third = try #require(starts.first { $0.start >= T + 2000 && $0.start < T + 2500 }).index
        let q1 = EfficiencyQuery(id: "1-1", sessionIds: [sid], since: w1.openedAt, until: w1.closedAt)
        let q2 = EfficiencyQuery(id: "2-2", sessionIds: [sid], since: w2.openedAt)
        let now = Date(timeIntervalSince1970: T + 3000)      // 假数据在将来：还开着的窗口算到这个时候（和窗口历史的测试一样）
        let batch = engine.efficiencySummaries([q1, q2], now: now)
        #expect(batch.summaries["1-1"]?.episodes == 1 && batch.summaries["2-2"]?.episodes == 1)
        #expect(engine.efficiencyEpisodes(q1, now: now) == [sid: [second]])
        #expect(engine.efficiencyEpisodes(q2, now: now) == [sid: [third]])
        // 两个窗口加起来不重复：等于不分窗口、从第一个窗口打开起算的合计
        let all = try #require(engine.efficiencySummaries([EfficiencyQuery(id: "x", sessionIds: [sid], since: w1.openedAt,
                                                                           isWindow: false)], now: now).summaries["x"])
        let s1 = try #require(batch.summaries["1-1"]), s2 = try #require(batch.summaries["2-2"])
        #expect(all.episodes == 2 && abs(s1.analyzedWeighted + s2.analyzedWeighted - all.analyzedWeighted) < 1e-6)
        // 库里还没记上的窗口（App 刚看到它）：用查询自己的这段，照样能算
        let fresh = EfficiencyQuery(id: "3-3", sessionIds: [sid], since: Date(timeIntervalSince1970: T + 2600))
        #expect(engine.efficiencySummaries([fresh], now: now).summaries["3-3"] == nil)       // 那以后没有轮次
        let early = EfficiencyQuery(id: "0-0", sessionIds: [sid], since: Date(timeIntervalSince1970: T - 100))
        #expect(engine.efficiencyEpisodes(early, now: now)[sid]?.count == 1)          // 只有第一段：后两段在后打开的两个窗口里
        // 窗口表的版本：窗口关掉时变，会话的版本不变
        let before = engine.analysisVersions()
        w2.closedAt = Date(timeIntervalSince1970: T + 2900)
        w2.closeObserved = true
        try engine.recordWindowsSync([w2], at: Date(timeIntervalSince1970: T + 2900))
        let after = engine.analysisVersions()
        #expect(after.windows != before.windows && after.sessions == before.sessions)
    }

    @Test("转成汇总以后：窗口历史、会话概要、无窗口信息的会话，数字都和之前一样")
    func frozenAfterRollup() throws {
        let fx = try Fixture()
        fx.retentionDays = 90
        let sid = try threePartSession(fx)
        let other = try sessionWithEdits(fx, start: T + 5000).sessionId
        let engine = try fx.engine()
        engine.backfillSync()
        let w = WindowRecord(id: "1-1", pid: 1, openedAt: Date(timeIntervalSince1970: T + 500),
                             closedAt: Date(timeIntervalSince1970: T + 2500), closeObserved: true, sessions: [sid])
        try engine.recordWindowsSync([w], at: Date(timeIntervalSince1970: T + 2500))
        let from = Date(timeIntervalSince1970: T), to = Date(timeIntervalSince1970: T + 100_000)
        let before = engine.windowHistory(from: from, to: to, now: to)
        let digest = try #require(engine.sessionDigest(sessionId: other))
        let loose = engine.sessionsWithoutWindow(from: from, to: to)
        #expect(loose.map(\.sessionId) == [other])

        #expect(engine.pruneExpiredDetails(now: Date(timeIntervalSince1970: T + 200 * 86_400)) == 2)
        let after = engine.windowHistory(from: from, to: to, now: to)
        #expect(after.count == 1)
        #expect(after.first?.usageByModel == before.first?.usageByModel)
        #expect(after.first?.activeSeconds == before.first?.activeSeconds)
        #expect(after.first?.weighted == before.first?.weighted)
        #expect(after.first?.sessions.first?.isRollup == true)
        let d2 = try #require(engine.sessionDigest(sessionId: other))
        #expect(d2.isRollup)
        #expect(d2.tools == digest.tools && d2.editedFiles == digest.editedFiles && d2.firstPrompt == digest.firstPrompt)
        #expect(d2.episodes == digest.episodes && d2.activeSeconds == digest.activeSeconds)
        let loose2 = engine.sessionsWithoutWindow(from: from, to: to)
        #expect(loose2.map(\.sessionId) == [other])
        #expect(loose2.first?.usageByModel == loose.first?.usageByModel)
        #expect(loose2.first?.activeSeconds == loose.first?.activeSeconds)
        #expect(loose2.first?.isRollup == true)
    }

    // MARK: 摘要

    @Test("生成的摘要：存、读、删，按时间段合计花费")
    func summaries() throws {
        let fx = try Fixture()
        let engine = try fx.engine()
        let s = GeneratedSummary(sessionId: "s1", createdAt: Date(timeIntervalSince1970: T), model: "claude-haiku-5-5",
                                 text: "改了登录流程", keywords: ["登录", "修复"], inputVersion: 1,
                                 usageByModel: ["claude-haiku-5-5": TokenUsage(input: 4000, output: 200)], weighted: 4100,
                                 cost: 0.0005, reportedCost: 0.00047)
        try engine.saveSummary(s)
        #expect(engine.summaries(sessionId: "s1") == [s])
        #expect(engine.summaryCosts(from: Date(timeIntervalSince1970: T - 1), to: Date(timeIntervalSince1970: T + 1)) == (1, 0.0005))
        try engine.deleteSummary(sessionId: "s1", createdAt: s.createdAt)
        #expect(engine.summaries(sessionId: "s1").isEmpty)
    }

    // MARK: 计时

    @Test("1 万个窗口的模拟库：查全部窗口的历史")
    func tenThousandWindows() throws {
        let fx = try Fixture()
        let engine = try fx.engine()
        do {
            let db = try SQLiteDB(path: fx.dbURL.path)
            try db.transaction {
                let w = try db.prepare("INSERT INTO windows(id, pid, opened_at, closed_at, close_observed, source) VALUES (?,?,?,?,1,'app')")
                let ws = try db.prepare("INSERT INTO window_sessions(window_id, session_id, position, first_seen, last_seen) VALUES (?,?,0,?,?)")
                let s = try db.prepare("INSERT INTO sessions(session_id, title, first_ts, last_ts) VALUES (?,?,?,?)")
                for i in 0..<10_000 {
                    let opened = T + Double(i) * 3000
                    try w.bind("w\(i)", i, opened, opened + 1800).run()
                    try ws.bind("w\(i)", "s\(i)", opened, opened + 1800).run()
                    try s.bind("s\(i)", "会话 \(i)", opened, opened + 1700).run()
                }
            }
        }
        let started = Date()
        let h = engine.windowHistory(from: Date(timeIntervalSince1970: T - 1), to: Date(timeIntervalSince1970: T + 4e7),
                                     now: Date(timeIntervalSince1970: T + 4e7))
        let elapsed = Date().timeIntervalSince(started)
        print("1 万个窗口的历史查询：\(String(format: "%.3f", elapsed)) 秒")
        #expect(h.count == 10_000)
        #expect(elapsed < 5)            // 调试版的宽松上限；正式的计时用发布版，写进报告
    }
}
