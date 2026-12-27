import Foundation

// MARK: - 保留策略：请求级明细保留 90 天，更早的只留会话级和 episode 级汇总

extension TokenEfficiencyEngine {
    /// 把最后一次活动早于 `detailRetentionDays` 天的会话换成汇总：存会话汇总、浪费分析（不含逐条判定）和按小时的用量，
    /// 删掉回复、请求、消息、工具调用等请求级明细。引擎在回填结束后和每天第一次刷新时自动做一次。返回处理的会话数。
    @discardableResult
    public func pruneExpiredDetails(now: Date = Date()) -> Int {
        guard let days = configuration.detailRetentionDays else { return 0 }
        return ingestQueue.sync {
            (try? pruneNow(cutoff: now.timeIntervalSince1970 - Double(days) * 86_400, now: now)) ?? 0
        }
    }

    /// 距上次清理超过一天才做（只在 ingestQueue 上调用；空闲时只比内存里的时间，不碰数据库）。
    func autoPruneIfDue(now: Date = Date()) {
        guard let days = configuration.detailRetentionDays else { return }
        let t = now.timeIntervalSince1970
        if lastPruneCheck == nil {
            var last = 0.0
            try? writeDB.prepare("SELECT value FROM meta WHERE key = 'last_prune'").rows { r in last = Double(r.string(0) ?? "") ?? 0 }
            lastPruneCheck = last
        }
        guard t - (lastPruneCheck ?? 0) > 86_400 else { return }
        lastPruneCheck = t
        _ = try? pruneNow(cutoff: t - Double(days) * 86_400, now: now)
    }

    /// 只在 ingestQueue 上调用。
    func pruneNow(cutoff: Double, now: Date) throws -> Int {
        try writeDB.exec("INSERT OR REPLACE INTO meta(key, value) VALUES ('last_prune', '\(now.timeIntervalSince1970)')")
        var ids: [String] = []
        try writeDB.prepare("SELECT session_id FROM sessions WHERE COALESCE(pruned, 0) = 0 AND last_ts IS NOT NULL AND last_ts < ?")
            .bind(cutoff).rows { r in if let s = r.string(0) { ids.append(s) } }
        guard !ids.isEmpty else { return 0 }
        let reader = StoreReader(db: writeDB, weights: configuration.weights, live: [:], excludedCwdPrefixes: [])
        // 删了这些会话的明细（回复、账本都在里面）：通知一次，宿主只重取有变化的会话时才知道要去掉它们（2026-11-08）
        var pruned = Set<String>()
        defer {
            if !pruned.isEmpty {
                var c = ChangeSet()
                c.sessionIds = pruned
                notify(c)
            }
        }
        for sid in ids {
            guard var summary = try reader.sessions(only: sid).first else { continue }
            summary.isLive = false
            var a = try SessionClassifier(reader: reader, rules: configuration.analysisRules, sessionId: sid).run()
            a.judgments = []                 // 逐条判定是请求级明细，不保留；各类别合计、episode 指标、纠正保留
            a.topRequests = []
            a.requestParts = nil             // 时间线的逐条请求也是明细（2026-11-07）
            a.wasteRequests = nil
            a.isRollup = true
            var hourly: [String: [String: TokenUsage]] = [:]
            try writeDB.prepare("""
                SELECT CAST(r.ts / 3600 AS INTEGER), r.model, SUM(r.input), SUM(r.cache_5m), SUM(r.cache_1h), SUM(r.cache_read),
                  SUM(r.output), SUM(r.thinking)
                FROM replies r JOIN files f ON f.id = r.file_id
                WHERE f.session_id = ? AND r.owned = 1 AND r.family = 'claude' AND r.ts IS NOT NULL GROUP BY 1, 2
                """).bind(sid).rows { r in
                hourly[String(r.int(0)), default: [:]][r.string(1) ?? ""] = TokenUsage(
                    input: r.int(2), cacheWrite5m: r.int(3), cacheWrite1h: r.int(4), cacheRead: r.int(5), output: r.int(6),
                    thinking: r.int(7))
            }
            // 汇总要一直留着：JSON 再压缩（LZFSE），每个会话约几 KB
            let summaryData = try PackedJSON.encode(summary), analysisData = try PackedJSON.encode(a)
            let hourlyData = try PackedJSON.encode(hourly)
            // 会话历史（结构版本 8）：只有明细才算得出的数字（工具统计、改过的文件名、每轮活跃时长），
            // 和这个会话在每个窗口打开期间的用量，删明细之前冻结
            let historyData = try PackedJSON.encode(frozenHistory(sid, reader: reader))
            let windowFrozen = try frozenWindowSessions(sid, reader: reader, now: now)
            // 会话文件已经被 Claude Code 删掉的：files 表里的行也删掉（这些行只用来跳过已经读过的文件）；文件还在的保留
            var gone: [(id: Int64, path: String)] = []
            try writeDB.prepare("SELECT id, path FROM files WHERE session_id = ?").bind(sid).rows { r in
                let p = r.string(1) ?? ""
                if !FileManager.default.fileExists(atPath: p) { gone.append((Int64(r.int(0)), p)) }
            }
            try writeDB.transaction {
                try writeDB.prepare("""
                    INSERT OR REPLACE INTO session_rollups(session_id, summary, analysis, hourly, pruned_at, history)
                    VALUES (?,?,?,?,?,?)
                    """).bind(sid, summaryData, analysisData, hourlyData, now.timeIntervalSince1970, historyData).run()
                for (windowId, data) in windowFrozen {
                    try writeDB.prepare("UPDATE window_sessions SET frozen = ? WHERE window_id = ? AND session_id = ?")
                        .bind(data, windowId, sid).run()
                }
                try addUsageRollups(hourly, sign: 1)
                try deleteDetails(sid)
                try writeDB.prepare("UPDATE sessions SET pruned = 1 WHERE session_id = ?").bind(sid).run()
                // 续读状态也用不上了（之后真有新数据会整个会话重新解析）；偏移和 inode 留着，文件没变就不再读
                try writeDB.prepare("DELETE FROM file_states WHERE file_id IN (SELECT id FROM files WHERE session_id = ?)")
                    .bind(sid).run()
                for g in gone {
                    try writeDB.prepare("DELETE FROM files WHERE id = ?").bind(g.id).run()
                    try writeDB.prepare("DELETE FROM unknown_record_types WHERE file_id = ?").bind(g.id).run()
                }
            }
            pruned.insert(sid)
            for g in gone {
                knownFiles?[g.path] = nil
                dropAnalyzer(g.path)
            }
        }
        try? writeDB.exec("PRAGMA incremental_vacuum")
        return ids.count
    }

