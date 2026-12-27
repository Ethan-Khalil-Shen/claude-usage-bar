// DetailWindow.swift：详情窗口（history-ui 第 3、4 步，2026-11-07）——一个会话或一个窗口的 ⓪ 概要、① 总览、② 时间线、
// ③ Prompt 检查器（没有评审按钮）。
// - 整个 App 只开一个：再打开时换内容、提到最前；打开时先激活 App（仍然没有 Dock 图标）；关掉就释放，什么都不剩。
// - 数据在后台队列上从引擎取，取完回主线程画。开着时订阅引擎：有新数据最多每 30 秒重取一次；关掉就退订。
// - 效率分析（①②③）只用加权、不显示美元；估算的数标“估算”，纠正、可疑标“规则判断，尚未评估”。
// - 这台机器的 Command Line Tools 没有 SwiftUI 的宏插件：不用 @State，状态都放在 @Observable 的类里，控件用 Binding(get:set:)。

import AppKit
import Observation
import Charts
import SwiftUI
import TokenEfficiencyCore

// MARK: - 打开的对象

/// 详情窗口打开的对象：一个会话，或者会话历史里的一个窗口（窗口 ID 是“进程号-登记毫秒”，打开时间用来向引擎查这一个窗口）
enum DetailTarget: Equatable, Sendable {
    case session(String)
    case window(id: String, openedAt: Date)
}

/// 窗口有多个会话时看哪一部分：整个窗口（① 只算窗口打开以后开始的轮次，和卡片上效率那一行同一个算法），或其中一个会话
enum DetailScope: Hashable, Sendable {
    case whole
    case session(String)
}

enum DetailTab: Int, CaseIterable, Sendable {
    case digest, overview, timeline, inspector, crossSession
    var title: String {
        switch self {
        case .digest: return "⓪ 概要"
        case .overview: return "① 总览"
        case .timeline: return "② 时间线"
        case .inspector: return "③ Prompt 检查器"
        case .crossSession: return "④ 跨会话"
        }
    }
}

// MARK: - 数据

/// token 的四项（输入、输出、缓存写入、缓存读取）：原始的数和按各模型的权重算出的加权数（口径切换用）
struct DetailTokens: Sendable, Equatable {
    var input = 0, output = 0, cacheWrite = 0, cacheRead = 0
    var weightedInput = 0.0, weightedOutput = 0.0, weightedCacheWrite = 0.0, weightedCacheRead = 0.0

    var raw: Int { input + output + cacheWrite + cacheRead }
    var weighted: Double { weightedInput + weightedCacheWrite + weightedCacheRead + weightedOutput }
    var cacheReadShare: Double { raw > 0 ? Double(cacheRead) / Double(raw) : 0 }

    init() {}
    /// 按模型名的顺序加（和引擎 WeightTable.weighted 一样），同一份数据每次算出来逐位相同
    init(_ byModel: [String: TokenUsage], weights: WeightTable) {
        for model in byModel.keys.sorted() {
            guard let u = byModel[model] else { continue }
            let w = weights.weights(for: model)
            input += u.input
            output += u.output
            cacheWrite += u.cacheWrite
            cacheRead += u.cacheRead
            weightedInput += Double(u.input) * w.input
            weightedOutput += Double(u.output) * w.output
            weightedCacheWrite += Double(u.cacheWrite5m) * w.cacheWrite5m + Double(u.cacheWrite1h) * w.cacheWrite1h
            weightedCacheRead += Double(u.cacheRead) * w.cacheRead
        }
    }
}

/// 一个模型用了多少：按加权 token 排，占比是占这些模型合计的比例
struct DetailModelShare: Sendable, Equatable {
    let model: String
    let weighted: Double
    let share: Double

    static func list(_ byModel: [String: TokenUsage], weights: WeightTable) -> [DetailModelShare] {
        let values = byModel.keys.sorted().map { ($0, byModel[$0]!.weighted(weights.weights(for: $0))) }
        let total = values.reduce(0) { $0 + $1.1 }
        return values.filter { $0.1 > 0 }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
            .map { DetailModelShare(model: $0.0, weighted: $0.1, share: total > 0 ? $0.1 / total : 0) }
    }
}

/// 窗口里的一个会话（会话选择器和 ⓪ 的会话列表用）
struct DetailSessionItem: Sendable, Equatable {
    let id: String
    let title: String
    let firstPrompt: String?
    let firstSeen: Date?
    let lastSeen: Date?
    let weighted: Double         // 这个会话在窗口打开期间的加权 token
}

/// ① 总览的数字。会话：就是引擎这个会话的分析（和 tecli report 第一节一样）；整个窗口：窗口打开以后开始的轮次合在一起
struct DetailOverview: Sendable {
    let scopeNote: String
    let weighted: Double                         // 各类别 + 未分析
    let byCategory: [WasteCategory: Double]
    let judgmentCounts: [WasteCategory: Int]
    let unanalyzedWeighted: Double
    let unanalyzedReplies: Int
    let deadEnd: (count: Int, weighted: Double)
    let overwrittenLater: (count: Int, weighted: Double)
    let offRecordTokens: Int
    let estimateNotes: [(note: String, count: Int)]
    let topRequests: [RequestWaste]
    let episodes: Int
    let suspiciousEpisodes: Int
    let correctedEpisodes: Int
    let interruptedEpisodes: Int
    let baseline: SuspicionBaseline?
    let isRollup: Bool
    /// 这些轮次里每一类的判定（点类别时显示依据）；只剩汇总的会话没有
    let judgments: [WasteJudgment]
    /// 做了浪费分类的部分（有效 + 浪费 + 上下文携带）和其中三段。会话：引擎分析的合计；整个窗口：和引擎 efficiencySummary
    /// 同一个加法顺序（会话按 ID、轮次按先后，一轮一轮加），数字逐位相同
    let analyzedWeighted: Double
    let effectiveWeighted: Double
    let wasteWeighted: Double
    let carryWeighted: Double

    var wasteRatio: Double { analyzedWeighted > 0 ? wasteWeighted / analyzedWeighted : 0 }
    /// 有效率：有效 ÷ 各类别之和（和卡片上效率那一行、引擎 efficiencySummary 一样）
    var effectiveRatio: Double? { analyzedWeighted > 0 ? effectiveWeighted / analyzedWeighted : nil }
}

/// 和引擎 SessionClassifier.total 一样的加法（按 WasteCategory.allCases 的固定顺序加，结果逐位相同）
enum SessionClassifierTotals {
    static func total(_ d: [WasteCategory: Double], where include: (WasteCategory) -> Bool = { _ in true }) -> Double {
        WasteCategory.allCases.reduce(0) { include($1) ? $0 + (d[$1] ?? 0) : $0 }
    }
}

/// 详情窗口一次要显示的全部数字（后台取好，主线程只画）
struct DetailData: Sendable {
    let target: DetailTarget
    let scope: DetailScope
    let sessions: [DetailSessionItem]            // 打开的是窗口时：窗口里的会话（按先后）
    let title: String
    let path: String?
    let models: [DetailModelShare]
    let totalDuration: TimeInterval?
    let activeSeconds: Double?
    let tokens: DetailTokens
    let subagents: Int?
    let episodes: Int?
    let compacts: Int?
    /// 选中的是一个会话时才有（⓪ 的“做了什么”）
    let digest: SessionDigest?
    let summaries: [GeneratedSummary]
    /// 选中的是一个会话时：这个会话的评审（第 4 阶段；同一轮可能有几条，显示最新的），评审过的那几轮的 prompt 全文（“原文与改写”）
    let reviews: [PromptReview]
    let reviewPrompts: [Int: String]
    /// 选中的是一个会话时：这个会话的记录里现在的引擎还不认识的类型 → 条数（2026-11-08 第 5 阶段）
    let unknownTypes: [String: Int]
    let overview: DetailOverview?
    /// 整个窗口时：引擎 efficiencySummary 给的合计（和卡片上效率那一行同一个调用），自检拿它和 overview 对
    let efficiency: EfficiencySummary?
    let isRollup: Bool
    let filesGone: Bool                          // 会话文件已经被 Claude Code 清理（30 天）
    let loadedAt: Date
    let loadSeconds: Double
    /// 选中的是一个会话时（②③ 用）：引擎的分析、每轮 prompt 的前 60 字（现读会话文件）、compact 的时刻、时间线
    let analysis: SessionAnalysis?
    let previews: [Int: String]
    let timeline: DetailTimeline?
}

// MARK: - ② 时间线的数据

/// 时间线上的竖线
enum TimelineMarkKind: String, Sendable, CaseIterable {
    case prompt, correction, interrupt, compact, cacheRebuild
    var title: String {
        switch self {
        case .prompt: return "你的 prompt"
        case .correction: return "纠正"
        case .interrupt: return "中断"
        case .compact: return "compact"
        case .cacheRebuild: return "缓存重建"
        }
    }
    var color: Color {
        switch self {
        case .prompt: return Color.secondary
        case .correction: return Color(nsColor: .systemRed)
        case .interrupt: return Color(nsColor: .systemOrange)
        case .compact: return Color(nsColor: .systemBlue)
        case .cacheRebuild: return Color(nsColor: .systemTeal)
        }
    }
}

struct TimelineSegment: Identifiable, Sendable {
    let id: Int
    let x: Int                       // 请求序号（从 1 数，主线程和子 agent 按时间排在一起）；只剩汇总时是轮次
    let category: WasteCategory
    let value: Double
}

struct TimelineMark: Identifiable, Sendable {
    let id: Int
    let x: Int
    let kind: TimelineMarkKind
    let episode: Int?
}

/// 时间线：按请求画（明细还在），或按轮次画（只剩汇总）
struct DetailTimeline: Sendable {
    let byEpisode: Bool
    let count: Int                   // 横轴上有几根（请求数或轮次数）
    let segments: [TimelineSegment]
    let marks: [TimelineMark]
    let requests: [RequestParts]     // 按请求画时，第 x 根是 requests[x - 1]

    /// 柱子从下往上的顺序：有效、各类浪费、上下文携带
    static let stackOrder: [WasteCategory] = [.effective] + WasteCategory.allCases.filter(\.isWaste) + [.contextCarry]

    /// 点 prompt 竖线：离点的位置多远以内算点中（屏幕上的点数，和柱子多宽无关）
    static let tapTolerance: CGFloat = 5

    /// 点在 tapX（图里的横坐标，pt）时点中的是哪条 prompt 竖线：tapTolerance 以内最近的那条；都太远是 nil。
    /// positions 是每条 prompt 竖线和它在图里的横坐标
    static func promptMark(near tapX: CGFloat, positions: [(mark: TimelineMark, x: CGFloat)]) -> TimelineMark? {
        positions.filter { abs($0.x - tapX) <= tapTolerance }.min { abs($0.x - tapX) < abs($1.x - tapX) }?.mark
    }

    static func make(_ a: SessionAnalysis, compacts: [Date]) -> DetailTimeline {
        var segments: [TimelineSegment] = []
        var marks: [TimelineMark] = []
        func mark(_ x: Int, _ kind: TimelineMarkKind, _ episode: Int? = nil) {
            marks.append(TimelineMark(id: marks.count, x: x, kind: kind, episode: episode))
        }
        guard let parts = a.requestParts, !a.isRollup else {
            // 只剩汇总：每轮一根柱子，按类别堆起来；竖线只剩轮次开始和纠正
            for (i, e) in a.episodes.enumerated() {
                for c in stackOrder { if let v = e.byCategory[c], v > 0 { segments.append(TimelineSegment(id: segments.count, x: i + 1, category: c, value: v)) } }
                mark(i + 1, .prompt, e.metrics.index)
            }
            let position = Dictionary(uniqueKeysWithValues: a.episodes.enumerated().map { ($0.element.metrics.index, $0.offset + 1) })
            for c in a.corrections { if let x = position[c.correctingEpisode] { mark(x, .correction, c.correctingEpisode) } }
            return DetailTimeline(byEpisode: true, count: a.episodes.count, segments: segments, marks: marks, requests: [])
        }
        var firstOfEpisode: [Int: Int] = [:]
        for (i, r) in parts.enumerated() {
            let x = i + 1
            for c in stackOrder { if let v = r.parts[c], v > 0 { segments.append(TimelineSegment(id: segments.count, x: x, category: c, value: v)) } }
            if let e = r.episodeIndex, r.agentId == nil, firstOfEpisode[e] == nil { firstOfEpisode[e] = x }
            if r.status == .interrupted { mark(x, .interrupt) }
            if (r.parts[.cacheRebuild] ?? 0) > 0 { mark(x, .cacheRebuild) }
        }
        for e in a.episodes where e.metrics.start != .preamble {
            if let x = firstOfEpisode[e.metrics.index] { mark(x, .prompt, e.metrics.index) }
        }
        for c in a.corrections { if let x = firstOfEpisode[c.correctingEpisode] { mark(x, .correction, c.correctingEpisode) } }
        for t in compacts {
            if let i = parts.firstIndex(where: { ($0.timestamp ?? .distantPast) >= t }) { mark(i + 1, .compact) }
        }
        return DetailTimeline(byEpisode: false, count: parts.count, segments: segments, marks: marks, requests: parts)
    }
}

// MARK: - 从引擎取数（后台线程）

enum DetailLoader {
    /// 标题：和卡片同一个规则（自己起的名字 > Claude Code 的标题 > 文件夹名）
    static func windowTitle(name: String?, nameSource: String?, aiTitle: String?, cwd: String?) -> String {
        if let name, nameSource == nil || nameSource == "hook" { return name }
        if let aiTitle, !aiTitle.isEmpty { return aiTitle }
        if let name, nameSource == "auto" { return name }
        return folderName(cwd)
    }

    /// 工作目录的最后一级；主目录显示 ~；没有就是 Claude Code（和卡片一样）
    static func folderName(_ cwd: String?) -> String {
        guard let cwd, !cwd.isEmpty else { return "Claude Code" }
        let short = (cwd as NSString).abbreviatingWithTildeInPath
        return short == "~" ? "~" : (short as NSString).lastPathComponent
    }

    static func load(engine: TokenEfficiencyEngine, target: DetailTarget, scope requested: DetailScope?,
                     now: Date = Date()) -> DetailData? {
        let started = Date()
        let weights = engine.configuration.weights
        switch target {
        case .session(let sid):
            guard let s = engine.session(id: sid) else { return nil }
            return sessionData(engine: engine, summary: s, target: target, scope: .session(sid), sessions: [],
                               weights: weights, now: now, started: started)
        case .window(let id, let openedAt):
            guard let w = engine.windowHistory(from: openedAt, to: openedAt.addingTimeInterval(1), now: now)
                .first(where: { $0.id == id }) else { return nil }
            let items = w.sessions.map { s in
                DetailSessionItem(id: s.sessionId, title: s.title ?? s.firstPrompt ?? String(s.sessionId.prefix(8)),
                                  firstPrompt: s.firstPrompt, firstSeen: s.firstSeen, lastSeen: s.lastSeen, weighted: s.weighted)
            }
            // 默认看整个窗口（窗口打开以后的轮次，和卡片上效率那一行一样）；只有一个会话也一样，
            // 因为 /resume 回来的旧会话里，窗口打开以前的轮次不算这个窗口的
            var scope = requested ?? .whole
            if case .session(let sid) = scope, !items.contains(where: { $0.id == sid }) { scope = .whole }
            // 选了其中一个会话：标题用这个会话自己的（和直接打开这个会话一样）。原来用窗口的标题，
            // 选的不是最后一个会话时就对不上（停顿点 3 的评审指出）
            if case .session(let sid) = scope, let s = engine.session(id: sid) {
                return sessionData(engine: engine, summary: s, target: target, scope: scope, sessions: items,
                                   weights: weights, now: now, started: started)
            }
            // 整个窗口：窗口打开到关掉（还开着就到现在）之间开始的轮次，共用会话、时间又重叠的算给后打开的窗口
            // （和卡片上效率那一行、窗口金额、会话历史同一条规则；原来只有起点，停顿点 3 的评审指出）
            let query = efficiencyQuery(w)
            let analyses = items.compactMap { engine.analysis(sessionId: $0.id) }
            let overview = windowOverview(analyses, included: engine.efficiencyEpisodes(query), sessions: items.count)
            let efficiency = engine.efficiencySummaries([query]).summaries[w.id]
            return DetailData(
                target: target, scope: .whole, sessions: items,
                title: windowTitle(name: w.name, nameSource: w.nameSource, aiTitle: w.title, cwd: w.cwd), path: w.cwd,
                models: DetailModelShare.list(w.usageByModel, weights: weights), totalDuration: w.duration,
                activeSeconds: w.activeSeconds, tokens: DetailTokens(w.usageByModel, weights: weights), subagents: nil,
                episodes: overview.episodes, compacts: nil, digest: nil, summaries: [], reviews: [], reviewPrompts: [:], unknownTypes: [:],
                overview: overview,
                efficiency: efficiency, isRollup: w.sessions.contains { $0.isRollup }, filesGone: false,
                loadedAt: now, loadSeconds: Date().timeIntervalSince(started), analysis: nil, previews: [:], timeline: nil)
        }
    }

