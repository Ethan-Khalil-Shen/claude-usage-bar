import Darwin
import Foundation

// MARK: - 会话历史（结构版本 8 起，2026-10-31）
//
// 窗口（一个 claude 进程）由宿主（ClaudeUsageBar 的 WindowStore）在有变化时交给引擎记下；引擎负责存，并按窗口、按会话汇总
// 用量、活跃时长和概要。

// MARK: 公开类型

/// 宿主交给引擎的一个窗口：有变化（新窗口、换会话、改名、关掉）时交一份完整的。
public struct WindowRecord: Sendable, Equatable {
    /// 进程号-登记时间（毫秒），和窗口用量面板一样。
    public var id: String
    public var pid: Int
    public var openedAt: Date
    /// 关掉的时间；还开着时为 nil。
    public var closedAt: Date?
    /// true：App 开着时看到它关掉的；false：App 没开着时关掉的，`closedAt` 是最后一次看到的时间。
    public var closeObserved: Bool
    public var lastSeenAt: Date?
    public var cwd: String?
    public var tty: String?
    public var name: String?
    public var nameSource: String?
    public var kind: String?
    public var entrypoint: String?
    /// 先后用过的会话，最后一个是当前的（`/resume` 回到之前的会话时挪到最后）。
    public var sessions: [String]

    public init(id: String, pid: Int, openedAt: Date, closedAt: Date? = nil, closeObserved: Bool = false,
                lastSeenAt: Date? = nil, cwd: String? = nil, tty: String? = nil, name: String? = nil,
                nameSource: String? = nil, kind: String? = nil, entrypoint: String? = nil, sessions: [String]) {
        self.id = id
        self.pid = pid
        self.openedAt = openedAt
        self.closedAt = closedAt
        self.closeObserved = closeObserved
        self.lastSeenAt = lastSeenAt
        self.cwd = cwd
        self.tty = tty
        self.name = name
        self.nameSource = nameSource
        self.kind = kind
        self.entrypoint = entrypoint
        self.sessions = sessions
    }
}

/// 一轮的活跃时长。
public struct EpisodeActive: Sendable, Codable, Equatable {
    public var index: Int
    /// 这一轮的开始时间（epoch 秒）。
    public var start: Double
    public var seconds: Double

    public init(index: Int, start: Double, seconds: Double) {
        self.index = index
        self.start = start
        self.seconds = seconds
    }
}

/// 按工具名的调用次数和报错数（报错不含权限拒绝）。
public struct ToolStat: Sendable, Codable, Equatable {
    public var calls: Int
    public var errors: Int

    public init(calls: Int = 0, errors: Int = 0) {
        self.calls = calls
        self.errors = errors
    }
}

/// 窗口里的一个会话。用量只算窗口打开期间的回复，活跃时长只算窗口打开期间开始的轮次。
public struct WindowSessionEntry: Sendable {
    public var sessionId: String
    /// 在窗口里的先后（0 是第一个）。
    public var position: Int
    public var firstSeen: Date?
    public var lastSeen: Date?
    public var title: String?
    public var firstPrompt: String?
    public var mainUsageByModel: [String: TokenUsage]
    public var subagentUsageByModel: [String: TokenUsage]
    public var weighted: Double
    public var activeSeconds: Double
    /// 明细已过保留期：用量来自转成汇总时冻结的值，活跃时长来自冻结的每轮活跃时长。
    public var isRollup: Bool

    public var usageByModel: [String: TokenUsage] {
        mainUsageByModel.merging(subagentUsageByModel, uniquingKeysWith: +)
    }
}

/// 会话历史里的一个窗口。
public struct WindowHistoryEntry: Sendable {
    public var id: String
    public var pid: Int
    public var openedAt: Date
    /// 还开着时为 nil。
    public var closedAt: Date?
    public var closeObserved: Bool
    public var lastSeenAt: Date?
    public var cwd: String?
    public var tty: String?
    public var name: String?
    public var nameSource: String?
    public var kind: String?
    public var entrypoint: String?
    /// 从 windows.json 导入的（换会话的时间点不知道）。
    public var imported: Bool
    /// 按在窗口里的先后。
    public var sessions: [WindowSessionEntry]
    /// 关掉（还开着就是现在）− 打开。
    public var duration: TimeInterval
    public var weighted: Double
    public var activeSeconds: Double
    /// 主线程加子 agent，按模型。
    public var usageByModel: [String: TokenUsage]
    /// 按加权 token 排第一的模型。
    public var primaryModel: String?
    /// 当前（最后一个）会话的 ai-title。
    public var title: String?
}

/// 不在任何窗口里的会话（“无窗口信息”）。
public struct SessionHistoryEntry: Sendable {
    public var sessionId: String
    public var projectDirectory: String?
    public var cwd: String?
    public var title: String?
    public var firstPrompt: String?
    public var firstActivity: Date?
    public var lastActivity: Date?
    public var mainUsageByModel: [String: TokenUsage]
    public var subagentUsageByModel: [String: TokenUsage]
    public var weighted: Double
    public var activeSeconds: Double
    public var isRollup: Bool

    public var usageByModel: [String: TokenUsage] {
        mainUsageByModel.merging(subagentUsageByModel, uniquingKeysWith: +)
    }
}

/// 会话概要（详情窗口 ⓪ 用）：只有明细才算得出的几样，明细过期以后取转成汇总时冻结的。
public struct SessionDigest: Sendable {
    public var sessionId: String
    public var firstPrompt: String?
    /// 按工具名，主线程加子 agent。
    public var tools: [String: ToolStat]
    /// 改过的文件名 → 生效的编辑次数（Edit / Write / MultiEdit / NotebookEdit，结果没报错、没被拒绝）。
    public var editedFiles: [String: Int]
    /// 文件名未知的生效编辑（旧行、会话文件已删、补不上的）。
    public var editsWithoutName: Int
    public var episodes: [EpisodeActive]
    public var activeSeconds: Double
    public var isRollup: Bool
}

/// 生成的摘要（推断）和这次调用自己花的用量。
public struct GeneratedSummary: Sendable, Equatable {
    public var sessionId: String
    public var createdAt: Date
    public var model: String?
    public var text: String
    public var keywords: [String]
    /// 输入包的版本（截断规则改了就加 1）。
    public var inputVersion: Int
    public var usageByModel: [String: TokenUsage]
    public var weighted: Double
    /// 按 App 的价格表算的金额（和其他金额同一条规则）。
    public var cost: Double?
    /// 调用输出里的 `total_cost_usd`，只作对照。
    public var reportedCost: Double?

    public init(sessionId: String, createdAt: Date, model: String?, text: String, keywords: [String], inputVersion: Int,
                usageByModel: [String: TokenUsage], weighted: Double, cost: Double?, reportedCost: Double?) {
        self.sessionId = sessionId
        self.createdAt = createdAt
        self.model = model
        self.text = text
        self.keywords = keywords
        self.inputVersion = inputVersion
        self.usageByModel = usageByModel
        self.weighted = weighted
        self.cost = cost
        self.reportedCost = reportedCost
    }
}

