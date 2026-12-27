import Foundation

// MARK: - 手动评审的结果、没成功的 claude 调用（2026-11-08，开发说明“手动触发 LLM 评审”，第 4 阶段）
//
// 三张表（prompt_reviews、llm_call_failures、llm_cost_archive）的定义和“不升结构版本”的理由见 Store.swift 的 `Schema.reviewSQL`。
// 库里多存的文字：评审的结论、问题和依据、模型自己的失误、改写、CLAUDE.md 建议（模型写的，常引用 prompt 的原文）。
// 和摘要一样永久保留（不在 Schema.detailTables 里，过了保留期也不删）。

/// 一次评审（一轮，或整个会话）
public struct PromptReview: Sendable, Equatable {
    public struct Issue: Sendable, Equatable, Codable {
        public var type: String
        public var evidence: String

        public init(type: String, evidence: String) {
            self.type = type
            self.evidence = evidence
        }
    }

    public var sessionId: String
    /// 第几轮；-1 = 整个会话
    public var episode: Int
    public var createdAt: Date
    /// 评审时这一轮的 promptId：显示时和这一轮现在的对不上就不显示（会话重新解析后编号可能变）。整个会话是 nil
    public var promptId: String?
    /// 输入包的版本（截断规则、内容改了就加 1）
    public var inputVersion: Int
    public var model: String?
    /// helpful / neutral / misleading
    public var verdict: String
    public var issues: [Issue]
    public var modelSideError: String
    public var rewrite: String
    public var claudeMdSuggestion: String
    /// low / medium / high
    public var confidence: String
    public var usageByModel: [String: TokenUsage]
    public var weighted: Double
    /// 按 App 的价格表算的金额（和其他金额同一条规则）
    public var cost: Double?
    /// 调用输出里的 `total_cost_usd`，只作对照
    public var reportedCost: Double?

    public init(sessionId: String, episode: Int, createdAt: Date, promptId: String?, inputVersion: Int, model: String?,
                verdict: String, issues: [Issue], modelSideError: String, rewrite: String, claudeMdSuggestion: String,
                confidence: String, usageByModel: [String: TokenUsage], weighted: Double, cost: Double?, reportedCost: Double?) {
        self.sessionId = sessionId
        self.episode = episode
        self.createdAt = createdAt
        self.promptId = promptId
        self.inputVersion = inputVersion
        self.model = model
        self.verdict = verdict
        self.issues = issues
        self.modelSideError = modelSideError
        self.rewrite = rewrite
        self.claudeMdSuggestion = claudeMdSuggestion
        self.confidence = confidence
        self.usageByModel = usageByModel
        self.weighted = weighted
        self.cost = cost
        self.reportedCost = reportedCost
    }
}

/// 没成功的一次 claude 调用（摘要或评审）：回答不能用、出错退出、超时、取消。有用量时记金额，没有时金额是空的（不知道花了多少）
public struct FailedLLMCall: Sendable, Equatable {
    public var createdAt: Date
    /// summary / review / review-session
    public var kind: String
    public var sessionId: String?
    public var episode: Int?
    /// bad_output（回答不能用）/ claude_error（claude 报错：结果里 is_error，或者出错退出但给了结果）/ exited（出错退出、没给结果）/
    /// timed_out / cancelled / save_failed（做完了但存不进库）
    public var outcome: String
    public var message: String
    public var usageByModel: [String: TokenUsage]
    public var cost: Double?
    public var reportedCost: Double?

    public init(createdAt: Date, kind: String, sessionId: String?, episode: Int?, outcome: String, message: String,
                usageByModel: [String: TokenUsage], cost: Double?, reportedCost: Double?) {
        self.createdAt = createdAt
        self.kind = kind
        self.sessionId = sessionId
        self.episode = episode
        self.outcome = outcome
        self.message = message
        self.usageByModel = usageByModel
        self.cost = cost
        self.reportedCost = reportedCost
    }
}

/// 一段时间里调用 claude 的次数和花费（会话历史窗口底部）
public struct LLMCallTotals: Sendable, Equatable {
    public var summaries = 0
    public var summaryCost = 0.0
    public var reviews = 0
    public var reviewCost = 0.0
    public var failed = 0
    public var failedCost = 0.0
    /// 没成功、也不知道花了多少的（取消、超时、启动后出错又没有用量的）
    public var failedUnknown = 0

    public init() {}

    public var count: Int { summaries + reviews + failed }
    public var cost: Double { summaryCost + reviewCost + failedCost }
}

extension StoreReader {
    func reviews(_ sid: String) throws -> [PromptReview] {
        var out: [PromptReview] = []
        try db.prepare("""
            SELECT episode, created_at, prompt_id, input_version, model, verdict, issues, model_side_error, rewrite,
              claude_md_suggestion, confidence, usage_by_model, weighted, cost, reported_cost
            FROM prompt_reviews WHERE session_id = ? ORDER BY episode, created_at
            """).bind(sid).rows { r in out.append(Self.review(sid, r, offset: 0)) }
        return out
    }