    private static func sessionData(engine: TokenEfficiencyEngine, summary s: SessionSummary, target: DetailTarget,
                                    scope: DetailScope, sessions: [DetailSessionItem], weights: WeightTable, now: Date,
                                    started: Date) -> DetailData {
        let sid = s.sessionId
        let digest = engine.sessionDigest(sessionId: sid)
        let analysis = engine.analysis(sessionId: sid)
        var byModel = s.mainUsageByModel
        byModel.merge(s.subagents.usageByModel, uniquingKeysWith: +)
        let duration: TimeInterval? = {
            guard let a = s.firstActivity, let b = s.lastActivity else { return nil }
            return max(0, b.timeIntervalSince(a))
        }()
        let isRollup = analysis?.isRollup ?? digest?.isRollup ?? false
        // ③ 每轮 prompt 的前 60 字：现读会话文件（库里只存第一条的开头）；读不到的轮次没有
        let previews = isRollup ? [:] : engine.promptPreviews(sessionId: sid, maxCharacters: 60)
        let timeline = analysis.map { DetailTimeline.make($0, compacts: engine.compactTimes(sessionId: sid)) }
        let reviews = engine.reviews(sessionId: sid)
        let reviewPrompts = isRollup ? [:] : engine.reviewPrompts(sessionId: sid, episodeIndices: Set(reviews.map(\.episode).filter { $0 >= 0 }))
        return DetailData(
            target: target, scope: scope, sessions: sessions,
            title: s.title ?? folderName(s.cwd), path: s.cwd ?? s.projectDirectory,
            models: DetailModelShare.list(byModel, weights: weights), totalDuration: duration,
            activeSeconds: digest?.activeSeconds, tokens: DetailTokens(byModel, weights: weights),
            subagents: s.subagents.count, episodes: s.episodes, compacts: s.compacts, digest: digest,
            summaries: engine.summaries(sessionId: sid), reviews: reviews, reviewPrompts: reviewPrompts,
            unknownTypes: engine.unknownRecordTypes(sessionIds: [sid])[sid] ?? [:], overview: analysis.map(sessionOverview),
            efficiency: nil, isRollup: isRollup, filesGone: !isRollup && sessionFileMissing(engine: engine, sid: sid),
            loadedAt: now, loadSeconds: Date().timeIntervalSince(started), analysis: analysis, previews: previews,
            timeline: timeline)
    }

    /// 会话文件还在不在（不在了就读不到 prompt 原文；只剩汇总的会话另说）。用引擎的第一条 prompt 预览来试：
    /// 有 prompt 的会话读不出来就当作文件已被清理
    private static func sessionFileMissing(engine: TokenEfficiencyEngine, sid: String) -> Bool {
        guard let first = engine.episodes(sessionId: sid).first(where: { $0.start == .typed }) else { return false }
        return engine.promptPreview(sessionId: sid, episodeIndex: first.index, maxCharacters: 1) == nil
    }

    /// 一个会话的 ①：就是引擎的分析（数字和 tecli report 第一节一样）
    static func sessionOverview(_ a: SessionAnalysis) -> DetailOverview {
        let later = a.judgments.filter { $0.category == .overwrittenLater }
        let dead = a.judgments.filter { $0.category == .deadEnd }
        let notes = Dictionary(grouping: a.judgments.compactMap(\.estimateNote), by: { $0 }).mapValues(\.count)
        return DetailOverview(
            scopeNote: a.isRollup ? "整个会话（只剩汇总）" : "整个会话",
            weighted: a.weighted, byCategory: a.byCategory, judgmentCounts: a.judgmentCounts,
            unanalyzedWeighted: a.unanalyzedWeighted, unanalyzedReplies: a.unanalyzedReplies,
            deadEnd: (dead.count, dead.reduce(0) { $0 + $1.weighted }),
            overwrittenLater: (later.count, later.reduce(0) { $0 + $1.weighted }),
            offRecordTokens: a.offRecordTokens,
            estimateNotes: notes.sorted { $0.key < $1.key }.map { ($0.key, $0.value) },
            topRequests: a.topRequests, episodes: a.episodes.count, suspiciousEpisodes: a.suspiciousEpisodes,
            correctedEpisodes: a.episodes.filter(\.corrected).count, interruptedEpisodes: a.episodes.filter(\.interrupted).count,
            baseline: a.baseline, isRollup: a.isRollup, judgments: a.judgments,
            analyzedWeighted: a.analyzedWeighted, effectiveWeighted: a.byCategory[.effective] ?? 0,
            wasteWeighted: a.wasteWeighted, carryWeighted: a.byCategory[.contextCarry] ?? 0)
    }

    /// 窗口的效率查询（卡片上效率那一行同一个）：打开到关掉，算给后打开的窗口
    static func efficiencyQuery(_ w: WindowHistoryEntry) -> EfficiencyQuery {
        EfficiencyQuery(id: w.id, sessionIds: w.sessions.map(\.sessionId), since: w.openedAt, until: w.closedAt)
    }

    /// 整个窗口的 ①：引擎说算进这个窗口的那几轮（included：会话 → 轮次编号，efficiencyEpisodes）合在一起。
    /// 会话按 ID 排序、轮次按先后加，和引擎同一个顺序，所以有效、浪费、携带、可疑数和 efficiencySummaries 逐位相同（自检核对）
    static func windowOverview(_ analyses: [SessionAnalysis], included: [String: Set<Int>], sessions: Int) -> DetailOverview {
        var byCategory: [WasteCategory: Double] = [:]
        var counts: [WasteCategory: Int] = [:]
        var unanalyzed = 0.0, offRecord = 0, episodes = 0, suspicious = 0, corrected = 0, interrupted = 0
        var analyzed = 0.0, effective = 0.0, waste = 0.0, carry = 0.0
        var judgments: [WasteJudgment] = []
        var top: [RequestWaste] = []
        var rollup = false
        var baseline: SuspicionBaseline?
        for a in analyses.sorted(by: { $0.sessionId < $1.sessionId }) {
            baseline = baseline ?? a.baseline
            rollup = rollup || a.isRollup
            let included = included[a.sessionId] ?? []
            for e in a.episodes {
                guard included.contains(e.metrics.index) else { continue }
                episodes += 1
                for c in WasteCategory.allCases { if let v = e.byCategory[c] { byCategory[c, default: 0] += v } }
                unanalyzed += e.unanalyzedWeighted
                offRecord += e.offRecordTokens
                analyzed += SessionClassifierTotals.total(e.byCategory)       // 这四个和引擎 efficiencySummary 一模一样地加
                effective += e.byCategory[.effective] ?? 0
                waste += e.wasteWeighted
                carry += e.carryWeighted
                if e.suspicious { suspicious += 1 }
                if e.corrected { corrected += 1 }
                if e.interrupted { interrupted += 1 }
            }
            let mine = a.judgments.filter { $0.episodeIndex.map(included.contains) ?? false }
            for j in mine { counts[j.category, default: 0] += 1 }
            judgments += mine
            // 从这个会话有浪费的全部请求里挑（以前存进库的分析没有全部的，只好用它的前 3 个）
            top += (a.wasteRequests ?? a.topRequests).filter { $0.episodeIndex.map(included.contains) ?? false }
        }
        let later = judgments.filter { $0.category == .overwrittenLater }
        let dead = judgments.filter { $0.category == .deadEnd }
        let notes = Dictionary(grouping: judgments.compactMap(\.estimateNote), by: { $0 }).mapValues(\.count)
        let sum = SessionClassifierTotals.total(byCategory)
        return DetailOverview(
            scopeNote: "整个窗口：\(sessions) 个会话里，窗口开着时开始的 \(episodes) 轮" + (rollup ? "（有的只剩汇总）" : ""),
            weighted: sum + unanalyzed, byCategory: byCategory, judgmentCounts: counts, unanalyzedWeighted: unanalyzed,
            unanalyzedReplies: 0, deadEnd: (dead.count, dead.reduce(0) { $0 + $1.weighted }),
            overwrittenLater: (later.count, later.reduce(0) { $0 + $1.weighted }), offRecordTokens: offRecord,
            estimateNotes: notes.sorted { $0.key < $1.key }.map { ($0.key, $0.value) },
            topRequests: Array(top.sorted { $0.waste != $1.waste ? $0.waste > $1.waste : $0.requestId < $1.requestId }.prefix(3)),
            episodes: episodes, suspiciousEpisodes: suspicious, correctedEpisodes: corrected, interruptedEpisodes: interrupted,
            baseline: baseline, isRollup: rollup, judgments: judgments,
            analyzedWeighted: analyzed, effectiveWeighted: effective, wasteWeighted: waste, carryWeighted: carry)
    }
}

// MARK: - 窗口的状态（主线程）

@MainActor @Observable final class DetailModel {
    var target: DetailTarget
    var scope: DetailScope?
    var tab: DetailTab
    /// 口径切换：⓪ 的 token 用原始的数还是加权（①②③ 只用加权）
    var showRaw = false
    var data: DetailData?
    var loading = false
    var failed = false
    /// ① 点了哪一类：显示这一类的判定依据
    var basisCategory: WasteCategory?
    /// ② 要高亮的类别（① 点类别后跳过去）；③ 要选中的轮次（② 点 prompt 竖线后跳过去）
    var highlightCategory: WasteCategory?
    var selectedEpisode: Int?
    /// ② 鼠标在第几根柱子上
    var hoverX: Int?
    /// 生成摘要（第 7 步）：正在读会话拼输入包（确认框还没弹）、正在调用 claude、上次的错误。按钮做什么由窗口控制器给
    var summaryPreparing = false
    var summaryRunning = false
    var summaryError: String?
    var onGenerateSummary: (() -> Void)?
    var onCancelSummary: (() -> Void)?
    var onDeleteSummary: ((Date) -> Void)?
    /// 评审（第 4 阶段）：正在读会话拼输入包的是哪一个（确认框还没弹）；整个 App 现在在跑的 claude 调用（摘要或评审，
    /// 来自 ClaudeCallCenter，窗口控制器同步过来）；这个会话各个评审上次没成功的提示。按钮做什么由窗口控制器给
    var reviewPreparing: ClaudeCallKind?
    var runningCall: ClaudeCallJob?
    var reviewErrors: [ClaudeCallKind: String] = [:]
    var onReview: ((ClaudeCallKind) -> Void)?
    var onCancelCall: (() -> Void)?
    var onDeleteReview: ((ClaudeCallKind) -> Void)?
    /// ③ 上方整个会话的评审结果：展开还是收起
    var sessionReviewExpanded = true
    /// ④ 跨会话（第 5 阶段）：数据（单独取）、筛的项目、“没有打开对象”的跨会话模式（从会话历史的「跨会话模式…」进来）、
    /// 鼠标在哪天、点了哪天（.distantPast = 点了 30 天合计）
    var cross: CrossSessionReport?
    var crossProject: String?
    var crossOnly = false
    var crossHoverDay: Date?
    var crossSelectedDay: Date?
    /// 展开了的问题类型（“一轮-类型”“会话-类型”）：列出是哪个会话的哪一轮
    var crossExpanded: Set<String> = []
    /// ④ 显示的是存的（或按项目筛的上一次），后台正在算新的（2026-11-09）
    var crossUpdating = false
    var onCrossProject: ((String?) -> Void)?
    var onOpenSession: ((String) -> Void)?
    /// 点问题下面的一条：在这个窗口打开那个会话的 ③，选中那一轮（整个会话的评审是 -1，不选）
    var onOpenReview: ((String, Int) -> Void)?
    var onTabChange: ((DetailTab) -> Void)?

    /// 别的调用在跑时按钮旁边写的话；没有在跑的是 nil
    func busyText(sessionId: String?) -> String? {
        guard let c = runningCall else { return nil }
        return "已经有一个 claude 调用在跑（" + c.kind.runningText + (c.sessionId == sessionId ? "" : "，另一个会话") + "），等它好了再点"
    }

    init(target: DetailTarget, scope: DetailScope?, tab: DetailTab) {
        self.target = target
        self.scope = scope
        self.tab = tab
    }

    /// 换了打开的对象或会话：点过的类别、高亮、选中的轮次、悬停都清掉
    func resetSelection() {
        basisCategory = nil
        highlightCategory = nil
        selectedEpisode = nil
        hoverX = nil
    }
}

// MARK: - 界面

/// “⚠ 可疑”的字色：深色下系统黄色；浅色下系统黄色在白底上看不清（停顿点 3 的评审指出），用深一些的琥珀色
let suspiciousTextColor = NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        ? .systemYellow : NSColor(srgbRed: 0.66, green: 0.45, blue: 0.0, alpha: 1)
}

/// 活跃时长：0 秒写“0 分钟”，不到 1 分钟写“不到 1 分钟”（durationText 至少写 1 分钟、向上取整，活跃 0 秒会写成 1 分钟，
/// 停顿点 3 的评审指出）；其余和 durationText 一样
func activeDurationText(_ seconds: TimeInterval) -> String {
    if seconds <= 0 { return "0 分钟" }
    if seconds < 60 { return "不到 1 分钟" }
    return durationText(seconds)
}

/// 数字的写法：加权 token 用万、亿（和面板一样），百分比一位小数
func weightedText(_ v: Double) -> String { tokenText(Int(v.rounded())) }
func ratioText(_ r: Double?) -> String { r.map { String(format: "%.1f%%", $0 * 100) } ?? "—" }

/// 各类别在图和列表里的颜色（② 时间线也用）。浪费类偏暖色，有效绿色，携带紫色，未分析灰色
func categoryColor(_ c: WasteCategory) -> Color {
    switch c {
    case .effective: return Color(nsColor: .systemGreen)
    case .contextCarry: return Color(nsColor: .systemPurple)
    case .userInterrupt: return Color(nsColor: .systemRed)
    case .apiRetry: return Color(nsColor: .systemPink)
    case .toolError: return Color(nsColor: .systemOrange)
    case .overturnedEdit: return Color(nsColor: .systemYellow)
    case .redundantRead: return Color(nsColor: .systemBrown)
    case .cacheRebuild: return Color(nsColor: .systemTeal)
    case .deadEnd, .overwrittenLater: return Color(nsColor: .systemGray)
    }
}

/// “估算”“推断”“规则判断，尚未评估”这类小标签
struct DetailBadge: View {
    let text: String
    var body: some View {
        Text(text).font(.caption2).foregroundStyle(.secondary)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.5), lineWidth: 0.5))
    }
}