/// 面板效率那一行：窗口打开以后开始的 episode 合在一起。
public struct EfficiencySummary: Sendable, Equatable {
    /// 做了浪费分类的加权 token（= 各类别之和）。
    public var analyzedWeighted: Double
    public var effectiveWeighted: Double
    /// 浪费合计（不含上下文携带、死路探索、跨 episode 被覆盖的编辑）。
    public var wasteWeighted: Double
    public var carryWeighted: Double
    public var suspiciousEpisodes: Int
    public var episodes: Int

    /// 宿主造示例数据（--render 的图、排版自检）用（2026-11-07）
    public init(analyzedWeighted: Double, effectiveWeighted: Double, wasteWeighted: Double, carryWeighted: Double,
                suspiciousEpisodes: Int, episodes: Int) {
        self.analyzedWeighted = analyzedWeighted
        self.effectiveWeighted = effectiveWeighted
        self.wasteWeighted = wasteWeighted
        self.carryWeighted = carryWeighted
        self.suspiciousEpisodes = suspiciousEpisodes
        self.episodes = episodes
    }

    /// 有效率 = 有效 ÷ 做了分类的部分；没有数据时为 nil。
    public var effectiveRatio: Double? { analyzedWeighted > 0 ? effectiveWeighted / analyzedWeighted : nil }
}

/// 后台补文件名和第一条 prompt 的累计结果（从结构版本 7 迁移过来的库才有）。
public struct HistoryBackfillReport: Sendable, Codable, Equatable {
    /// 第一次开始时要处理的会话数。
    public var sessionsAtStart = 0
    public var sessionsDone = 0
    public var editsFilled = 0
    /// 补不上的编辑：会话文件已删，或那一行里找不到这次调用。
    public var editsMissing = 0
    public var promptsFilled = 0
    public var promptsMissing = 0
    public var linesRead = 0
    public var bytesRead: UInt64 = 0
    public var errors = 0
    public var wallSeconds = 0.0
    public var cpuSeconds = 0.0
    public var runs = 0
    public var startedAt: Double?
    public var finishedAt: Double?
    public var isFinished = false

    public init() {}
}

// MARK: 冻结的值（转成汇总时存下）

/// `session_rollups.history`：只有明细才算得出的会话历史数字。
struct FrozenHistory: Codable {
    var tools: [String: ToolStat]
    var files: [String: Int]
    var editsWithoutName: Int
    var episodes: [EpisodeActive]
}

/// `window_sessions.frozen`：会话在这个窗口打开期间的用量。
struct FrozenWindowSession: Codable {
    var main: [String: TokenUsage]
    var subagents: [String: TokenUsage]
}

// MARK: 第一条亲手输入的开头

/// 会话第一条亲手输入的开头怎么截（解析时和后台补的时候共用）。
enum FirstPrompt {
    static let maxCharacters = 60
    static let pastedOnly = "（粘贴的内容）"
    static let noText = "（没有文字）"

    /// - 粘贴的内容整段去掉（`<pasted_content id="…">…</pasted_content id="…">`；没有结束标签的，从开始标签去到结尾）；
    /// - 去掉开头的包装标签（`PromptText.clean`），换行和连续的空白换成一个空格；
    /// - 取前 60 个字。只有粘贴内容的存“（粘贴的内容）”，没有文字的（只有图片）存“（没有文字）”。
    /// 详情窗口 ③ 每轮的预览（promptPreview）也用它（2026-11-07：原来预览只去开头的标签，会露出粘贴的内容，停顿点 3 的评审指出）
    static func extract(_ texts: [String], maxCharacters: Int = FirstPrompt.maxCharacters) -> String {
        var t = texts.joined(separator: "\n")
        var hadPaste = false
        while let open = t.range(of: "<pasted_content") {
            hadPaste = true
            if let close = t.range(of: "</pasted_content", range: open.upperBound..<t.endIndex) {
                let end = t[close.upperBound...].firstIndex(of: ">").map { t.index(after: $0) } ?? t.endIndex
                t.removeSubrange(open.lowerBound..<end)
            } else {
                t.removeSubrange(open.lowerBound..<t.endIndex)
            }
        }
        let flat = PromptText.clean(t).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if flat.isEmpty { return hadPaste ? pastedOnly : noText }
        return String(flat.prefix(maxCharacters))
    }
}

// MARK: 活跃时长

/// 活跃时长（开发说明“会话历史 → 口径”，第三版）。对第 e 轮：
/// 1. 开始 s = 这一轮的开始时间；
/// 2. 结束 u = 这一轮最后一条记录的时间；它晚于下一轮的开始（轮次时间有重叠）时，改用下一轮开始之前的最后一个时间点；
/// 3. 时间点 = s、u，加上 s 到 u 之间、这个会话所有文件（含子 agent）里的请求、回复、工具调用的时间；
/// 4. 活跃时长(e) = Σ min(相邻两个时间点的间隔, 5 分钟)。
enum ActiveTime {
    static let idleCap: Double = 300

    struct Episode {
        let index: Int
        let start: Double
        let end: Double
    }

    /// `points` 不用排好序。
    static func perEpisode(_ episodes: [Episode], points: [Double], cap: Double = idleCap) -> [EpisodeActive] {
        let eps = episodes.sorted { $0.index < $1.index }
        let pts = points.sorted()
        func lowerBound(_ x: Double) -> Int {
            var lo = 0, hi = pts.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if pts[mid] < x { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }
        var out: [EpisodeActive] = []
        out.reserveCapacity(eps.count)
        for (i, e) in eps.enumerated() {
            let s = e.start
            let next: Double? = i + 1 < eps.count ? eps[i + 1].start : nil
            let lo = lowerBound(s)
            let hi = next.map { max(lowerBound($0), lo) } ?? pts.count       // 只取下一轮开始之前的时间点
            var u = max(e.end, s)
            if let next, u > next { u = hi > lo ? pts[hi - 1] : s }         // 轮次重叠：不算到下一轮开始那一刻
            var prev = s
            var total = 0.0
            for k in lo..<hi {
                let p = pts[k]
                if p > u { break }
                total += min(p - prev, cap)
                prev = p
            }
            total += min(max(u - prev, 0), cap)
            out.append(EpisodeActive(index: e.index, start: s, seconds: total))
        }
        return out
    }
}

// MARK: - 查询（StoreReader：只读连接上查，转成汇总时在写连接上冻结也用它）

extension StoreReader {
    private static let usageCols = "SUM(r.input), SUM(r.cache_5m), SUM(r.cache_1h), SUM(r.cache_read), SUM(r.output), SUM(r.thinking)"

    private func historyUsage(_ r: Statement.Row, from i: Int32) -> TokenUsage {
        TokenUsage(input: r.int(i), cacheWrite5m: r.int(i + 1), cacheWrite1h: r.int(i + 2), cacheRead: r.int(i + 3),
                   output: r.int(i + 4), thinking: r.int(i + 5))
    }

