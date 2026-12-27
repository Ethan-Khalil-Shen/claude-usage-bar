import Foundation

/// 诊断数字：解析是否完整、上下文还原是否可信。
public struct Diagnostics: Sendable, Codable {
    public var files = 0
    public var lines = 0
    public var badLines = 0
    public var longLinesSkipped = 0
    public var unknownRecordTypes = 0
    public var requests = 0
    public var requestsWithUnresolvedMessages = 0
    public var unresolvedMessages = 0
    public var requestsWithInvalidCacheBreakpoints = 0
    /// 上下文里累计有 PDF 的请求；PDF 块数未知的请求（结构版本 6 留下、文件已经删掉没法重新解析的）。
    public var requestsWithDocuments = 0
    public var requestsWithUnknownDocuments = 0
    /// 不含图片和 PDF、上下文完整还原、有回复的请求：还原出的字符数和 usage 输入 token 的相关系数（全部请求合在一起算，只作参考：
    /// 各会话“每个 token 几个字符”不同，中文多的会话每个字占的 token 多，合在一起算会被拉低）。
    public var sizeTokenCorrelation: Double?
    public var sizeTokenSamples = 0
    /// 同样条件、但 PDF 块数未知的请求：不进相关系数，单独计数。
    public var sizeTokenUnknownDocuments = 0
    /// 会话文件还在、PDF 块数却是未知的行（消息、请求、有结果的工具调用），应为 0（2026-10-31 加）。
    /// 块数未知只该出现在文件已经被删掉、没法重新解析的会话里；PDF 扫描还没做完时，待扫描的文件里也会有，另记在下一项。
    public var unknownDocumentRowsInExistingFiles = 0
    /// 上一项里，还在等 PDF 扫描的文件（`files.pdf_scan` 为 NULL）里的行。扫描做完后应为 0。
    public var unknownDocumentRowsPendingScan = 0
    /// 会话文件还在、文件名却是空的编辑（结构版本 8 起）；后台补完（`historyBackfillPending` 为 false）后应为 0。
    public var editsWithoutFileNameInExistingFiles = 0
    /// 主文件还在、有亲手输入的轮次、第一条 prompt 却是空的会话（结构版本 8 起）；后台补完后应为 0。
    public var sessionsWithoutFirstPromptInExistingFiles = 0
    /// 从结构版本 7 迁移来、还没补完文件名和第一条 prompt。
    public var historyBackfillPending = false
    /// 按文件分开算的相关系数（引擎估算时也是每个文件用自己的比值）：样本不少于 `perFileMinimumSamples` 条的文件里最低的、按样本数加权的平均。
    public var perFileCorrelationMinimum: Double?
    public var perFileCorrelationMean: Double?
    public var perFileCorrelationFiles = 0
    public var perFileMinimumSamples = 20
    /// 字符 / 输入 token 的中位数。
    public var charactersPerToken: Double?
    public var sessionsWithBrokenReconciliation: [String] = []
}

/// 只读查询。只在引擎的查询队列上用。
struct StoreReader {
    let db: SQLiteDB
    let weights: WeightTable
    let live: [String: LiveSessionState]
    let excludedCwdPrefixes: [String]
    let now = Date().timeIntervalSince1970
    var resolver: StatusResolver { StatusResolver(live: live, now: now) }

    static let defaultRatio = 2.8

    private func usage(_ r: Statement.Row, from i: Int32) -> TokenUsage {
        TokenUsage(input: r.int(i), cacheWrite5m: r.int(i + 1), cacheWrite1h: r.int(i + 2), cacheRead: r.int(i + 3),
                   output: r.int(i + 4), thinking: r.int(i + 5))
    }

    private static let usageColumns = "SUM(r.input), SUM(r.cache_5m), SUM(r.cache_1h), SUM(r.cache_read), SUM(r.output), SUM(r.thinking)"

    /// 库里的 'open'（最后一条、还没回复）在查询时怎么算，见 `StatusResolver`。
    private func resolve(_ status: String, session: String, kind: String?, fileMtime: Double?) -> RequestStatus {
        resolver.resolve(status, session: session, subagent: kind == "subagent", fileMtime: fileMtime)
    }

    // MARK: 会话