struct DetailRootView: View {
    let model: DetailModel
    var onSelectScope: (DetailScope) -> Void = { _ in }
    /// 窗口里内容放在滚动区里；--render 画图时不滚动，整页都画出来
    var scrolls = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.crossOnly {
                // 从会话历史的「跨会话模式…」进来：没有打开的会话或窗口（方案第二版第 5 条）
                Text("跨会话：近 30 天").font(.title3.bold())
                tabPicker
                Divider()
                scrolled {
                    if model.tab == .crossSession {
                        CrossSessionView(model: model).frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text("在会话历史里点一个会话或窗口：⓪–③ 看的是那个会话或窗口。").foregroundStyle(.secondary)
                    }
                }
            } else if let data = model.data {
                // 切到 ④ 时上方的标题、选择器、口径切换灰掉：④ 看的是近 30 天所有会话，只用加权
                DetailHeader(data: data, model: model, onSelectScope: onSelectScope)
                    .opacity(model.tab == .crossSession ? 0.4 : 1).disabled(model.tab == .crossSession)
                tabPicker
                Divider()
                scrolled { tabContent(data) }
            } else if model.failed {
                Text("找不到这个会话或窗口（可能已经超过保留期，或者引擎还没读到）。").foregroundStyle(.secondary)
            } else {
                Text("读取中…").foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(minWidth: 420, maxWidth: .infinity, minHeight: scrolls ? 300 : nil, maxHeight: scrolls ? .infinity : nil,
               alignment: .topLeading)
    }

    private var tabPicker: some View {
        Picker("标签页", selection: Binding(get: { model.tab }, set: { model.tab = $0; model.onTabChange?($0) })) {
            ForEach(DetailTab.allCases, id: \.self) { t in Text(t.title).tag(t) }
        }
        .pickerStyle(.segmented).labelsHidden()
    }

    @ViewBuilder private func scrolled<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if scrolls {
            ScrollView { content() }
        } else {
            content()
        }
    }

    @ViewBuilder private func tabContent(_ data: DetailData) -> some View {
        Group {
            switch model.tab {
            case .digest: DigestView(data: data, model: model, onSelectScope: onSelectScope)
            case .overview: OverviewView(data: data, model: model)
            case .timeline: TimelineView(data: data, model: model)
            case .inspector: InspectorView(data: data, model: model)
            case .crossSession: CrossSessionView(model: model)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 顶部：标题、项目路径、模型、总时长 / 活跃时长、口径切换；窗口有会话时多一个选择器
struct DetailHeader: View {
    let data: DetailData
    let model: DetailModel
    let onSelectScope: (DetailScope) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(data.title).font(.title3.bold()).lineLimit(1).truncationMode(.tail)
                if data.isRollup { DetailBadge(text: "只剩汇总") }
                Spacer(minLength: 8)
                Picker("口径", selection: Binding(get: { model.showRaw }, set: { model.showRaw = $0 })) {
                    Text("加权").tag(false)
                    Text("原始").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .help("token 的口径：加权（额度估算，以普通输入为 1）或原始（四项直接相加）。只换 ⓪ 的数字；①②③ 只用加权")
            }
            if let path = data.path {
                Text((path as NSString).abbreviatingWithTildeInPath).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
            HStack(spacing: 12) {
                Text(modelLine).lineLimit(1)
                Text(durationLine).lineLimit(1)
            }
            .font(.callout).foregroundStyle(.secondary)
            if case .window = data.target, !data.sessions.isEmpty {
                HStack(spacing: 6) {
                    Text("看").font(.callout).foregroundStyle(.secondary)
                    Picker("看", selection: Binding(get: { data.scope }, set: { onSelectScope($0) })) {
                        Text("整个窗口（打开以后的 \(data.sessions.count) 个会话）").tag(DetailScope.whole)
                        ForEach(Array(data.sessions.enumerated()), id: \.element.id) { i, s in
                            Text("会话 \(i + 1)：\(s.title)").tag(DetailScope.session(s.id))
                        }
                    }
                    .labelsHidden().fixedSize()
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private var modelLine: String {
        guard !data.models.isEmpty else { return "模型：—" }
        return "模型：" + data.models.prefix(3).map { "\(modelDisplayName($0.model)) \(Int(($0.share * 100).rounded()))%" }
            .joined(separator: " · ")
    }

    private var durationLine: String {
        let total = data.totalDuration.map(durationText) ?? "—"
        let active = data.activeSeconds.map(activeDurationText) ?? "—"
        return "总时长 \(total) · 活跃 \(active)"
    }
}

/// ⓪ 概要：做了什么、模型、token、时长、子 agent、摘要
struct DigestView: View {
    let data: DetailData
    let model: DetailModel
    let onSelectScope: (DetailScope) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if data.scope == .whole {
                section("这个窗口里的会话") {
                    ForEach(Array(data.sessions.enumerated()), id: \.element.id) { i, s in
                        Button { onSelectScope(.session(s.id)) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text("会话 \(i + 1)：\(s.title)").lineLimit(1)
                                    Spacer()
                                    Text("加权 \(weightedText(s.weighted))").monospacedDigit().foregroundStyle(.secondary)
                                }
                                if let p = s.firstPrompt { Text("第一条 prompt：\(p)").font(.callout).foregroundStyle(.secondary).lineLimit(1) }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else if let d = data.digest {
                section("做了什么") {
                    row("第一条 prompt", d.firstPrompt ?? "—")
                    row("改过的文件", filesText(d))
                    row("工具调用", toolsText(d))
                }
            }
            if !data.unknownTypes.isEmpty {
                Text("这个会话的记录里有 \(groupedNumber(data.unknownTypes.values.reduce(0, +))) 条未识别（类型："
                     + data.unknownTypes.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value) 条" }.joined(separator: "、")
                     + "；跳过了，可能是 Claude Code 新加的）")
                    .font(.caption).foregroundStyle(.secondary)
            }
            section("token" + (model.showRaw ? "（原始）" : "（加权）")) {
                tokenTable
            }
            section("模型") {
                if data.models.isEmpty { Text("—").foregroundStyle(.secondary) }
                ForEach(data.models, id: \.model) { m in
                    row(modelDisplayName(m.model), "加权 \(weightedText(m.weighted)) · \(Int((m.share * 100).rounded()))%")
                }
            }
            section("时长") {
                row("总时长", data.totalDuration.map(durationText) ?? "—")
                row("活跃时长", data.activeSeconds.map(activeDurationText) ?? "—")
                    .help("每一轮里有动静的时间之和，中间超过 5 分钟没有任何记录的部分不算")
                if let n = data.subagents { row("子 agent", "\(n) 个") }
                if let n = data.episodes { row("轮次", "\(n) 轮") }
                if let n = data.compacts, n > 0 { row("compact", "\(n) 次") }
            }
            if data.scope != .whole {
                section("摘要") {
                    if let s = data.summaries.last {
                        HStack(alignment: .firstTextBaseline) { Text(s.text); DetailBadge(text: "推断") }
                        if !s.keywords.isEmpty { Text("关键词：" + s.keywords.joined(separator: "、")).font(.callout).foregroundStyle(.secondary) }
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(summaryCostLine(s)).font(.caption).foregroundStyle(.secondary)
                            Button("删除") { model.onDeleteSummary?(s.createdAt) }.buttonStyle(.link).font(.caption)
                        }
                    } else {
                        Text(data.isRollup || data.filesGone ? "还没有摘要。会话文件已经被 Claude Code 清理，不能再生成。" : "还没有摘要。")
                            .foregroundStyle(.secondary)
                    }
                    // 生成（第 7 步）：点了先弹确认框写明预计花多少，确认了才在后台调用 claude；会话文件已被清理的不能生成
                    if !(data.isRollup || data.filesGone), model.onGenerateSummary != nil {
                        HStack(spacing: 8) {
                            if model.summaryRunning {
                                ProgressView().controlSize(.small)
                                Text("正在生成（在后台调用 claude，最多 2 分钟；关掉窗口也会跑完、存好）").font(.callout).foregroundStyle(.secondary)
                                Button("取消") { model.onCancelSummary?() }
                            } else {
                                // 读会话的这一会儿按钮变灰：点两次不会弹两个确认框（停顿点 4 的评审指出）
                                let busy = model.busyText(sessionId: data.digest?.sessionId)
                                Button(data.summaries.isEmpty ? "生成摘要…" : "重新生成…") { model.onGenerateSummary?() }
                                    .disabled(model.summaryPreparing || model.reviewPreparing != nil || busy != nil)
                                Text(model.summaryPreparing ? "正在读会话…"
                                     : busy ?? "会先告诉你大概花多少（Haiku 5.5），确认了才调用；花费不算进菜单栏的总额")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if let e = model.summaryError { Text(e).font(.callout).foregroundStyle(Color(nsColor: .systemRed)) }
                    }
                }
            }
        }
    }

    @ViewBuilder private var tokenTable: some View {
        let t = data.tokens
        if model.showRaw {
            row("输入", groupedNumber(t.input))
            row("输出", groupedNumber(t.output))
            row("缓存写入", groupedNumber(t.cacheWrite))
            row("缓存读取", groupedNumber(t.cacheRead) + "（占 \(ratioText(t.cacheReadShare))）")
            row("合计", groupedNumber(t.raw)).help("四项直接相加。缓存读取每轮都会重复读，数字会被它撑大")
        } else {
            row("输入", weightedText(t.weightedInput))
            row("输出", weightedText(t.weightedOutput))
            row("缓存写入", weightedText(t.weightedCacheWrite))
            row("缓存读取", weightedText(t.weightedCacheRead))
            row("合计", weightedText(t.weighted)).help("按 API 价格的相对比例加权（普通输入为 1；写入 1.25 / 2，读取 0.025–0.1，输出 5），只是额度的估算")
        }
    }

    private func filesText(_ d: SessionDigest) -> String {
        guard !d.editedFiles.isEmpty || d.editsWithoutName > 0 else { return "没有" }
        let names = d.editedFiles.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        var parts = names.prefix(8).map { $0.value > 1 ? "\($0.key) ×\($0.value)" : $0.key }
        if names.count > 8 { parts.append("等 \(names.count) 个") }
        if d.editsWithoutName > 0 { parts.append("另有 \(d.editsWithoutName) 次没有文件名") }
        return parts.joined(separator: "、")
    }

    private func toolsText(_ d: SessionDigest) -> String {
        guard !d.tools.isEmpty else { return "没有" }
        return d.tools.sorted { $0.value.calls != $1.value.calls ? $0.value.calls > $1.value.calls : $0.key < $1.key }
            .prefix(8).map { $0.value.errors > 0 ? "\($0.key) \($0.value.calls) 次（报错 \($0.value.errors)）" : "\($0.key) \($0.value.calls) 次" }
            .joined(separator: "、")
    }
}

/// 生成这段摘要的花费那一行（第 7 步存进库的用量）
func summaryCostLine(_ s: GeneratedSummary) -> String {
    let u = s.usageByModel.values.reduce(TokenUsage.zero, +)
    let cost = s.cost.map { "约 \(summaryMoneyText($0))" } ?? "金额没算出来"
    return "生成这段摘要：输入 \(groupedNumber(u.input + u.cacheWrite + u.cacheRead))、输出 \(groupedNumber(u.output)) token，"
        + "加权 \(weightedText(s.weighted))，\(cost)（\(s.model.map(modelDisplayName) ?? "Haiku 5.5")）"
}

/// ① 总览：堆叠条、各类别、浪费最多的 3 个请求、记录外估算、不计入合计的两类
struct OverviewView: View {
    let data: DetailData
    let model: DetailModel

    var body: some View {
        if let o = data.overview {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text(o.scopeNote).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Text("效率分析只用加权、不显示美元").font(.caption).foregroundStyle(.tertiary)
                }
                StackedBar(overview: o).frame(height: 18)
                HStack(spacing: 16) {
                    metric("有效率", ratioText(o.effectiveRatio))
                        .help("有效 ÷（有效 + 浪费 + 上下文携带）。和面板卡片上效率那一行同一个算法")
                    metric("浪费占比", ratioText(o.wasteRatio)).help("浪费 ÷ 同一个分母（不含未分析）")
                    metric("可疑轮次", "\(o.suspiciousEpisodes) / \(o.episodes)")
                    metric("被纠正", "\(o.correctedEpisodes) 轮")
                    DetailBadge(text: "规则判断，尚未评估")
                }
                categoryTable(o)
                if o.offRecordTokens > 0 {
                    HStack {
                        Text("被中断请求的记录外估算：输入约 \(groupedNumber(o.offRecordTokens)) token（不计入合计）")
                        DetailBadge(text: "估算")
                    }
                    .font(.callout)
                }
                Text("死路探索 \(o.deadEnd.count) 条（加权 \(weightedText(o.deadEnd.weighted))）、跨 episode 被覆盖的编辑 \(o.overwrittenLater.count) 条"
                     + "（加权 \(weightedText(o.overwrittenLater.weighted))）：可靠度低，不计入合计")
                    .font(.callout).foregroundStyle(.secondary)
                if !o.estimateNotes.isEmpty {
                    HStack {
                        Text("带估算标注的判定：" + o.estimateNotes.map { "\($0.note) \($0.count) 条" }.joined(separator: "，"))
                        DetailBadge(text: "估算")
                    }
                    .font(.callout).foregroundStyle(.secondary)
                }
                topRequests(o)
                if let b = o.baseline {
                    Text("可疑的基准（你所有 \(b.episodes) 轮）：浪费占比 75 分位 \(ratioText(b.wasteRatioPercentile))，加权 75 分位 \(weightedText(b.weightedPercentile))")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    // 基准每次和分析一起算好；没有是因为你一共还没有有 token 的轮次（原来写“还没算好、先按…看”，
                    // 上面却写着 0 / N，停顿点 3 的评审指出）
                    Text("还没有能算可疑基准的轮次：可疑只按被纠正、被中断判").font(.caption).foregroundStyle(.secondary)
                }
            }
        } else {
            Text("这个会话还没有分析结果。").foregroundStyle(.secondary)
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.monospacedDigit())
        }
    }

    @ViewBuilder private func categoryTable(_ o: DetailOverview) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("类别").frame(width: 130, alignment: .leading)
                Text("加权").frame(width: 90, alignment: .trailing)
                Text("占比").frame(width: 60, alignment: .trailing)
                Text("判定").frame(width: 50, alignment: .trailing)
                Text("可靠度").frame(width: 50, alignment: .trailing)
            }
            .font(.caption).foregroundStyle(.secondary)
            ForEach(WasteCategory.allCases.filter { $0 != .deadEnd && $0 != .overwrittenLater }, id: \.self) { c in
                let v = o.byCategory[c] ?? 0
                let n = o.judgmentCounts[c] ?? 0
                if v > 0 || n > 0 {
                    Button { model.basisCategory = c } label: {
                        HStack {
                            HStack(spacing: 5) {
                                RoundedRectangle(cornerRadius: 2).fill(categoryColor(c)).frame(width: 9, height: 9)
                                Text(c.title)
                            }
                            .frame(width: 130, alignment: .leading)
                            Text(weightedText(v)).monospacedDigit().frame(width: 90, alignment: .trailing)
                            Text(ratioText(o.weighted > 0 ? v / o.weighted : nil)).monospacedDigit().frame(width: 60, alignment: .trailing)
                            Text(c == .effective ? "—" : "\(n)").monospacedDigit().frame(width: 50, alignment: .trailing)
                            Text(c == .effective ? "—" : c.reliability).frame(width: 50, alignment: .trailing)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(c == .effective ? "没命中任何浪费类别的部分" : "点一下看这一类的判定依据")
                    .popover(isPresented: Binding(get: { model.basisCategory == c }, set: { if !$0 { model.basisCategory = nil } })) {
                        BasisList(category: c, judgments: o.judgments.filter { $0.category == c }, isRollup: o.isRollup,
                                  onShowTimeline: data.scope == .whole || o.isRollup ? nil : {
                                      model.basisCategory = nil
                                      model.highlightCategory = c
                                      model.tab = .timeline
                                  })
                    }
                }
            }
            if o.unanalyzedWeighted > 0 {
                HStack {
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2).fill(Color.secondary.opacity(0.4)).frame(width: 9, height: 9)
                        Text("未分析（无请求记录）")
                    }
                    .frame(width: 130, alignment: .leading)
                    Text(weightedText(o.unanalyzedWeighted)).monospacedDigit().frame(width: 90, alignment: .trailing)
                    Text(ratioText(o.weighted > 0 ? o.unanalyzedWeighted / o.weighted : nil)).monospacedDigit().frame(width: 60, alignment: .trailing)
                }
                .help("fork 出来的子 agent 自己的回复：它的文件里不记请求，还原不了上下文，不归入任何类别")
            }
            Text("占比以加权合计 \(weightedText(o.weighted)) 为分母（和 tecli report 一样）").font(.caption).foregroundStyle(.tertiary)
        }
        .font(.callout)
    }

    @ViewBuilder private func topRequests(_ o: DetailOverview) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("浪费最多的 3 个请求").font(.callout.bold())
            if o.isRollup {
                Text("只剩汇总，没有逐条请求").font(.callout).foregroundStyle(.secondary)
            } else if o.topRequests.isEmpty {
                Text("没有").font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(o.topRequests, id: \.requestId) { r in
                    let cats = WasteCategory.allCases.filter { $0.isWaste && (r.byCategory[$0] ?? 0) > 0 }.map(\.title)
                    Text("请求 #\(r.sequence)\(r.agentId == nil ? "" : "（子 agent）")\(r.episodeIndex.map { " · 第 \($0) 轮" } ?? "")："
                         + "浪费 \(weightedText(r.waste))（\(cats.joined(separator: "、"))）")
                        .font(.callout).monospacedDigit()
                }
            }
        }
    }
}