    /// 把一串会话 ID 拼成 SQL 里的 IN 列表（每次最多 500 个；ID 里的单引号转义）。
    static func inLists(_ ids: [String], chunk: Int = 500) -> [String] {
        stride(from: 0, to: ids.count, by: chunk).map { i in
            ids[i..<min(i + chunk, ids.count)].map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" }
                .joined(separator: ",")
        }
    }

    /// 这些会话每一轮的活跃时长：明细还在的现算；已转成汇总的取冻结的。
    func episodeActivity(_ sessionIds: [String]) throws -> [String: (episodes: [EpisodeActive], rollup: Bool)] {
        var out: [String: (episodes: [EpisodeActive], rollup: Bool)] = [:]
        for list in Self.inLists(sessionIds) {
            var pruned = Set<String>()
            try db.prepare("SELECT session_id FROM sessions WHERE pruned = 1 AND session_id IN (\(list))").rows { r in
                if let s = r.string(0) { pruned.insert(s) }
            }
            var eps: [String: [ActiveTime.Episode]] = [:]
            try db.prepare("""
                SELECT session_id, idx, start_ts, end_ts FROM episodes
                WHERE start_ts IS NOT NULL AND session_id IN (\(list))
                """).rows { r in
                let s = r.optDouble(2) ?? 0
                eps[r.string(0) ?? "", default: []].append(ActiveTime.Episode(index: r.int(1), start: s, end: r.optDouble(3) ?? s))
            }
            var points: [String: [Double]] = [:]
            for table in ["replies", "requests", "tool_calls"] {
                try db.prepare("""
                    SELECT f.session_id, x.ts FROM files f JOIN \(table) x ON x.file_id = f.id
                    WHERE x.ts IS NOT NULL AND f.session_id IN (\(list))
                    """).rows { r in points[r.string(0) ?? "", default: []].append(r.double(1)) }
            }
            for (sid, e) in eps where !pruned.contains(sid) {
                out[sid] = (ActiveTime.perEpisode(e, points: points[sid] ?? []), false)
            }
            for sid in pruned {
                out[sid] = (frozenHistory(sid)?.episodes ?? [], true)
            }
        }
        return out
    }

    func frozenHistory(_ sid: String) -> FrozenHistory? {
        var data: Data?
        try? db.prepare("SELECT history FROM session_rollups WHERE session_id = ?").bind(sid).rows { r in data = r.data(0) }
        return PackedJSON.decode(FrozenHistory.self, from: data)
    }

    /// 按工具名的调用次数和报错数（主线程加子 agent；fork 继承来的副本不算）。
    func toolStats(_ sid: String) throws -> [String: ToolStat] {
        var out: [String: ToolStat] = [:]
        try db.prepare("""
            SELECT t.name, COUNT(*), SUM(t.is_error = 1 AND t.denial IS NULL) FROM tool_calls t JOIN files f ON f.id = t.file_id
            WHERE f.session_id = ? AND t.owned = 1 AND t.name IS NOT NULL GROUP BY t.name
            """).bind(sid).rows { r in out[r.string(0) ?? "?"] = ToolStat(calls: r.int(1), errors: r.int(2)) }
        return out
    }

    /// 改过的文件名 → 生效的编辑次数；第二个值是文件名未知的生效编辑。
    func editedFiles(_ sid: String) throws -> (files: [String: Int], unnamed: Int) {
        var files: [String: Int] = [:]
        var unnamed = 0
        try db.prepare("""
            SELECT e.file_name, COUNT(*) FROM edits e JOIN files f ON f.id = e.file_id
            JOIN tool_calls t ON t.file_id = e.file_id AND t.tool_use_id = e.tool_use_id
            WHERE f.session_id = ? AND t.owned = 1 AND COALESCE(t.is_error, 0) = 0 AND t.denial IS NULL
            GROUP BY e.file_name
            """).bind(sid).rows { r in
            if let name = r.string(0) { files[name] = r.int(1) } else { unnamed += r.int(1) }
        }
        return (files, unnamed)
    }

    /// 会话在 [from, to] 之间的回复用量（主线程、子 agent 分开，按模型）。
    func usageBetween(sessionId sid: String, from: Double, to: Double) throws -> (main: [String: TokenUsage], sub: [String: TokenUsage]) {
        var main: [String: TokenUsage] = [:], sub: [String: TokenUsage] = [:]
        try db.prepare("""
            SELECT f.kind, r.model, \(Self.usageCols) FROM replies r JOIN files f ON f.id = r.file_id
            WHERE f.session_id = ? AND r.owned = 1 AND r.family = 'claude' AND r.ts IS NOT NULL AND r.ts >= ? AND r.ts <= ?
            GROUP BY f.kind, r.model
            """).bind(sid, from, to).rows { r in
            if r.string(0) == "main" { main[r.string(1) ?? ""] = historyUsage(r, from: 2) } else { sub[r.string(1) ?? ""] = historyUsage(r, from: 2) }
        }
        return (main, sub)
    }

    /// 一个窗口打开期间这个会话的回复（按主线程 / 子 agent、模型分），重叠的那段只算给后打开的窗口（laterWindowCovers）
    func usageAssigned(sessionId sid: String, windowId: String, from: Double, to: Double, now: Double) throws
        -> (main: [String: TokenUsage], sub: [String: TokenUsage]) {
        var main: [String: TokenUsage] = [:], sub: [String: TokenUsage] = [:]
        try db.prepare("""
            SELECT f.kind, r.model, \(Self.usageCols) FROM replies r JOIN files f ON f.id = r.file_id
            JOIN windows w ON w.id = ?
            WHERE f.session_id = ? AND r.owned = 1 AND r.family = 'claude' AND r.ts IS NOT NULL AND r.ts >= ? AND r.ts <= ?
              AND \(Self.laterWindowCovers("f.session_id", "w", "r.ts"))
            GROUP BY f.kind, r.model
            """).bind(windowId, sid, from, to, now).rows { r in
            if r.string(0) == "main" { main[r.string(1) ?? ""] = historyUsage(r, from: 2) } else { sub[r.string(1) ?? ""] = historyUsage(r, from: 2) }
        }
        return (main, sub)
    }

