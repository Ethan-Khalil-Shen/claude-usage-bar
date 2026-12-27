// HistoryWindow.swift：会话历史窗口（history-ui 第 5 步，2026-11-07）。
// - 按天分组（今天、昨天、更早的日期），每天一行合计；每个窗口一行，会话多于一个时可以展开；“无窗口信息”的会话单独成行。
// - 加权 token 来自引擎的窗口历史（共用会话、时间重叠的窗口只算给后打开的，和卡片一样）；等值金额和卡片用同一个函数
//   （CostTracker.windowStatsWithTotals，不碰面板的缓存）：近 7 天、近 30 天用 App 里现成的 CostTracker（31 天），
//   “全部”另建一个 90 天的（引擎的明细留 90 天）；90 天以前只剩按模型的 token，按价格表的基础价估、标“约”。
// - 每天的合计 = 这一天打开的窗口加起来（每条回复只属于一个窗口，不会重复）；跨 0 点的窗口整个算在打开的那天。
// - 生成过摘要的会话单独标“摘要 约 $X”，不并进上面的金额；底部是累计。
// - 开着时有新数据最多每 30 秒更新一次；关掉就停。列表只画看得见的行（LazyVStack）。

import AppKit
import Observation
import SwiftUI
import TokenEfficiencyCore

enum HistoryRange: Int, CaseIterable, Sendable {
    case week, month, all
    var title: String {
        switch self {
        case .week: return "近 7 天"
        case .month: return "近 30 天"
        case .all: return "全部"
        }
    }
    var days: Int? {
        switch self {
        case .week: return 7
        case .month: return 30
        case .all: return nil
        }
    }
}

/// 列表里的一行：一个窗口，或一个“无窗口信息”的会话
struct HistoryRow: Identifiable, Sendable {
    enum Kind: Sendable { case window(WindowHistoryEntry), session(SessionHistoryEntry) }
    let id: String
    let kind: Kind
    let title: String
    let folder: String
    let start: Date?
    let end: Date?               // nil = 进行中（窗口还开着）
    let model: String?
    let weighted: Double
    let cost: Double?            // nil = 还算不出（引擎还没回填完）
    let costApprox: Bool         // 90 天以前：只剩按模型的 token，按基础价估
    let duration: TimeInterval?
    let activeSeconds: Double
    let sessionCount: Int
    let spanDays: Int
    let summaryCost: Double      // 这一行的会话生成摘要花的（不并进 cost）
    let summaryCount: Int
    var reviewCost = 0.0         // 这一行的会话评审花的（第 4 阶段，不并进 cost；重新评审的旧结果也算，钱花了）
    var reviewCount = 0
    var isOpen: Bool { if case .window = kind { return end == nil }; return false }
}

struct HistoryDay: Identifiable, Sendable {
    let id: Date                 // 那天 0 点
    let label: String
    let rows: [HistoryRow]
    var windows: Int { rows.filter { if case .window = $0.kind { return true }; return false }.count }
    var weighted: Double { rows.reduce(0) { $0 + $1.weighted } }
    var cost: Double { rows.reduce(0) { $0 + ($1.cost ?? 0) } }
    var costApprox: Bool { rows.contains { $0.costApprox } }
    var costMissing: Bool { rows.contains { $0.cost == nil } }
    var activeSeconds: Double { rows.reduce(0) { $0 + $1.activeSeconds } }
}

struct HistoryData: Sendable {
    let range: HistoryRange
    let days: [HistoryDay]
    /// 调用 claude 的次数和花费（摘要、评审、没成功的；2026-11-08 第 4 阶段）
    var calls = LLMCallTotals()
    let loadSeconds: Double
    let costSeconds: Double
    let loadedAt: Date
    /// 算金额的 CostTracker 内存里有多少天的回复（近 7 天、近 30 天是 App 的 31 天，“全部”是 90 天）：更早的标“约”
    var approxDays = 90
    var rowCount: Int { days.reduce(0) { $0 + $1.rows.count } }
}

/// 90 天以前的会话只剩按模型的 token：按价格表的基础价估（不含快速模式、美国境内推理、Haiku 长提示的加价，也没有后台调用），标“约”
func approxCost(_ byModel: [String: TokenUsage]) -> Double? {
    var total = 0.0
    var priced = false
    for model in byModel.keys.sorted() {
        guard let u = byModel[model], let price = modelPrices[baseModelID(model)] else { continue }
        priced = true
        let unit = 1.0 / 1_000_000
        total += Double(u.input) * price.input * unit + Double(u.output) * price.output * unit
            + Double(u.cacheRead) * price.input * price.cacheReadRate * unit
            + (Double(u.cacheWrite5m) * cacheWrite5mMultiplier + Double(u.cacheWrite1h) * cacheWrite1hMultiplier) * price.input * unit
    }
    return priced ? total : nil
}

enum HistoryLoader {
    /// 底部：调用 claude 的次数和花费（不算进上面的金额，也不算进菜单栏的总额）
    static func callsLine(_ c: LLMCallTotals) -> String {
        guard c.count > 0 else { return "调用 claude 0 次（生成摘要、评审都没有；不算进上面的金额，也不算进菜单栏的总额）" }
        var s = "调用 claude：摘要 \(c.summaries) 次、评审 \(c.reviews) 次，约 \(summaryMoneyText(c.summaryCost + c.reviewCost))"
        if c.failed > 0 {
            s += "；没成功的 \(c.failed) 次" + (c.failed > c.failedUnknown ? "，约 \(summaryMoneyText(c.failedCost))" : "")
                + (c.failedUnknown > 0 ? "（其中 \(c.failedUnknown) 次不知道花了多少）" : "")
        }
        return s + "（不算进上面的金额，也不算进菜单栏的总额）"
    }