/// 堆叠条：有效、各浪费类别、上下文携带，按加权 token 的比例（未分析放最后、灰色）
struct StackedBar: View {
    let overview: DetailOverview
    var body: some View {
        GeometryReader { g in
            let parts = segments
            let total = parts.reduce(0) { $0 + $1.1 }
            HStack(spacing: 0) {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, p in
                    Rectangle().fill(p.2).frame(width: total > 0 ? g.size.width * p.1 / total : 0)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }
    }
    private var segments: [(WasteCategory?, Double, Color)] {
        var out: [(WasteCategory?, Double, Color)] = []
        for c in [WasteCategory.effective] + WasteCategory.allCases.filter(\.isWaste) + [.contextCarry] {
            if let v = overview.byCategory[c], v > 0 { out.append((c, v, categoryColor(c))) }
        }
        if overview.unanalyzedWeighted > 0 { out.append((nil, overview.unanalyzedWeighted, Color.secondary.opacity(0.35))) }
        return out
    }
}

/// 点类别时的依据：规则、依据、可靠度、估算标注（最多 20 条）
struct BasisList: View {
    let category: WasteCategory
    let judgments: [WasteJudgment]
    let isRollup: Bool
    /// 点了“在时间线上看”：跳到 ② 并高亮这一类（整个窗口、只剩汇总时没有）
    var onShowTimeline: (() -> Void)?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("\(category.title)：\(judgments.count) 条判定（可靠度 \(category.reliability)）").font(.headline)
                Spacer()
                if let onShowTimeline { Button("在时间线上看", action: onShowTimeline) }
            }
            if isRollup && judgments.isEmpty {
                Text("只剩汇总，逐条判定已经删掉了").foregroundStyle(.secondary)
            }
            ForEach(Array(judgments.prefix(20).enumerated()), id: \.offset) { _, j in
                VStack(alignment: .leading, spacing: 1) {
                    Text("请求 #\(j.requestSequence.map(String.init) ?? "—")\(j.episodeIndex.map { " · 第 \($0) 轮" } ?? "") · 加权 \(weightedText(j.weighted))")
                        .font(.callout.bold()).monospacedDigit()
                    Text(j.rule).font(.caption)
                    Text(j.detail).font(.caption).foregroundStyle(.secondary)
                    if let note = j.estimateNote { HStack { Text(note).font(.caption); DetailBadge(text: "估算") } }
                }
            }
            if judgments.count > 20 { Text("…另有 \(judgments.count - 20) 条").font(.caption).foregroundStyle(.secondary) }
        }
        .padding(12).frame(width: 420, alignment: .leading)
    }
}

/// ②③ 按会话看：整个窗口时提示去选一个会话
struct PickSessionNote: View {
    var body: some View {
        Text("时间线和 Prompt 检查器按会话看：在上面的“看”里选一个会话。").foregroundStyle(.secondary)
    }
}

/// ② 时间线：每条请求的加权 token 按类别分段，竖线标出你的 prompt、纠正、中断、compact、缓存重建。
/// 悬停看这条请求的明细；点 prompt 竖线跳到 ③ 的那一轮；① 点类别以后跳过来，高亮那一类
struct TimelineView: View {
    let data: DetailData
    let model: DetailModel

    var body: some View {
        if data.scope == .whole {
            PickSessionNote()
        } else if let t = data.timeline {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(t.byEpisode ? "只剩汇总：每轮一根柱子（横轴是第几轮）" : "\(t.count) 条请求（主线程和子 agent 按时间排在一起）")
                        .font(.callout).foregroundStyle(.secondary)
                    if t.byEpisode { DetailBadge(text: "只剩汇总") }
                    Spacer()
                    if let c = model.highlightCategory {
                        Button("取消高亮「\(c.title)」") { model.highlightCategory = nil }.buttonStyle(.link).font(.callout)
                    }
                }
                chart(t).frame(height: 260)
                // 悬停那一行单独一个视图：只有它读 hoverX，鼠标每动一下只重画这一行，不带着整张图重算（停顿点 3 的评审指出）
                TimelineHoverLine(timeline: t, model: model).font(.callout.monospacedDigit()).frame(height: 18, alignment: .leading)
                legend(t)
            }
        } else {
            Text("这个会话还没有分析结果。").foregroundStyle(.secondary)
        }
    }

    private func chart(_ t: DetailTimeline) -> some View {
        let order = DetailTimeline.stackOrder
        return Chart {
            ForEach(t.segments) { s in
                BarMark(x: .value("序号", s.x), y: .value("加权", s.value))
                    .foregroundStyle(by: .value("类别", s.category.title))
                    .opacity(model.highlightCategory == nil || model.highlightCategory == s.category ? 1 : 0.2)
            }
            ForEach(t.marks) { m in
                RuleMark(x: .value("序号", m.x))
                    .foregroundStyle(m.kind.color.opacity(m.kind == .prompt ? 0.45 : 0.8))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: m.kind == .prompt ? [] : [3, 2]))
            }
        }
        .chartForegroundStyleScale(domain: order.map(\.title), range: order.map(categoryColor))
        .chartXScale(domain: 0.5...(Double(max(1, t.count)) + 0.5))
        .chartLegend(.hidden)
        .chartXAxisLabel(t.byEpisode ? "第几轮" : "请求序号")
        .chartYAxisLabel("加权 token")
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let p):
                            // 落在同一根柱子上就不改（@Observable 赋同样的值也会通知，悬停那一行就白重画一次）
                            let x = xValue(proxy, geo, p, count: t.count)
                            if model.hoverX != x { model.hoverX = x }
                        case .ended: if model.hoverX != nil { model.hoverX = nil }
                        }
                    }
                    .gesture(SpatialTapGesture().onEnded { v in
                        guard let frame = proxy.plotFrame else { return }
                        let tapX = v.location.x - geo[frame].origin.x
                        // 点在 prompt 竖线左右 tapTolerance 以内：跳到 ③ 的那一轮。按屏幕上的距离算（原来按 ±1 根：
                        // 2,000 条时一根不到 1pt 几乎点不中，十几条时点哪儿都跳，停顿点 3 的评审指出）
                        let positions = t.marks.filter { $0.kind == .prompt }
                            .compactMap { m in proxy.position(forX: m.x).map { (mark: m, x: $0) } }
                        if let e = DetailTimeline.promptMark(near: tapX, positions: positions)?.episode {
                            model.selectedEpisode = e
                            model.tab = .inspector
                        }
                    })
            }
        }
    }

    private func xValue(_ proxy: ChartProxy, _ geo: GeometryProxy, _ p: CGPoint, count: Int) -> Int? {
        guard let frame = proxy.plotFrame else { return nil }
        let origin = geo[frame].origin
        guard let v: Double = proxy.value(atX: p.x - origin.x) else { return nil }
        let x = Int(v.rounded())
        return (1...max(1, count)).contains(x) ? x : nil
    }

    private func legend(_ t: DetailTimeline) -> some View {
        let used = Set(t.segments.map(\.category))
        let kinds = Set(t.marks.map(\.kind))
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                ForEach(DetailTimeline.stackOrder.filter(used.contains), id: \.self) { c in
                    HStack(spacing: 4) { RoundedRectangle(cornerRadius: 2).fill(categoryColor(c)).frame(width: 9, height: 9); Text(c.title) }
                }
            }
            HStack(spacing: 10) {
                ForEach(TimelineMarkKind.allCases.filter(kinds.contains), id: \.self) { k in
                    HStack(spacing: 4) { Rectangle().fill(k.color).frame(width: 2, height: 10); Text(k.title) }
                }
                if kinds.contains(.correction) || kinds.contains(.interrupt) { DetailBadge(text: "规则判断，尚未评估") }
            }
        }
        .font(.caption).foregroundStyle(.secondary)
    }
}

/// 时间线下面悬停的那一行（单独一个视图：只有它读 hoverX，鼠标移动时整张图不用重算）
struct TimelineHoverLine: View {
    let timeline: DetailTimeline
    let model: DetailModel

    var body: some View {
        let t = timeline
        if let x = model.hoverX {
            if t.byEpisode {
                // 只剩汇总时一根柱子是一轮：写这一轮自己的编号，和 ③ 一样（原来写柱子的序号，从 1 数，停顿点 3 的评审指出）
                let parts = t.segments.filter { $0.x == x }
                let episode = t.marks.first { $0.kind == .prompt && $0.x == x }?.episode ?? (x - 1)
                Text("第 \(episode) 轮：" + parts.map { "\($0.category.title) \(weightedText($0.value))" }.joined(separator: "、"))
            } else if x - 1 < t.requests.count {
                let r = t.requests[x - 1]
                let parts = DetailTimeline.stackOrder.compactMap { c in r.parts[c].map { "\(c.title) \(weightedText($0))" } }
                Text("第 \(x) 条：请求 #\(r.sequence)\(r.agentId == nil ? "" : "（子 agent）")\(r.episodeIndex.map { " · 第 \($0) 轮" } ?? "")"
                     + " · \(statusText(r.status)) · 加权 \(weightedText(r.weighted))" + (parts.isEmpty ? "" : "：" + parts.joined(separator: "、")))
            }
        } else {
            Text("把鼠标移到柱子上看这条请求；点 prompt 竖线跳到这一轮的 Prompt 检查器").foregroundStyle(.tertiary)
        }
    }
}

func statusText(_ s: RequestStatus) -> String {
    switch s {
    case .answered: return "有回复"
    case .interrupted: return "被中断"
    case .inFlight: return "进行中"
    case .retry: return "没有回复，随后重发"
    case .apiError: return "API 报错"
    }
}

/// ③ Prompt 检查器：左边每轮一行（prompt 前 60 字现读、加权、浪费占比、标签），右边这一轮的指标和判定依据。没有评审按钮
struct InspectorView: View {
    let data: DetailData
    let model: DetailModel

    var body: some View {
        if data.scope == .whole {
            PickSessionNote()
        } else if let a = data.analysis {
            let selected = a.episodes.first { $0.metrics.index == model.selectedEpisode } ?? a.episodes.first { $0.suspicious } ?? a.episodes.first
            VStack(alignment: .leading, spacing: 14) {
                // 整个会话的评审（第 4 阶段）：看一个会话时才有
                ReviewSection(data: data, model: model, kind: .sessionReview, promptId: nil, blocked: Self.blocked(data, nil))
                Divider()
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        list(a, selected: selected).frame(width: 300)
                        // 理想宽度 400：长的一行文字不会让 ViewThatFits 以为放不下（宽的窗口左右并排，窄的上下排）
                        detail(a, selected).frame(minWidth: 300, idealWidth: 400, maxWidth: .infinity, alignment: .topLeading)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        list(a, selected: selected)
                        detail(a, selected)
                    }
                }
            }
        } else {
            Text("这个会话还没有分析结果。").foregroundStyle(.secondary)
        }
    }

    /// 不能评审的原因（nil = 可以）：只有亲手输入、排队输入开头的轮次能评审；会话文件被清理了的不能
    static func blocked(_ data: DetailData, _ e: EpisodeAnalysis?) -> String? {
        if data.isRollup || data.filesGone { return "会话文件已经被 Claude Code 清理，不能评审" }
        guard let e else { return nil }
        switch e.metrics.start {
        case .typed, .queued: return nil
        case .slashCommand: return "斜杠命令开头的轮次不评审"
        default: return "这一轮不是你输入的 prompt 开头的，不评审"
        }
    }

    private func preview(_ e: EpisodeAnalysis, _ a: SessionAnalysis) -> String {
        if let p = data.previews[e.metrics.index] { return p.isEmpty ? "（没有文字）" : p }
        if e.metrics.index == a.episodes.first(where: { $0.metrics.start == .typed })?.metrics.index, let first = data.digest?.firstPrompt {
            return first        // 第一条来自库
        }
        if e.metrics.start == .preamble { return "（第一条亲手输入之前）" }
        return data.isRollup || data.filesGone ? "会话文件已被 Claude Code 清理" : "（读不到）"
    }

    private func list(_ a: SessionAnalysis, selected: EpisodeAnalysis?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(a.episodes, id: \.metrics.index) { e in
                Button { model.selectedEpisode = e.metrics.index } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("第 \(e.metrics.index) 轮：\(preview(e, a))").lineLimit(1).truncationMode(.tail)
                        HStack(spacing: 8) {
                            Text("加权 \(weightedText(e.metrics.weighted))")
                            Text("浪费 \(ratioText(e.wasteRatio))")
                            if e.corrected { Text("被纠正").foregroundStyle(Color(nsColor: .systemRed)) }
                            if e.interrupted { Text("中断").foregroundStyle(Color(nsColor: .systemOrange)) }
                            if e.suspicious { Text("⚠ 可疑").foregroundStyle(Color(nsColor: suspiciousTextColor)) }
                            if ReviewSection.latest(data.reviews, episode: e.metrics.index, promptId: e.metrics.promptId) != nil { Text("已评审") }
                        }
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 3).padding(.horizontal, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 5).fill(selected?.metrics.index == e.metrics.index
                                                                         ? Color.accentColor.opacity(0.18) : Color.clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .font(.callout)
    }

    @ViewBuilder private func detail(_ a: SessionAnalysis, _ e: EpisodeAnalysis?) -> some View {
        if let e {
            let m = e.metrics
            VStack(alignment: .leading, spacing: 10) {
                section("第 \(m.index) 轮") {
                    Text(preview(e, a)).font(.callout).textSelection(.enabled)
                    row("加权", weightedText(m.weighted) + (e.unanalyzedWeighted > 0 ? "（其中未分析 \(weightedText(e.unanalyzedWeighted))）" : ""))
                    row("浪费占比", ratioText(e.wasteRatio))
                    row("上下文携带", weightedText(e.carryWeighted))
                    row("请求", "\(m.requests.total + m.subagents.requests.total) 条（中断 \(m.requests.interrupted + m.subagents.requests.interrupted)，API 重试 \(m.requests.apiRetry + m.subagents.requests.apiRetry)）")
                    row("工具调用", "\(m.toolCalls + m.subagents.toolCalls) 次（报错率 \(e.toolErrorRate.map { ratioText($0) } ?? "—")，权限拒绝 \(m.permissionDenials)）")
                    row("产出保留率", e.retention.map { ratioText($0) } ?? "—")
                    row("插话", "\(m.interjections) 次")
                    if m.subagents.count > 0 { row("子 agent", "\(m.subagents.count) 个") }
                    if e.offRecordTokens > 0 { HStack { row("记录外估算", "输入约 \(groupedNumber(e.offRecordTokens)) token"); DetailBadge(text: "估算") } }
                }
                if !e.suspiciousReasons.isEmpty || e.corrected {
                    section("标签") {
                        HStack { Text("规则判断：").font(.callout); DetailBadge(text: "规则判断，尚未评估") }
                        ForEach(e.suspiciousReasons, id: \.self) { r in Text("· " + r).font(.callout) }
                        if let c = e.correction { Text("· 纠正：" + c.detail).font(.callout).foregroundStyle(.secondary) }
                    }
                }
                if let w = e.weakSignal {
                    Text("弱信号（不算纠正）：下一条 prompt 里有“\(w.phrases.joined(separator: "”“"))”").font(.caption).foregroundStyle(.secondary)
                }
                let mine = a.judgments.filter { $0.episodeIndex == m.index && $0.category != .effective }
                section("这一轮的判定依据（\(mine.count) 条）") {
                    if a.isRollup { Text("只剩汇总，逐条判定已经删掉了").font(.callout).foregroundStyle(.secondary) }
                    ForEach(Array(mine.prefix(20).enumerated()), id: \.offset) { _, j in
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(j.category.title) · 请求 #\(j.requestSequence.map(String.init) ?? "—") · 加权 \(weightedText(j.weighted))"
                                 + (j.countedInTotals ? "" : "（不计入合计）")).font(.callout.bold()).monospacedDigit()
                            Text(j.detail).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                // 这一轮的评审（第 4 阶段）
                ReviewSection(data: data, model: model, kind: .review(episode: m.index), promptId: m.promptId, blocked: Self.blocked(data, e))
            }
        } else {
            Text("这个会话没有轮次。").foregroundStyle(.secondary)
        }
    }
}

/// 一节：小标题加内容
@ViewBuilder func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.callout.bold())
        content()
    }
}