    func sessions(only sessionId: String? = nil) throws -> [SessionSummary] {
        let filter = sessionId == nil ? "" : " AND f.session_id = ?"
        func bindFilter(_ s: Statement) -> Statement { sessionId.map { s.bind($0) } ?? s.bind() }

        var meta: [String: (dir: String?, cwd: String?, title: String?, first: Double?, last: Double?)] = [:]
        try bindFilter(db.prepare("SELECT session_id, project_dir, cwd, title, first_ts, last_ts FROM sessions"
                                  + (sessionId == nil ? "" : " WHERE session_id = ?"))).rows { r in
            meta[r.string(0) ?? ""] = (r.string(1), r.string(2), r.string(3), r.optDouble(4), r.optDouble(5))
        }
        var mainByModel: [String: [String: TokenUsage]] = [:]
        var subByModel: [String: [String: TokenUsage]] = [:]
        try bindFilter(db.prepare("""
            SELECT f.session_id, f.kind, r.model, \(Self.usageColumns)
            FROM replies r JOIN files f ON f.id = r.file_id
            WHERE r.owned = 1 AND r.family = 'claude'\(filter) GROUP BY f.session_id, f.kind, r.model
            """)).rows { r in
            let sid = r.string(0) ?? "", model = r.string(2) ?? ""
            if r.string(1) == "main" { mainByModel[sid, default: [:]][model] = usage(r, from: 3) }
            else { subByModel[sid, default: [:]][model] = usage(r, from: 3) }
        }
        var mainReq: [String: RequestCounts] = [:], subReq: [String: RequestCounts] = [:]
        try bindFilter(db.prepare("""
            SELECT f.session_id, f.kind, q.status, f.mtime, COUNT(*) FROM requests q JOIN files f ON f.id = q.file_id
            WHERE 1\(filter) GROUP BY f.id, q.status
            """)).rows { r in
            let sid = r.string(0) ?? ""
            let st = resolve(r.string(2) ?? "", session: sid, kind: r.string(1), fileMtime: r.optDouble(3))
            if r.string(1) == "main" { mainReq[sid, default: RequestCounts()].add(st, r.int(4)) }
            else { subReq[sid, default: RequestCounts()].add(st, r.int(4)) }
        }
        var counts: [String: [String: Int]] = [:]
        func count(_ key: String, _ sql: String) throws {
            try bindFilter(db.prepare(sql)).rows { r in counts[r.string(0) ?? "", default: [:]][key] = r.int(1) }
        }
        try count("withRequest", """
            SELECT f.session_id, COUNT(*) FROM replies r JOIN files f ON f.id = r.file_id
            WHERE r.owned = 1 AND r.family = 'claude' AND r.request_ref IS NOT NULL AND r.no_request = 0\(filter)
            GROUP BY f.session_id
            """)
        try count("noRequest", """
            SELECT f.session_id, COUNT(*) FROM replies r JOIN files f ON f.id = r.file_id
            WHERE r.owned = 1 AND r.family = 'claude' AND r.no_request = 1\(filter) GROUP BY f.session_id
            """)
        try count("claude", """
            SELECT f.session_id, COUNT(*) FROM replies r JOIN files f ON f.id = r.file_id
            WHERE r.owned = 1 AND r.family = 'claude'\(filter) GROUP BY f.session_id
            """)
        try count("other", """
            SELECT f.session_id, COUNT(*) FROM replies r JOIN files f ON f.id = r.file_id
            WHERE r.owned = 1 AND r.family = 'other'\(filter) GROUP BY f.session_id
            """)
        try count("copied", """
            SELECT f.session_id, COUNT(*) FROM replies r JOIN files f ON f.id = r.file_id
            WHERE r.owned = 0\(filter) GROUP BY f.session_id
            """)
        try count("subagents", "SELECT f.session_id, COUNT(*) FROM files f WHERE f.kind = 'subagent'\(filter) GROUP BY f.session_id")
        try count("subTools", """
            SELECT f.session_id, COUNT(*) FROM tool_calls t JOIN files f ON f.id = t.file_id
            WHERE f.kind = 'subagent' AND t.owned = 1\(filter) GROUP BY f.session_id
            """)
        try count("compacts", "SELECT f.session_id, COUNT(*) FROM compacts c JOIN files f ON f.id = c.file_id WHERE 1\(filter) GROUP BY f.session_id")
        try count("cmdOn", "SELECT f.session_id, COUNT(*) FROM commands c JOIN files f ON f.id = c.file_id WHERE c.triggered = 1\(filter) GROUP BY f.session_id")
        try count("cmdOff", "SELECT f.session_id, COUNT(*) FROM commands c JOIN files f ON f.id = c.file_id WHERE c.triggered = 0\(filter) GROUP BY f.session_id")
        try bindFilter(db.prepare("SELECT session_id, COUNT(*) FROM episodes"
                                  + (sessionId == nil ? "" : " WHERE session_id = ?") + " GROUP BY session_id")).rows { r in
            counts[r.string(0) ?? "", default: [:]]["episodes"] = r.int(1)
        }

        var out: [SessionSummary] = []
        let rollups = try rollupSummaries(only: sessionId)
        let ids = Set(meta.keys).union(mainByModel.keys).union(mainReq.keys).union(subReq.keys)
        for sid in ids {
            let m = meta[sid]
            if let cwd = m?.cwd, excludedCwdPrefixes.contains(where: { cwd.hasPrefix($0) }) { continue }
            // 明细已过保留期的会话：用存下的会话级汇总
            if var r = rollups[sid] {
                r.isLive = false
                out.append(r)
                continue
            }
            let c = counts[sid] ?? [:]
            var sub = SubagentTotals()
            sub.count = c["subagents"] ?? 0
            sub.usageByModel = subByModel[sid] ?? [:]
            sub.requests = subReq[sid] ?? RequestCounts()
            sub.toolCalls = c["subTools"] ?? 0
            let main = mainByModel[sid] ?? [:]
            var allReq = mainReq[sid] ?? RequestCounts()
            allReq.total += sub.requests.total
            allReq.answered += sub.requests.answered
            allReq.retry += sub.requests.retry
            allReq.apiError += sub.requests.apiError
            allReq.interrupted += sub.requests.interrupted
            allReq.inFlight += sub.requests.inFlight
            out.append(SessionSummary(
                sessionId: sid, projectDirectory: m?.dir ?? "", cwd: m?.cwd, title: m?.title,
                firstActivity: m?.first.map { Date(timeIntervalSince1970: $0) },
                lastActivity: m?.last.map { Date(timeIntervalSince1970: $0) },
                mainUsageByModel: main, subagents: sub,
                weighted: weights.weighted(main) + weights.weighted(sub.usageByModel),
                reconciliation: Reconciliation(claudeReplies: c["claude"] ?? 0, repliesWithRequest: c["withRequest"] ?? 0,
                                               requests: allReq, repliesWithoutRequest: c["noRequest"] ?? 0),
                episodes: c["episodes"] ?? 0, compacts: c["compacts"] ?? 0, slashCommandsTriggered: c["cmdOn"] ?? 0,
                slashCommandsExcluded: c["cmdOff"] ?? 0, nonClaudeReplies: c["other"] ?? 0, copiedReplies: c["copied"] ?? 0,
                isLive: live[sid] != nil))
        }
        return out.sorted { ($0.lastActivity ?? .distantPast) > ($1.lastActivity ?? .distantPast) }
    }