    /// 窗口历史：打开期间和 [from, to) 有重叠的窗口。用量、活跃时长都是一次查出这一批窗口的，不按窗口逐个查。
    func windowHistory(from: Date, to: Date, now: Date) throws -> [WindowHistoryEntry] {
        let f = from.timeIntervalSince1970, t = to.timeIntervalSince1970, n = now.timeIntervalSince1970
        struct W {
            var entry: WindowHistoryEntry
            var start: Double
            var end: Double
        }
        var windows: [String: W] = [:]
        try db.prepare("""
            SELECT id, pid, opened_at, closed_at, close_observed, last_seen_at, cwd, tty, name, name_source, kind, entrypoint, source
            FROM windows WHERE opened_at < ? AND COALESCE(closed_at, ?) >= ?
            """).bind(t, n, f).rows { r in
            let opened = r.double(2), closed = r.optDouble(3)
            let end = closed ?? n
            let e = WindowHistoryEntry(
                id: r.string(0) ?? "", pid: r.int(1), openedAt: Date(timeIntervalSince1970: opened),
                closedAt: closed.map { Date(timeIntervalSince1970: $0) }, closeObserved: r.int(4) == 1,
                lastSeenAt: r.optDouble(5).map { Date(timeIntervalSince1970: $0) }, cwd: r.string(6), tty: r.string(7),
                name: r.string(8), nameSource: r.string(9), kind: r.string(10), entrypoint: r.string(11),
                imported: r.string(12) == "import", sessions: [], duration: max(0, end - opened), weighted: 0,
                activeSeconds: 0, usageByModel: [:], primaryModel: nil, title: nil)
            windows[e.id] = W(entry: e, start: opened - 1, end: end)
        }
        guard !windows.isEmpty else { return [] }
        let rangeSQL = "SELECT id FROM windows WHERE opened_at < \(t) AND COALESCE(closed_at, \(n)) >= \(f)"
        // 窗口用过的会话，会话的标题、第一条 prompt、是否已转成汇总
        var pairs: [(window: String, session: String, position: Int, first: Double?, last: Double?, frozen: Data?)] = []
        try db.prepare("""
            SELECT window_id, session_id, position, first_seen, last_seen, frozen FROM window_sessions
            WHERE window_id IN (\(rangeSQL))
            """).rows { r in
            pairs.append((r.string(0) ?? "", r.string(1) ?? "", r.int(2), r.optDouble(3), r.optDouble(4), r.data(5)))
        }
        let sessionIds = Array(Set(pairs.map(\.session)))
        var meta: [String: (title: String?, prompt: String?, pruned: Bool)] = [:]
        for list in Self.inLists(sessionIds) {
            try db.prepare("SELECT session_id, title, first_prompt, pruned FROM sessions WHERE session_id IN (\(list))").rows { r in
                meta[r.string(0) ?? ""] = (r.string(1), r.string(2), r.int(3) == 1)
            }
        }
        // 用量：明细还在的会话，一条 SQL 按（窗口, 会话, 主线程/子 agent, 模型）汇总窗口打开期间的回复
        var live: [String: (main: [String: TokenUsage], sub: [String: TokenUsage])] = [:]
        try db.prepare("""
            SELECT ws.window_id, ws.session_id, f.kind, r.model, \(Self.usageCols)
            FROM windows w JOIN window_sessions ws ON ws.window_id = w.id
            JOIN files f ON f.session_id = ws.session_id JOIN replies r ON r.file_id = f.id
            WHERE w.opened_at < ? AND COALESCE(w.closed_at, ?) >= ?
              AND r.owned = 1 AND r.family = 'claude' AND r.ts IS NOT NULL
              AND r.ts >= w.opened_at - 1 AND r.ts <= COALESCE(w.closed_at, ?)
              AND \(Self.laterWindowCovers("ws.session_id", "w", "r.ts"))
            GROUP BY ws.window_id, ws.session_id, f.kind, r.model
            """).bind(t, n, f, n, n).rows { r in
            let key = (r.string(0) ?? "") + "\u{1}" + (r.string(1) ?? "")
            var v = live[key] ?? ([:], [:])
            if r.string(2) == "main" { v.main[r.string(3) ?? ""] = historyUsage(r, from: 4) } else { v.sub[r.string(3) ?? ""] = historyUsage(r, from: 4) }
            live[key] = v
        }
        let activity = try episodeActivity(sessionIds)
        let owners = try windowSpans(sessionIds, now: n)
        for p in pairs {
            guard var w = windows[p.window] else { continue }
            let m = meta[p.session]
            let rollup = m?.pruned ?? false
            var main: [String: TokenUsage], sub: [String: TokenUsage]
            if rollup, let fz = PackedJSON.decode(FrozenWindowSession.self, from: p.frozen) {
                main = fz.main
                sub = fz.subagents
            } else {
                let u = live[p.window + "\u{1}" + p.session]
                main = u?.main ?? [:]
                sub = u?.sub ?? [:]
            }
            let spans = owners[p.session] ?? []
            let active = (activity[p.session]?.episodes ?? [])
                .filter { $0.start >= w.start && $0.start <= w.end && Self.owner(of: $0.start, in: spans) == p.window }
                .reduce(0) { $0 + $1.seconds }
            w.entry.sessions.append(WindowSessionEntry(
                sessionId: p.session, position: p.position, firstSeen: p.first.map { Date(timeIntervalSince1970: $0) },
                lastSeen: p.last.map { Date(timeIntervalSince1970: $0) }, title: m?.title, firstPrompt: m?.prompt,
                mainUsageByModel: main, subagentUsageByModel: sub,
                weighted: weights.weighted(main) + weights.weighted(sub), activeSeconds: active, isRollup: rollup))
            windows[p.window] = w
        }
        var out: [WindowHistoryEntry] = []
        for var w in windows.values.map(\.entry) {
            w.sessions.sort { $0.position < $1.position }
            var byModel: [String: TokenUsage] = [:]
            for s in w.sessions { byModel.merge(s.usageByModel, uniquingKeysWith: +) }
            w.usageByModel = byModel
            w.weighted = w.sessions.reduce(0) { $0 + $1.weighted }
            w.activeSeconds = w.sessions.reduce(0) { $0 + $1.activeSeconds }
            w.primaryModel = byModel.max { a, b in
                let wa = weights.weighted([a.key: a.value]), wb = weights.weighted([b.key: b.value])
                return wa != wb ? wa < wb : a.key > b.key
            }?.key
            w.title = w.sessions.last?.title
            out.append(w)
        }
        return out.sorted { $0.openedAt != $1.openedAt ? $0.openedAt > $1.openedAt : $0.id > $1.id }
    }

    /// 共用会话、打开期间又重叠的几个窗口：一条回复、一轮只算给后打开的那个（打开时间一样按窗口 ID），和 ClaudeUsageBar 的
    /// 窗口金额同一条规则（Cost.swift 的 assignedReplyKeys，2026-11-06 用户定）。原来引擎每个窗口各算各的，重叠那段会重复算
    /// （2026-11-07，history-ui：历史列表每天的合计要按回复去重）。这里是 SQL 片段：没有更后打开、又盖住这个时刻的窗口。
    /// 要多绑一个参数：还开着的窗口算到的“现在”
    static func laterWindowCovers(_ session: String, _ window: String, _ time: String) -> String {
        """
        NOT EXISTS (SELECT 1 FROM window_sessions ws2 JOIN windows w2 ON w2.id = ws2.window_id
          WHERE ws2.session_id = \(session) AND w2.id <> \(window).id
            AND (w2.opened_at > \(window).opened_at OR (w2.opened_at = \(window).opened_at AND w2.id > \(window).id))
            AND \(time) >= w2.opened_at - 1 AND \(time) <= COALESCE(w2.closed_at, ?))
        """
    }