/// 一行：左边名字、右边值
func row(_ name: String, _ value: String) -> some View {
    HStack(alignment: .firstTextBaseline) {
        Text(name).foregroundStyle(.secondary).frame(width: 96, alignment: .leading)
        Text(value).textSelection(.enabled)
        Spacer(minLength: 0)
    }
    .font(.callout)
}

// MARK: - 窗口

/// 详情窗口、会话历史窗口的 NSWindow（App 没有主菜单，快捷键窗口自己处理）
final class DetailNSWindow: NSWindow {
    /// 详情窗口和会话历史窗口（筛选框）：⌘W、⌘X / ⌘C / ⌘V / ⌘A / ⌘Z / ⇧⌘Z，和设置窗口同一份（StandardEditKeys）
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        StandardEditKeys.handle(event, in: self) || super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class DetailWindowController: NSWindowController, NSWindowDelegate {
    static let contentSize = NSSize(width: 780, height: 640)
    /// 开着时有新数据最多每 30 秒重取一次（计划第三节第 6 条）
    static let reloadInterval: TimeInterval = 30

    let model: DetailModel
    private let engine: TokenEfficiencyEngine
    private var subscription: TokenEfficiencyEngine.Subscription?
    private var lastLoadStarted = Date.distantPast
    private var pendingReload: DispatchWorkItem?
    private var loadGeneration = 0
    private let loadQueue = DispatchQueue(label: "local.claude-usage-bar.detail", qos: .userInitiated)
    /// 窗口关掉时（AppDelegate 在下一轮主循环里放掉这个控制器）
    var onClose: (() -> Void)?

    init(engine: TokenEfficiencyEngine, target: DetailTarget, scope: DetailScope?, tab: DetailTab) {
        self.engine = engine
        model = DetailModel(target: target, scope: scope, tab: tab)
        let window = DetailNSWindow(contentRect: NSRect(origin: .zero, size: Self.contentSize),
                                    styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
        window.title = "Claude 用量 · 详情"
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenNone]
        window.minSize = NSSize(width: 460, height: 360)
        super.init(window: window)
        let root = DetailRootView(model: model, onSelectScope: { [weak self] scope in self?.select(scope: scope) })
        window.contentView = NSHostingView(rootView: root)
        window.setContentSize(Self.contentSize)
        window.delegate = self
        // 开着时：有新数据就重取（最多每 30 秒一次）；关掉时退订
        subscription = engine.subscribe(on: .main) { [weak self] change in
            MainActor.assumeIsolated { self?.engineChanged(change) }
        }
        model.onGenerateSummary = { [weak self] in self?.generateSummary() }
        model.onCancelSummary = { ClaudeCallCenter.shared.cancel() }
        model.onDeleteSummary = { [weak self] createdAt in self?.deleteSummary(createdAt: createdAt) }
        model.onReview = { [weak self] kind in self?.review(kind) }
        // ④ 跨会话：切到 ④ 时取一次、切走时补取 ⓪–③（tabChanged）；换项目重取；点会话在这个窗口里打开它的 ①，点评审的依据打开 ③
        model.onTabChange = { [weak self] tab in self?.tabChanged(tab) }
        model.onCrossProject = { [weak self] project in
            self?.model.crossProject = project
            self?.model.crossSelectedDay = nil
            self?.reloadCross()
        }
        model.onOpenSession = { [weak self] sid in self?.show(target: .session(sid), scope: nil, tab: .overview, on: nil) }
        model.onOpenReview = { [weak self] sid, episode in
            guard let self else { return }
            self.show(target: .session(sid), scope: nil, tab: .inspector, on: nil)
            if episode >= 0 { self.model.selectedEpisode = episode }
        }
        model.onCancelCall = { ClaudeCallCenter.shared.cancel() }
        model.onDeleteReview = { [weak self] kind in self?.deleteReview(kind) }
        // 摘要、评审交给 ClaudeCallCenter 跑（整个 App 一个）：开始、结束时同步按钮，这个会话的结束了就重取
        callObserver = NotificationCenter.default.addObserver(forName: .claudeCallChanged, object: nil, queue: .main) { [weak self] n in
            let sid = n.userInfo?["sessionId"] as? String, finished = n.userInfo?["finished"] as? Bool ?? false
            MainActor.assumeIsolated { self?.callChanged(sessionId: sid, finished: finished) }
        }
        crossCacheObserver = NotificationCenter.default.addObserver(forName: CrossSessionCache.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.crossCacheChanged() }
        }
    }

    // MARK: 生成摘要（第 7 步）、评审（第 4 阶段）
    //
    // 调用都交给 ClaudeCallCenter（整个 App 一个）：关窗口、换会话、换一轮都不取消，跑完存到点按钮时的会话、那一轮名下
    // （2026-11-08 方案第二版第 9 条；原来摘要在关窗口、换对象时停掉、不存）。这里只管读会话拼输入包、弹确认框、把状态同步到界面

    /// 窗口关掉了（关掉以后读完会话也不弹确认框）
    private var closed = false
    /// 确认框（自检里换成不弹框的）：参数是输入包和会话标题，确认了返回 true
    var confirmSummary: (SummaryPackage, String) -> Bool = { p, title in DetailWindowController.askToGenerate(p, title: title) }
    /// 评审的确认框（自检里换成不弹框的）：输入包、哪一个、会话标题、预计的加权 token
    var confirmReview: (ReviewPackage, ClaudeCallKind, String, Double) -> Bool = { p, kind, title, weighted in
        DetailWindowController.askToReview(p, kind: kind, title: title, weighted: weighted)
    }
    /// 找 claude、跑的地方（自检里换成假的 claude 和临时目录）
    var locateClaude: () -> URL? = { SummaryRunner.findClaude() }
    var summaryWorkspace: URL = SummaryWorkspace.base
    /// 找 CLAUDE.md 的主目录和 Claude Code 配置目录（自检里换成临时目录，不读真的）
    var claudeMdHome: String = FileManager.default.homeDirectoryForCurrentUser.path
    var claudeMdConfigDir: String? = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
    private var callObserver: NSObjectProtocol?
    /// ④ 的缓存（CrossSessionCache）有变化：没筛项目时把算好的填进 ④（2026-11-09）
    private var crossCacheObserver: NSObjectProtocol?

    /// 换了打开的对象、换了会话：正在读会话的那一步作废（读完不弹框）；正在跑的调用照常跑完、存好
    private func stopSummary() {
        model.summaryPreparing = false
        model.reviewPreparing = nil
        syncCallState()
    }

    /// 现在看的是哪个会话（整个窗口时没有：要先选一个会话）
    private var currentSessionId: String? {
        if case .session(let sid)? = model.data?.scope { return sid }
        return nil
    }

    /// ClaudeCallCenter 有变化（开始、结束）：同步按钮状态；这个会话的调用结束了就重取。开着 ④ 时重取 ④（评审的问题和建议跟着变；
    /// 第 5 步评审的可选项），这个会话的记一笔、切回 ⓪–③ 时补取
    private func callChanged(sessionId: String?, finished: Bool) {
        syncCallState()
        guard finished else { return }
        let mine = currentSessionId.map { sessionId == $0 } ?? false
        if model.tab == .crossSession {
            reloadCross()
            if mine { staleWhileCross = true }
        } else if mine {
            reload()
        }
    }

    /// 按钮状态、提示都照 ClaudeCallCenter（提示按会话和种类存在那里：换回这个会话、重开窗口时还在）
    private func syncCallState() {
        let center = ClaudeCallCenter.shared
        model.runningCall = center.current
        guard let sid = currentSessionId else {
            model.summaryRunning = false
            model.summaryError = nil
            model.reviewErrors = [:]
            return
        }
        model.summaryRunning = center.isRunning(.summary, sessionId: sid)
        let failures = center.failures(sessionId: sid)
        model.summaryError = failures[.summary]
        model.reviewErrors = failures.filter { $0.key != .summary }
    }

    /// 在界面上写一条提示（存在 ClaudeCallCenter：和调用失败的提示同一个地方）
    private func showProblem(_ kind: ClaudeCallKind, sessionId: String, _ message: String?) {
        ClaudeCallCenter.shared.setFailure(kind, sessionId: sessionId, message)
        syncCallState()
    }