    // MARK: episode

    func episodes(sessionId: String) throws -> [EpisodeMetrics] {
        if let a = try rollupAnalysis(sessionId) { return a.episodes.map(\.metrics) }
        var list: [EpisodeMetrics] = []
        try db.prepare("""
            SELECT idx, kind, command, prompt_id, start_ts, end_ts, prompt_chars, system_turns, interjections
            FROM episodes WHERE session_id = ? ORDER BY idx
            """).bind(sessionId).rows { r in
            list.append(EpisodeMetrics(
                sessionId: sessionId, index: r.int(0), start: EpisodeStart(rawValue: r.string(1) ?? "") ?? .typed,
                commandName: r.string(2), promptId: r.string(3), startTime: r.optDouble(4).map { Date(timeIntervalSince1970: $0) },
                endTime: r.optDouble(5).map { Date(timeIntervalSince1970: $0) }, promptCharacters: r.int(6),
                usageByModel: [:], subagents: SubagentTotals(), weighted: 0, requests: RequestCounts(), toolCalls: 0,
                toolErrors: 0, permissionDenials: 0, systemTriggeredTurns: r.int(7), interjections: r.int(8)))
        }
        var pos: [Int: Int] = [:]
        for (i, e) in list.enumerated() { pos[e.index] = i }
        // 主线程
        try db.prepare("""
            SELECT r.episode, r.model, \(Self.usageColumns) FROM replies r JOIN files f ON f.id = r.file_id
            WHERE f.session_id = ? AND f.kind = 'main' AND r.owned = 1 AND r.family = 'claude' AND r.episode IS NOT NULL
            GROUP BY r.episode, r.model
            """).bind(sessionId).rows { r in
            if let i = pos[r.int(0)] { list[i].usageByModel[r.string(1) ?? ""] = usage(r, from: 2) }
        }
        try db.prepare("""
            SELECT q.episode, q.status, f.mtime, COUNT(*) FROM requests q JOIN files f ON f.id = q.file_id
            WHERE f.session_id = ? AND f.kind = 'main' AND q.episode IS NOT NULL GROUP BY q.episode, q.status
            """).bind(sessionId).rows { r in
            if let i = pos[r.int(0)] {
                list[i].requests.add(resolve(r.string(1) ?? "", session: sessionId, kind: "main", fileMtime: r.optDouble(2)), r.int(3))
            }
        }
        try db.prepare("""
            SELECT t.episode, COUNT(*), SUM(t.is_error = 1 AND t.denial IS NULL), SUM(t.denial IS NOT NULL)
            FROM tool_calls t JOIN files f ON f.id = t.file_id
            WHERE f.session_id = ? AND f.kind = 'main' AND t.owned = 1 AND t.episode IS NOT NULL GROUP BY t.episode
            """).bind(sessionId).rows { r in
            if let i = pos[r.int(0)] {
                list[i].toolCalls = r.int(1)
                list[i].toolErrors = r.int(2)
                list[i].permissionDenials = r.int(3)
            }
        }
        var fileEpisode: [Int: Int] = [:]
        for (fid, e) in try subagentEpisodes(sessionId: sessionId) {
            if let i = pos[e] {
                fileEpisode[fid] = i
                list[i].subagents.count += 1
            }
        }
        try db.prepare("""
            SELECT r.file_id, r.model, \(Self.usageColumns) FROM replies r JOIN files f ON f.id = r.file_id
            WHERE f.session_id = ? AND f.kind = 'subagent' AND r.owned = 1 AND r.family = 'claude' GROUP BY r.file_id, r.model
            """).bind(sessionId).rows { r in
            if let i = fileEpisode[r.int(0)] { list[i].subagents.usageByModel[r.string(1) ?? "", default: .zero] += usage(r, from: 2) }
        }
        try db.prepare("""
            SELECT q.file_id, q.status, f.mtime, COUNT(*) FROM requests q JOIN files f ON f.id = q.file_id
            WHERE f.session_id = ? AND f.kind = 'subagent' GROUP BY q.file_id, q.status
            """).bind(sessionId).rows { r in
            if let i = fileEpisode[r.int(0)] {
                list[i].subagents.requests.add(resolve(r.string(1) ?? "", session: sessionId, kind: "subagent",
                                                       fileMtime: r.optDouble(2)), r.int(3))
            }
        }
        try db.prepare("""
            SELECT t.file_id, COUNT(*) FROM tool_calls t JOIN files f ON f.id = t.file_id
            WHERE f.session_id = ? AND f.kind = 'subagent' AND t.owned = 1 GROUP BY t.file_id
            """).bind(sessionId).rows { r in if let i = fileEpisode[r.int(0)] { list[i].subagents.toolCalls += r.int(1) } }
        for i in list.indices {
            list[i].weighted = weights.weighted(list[i].usageByModel) + weights.weighted(list[i].subagents.usageByModel)
        }
        return list
    }