    /// 这段时间的窗口和“无窗口信息”的会话，按天分组。tracker 用来算金额（和卡片同一个函数）；canCompute 为 false 时金额是 nil
    static func load(engine: TokenEfficiencyEngine, tracker: CostTracker, range: HistoryRange, now: Date = Date(),
                     calendar: Calendar = .current) -> HistoryData {
        let started = Date()
        let from: Date = range.days.flatMap {
            calendar.date(byAdding: .day, value: -($0 - 1), to: calendar.startOfDay(for: now))
        } ?? Date(timeIntervalSince1970: 0)
        // 只列这段时间里打开的窗口、开始的会话（按打开那天归组，整个窗口的金额算在那天）。原来列的是打开期间和这段时间有重叠的，
        // 近 7 天里会出现更早的日期，合计也含范围外的花费（停顿点 3 的评审指出）
        let windows = engine.windowHistory(from: from, to: now.addingTimeInterval(1), now: now).filter { $0.openedAt >= from }
        let loose = engine.sessionsWithoutWindow(from: from, to: now.addingTimeInterval(1))
            .filter { ($0.firstActivity ?? $0.lastActivity ?? .distantPast) >= from }

        // 金额：只把 tracker 内存里有回复的那段（keepDays 天）以内的交给它；更早的按价格表估“约”
        let costStart = Date()
        let horizon = now.addingTimeInterval(-tracker.keepDays * 86400)
        var queries: [WindowQuery] = []
        for w in windows where w.openedAt >= horizon {
            queries.append(WindowQuery(id: w.id, sessions: w.sessions.map(\.sessionId), start: w.openedAt, end: w.closedAt))
        }
        for s in loose where (s.firstActivity ?? .distantPast) >= horizon && !s.isRollup {
            // 不在任何窗口里的会话：整个会话（从第一条记录前 1 秒起）
            queries.append(WindowQuery(id: "session:" + s.sessionId, sessions: [s.sessionId],
                                       start: s.firstActivity ?? now, end: nil))
        }
        // 不让引擎先读这些会话的新内容（refreshSessions: false）：新内容由面板和金额的刷新读
        let stats = tracker.canCompute && !queries.isEmpty
            ? tracker.windowStatsWithTotals(queries, groups: [], now: now, useCache: false, refreshSessions: false).stats : [:]
        let costSeconds = Date().timeIntervalSince(costStart)

        // 每个会话生成摘要、评审花的（含删掉的结果：钱照样花了；一次查询，2026-11-08）
        var summaryCost: [String: (count: Int, cost: Double)] = [:]
        var reviewCost: [String: (count: Int, cost: Double)] = [:]
        let sessionIDs = Set(windows.flatMap { $0.sessions.map(\.sessionId) } + loose.map(\.sessionId))
        for (sid, v) in engine.llmCostsBySession(sessionIds: Array(sessionIDs)) {
            if v.summaries > 0 { summaryCost[sid] = (v.summaries, v.summaryCost) }
            if v.reviews > 0 { reviewCost[sid] = (v.reviews, v.reviewCost) }
        }

        var rows: [HistoryRow] = []
        for w in windows {
            let inRange = w.openedAt >= horizon
            let st = stats[w.id]
            // 在 tracker 的范围里：和卡片同一个算法（引擎还没回填完时算不出，是 nil）；更早的：按模型的 token 估“约”
            let cost: Double? = inRange ? (tracker.canCompute ? st?.total : nil) : approxCost(w.usageByModel)
            let sc = w.sessions.reduce((0, 0.0)) { acc, s in
                let v = summaryCost[s.sessionId] ?? (0, 0)
                return (acc.0 + v.count, acc.1 + v.cost)
            }
            let rc = w.sessions.reduce((0, 0.0)) { acc, s in
                let v = reviewCost[s.sessionId] ?? (0, 0)
                return (acc.0 + v.count, acc.1 + v.cost)
            }
            var row = HistoryRow(
                id: w.id, kind: .window(w),
                title: DetailLoader.windowTitle(name: w.name, nameSource: w.nameSource, aiTitle: w.title, cwd: w.cwd),
                folder: DetailLoader.folderName(w.cwd), start: w.openedAt, end: w.closedAt, model: w.primaryModel,
                weighted: w.weighted, cost: cost, costApprox: !inRange,
                duration: w.duration, activeSeconds: w.activeSeconds, sessionCount: w.sessions.count,
                spanDays: st?.spanDays ?? 1, summaryCost: sc.1, summaryCount: sc.0)
            row.reviewCount = rc.0
            row.reviewCost = rc.1
            rows.append(row)
        }
        for s in loose {
            let key = "session:" + s.sessionId
            let inRange = (s.firstActivity ?? .distantPast) >= horizon && !s.isRollup
            let st = stats[key]
            let byModel = s.usageByModel
            let cost: Double? = inRange ? (tracker.canCompute ? st?.total : nil) : approxCost(byModel)
            let duration: TimeInterval? = {
                guard let a = s.firstActivity, let b = s.lastActivity else { return nil }
                return max(0, b.timeIntervalSince(a))
            }()
            let primary = byModel.keys.sorted().max { a, b in
                let wa = engine.configuration.weights.weighted([a: byModel[a]!]), wb = engine.configuration.weights.weighted([b: byModel[b]!])
                return wa != wb ? wa < wb : a > b
            }
            let v = summaryCost[s.sessionId] ?? (0, 0)
            var row = HistoryRow(
                id: key, kind: .session(s), title: s.title ?? s.firstPrompt ?? DetailLoader.folderName(s.cwd),
                folder: DetailLoader.folderName(s.cwd ?? s.projectDirectory), start: s.firstActivity, end: s.lastActivity,
                model: primary, weighted: s.weighted, cost: cost, costApprox: !inRange, duration: duration,
                activeSeconds: s.activeSeconds, sessionCount: 1, spanDays: st?.spanDays ?? 1, summaryCost: v.cost,
                summaryCount: v.count)
            let rv = reviewCost[s.sessionId] ?? (0, 0)
            row.reviewCount = rv.count
            row.reviewCost = rv.cost
            rows.append(row)
        }
        // 按天分组：窗口按打开那天，会话按第一条记录那天；每天里最近的在前
        var byDay: [Date: [HistoryRow]] = [:]
        for r in rows { byDay[calendar.startOfDay(for: r.start ?? now), default: []].append(r) }
        let days = byDay.keys.sorted(by: >).map { day in
            HistoryDay(id: day, label: dayLabel(day, now: now),
                       rows: byDay[day]!.sorted { ($0.start ?? .distantPast, $0.id) > ($1.start ?? .distantPast, $1.id) })
        }
        var out = HistoryData(range: range, days: days,
                              loadSeconds: Date().timeIntervalSince(started), costSeconds: costSeconds, loadedAt: now,
                              approxDays: Int(tracker.keepDays.rounded()))
        out.calls = engine.llmCallTotals(from: Date(timeIntervalSince1970: 0), to: now.addingTimeInterval(1))
        return out
    }