    /// 从 since 起评审的、每个（会话、第几轮）最新的一条（跨会话模式 ④ 用）
    func latestReviews(since: Date) throws -> [PromptReview] {
        var out: [PromptReview] = []
        try db.prepare("""
            SELECT p.session_id, p.episode, p.created_at, p.prompt_id, p.input_version, p.model, p.verdict, p.issues,
              p.model_side_error, p.rewrite, p.claude_md_suggestion, p.confidence, p.usage_by_model, p.weighted, p.cost, p.reported_cost
            FROM prompt_reviews p
            WHERE p.created_at >= ? AND p.created_at = (SELECT MAX(q.created_at) FROM prompt_reviews q
                                                       WHERE q.session_id = p.session_id AND q.episode = p.episode)
            ORDER BY p.created_at
            """).bind(since.timeIntervalSince1970).rows { r in
            out.append(Self.review(r.string(0) ?? "", r, offset: 1))
        }
        return out
    }

    private static func review(_ sid: String, _ r: Statement.Row, offset o: Int32) -> PromptReview {
        let issues = (r.string(6 + o)?.data(using: .utf8)).flatMap { try? JSONDecoder().decode([PromptReview.Issue].self, from: $0) } ?? []
        return PromptReview(
            sessionId: sid, episode: r.int(0 + o), createdAt: Date(timeIntervalSince1970: r.double(1 + o)), promptId: r.string(2 + o),
            inputVersion: r.int(3 + o), model: r.string(4 + o), verdict: r.string(5 + o) ?? "", issues: issues,
            modelSideError: r.string(7 + o) ?? "", rewrite: r.string(8 + o) ?? "", claudeMdSuggestion: r.string(9 + o) ?? "",
            confidence: r.string(10 + o) ?? "",
            usageByModel: PackedJSON.decode([String: TokenUsage].self, from: r.data(11 + o)) ?? [:],
            weighted: r.double(12 + o), cost: r.optDouble(13 + o), reportedCost: r.optDouble(14 + o))
    }
}

extension TokenEfficiencyEngine {
    // MARK: 评审

    public func reviews(sessionId: String) -> [PromptReview] {
        (try? withReader { try $0.reviews(sessionId) }) ?? []
    }

    public func latestReviews(since: Date) -> [PromptReview] {
        (try? withReader { try $0.latestReviews(since: since) }) ?? []
    }

    public func saveReview(_ r: PromptReview) throws {
        let issues = String(decoding: try JSONEncoder().encode(r.issues), as: UTF8.self)
        let usage = try PackedJSON.encode(r.usageByModel)
        try ingestQueue.sync {
            try writeDB.prepare("""
                INSERT OR REPLACE INTO prompt_reviews(session_id, episode, created_at, prompt_id, input_version, model, verdict,
                  issues, model_side_error, rewrite, claude_md_suggestion, confidence, usage_by_model, weighted, cost, reported_cost)
                VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """).bind(r.sessionId, r.episode, r.createdAt.timeIntervalSince1970, r.promptId, r.inputVersion, r.model,
                          r.verdict, issues, r.modelSideError, r.rewrite, r.claudeMdSuggestion, r.confidence, usage, r.weighted,
                          r.cost, r.reportedCost).run()
        }
    }

    /// 删掉这一轮（或整个会话，episode = -1）的全部评审
    public func deleteReviews(sessionId: String, episode: Int, now: Date = Date()) throws {
        // 花费挪进 llm_cost_archive（同一个事务）：结果删了，钱照样花了，累计照算（2026-11-08 合并前的评审指出）
        try ingestQueue.sync {
            try writeDB.transaction {
                try writeDB.prepare("""
                    INSERT INTO llm_cost_archive(kind, session_id, episode, created_at, deleted_at, usage_by_model, cost, reported_cost)
                    SELECT CASE WHEN episode < 0 THEN 'review-session' ELSE 'review' END, session_id, episode, created_at, ?,
                      usage_by_model, cost, reported_cost
                    FROM prompt_reviews WHERE session_id = ? AND episode = ?
                    """).bind(now.timeIntervalSince1970, sessionId, episode).run()
                try writeDB.prepare("DELETE FROM prompt_reviews WHERE session_id = ? AND episode = ?").bind(sessionId, episode).run()
            }
        }
    }

    // MARK: 没成功的调用

    public func recordFailedCall(_ c: FailedLLMCall) throws {
        let usage = try PackedJSON.encode(c.usageByModel)
        try ingestQueue.sync {
            try writeDB.prepare("""
                INSERT INTO llm_call_failures(created_at, kind, session_id, episode, outcome, message, usage_by_model, cost, reported_cost)
                VALUES (?,?,?,?,?,?,?,?,?)
                """).bind(c.createdAt.timeIntervalSince1970, c.kind, c.sessionId, c.episode, c.outcome, c.message, usage,
                          c.cost, c.reportedCost).run()
        }
    }