    /// 子 agent 文件 → 所属 episode：沿 meta.json 的 toolUseId 找到发起它的 Agent 调用；那次调用在另一个子 agent 里时，继续往上找。
    func subagentEpisodes(sessionId: String) throws -> [Int: Int] {
        var mainTool: [Int64: Int] = [:]               // 主会话的 tool_use.id → episode
        try db.prepare("""
            SELECT t.tool_use_id, t.episode FROM tool_calls t JOIN files f ON f.id = t.file_id
            WHERE f.session_id = ? AND f.kind = 'main' AND t.owned = 1 AND t.episode IS NOT NULL
            """).bind(sessionId).rows { r in mainTool[r.int64(0)] = r.int(1) }
        var subFiles: [Int: (agent: String?, parentTool: Int64?, parentAgent: String?)] = [:]
        try db.prepare("""
            SELECT id, agent_id, parent_tool_use_id, parent_agent_id FROM files WHERE session_id = ? AND kind = 'subagent'
            """).bind(sessionId).rows { r in subFiles[r.int(0)] = (r.string(1), Key.optID(r.string(2)), r.string(3)) }
        var subTool: [Int64: Int] = [:]                // 子 agent 文件里的 tool_use.id → 文件
        try db.prepare("""
            SELECT t.tool_use_id, t.file_id FROM tool_calls t JOIN files f ON f.id = t.file_id
            WHERE f.session_id = ? AND f.kind = 'subagent' AND t.owned = 1
            """).bind(sessionId).rows { r in subTool[r.int64(0)] = r.int(1) }
        let fileOfAgent = Dictionary(subFiles.compactMap { k, v in v.agent.map { ($0, k) } }, uniquingKeysWith: { a, _ in a })
        func episodeOf(_ fid: Int, depth: Int = 0) -> Int? {
            guard depth < 8, let f = subFiles[fid] else { return nil }
            if let t = f.parentTool, let e = mainTool[t] { return e }
            if let t = f.parentTool, let parent = subTool[t], parent != fid { return episodeOf(parent, depth: depth + 1) }
            if let a = f.parentAgent, let parent = fileOfAgent[a], parent != fid { return episodeOf(parent, depth: depth + 1) }
            return nil
        }
        var out: [Int: Int] = [:]
        for fid in subFiles.keys { if let e = episodeOf(fid) { out[fid] = e } }
        return out
    }

    // MARK: 请求和回复