    /// 底部的说明：金额怎么来的；有标“约”的行才说“约”是什么（approxDays 天以前，只剩按模型的 token）；
    /// 近 7 天、近 30 天还说明窗口按打开的时间算
    static func footnote(_ data: HistoryData) -> String {
        var parts = ["加权 token 是额度的估算；金额按 API 标价折算"]
        if data.days.contains(where: { $0.rows.contains(where: \.costApprox) }) {
            parts.append("标“约”的只剩按模型的 token（\(data.approxDays) 天以前的，或者明细已过保留期的），按价格表估")
        }
        if let days = data.range.days {
            parts.append("按打开的时间算：\(days) 天以前打开、现在还开着的窗口不在这里，选更长的范围看")
        }
        return parts.joined(separator: "；")
    }

    /// 筛选：只在标题、文件夹里找（不读会话文件），不分大小写
    static func filter(_ data: HistoryData, text: String) -> [HistoryDay] {
        let q = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return data.days }
        return data.days.compactMap { d in
            let rows = d.rows.filter { $0.title.lowercased().contains(q) || $0.folder.lowercased().contains(q) }
            return rows.isEmpty ? nil : HistoryDay(id: d.id, label: d.label, rows: rows)
        }
    }
}

// MARK: - 状态（主线程）

@MainActor @Observable final class HistoryModel {
    var range: HistoryRange = .week
    var filterText = ""
    var data: HistoryData?
    var loading = false
    var expanded: Set<String> = []
    /// 底部的「跨会话模式…」（2026-11-08 第 5 阶段）：打开详情窗口的 ④
    var onOpenCrossSession: (() -> Void)?
    /// 底部 ④ 的概况（2026-11-09）：还没算好时是“计算中…”，算好了是近 30 天的轮次、会话数、浪费占比和几点算的
    var crossLine: String?
}

// MARK: - 界面