    /// [from, to) 里调用 claude 的次数和花费：成功的摘要、成功的评审、没成功的（有金额的加进去，没有的另外数）
    public func llmCallTotals(from: Date, to: Date = Date()) -> LLMCallTotals {
        (try? withReader { reader -> LLMCallTotals in
            var t = LLMCallTotals()
            let a = from.timeIntervalSince1970, b = to.timeIntervalSince1970
            try reader.db.prepare("SELECT COUNT(*), COALESCE(SUM(cost), 0) FROM session_summaries WHERE created_at >= ? AND created_at < ?")
                .bind(a, b).rows { r in t.summaries = r.int(0); t.summaryCost = r.double(1) }
            try reader.db.prepare("SELECT COUNT(*), COALESCE(SUM(cost), 0) FROM prompt_reviews WHERE created_at >= ? AND created_at < ?")
                .bind(a, b).rows { r in t.reviews = r.int(0); t.reviewCost = r.double(1) }
            try reader.db.prepare("""
                SELECT COUNT(*), COALESCE(SUM(cost), 0), SUM(cost IS NULL) FROM llm_call_failures WHERE created_at >= ? AND created_at < ?
                """).bind(a, b).rows { r in t.failed = r.int(0); t.failedCost = r.double(1); t.failedUnknown = r.int(2) }
            // 删掉的摘要、评审：结果没了，花费照算（按生成的时间）
            try reader.db.prepare("""
                SELECT kind = 'summary', COUNT(*), COALESCE(SUM(cost), 0) FROM llm_cost_archive WHERE created_at >= ? AND created_at < ? GROUP BY 1
                """).bind(a, b).rows { r in
                if r.int(0) == 1 { t.summaries += r.int(1); t.summaryCost += r.double(2) } else { t.reviews += r.int(1); t.reviewCost += r.double(2) }
            }
            return t
        }) ?? LLMCallTotals()
    }

    /// [from, to) 里没成功的调用（按时间；自检和排查用）
    public func failedCalls(from: Date, to: Date = Date()) -> [FailedLLMCall] {
        var out: [FailedLLMCall] = []
        _ = try? withReader { reader in
            try reader.db.prepare("""
                SELECT created_at, kind, session_id, episode, outcome, message, usage_by_model, cost, reported_cost
                FROM llm_call_failures WHERE created_at >= ? AND created_at < ? ORDER BY created_at, id
                """).bind(from.timeIntervalSince1970, to.timeIntervalSince1970).rows { r in
                out.append(FailedLLMCall(createdAt: Date(timeIntervalSince1970: r.double(0)), kind: r.string(1) ?? "", sessionId: r.string(2),
                                         episode: r.optInt(3), outcome: r.string(4) ?? "", message: r.string(5) ?? "",
                                         usageByModel: PackedJSON.decode([String: TokenUsage].self, from: r.data(6)) ?? [:],
                                         cost: r.optDouble(7), reportedCost: r.optDouble(8)))
            }
        }
        return out
    }

    /// 这些会话的摘要、评审各几次、花了多少（含删掉的；会话历史每一行的「摘要 约 $X」「评审 约 $Y」）
    public func llmCostsBySession(sessionIds: [String]) -> [String: (summaries: Int, summaryCost: Double, reviews: Int, reviewCost: Double)] {
        var out: [String: (summaries: Int, summaryCost: Double, reviews: Int, reviewCost: Double)] = [:]
        // 一批最多 2,000 个会话：一条语句绑 3 × 会话数个参数，SQLite 默认最多 32,766 个（合并前复查的可选 D）
        let all = Array(Set(sessionIds)).sorted()
        for lower in stride(from: 0, to: all.count, by: 2_000) {
            let list = Array(all[lower..<min(lower + 2_000, all.count)])
            let marks = Array(repeating: "?", count: list.count).joined(separator: ", ")
            let args = list.map { $0 as Any? }
            _ = try? withReader { reader in
                try reader.db.prepare("""
                    SELECT session_id, 1, COUNT(*), COALESCE(SUM(cost), 0) FROM session_summaries WHERE session_id IN (\(marks)) GROUP BY session_id
                    UNION ALL
                    SELECT session_id, 0, COUNT(*), COALESCE(SUM(cost), 0) FROM prompt_reviews WHERE session_id IN (\(marks)) GROUP BY session_id
                    UNION ALL
                    SELECT session_id, kind = 'summary', COUNT(*), COALESCE(SUM(cost), 0) FROM llm_cost_archive WHERE session_id IN (\(marks))
                    GROUP BY session_id, kind = 'summary'
                    """).bind(array: args + args + args).rows { r in
                    guard let sid = r.string(0) else { return }
                    var v = out[sid] ?? (0, 0, 0, 0)
                    if r.int(1) == 1 { v.summaries += r.int(2); v.summaryCost += r.double(3) } else { v.reviews += r.int(2); v.reviewCost += r.double(3) }
                    out[sid] = v
                }
            }
        }
        return out
    }
}
