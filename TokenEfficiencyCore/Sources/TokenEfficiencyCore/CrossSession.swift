import Foundation

// MARK: - 跨会话模式（视图 ④，开发说明“界面”④；2026-11-08 第 5 阶段）
//
// 近 30 天（今天和前 29 天，按宿主给的日历分天）开始的轮次：每天各类别的加权、轮次数、会话数；每个会话 30 天里的合计；
// 没归到轮次的加权（单列，不进按天的图）；会话记录里现在的引擎还不认识的记录类型。只读效率那一行的每轮精简记录
// （EpisodeEfficiency）。缓存里没有、版本变了的，只补近 30 天有活动的这些会话（prefillRecords，一个会话一次短读取）：
// 不算可疑的基准、不碰更早的会话（2026-11-09 第 5 步评审中 1：原来用 prefillAnalyses，缓存冷时把库里全部会话——明细留 90 天——
// 都分析一遍，冷启动的耗时随整个库变大）。

public struct CrossSessionDay: Sendable, Equatable {
    /// 那天 0 点
    public var start: Date
    /// 有效、各浪费类别、上下文携带的加权（和 ① 同一套类别）
    public var byCategory: [WasteCategory: Double] = [:]
    public var unanalyzed = 0.0
    /// 不计入合计的两类（和 ① 一样单列）
    public var deadEnd = 0.0
    public var overwrittenLater = 0.0
    public var episodes = 0
    public var sessions: Set<String> = []

    public init(start: Date) { self.start = start }

    /// 各类别之和（有效率、浪费占比的分母，和 ① 一样）
    public var analyzed: Double { SessionClassifier.total(byCategory) }
    public var waste: Double { SessionClassifier.total(byCategory) { $0.isWaste } }
}

public struct CrossSessionSession: Sendable, Equatable {
    public var id: String
    public var title: String?
    /// 工作目录（没有就用项目目录），完整路径
    public var project: String
    public var weighted = 0.0
    public var analyzed = 0.0
    public var waste = 0.0
    public var episodes = 0
    /// 每天开始了几轮（点某天的柱子时按它筛）
    public var episodesByDay: [Date: Int] = [:]

    public init(id: String, title: String?, project: String) {
        self.id = id
        self.title = title
        self.project = project
    }

    public var wasteRatio: Double? { analyzed > 0 ? waste / analyzed : nil }
}

public struct CrossSessionData: Sendable, Equatable {
    public var days: [CrossSessionDay]
    /// 30 天里有轮次的会话（按加权从大到小）
    public var sessions: [CrossSessionSession]
    /// 这些会话没归到轮次的加权（会话级，不分天）
    public var unattributed: Double
    /// 现在的引擎不认识的记录类型 → 条数（这些会话的文件里）；按会话的在 unknownBySession
    public var unknownTypes: [String: Int]
    public var unknownBySession: [String: [String: Int]]

    public init(days: [CrossSessionDay], sessions: [CrossSessionSession], unattributed: Double, unknownTypes: [String: Int],
                unknownBySession: [String: [String: Int]]) {
        self.days = days
        self.sessions = sessions
        self.unattributed = unattributed
        self.unknownTypes = unknownTypes
        self.unknownBySession = unknownBySession
    }

    /// 近 days 天每天的起点（今天和前 days − 1 天），从早到晚。从今天中午往前推几天、再取那天的起点：
    /// 0 点切夏令时的时区（开罗、圣地亚哥）那天从 1 点开始，往前推时其余几天照样从 0 点开始（2026-11-09 第 5 步评审轻 1：
    /// 原来从今天 0 点往前推，切换那天以后的起点都成了 1 点）
    public static func dayStarts(days: Int, now: Date, calendar: Calendar) -> [Date] {
        let n = max(1, days)
        let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: now) ?? now
        return (0..<n).map { k in calendar.startOfDay(for: calendar.date(byAdding: .day, value: -(n - 1 - k), to: noon) ?? noon) }
    }

    /// 某天（它的起点）的下一天的起点，和 dayStarts 同一个算法
    public static func nextDayStart(after day: Date, calendar: Calendar) -> Date {
        let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: day) ?? day.addingTimeInterval(12 * 3600)
        return calendar.startOfDay(for: calendar.date(byAdding: .day, value: 1, to: noon) ?? noon.addingTimeInterval(86_400))
    }
}

extension TokenEfficiencyEngine {
    /// 一个会话没归到任何一轮的加权（子 agent 的文件找不到父调用时）：会话的加权减去各轮之和，不会小于 0
    static func unattributed(_ a: SessionAnalysis) -> Double {
        max(0, a.weighted - a.episodes.reduce(0) { $0 + $1.metrics.weighted })
    }