struct HistoryRootView: View {
    let model: HistoryModel
    var onRange: (HistoryRange) -> Void = { _ in }
    var onOpen: (HistoryRow, String?) -> Void = { _, _ in }   // 第二个参数：点的是窗口里的哪个会话（nil = 窗口本身）
    var scrolls = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("按标题、文件夹筛选", text: Binding(get: { model.filterText }, set: { model.filterText = $0 }))
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                Spacer()
                Picker("时间范围", selection: Binding(get: { model.range }, set: { onRange($0) })) {
                    ForEach(HistoryRange.allCases, id: \.self) { r in Text(r.title).tag(r) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            if let data = model.data {
                let days = HistoryLoader.filter(data, text: model.filterText)
                if days.isEmpty {
                    Text(model.filterText.isEmpty ? "这段时间没有记录。" : "没有符合的。").foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                } else if scrolls {
                    ScrollView { list(days) }
                } else {
                    list(days)
                }
                Divider()
                // 两行、放不下就换行（原来一行，窄的时候说明被截掉，停顿点 3 的评审指出）
                VStack(alignment: .leading, spacing: 2) {
                    Text(HistoryLoader.callsLine(data.calls))
                    // ④ 跨会话模式（第 5 阶段）：打开详情窗口，没有打开的会话，只看近 30 天所有会话。
                    // 左边是 ④ 的概况（2026-11-09）：窗口打开后在后台算，算好前写“计算中…”
                    if let open = model.onOpenCrossSession {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(model.crossLine ?? CrossSessionReport.computingLine)
                            Spacer(minLength: 0)
                            Button("跨会话模式…") { open() }.buttonStyle(.link)
                        }
                    }
                    Text(HistoryLoader.footnote(data)).foregroundStyle(.tertiary)
                }
                .fixedSize(horizontal: false, vertical: true)
                .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("读取中…").foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .padding(16)
        .frame(minWidth: 460, maxWidth: .infinity, minHeight: scrolls ? 320 : nil, maxHeight: scrolls ? .infinity : nil,
               alignment: .topLeading)
    }

    private func list(_ days: [HistoryDay]) -> some View {
        LazyVStack(alignment: .leading, spacing: 4, pinnedViews: [.sectionHeaders]) {
            ForEach(days) { d in
                Section {
                    ForEach(d.rows) { r in rowView(r) }
                } header: {
                    dayHeader(d)
                }
            }
        }
    }

    private func dayHeader(_ d: HistoryDay) -> some View {
        HStack(spacing: 8) {
            Text(d.label).font(.callout.bold())
            Text([d.windows > 0 ? "\(d.windows) 个窗口" : nil,
                  d.rows.count > d.windows ? "\(d.rows.count - d.windows) 个无窗口信息的会话" : nil].compactMap { $0 }.joined(separator: "、"))
            Spacer()
            Text("加权 \(weightedText(d.weighted))")
            Text(d.costMissing ? "—" : (d.costApprox ? "约 " : "") + moneyText(d.cost))
            Text("活跃 \(activeDurationText(d.activeSeconds))")
        }
        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        .padding(.vertical, 4).padding(.horizontal, 6)
        .background(Color(nsColor: .windowBackgroundColor))
        .help("这一天打开的窗口（和第一条记录在这一天的无窗口信息的会话）加起来；跨 0 点的窗口整个算在打开的那天")
    }

    @ViewBuilder private func rowView(_ r: HistoryRow) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Button { onOpen(r, nil) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if case .session = r.kind { DetailBadge(text: "无窗口信息") }
                        Text(r.title).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 8)
                        if r.summaryCount > 0 {
                            Text("摘要 约 \(summaryMoneyText(r.summaryCost))").font(.caption).foregroundStyle(.secondary)
                                .help("生成摘要花的（\(r.summaryCount) 次），不并进这一行的金额")
                        }
                        if r.reviewCount > 0 {
                            Text("评审 约 \(summaryMoneyText(r.reviewCost))").font(.caption).foregroundStyle(.secondary)
                                .help("评审花的（\(r.reviewCount) 次，含重新评审以前的），不并进这一行的金额")
                        }
                        Text(r.cost.map { (r.costApprox ? "约 " : "") + moneyText($0) } ?? "—").monospacedDigit()
                    }
                    Text(detailLine(r)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                .padding(.vertical, 4).padding(.horizontal, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("点一下打开详情")
            if case .window(let w) = r.kind, w.sessions.count > 1 {
                Button(model.expanded.contains(r.id) ? "收起 \(w.sessions.count) 个会话" : "展开 \(w.sessions.count) 个会话") {
                    if model.expanded.contains(r.id) { model.expanded.remove(r.id) } else { model.expanded.insert(r.id) }
                }
                .buttonStyle(.link).font(.caption).padding(.leading, 6)
                if model.expanded.contains(r.id) {
                    ForEach(Array(w.sessions.enumerated()), id: \.element.sessionId) { i, s in
                        Button { onOpen(r, s.sessionId) } label: {
                            HStack {
                                Text("会话 \(i + 1)：\(s.title ?? s.firstPrompt ?? String(s.sessionId.prefix(8)))").lineLimit(1)
                                Spacer()
                                Text(timeRange(s.firstSeen, s.lastSeen, open: false))
                                Text("加权 \(weightedText(s.weighted))")
                            }
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .padding(.leading, 24).padding(.vertical, 1).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func detailLine(_ r: HistoryRow) -> String {
        var parts = [timeRange(r.start, r.end, open: r.isOpen), r.folder]
        if let m = r.model { parts.append(modelDisplayName(baseModelID(m))) }
        parts.append("加权 \(weightedText(r.weighted))")
        parts.append("\(r.duration.map(durationText) ?? "—") / 活跃 \(activeDurationText(r.activeSeconds))")
        if case .window = r.kind { parts.append("\(r.sessionCount) 个会话") }
        if r.spanDays > 1 { parts.append("跨 \(r.spanDays) 天") }
        return parts.joined(separator: " · ")
    }

    private func timeRange(_ a: Date?, _ b: Date?, open: Bool) -> String {
        guard let a else { return "—" }
        let start = shortClock(a)
        if open { return "\(start)–进行中" }
        guard let b else { return start }
        return Calendar.current.isDate(a, inSameDayAs: b) ? "\(start)–\(shortClock(b))" : "\(start)–\(dayLabel(b)) \(shortClock(b))"
    }
}

// MARK: - 窗口

@MainActor
final class HistoryWindowController: NSWindowController, NSWindowDelegate {
    static let contentSize = NSSize(width: 760, height: 620)
    static let reloadInterval: TimeInterval = 30

    let model = HistoryModel()
    private let engine: TokenEfficiencyEngine
    private let tracker: CostTracker
    /// 选“全部”时才建：取 90 天的回复和账本，只给这个窗口算金额；关掉窗口就放掉
    private var longTracker: CostTracker?
    private var subscription: TokenEfficiencyEngine.Subscription?
    private var callObserver: NSObjectProtocol?
    private var lastLoadStarted = Date.distantPast
    private var pendingReload: DispatchWorkItem?
    private var loadGeneration = 0
    private let loadQueue = DispatchQueue(label: "local.claude-usage-bar.history", qos: .userInitiated)
    /// ④ 的缓存有变化（开始算、算完）：更新底部那一行
    private var crossObserver: NSObjectProtocol?
    /// 打开（show）以后、第一次取完历史列表时在后台算 ④：不和历史列表抢引擎的只读队列，列表先出来
    private var crossRequested = false
    var onClose: (() -> Void)?
    /// 点了某一行：打开详情（窗口或会话），由 AppDelegate 提供
    var onOpenDetail: ((DetailTarget, DetailScope?) -> Void)?
    var onOpenCrossSession: (() -> Void)? {
        get { model.onOpenCrossSession }
        set { model.onOpenCrossSession = newValue }
    }

    init(engine: TokenEfficiencyEngine, tracker: CostTracker) {
        self.engine = engine
        self.tracker = tracker
        let window = DetailNSWindow(contentRect: NSRect(origin: .zero, size: Self.contentSize),
                                    styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
        window.title = "Claude 用量 · 会话历史"
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenNone]
        window.minSize = NSSize(width: 480, height: 360)
        super.init(window: window)
        let root = HistoryRootView(model: model,
                                   onRange: { [weak self] r in self?.select(range: r) },
                                   onOpen: { [weak self] row, session in self?.open(row, session: session) })
        window.contentView = NSHostingView(rootView: root)
        window.setContentSize(Self.contentSize)
        window.delegate = self
        subscription = engine.subscribe(on: .main) { [weak self] _ in MainActor.assumeIsolated { self?.engineChanged() } }
        // 一次 claude 调用（摘要、评审）结束：底部的累计和那一行的花费跟着变（存结果不发引擎的通知；2026-11-08 合并前的评审指出）
        callObserver = NotificationCenter.default.addObserver(forName: .claudeCallChanged, object: nil, queue: .main) { [weak self] n in
            guard n.userInfo?["finished"] as? Bool == true else { return }
            MainActor.assumeIsolated { self?.engineChanged() }
        }
        crossObserver = NotificationCenter.default.addObserver(forName: CrossSessionCache.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateCrossLine() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    var isOpen: Bool { window?.isVisible == true }

    func show(on screen: NSScreen?) {
        guard let window else { return }
        if !window.isVisible, let visible = (screen ?? NSScreen.main)?.visibleFrame {
            let size = window.frame.size
            window.setFrameOrigin(NSPoint(x: (visible.midX - size.width / 2).rounded(),
                                          y: (visible.maxY - max(0, visible.height - size.height) / 3 - size.height).rounded()))
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        // ④（2026-11-09 用户定）：窗口先出来；取完历史列表以后在后台算 ④，底部先写存的（没有就写“计算中…”）
        crossRequested = true
        updateCrossLine()
        reload()
    }

    /// 底部 ④ 的那一行：有存的就写存的（要算、正在算时注明“更新中…”），没有就写“计算中…”
    private func updateCrossLine() {
        let cache = CrossSessionCache.shared
        guard let r = cache.report(for: engine) else {
            model.crossLine = CrossSessionReport.computingLine
            return
        }
        model.crossLine = r.historySummary(updating: crossRequested || cache.isComputing(for: engine))
    }

    private func select(range: HistoryRange) {
        guard range != model.range else { return }
        model.range = range
        reload()
    }

    private func open(_ row: HistoryRow, session: String?) {
        switch row.kind {
        case .window(let w):
            onOpenDetail?(.window(id: w.id, openedAt: w.openedAt), session.map { .session($0) } ?? .whole)
        case .session(let s):
            onOpenDetail?(.session(s.sessionId), nil)
        }
    }

    func reload() {
        pendingReload?.cancel()
        pendingReload = nil
        lastLoadStarted = Date()
        loadGeneration += 1
        let generation = loadGeneration, range = model.range, engine = self.engine
        let tracker: CostTracker
        if range.days == nil {
            let t = longTracker ?? CostTracker(engine: engine, keepDays: 90)
            longTracker = t
            // 每次取数都看一眼：建它的时候引擎可能还没回填完，回填完以后（引擎通知、重取）就能算了。
            // 原来只在建的时候看，回填完之前建的金额一直是“—”（停顿点 3 的评审指出）
            if self.tracker.canCompute && !t.canCompute { t.markEngineReady() }
            tracker = t
        } else {
            tracker = self.tracker
        }
        model.loading = true
        loadQueue.async {
            let data = HistoryLoader.load(engine: engine, tracker: tracker, range: range)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard generation == self.loadGeneration else { return }
                    self.model.loading = false
                    self.model.data = data
                    if self.crossRequested {
                        self.crossRequested = false
                        CrossSessionCache.shared.refresh(engine: self.engine)
                    }
                }
            }
        }
    }

    /// 引擎读到新数据：最多每 30 秒重取一次
    private func engineChanged() {
        guard isOpen, pendingReload == nil else { return }
        let wait = max(0, Self.reloadInterval - Date().timeIntervalSince(lastLoadStarted))
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.reload() } }
        pendingReload = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    func windowWillClose(_ notification: Notification) {
        subscription?.cancel()
        subscription = nil
        if let callObserver { NotificationCenter.default.removeObserver(callObserver) }
        callObserver = nil
        if let crossObserver { NotificationCenter.default.removeObserver(crossObserver) }
        crossObserver = nil
        crossRequested = false
        pendingReload?.cancel()
        pendingReload = nil
        longTracker = nil
        onClose?()
    }
}

// MARK: - 自检（--selftest）：会话历史窗口

@MainActor
func runHistoryWindowSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    // 固定在今天中午：假数据从“现在”往前 3 小时开始，用真的现在的话，0–3 点跑时“今天”那组就没了（停顿点 3 的评审指出）
    let now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(12 * 3600)
    let fx: HistoryFixture
    do { fx = try HistoryFixture.make(now: now) } catch {
        check("建假数据：\(error)", false)
        return false
    }
    defer { fx.cleanup() }
    let engine = fx.engine
    let tracker = CostTracker(engine: engine)
    tracker.markEngineReady()
    let data = HistoryLoader.load(engine: engine, tracker: tracker, range: .week, now: now)
    let rows = data.days.flatMap(\.rows)
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: now)
    check("按天分组：今天、昨天、五天前三天，最近的在前；今天一个窗口和一个无窗口信息的会话，昨天一个窗口，五天前一个只剩汇总的会话",
          data.days.map(\.id) == [today, calendar.date(byAdding: .day, value: -1, to: today)!, calendar.date(byAdding: .day, value: -5, to: today)!]
            && data.days[0].label == "今天" && data.days[1].label == "昨天"
            && data.days[0].rows.count == 2 && data.days[0].windows == 1 && data.days[1].windows == 1 && data.days[2].rows.count == 1)
    let main = rows.first { $0.id == fx.detail.windowID }
    let yesterday = rows.first { $0.id == fx.yesterdayWindow }
    let loose = rows.first { $0.id == "session:" + fx.looseSession }
    let old = rows.first { $0.id == "session:00000000-0000-4000-8000-00000000d0aa" }
    // 金额和卡片同一个函数：这个窗口单独算一次也是这个数
    let single = tracker.windowStatsWithTotals([WindowQuery(id: fx.detail.windowID, sessions: [fx.detail.first, fx.detail.second],
                                                            start: fx.detail.windowOpened, end: main?.end)],
                                               groups: [], now: now, useCache: false).stats[fx.detail.windowID]?.total
    let entry = engine.windowHistory(from: fx.detail.windowOpened, to: now, now: now).first { $0.id == fx.detail.windowID }
    // 金额允许差 1e-9 美元：两次算时 Set 的遍历顺序不同，浮点数加法的最后一位会变（开发笔记坑 1.9；原来要求完全相等，
    // 每次进程的哈希种子不同，有时差 1e-17，时过时不过，2026-11-07 重跑时发现）
    let costMatches = main?.cost.flatMap { c in single.map { abs(c - $0) <= 1e-9 } } ?? false
    check("窗口那一行：金额和卡片同一个函数算的一样（\(main?.cost.map(moneyText) ?? "—")），加权、活跃时长、会话数和引擎的窗口历史一样，标题是最后一个会话的标题",
          costMatches && main?.costApprox == false && main?.weighted == entry?.weighted
            && main?.activeSeconds == entry?.activeSeconds && main?.sessionCount == 2 && main?.title == "导出加上表头")
    check("标题规则和卡片一样：自己起的名字优先（昨天那个窗口叫“我起的名字”）", yesterday?.title == "我起的名字" && yesterday?.folder == "other-app")
    check("无窗口信息的会话：单独一行，整个会话的金额（\(loose?.cost.map(moneyText) ?? "—")），不标“约”",
          loose != nil && (loose?.cost ?? 0) > 0 && loose?.costApprox == false && loose?.folder == "sdk-script")
    check("只剩汇总的会话（90 天以前的情况）：金额按价格表估、标“约”，等于按模型的 token 算的",
          old?.costApprox == true && old?.cost != nil && old?.cost == approxCost(engine.sessionsWithoutWindow(
            from: calendar.date(byAdding: .day, value: -6, to: today)!, to: now).first { $0.sessionId == "00000000-0000-4000-8000-00000000d0aa" }?.usageByModel ?? [:]))
    let day0 = data.days[0]
    check("每天一行合计：窗口数、加权、金额、活跃时长都是这一天的行加起来",
          day0.weighted == day0.rows.reduce(0) { $0 + $1.weighted } && day0.cost == day0.rows.reduce(0) { $0 + ($1.cost ?? 0) }
            && day0.activeSeconds == day0.rows.reduce(0) { $0 + $1.activeSeconds } && !day0.costApprox)
    check("筛选只在标题、文件夹里找：“导出”找到三行（今天两行、五天前那个会话的标题也有），“old-app”找到五天前那一行，“OTHER”不分大小写，“没有这个”什么都没有",
          HistoryLoader.filter(data, text: "导出").flatMap(\.rows).count == 3
            && HistoryLoader.filter(data, text: "old-app").flatMap(\.rows).map(\.id) == [old?.id ?? "-"]
            && HistoryLoader.filter(data, text: "OTHER").flatMap(\.rows).map(\.id) == [fx.yesterdayWindow]
            && HistoryLoader.filter(data, text: "没有这个").isEmpty)
    check("底部：生成摘要 0 次（假数据里没有摘要）；没有摘要的行不标“摘要 约 $X”",
          data.calls.summaries == 0 && rows.allSatisfy { $0.summaryCount == 0 })
    let notReady = HistoryLoader.load(engine: engine, tracker: CostTracker(engine: engine), range: .week, now: now)
    check("引擎还没回填完（CostTracker 还不能算）时：31 天以内的金额是 nil（显示“—”），不写 0",
          notReady.days.flatMap(\.rows).filter { !$0.costApprox }.allSatisfy { $0.cost == nil })

    // 停顿点 3 的评审以后加的（2026-11-07）
    func key(_ c: String, _ flags: NSEvent.ModifierFlags) -> StandardEditKeys.Action? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                         characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: 0)
            .flatMap(StandardEditKeys.action(for:))
    }
    check("筛选框的快捷键（会话历史窗口、详情窗口和设置窗口共用 StandardEditKeys）：⌘W 关窗，⌘X / ⌘C / ⌘V / ⌘A / ⌘Z / ⇧⌘Z 转给输入框，"
          + "⌥⌘V、不带 ⌘ 的不管",
          key("w", .command) == .close && key("x", .command) == .send(#selector(NSText.cut(_:)))
            && key("c", .command) == .send(#selector(NSText.copy(_:))) && key("v", .command) == .send(#selector(NSText.paste(_:)))
            && key("a", .command) == .send(#selector(NSText.selectAll(_:))) && key("z", .command) == .send(Selector(("undo:")))
            && key("z", [.command, .shift]) == .send(Selector(("redo:"))) && key("v", [.command, .option]) == nil
            && key("v", []) == nil && key("w", [.command, .shift]) == nil)
    // 只列这段时间里打开的窗口：打开得比范围早的窗口（还开着）不在近 7 天里，在“全部”里
    let early = calendar.date(byAdding: .day, value: -9, to: today)!.addingTimeInterval(10 * 3600)
    let earlyID = "6161-\(Int(early.timeIntervalSince1970 * 1000))"
    try? engine.recordWindowsSync([WindowRecord(id: earlyID, pid: 6161, openedAt: early, cwd: "/Users/fixture/Projects/demo-app",
                                                kind: "interactive", entrypoint: "cli", sessions: [fx.detail.second])], at: now)
    let week = HistoryLoader.load(engine: engine, tracker: tracker, range: .week, now: now)
    let everything = HistoryLoader.load(engine: engine, tracker: CostTracker(engine: engine, keepDays: 90), range: .all, now: now)
    check("近 7 天只列这 7 天里打开的窗口：9 天前打开、现在还开着的窗口不在里面（也不多出 9 天前那一组），“全部”里有；底部说明写了",
          !week.days.flatMap(\.rows).contains { $0.id == earlyID } && week.days.allSatisfy { $0.id >= calendar.date(byAdding: .day, value: -6, to: today)! }
            && everything.days.flatMap(\.rows).contains { $0.id == earlyID }
            && HistoryLoader.footnote(week).contains("7 天以前打开") && !HistoryLoader.footnote(everything).contains("天以前打开"))
    print(ok ? "会话历史窗口全部通过" : "会话历史窗口有失败")
    return ok
}

// MARK: - --render：会话历史窗口的图

@MainActor
func renderHistoryPreviews(to dir: URL) -> [String] {
    let now = Date()
    guard let fx = try? HistoryFixture.make(now: now) else { return [] }
    defer { fx.cleanup() }
    let tracker = CostTracker(engine: fx.engine)
    tracker.markEngineReady()
    let data = HistoryLoader.load(engine: fx.engine, tracker: tracker, range: .week, now: now)
    // 底部 ④ 的那一行（2026-11-09）：算好的、还没算好的
    let crossDone = CrossSessionReport.build(engine: fx.engine, project: nil, now: now).historySummary(updating: false)
    var written: [String] = []
    for (name, appearanceName) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
        guard let appearance = NSAppearance(named: appearanceName) else { continue }
        for (widthName, width) in [("wide", CGFloat(760)), ("narrow", CGFloat(480))] {
            let model = HistoryModel()
            model.data = data
            model.expanded = [fx.detail.windowID]
            model.onOpenCrossSession = {}
            model.crossLine = crossDone
            let url = dir.appendingPathComponent("history-\(widthName)-\(name).png")
            saveSwiftUIPNG(HistoryRootView(model: model, scrolls: false), width: width, appearance: appearance, to: url)
            written.append(url.lastPathComponent)
        }
    }
    if let appearance = NSAppearance(named: .aqua) {
        let model = HistoryModel()
        model.data = data
        model.onOpenCrossSession = {}
        model.crossLine = CrossSessionReport.computingLine
        let url = dir.appendingPathComponent("history-cross-computing-wide-light.png")
        saveSwiftUIPNG(HistoryRootView(model: model, scrolls: false), width: 760, appearance: appearance, to: url)
        written.append(url.lastPathComponent)
    }
    written += renderTenThousandWindows(to: dir)
    return written
}

/// 计划第 5 步的计时：1 万个窗口的模拟库，打开（取数 + 算金额 + 排出看得见的那一屏）不超过 1 秒
@MainActor
func renderTenThousandWindows(to dir: URL) -> [String] {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("cub-10k-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date()
    var c = TokenEfficiencyEngine.Configuration.standard()
    c.projectRoots = [root.appendingPathComponent("projects")]
    c.databaseURL = root.appendingPathComponent("efficiency.sqlite")
    c.sessionsDirectory = root.appendingPathComponent("sessions")
    c.pauseBetweenFiles = 0
    c.liveSessions = { [] }
    c.autoStartPDFScan = false
    c.autoStartHistoryBackfill = false
    guard (try? FileManager.default.createDirectory(at: c.projectRoots[0], withIntermediateDirectories: true)) != nil,
          let engine = try? TokenEfficiencyEngine(configuration: c) else { return [] }
    _ = engine.backfillSync()
    // 一年里 1 万个窗口（每个窗口一个会话 ID，会话记录不存在：只测列表本身）
    let records = (0..<10_000).map { i -> WindowRecord in
        let opened = now.addingTimeInterval(-Double(i) * 3153.6)
        return WindowRecord(id: "\(1000 + i)-\(Int(opened.timeIntervalSince1970 * 1000))", pid: 1000 + i, openedAt: opened,
                            closedAt: opened.addingTimeInterval(1800), closeObserved: true, cwd: "/Users/fixture/p\(i % 37)",
                            sessions: [String(format: "00000000-0000-4000-8000-%012d", i)])
    }
    guard (try? engine.recordWindowsSync(records, at: now)) != nil else { return [] }
    let tracker = CostTracker(engine: engine)
    tracker.markEngineReady()
    let t0 = Date()
    let data = HistoryLoader.load(engine: engine, tracker: tracker, range: .all, now: now)
    let loaded = Date().timeIntervalSince(t0)
    let model = HistoryModel()
    model.range = .all
    model.data = data
    let t1 = Date()
    let url = dir.appendingPathComponent("history-10000-wide-light.png")
    // 和真的窗口一样放在滚动区里、固定 620 高：只排看得见的那一屏
    let view = HistoryRootView(model: model, scrolls: true).frame(height: 620)
    saveSwiftUIPNG(view, width: 760, appearance: NSAppearance(named: .aqua)!, to: url)
    let drawn = Date().timeIntervalSince(t1) - 0.2
    print(String(format: "会话历史计时：%d 个窗口（%d 天），取数 %.0f 毫秒（其中算金额 %.0f 毫秒），排版加画一屏 %.0f 毫秒",
                 data.rowCount, data.days.count, loaded * 1000, data.costSeconds * 1000, drawn * 1000))
    return [url.lastPathComponent]
}

// MARK: - 命令行：--dump-history（只读，临时库）

/// 会话历史的数字（--dump-history）：默认只打数字和 ID，加 titles 才打标题。最后一行核对：今天的窗口在会话历史里的金额
/// 和面板卡片（同一时刻、同一个 CostTracker）逐个相同
func historyDumpText(_ data: HistoryData, snapshot: WindowSnapshot, titles: Bool) -> String {
    var out: [String] = ["会话历史（\(data.range.title)，--dump-history；只打数字和 ID\(titles ? "" : "，加 --titles 才打标题")）"]
    for d in data.days {
        out.append("\(d.label)：\(d.windows) 个窗口、\(d.rows.count - d.windows) 个无窗口信息的会话；加权 \(String(format: "%.1f", d.weighted))，"
                   + "\(d.costMissing ? "金额算不出" : (d.costApprox ? "约 " : "") + String(format: "$%.6f", d.cost))，活跃 \(Int(d.activeSeconds)) 秒")
        for r in d.rows {
            let kind: String
            switch r.kind {
            case .window: kind = "窗口 \(r.id)"
            case .session(let s): kind = "会话 \(s.sessionId.prefix(8))（无窗口信息）"
            }
            out.append("  \(kind)：加权 \(String(format: "%.1f", r.weighted))，"
                       + (r.cost.map { (r.costApprox ? "约 " : "") + String(format: "$%.6f", $0) } ?? "金额算不出")
                       + "，\(r.sessionCount) 个会话，活跃 \(Int(r.activeSeconds)) 秒" + (r.spanDays > 1 ? "，跨 \(r.spanDays) 天" : "")
                       + (titles ? " · \(r.title) · \(r.folder)" : ""))
        }
    }
    let c = data.calls
    out.append("调用 claude：摘要 \(c.summaries) 次 \(String(format: "$%.6f", c.summaryCost))、评审 \(c.reviews) 次 \(String(format: "$%.6f", c.reviewCost))、"
               + "没成功的 \(c.failed) 次 \(String(format: "$%.6f", c.failedCost))（其中 \(c.failedUnknown) 次不知道花了多少）")
    // 核对：面板上的每个窗口（今天的），会话历史里同一个窗口的金额和卡片相同
    let historyCost = Dictionary(data.days.flatMap(\.rows).map { ($0.id, $0.cost) }, uniquingKeysWith: { a, _ in a })
    let panelRows = snapshot.open + snapshot.closed
    var diffs: [String] = []
    for row in panelRows {
        guard let h = historyCost[row.window.id] else { diffs.append("\(row.window.id) 不在会话历史里"); continue }
        guard let cost = h else { diffs.append("\(row.window.id) 会话历史里算不出金额"); continue }
        if abs(cost - row.stats.total) > 1e-9 { diffs.append(String(format: "%@ 会话历史 $%.6f、卡片 $%.6f", row.window.id, cost, row.stats.total)) }
    }
    out.append(diffs.isEmpty
               ? "  ✓ 会话历史和卡片一致：今天的 \(panelRows.count) 个窗口，会话历史里的金额和面板卡片（同一时刻）逐个相同"
               : "  ⚠ 会话历史和卡片不一致：" + diffs.joined(separator: "；"))
    out.append(String(format: "取数用了 %.0f 毫秒（其中算金额 %.0f 毫秒）", data.loadSeconds * 1000, data.costSeconds * 1000))
    return out.joined(separator: "\n")
}
