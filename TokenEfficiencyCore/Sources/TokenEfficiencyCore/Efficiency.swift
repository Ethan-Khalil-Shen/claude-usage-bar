import Foundation

// MARK: - 效率那一行：一次算完全部窗口（2026-11-07，history-ui 第 6 步）
//
// 面板卡片上的效率那一行、详情窗口看整个窗口时的 ①、菜单里今天的有效率都用这里。算法（有效、浪费、携带、各类别之和、可疑数）
// 和 efficiencySummary 原来的一样，但：
// - 每个会话按分析版本缓存一份每轮的精简记录（EpisodeEfficiency），基准变了只用精简记录重算可疑，不整段重新分析；
// - 只有版本变了的会话才重新分析，一个会话一次短读取，不长时间占着只读队列（App 开菜单时主线程会同步取金额）；
// - 窗口的查询有起点也有终点（关掉的窗口算到关掉的时候），共用会话、打开期间又重叠的几个窗口，一轮只算给后打开的那个
//   （和窗口金额、会话历史同一条规则：StoreReader.owner(of:in:)；原来只有起点，停顿点 3 的评审指出）；
// - 返回算的时候的分析版本（全部会话的数据版本 + 窗口表的版本），宿主拿它当缓存键（版本没变，结果就不会变）。

/// 一个查询：一个窗口（或“今天”），哪几个会话、从什么时候到什么时候开始的轮次
public struct EfficiencyQuery: Sendable, Hashable {
    public var id: String
    public var sessionIds: [String]
    /// 从这个时刻前 1 秒起开始的轮次（窗口：打开的时间）
    public var since: Date
    /// 到这个时刻为止开始的轮次（窗口：关掉的时间）；nil = 还开着，不设终点
    public var until: Date?
    /// 是窗口的查询：id 是窗口 ID，共用会话、打开期间又重叠的轮次算给后打开的窗口。“今天”这种不是窗口的查询是 false
    public var isWindow: Bool

    public init(id: String, sessionIds: [String], since: Date, until: Date? = nil, isWindow: Bool = true) {
        self.id = id
        self.sessionIds = sessionIds
        self.since = since
        self.until = until
        self.isWindow = isWindow
    }
}

/// 效率那一行的分析版本：全部会话的数据版本（sessionVersions）和窗口表的版本（窗口开、关、换会话都会变：“算给后打开的窗口”要用）
public struct AnalysisVersions: Sendable, Equatable {
    public var sessions: [String: String]
    public var windows: String

    public init(sessions: [String: String], windows: String) {
        self.sessions = sessions
        self.windows = windows
    }
}

/// 一次算的结果：每个查询的合计（没有轮次的查询不在里面），和算的时候的分析版本
public struct EfficiencyBatch: Sendable, Equatable {
    public var summaries: [String: EfficiencySummary]
    public var versions: AnalysisVersions
}

/// 每轮一条的精简记录：只留效率那一行要加的四个数和判断可疑要用的几样
struct EpisodeEfficiency: Sendable {
    let index: Int
    let start: Double?
    let kind: EpisodeStart
    let analyzed: Double             // 各类别之和（SessionClassifier.total，按类别的固定顺序加）
    let effective: Double
    let waste: Double
    let carry: Double
    let corrected: Bool
    let interrupted: Bool
    let wasteRatio: Double
    let weighted: Double
    let retention: Double?
    /// 各类别的加权（有效、各浪费类别、上下文携带），未分析、死路探索、跨 episode 覆盖（后两样不计入合计）：
    /// 跨会话模式（视图 ④，2026-11-08）只读这份缓存，不用完整的分析
    let byCategory: [WasteCategory: Double]
    let unanalyzed: Double
    let deadEnd: Double
    let overwrittenLater: Double