    /// 这些会话各自用过的全部窗口（不只这段时间里的）：窗口 ID、打开时间、从什么时候算（打开前 1 秒）、算到什么时候
    func windowSpans(_ sessionIds: [String], now: Double) throws -> [String: [(id: String, opened: Double, from: Double, to: Double)]] {
        var out: [String: [(id: String, opened: Double, from: Double, to: Double)]] = [:]
        for list in Self.inLists(sessionIds) {
            try db.prepare("""
                SELECT ws.session_id, w.id, w.opened_at, COALESCE(w.closed_at, ?) FROM window_sessions ws
                JOIN windows w ON w.id = ws.window_id WHERE ws.session_id IN (\(list))
                """).bind(now).rows { r in
                out[r.string(0) ?? "", default: []].append((r.string(1) ?? "", r.double(2), r.double(2) - 1, r.double(3)))
            }
        }
        return out
    }

    /// 这个时刻落在哪几个窗口里，算给最后打开的那个（打开时间一样按窗口 ID）；一个都没有是 nil
    static func owner(of time: Double, in spans: [(id: String, opened: Double, from: Double, to: Double)]) -> String? {
        spans.filter { time >= $0.from && time <= $0.to }.max { ($0.opened, $0.id) < ($1.opened, $1.id) }?.id
    }

    /// 和 [from, to) 有重叠、又不在任何窗口里的会话。
    func sessionsWithoutWindow(from: Date, to: Date) throws -> [SessionHistoryEntry] {
        let f = from.timeIntervalSince1970, t = to.timeIntervalSince1970
        var rows: [(sid: String, dir: String?, cwd: String?, title: String?, prompt: String?, first: Double?, last: Double?, pruned: Bool)] = []
        try db.prepare("""
            SELECT s.session_id, s.project_dir, s.cwd, s.title, s.first_prompt, s.first_ts, s.last_ts, s.pruned FROM sessions s
            WHERE COALESCE(s.first_ts, s.last_ts) < ? AND COALESCE(s.last_ts, s.first_ts) >= ?
              AND NOT EXISTS (SELECT 1 FROM window_sessions ws WHERE ws.session_id = s.session_id)
            """).bind(t, f).rows { r in
            rows.append((r.string(0) ?? "", r.string(1), r.string(2), r.string(3), r.string(4), r.optDouble(5), r.optDouble(6), r.int(7) == 1))
        }
        rows.removeAll { row in row.cwd.map { c in excludedCwdPrefixes.contains { c.hasPrefix($0) } } ?? false }
        guard !rows.isEmpty else { return [] }
        let ids = rows.map(\.sid)
        var main: [String: [String: TokenUsage]] = [:], sub: [String: [String: TokenUsage]] = [:]
        for list in Self.inLists(ids) {
            try db.prepare("""
                SELECT f.session_id, f.kind, r.model, \(Self.usageCols) FROM replies r JOIN files f ON f.id = r.file_id
                WHERE r.owned = 1 AND r.family = 'claude' AND f.session_id IN (\(list)) GROUP BY f.session_id, f.kind, r.model
                """).rows { r in
                let sid = r.string(0) ?? "", model = r.string(2) ?? ""
                if r.string(1) == "main" { main[sid, default: [:]][model] = historyUsage(r, from: 3) }
                else { sub[sid, default: [:]][model] = historyUsage(r, from: 3) }
            }
        }
        var rollups: [String: SessionSummary] = [:]
        for row in rows where row.pruned { rollups.merge(try rollupSummaries(only: row.sid)) { a, _ in a } }
        let activity = try episodeActivity(ids)
        return rows.map { row in
            var m = main[row.sid] ?? [:], s = sub[row.sid] ?? [:]
            if row.pruned, let r = rollups[row.sid] {
                m = r.mainUsageByModel
                s = r.subagents.usageByModel
            }
            return SessionHistoryEntry(
                sessionId: row.sid, projectDirectory: row.dir, cwd: row.cwd, title: row.title, firstPrompt: row.prompt,
                firstActivity: row.first.map { Date(timeIntervalSince1970: $0) },
                lastActivity: row.last.map { Date(timeIntervalSince1970: $0) }, mainUsageByModel: m, subagentUsageByModel: s,
                weighted: weights.weighted(m) + weights.weighted(s),
                activeSeconds: (activity[row.sid]?.episodes ?? []).reduce(0) { $0 + $1.seconds }, isRollup: row.pruned)
        }.sorted { ($0.lastActivity ?? .distantPast) > ($1.lastActivity ?? .distantPast) }
    }

    func sessionDigest(_ sid: String) throws -> SessionDigest? {
        var exists = false, pruned = false
        var prompt: String?
        try db.prepare("SELECT pruned, first_prompt FROM sessions WHERE session_id = ?").bind(sid).rows { r in
            exists = true
            pruned = r.int(0) == 1
            prompt = r.string(1)
        }
        guard exists else { return nil }
        if pruned {
            let fz = frozenHistory(sid)
            let eps = fz?.episodes ?? []
            return SessionDigest(sessionId: sid, firstPrompt: prompt, tools: fz?.tools ?? [:], editedFiles: fz?.files ?? [:],
                                 editsWithoutName: fz?.editsWithoutName ?? 0, episodes: eps,
                                 activeSeconds: eps.reduce(0) { $0 + $1.seconds }, isRollup: true)
        }
        let eps = try episodeActivity([sid])[sid]?.episodes ?? []
        let ef = try editedFiles(sid)
        return SessionDigest(sessionId: sid, firstPrompt: prompt, tools: try toolStats(sid), editedFiles: ef.files,
                             editsWithoutName: ef.unnamed, episodes: eps, activeSeconds: eps.reduce(0) { $0 + $1.seconds },
                             isRollup: false)
    }

    func summaries(_ sid: String) throws -> [GeneratedSummary] {
        var out: [GeneratedSummary] = []
        try db.prepare("""
            SELECT created_at, model, summary, keywords, input_version, usage_by_model, weighted, cost, reported_cost
            FROM session_summaries WHERE session_id = ? ORDER BY created_at
            """).bind(sid).rows { r in
            let kw = (r.string(3)?.data(using: .utf8)).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
            out.append(GeneratedSummary(
                sessionId: sid, createdAt: Date(timeIntervalSince1970: r.double(0)), model: r.string(1), text: r.string(2) ?? "",
                keywords: kw, inputVersion: r.int(4),
                usageByModel: PackedJSON.decode([String: TokenUsage].self, from: r.data(5)) ?? [:], weighted: r.double(6),
                cost: r.optDouble(7), reportedCost: r.optDouble(8)))
        }
        return out
    }
}

// MARK: - 对外接口

extension TokenEfficiencyEngine {
    // MARK: 记录窗口（宿主有变化时调用）

    /// 记下这些窗口的现状（新窗口、换会话、改名、关掉）。在读取队列上一个事务写完；平时没有变化就不要调用。
    public func recordWindows(_ records: [WindowRecord], at now: Date = Date(), completion: ((Error?) -> Void)? = nil) {
        guard !records.isEmpty else { completion?(nil); return }
        ingestQueue.async(qos: .utility) { [self] in
            do {
                try writeDB.transaction { for r in records { try upsertWindow(r, source: "app", at: now) } }
                completion?(nil)
            } catch {
                completion?(error)
            }
        }
    }