    func addUsageRollups(_ hourly: [String: [String: TokenUsage]], sign: Int) throws {
        let s = try writeDB.prepare("""
            INSERT INTO usage_rollups(hour, model, input, cache_5m, cache_1h, cache_read, output, thinking) VALUES (?,?,?,?,?,?,?,?)
            ON CONFLICT(hour, model) DO UPDATE SET input = input + excluded.input, cache_5m = cache_5m + excluded.cache_5m,
              cache_1h = cache_1h + excluded.cache_1h, cache_read = cache_read + excluded.cache_read,
              output = output + excluded.output, thinking = thinking + excluded.thinking
            """)
        for (hour, models) in hourly {
            for (model, u) in models {
                try s.bind(Int(hour) ?? 0, model, sign * u.input, sign * u.cacheWrite5m, sign * u.cacheWrite1h,
                           sign * u.cacheRead, sign * u.output, sign * u.thinking).run()
            }
        }
        try writeDB.exec("DELETE FROM usage_rollups WHERE input = 0 AND cache_5m = 0 AND cache_1h = 0 AND cache_read = 0 AND output = 0")
    }

    func deleteDetails(_ sid: String) throws {
        for t in Schema.detailTables {
            try writeDB.prepare("DELETE FROM \(t) WHERE file_id IN (SELECT id FROM files WHERE session_id = ?)").bind(sid).run()
        }
        try writeDB.prepare("DELETE FROM episodes WHERE session_id = ?").bind(sid).run()
    }

    /// 已转成汇总的会话又有了新数据（隔了很久又 resume）：撤掉汇总，整个会话从头解析（会话文件还在的话）。
    func unpruneIfNeeded(_ sid: String) throws -> Bool {
        var pruned = false
        try writeDB.prepare("SELECT pruned FROM sessions WHERE session_id = ?").bind(sid).rows { r in pruned = r.int(0) == 1 }
        guard pruned else { return false }
        var hourlyData: Data?
        try writeDB.prepare("SELECT hourly FROM session_rollups WHERE session_id = ?").bind(sid).rows { r in hourlyData = r.data(0) }
        let hourly = PackedJSON.decode([String: [String: TokenUsage]].self, from: hourlyData) ?? [:]
        var fileRows: [(id: Int64, kind: TranscriptFile.Kind, path: String)] = []
        try writeDB.prepare("SELECT id, kind, path FROM files WHERE session_id = ?").bind(sid).rows { r in
            fileRows.append((Int64(r.int(0)), r.string(1) == "subagent" ? .subagent : .main, r.string(2) ?? ""))
        }
        try writeDB.transaction {
            try addUsageRollups(hourly, sign: -1)
            try writeDB.prepare("DELETE FROM session_rollups WHERE session_id = ?").bind(sid).run()
            try writeDB.prepare("UPDATE sessions SET pruned = 0 WHERE session_id = ?").bind(sid).run()
            // 明细会重新解析出来：窗口里冻结的用量作废，改回现算
            try writeDB.prepare("UPDATE window_sessions SET frozen = NULL WHERE session_id = ?").bind(sid).run()
            for f in fileRows { try writer.resetFile(f.id, kind: f.kind, sessionId: sid) }
        }
        for f in fileRows {
            dropAnalyzer(f.path)
            if var k = knownFiles?[f.path] {
                k.offset = 0
                k.inode = 0
                knownFiles?[f.path] = k
            }
        }
        return true
    }
}

extension StoreReader {
    /// 已转成汇总的会话的浪费分析。
    func rollupAnalysis(_ sid: String) throws -> SessionAnalysis? {
        var data: Data?
        try db.prepare("SELECT analysis FROM session_rollups WHERE session_id = ?").bind(sid).rows { r in data = r.data(0) }
        return PackedJSON.decode(SessionAnalysis.self, from: data)
    }

    /// 已转成汇总的会话的会话级汇总。
    func rollupSummaries(only sid: String? = nil) throws -> [String: SessionSummary] {
        var out: [String: SessionSummary] = [:]
        let s = try db.prepare("SELECT session_id, summary FROM session_rollups" + (sid == nil ? "" : " WHERE session_id = ?"))
        if let sid { s.bind(sid) } else { s.bind() }
        try s.rows { r in
            if let id = r.string(0), let v = PackedJSON.decode(SessionSummary.self, from: r.data(1)) { out[id] = v }
        }
        return out
    }
}