    /// 近 days 天（今天和前 days − 1 天）开始的轮次的汇总（见文件开头）。project：只看这个项目（会话的工作目录，没有就用项目目录，
    /// 完整路径）的会话；nil = 全部。后台调用：第一次要把这些会话分析一遍
    public func crossSessionSummary(days: Int = 30, now: Date = Date(), calendar: Calendar = .current,
                                    project: String? = nil) -> CrossSessionData {
        let starts = CrossSessionData.dayStarts(days: days, now: now, calendar: calendar)
        guard let first = starts.first, let today = starts.last else {
            return CrossSessionData(days: [], sessions: [], unattributed: 0, unknownTypes: [:], unknownBySession: [:])
        }
        let end = CrossSessionData.nextDayStart(after: today, calendar: calendar)
        let bounds = starts.map(\.timeIntervalSince1970) + [end.timeIntervalSince1970]
        let heads = (try? withReader { try $0.crossSessionHeads(since: first.timeIntervalSince1970) }) ?? []
        let candidates = heads.filter { h in project.map { h.project == $0 } ?? true }
        let wanted = Set(candidates.map(\.id))
        guard let versions = try? withReader({ try sessionVersions($0) }) else {
            return CrossSessionData(days: starts.map { CrossSessionDay(start: $0) }, sessions: [], unattributed: 0, unknownTypes: [:],
                                    unknownBySession: [:])
        }
        prefillRecords(versions: versions, wanted: wanted)
        var dayList = starts.map { CrossSessionDay(start: $0) }
        var sessionList: [CrossSessionSession] = []
        var unattributed = 0.0
        // 缓存只在只读队列上碰
        withReader { _ in
            for s in candidates.sorted(by: { $0.id < $1.id }) {
                // 缓存在就用：取版本到这里之间，面板的效率那一行可能已经换上了更新的版本（评审的可选项）
                guard let c = efficiencyCache[s.id] else { continue }
                var item = CrossSessionSession(id: s.id, title: s.title, project: s.project)
                for e in c.records {
                    guard let t = e.start, t >= bounds[0], t < bounds[bounds.count - 1] else { continue }
                    var i = 0
                    while i + 1 < bounds.count - 1 && t >= bounds[i + 1] { i += 1 }
                    dayList[i].byCategory.merge(e.byCategory, uniquingKeysWith: +)
                    dayList[i].unanalyzed += e.unanalyzed
                    dayList[i].deadEnd += e.deadEnd
                    dayList[i].overwrittenLater += e.overwrittenLater
                    dayList[i].episodes += 1
                    dayList[i].sessions.insert(s.id)
                    item.weighted += e.weighted
                    item.analyzed += e.analyzed
                    item.waste += e.waste
                    item.episodes += 1
                    item.episodesByDay[starts[i], default: 0] += 1
                }
                if item.episodes > 0 {
                    sessionList.append(item)
                    unattributed += c.unattributed
                }
            }
        }
        sessionList.sort { $0.weighted != $1.weighted ? $0.weighted > $1.weighted : $0.id < $1.id }
        let unknown = unknownRecordTypes(sessionIds: sessionList.map(\.id))
        var total: [String: Int] = [:]
        for (_, types) in unknown { total.merge(types, uniquingKeysWith: +) }
        return CrossSessionData(days: dayList, sessions: sessionList, unattributed: unattributed, unknownTypes: total,
                                unknownBySession: unknown)
    }

    /// ④ 用：只给 wanted 的会话补精简记录（第一次、版本变了的），不算可疑的基准、不分析别的会话（见文件开头）。
    /// 一个会话一次短读取，不长时间占着只读队列
    func prefillRecords(versions: [String: String], wanted: Set<String>) {
        let stale = withReader { _ -> [String] in
            wanted.sorted().filter { sid in versions[sid] != nil && efficiencyCache[sid]?.version != versions[sid] }
        }
        for sid in stale {
            _ = try? withReader { reader in try cachedAnalysisRefreshingRecords(sid, reader: reader, versions: versions) }
        }
    }

    /// 这些会话的文件里，现在的引擎还不认识的记录类型 → 条数（按会话）。以前记下、后来认识了的类型不算
    public func unknownRecordTypes(sessionIds: [String]) -> [String: [String: Int]] {
        guard !sessionIds.isEmpty else { return [:] }
        var out: [String: [String: Int]] = [:]
        let known = FileAnalyzer.knownRecordTypes
        _ = try? withReader { reader in
            let list = sessionIds.sorted()
            let marks = Array(repeating: "?", count: list.count).joined(separator: ", ")
            try reader.db.prepare("""
                SELECT f.session_id, u.type, SUM(u.count) FROM unknown_record_types u JOIN files f ON f.id = u.file_id
                WHERE f.session_id IN (\(marks)) GROUP BY f.session_id, u.type
                """).bind(array: list.map { $0 as Any? }).rows { r in
                guard let sid = r.string(0), let type = r.string(1), !known.contains(type) else { return }
                out[sid, default: [:]][type] = r.int(2)
            }
        }
        return out
    }
}

extension StoreReader {
    /// ④ 用的会话：最后活动在 since 以后的（标题、项目 = 工作目录，没有就用项目目录）。只读 sessions 表（2026-11-09）：
    /// 原来用 sessions(activeSince:)，它把整个库的回复、请求都汇总一遍，模拟的 90 天的库上每次零点几秒，④ 每 30 秒重取一次都要花；
    /// ④ 只用这几个字段。最后活动、排除的工作目录和 sessions() 一样（转成汇总的会话那一行还在，字段不变）
    func crossSessionHeads(since: Double) throws -> [(id: String, title: String?, project: String)] {
        var out: [(id: String, title: String?, project: String)] = []
        try db.prepare("SELECT session_id, project_dir, cwd, title FROM sessions WHERE last_ts >= ?").bind(since).rows { r in
            guard let sid = r.string(0) else { return }
            let cwd = r.string(2)
            if let cwd, excludedCwdPrefixes.contains(where: { cwd.hasPrefix($0) }) { return }
            out.append((sid, r.string(3), cwd ?? r.string(1) ?? ""))
        }
        return out
    }
}