    /// 读会话文件拼输入包（后台）→ 确认框写明是哪个会话、预计花多少 → 确认了才交给 ClaudeCallCenter 调用 claude → 存进库、重取
    private func generateSummary() {
        guard ClaudeCallCenter.shared.current == nil, !model.summaryPreparing, model.reviewPreparing == nil, let sid = currentSessionId else { return }
        showProblem(.summary, sessionId: sid, nil)
        guard let claude = locateClaude() else {
            showProblem(.summary, sessionId: sid, SummaryFailure.claudeNotFound.message)
            return
        }
        model.summaryPreparing = true
        let title = model.data?.title ?? String(sid.prefix(8))
        let engine = self.engine
        loadQueue.async {
            let input = engine.summaryInput(sessionId: sid)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // 读会话的这一会儿窗口关了、换了对象或会话、作废了：不弹确认框（停顿点 4 的评审指出）
                    guard self.model.summaryPreparing else { return }
                    self.model.summaryPreparing = false
                    guard !self.closed, self.currentSessionId == sid else { return }
                    guard let input else {
                        self.showProblem(.summary, sessionId: sid, "读不到这个会话")
                        return
                    }
                    let package = SummaryPackageBuilder.build(input)
                    guard self.confirmSummary(package, title) else { return }
                    guard !self.closed, self.currentSessionId == sid, ClaudeCallCenter.shared.current == nil else { return }
                    ClaudeCallCenter.shared.start(.summary, sessionId: sid, claude: claude, input: package.text,
                                                  workspace: self.summaryWorkspace, engine: engine) { data in
                        switch SummaryRunner.parse(data) {
                        case .success(let r):
                            do {
                                _ = try SummaryGenerator.save(r, sessionId: sid, engine: engine)
                                return .saved
                            } catch {
                                return .failed("摘要生成了，但存不进库：\(error.localizedDescription)", record: "save_failed")
                            }
                        case .failure(let f):
                            if case .claudeError = f { return .failed(f.message, record: "claude_error") }
                            return .failed(f.message, record: "bad_output")
                        }
                    }
                }
            }
        }
    }

    static func askToGenerate(_ p: SummaryPackage, title: String) -> Bool {
        let e = summaryEstimate(p)
        let alert = NSAlert()
        alert.messageText = "生成“\(title)”的摘要？"
        let rounds = p.omittedEpisodes > 0 ? "\(p.totalEpisodes) 轮里放了 \(p.includedEpisodes) 轮" : "\(p.totalEpisodes) 轮"
        let measured = SummaryEstimate.measuredCosts.map { String(format: "$%.4f", $0) }.joined(separator: "、")
        alert.informativeText = "预计约 \(e.cost.map { String(format: "$%.4f", $0) } ?? "—")（2026-11-08 实测两次：\(measured)）。"
            + "输入约 \(groupedNumber(e.input)) token：输入包 \(groupedNumber(p.text.count)) 字（\(rounds)；含给模型的要求那几行），"
            + "加上 claude 自己的提示约 \(groupedNumber(SummaryEstimate.claudeOverheadTokens))；"
            + "输出约 \(groupedNumber(e.output)) token（大部分是模型先思考）。按 Haiku 5.5 和 App 的价格表算。\n\n"
            + "会在后台调用本机的 claude（claude -p：不能用工具、不连 MCP、不留会话记录、思考强度 low），一般十几秒，最多 2 分钟，可以取消；"
            + "关掉窗口也会跑完、存好。摘要的花费不算进菜单栏的总额，在历史列表和这里看得到。"
        alert.addButton(withTitle: "生成")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// 评审一轮或整个会话：读会话拼输入包（后台）→ 确认框（预计、要发送什么，可以先看全文）→ 确认了才调用 → 存进库、重取
    private func review(_ kind: ClaudeCallKind) {
        guard kind != .summary, ClaudeCallCenter.shared.current == nil, model.reviewPreparing == nil, !model.summaryPreparing,
              let sid = currentSessionId, let data = model.data, let analysis = data.analysis else { return }
        showProblem(kind, sessionId: sid, nil)
        guard let claude = locateClaude() else {
            showProblem(kind, sessionId: sid, SummaryFailure.claudeNotFound.message)
            return
        }
        model.reviewPreparing = kind
        let title = data.title, engine = self.engine, home = claudeMdHome, configDir = claudeMdConfigDir
        loadQueue.async {
            let prepared = Self.prepareReview(kind, sessionId: sid, analysis: analysis, engine: engine, home: home, configDir: configDir)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.model.reviewPreparing == kind else { return }       // 作废了（换了会话）
                    self.model.reviewPreparing = nil
                    guard !self.closed, self.currentSessionId == sid else { return }
                    switch prepared {
                    case .failure(let why):
                        self.showProblem(kind, sessionId: sid, why.message)
                    case .success(let (package, promptId)):
                        let e = ReviewEstimate.estimate(package)
                        let weighted = engine.configuration.weights.weighted(["claude-haiku-5-5": TokenUsage(cacheWrite1h: e.input, output: e.output)])
                        guard self.confirmReview(package, kind, title, weighted) else { return }
                        guard !self.closed, self.currentSessionId == sid, ClaudeCallCenter.shared.current == nil else { return }
                        let promptChars = package.promptChars, episode = kind.episode ?? -1
                        ClaudeCallCenter.shared.start(kind, sessionId: sid, claude: claude, input: package.text,
                                                      workspace: self.summaryWorkspace, engine: engine) { out in
                            switch ReviewAnswerParser.parseOutput(out, promptChars: promptChars) {
                            case .failure(let why):
                                return .failed(why.message, record: why.isClaudeError ? "claude_error" : "bad_output")
                            case .success(let (answer, usage, reported)):
                                do {
                                    _ = try ReviewGenerator.save(answer, usage: usage, reported: reported, sessionId: sid, episode: episode,
                                                                 promptId: promptId, engine: engine)
                                    return .saved
                                } catch {
                                    return .failed("评审做完了，但存不进库：\(error.localizedDescription)", record: "save_failed")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// 拼评审的输入包（后台）：一轮的要这一轮已经结束；整个会话的照概况拼。返回输入包和评审时这一轮的 prompt_id
    nonisolated static func prepareReview(_ kind: ClaudeCallKind, sessionId sid: String, analysis: SessionAnalysis,
                                          engine: TokenEfficiencyEngine, home: String,
                                          configDir: String?) -> Result<(ReviewPackage, String?), CallProblem> {
        switch kind {
        case .review(let index):
            switch engine.reviewInput(sessionId: sid, episodeIndex: index) {
            case .failure(.fileGone): return .failure(CallProblem("读不到这一轮：会话文件已经被 Claude Code 清理"))
            case .failure(.fileChanged): return .failure(CallProblem("会话文件变了（被改写过），等 App 重新读过以后再评审"))
            case .failure: return .failure(CallProblem("读不到这一轮（会话可能刚重新读过，关掉窗口再打开试试）"))
            case .success(let input):
                guard input.finished else { return .failure(CallProblem("这一轮的回复还没结束，等它结束再评审")) }
                let metrics = analysis.episodes.first { $0.metrics.index == index }
                    .map { ReviewGenerator.metricsText($0, judgments: analysis.judgments) } ?? "（没有）"
                let package = ReviewPackageBuilder.episode(input, metrics: metrics,
                                                           claudeMd: ClaudeMdLoader.load(cwd: input.cwd, home: home, configDir: configDir))
                return .success((package, input.promptId))
            }
        case .sessionReview:
            guard let input = engine.summaryInput(sessionId: sid) else { return .failure(CallProblem("读不到这个会话")) }
            let m = ReviewGenerator.sessionMaterials(analysis, input: input)
            let package = ReviewPackageBuilder.session(overview: m.overview, rounds: m.rounds,
                                                       claudeMd: ClaudeMdLoader.load(cwd: engine.session(id: sid)?.cwd, home: home,
                                                                                     configDir: configDir))
            return .success((package, nil))
        case .summary:
            return .failure(CallProblem("不是评审"))
        }
    }

    /// 评审确认框的文字（标题、说明）：拆出来给自检核对
    static func reviewConfirmText(_ p: ReviewPackage, kind: ClaudeCallKind, title: String, weighted: Double) -> (title: String, body: String) {
        let e = ReviewEstimate.estimate(p)
        let what = kind == .sessionReview
            ? "这个会话的概况、每一轮 prompt 的开头（前 200 字）和指标"
            : "这一轮的 prompt 全文、前一条和下一条 prompt、工具调用的摘要（目标或命令的前 80 字、报错的前 300 字）、最后一段回复的前 500 字、思考的开头、指标"
        let md = p.claudeMd.isEmpty ? "没找到 CLAUDE.md" : "CLAUDE.md：" + p.claudeMd.map {
            "\(($0.path as NSString).abbreviatingWithTildeInPath)（\(groupedNumber($0.text.count)) 字" + ($0.text.count < $0.totalChars ? "，共 \(groupedNumber($0.totalChars)) 字" : "") + "）"
        }.joined(separator: "、")
        let measured = ReviewEstimate.measuredCosts.map { String(format: "$%.4f", $0) }.joined(separator: "、")
        var parts = [
            "预计约 \(e.cost.map { String(format: "$%.4f", $0) } ?? "—")，加权约 \(weightedText(weighted))。"
                + "输入约 \(groupedNumber(e.input)) token：输入包 \(groupedNumber(p.text.count)) 字（含给模型的要求那几行），"
                + "加上 claude 自己的提示约 \(groupedNumber(SummaryEstimate.claudeOverheadTokens))；输出约 \(groupedNumber(e.output)) token"
                + "。按 Haiku 5.5 和 App 的价格表算（2026-11-08 实测四次：\(measured)；1 小时内接着评审会便宜一些）。",
            "会发送：\(what)；\(md)。" + (kind == .sessionReview ? "粘贴的内容整段去掉，只有粘贴的轮次写“（粘贴的内容）”。"
                                                               : "粘贴的大段内容不发，只写“[粘贴了 N 字]”。"),
        ]
        if !p.notes.isEmpty { parts.append("放不下截掉的：" + p.notes.joined(separator: "；") + "。") }
        parts.append("经本机的 claude 发给 Anthropic（claude -p：不能用工具、不连 MCP、不留会话记录、思考强度 low）。prompt、工具调用和回复原本都在这个会话里发给过 Anthropic；"
                     + "CLAUDE.md 是现在的版本，可能和当时不同。一般几秒，最多 2 分钟，可以取消；关掉窗口也会跑完、存好。评审的花费不算进菜单栏的总额。")
        return (kind == .sessionReview ? "评审“\(title)”整个会话？" : "评审“\(title)”的第 \(kind.episode ?? 0) 轮？", parts.joined(separator: "\n\n"))
    }

    static func askToReview(_ p: ReviewPackage, kind: ClaudeCallKind, title: String, weighted: Double) -> Bool {
        let text = reviewConfirmText(p, kind: kind, title: title, weighted: weighted)
        while true {
            let alert = NSAlert()
            alert.messageText = text.title
            alert.informativeText = text.body
            alert.addButton(withTitle: "评审")
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "查看要发送的内容…")
            switch alert.runModal() {
            case .alertFirstButtonReturn: return true
            case .alertThirdButtonReturn: showPackage(p.text)
            default: return false
            }
        }
    }

    /// 「查看要发送的内容…」：整个输入包，只读
    static func showPackage(_ text: String) {
        let alert = NSAlert()
        alert.messageText = "要发送的内容（\(groupedNumber(text.count)) 字）"
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 560, height: 360))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let view = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        view.isEditable = false
        view.isSelectable = true
        view.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        view.string = text
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        scroll.documentView = view
        alert.accessoryView = scroll
        alert.addButton(withTitle: "返回")
        alert.runModal()
    }

    private func deleteSummary(createdAt: Date) {
        guard let sid = currentSessionId else { return }
        let engine = self.engine
        loadQueue.async {
            let failed = (try? engine.deleteSummary(sessionId: sid, createdAt: createdAt)) == nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.showProblem(.summary, sessionId: sid, failed ? "删不掉这段摘要" : nil)
                    self.reload()
                }
            }
        }
    }

    /// 删掉这一轮（或整个会话）的全部评审
    private func deleteReview(_ kind: ClaudeCallKind) {
        guard let sid = currentSessionId, let episode = kind.episode else { return }
        let engine = self.engine
        loadQueue.async {
            let failed = (try? engine.deleteReviews(sessionId: sid, episode: episode)) == nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.showProblem(kind, sessionId: sid, failed ? "删不掉这条评审" : nil)
                    self.reload()
                }
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    var isOpen: Bool { window?.isVisible == true }

    /// 打开（已经开着就换内容、提到最前）。先激活 App：App 没有 Dock 图标，不激活的话窗口拿不到焦点
    func show(target: DetailTarget, scope: DetailScope?, tab: DetailTab, on screen: NSScreen?) {
        let wasCrossOnly = model.crossOnly
        model.crossOnly = false
        if model.target != target || model.scope != scope || wasCrossOnly {
            model.target = target
            model.scope = scope
            model.data = nil
            model.failed = false
            model.resetSelection()          // 换了打开的对象：上一个的高亮、选中的轮次不留着（停顿点 3 的评审指出）
            stopSummary()                   // 正在读会话拼输入包的作废；正在跑的调用照常跑完、存好
        }
        model.tab = tab
        // 从 ④ 点会话、点评审的一轮离开（不经过切标签）：和切走一样，排好的那次 ④ 重取作废；下面的 reload() 就是补取
        // （第 5 步复查指出）
        if tab != .crossSession {
            pendingCross?.cancel()
            pendingCross = nil
            staleWhileCross = false
        }
        guard let window else { return }
        if !window.isVisible, let visible = (screen ?? NSScreen.main)?.visibleFrame {
            let size = window.frame.size
            window.setFrameOrigin(NSPoint(x: (visible.midX - size.width / 2).rounded(),
                                          y: (visible.maxY - max(0, visible.height - size.height) / 3 - size.height).rounded()))
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        reload()
        if tab == .crossSession { reloadCross() }
    }

    private func select(scope: DetailScope) {
        guard scope != model.data?.scope else { return }
        model.scope = scope
        model.resetSelection()              // 换了会话，轮次的编号是另一套
        stopSummary()
        reload()
    }

    // MARK: ④ 跨会话（第 5 阶段）

    private var crossGeneration = 0
    private var lastCrossLoad = Date.distantPast
    private var pendingCross: DispatchWorkItem?
    /// 待在 ④ 时，打开的对象有了新数据（或它的调用跑完了）：切回 ⓪–③ 时补取一次（2026-11-09 第 5 步评审中 2：
    /// 原来 ④ 时直接跳过、切回去也不补，要等这个会话再有新数据）
    private var staleWhileCross = false
    /// ④ 用的日历（nil = 取数时的 Calendar.current，换了时区下一次就跟上）和“现在”（自检里换成固定的）
    var crossCalendar: Calendar?
    var crossNow: () -> Date = { Date() }

    /// 有没有排好、还没跑的那次 ④ 重取（自检看 30 秒限频和切走就停用）
    var hasPendingCross: Bool { pendingCross != nil }

    /// 切标签：切到 ④ 取一次；从 ④ 切走时，排好的那次 ④ 重取作废（切走就停），待在 ④ 时有新数据的话补取 ⓪–③
    private func tabChanged(_ tab: DetailTab) {
        if tab == .crossSession {
            reloadCross()
            return
        }
        pendingCross?.cancel()
        pendingCross = nil
        if staleWhileCross {
            staleWhileCross = false
            reload()
        }
    }

    /// 从会话历史的「跨会话模式…」打开：没有打开的会话或窗口，只有 ④（方案第二版第 5 条）
    func showCrossOnly(on screen: NSScreen?) {
        model.crossOnly = true
        model.tab = .crossSession
        model.data = nil
        model.failed = false
        model.resetSelection()
        stopSummary()
        // 在途的那次 reload 回来也不用（不然窗口标题会变回旧会话的名字；评审的可选项）
        pendingReload?.cancel()
        pendingReload = nil
        loadGeneration += 1
        model.loading = false
        staleWhileCross = false
        guard let window else { return }
        if !window.isVisible, let visible = (screen ?? NSScreen.main)?.visibleFrame {
            let size = window.frame.size
            window.setFrameOrigin(NSPoint(x: (visible.midX - size.width / 2).rounded(),
                                          y: (visible.maxY - max(0, visible.height - size.height) / 3 - size.height).rounded()))
        }
        window.title = "Claude 用量 · 跨会话"
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        reloadCross()
    }

    /// ④ 的数据：在后台取，取完回主线程画；只认最后一次的结果。没筛项目时用共用的缓存（2026-11-09 用户定）：先显示存的
    /// （会话历史窗口或上次打开时算好的），再在后台补新数据，算完由缓存的通知填进来；按项目筛的照旧在这里算
    func reloadCross() {
        pendingCross?.cancel()
        pendingCross = nil
        lastCrossLoad = Date()
        crossGeneration += 1                 // 在算的按项目筛的那次，回来也不用
        let generation = crossGeneration, engine = self.engine, project = model.crossProject
        let calendar = crossCalendar ?? .current
        if project == nil {
            crossCacheChanged()
            CrossSessionCache.shared.refresh(engine: engine, calendar: calendar, now: crossNow, urgent: true)
            crossCacheChanged()              // 更新“正在后台更新”的标记（开始算的通知可能在上一行里已经发过）
            return
        }
        let now = crossNow()
        model.crossUpdating = true
        loadQueue.async {
            let report = CrossSessionReport.build(engine: engine, project: project, now: now, calendar: calendar)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard generation == self.crossGeneration else { return }
                    self.model.cross = report
                    self.model.crossUpdating = false
                }
            }
        }
    }

    /// 自检用：等详情窗口的取数队列把排着的做完（之后回主线程的那一步要再让主线程转一下）
    func waitForLoadQueue() { loadQueue.sync {} }

    /// 自检用：挡住取数队列（之后排的都等着），返回放行的闭包（一定要调）
    func holdLoadQueueForSelfTest() -> () -> Void {
        let gate = DispatchSemaphore(value: 0)
        loadQueue.async { gate.wait() }
        return { gate.signal() }
    }

    /// 缓存里有这个引擎算好的、没筛项目时：填进 ④（和现在显示的一样就不动）；“正在后台更新”的标记跟着缓存
    private func crossCacheChanged() {
        guard model.crossProject == nil else { return }
        let updating = CrossSessionCache.shared.isComputing(for: engine)
        if model.crossUpdating != updating { model.crossUpdating = updating }
        guard let r = CrossSessionCache.shared.report(for: engine),
              r.project == nil, model.cross?.project != nil || model.cross?.loadedAt != r.loadedAt else { return }
        model.cross = r
    }

    /// 在后台取数，取完回主线程画。同时只认最后一次的结果
    func reload() {
        guard !model.crossOnly else { return }       // 跨会话模式没有打开的对象
        pendingReload?.cancel()
        pendingReload = nil
        lastLoadStarted = Date()
        loadGeneration += 1
        let generation = loadGeneration
        let target = model.target, scope = model.scope, engine = self.engine
        model.loading = true
        loadQueue.async {
            let data = DetailLoader.load(engine: engine, target: target, scope: scope)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard generation == self.loadGeneration else { return }
                    self.model.loading = false
                    self.model.data = data
                    self.model.failed = data == nil
                    if let data { self.window?.title = "Claude 用量 · \(data.title)" }
                    self.syncCallState()
                }
            }
        }
    }

    /// 引擎读到新数据：这个窗口的会话有新内容才重取，离上次重取不到 30 秒就等到 30 秒再取
    private func engineChanged(_ change: ChangeSet) {
        guard isOpen else { return }
        let mine: Set<String> = {
            switch model.target {
            case .session(let sid): return [sid]
            case .window: return Set(model.data?.sessions.map(\.id) ?? [])
            }
        }()
        let concernsMine = !model.crossOnly && (!change.sessionIds.isDisjoint(with: mine) || mine.isEmpty)
        // ④ 开着时：有新数据最多每 30 秒重取一次 ④ 自己的数据，不连带重取当前会话（方案第二版第 6 条）；
        // 当前会话有新数据只记一笔，切回 ⓪–③ 时补取（tabChanged）
        if model.tab == .crossSession {
            if concernsMine { staleWhileCross = true }
            if pendingCross == nil {
                let wait = max(0, Self.reloadInterval - Date().timeIntervalSince(lastCrossLoad))
                let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.reloadCross() } }
                pendingCross = work
                DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
            }
            return
        }
        guard concernsMine, pendingReload == nil else { return }
        let wait = max(0, Self.reloadInterval - Date().timeIntervalSince(lastLoadStarted))
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.reload() } }
        pendingReload = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    func windowWillClose(_ notification: Notification) {
        subscription?.cancel()
        subscription = nil
        pendingReload?.cancel()
        pendingReload = nil
        pendingCross?.cancel()
        pendingCross = nil
        // 正在跑的摘要、评审不停（钱多半已经花了）：ClaudeCallCenter 跑完照样存，下次打开看得到（方案第二版第 9 条）
        if let callObserver { NotificationCenter.default.removeObserver(callObserver) }
        callObserver = nil
        if let crossCacheObserver { NotificationCenter.default.removeObserver(crossCacheObserver) }
        crossCacheObserver = nil
        closed = true
        onClose?()
    }
}