    /// 同步版（测试和命令行用）。
    public func recordWindowsSync(_ records: [WindowRecord], at now: Date = Date()) throws {
        guard !records.isEmpty else { return }
        try ingestQueue.sync {
            try writeDB.transaction { for r in records { try upsertWindow(r, source: "app", at: now) } }
        }
    }

    /// 第一次启动新版本时导入 windows.json 里的窗口（标“导入”：换会话的时间点不知道）。只导入一次；返回导入的窗口数。
    @discardableResult
    public func importWindowsOnce(_ records: [WindowRecord]) throws -> Int {
        try ingestQueue.sync {
            var done = false
            try writeDB.prepare("SELECT 1 FROM meta WHERE key = 'windows_imported'").rows { _ in done = true }
            if done { return 0 }
            var n = 0
            try writeDB.transaction {
                for r in records {
                    var exists = false
                    try writeDB.prepare("SELECT 1 FROM windows WHERE id = ?").bind(r.id).rows { _ in exists = true }
                    if exists { continue }
                    try upsertWindow(r, source: "import", at: nil)
                    n += 1
                }
                try writeDB.prepare("INSERT OR REPLACE INTO meta(key, value) VALUES ('windows_imported', ?)")
                    .bind(String(Date().timeIntervalSince1970)).run()
            }
            return n
        }
    }

    /// 只在 ingestQueue 上调用。`at` 为 nil（导入）时不记会话的第一次 / 最后一次看到的时间（不知道）。
    private func upsertWindow(_ r: WindowRecord, source: String, at now: Date?) throws {
        let closed = r.closedAt?.timeIntervalSince1970
        try writeDB.prepare("""
            INSERT INTO windows(id, pid, opened_at, closed_at, close_observed, last_seen_at, cwd, tty, name, name_source, kind,
              entrypoint, source)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET closed_at = excluded.closed_at, close_observed = excluded.close_observed,
              last_seen_at = MAX(COALESCE(windows.last_seen_at, 0), COALESCE(excluded.last_seen_at, 0)),
              cwd = COALESCE(excluded.cwd, windows.cwd), tty = COALESCE(excluded.tty, windows.tty),
              name = excluded.name, name_source = excluded.name_source,
              kind = COALESCE(excluded.kind, windows.kind), entrypoint = COALESCE(excluded.entrypoint, windows.entrypoint)
            """).bind(r.id, r.pid, r.openedAt.timeIntervalSince1970, closed, r.closeObserved,
                      r.lastSeenAt?.timeIntervalSince1970, r.cwd, r.tty, r.name, r.nameSource, r.kind, r.entrypoint, source).run()
        guard let current = r.sessions.last else { return }
        let t = now?.timeIntervalSince1970
        // 上一次的当前会话被换掉了：它最后一次看到就是这一刻
        var previous: String?
        try writeDB.prepare("SELECT session_id FROM window_sessions WHERE window_id = ? ORDER BY position DESC LIMIT 1")
            .bind(r.id).rows { row in previous = row.string(0) }
        if let previous, previous != current, let t {
            try writeDB.prepare("UPDATE window_sessions SET last_seen = MAX(COALESCE(last_seen, 0), ?) WHERE window_id = ? AND session_id = ?")
                .bind(t, r.id, previous).run()
        }
        let stmt = try writeDB.prepare("""
            INSERT INTO window_sessions(window_id, session_id, position, first_seen, last_seen) VALUES (?,?,?,?,?)
            ON CONFLICT(window_id, session_id) DO UPDATE SET position = excluded.position,
              last_seen = CASE WHEN excluded.last_seen IS NULL THEN window_sessions.last_seen
                               ELSE MAX(COALESCE(window_sessions.last_seen, 0), excluded.last_seen) END
            """)
        for (i, sid) in r.sessions.enumerated() {
            let isCurrent = i == r.sessions.count - 1
            let last: Double? = isCurrent ? (closed ?? t ?? r.lastSeenAt?.timeIntervalSince1970) : nil
            try stmt.bind(r.id, sid, i, isCurrent ? t : nil, last).run()
        }
    }

    // MARK: 查询（任何线程都可以调用）

    /// 打开期间和 [from, to) 有重叠的窗口，最近打开的在前。
    public func windowHistory(from: Date, to: Date = Date(), now: Date = Date()) -> [WindowHistoryEntry] {
        (try? withReader { try $0.windowHistory(from: from, to: to, now: now) }) ?? []
    }

    /// 和 [from, to) 有重叠、不在任何窗口里的会话（“无窗口信息”），最近活动的在前。
    public func sessionsWithoutWindow(from: Date, to: Date = Date()) -> [SessionHistoryEntry] {
        (try? withReader { try $0.sessionsWithoutWindow(from: from, to: to) }) ?? []
    }

    /// 会话概要：第一条 prompt 的开头、按工具名的调用次数和报错数、改过的文件名、每轮和合计的活跃时长。
    public func sessionDigest(sessionId: String) -> SessionDigest? {
        try? withReader { try $0.sessionDigest(sessionId) }
    }

    /// 窗口效率那一行：这些会话里，`since` 之后开始的 episode 合在一起（用缓存的浪费分析）。
    /// - 分母（`analyzedWeighted`）是这些 episode 各类别之和（有效 + 浪费 + 上下文携带），和整个会话的“加权合计 − 未分析”同一个定义：
    ///   整个会话都算进来时两者相等；只算一部分 episode 时，携带记在产生结果的 episode 名下，按 episode 的指标加会和各类别对不上，
    ///   所以用各类别之和，三段加起来正好是 100%（2026-11-07，history-ui，原来是 metrics.weighted − 未分析）。
    /// - 会话按 ID 排好序再加：同一份数据每次算出来的浮点数逐位相同（详情窗口和 `--dump-windows` 的核对要逐项比较）。
    public func efficiencySummary(sessionIds: [String], since: Date) -> EfficiencySummary? {
        // 2026-11-07 起和面板卡片同一个实现（Efficiency.swift 的 efficiencySummaries：每轮的精简记录、按版本缓存）。
        // 这里不是窗口的查询：没有终点、不按“算给后打开的窗口”分（窗口用 efficiencySummaries 的窗口查询）
        efficiencySummaries([EfficiencyQuery(id: "_", sessionIds: sessionIds, since: since, isWindow: false)]).summaries["_"]
    }

    // MARK: 生成的摘要

    public func summaries(sessionId: String) -> [GeneratedSummary] {
        (try? withReader { try $0.summaries(sessionId) }) ?? []
    }

    public func saveSummary(_ s: GeneratedSummary) throws {
        let keywords = String(decoding: try JSONEncoder().encode(s.keywords), as: UTF8.self)
        let usage = try PackedJSON.encode(s.usageByModel)
        try ingestQueue.sync {
            try writeDB.prepare("""
                INSERT OR REPLACE INTO session_summaries(session_id, created_at, model, summary, keywords, input_version,
                  usage_by_model, weighted, cost, reported_cost) VALUES (?,?,?,?,?,?,?,?,?,?)
                """).bind(s.sessionId, s.createdAt.timeIntervalSince1970, s.model, s.text, keywords, s.inputVersion, usage,
                          s.weighted, s.cost, s.reportedCost).run()
        }
    }