    func requests(sessionId: String) throws -> [RequestRecord] {
        var out: [RequestRecord] = []
        try db.prepare("""
            SELECT q.id, f.agent_id, q.seq, q.ts, q.query_source, q.model, q.status, q.episode, q.messages, q.dropped,
              q.chars + q.shape_chars, q.images, q.image_tokens, q.unresolved, q.cc_valid, q.ttl, f.ratio, f.mtime,
              r.input, r.cache_5m, r.cache_1h, r.cache_read, r.output, r.thinking, r.cache_miss, r.mid, f.kind
            FROM requests q JOIN files f ON f.id = q.file_id
            LEFT JOIN replies r ON r.file_id = q.file_id AND r.mid = q.reply_mid
            WHERE f.session_id = ? ORDER BY f.kind, f.id, q.seq
            """).bind(sessionId).rows { r in
            let chars = r.int(10)
            let ratio = r.optDouble(16) ?? Self.defaultRatio
            out.append(RequestRecord(
                id: Key.string(r.int64(0)), sessionId: sessionId, agentId: r.string(1), sequence: r.int(2),
                timestamp: r.optDouble(3).map { Date(timeIntervalSince1970: $0) }, querySource: r.string(4),
                model: r.string(5), status: resolve(r.string(6) ?? "", session: sessionId, kind: r.string(26),
                                                    fileMtime: r.optDouble(17)),
                episodeIndex: r.optInt(7), messageCount: r.int(8), droppedFromBase: r.int(9), contextCharacters: chars,
                imageCount: r.int(11), estimatedContextTokens: Int(Double(chars) / ratio) + r.int(12),
                unresolvedMessages: r.int(13), cacheBreakpointsValid: r.int(14) == 1, cacheTTLSeconds: r.int(15),
                usage: r.isNull(25) ? nil : usage(r, from: 18), cacheMissReason: r.string(24)))
        }
        return out
    }

    func replies(from: Date, to: Date) throws -> [ReplyUsage] {
        var out: [ReplyUsage] = []
        try db.prepare("""
            SELECT COALESCE(r.message_id, r.request_id, ''), r.request_id, f.session_id, f.agent_id, r.sidechain, r.model, r.ts,
              r.input, r.cache_5m, r.cache_1h, r.cache_read, r.output, r.thinking, r.web_search, r.web_fetch, r.speed, r.geo
            FROM replies r JOIN files f ON f.id = r.file_id
            WHERE r.owned = 1 AND r.family <> 'synthetic' AND r.ts >= ? AND r.ts < ? ORDER BY r.ts
            """).bind(from.timeIntervalSince1970, to.timeIntervalSince1970).rows { r in
            out.append(ReplyUsage(
                messageId: r.string(0) ?? "", requestId: r.string(1), sessionId: r.string(2) ?? "", agentId: r.string(3),
                isSidechain: r.int(4) == 1, model: r.string(5) ?? "", timestamp: r.optDouble(6).map { Date(timeIntervalSince1970: $0) },
                usage: usage(r, from: 7), webSearchRequests: r.int(13), webFetchRequests: r.int(14), speed: r.string(15),
                inferenceGeo: r.string(16)))
        }
        return out
    }

    // MARK: 计费用的原始数据（给 ClaudeUsageBar 按它自己的规则合并、计价）

    /// fileSessions：只要这几个会话的文件里的行（nil = 全部）。按（时间、文件、文件里第几条）排：同一时刻的几行先后也是确定的，
    /// 宿主整个重取和只重取几个会话时按同一个顺序合并（2026-11-08；原来只按时间排，同一时刻的先后由 SQLite 定）
    func billingReplies(from: Date, to: Date, fileSessions: Set<String>? = nil) throws -> [BillingReply] {
        var out: [BillingReply] = []
        let only = fileSessions.map { $0.sorted() }
        if let only, only.isEmpty { return [] }
        let filter = only.map { " AND f.session_id IN (" + Array(repeating: "?", count: $0.count).joined(separator: ", ") + ")" } ?? ""
        try db.prepare("""
            SELECT r.message_id, r.request_id, COALESCE(r.line_session, f.session_id), COALESCE(r.line_agent, f.agent_id),
              r.sidechain, r.model, r.ts, r.input, r.output, r.cache_read, r.cc_total, r.cache_1h, r.web_search, r.speed,
              r.geo, r.has_usage, r.family, r.owned, f.kind, f.path, f.session_id, r.file_id, r.mid
            FROM replies r JOIN files f ON f.id = r.file_id
            WHERE r.ts >= ? AND r.ts < ?\(filter) ORDER BY r.ts, r.file_id, r.mid
            """).bind(array: [from.timeIntervalSince1970, to.timeIntervalSince1970] + (only ?? []).map { $0 as Any? }).rows { r in
            out.append(BillingReply(
                messageId: r.string(0), requestId: r.string(1), sessionId: r.string(2) ?? "", agentId: r.string(3),
                isSidechain: r.int(4) == 1, model: r.string(5) ?? "", timestamp: Date(timeIntervalSince1970: r.double(6)),
                input: r.int(7), output: r.int(8), cacheRead: r.int(9), cacheWrite: r.int(10), cacheWrite1h: r.int(11),
                webSearches: r.int(12), speed: r.string(13), inferenceGeo: r.string(14), hasUsage: r.int(15) == 1,
                family: r.string(16) ?? "", isOwned: r.int(17) == 1, isSubagentFile: r.string(18) == "subagent",
                filePath: r.string(19) ?? "", fileSessionId: r.string(20) ?? "", fileId: Int64(r.int(21)), mid: Int64(r.int(22))))
        }
        return out
    }