/// 测试副本才认的启动参数 `--test-open-detail <会话 ID>`（history-ui 第 3 步还没有正式入口时用）：引擎回填完就打开这个会话的详情。
/// 照 `--test-backfill-timeout` 的做法，正式版、其他 Bundle ID、没有 Bundle ID 的草稿都不认
func testOpenDetailSession(bundleID: String?, arguments: [String]) -> String? {
    guard bundleID == TestCopy.bundleID, let i = arguments.firstIndex(of: "--test-open-detail"), i + 1 < arguments.count,
          !arguments[i + 1].isEmpty, !arguments[i + 1].hasPrefix("--") else { return nil }
    return arguments[i + 1]
}

// MARK: - 自检（--selftest）：详情窗口的数字和引擎逐项相同

func runDetailWindowSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    /// 两种加法顺序算出来的加权 token 只差浮点数最后几位（值在 1e3–1e9 之间）：差不超过 1e-9 倍算相同
    func close(_ a: Double, _ b: Double) -> Bool { abs(a - b) <= 1e-9 * max(1, abs(a), abs(b)) }

    let fx: DetailFixture
    do { fx = try DetailFixture.make(retentionDays: 2, extraOldSession: true) } catch {
        check("建假数据：\(error)", false)
        return false
    }
    defer { fx.cleanup() }
    let engine = fx.engine
    let weights = engine.configuration.weights

    // 一个会话：⓪ ① 和引擎的原始结果逐项相同
    guard let d = DetailLoader.load(engine: engine, target: .session(fx.first), scope: nil),
          let s = engine.session(id: fx.first), let a = engine.analysis(sessionId: fx.first),
          let digest = engine.sessionDigest(sessionId: fx.first) else {
        check("取第一个会话的详情", false)
        return false
    }
    var byModel = s.mainUsageByModel
    byModel.merge(s.subagents.usageByModel, uniquingKeysWith: +)
    let raw = byModel.values.reduce(TokenUsage.zero, +)
    check("⓪ 一个会话：标题、路径、原始四项、加权、子 agent、轮次和引擎的会话汇总相同（加权差不超过 1e-9 倍：加法顺序不同）",
          d.title == "给示例程序加导出功能" && d.path == "/Users/fixture/Projects/demo-app"
            && d.tokens.input == raw.input && d.tokens.output == raw.output && d.tokens.cacheWrite == raw.cacheWrite
            && d.tokens.cacheRead == raw.cacheRead && d.tokens.raw == raw.raw && close(d.tokens.weighted, s.weighted)
            && d.subagents == 1 && s.subagents.count == 1 && d.episodes == s.episodes && d.episodes == 4)
    check("⓪ 做了什么：第一条 prompt、改过的文件、按工具名的调用次数和报错数、活跃时长和引擎的会话概要相同",
          d.digest?.firstPrompt == digest.firstPrompt && digest.firstPrompt == "看一下 Export.swift 现在怎么写的"
            && d.digest?.editedFiles == ["Export.swift": 1] && d.digest?.tools["Bash"]?.calls == 3 && d.digest?.tools["Bash"]?.errors == 1
            && d.digest?.tools["Read"]?.calls == 2 && d.activeSeconds == digest.activeSeconds)
    let shares = d.models.reduce(0) { $0 + $1.share }
    check("⓪ 模型：按加权排，Opus 5.5 在前、子 agent 的 Haiku 5.5 在后，占比加起来是 1",
          d.models.map(\.model) == ["claude-opus-5-5", "claude-haiku-5-5"] && abs(shares - 1) < 1e-12
            && close(d.models[0].weighted, weights.weighted(["claude-opus-5-5": byModel["claude-opus-5-5"]!])))
    if let o = d.overview {
        let later = a.judgments.filter { $0.category == .overwrittenLater }
        let dead = a.judgments.filter { $0.category == .deadEnd }
        check("① 一个会话：加权合计、各类别、判定数、未分析、记录外估算、浪费最多的 3 个、可疑数和引擎的分析（tecli report 第一节）逐项相同",
              o.weighted == a.weighted && o.byCategory == a.byCategory && o.judgmentCounts == a.judgmentCounts
                && o.unanalyzedWeighted == a.unanalyzedWeighted && o.offRecordTokens == a.offRecordTokens
                && o.topRequests.map(\.requestId) == a.topRequests.map(\.requestId)
                && o.suspiciousEpisodes == a.suspiciousEpisodes && o.episodes == a.episodes.count
                && o.deadEnd.count == dead.count && o.overwrittenLater.count == later.count
                && o.analyzedWeighted == a.analyzedWeighted && o.wasteWeighted == a.wasteWeighted && !o.isRollup)
        check("① 假会话里有冗余读取、报错重试、用户中断，第 2 轮被纠正、被中断、标了可疑；记录外估算有数（标“估算”）",
              (o.byCategory[.redundantRead] ?? 0) > 0 && (o.byCategory[.toolError] ?? 0) > 0 && (o.byCategory[.userInterrupt] ?? 0) > 0
                && o.correctedEpisodes == 1 && o.interruptedEpisodes == 1 && o.suspiciousEpisodes >= 1 && o.offRecordTokens > 0
                && o.topRequests.count == 3)
    } else {
        check("① 一个会话：没有分析结果", false)
    }

    // 一个窗口（两个会话先后用）：默认看整个窗口，① 和卡片上效率那一行用的引擎 efficiencySummaries（窗口的查询）逐位相同
    let fxEntry = engine.windowHistory(from: fx.windowOpened, to: fx.windowOpened.addingTimeInterval(1)).first { $0.id == fx.windowID }
    if let w = DetailLoader.load(engine: engine, target: .window(id: fx.windowID, openedAt: fx.windowOpened), scope: nil),
       let o = w.overview, let fxEntry, let e = engine.efficiencySummaries([DetailLoader.efficiencyQuery(fxEntry)]).summaries[fx.windowID] {
        check("① 整个窗口：有效、浪费、携带、各类别之和、轮次、可疑数和引擎 efficiencySummaries 的窗口查询（效率那一行）逐位相同",
              w.scope == .whole && w.sessions.map(\.id) == [fx.first, fx.second]
                && o.effectiveWeighted == e.effectiveWeighted && o.wasteWeighted == e.wasteWeighted
                && o.carryWeighted == e.carryWeighted && o.analyzedWeighted == e.analyzedWeighted
                && o.episodes == e.episodes && o.suspiciousEpisodes == e.suspiciousEpisodes && o.effectiveRatio == e.effectiveRatio)
        let entry = engine.windowHistory(from: fx.windowOpened, to: fx.windowOpened.addingTimeInterval(1)).first { $0.id == fx.windowID }
        check("⓪ 整个窗口：token、时长、活跃时长、会话列表和引擎的窗口历史相同",
              entry != nil && w.tokens == DetailTokens(entry!.usageByModel, weights: weights)
                && w.totalDuration == entry!.duration && w.activeSeconds == entry!.activeSeconds && w.sessions.count == 2
                && w.sessions[0].weighted == entry!.sessions[0].weighted)
    } else {
        check("取窗口的详情、引擎的 efficiencySummaries", false)
    }
    if let w2 = DetailLoader.load(engine: engine, target: .window(id: fx.windowID, openedAt: fx.windowOpened),
                                  scope: .session(fx.second)),
       let a2 = engine.analysis(sessionId: fx.second) {
        check("窗口里选第二个会话：标题是它自己的，① 是它整个会话的分析", w2.scope == .session(fx.second)
              && w2.title == "导出加上表头" && w2.overview?.byCategory == a2.byCategory && w2.sessions.count == 2)
    } else {
        check("窗口里选第二个会话", false)
    }

    // ② 时间线、③ Prompt 检查器（第 4 步）
    if let t = d.timeline, let parts = a.requestParts {
        let requests = engine.requests(sessionId: fx.first)
        check("② 时间线：根数等于请求数（\(requests.count) 条，主线程加子 agent），按时间先后；每段的类别和数都来自引擎的逐条请求分量",
              !t.byEpisode && t.count == requests.count && t.requests.map(\.requestId) == parts.map(\.requestId)
                && t.segments.allSatisfy { s in parts[s.x - 1].parts[s.category] == s.value })
        let counted: Set<WasteCategory> = [.toolError, .redundantRead, .overturnedEdit, .cacheRebuild]
        let byID = Dictionary(uniqueKeysWithValues: parts.map { ($0.requestId, $0) })
        let mismatched = a.judgments.filter { counted.contains($0.category) && $0.weighted > 0 }
            .filter { j in (j.requestId.flatMap { byID[$0] }?.parts[j.category] ?? 0) <= 0 }
        check("② 颜色和判定的类别一致：报错重试、冗余读取等每条判定的那条请求，时间线上都有这一类的一段（对不上的 \(mismatched.count) 条）",
              mismatched.isEmpty && t.segments.contains { $0.category == .toolError } && t.segments.contains { $0.category == .redundantRead })
        let prompts = t.marks.filter { $0.kind == .prompt }
        check("② 竖线和引擎记录一致：每轮开始一条（\(prompts.count)）、纠正 \(a.corrections.count) 条、中断的请求各一条",
              prompts.count == a.episodes.filter { $0.metrics.start != .preamble }.count && prompts.map(\.episode) == [0, 1, 2, 3]
                && t.marks.filter { $0.kind == .correction }.count == a.corrections.count
                && t.marks.filter { $0.kind == .interrupt }.count == parts.filter { $0.status == .interrupted }.count)
        check("③ 检查器：每轮一行（\(a.episodes.count) 轮），prompt 的前 60 字现读会话文件；第 0 轮就是第一条 prompt",
              d.previews.count == a.episodes.count && d.previews[0] == "看一下 Export.swift 现在怎么写的"
                && d.previews[3]?.hasPrefix("我是说分隔符放进设置里") == true && !d.filesGone)
    } else {
        check("② 时间线：没有数据", false)
    }
    // 会话文件被清理以后：现读的 prompt 都没有了，第一条照样来自库
    let firstFile = fx.root.appendingPathComponent("projects/-Users-fixture-Projects-demo-app/\(fx.first).jsonl")
    let moved = fx.root.appendingPathComponent("moved-away.jsonl")
    if (try? FileManager.default.moveItem(at: firstFile, to: moved)) != nil {
        if let gone = DetailLoader.load(engine: engine, target: .session(fx.first), scope: nil) {
            check("③ 会话文件被清理以后：读不到每轮的 prompt，标明文件已被清理；第一条 prompt 照样来自库",
                  gone.previews.isEmpty && gone.filesGone && gone.digest?.firstPrompt == "看一下 Export.swift 现在怎么写的")
        } else {
            check("③ 会话文件被清理以后：取不到详情", false)
        }
        try? FileManager.default.moveItem(at: moved, to: firstFile)
    } else {
        check("③ 会话文件被清理以后：挪不走假会话的文件", false)
    }

    // 只剩汇总的会话（保留期 2 天，五天前的那个被转成了汇总）
    let oldID = "00000000-0000-4000-8000-00000000d0aa"
    if let old = DetailLoader.load(engine: engine, target: .session(oldID), scope: nil) {
        check("只剩汇总的会话：标“只剩汇总”，没有“浪费最多的 3 个请求”和逐条判定，类别合计照常，第一条 prompt 来自库",
              old.isRollup && old.overview?.isRollup == true && old.overview?.topRequests.isEmpty == true
                && old.overview?.judgments.isEmpty == true && (old.overview?.weighted ?? 0) > 0
                && old.digest?.firstPrompt == "看一下 Export.swift 现在怎么写的")
        check("② 只剩汇总的会话：时间线改成按轮次的柱子（\(old.timeline?.count ?? 0) 轮），竖线只有轮次开始和纠正；③ 没有现读的 prompt",
              old.timeline?.byEpisode == true && old.timeline?.count == old.analysis?.episodes.count
                && old.timeline?.marks.allSatisfy { $0.kind == .prompt || $0.kind == .correction } == true && old.previews.isEmpty)
    } else {
        check("只剩汇总的会话：取不到", false)
    }
    check("找不到的会话、找不到的窗口：返回 nil（窗口里写“找不到”）",
          DetailLoader.load(engine: engine, target: .session("no-such-session"), scope: nil) == nil
            && DetailLoader.load(engine: engine, target: .window(id: "1-1", openedAt: Date()), scope: nil) == nil)
    check("--test-open-detail：只有测试副本认，正式版、其他 Bundle ID、没有 Bundle ID 的草稿不认；没写会话不认",
          testOpenDetailSession(bundleID: TestCopy.bundleID, arguments: ["x", "--test-open-detail", "abc"]) == "abc"
            && ["local.claude-usage-bar.other", "local.claude-usage-bar", nil].allSatisfy {
                testOpenDetailSession(bundleID: $0, arguments: ["x", "--test-open-detail", "abc"]) == nil }
            && testOpenDetailSession(bundleID: TestCopy.bundleID, arguments: ["x", "--test-open-detail"]) == nil
            && testOpenDetailSession(bundleID: TestCopy.bundleID, arguments: ["x", "--test-open-detail", "--test-panel"]) == nil)
    check("标题规则和卡片一样：自己起的名字 > Claude Code 的标题 > 自动起的名字 > 文件夹名",
          DetailLoader.windowTitle(name: "我的", nameSource: nil, aiTitle: "标题", cwd: "/a/b") == "我的"
            && DetailLoader.windowTitle(name: "我的", nameSource: "hook", aiTitle: "标题", cwd: "/a/b") == "我的"
            && DetailLoader.windowTitle(name: "auto", nameSource: "auto", aiTitle: "标题", cwd: "/a/b") == "标题"
            && DetailLoader.windowTitle(name: "auto", nameSource: "auto", aiTitle: nil, cwd: "/a/b") == "auto"
            && DetailLoader.windowTitle(name: nil, nameSource: nil, aiTitle: nil, cwd: "/a/b") == "b"
            && DetailLoader.windowTitle(name: nil, nameSource: nil, aiTitle: nil, cwd: nil) == "Claude Code")

    // 停顿点 3 的评审以后加的（2026-11-07）
    if let w1 = DetailLoader.load(engine: engine, target: .window(id: fx.windowID, openedAt: fx.windowOpened),
                                  scope: .session(fx.first)) {
        check("窗口里选第一个会话（不是最后一个）：标题是它自己的“给示例程序加导出功能”，不是窗口的（最后一个会话的标题）",
              w1.scope == .session(fx.first) && w1.title == "给示例程序加导出功能")
    } else {
        check("窗口里选第一个会话", false)
    }
    let positions = (0..<4).map { (mark: TimelineMark(id: $0, x: $0 * 10 + 1, kind: .prompt, episode: $0), x: CGFloat($0) * 100) }
    check("② 点 prompt 竖线按屏幕上的距离算：离竖线 \(Int(DetailTimeline.tapTolerance))pt 以内点中最近的那条，再远就不算（和柱子多宽无关）",
          DetailTimeline.promptMark(near: 203, positions: positions)?.episode == 2
            && DetailTimeline.promptMark(near: 196, positions: positions)?.episode == 2
            && DetailTimeline.promptMark(near: 150, positions: positions) == nil
            && DetailTimeline.promptMark(near: -6, positions: positions) == nil)
    check("活跃时长：0 秒写“0 分钟”、不到 1 分钟写“不到 1 分钟”，其余和总时长同一个写法",
          activeDurationText(0) == "0 分钟" && activeDurationText(20) == "不到 1 分钟" && activeDurationText(61) == durationText(61))
    // 共用会话、打开期间又重叠的窗口：后打开的窗口 4343 也用第二个会话，第二个会话的轮次算给它；
    // 4242 的 ① 只剩第一个会话的轮次，两个窗口加起来不重复，都和引擎的窗口查询逐位相同
    if let entry = engine.windowHistory(from: fx.windowOpened, to: fx.windowOpened.addingTimeInterval(1)).first(where: { $0.id == fx.windowID }),
       let closed = entry.closedAt {
        let laterOpened = closed.addingTimeInterval(-600), laterID = "4343-\(Int(laterOpened.timeIntervalSince1970 * 1000))"
        let later = WindowRecord(id: laterID, pid: 4343, openedAt: laterOpened, closedAt: closed.addingTimeInterval(600),
                                 closeObserved: true, cwd: "/Users/fixture/Projects/demo-app", kind: "interactive", entrypoint: "cli",
                                 sessions: [fx.second])
        try? engine.recordWindowsSync([later], at: closed.addingTimeInterval(600))
        let secondRounds = engine.analysis(sessionId: fx.second)?.episodes
            .filter { ($0.metrics.startTime ?? .distantPast) >= laterOpened.addingTimeInterval(-1) }.count ?? 0
        let firstRounds = engine.analysis(sessionId: fx.first)?.episodes
            .filter { ($0.metrics.startTime ?? .distantPast) >= fx.windowOpened.addingTimeInterval(-1) }.count ?? 0
        let w = DetailLoader.load(engine: engine, target: .window(id: fx.windowID, openedAt: fx.windowOpened), scope: nil)
        let laterEntry = engine.windowHistory(from: laterOpened, to: laterOpened.addingTimeInterval(1)).first { $0.id == laterID }
        let mine = engine.efficiencySummaries([DetailLoader.efficiencyQuery(entry)]).summaries[fx.windowID]
        let theirs = laterEntry.flatMap { engine.efficiencySummaries([DetailLoader.efficiencyQuery($0)]).summaries[laterID] }
        check("共用会话、时间又重叠的窗口：第二个会话的 \(secondRounds) 轮算给后打开的窗口，原来的窗口 ① 只剩第一个会话的 \(firstRounds) 轮"
              + "（实际 \(w?.overview?.episodes ?? -1) 轮），和引擎的窗口查询逐位相同；两个窗口的轮次加起来不重复",
              secondRounds > 0 && w?.overview?.episodes == firstRounds && mine?.episodes == firstRounds
                && w?.overview?.analyzedWeighted == mine?.analyzedWeighted && w?.efficiency == mine
                && theirs?.episodes == secondRounds)
    } else {
        check("共用会话、时间又重叠的窗口：取不到窗口历史", false)
    }
    print(ok ? "详情窗口全部通过" : "详情窗口有失败")
    return ok
}