    /// 删掉一段摘要。花费挪进 llm_cost_archive（同一个事务）：结果删了，钱照样花了，累计照算（2026-11-08）
    public func deleteSummary(sessionId: String, createdAt: Date, now: Date = Date()) throws {
        try ingestQueue.sync {
            try writeDB.transaction {
                try writeDB.prepare("""
                    INSERT INTO llm_cost_archive(kind, session_id, episode, created_at, deleted_at, usage_by_model, cost, reported_cost)
                    SELECT 'summary', session_id, NULL, created_at, ?, usage_by_model, cost, reported_cost
                    FROM session_summaries WHERE session_id = ? AND created_at = ?
                    """).bind(now.timeIntervalSince1970, sessionId, createdAt.timeIntervalSince1970).run()
                try writeDB.prepare("DELETE FROM session_summaries WHERE session_id = ? AND created_at = ?")
                    .bind(sessionId, createdAt.timeIntervalSince1970).run()
            }
        }
    }

    /// [from, to) 里生成的、现在还在的摘要：次数、按价格表算的金额合计（没算金额的不计入）。不含删掉的（花费挪进了
    /// llm_cost_archive）：累计用 llmCallTotals（App 从 2026-11-09 起只用那个）。
    public func summaryCosts(from: Date, to: Date = Date()) -> (count: Int, cost: Double) {
        (try? withReader { reader -> (count: Int, cost: Double) in
            var out = (count: 0, cost: 0.0)
            try reader.db.prepare("SELECT COUNT(*), COALESCE(SUM(cost), 0) FROM session_summaries WHERE created_at >= ? AND created_at < ?")
                .bind(from.timeIntervalSince1970, to.timeIntervalSince1970).rows { r in out = (r.int(0), r.double(1)) }
            return out
        }) ?? (0, 0)
    }

    // MARK: 后台补文件名和第一条 prompt（从结构版本 7 迁移过来的库）

    /// 还有没补完的吗。这两个在调用者的线程上读，所以用只读连接（和 `pdfScanPending` 一样）；写连接是 NOMUTEX 打开的，只在
    /// ingestQueue 上用（2026-11-10 验收 轻-3：原来走写连接，`tecli sync` 回填一结束、自动补历史在 ingestQueue 上跑时，
    /// 主线程同时用同一个连接）
    public var historyBackfillPending: Bool { readHistoryMeta("history_backfill_pending") != nil }

    public func historyBackfillReport() -> HistoryBackfillReport? {
        readHistoryMeta("history_backfill_report").flatMap { try? JSONDecoder().decode(HistoryBackfillReport.self, from: Data($0.utf8)) }
    }

    /// 引擎自己在 ingestQueue 上（补历史的过程中，事务外）读：用写连接，不用只读连接。只读连接第一次用到时才打开，库文件那时不在
    /// 就打不开、`withReader` 会崩（2026-11-10 第一次统一成只读连接时，引擎测试删临时目录的时机正好碰上，崩过一次；开发笔记坑 1.30）
    private func ingestHistoryBackfillReport() -> HistoryBackfillReport? {
        historyMeta("history_backfill_report").flatMap { try? JSONDecoder().decode(HistoryBackfillReport.self, from: Data($0.utf8)) }
    }

    private func readHistoryMeta(_ key: String) -> String? {
        (try? withReader { reader -> String? in
            var v: String?
            try reader.db.prepare("SELECT value FROM meta WHERE key = ?").bind(key).rows { r in v = r.string(0) }
            return v
        }) ?? nil
    }

    /// 给结构版本 7 留下的旧行补上改过的文件名和第一条 prompt 的开头：回到还在的会话文件，按记录的位置读那一行。
    /// 回填结束后自动开始（`autoStartHistoryBackfill`）。后台低优先级，一个会话一个任务，放在读取队列上；
    /// 可以中断（`stopHistoryBackfill()` 或退出 App），下次从还没补的会话接着做。全部会话都过了一遍以后删掉 meta 里的
    /// `history_backfill_pending`；会话文件已删、补不上的留空，计入报告。
    public func startHistoryBackfill(completion: ((HistoryBackfillReport) -> Void)? = nil) {
        lock.lock()
        if let completion { historyBackfillWaiters.append(completion) }
        if historyBackfillRunning { lock.unlock(); return }
        historyBackfillRunning = true
        historyBackfillStopRequested = false
        lock.unlock()
        let qos = configuration.backfillQoS
        ingestQueue.async(qos: DispatchQoS(qosClass: qos, relativePriority: 0)) { [self] in
            guard historyMeta("history_backfill_pending") != nil else { finishHistoryBackfill(completedPass: false); return }
            let sessions = (try? historyBackfillSessions()) ?? []
            var report = ingestHistoryBackfillReport() ?? HistoryBackfillReport()
            if report.startedAt == nil {
                report.startedAt = Date().timeIntervalSince1970
                report.sessionsAtStart = sessions.count
            }
            report.runs += 1
            saveHistoryBackfillReport(report)
            historyBackfillStep(sessions, 0)
        }
    }

    public func stopHistoryBackfill() {
        lock.lock()
        if historyBackfillRunning { historyBackfillStopRequested = true }
        lock.unlock()
    }

    @discardableResult
    public func historyBackfillSync() -> HistoryBackfillReport {
        let sem = DispatchSemaphore(value: 0)
        var result = HistoryBackfillReport()
        startHistoryBackfill { r in
            result = r
            sem.signal()
        }
        sem.wait()
        return result
    }

    // MARK: 内部（只在 ingestQueue 上）

    private func historyMeta(_ key: String) -> String? {
        var v: String?
        try? writeDB.prepare("SELECT value FROM meta WHERE key = ?").bind(key).rows { r in v = r.string(0) }
        return v
    }

    private func saveHistoryBackfillReport(_ r: HistoryBackfillReport) {
        guard let data = try? JSONEncoder().encode(r) else { return }
        try? writeDB.prepare("INSERT OR REPLACE INTO meta(key, value) VALUES ('history_backfill_report', ?)")
            .bind(String(decoding: data, as: UTF8.self)).run()
    }

    /// 还有没补的会话（第一条 prompt 没有、又有亲手输入的轮次；或有文件名为空的编辑），最近活动的在前。
    private func historyBackfillSessions() throws -> [String] {
        var out: [String] = []
        try writeDB.prepare("""
            SELECT s.session_id FROM sessions s WHERE COALESCE(s.pruned, 0) = 0 AND (
              (s.first_prompt IS NULL AND EXISTS (SELECT 1 FROM episodes e WHERE e.session_id = s.session_id
                                                  AND e.kind IN ('typed', 'queued')))
              OR EXISTS (SELECT 1 FROM edits d JOIN files f ON f.id = d.file_id
                         WHERE f.session_id = s.session_id AND d.file_name IS NULL))
            ORDER BY COALESCE(s.last_ts, 0) DESC, s.session_id
            """).rows { r in if let s = r.string(0) { out.append(s) } }
        return out
    }