    /// fileSessions：只要这几个会话的文件里的账本行（nil = 全部，2026-11-08）
    func ledgers(writtenSince: Date, fileSessions: Set<String>? = nil) throws -> [LedgerRecord] {
        var out: [LedgerRecord] = []
        let only = fileSessions.map { $0.sorted() }
        if let only, only.isEmpty { return [] }
        let filter = only.map { " AND f.session_id IN (" + Array(repeating: "?", count: $0.count).joined(separator: ", ") + ")" } ?? ""
        try db.prepare("""
            SELECT f.path, l.offset, l.session_id, l.start_time, l.total_cost, l.models, COALESCE(l.written_before, f.mtime), f.session_id
            FROM ledgers l JOIN files f ON f.id = l.file_id
            WHERE COALESCE(l.written_before, f.mtime) >= ?\(filter) ORDER BY l.file_id, l.offset
            """).bind(array: [writtenSince.timeIntervalSince1970] + (only ?? []).map { $0 as Any? }).rows { r in
            let models = (try? JSONDecoder().decode([LedgerModelEntry].self, from: r.data(5) ?? Data())) ?? []
            out.append(LedgerRecord(key: "\(r.string(0) ?? "")#\(r.int(1))", sessionId: r.string(2) ?? "", startTime: r.double(3),
                                    totalCost: r.double(4), models: models,
                                    writtenBefore: r.optDouble(6).map { Date(timeIntervalSince1970: $0) },
                                    fileSessionId: r.string(7) ?? ""))
        }
        return out
    }

    /// 每个会话 Claude Code 起的标题（`ai-title`，最新的一条）。
    func sessionTitles() throws -> [String: String] {
        var out: [String: String] = [:]
        try db.prepare("SELECT session_id, title FROM sessions WHERE title IS NOT NULL").rows { r in
            if let s = r.string(0), let t = r.string(1) { out[s] = t }
        }
        return out
    }

    // MARK: 诊断