    init(_ e: EpisodeAnalysis) {
        index = e.metrics.index
        start = e.metrics.startTime?.timeIntervalSince1970
        kind = e.metrics.start
        analyzed = SessionClassifier.total(e.byCategory)
        effective = e.byCategory[.effective] ?? 0
        waste = e.wasteWeighted
        carry = e.carryWeighted
        corrected = e.corrected
        interrupted = e.interrupted
        wasteRatio = e.wasteRatio
        weighted = e.metrics.weighted
        retention = e.retention
        byCategory = e.byCategory
        unanalyzed = e.unanalyzedWeighted
        deadEnd = e.deadEndWeighted
        overwrittenLater = e.overwrittenLaterWeighted
    }
}

/// 一轮算不算这个查询的：开始的时刻在 since − 1 到 until 之间；窗口的查询还要这个时刻落在哪几个窗口里时，算给的是这个窗口
struct EfficiencyMembership {
    let id: String
    let from: Double
    let to: Double?
    /// 窗口的查询：每个会话用过的全部窗口（库里记的，加上这个查询自己的这段：库里可能还没记上）；不是窗口的查询是空的
    let spans: [String: [(id: String, opened: Double, from: Double, to: Double)]]
    let isWindow: Bool

    /// spans：库里记的窗口（还开着的算到“现在”，和窗口历史一样）。查询自己的这段没有终点时不设上限
    init(_ q: EfficiencyQuery, spans all: [String: [(id: String, opened: Double, from: Double, to: Double)]]) {
        id = q.id
        isWindow = q.isWindow
        let opened = q.since.timeIntervalSince1970
        from = opened - 1
        to = q.until?.timeIntervalSince1970
        var spans: [String: [(id: String, opened: Double, from: Double, to: Double)]] = [:]
        if q.isWindow {
            let mine = (id: q.id, opened: opened, from: opened - 1, to: q.until?.timeIntervalSince1970 ?? .infinity)
            for sid in q.sessionIds { spans[sid] = (all[sid] ?? []).filter { $0.id != q.id } + [mine] }
        }
        self.spans = spans
    }

    func includes(session sid: String, start: Double) -> Bool {
        guard start >= from, to.map({ start <= $0 }) ?? true else { return false }
        guard isWindow else { return true }
        return StoreReader.owner(of: start, in: spans[sid] ?? []) == id
    }
}

extension StoreReader {
    /// 窗口表的版本：窗口数、打开时间之和、关掉时间之和，窗口和会话的对应有几条。窗口开、关、换会话（/clear）都会变；
    /// 只更新“最后一次看到”的时间时不变（App 每次刷新都可能写它，变了就白算）
    func windowsVersion() throws -> String {
        var out = ""
        try db.prepare("SELECT COUNT(*), TOTAL(opened_at), TOTAL(COALESCE(closed_at, 0)) FROM windows").bind().rows { r in
            out = "\(r.int(0))|\(r.optDouble(1) ?? 0)|\(r.optDouble(2) ?? 0)"
        }
        try db.prepare("SELECT COUNT(*) FROM window_sessions").bind().rows { r in out += "|\(r.int(0))" }
        return out
    }
}

extension TokenEfficiencyEngine {
    /// 分析版本（两三句 SQL 加读一遍进程登记）。宿主拿它判断效率那一行要不要重算：版本没变，结果就不会变
    public func analysisVersions() -> AnalysisVersions {
        (try? withReader { r in AnalysisVersions(sessions: try sessionVersions(r), windows: try r.windowsVersion()) })
            ?? AnalysisVersions(sessions: [:], windows: "")
    }