// MARK: - 命令行：--dump-detail（只读，临时库）

/// 和 tecli 一样的数字写法（--dump-detail 的 ① 那一节和 tecli report 第一节逐行对）
private func tecliFmt(_ x: Double, _ digits: Int) -> String { String(format: "%.\(digits)f", x) }
private func tecliInt(_ n: Int) -> String {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    return f.string(from: NSNumber(value: n)) ?? String(n)
}
private func tecliPad(_ s: String, _ w: Int, left: Bool = false) -> String {
    let width = s.unicodeScalars.reduce(0) { $0 + ($1.value > 0x2E80 ? 2 : 1) }
    let fill = String(repeating: " ", count: max(0, w - width))
    return left ? s + fill : fill + s
}

/// 详情窗口的数字（--dump-detail）：⓪ 只打数字；titles 为 true 时才打标题和第一条 prompt。
/// ① 那一节的写法和 tecli report 第一节一样（一个会话时逐行相同；整个窗口时是窗口打开以后的轮次）
func detailDumpText(_ d: DetailData, titles: Bool) -> String {
    var out: [String] = []
    switch d.target {
    case .session(let sid): out.append("会话 \(sid)")
    case .window(let id, _): out.append("窗口 \(id)" + (d.scope == .whole ? "（整个窗口，\(d.sessions.count) 个会话）" : ""))
    }
    if titles {
        out.append("标题 \(d.title)")
        if let p = d.digest?.firstPrompt { out.append("第一条 prompt \(p)") }
    }
    out.append("⓪ token：输入 \(d.tokens.input)，输出 \(d.tokens.output)，缓存写入 \(d.tokens.cacheWrite)，缓存读取 \(d.tokens.cacheRead)，"
               + "原始合计 \(d.tokens.raw)，加权 \(tecliFmt(d.tokens.weighted, 1))，缓存读取占 \(tecliFmt(d.tokens.cacheReadShare * 100, 1))%")
    out.append("⓪ 模型：" + d.models.map { "\($0.model) 加权 \(tecliFmt($0.weighted, 1))（\(tecliFmt($0.share * 100, 1))%）" }.joined(separator: "；"))
    out.append("⓪ 时长：总 \(d.totalDuration.map { tecliFmt($0, 0) } ?? "-") 秒，活跃 \(d.activeSeconds.map { tecliFmt($0, 0) } ?? "-") 秒；"
               + "子 agent \(d.subagents.map(String.init) ?? "-")，轮次 \(d.episodes.map(String.init) ?? "-")")
    if let g = d.digest {
        out.append("⓪ 改过的文件：\(g.editedFiles.count) 个（\(g.editedFiles.values.reduce(0, +)) 次）"
                   + (titles ? "：" + g.editedFiles.keys.sorted().joined(separator: "、") : ""))
        out.append("⓪ 工具：" + g.tools.keys.sorted().map { "\($0) \(g.tools[$0]!.calls)/\(g.tools[$0]!.errors)" }.joined(separator: "，"))
    }
    if !d.sessions.isEmpty {
        out.append("窗口里的会话：" + d.sessions.map { "\($0.id.prefix(8)) 加权 \(tecliFmt($0.weighted, 1))" }.joined(separator: "；"))
    }
    if let o = d.overview {
        out.append("")
        out.append("加权合计 \(tecliFmt(o.weighted, 0))（额度估算，以普通输入 token 为 1）")
        out.append("")
        out.append("一、浪费分类汇总（各类别 + 未分析 = 加权合计；占比都以加权合计为分母）")
        out.append([tecliPad("类别", 14, left: true), tecliPad("加权", 12), tecliPad("占比", 7), tecliPad("判定数", 6), tecliPad("可靠度", 6)].joined(separator: " "))
        for c in WasteCategory.allCases where c != .deadEnd && c != .overwrittenLater {
            let v = o.byCategory[c] ?? 0
            let n = o.judgmentCounts[c] ?? 0
            guard v > 0 || n > 0 else { continue }
            out.append([tecliPad(c.title, 14, left: true), tecliPad(tecliFmt(v, 0), 12),
                        tecliPad(tecliFmt(o.weighted > 0 ? v / o.weighted * 100 : 0, 1) + "%", 7),
                        tecliPad(c == .effective ? "-" : String(n), 6), tecliPad(c == .effective ? "-" : c.reliability, 6)].joined(separator: " "))
        }
        if o.unanalyzedWeighted > 0 || o.unanalyzedReplies > 0 {
            out.append([tecliPad("未分析（无请求记录）", 14, left: true), tecliPad(tecliFmt(o.unanalyzedWeighted, 0), 12),
                        tecliPad(tecliFmt(o.weighted > 0 ? o.unanalyzedWeighted / o.weighted * 100 : 0, 1) + "%", 7),
                        tecliPad("\(o.unanalyzedReplies) 条回复", 6), tecliPad("-", 6)].joined(separator: " "))
        }
        let sumCheck = o.byCategory.values.reduce(0, +)
        out.append("  浪费合计 \(tecliFmt(o.wasteWeighted, 0))，浪费占比 \(tecliFmt(o.wasteRatio * 100, 1))%（分母是加权合计减去未分析：\(tecliFmt(o.analyzedWeighted, 0))），"
                   + "各类别之和 \(tecliFmt(sumCheck, 0))，加上未分析 \(tecliFmt(sumCheck + o.unanalyzedWeighted, 0))")
        if o.unanalyzedReplies > 0 {
            out.append("  未分析：fork 出来的子 agent 自己的回复，它的文件里不记 api-request，还原不了上下文，所以不归入任何类别")
        }
        out.append("  跨 episode 被整文件覆盖的编辑（可能是需求变化，可靠度低，不计入合计）：\(o.overwrittenLater.count) 条，涉及 \(tecliFmt(o.overwrittenLater.weighted, 0)) 加权")
        out.append("  死路探索（可靠度低，不计入合计）：\(o.deadEnd.count) 条，涉及 \(tecliFmt(o.deadEnd.weighted, 0)) 加权")
        out.append("  被中断请求的记录外估算（不计入合计）：输入约 \(tecliInt(o.offRecordTokens)) token")
        if !o.estimateNotes.isEmpty {
            out.append("  带估算标注的判定：" + o.estimateNotes.map { "\($0.note) \($0.count) 条" }.joined(separator: "，"))
        }
        if let b = o.baseline {
            out.append("  可疑标记基准（你所有 \(b.episodes) 个 episode）：浪费占比 75 分位 \(tecliFmt(b.wasteRatioPercentile * 100, 1))%，加权 75 分位 \(tecliFmt(b.weightedPercentile, 0))")
        }
        out.append("")
        out.append("① 有效率 \(o.effectiveRatio.map { tecliFmt($0 * 100, 1) + "%" } ?? "-")（有效 \(tecliFmt(o.effectiveWeighted, 0)) ÷ 各类别之和 \(tecliFmt(o.analyzedWeighted, 0))），"
                   + "携带 \(tecliFmt(o.carryWeighted, 0))，可疑 \(o.suspiciousEpisodes) / \(o.episodes) 轮，被纠正 \(o.correctedEpisodes)，被中断 \(o.interruptedEpisodes)")
        out.append("① 浪费最多的请求：" + (o.topRequests.isEmpty ? "没有" : o.topRequests.map { "#\($0.sequence) 浪费 \(tecliFmt($0.waste, 0))" }.joined(separator: "；")))
    }
    if let e = d.efficiency {
        out.append("引擎 efficiencySummary：有效 \(tecliFmt(e.effectiveWeighted, 3))、浪费 \(tecliFmt(e.wasteWeighted, 3))、携带 \(tecliFmt(e.carryWeighted, 3))、"
                   + "各类别之和 \(tecliFmt(e.analyzedWeighted, 3))、可疑 \(e.suspiciousEpisodes) / \(e.episodes) 轮")
    }
    out.append("取数用了 \(tecliFmt(d.loadSeconds * 1000, 0)) 毫秒")
    return out.joined(separator: "\n")
}

// MARK: - --render：详情窗口的图（假会话，宽、窄 × 浅、深）

/// SwiftUI 的视图画成 PNG：放进一个不显示的窗口里排好、画一遍（Swift Charts、分段选择、列表都能画出来）。
/// 垫一层窗口背景色：深色时白字不会落在透明的底上
@MainActor
func saveSwiftUIPNG<V: View>(_ view: V, width: CGFloat, appearance: NSAppearance, to url: URL) {
    let host = NSHostingView(rootView: view.frame(width: width).background(Color(nsColor: .windowBackgroundColor)))
    host.appearance = appearance
    let size = NSSize(width: width, height: max(1, host.fittingSize.height))
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = appearance
    window.contentView = host
    host.frame = NSRect(origin: .zero, size: size)
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))     // 图表的排版要一轮主循环
    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
    appearance.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: rep) }
    try? rep.representation(using: .png, properties: [:])?.write(to: url)
}

/// 详情窗口的几张图：⓪ 概要（一个会话）、① 总览（整个窗口），宽 780、窄 480，浅色、深色。返回写了的文件名
@MainActor
func renderDetailPreviews(to dir: URL) -> [String] {
    guard let fx = try? DetailFixture.make() else { return [] }
    defer { fx.cleanup() }
    var written: [String] = []
    let cases: [(String, DetailTarget, DetailTab)] = [
        ("detail-digest", .session(fx.first), .digest),
        ("detail-overview", .window(id: fx.windowID, openedAt: fx.windowOpened), .overview),
        ("detail-timeline", .session(fx.first), .timeline),
        ("detail-inspector", .session(fx.first), .inspector),
    ]
    for (file, target, tab) in cases {
        guard let data = DetailLoader.load(engine: fx.engine, target: target, scope: nil) else { continue }
        for (name, appearanceName) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            guard let appearance = NSAppearance(named: appearanceName) else { continue }
            for (widthName, width) in [("wide", CGFloat(780)), ("narrow", CGFloat(480))] {
                let model = DetailModel(target: target, scope: nil, tab: tab)
                model.data = data
                if tab == .inspector { model.selectedEpisode = 2 }       // 被纠正、被中断、可疑的那一轮
                let url = dir.appendingPathComponent("\(file)-\(widthName)-\(name).png")
                saveSwiftUIPNG(DetailRootView(model: model, scrolls: false), width: width, appearance: appearance, to: url)
                written.append(url.lastPathComponent)
            }
        }
    }
    written += renderBigTimeline(to: dir)
    return written
}

/// 计划第 4 步的计时：2,000 条请求的时间线不超过 1 秒画出来（假会话进临时库、取数、排版、画一遍，各自计时，打印出来）
@MainActor
func renderBigTimeline(to dir: URL, requests n: Int = 2000) -> [String] {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("cub-big-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let projects = root.appendingPathComponent("projects")
    guard (try? FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)) != nil,
          let sid = try? writeBigFixtureSession(projects: projects, requests: n, start: Date().timeIntervalSince1970 - 6 * 3600) else { return [] }
    var c = TokenEfficiencyEngine.Configuration.standard()
    c.projectRoots = [projects]
    c.databaseURL = root.appendingPathComponent("efficiency.sqlite")
    c.sessionsDirectory = root.appendingPathComponent("sessions")
    c.pauseBetweenFiles = 0
    c.backfillQoS = .userInitiated
    c.liveSessions = { [] }
    c.autoStartPDFScan = false
    c.autoStartHistoryBackfill = false
    guard let engine = try? TokenEfficiencyEngine(configuration: c) else { return [] }
    _ = engine.backfillSync()
    let t0 = Date()
    guard let data = DetailLoader.load(engine: engine, target: .session(sid), scope: nil) else { return [] }
    let loaded = Date().timeIntervalSince(t0)
    let model = DetailModel(target: .session(sid), scope: nil, tab: .timeline)
    model.data = data
    let t1 = Date()
    let url = dir.appendingPathComponent("detail-timeline-\(n)-wide-light.png")
    saveSwiftUIPNG(DetailRootView(model: model, scrolls: false), width: 780, appearance: NSAppearance(named: .aqua)!, to: url)
    let drawn = Date().timeIntervalSince(t1) - 0.2          // 减掉 saveSwiftUIPNG 里固定等的 0.2 秒主循环
    print(String(format: "时间线计时：%d 条请求（%d 段柱子、%d 条竖线），取数 %.0f 毫秒（含第一次算可疑基准），排版加画一遍 %.0f 毫秒",
                 data.timeline?.count ?? 0, data.timeline?.segments.count ?? 0, data.timeline?.marks.count ?? 0, loaded * 1000, drawn * 1000))
    return [url.lastPathComponent]
}