    func diagnostics() throws -> Diagnostics {
        var d = Diagnostics()
        try db.prepare("SELECT COUNT(*), SUM(lines), SUM(bad_lines), SUM(long_lines), SUM(unknown_types) FROM files").rows { r in
            d.files = r.int(0)
            d.lines = r.int(1)
            d.badLines = r.int(2)
            d.longLinesSkipped = r.int(3)
            d.unknownRecordTypes = r.int(4)
        }
        try db.prepare("""
            SELECT COUNT(*), SUM(unresolved > 0), SUM(unresolved), SUM(cc_valid = 0), SUM(documents > 0), SUM(documents IS NULL)
            FROM requests
            """).rows { r in
            d.requests = r.int(0)
            d.requestsWithUnresolvedMessages = r.int(1)
            d.unresolvedMessages = r.int(2)
            d.requestsWithInvalidCacheBreakpoints = r.int(3)
            d.requestsWithDocuments = r.int(4)
            d.requestsWithUnknownDocuments = r.int(5)
        }
        // 文件还在、PDF 块数却是未知的行
        var unknownRows: [Int: Int] = [:]
        for sql in ["SELECT file_id, COUNT(*) FROM messages WHERE documents IS NULL GROUP BY file_id",
                    "SELECT file_id, COUNT(*) FROM requests WHERE documents IS NULL GROUP BY file_id",
                    "SELECT file_id, COUNT(*) FROM tool_calls WHERE result_documents IS NULL AND result_chars IS NOT NULL GROUP BY file_id"] {
            try db.prepare(sql).rows { r in unknownRows[r.int(0), default: 0] += r.int(1) }
        }
        if !unknownRows.isEmpty {
            try db.prepare("SELECT id, path, pdf_scan IS NULL FROM files").rows { r in
                guard let n = unknownRows[r.int(0)], let path = r.string(1), FileManager.default.fileExists(atPath: path) else { return }
                d.unknownDocumentRowsInExistingFiles += n
                if r.int(2) == 1 { d.unknownDocumentRowsPendingScan += n }
            }
        }
        // 会话历史（结构版本 8）：文件还在、却没补上的文件名和第一条 prompt
        var unnamed: [String: Int] = [:]
        try db.prepare("""
            SELECT f.path, COUNT(*) FROM edits e JOIN files f ON f.id = e.file_id WHERE e.file_name IS NULL GROUP BY f.path
            """).rows { r in unnamed[r.string(0) ?? ""] = r.int(1) }
        for (path, n) in unnamed where FileManager.default.fileExists(atPath: path) { d.editsWithoutFileNameInExistingFiles += n }
        try db.prepare("""
            SELECT f.path FROM sessions s JOIN files f ON f.session_id = s.session_id AND f.kind = 'main'
            WHERE s.first_prompt IS NULL AND COALESCE(s.pruned, 0) = 0
              AND EXISTS (SELECT 1 FROM episodes e WHERE e.session_id = s.session_id AND e.kind IN ('typed', 'queued'))
            """).rows { r in
            if let path = r.string(0), FileManager.default.fileExists(atPath: path) { d.sessionsWithoutFirstPromptInExistingFiles += 1 }
        }
        try db.prepare("SELECT 1 FROM meta WHERE key = 'history_backfill_pending'").rows { _ in d.historyBackfillPending = true }
        var xs: [Double] = [], ys: [Double] = []
        var byFile: [Int: (x: [Double], y: [Double])] = [:]
        try db.prepare("""
            SELECT q.chars + q.shape_chars, r.input + r.cache_read + r.cache_5m + r.cache_1h, q.file_id, q.documents
            FROM requests q JOIN replies r ON r.file_id = q.file_id AND r.mid = q.reply_mid
            WHERE q.status = 'answered' AND q.images = 0 AND (q.documents IS NULL OR q.documents = 0) AND q.unresolved = 0
              AND r.family = 'claude'
            """).rows { r in
            let t = Double(r.int(1))
            guard t > 0 else { return }
            if r.isNull(3) { d.sizeTokenUnknownDocuments += 1; return }
            xs.append(Double(r.int(0)))
            ys.append(t)
            byFile[r.int(2), default: ([], [])].x.append(Double(r.int(0)))
            byFile[r.int(2), default: ([], [])].y.append(t)
        }
        var fileRs: [(n: Int, r: Double)] = []
        for (_, v) in byFile.sorted(by: { $0.key < $1.key }) where v.x.count >= d.perFileMinimumSamples {   // 固定顺序，平均值每次都一样
            let r = Self.pearson(v.x, v.y)
            if r.isFinite && r != 0 { fileRs.append((v.x.count, r)) }
        }
        d.perFileCorrelationFiles = fileRs.count
        if !fileRs.isEmpty {
            d.perFileCorrelationMinimum = fileRs.map(\.r).min()
            d.perFileCorrelationMean = fileRs.reduce(0) { $0 + Double($1.n) * $1.r } / Double(fileRs.reduce(0) { $0 + $1.n })
        }
        d.sizeTokenSamples = xs.count
        if xs.count >= 3 {
            d.sizeTokenCorrelation = Self.pearson(xs, ys)
            let ratios = zip(xs, ys).map { $0 / $1 }.sorted()
            d.charactersPerToken = ratios[ratios.count / 2]
        }
        d.sessionsWithBrokenReconciliation = try sessions().filter { !$0.reconciliation.holds }.map(\.sessionId)
        return d
    }

    static func pearson(_ x: [Double], _ y: [Double]) -> Double {
        let n = Double(x.count)
        let mx = x.reduce(0, +) / n, my = y.reduce(0, +) / n
        var sxy = 0.0, sxx = 0.0, syy = 0.0
        for i in x.indices {
            let dx = x[i] - mx, dy = y[i] - my
            sxy += dx * dy
            sxx += dx * dx
            syy += dy * dy
        }
        return sxx > 0 && syy > 0 ? sxy / (sxx * syy).squareRoot() : 0
    }
}

// MARK: - 对外的查询接口

extension TokenEfficiencyEngine {
    /// 全部会话的汇总（按最后活动时间从新到旧）。`activeSince` 不为 nil 时只要这之后有活动的会话。
    public func sessions(activeSince: Date? = nil) -> [SessionSummary] {
        let all = (try? withReader { try $0.sessions() }) ?? []
        guard let activeSince else { return all }
        return all.filter { ($0.lastActivity ?? .distantPast) >= activeSince }
    }

    public func session(id: String) -> SessionSummary? {
        (try? withReader { try $0.sessions(only: id) })?.first
    }

    /// 一个会话的全部 episode 指标。
    public func episodes(sessionId: String) -> [EpisodeMetrics] {
        (try? withReader { try $0.episodes(sessionId: sessionId) }) ?? []
    }

    public func episode(sessionId: String, index: Int) -> EpisodeMetrics? {
        episodes(sessionId: sessionId).first { $0.index == index }
    }

    /// 一个会话（含子 agent）的全部请求，带还原出的上下文大小。
    public func requests(sessionId: String) -> [RequestRecord] {
        (try? withReader { try $0.requests(sessionId: sessionId) }) ?? []
    }