    /// 一次算完这些查询（见文件开头）。查询的会话按 ID 排序、轮次按先后加，和原来的 efficiencySummary 逐位相同。
    /// now：库里还开着的窗口算到什么时候（测试用；默认是读取的时刻）
    public func efficiencySummaries(_ queries: [EfficiencyQuery], now: Date? = nil) -> EfficiencyBatch {
        let empty = EfficiencyBatch(summaries: [:], versions: AnalysisVersions(sessions: [:], windows: ""))
        guard let versions = try? withReader({ r in AnalysisVersions(sessions: try sessionVersions(r), windows: try r.windowsVersion()) })
        else { return empty }
        // 版本变了（或第一次）的会话：一个会话一次短读取。可疑的基准要全部会话，查询里的会话还要精简记录
        prefillAnalyses(versions: versions.sessions, wanted: Set(queries.flatMap(\.sessionIds)))
        // 基准和合计：只读缓存（上面都补好了），很快
        let summaries = (try? withReader { reader -> [String: EfficiencySummary] in
            let baseline = try self.baseline(reader: reader, versions: versions.sessions)
            let rules = configuration.analysisRules
            let windowSessions = Array(Set(queries.filter(\.isWindow).flatMap(\.sessionIds)))
            let spans = windowSessions.isEmpty ? [:]
                : try reader.windowSpans(windowSessions, now: now?.timeIntervalSince1970 ?? reader.now)
            var out: [String: EfficiencySummary] = [:]
            for q in queries {
                let member = EfficiencyMembership(q, spans: spans)
                var s = EfficiencySummary(analyzedWeighted: 0, effectiveWeighted: 0, wasteWeighted: 0, carryWeighted: 0,
                                          suspiciousEpisodes: 0, episodes: 0)
                for sid in Set(q.sessionIds).sorted() {
                    guard let c = efficiencyCache[sid], c.version == versions.sessions[sid] else { continue }
                    for e in c.records {
                        guard let start = e.start, member.includes(session: sid, start: start) else { continue }
                        s.episodes += 1
                        s.analyzedWeighted += e.analyzed
                        s.effectiveWeighted += e.effective
                        s.wasteWeighted += e.waste
                        s.carryWeighted += e.carry
                        let reasons = SessionClassifier.suspiciousReasons(
                            start: e.kind, corrected: e.corrected, interrupted: e.interrupted, wasteRatio: e.wasteRatio,
                            weighted: e.weighted, retention: e.retention, baseline: baseline, rules: rules)
                        if !reasons.isEmpty { s.suspiciousEpisodes += 1 }
                    }
                }
                if s.episodes > 0 { out[q.id] = s }
            }
            // 已经不在库里的会话（过了保留期被删掉的）：精简记录也丢掉
            for sid in efficiencyCache.keys where versions.sessions[sid] == nil { efficiencyCache[sid] = nil }
            return out
        }) ?? [:]
        return EfficiencyBatch(summaries: summaries, versions: versions)
    }

    /// 这个查询算进了哪几轮：会话 → 轮次的编号（和 efficiencySummaries 同一个规则）。详情窗口看整个窗口时，① 只加这几轮
    public func efficiencyEpisodes(_ q: EfficiencyQuery, now: Date? = nil) -> [String: Set<Int>] {
        guard let versions = try? withReader({ try sessionVersions($0) }) else { return [:] }
        prefillAnalyses(versions: versions, wanted: Set(q.sessionIds))
        return (try? withReader { reader -> [String: Set<Int>] in
            let spans = q.isWindow ? try reader.windowSpans(Array(Set(q.sessionIds)), now: now?.timeIntervalSince1970 ?? reader.now) : [:]
            let member = EfficiencyMembership(q, spans: spans)
            var out: [String: Set<Int>] = [:]
            for sid in Set(q.sessionIds) {
                guard let c = efficiencyCache[sid], c.version == versions[sid] else { continue }
                out[sid] = Set(c.records.filter { e in e.start.map { member.includes(session: sid, start: $0) } ?? false }.map(\.index))
            }
            return out
        }) ?? [:]
    }

    /// cachedAnalysis 命中时不会补精简记录（比如精简记录是这个功能加上之前就缓存的分析）：缺了就从缓存的分析补上
    func cachedAnalysisRefreshingRecords(_ sid: String, reader: StoreReader, versions: [String: String]) throws -> SessionAnalysis? {
        guard let a = try cachedAnalysis(sid, reader: reader, versions: versions), let v = versions[sid] else { return nil }
        if efficiencyCache[sid]?.version != v { efficiencyCache[sid] = (v, a.episodes.map(EpisodeEfficiency.init), Self.unattributed(a)) }
        return a
    }
}