    private func historyBackfillStep(_ sessions: [String], _ i: Int) {
        let qos = configuration.backfillQoS
        ingestQueue.async(qos: DispatchQoS(qosClass: qos, relativePriority: 0)) { [self] in
            lock.lock()
            let stop = historyBackfillStopRequested
            lock.unlock()
            guard i < sessions.count, !stop else { finishHistoryBackfill(completedPass: i >= sessions.count && !stop); return }
            var report = ingestHistoryBackfillReport() ?? HistoryBackfillReport()
            let cpu0 = Self.threadCPUSeconds(), wall0 = Date()
            var read = false
            do {
                try writeDB.transaction { read = try backfillHistory(sessions[i], report: &report) }
                report.sessionsDone += 1
            } catch {
                report.errors += 1
            }
            report.cpuSeconds += Self.threadCPUSeconds() - cpu0
            report.wallSeconds += Date().timeIntervalSince(wall0)
            saveHistoryBackfillReport(report)
            let pause = configuration.pauseBetweenFiles
            if pause > 0 && read {
                DispatchQueue.global(qos: qos).asyncAfter(deadline: .now() + pause) { self.historyBackfillStep(sessions, i + 1) }
            } else {
                historyBackfillStep(sessions, i + 1)
            }
        }
    }

    private func finishHistoryBackfill(completedPass: Bool) {
        var report = ingestHistoryBackfillReport() ?? HistoryBackfillReport()
        if completedPass, historyMeta("history_backfill_pending") != nil {
            try? writeDB.exec("DELETE FROM meta WHERE key = 'history_backfill_pending'")
            report.finishedAt = Date().timeIntervalSince1970
            report.isFinished = true
            saveHistoryBackfillReport(report)
        } else if historyMeta("history_backfill_pending") == nil {
            report.isFinished = true
        }
        lock.lock()
        historyBackfillRunning = false
        historyBackfillStopRequested = false
        let waiters = historyBackfillWaiters
        historyBackfillWaiters.removeAll()
        lock.unlock()
        for w in waiters { w(report) }
    }

    /// 补一个会话。返回是否读过文件。
    private func backfillHistory(_ sid: String, report: inout HistoryBackfillReport) throws -> Bool {
        var read = false
        // 第一条亲手输入
        var needPrompt = false
        try writeDB.prepare("SELECT first_prompt IS NULL FROM sessions WHERE session_id = ?").bind(sid).rows { r in needPrompt = r.int(0) == 1 }
        if needPrompt {
            var offset: Int?
            try writeDB.prepare("""
                SELECT prompt_offset FROM episodes WHERE session_id = ? AND kind IN ('typed', 'queued') ORDER BY idx LIMIT 1
                """).bind(sid).rows { r in offset = r.optInt(0) }
            var path: String?
            try writeDB.prepare("SELECT path FROM files WHERE session_id = ? AND kind = 'main' ORDER BY id LIMIT 1").bind(sid)
                .rows { r in path = r.string(0) }
            if let offset, let path, let line = RecordReader.line(path: path, offset: UInt64(offset)),
               let rec = JSONParser.parse(line), let content = rec["message"]?["content"] {
                read = true
                report.linesRead += 1
                report.bytesRead += UInt64(line.count)
                try writeDB.prepare("UPDATE sessions SET first_prompt = ? WHERE session_id = ? AND first_prompt IS NULL")
                    .bind(FirstPrompt.extract(FileAnalyzer.texts(content)), sid).run()
                report.promptsFilled += 1
            } else if offset != nil {
                report.promptsMissing += 1
            }
        }
        // 改过的文件名：按工具调用那一行的位置读（同一行里的几次调用只读一次）
        var rows: [(file: Int64, tool: Int64, path: String, offset: Int?)] = []
        try writeDB.prepare("""
            SELECT d.file_id, d.tool_use_id, f.path, t.offset FROM edits d JOIN files f ON f.id = d.file_id
            LEFT JOIN tool_calls t ON t.file_id = d.file_id AND t.tool_use_id = d.tool_use_id
            WHERE f.session_id = ? AND d.file_name IS NULL
            """).bind(sid).rows { r in rows.append((r.int64(0), r.int64(1), r.string(2) ?? "", r.optInt(3))) }
        var names: [String: [Int64: String]] = [:]     // "路径\u{1}位置" → 调用 → 文件名
        let update = try writeDB.prepare("UPDATE edits SET file_name = ? WHERE file_id = ? AND tool_use_id = ?")
        for row in rows {
            guard let offset = row.offset else { report.editsMissing += 1; continue }
            let key = row.path + "\u{1}" + String(offset)
            if names[key] == nil {
                var found: [Int64: String] = [:]
                if let line = RecordReader.line(path: row.path, offset: UInt64(offset)), let rec = JSONParser.parse(line) {
                    read = true
                    report.linesRead += 1
                    report.bytesRead += UInt64(line.count)
                    for b in rec["message"]?["content"]?.array ?? [] where b["type"]?.string == "tool_use" {
                        guard let id = b["id"]?.string,
                              let p = b["input"]?["file_path"]?.string ?? b["input"]?["notebook_path"]?.string else { continue }
                        let name = (p as NSString).lastPathComponent
                        if !name.isEmpty { found[Key.id(id)] = name }
                    }
                }
                names[key] = found
            }
            if let name = names[key]?[row.tool] {
                try update.bind(name, row.file, row.tool).run()
                report.editsFilled += 1
            } else {
                report.editsMissing += 1
            }
        }
        return read
    }

    // MARK: 转成汇总时冻结（Retention 调用，只在 ingestQueue 上）

    /// 只有明细才算得出的会话历史数字。
    func frozenHistory(_ sid: String, reader: StoreReader) throws -> FrozenHistory {
        let ef = try reader.editedFiles(sid)
        return FrozenHistory(tools: try reader.toolStats(sid), files: ef.files, editsWithoutName: ef.unnamed,
                             episodes: try reader.episodeActivity([sid])[sid]?.episodes ?? [])
    }

    /// 这个会话在每个窗口打开期间的用量（窗口 ID → 冻结的值）。
    func frozenWindowSessions(_ sid: String, reader: StoreReader, now: Date) throws -> [String: Data] {
        var windows: [(id: String, from: Double, to: Double)] = []
        try reader.db.prepare("""
            SELECT w.id, w.opened_at, w.closed_at FROM window_sessions ws JOIN windows w ON w.id = ws.window_id WHERE ws.session_id = ?
            """).bind(sid).rows { r in
            windows.append((r.string(0) ?? "", r.double(1) - 1, r.optDouble(2) ?? now.timeIntervalSince1970))
        }
        var out: [String: Data] = [:]
        for w in windows {
            let u = try reader.usageAssigned(sessionId: sid, windowId: w.id, from: w.from, to: w.to, now: now.timeIntervalSince1970)
            out[w.id] = try PackedJSON.encode(FrozenWindowSession(main: u.main, subagents: u.sub))
        }
        return out
    }
}