    /// 时间范围内去重后的回复用量（不含 API 报错的占位回复和 fork 副本）。给计费等宿主模块用。
    public func replies(from: Date, to: Date) -> [ReplyUsage] {
        (try? withReader { try $0.replies(from: from, to: to) }) ?? []
    }

    /// 计费用的原始回复记录：每个文件里每条回复一行，**不去重**，含 fork 副本和 API 报错的占位回复（标明 owned、family），
    /// 给 ClaudeUsageBar 按它自己的规则（`message.id|requestId`）合并、计价。只有 `messageId`、`hasUsage`、`timestamp`
    /// 都有的记录，ClaudeUsageBar 才会计入。
    public func billingReplies(from: Date, to: Date) -> [BillingReply] {
        (try? withReader { try $0.billingReplies(from: from, to: to) }) ?? []
    }

    /// 同上，只要这几个会话的文件里的行（宿主只重取有变化的会话，2026-11-08）。读不出来时是 nil（宿主改成整个重取）
    public func billingReplies(fileSessions: Set<String>, from: Date, to: Date) -> [BillingReply]? {
        try? withReader { try $0.billingReplies(from: from, to: to, fileSessions: fileSessions) }
    }

    /// Claude Code 的 `cost-state` 账本行（每行一条，不合并），只要写入时间上界在 `writtenSince` 之后的。
    public func ledgers(writtenSince: Date) -> [LedgerRecord] {
        (try? withReader { try $0.ledgers(writtenSince: writtenSince) }) ?? []
    }

    /// 同上，只要这几个会话的文件里的账本行（2026-11-08）。读不出来时是 nil
    public func ledgers(fileSessions: Set<String>, writtenSince: Date) -> [LedgerRecord]? {
        try? withReader { try $0.ledgers(writtenSince: writtenSince, fileSessions: fileSessions) }
    }

    /// 每个会话的标题（Claude Code 的 `ai-title`）。
    public func sessionTitles() -> [String: String] {
        (try? withReader { try $0.sessionTitles() }) ?? [:]
    }

    // 宿主整个重取用的三个（2026-11-10 验收 中-1）：和上面的 billingReplies(from:to:)、ledgers(writtenSince:)、sessionTitles() 读的一样，
    // 只是读不出来时抛错，不当成“没有数据”（原来读库出错时宿主拿到空数组，金额悄悄变成 0）。上面那三个照旧给 tecli 和测试用

    /// 同 `billingReplies(from:to:)`，读不出来时抛错
    public func readBillingReplies(from: Date, to: Date) throws -> [BillingReply] {
        try withReader { try $0.billingReplies(from: from, to: to) }
    }

    /// 同 `ledgers(writtenSince:)`，读不出来时抛错
    public func readLedgers(writtenSince: Date) throws -> [LedgerRecord] {
        try withReader { try $0.ledgers(writtenSince: writtenSince) }
    }

    /// 同 `sessionTitles()`，读不出来时抛错
    public func readSessionTitles() throws -> [String: String] {
        try withReader { try $0.sessionTitles() }
    }

    /// 按本地日期汇总的 Claude 回复用量（按模型）。
    public func dailyUsage(days: Int, calendar: Calendar = .current, now: Date = Date()) -> [(day: Date, usageByModel: [String: TokenUsage])] {
        let start = calendar.date(byAdding: .day, value: -(days - 1), to: calendar.startOfDay(for: now)) ?? now
        var byDay: [Date: [String: TokenUsage]] = [:]
        for r in replies(from: start, to: now.addingTimeInterval(1)) where r.model.hasPrefix("claude") {
            guard let t = r.timestamp else { continue }
            byDay[calendar.startOfDay(for: t), default: [:]][r.model, default: .zero] += r.usage
        }
        // 明细已过保留期的会话：按小时存的用量
        try? withReader { reader in
            try reader.db.prepare("""
                SELECT hour, model, input, cache_5m, cache_1h, cache_read, output, thinking FROM usage_rollups
                WHERE hour >= ? AND hour <= ?
                """).bind(Int(start.timeIntervalSince1970 / 3600), Int(now.timeIntervalSince1970 / 3600)).rows { r in
                let model = r.string(1) ?? ""
                guard model.hasPrefix("claude") else { return }
                let t = Date(timeIntervalSince1970: Double(r.int(0)) * 3600)
                byDay[calendar.startOfDay(for: t), default: [:]][model, default: .zero] += TokenUsage(
                    input: r.int(2), cacheWrite5m: r.int(3), cacheWrite1h: r.int(4), cacheRead: r.int(5), output: r.int(6),
                    thinking: r.int(7))
            }
        }
        return byDay.keys.sorted().map { ($0, byDay[$0]!) }
    }

    public func diagnostics() -> Diagnostics {
        (try? withReader { try $0.diagnostics() }) ?? Diagnostics()
    }
}
