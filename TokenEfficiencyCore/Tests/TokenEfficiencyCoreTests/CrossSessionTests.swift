import Foundation
import Testing
@testable import TokenEfficiencyCore

/// 跨会话模式（视图 ④，2026-11-08）：按天分、和逐轮相加一样、30 天的边界、夏令时那天、未识别的记录类型。
@Suite("跨会话模式")
struct CrossSessionTests {
    private func calendar(_ zone: String) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: zone)!
        return c
    }

    @Test("按天分：每轮算在开始那天（跨 0 点的整个算前一天）；各类别之和和逐轮相加一样；30 天以前的不算；会话按加权排")
    func dailySplit() throws {
        let cal = calendar("Asia/Shanghai")
        let now = cal.date(from: DateComponents(year: 2027, month: 1, day: 20, hour: 12))!
        let today = cal.startOfDay(for: now)
        let day = 86_400.0
        let a = Transcript(start: today.timeIntervalSince1970 - 2 * day + 3600 - 1)        // 前天 1 点
        a.shape()
        func round(_ t: Transcript, _ text: String, input: Int) {
            let p = t.typed(text)
            let r = t.request(base: nil, keep: 0, tail: [p])
            t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: input, output: 10), requestRef: r)
        }
        round(a, "前天一点", input: 100)
        a.advance(day + 22 * 3600 + 3540)                                                  // 昨天 23:59 开始一轮（跨 0 点）
        round(a, "昨天快到半夜", input: 200)
        let b = Transcript(start: today.timeIntervalSince1970 + 600)                       // 今天 0:10
        b.shape()
        round(b, "今天", input: 900)
        let old = Transcript(start: today.timeIntervalSince1970 - 40 * day)                // 40 天以前：不算
        old.shape()
        round(old, "很早", input: 50)
        let fx = try Fixture()
        for t in [a, b, old] { try fx.write(fx.mainURL(t.sessionId), t.text) }
        let engine = try fx.engine()
        engine.backfillSync()

        let d = engine.crossSessionSummary(days: 30, now: now, calendar: cal)
        #expect(d.days.count == 30 && d.days.first?.start == cal.date(byAdding: .day, value: -29, to: today) && d.days.last?.start == today)
        let byDay = Dictionary(uniqueKeysWithValues: d.days.map { ($0.start, $0) })
        let yesterday = cal.date(byAdding: .day, value: -1, to: today)!, twoDaysAgo = cal.date(byAdding: .day, value: -2, to: today)!
        #expect(byDay[twoDaysAgo]?.episodes == 1 && byDay[yesterday]?.episodes == 1 && byDay[today]?.episodes == 1)
        #expect(byDay[today]?.sessions == [b.sessionId])
        // 和逐轮相加一样（同一批轮次、同样的类别；和 ① 一样，开头那一轮也算）
        var expected: [WasteCategory: Double] = [:]
        var count = 0
        for sid in [a.sessionId, b.sessionId] {
            for e in try #require(engine.analysis(sessionId: sid)).episodes where e.metrics.startTime != nil {
                expected.merge(e.byCategory, uniquingKeysWith: +)
                count += 1
            }
        }
        #expect(d.days.reduce(0) { $0 + $1.episodes } == count && count >= 3)
        var got: [WasteCategory: Double] = [:]
        for dd in d.days { got.merge(dd.byCategory, uniquingKeysWith: +) }
        #expect(got.keys.sorted { $0.rawValue < $1.rawValue } == expected.keys.sorted { $0.rawValue < $1.rawValue })
        for (k, v) in expected { #expect(abs((got[k] ?? 0) - v) < 1e-6) }
        #expect(d.sessions.map(\.id) == [b.sessionId, a.sessionId])                        // 今天那个加权大
        #expect(d.sessions.first?.project == "/tmp/fixture" && d.sessions.last?.episodes == 2)
        #expect(!d.sessions.contains { $0.id == old.sessionId })
    }

    @Test("夏令时开始那天（纽约 2027-03-14 只有 23 小时）：那天 23:30 开始的一轮算那天；30 天的第一天 0 点整开始的算、前一秒的不算")
    func dstAndBoundary() throws {
        let cal = calendar("America/New_York")
        let now = cal.date(from: DateComponents(year: 2027, month: 3, day: 20, hour: 9))!
        let dstDay = cal.date(from: DateComponents(year: 2027, month: 3, day: 14))!
        let lateOnDST = cal.date(from: DateComponents(year: 2027, month: 3, day: 14, hour: 23, minute: 30))!
        let firstDay = cal.date(byAdding: .day, value: -29, to: cal.startOfDay(for: now))!
        func one(_ at: Date, _ text: String) -> Transcript {
            let t = Transcript(start: at.timeIntervalSince1970 - 1)    // typed 这一行的时间正好是 at
            t.shape()
            let p = t.typed(text)
            let r = t.request(base: nil, keep: 0, tail: [p])
            t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, output: 10), requestRef: r)
            return t
        }
        let fx = try Fixture()
        let a = one(lateOnDST, "夏令时那天晚上"), b = one(firstDay, "第一天零点"), c = one(firstDay.addingTimeInterval(-2), "前一秒")
        for t in [a, b, c] { try fx.write(fx.mainURL(t.sessionId), t.text) }
        let engine = try fx.engine()
        engine.backfillSync()
        let d = engine.crossSessionSummary(days: 30, now: now, calendar: cal)
        let byDay = Dictionary(uniqueKeysWithValues: d.days.map { ($0.start, $0) })
        #expect(byDay[dstDay]?.sessions == [a.sessionId])
        #expect(byDay[firstDay]?.sessions == [b.sessionId])
        #expect(!d.sessions.contains { $0.id == c.sessionId })
    }

    @Test("未识别的记录类型：按类型名记，现在认识的（session-owner）不算；文件整个重新解析时清掉重记")
    func unknownTypes() throws {
        let fx = try Fixture()
        let t = Transcript(start: Date().timeIntervalSince1970 - 3600)
        t.shape()
        let p = t.typed("你好")
        let r = t.request(base: nil, keep: 0, tail: [p])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, output: 10), requestRef: r)
        t.raw(["type": "brand-new-type", "sessionId": t.sessionId, "x": 1])
        t.raw(["type": "brand-new-type", "sessionId": t.sessionId, "x": 2])
        t.raw(["type": "session-owner", "sessionId": t.sessionId, "accountUuid": "a"])
        t.raw(["sessionId": t.sessionId, "noType": true])
        let url = fx.mainURL(t.sessionId)
        try fx.write(url, t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        #expect(engine.unknownRecordTypes(sessionIds: [t.sessionId]) == [t.sessionId: ["brand-new-type": 2, "（没有 type）": 1]])
        // 以前的引擎记下、现在认识了的类型（比如 session-owner）：表里有也不算
        do {
            let db = try SQLiteDB(path: fx.dbURL.path)
            try db.exec("INSERT INTO unknown_record_types(file_id, type, count) SELECT id, 'session-owner', 5 FROM files WHERE session_id = '\(t.sessionId)'")
        }
        #expect(engine.unknownRecordTypes(sessionIds: [t.sessionId]) == [t.sessionId: ["brand-new-type": 2, "（没有 type）": 1]])
        let d = engine.crossSessionSummary(days: 30)
        #expect(d.unknownTypes == ["brand-new-type": 2, "（没有 type）": 1] && d.unknownBySession[t.sessionId]?["brand-new-type"] == 2)
        // switch 里认识的类型都在 knownRecordTypes 里（session-owner 在、brand-new-type 不在）
        #expect(FileAnalyzer.knownRecordTypes.contains("session-owner") && !FileAnalyzer.knownRecordTypes.contains("brand-new-type"))
        // 文件换成一个更短的新文件（inode 变了）：从头重新解析，这个文件原来记的清掉，只剩新文件里的
        let short = Transcript(sessionId: t.sessionId, start: Date().timeIntervalSince1970 - 3000)
        short.shape()
        let p2 = short.typed("短")
        let r2 = short.request(base: nil, keep: 0, tail: [p2])
        short.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, output: 10), requestRef: r2)
        short.raw(["type": "another-new-type", "sessionId": t.sessionId])
        try FileManager.default.removeItem(at: url)
        try fx.write(url, short.text)
        _ = engine.refreshSync()
        #expect(engine.unknownRecordTypes(sessionIds: [t.sessionId]) == [t.sessionId: ["another-new-type": 1]])
    }

    @Test("冷缓存：只分析近 30 天有活动的会话（更早的不碰、不算可疑的基准）；30 天前开始、昨天又有一轮的会话只算 30 天里那轮；没归到轮次的加权单列")
    func onlyRecentSessionsWhenCold() throws {
        let cal = calendar("Asia/Shanghai")
        let now = cal.date(from: DateComponents(year: 2027, month: 1, day: 20, hour: 12))!
        let today = cal.startOfDay(for: now)
        let day = 86_400.0
        func round(_ t: Transcript, _ text: String) {
            let p = t.typed(text)
            let r = t.request(base: nil, keep: 0, tail: [p])
            t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 100, output: 10), requestRef: r)
        }
        let recent = Transcript(start: today.timeIntervalSince1970 - 3 * day + 3600)             // 3 天前
        recent.shape()
        round(recent, "最近")
        let old = Transcript(start: today.timeIntervalSince1970 - 60 * day)                       // 60 天前：不碰
        old.shape()
        round(old, "很早")
        let longRunning = Transcript(start: today.timeIntervalSince1970 - 45 * day + 3600)        // 45 天前开始，昨天又来一轮
        longRunning.shape()
        round(longRunning, "四十五天前")
        longRunning.advance(44 * day)
        round(longRunning, "昨天")
        // 找不到父调用的子 agent：它的加权归不到任何一轮
        let sub = Transcript(sessionId: recent.sessionId, agentId: "x1", start: today.timeIntervalSince1970 - 3 * day + 7200)
        sub.shape()
        round(sub, "子任务")
        let fx = try Fixture()
        for t in [recent, old, longRunning] { try fx.write(fx.mainURL(t.sessionId), t.text) }
        try fx.write(fx.subagentURL(recent.sessionId, "x1"), sub.text)
        do {
            let engine = try fx.engine()
            engine.backfillSync()
        }
        let engine = try fx.engine()                                                              // 新的引擎：缓存是空的
        let d = engine.crossSessionSummary(days: 30, now: now, calendar: cal)
        let cached = engine.withReader { _ in
            (Set(engine.efficiencyCache.keys), Set(engine.episodeStatCache.keys), Set(engine.analysisCache.keys))
        }
        let wanted: Set = [recent.sessionId, longRunning.sessionId]
        #expect(cached.0 == wanted && cached.1 == wanted && cached.2.isSubset(of: wanted))
        #expect(Set(d.sessions.map(\.id)) == wanted)
        // ④ 只读 sessions 表挑会话（crossSessionHeads），和 sessions(activeSince:) 挑出的一样
        #expect(Set(engine.sessions(activeSince: d.days[0].start).map(\.sessionId)) == wanted)
        let lr = try #require(d.sessions.first { $0.id == longRunning.sessionId })
        #expect(lr.episodes == 1 && lr.episodesByDay == [cal.date(byAdding: .day, value: -1, to: today)!: 1])
        let a = try #require(engine.analysis(sessionId: recent.sessionId))
        let expected = a.weighted - a.episodes.reduce(0) { $0 + $1.metrics.weighted }
        #expect(expected > 0 && abs(d.unattributed - expected) < 1e-9)
        #expect(abs(d.days.reduce(0) { $0 + $1.analyzed } - d.sessions.reduce(0) { $0 + $1.analyzed }) < 1e-6)   // 按天和按会话加起来一样
    }

    @Test("0 点切夏令时（开罗 2027-04-30 0 点直接跳到 1 点）：那天从 1 点算起，前后几天照样从 0 点；前一天 0:30、第一天 0:30、那天 1:30 开始的轮都算对")
    func midnightDST() throws {
        let cal = calendar("Africa/Cairo")
        func at(_ m: Int, _ d: Int, _ h: Int, _ minute: Int = 0) -> Date {
            cal.date(from: DateComponents(year: 2027, month: m, day: d, hour: h, minute: minute))!
        }
        for now in [at(4, 30, 15), at(5, 16, 9)] {
            let starts = CrossSessionData.dayStarts(days: 30, now: now, calendar: cal)
            #expect(starts.count == 30 && cal.isDate(starts[29], inSameDayAs: now))
            for s in starts {
                let switchDay = cal.component(.month, from: s) == 4 && cal.component(.day, from: s) == 30
                #expect(cal.component(.hour, from: s) == (switchDay ? 1 : 0) && cal.component(.minute, from: s) == 0)
            }
            for (a, b) in zip(starts, starts.dropFirst()) { #expect(CrossSessionData.nextDayStart(after: a, calendar: cal) == b) }
        }
        let now = at(4, 30, 15)
        let first = CrossSessionData.dayStarts(days: 30, now: now, calendar: cal)[0]
        func one(_ t0: Date, _ text: String) -> Transcript {
            let t = Transcript(start: t0.timeIntervalSince1970 - 1)          // typed 这一行的时间正好是 t0
            t.shape()
            let p = t.typed(text)
            let r = t.request(base: nil, keep: 0, tail: [p])
            t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, output: 10), requestRef: r)
            return t
        }
        let a = one(at(4, 29, 0, 30), "前一天零点半"), b = one(first.addingTimeInterval(1800), "第一天零点半"), c = one(at(4, 30, 1, 30), "切换那天")
        let fx = try Fixture()
        for t in [a, b, c] { try fx.write(fx.mainURL(t.sessionId), t.text) }
        let engine = try fx.engine()
        engine.backfillSync()
        let d = engine.crossSessionSummary(days: 30, now: now, calendar: cal)
        let byDay = Dictionary(uniqueKeysWithValues: d.days.map { ($0.start, $0) })
        #expect(byDay[at(4, 29, 0)]?.sessions == [a.sessionId])
        #expect(byDay[first]?.sessions == [b.sessionId])
        #expect(byDay[at(4, 30, 1)]?.sessions == [c.sessionId])
    }

    @Test("认识的记录类型（按字面列的 27 种，2026-12-17 起）：各喂一条（只有 type 和 sessionId），未识别只有列表外的那一种；集合正好是这 27 种；这一轮照样在")
    func everyKnownType() throws {
        let fx = try Fixture()
        let t = Transcript(start: Date().timeIntervalSince1970 - 3600)
        t.shape()
        let p = t.typed("你好")
        let r = t.request(base: nil, keep: 0, tail: [p])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, output: 10), requestRef: r)
        // 期望值按字面写（不取自被测的集合）：集合里少了一种，那种记录就会算成未识别
        let known = ["assistant", "user", "api-request", "api-request-blob", "api-request-shape", "system", "cost-state", "ai-title",
                     "attachment", "mode", "permission-mode", "atis-latch", "last-prompt", "file-history-delta", "file-history-snapshot",
                     "queue-operation", "agent-name", "tools-used", "agent-setting", "continued-in", "fork-context-ref", "session-owner",
                     "data-flow-records", "api-request-route", "derived-from", "artifact-autoreact-ledger", "pr-link"]
        #expect(FileAnalyzer.knownRecordTypes == Set(known))
        for type in known { t.raw(["type": type, "sessionId": t.sessionId]) }
        t.raw(["type": "not-in-the-set", "sessionId": t.sessionId])
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        #expect(engine.unknownRecordTypes(sessionIds: [t.sessionId]) == [t.sessionId: ["not-in-the-set": 1]])
        #expect(engine.crossSessionSummary(days: 30).sessions.map(\.id) == [t.sessionId])
    }
}
