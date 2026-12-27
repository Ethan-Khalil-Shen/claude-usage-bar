import AppKit
import TokenEfficiencyCore

// MARK: - 面板卡片上效率那一行、菜单里今天的有效率（2026-11-07，history-ui 第 6 步）
//
// 单独算、单独缓存：不进窗口金额的 computeWindowStats，WindowStatsInputs 不加输入。
// - 数从引擎来（efficiencySummaries）：每个窗口里，窗口开着时开始的轮次（共用会话、打开期间又重叠的算给后打开的窗口，
//   和窗口金额、会话历史同一条规则），有效 / 浪费 / 上下文携带的加权 token 和可疑轮次。详情窗口看整个窗口时的 ① 是同一组数。
// - 缓存键 EfficiencyInputs（Equatable，直接当键）：这次的查询 + 分析版本（见它的注释）。
// - 什么时候看键（EfficiencySchedule）：窗口列表变了马上看，否则离上次看满 60 秒才看；面板隐藏、开关关着、金额还没算好时不看。
//   看键、重算都在单独的低优先级队列上（EfficiencyWorker），主线程只比较窗口列表和时间。
// - 菜单里今天的有效率：打开菜单时只显示上次的数，离上次看满 60 秒才在后台看键、需要时重算（不加定时计算）。

/// 效率那一行的全部输入，直接当缓存键（2026-11-07）。都一样，结果就一样：
/// - queries：这次要算的窗口：窗口 ID、会话（按先后）、从窗口打开的时候算（还开着，没有终点），顺序和面板上一样；
/// - versions：引擎的分析版本（analysisVersions()）：
///   - 全部会话的数据版本：文件偏移之和、文件数、最后修改时间、是否已转成汇总、回复归属的变化次数，
///     正在运行的会话还有进程状态和两个时间门槛（主线程空闲后 60 秒内、每个文件 10 分钟内有没有写入）。
///     可疑的基准用你全部会话的轮次，所以是全部会话的，不只是查询里的；
///   - 窗口表的版本：窗口开、关、换会话都会变（“算给后打开的窗口”要用）。
/// 不在键里的：分析规则和权重（写死的常量，换了要重新编译）；“现在”（只通过版本里的两个时间门槛、窗口表里还开着的窗口影响结果，
/// 还开着的窗口算到“现在”，但只有它打开以后的轮次才看它，而新的轮次一定带来新数据、版本就变了）。
/// **以后效率那一行多读了什么，要加进这里。**
struct EfficiencyInputs: Equatable, Sendable {
    var queries: [EfficiencyQuery]
    var versions: AnalysisVersions
}

/// 卡片上效率那一行显示什么
enum CardEfficiency: Equatable, Sendable {
    /// 还没算出来（第一次、窗口刚出现）：写“…”
    case pending
    /// 算过了，这个窗口开着时还没有开始的轮次：写“—”
    case none
    case value(EfficiencySummary)
}

/// 什么时候看键（纯计算，自检直接测它）：窗口列表变了马上看；否则离上次看满 60 秒才看（时钟往回拨了也看一次）；
/// 面板隐藏、开关关着（或者金额还没算好）时不看
struct EfficiencySchedule: Sendable {
    static let interval: TimeInterval = 60
    var lastQueries: [EfficiencyQuery]?
    var lastCheck: Date?

    func shouldCheck(_ queries: [EfficiencyQuery], now: Date, visible: Bool, enabled: Bool) -> Bool {
        guard visible, enabled else { return false }
        if queries != lastQueries { return true }
        guard let lastCheck else { return true }
        return now.timeIntervalSince(lastCheck) >= Self.interval || now < lastCheck
    }
}

/// 看一次键，需要时重算（在后台队列上调用；--dump-windows 和自检也直接用）
enum EfficiencyComputer {
    struct Result: Sendable {
        let inputs: EfficiencyInputs
        let summaries: [String: EfficiencySummary]
        let usedCache: Bool
    }

    /// cache：上次的输入和结果（没有就是第一次）。输入没变就用上次的结果，变了才让引擎重算
    static func run(engine: TokenEfficiencyEngine, queries: [EfficiencyQuery],
                    cache: (inputs: EfficiencyInputs, summaries: [String: EfficiencySummary])?) -> Result {
        // 面板上没有窗口：什么都不用算（不然第一次看键也会为了可疑基准把全部会话分析一遍，停顿点 4 的评审指出）
        if queries.isEmpty {
            return Result(inputs: EfficiencyInputs(queries: [], versions: AnalysisVersions(sessions: [:], windows: "")),
                          summaries: [:], usedCache: cache?.inputs.queries.isEmpty == true)
        }
        if let cache, EfficiencyInputs(queries: queries, versions: engine.analysisVersions()) == cache.inputs {
            return Result(inputs: cache.inputs, summaries: cache.summaries, usedCache: true)
        }
        let batch = engine.efficiencySummaries(queries)
        // 键用引擎算的时候的版本（算的过程中又来了新数据的话，下次看键时版本对不上，就再算一次）
        return Result(inputs: EfficiencyInputs(queries: queries, versions: batch.versions), summaries: batch.summaries,
                      usedCache: false)
    }

    /// 不用缓存、从完整分析重算（核对用）：每个查询里引擎算进来的那几轮（efficiencyEpisodes），按会话 ID、轮次先后，
    /// 把完整分析（analysis，可疑由引擎的 applyBaseline 标）里这几轮的数加起来。和 efficiencySummaries 同一个加法顺序，应该逐位相同
    static func reference(engine: TokenEfficiencyEngine, queries: [EfficiencyQuery]) -> [String: EfficiencySummary] {
        var out: [String: EfficiencySummary] = [:]
        for q in queries {
            let included = engine.efficiencyEpisodes(q)
            var s = EfficiencySummary(analyzedWeighted: 0, effectiveWeighted: 0, wasteWeighted: 0, carryWeighted: 0,
                                      suspiciousEpisodes: 0, episodes: 0)
            for sid in Set(q.sessionIds).sorted() {
                guard let a = engine.analysis(sessionId: sid), let mine = included[sid] else { continue }
                for e in a.episodes where mine.contains(e.metrics.index) {
                    s.episodes += 1
                    s.analyzedWeighted += SessionClassifierTotals.total(e.byCategory)
                    s.effectiveWeighted += e.byCategory[.effective] ?? 0
                    s.wasteWeighted += e.wasteWeighted
                    s.carryWeighted += e.carryWeighted
                    if e.suspicious { s.suspiciousEpisodes += 1 }
                }
            }
            if s.episodes > 0 { out[q.id] = s }
        }
        return out
    }

    /// 两份结果逐项比，不一样的列出来（一样就是空的）。数要完全相同（同一个加法顺序）
    static func differences(_ a: [String: EfficiencySummary], _ b: [String: EfficiencySummary]) -> [String] {
        var out: [String] = []
        for id in Set(a.keys).union(b.keys).sorted() {
            switch (a[id], b[id]) {
            case let (x?, y?) where x != y:
                out.append("\(id)：有效 \(x.effectiveWeighted) / \(y.effectiveWeighted)、浪费 \(x.wasteWeighted) / \(y.wasteWeighted)、"
                           + "携带 \(x.carryWeighted) / \(y.carryWeighted)、可疑 \(x.suspiciousEpisodes) / \(y.suspiciousEpisodes)、"
                           + "轮次 \(x.episodes) / \(y.episodes)")
            case (nil, _?): out.append("\(id)：前一份没有")
            case (_?, nil): out.append("\(id)：后一份没有")
            default: break
            }
        }
        return out
    }
}

/// 卡片上的窗口要算的效率查询：还开着的窗口，从打开的时候算，没有终点
func efficiencyQueries(_ rows: [WindowRow]) -> [EfficiencyQuery] {
    rows.map { EfficiencyQuery(id: $0.window.id, sessionIds: $0.window.sessions, since: $0.window.startedAt) }
}

/// 后台的队列和上次的结果（只在 queue 上碰）。面板和菜单各用一份缓存（channel）
final class EfficiencyWorker: @unchecked Sendable {
    let queue = DispatchQueue(label: "local.claude-usage-bar.efficiency", qos: .utility)
    private var cache: [String: (inputs: EfficiencyInputs, summaries: [String: EfficiencySummary])] = [:]

    /// queries 是 nil 时在队列上现算（菜单的“今天”：会话要从分析版本里取）
    func run(engine: TokenEfficiencyEngine, channel: String, queries: @escaping @Sendable () -> [EfficiencyQuery],
             completion: @escaping @MainActor @Sendable (EfficiencyComputer.Result, [EfficiencyQuery]) -> Void) {
        queue.async {
            let q = queries()
            let result = EfficiencyComputer.run(engine: engine, queries: q, cache: self.cache[channel])
            self.cache[channel] = (result.inputs, result.summaries)
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(result, q) } }
        }
    }
}

/// 面板卡片上效率那一行的数（主线程）。面板每次刷新时调 refresh：只比较窗口列表和时间，要看键才交给后台
@MainActor
final class PanelEfficiencyTracker {
    let engine: TokenEfficiencyEngine
    private let worker: EfficiencyWorker
    private(set) var schedule = EfficiencySchedule()
    private(set) var running = false
    private(set) var summaries: [String: EfficiencySummary] = [:]
    /// 上次算过的窗口（在这里面、又没有数的是“—”，不在的是“…”）
    private(set) var computedIDs: Set<String> = []
    /// 有新的数了（面板据此重排卡片）
    var onUpdate: (() -> Void)?
    /// 自检、计时用：看了几次键、其中重算了几次
    private(set) var checks = 0
    private(set) var recomputes = 0

    init(engine: TokenEfficiencyEngine, worker: EfficiencyWorker) {
        self.engine = engine
        self.worker = worker
    }

    /// visible：面板显示着；enabled：效率那一行开着、而且金额已经算好（引擎回填完）
    func refresh(_ queries: [EfficiencyQuery], now: Date = Date(), visible: Bool, enabled: Bool) {
        guard !running, schedule.shouldCheck(queries, now: now, visible: visible, enabled: enabled) else { return }
        schedule.lastQueries = queries
        schedule.lastCheck = now
        running = true
        checks += 1
        let engine = self.engine
        worker.run(engine: engine, channel: "panel", queries: { queries }) { [weak self] result, q in
            guard let self else { return }
            self.running = false
            if !result.usedCache { self.recomputes += 1 }
            let ids = Set(q.map(\.id))
            let changed = result.summaries != self.summaries || ids != self.computedIDs
            self.summaries = result.summaries
            self.computedIDs = ids
            if changed { self.onUpdate?() }
        }
    }

    func state(for id: String) -> CardEfficiency {
        if let s = summaries[id] { return .value(s) }
        return computedIDs.contains(id) ? .none : .pending
    }
}

/// 菜单里今天的有效率（主线程）：今天开始的轮次、全部会话，不分窗口
@MainActor
final class TodayEfficiencyTracker {
    let engine: TokenEfficiencyEngine
    private let worker: EfficiencyWorker
    private(set) var value: CardEfficiency = .pending
    private var lastCheck: Date?
    private(set) var running = false
    var onUpdate: (() -> Void)?
    private(set) var checks = 0
    private(set) var recomputes = 0

    init(engine: TokenEfficiencyEngine, worker: EfficiencyWorker) {
        self.engine = engine
        self.worker = worker
    }

    /// 今天的查询：分析版本里的全部会话，从今天 0 点起开始的轮次（不是窗口：不按窗口分）
    nonisolated static func query(engine: TokenEfficiencyEngine, now: Date, calendar: Calendar = .current) -> EfficiencyQuery {
        EfficiencyQuery(id: "today", sessionIds: engine.analysisVersions().sessions.keys.sorted(),
                        since: calendar.startOfDay(for: now), isWindow: false)
    }

    /// 打开菜单时调：先显示上次的数（value），离上次看满 60 秒才在后台看键、需要时重算；算完调 onUpdate
    func menuOpened(now: Date = Date()) {
        guard !running else { return }
        if let lastCheck, now >= lastCheck, now.timeIntervalSince(lastCheck) < EfficiencySchedule.interval { return }
        lastCheck = now
        running = true
        checks += 1
        let engine = self.engine
        worker.run(engine: engine, channel: "today", queries: { [Self.query(engine: engine, now: now)] }) { [weak self] result, _ in
            guard let self else { return }
            self.running = false
            if !result.usedCache { self.recomputes += 1 }
            let v: CardEfficiency = result.summaries["today"].map { .value($0) } ?? .none
            if v != self.value {
                self.value = v
                self.onUpdate?()
            }
        }
    }
}

// MARK: - 显示

/// 有效率的写法：整数百分比（卡片地方小）；没有分母是 “—”
func efficiencyPercentText(_ s: EfficiencySummary) -> String {
    s.effectiveRatio.map { String(format: "%.0f%%", $0 * 100) } ?? "—"
}

/// 鼠标提示：有效、浪费、上下文携带各多少（加权）和占比，可疑轮次；点这一行看详情
func efficiencyTooltip(_ e: CardEfficiency, clickable: Bool) -> String {
    switch e {
    case .pending: return "正在算这个窗口的有效率…"
    case .none: return "这个窗口打开以后还没有开始新的一轮（发一条 prompt 以后才有）" + (clickable ? "\n点这一行看详情（① 总览）" : "")
    case .value(let s):
        let total = max(s.analyzedWeighted, 1)
        func part(_ v: Double) -> String { "\(weightedText(v))（\(String(format: "%.0f%%", v / total * 100))）" }
        return "有效率（加权 token）\(efficiencyPercentText(s))：有效 \(part(s.effectiveWeighted)) · 浪费 \(part(s.wasteWeighted))"
            + " · 上下文携带 \(part(s.carryWeighted))\n窗口开着时开始的 \(s.episodes) 轮里，可疑 \(s.suspiciousEpisodes) 轮（规则判断，尚未评估）"
            + (clickable ? "\n点这一行看详情（① 总览）" : "")
    }
}

/// 迷你堆叠条：有效（绿）、浪费（橙）、上下文携带（紫），和详情窗口 ① 的颜色一样；底下一条浅灰的轨道
final class EfficiencyBarView: NSView {
    var parts: (effective: Double, waste: Double, carry: Double) = (0, 0, 0) {
        didSet { if parts != oldValue { needsDisplay = true } }
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = min(bounds.height / 2, 3)
        let track = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        track.fill()
        let total = parts.effective + parts.waste + parts.carry
        guard total > 0 else { return }
        NSGraphicsContext.saveGraphicsState()
        track.addClip()
        var x: CGFloat = 0
        for (v, color) in [(parts.effective, NSColor.systemGreen), (parts.waste, NSColor.systemOrange), (parts.carry, NSColor.systemPurple)] {
            let w = bounds.width * CGFloat(v / total)
            guard w > 0 else { continue }
            color.setFill()
            NSRect(x: x, y: 0, width: w, height: bounds.height).fill()
            x += w
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// 菜单里今天的有效率那一行（和 NoteRow 一样宽）：“今天的有效率 62%”、迷你堆叠条、可疑轮次
final class TodayEfficiencyRow: NSView {
    private let label = NSTextField(labelWithString: "")
    private let bar = EfficiencyBarView()
    private let detail = NSTextField(labelWithString: "")

    init(_ value: CardEfficiency) {
        super.init(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 38))
        label.font = .systemFont(ofSize: 12)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        for v in [label, bar, detail] as [NSView] { addSubview(v) }
        update(value)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// 菜单开着时算完了也能换（不用重建菜单）
    func update(_ value: CardEfficiency) {
        switch value {
        case .pending:
            label.stringValue = "今天的有效率 …"
            label.textColor = .secondaryLabelColor
            detail.stringValue = "正在算（在后台，不影响菜单）"
            bar.isHidden = true
        case .none:
            label.stringValue = "今天的有效率 —"
            label.textColor = .secondaryLabelColor
            detail.stringValue = "今天还没有开始的轮次"
            bar.isHidden = true
        case .value(let s):
            label.stringValue = "今天的有效率 \(efficiencyPercentText(s))"
            label.textColor = .labelColor
            detail.stringValue = "今天开始的 \(s.episodes) 轮 · 可疑 \(s.suspiciousEpisodes) 轮（规则判断，尚未评估）"
            bar.parts = (s.effectiveWeighted, s.wasteWeighted, s.carryWeighted)
            bar.isHidden = false
        }
        toolTip = efficiencyTooltip(value, clickable: false).replacingOccurrences(of: "窗口开着时开始的", with: "今天开始的")
        layoutParts()
    }

    private func layoutParts() {
        let inner = menuWidth - paddingLeft - 14
        let labelWidth = min(inner * 0.55, fittingWidth(label))
        label.frame = NSRect(x: paddingLeft, y: 18, width: labelWidth, height: 17)
        bar.frame = NSRect(x: paddingLeft + labelWidth + 8, y: 23, width: max(0, inner - labelWidth - 8), height: 6)
        detail.frame = NSRect(x: paddingLeft, y: 2, width: inner, height: 15)
    }
}

// MARK: - --dump-windows 第五行

/// 效率那一行的缓存与重算（--dump-windows 最后一行，2026-11-07）：输入没变时再算一次用了上次的结果，
/// 而且和不用缓存、从完整分析重算的逐项相同
struct EfficiencyCacheCheck: Sendable {
    var windows = 0
    var usedCache = false
    var differences: [String] = []
    var freshSeconds = 0.0          // 第一次算（没有缓存）的 CPU 时间
    var cachedSeconds = 0.0         // 再算一次（用上次的结果）的 CPU 时间
    var matches: Bool { usedCache && differences.isEmpty }
}

func efficiencyCacheCheck(engine: TokenEfficiencyEngine, queries: [EfficiencyQuery]) -> EfficiencyCacheCheck {
    let t0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    let first = EfficiencyComputer.run(engine: engine, queries: queries, cache: nil)
    let t1 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    let second = EfficiencyComputer.run(engine: engine, queries: queries, cache: (first.inputs, first.summaries))
    let t2 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    let reference = EfficiencyComputer.reference(engine: engine, queries: queries)
    return EfficiencyCacheCheck(windows: queries.count, usedCache: second.usedCache && !first.usedCache,
                                differences: EfficiencyComputer.differences(second.summaries, reference),
                                freshSeconds: Double(t1 - t0) / 1e9, cachedSeconds: Double(t2 - t1) / 1e9)
}

func efficiencyCacheCheckText(_ c: EfficiencyCacheCheck) -> String {
    func ms(_ seconds: Double) -> String { String(format: "%.1f", seconds * 1000) }
    if c.matches {
        return "  ✓ 效率那一行的缓存与重算一致：输入没变，再算一次用了上次的结果，\(c.windows) 个窗口的有效、浪费、携带、可疑轮次和轮次数"
            + "都和不用缓存、从完整分析重算的一样（第一次算用了 \(ms(c.freshSeconds)) 毫秒 CPU，用上次的结果 \(ms(c.cachedSeconds)) 毫秒）"
    }
    if !c.usedCache {
        return "  ⚠ 效率那一行的缓存没用上：输入没变，再算一次却又重算了"
            + (c.differences.isEmpty ? "" : "；和重算的也不一样：" + c.differences.prefix(5).joined(separator: "；"))
    }
    return "  ⚠ 效率那一行的缓存与重算不一致：" + c.differences.prefix(5).joined(separator: "；")
}

// MARK: - 自检（--selftest）：效率那一行

/// 等后台算完（自检用：主循环转着，后台算完回主线程的那一下才跑得到）
@MainActor
private func waitUntil(timeout: TimeInterval = 20, _ done: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    return done()
}

@MainActor
func runEfficiencySelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    // 排版（卡片的部件在 Panel.swift 里看）
    efficiencyRowLayoutChecks(check)

    // 缓存：照「窗口金额的缓存」，每一步都和不用缓存、从完整分析重算的比
    let fx: DetailFixture
    do { fx = try DetailFixture.make() } catch {
        check("建假数据：\(error)", false)
        return false
    }
    defer { fx.cleanup() }
    let engine = fx.engine
    let both = [EfficiencyQuery(id: fx.windowID, sessionIds: [fx.first, fx.second], since: fx.windowOpened)]
    let first = EfficiencyComputer.run(engine: engine, queries: both, cache: nil)
    let firstRef = EfficiencyComputer.reference(engine: engine, queries: both)
    check("第一次算（没有缓存）：重算了，和不用缓存、从完整分析重算的逐项相同（\(first.summaries[fx.windowID]?.episodes ?? 0) 轮）",
          !first.usedCache && first.summaries == firstRef && (first.summaries[fx.windowID]?.episodes ?? 0) > 0)
    let again = EfficiencyComputer.run(engine: engine, queries: both, cache: (first.inputs, first.summaries))
    check("输入没变再算一次：用了上次的结果，一样", again.usedCache && again.summaries == first.summaries)
    // 会话有新数据：第一个会话多一个子 agent 的记录
    let projects = fx.root.appendingPathComponent("projects")
    var wrote = true
    do {
        try writeDetailFixtureSubagent(projects: projects, sessionId: fx.first, agentId: "a0fixture02",
                                       start: fx.windowOpened.timeIntervalSince1970 + 200)
    } catch { wrote = false }
    _ = engine.refreshSync()
    let fresh = EfficiencyComputer.run(engine: engine, queries: both, cache: (again.inputs, again.summaries))
    check("会话有新数据（多了一个子 agent 的记录）：分析版本变了，重算，和完整分析重算的一样",
          wrote && !fresh.usedCache && fresh.inputs.versions.sessions[fx.first] != first.inputs.versions.sessions[fx.first]
            && fresh.summaries == EfficiencyComputer.reference(engine: engine, queries: both))
    // 换会话（/clear 以后只剩第二个会话）
    let onlySecond = [EfficiencyQuery(id: fx.windowID, sessionIds: [fx.second], since: fx.windowOpened)]
    let switched = EfficiencyComputer.run(engine: engine, queries: onlySecond, cache: (fresh.inputs, fresh.summaries))
    check("换会话：查询变了，重算，和完整分析重算的一样",
          !switched.usedCache && switched.summaries == EfficiencyComputer.reference(engine: engine, queries: onlySecond)
            && switched.summaries != fresh.summaries)
    // 窗口表变了（别的窗口打开、关掉）：窗口表的版本变了，重算
    let otherOpened = fx.windowOpened.addingTimeInterval(-86_400)
    try? engine.recordWindowsSync([WindowRecord(id: "9191-\(Int(otherOpened.timeIntervalSince1970 * 1000))", pid: 9191,
                                                openedAt: otherOpened, closedAt: otherOpened.addingTimeInterval(600),
                                                closeObserved: true, sessions: ["00000000-0000-4000-8000-00000000ffff"])],
                                  at: otherOpened.addingTimeInterval(600))
    let windowsChanged = EfficiencyComputer.run(engine: engine, queries: onlySecond, cache: (switched.inputs, switched.summaries))
    check("窗口表变了（别的窗口开过、关了）：窗口表的版本变了，重算，数一样（不共用会话）",
          !windowsChanged.usedCache && windowsChanged.inputs.versions.windows != switched.inputs.versions.windows
            && windowsChanged.summaries == switched.summaries)

    // 什么时候看键
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    var schedule = EfficiencySchedule()
    let firstCheck = schedule.shouldCheck(both, now: t0, visible: true, enabled: true)
    schedule.lastQueries = both
    schedule.lastCheck = t0
    check("什么时候看键：第一次看；窗口列表不变时 59 秒内不看、满 60 秒看；窗口列表变了马上看；时钟往回拨了看一次；面板隐藏、开关关着不看",
          firstCheck && !schedule.shouldCheck(both, now: t0.addingTimeInterval(59), visible: true, enabled: true)
            && schedule.shouldCheck(both, now: t0.addingTimeInterval(60), visible: true, enabled: true)
            && schedule.shouldCheck(onlySecond, now: t0.addingTimeInterval(1), visible: true, enabled: true)
            && schedule.shouldCheck(both, now: t0.addingTimeInterval(-5), visible: true, enabled: true)
            && !schedule.shouldCheck(onlySecond, now: t0.addingTimeInterval(600), visible: false, enabled: true)
            && !schedule.shouldCheck(onlySecond, now: t0.addingTimeInterval(600), visible: true, enabled: false))

    // 面板那一侧整个走一遍（后台队列、回主线程）：看了几次键、重算了几次
    let tracker = PanelEfficiencyTracker(engine: engine, worker: EfficiencyWorker())
    var updates = 0
    tracker.onUpdate = { updates += 1 }
    let now = Date()
    tracker.refresh(onlySecond, now: now, visible: true, enabled: true)
    let done1 = waitUntil { !tracker.running }
    let afterFirst = (tracker.checks, tracker.recomputes, tracker.state(for: fx.windowID))
    tracker.refresh(onlySecond, now: now.addingTimeInterval(10), visible: true, enabled: true)     // 不到 60 秒：不看
    tracker.refresh(onlySecond, now: now.addingTimeInterval(61), visible: true, enabled: true)     // 满 60 秒：看，键没变
    let done2 = waitUntil { !tracker.running }
    let afterMinute = (tracker.checks, tracker.recomputes)
    tracker.refresh(both, now: now.addingTimeInterval(200), visible: false, enabled: true)          // 面板隐藏：不看
    tracker.refresh(both, now: now.addingTimeInterval(200), visible: true, enabled: false)          // 开关关着：不看
    let afterHidden = tracker.checks
    tracker.refresh(both, now: now.addingTimeInterval(62), visible: true, enabled: true)            // 窗口列表变了：马上看
    let done3 = waitUntil { !tracker.running }
    let expected = EfficiencyComputer.reference(engine: engine, queries: both)[fx.windowID]
    check("面板那一侧：第一次看键、重算（\(afterFirst.0) / \(afterFirst.1)），数和完整分析的一样；10 秒后不看，61 秒后看了、键没变不重算"
          + "（\(afterMinute.0) / \(afterMinute.1)）；面板隐藏、开关关着不看；窗口列表变了马上看、重算（\(tracker.checks) / \(tracker.recomputes)）；"
          + "每次有新的数才通知面板（\(updates) 次）",
          done1 && done2 && done3 && afterFirst.0 == 1 && afterFirst.1 == 1
            && afterFirst.2 == (EfficiencyComputer.reference(engine: engine, queries: onlySecond)[fx.windowID].map { .value($0) } ?? .none)
            && afterMinute == (2, 1) && afterHidden == 2 && tracker.checks == 3 && tracker.recomputes == 2
            && tracker.state(for: fx.windowID) == (expected.map { .value($0) } ?? .none) && updates == 2
            && tracker.state(for: "没有这个窗口") == .pending)

    // 菜单里今天的有效率：今天开始的轮次、全部会话、不分窗口
    let today = TodayEfficiencyTracker(engine: engine, worker: EfficiencyWorker())
    today.menuOpened(now: now)
    let todayDone = waitUntil { !today.running }
    let todayQuery = TodayEfficiencyTracker.query(engine: engine, now: now)
    let todayRef = EfficiencyComputer.reference(engine: engine, queries: [todayQuery])["today"]
    today.menuOpened(now: now.addingTimeInterval(30))        // 不到 60 秒：只显示上次的数
    check("菜单里今天的有效率：在后台算，和完整分析重算的一样（今天开始的轮次、全部 \(todayQuery.sessionIds.count) 个会话）；"
          + "30 秒内再打开菜单不看键（看了 \(today.checks) 次）",
          todayDone && today.value == (todayRef.map { .value($0) } ?? .none) && today.checks == 1 && !todayQuery.isWindow)

    // --dump-windows 第五行
    let dump = efficiencyCacheCheck(engine: engine, queries: both)
    check("--dump-windows 第五行“效率那一行的缓存与重算一致”打 ✓（再算一次用了上次的结果、和完整分析重算的一样）"
          + (dump.differences.isEmpty ? "" : "：" + dump.differences.joined(separator: "；")),
          dump.matches && efficiencyCacheCheckText(dump).hasPrefix("  ✓ 效率那一行的缓存与重算一致"))

    // 和详情窗口 ① 一样：一个还开着的窗口（后打开、用第二个会话），卡片那一侧的查询和详情窗口看整个窗口时的数逐位相同
    let liveOpened = fx.windowOpened.addingTimeInterval(1700)
    let liveID = "8888-\(Int(liveOpened.timeIntervalSince1970 * 1000))"
    try? engine.recordWindowsSync([WindowRecord(id: liveID, pid: 8888, openedAt: liveOpened, cwd: "/Users/fixture/Projects/demo-app",
                                                kind: "interactive", entrypoint: "cli", sessions: [fx.second])], at: Date())
    let tracked = TrackedWindow(id: liveID, pid: 8888, startedAt: liveOpened, sessions: [fx.second], cwd: "/Users/fixture/Projects/demo-app",
                                tty: nil, kind: "interactive", entrypoint: "cli", name: nil, nameSource: nil, lastSeenAt: Date(), endedAt: nil)
    let cardQueries = efficiencyQueries([WindowRow(window: tracked, live: nil, stats: WindowStats())])
    let card = EfficiencyComputer.run(engine: engine, queries: cardQueries, cache: nil).summaries[liveID]
    let detail = DetailLoader.load(engine: engine, target: .window(id: liveID, openedAt: liveOpened), scope: nil)
    check("效率那一行和详情窗口 ① 的数一样：还开着的窗口，卡片那一侧的查询和详情窗口看整个窗口时，有效、浪费、携带、各类别之和、轮次、可疑数逐位相同"
          + "（\(card?.episodes ?? 0) 轮）",
          card != nil && detail?.efficiency == card && detail?.overview?.analyzedWeighted == card?.analyzedWeighted
            && detail?.overview?.effectiveWeighted == card?.effectiveWeighted && detail?.overview?.wasteWeighted == card?.wasteWeighted
            && detail?.overview?.carryWeighted == card?.carryWeighted && detail?.overview?.episodes == card?.episodes
            && detail?.overview?.suspiciousEpisodes == card?.suspiciousEpisodes)

    print(ok ? "效率那一行全部通过" : "效率那一行有失败")
    return ok
}

// MARK: - --render：效率那一行的图

/// 面板（最窄、默认、宽两列）和菜单里今天的有效率那一段，浅色、深色各一张。示例数据：有数、有可疑、还没算出来、没有轮次
@MainActor
func renderEfficiencyPreviews(to dir: URL) -> [String] {
    let now = Date()
    let snapshot = sampleWindowSnapshot(now: now)
    func summary(_ e: Double, _ w: Double, _ c: Double, suspicious: Int, episodes: Int) -> EfficiencySummary {
        EfficiencySummary(analyzedWeighted: (e + w + c) * 1_000_000, effectiveWeighted: e * 1_000_000, wasteWeighted: w * 1_000_000,
                          carryWeighted: c * 1_000_000, suspiciousEpisodes: suspicious, episodes: episodes)
    }
    let states: [String: CardEfficiency] = [
        "sample-1": .value(summary(0.62, 0.25, 0.13, suspicious: 2, episodes: 14)),
        "sample-2": .value(summary(0.81, 0.09, 0.10, suspicious: 0, episodes: 6)),
        "sample-3": .pending,
        "sample-4": .none,
        "sample-7": .value(summary(0.38, 0.47, 0.15, suspicious: 5, episodes: 11)),
    ]
    var files: [String] = []
    for (name, appearance) in [("light", NSAppearance(named: .aqua)!), ("dark", NSAppearance(named: .darkAqua)!)] {
        for (file, width) in [("efficiency-panel-narrow", PanelGeometry.minWidth), ("efficiency-panel-default", panelWidth),
                              ("efficiency-panel-wide", 720)] as [(String, CGFloat)] {
            let content = PanelContentView(frame: NSRect(x: 0, y: 0, width: width, height: 400))
            content.efficiencyState = { states[$0] ?? .pending }
            let height = content.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: false, now: now)
            content.setFrameSize(NSSize(width: width, height: height))
            content.layoutSubtreeIfNeeded()
            let background = BackgroundView(frame: content.frame)
            background.color = .windowBackgroundColor
            background.addSubview(content)
            let path = dir.appendingPathComponent("\(file)-\(name).png")
            savePNG(background, appearance: appearance, to: path)
            files.append(path.lastPathComponent)
        }
        // 菜单：花费那一段下面的今天的有效率（有数、还没算出来两种）
        var rows = costSectionRows(sampleCostSummary(now: now), now: now, refreshEvery: intervalText(seconds: defaultCostIntervalSeconds))
        rows.append(TodayEfficiencyRow(.value(summary(0.66, 0.21, 0.13, suspicious: 3, episodes: 27))))
        rows.append(SeparatorView())
        rows.append(TodayEfficiencyRow(.pending))
        let path = dir.appendingPathComponent("efficiency-menu-\(name).png")
        savePNG(stackPanel(rows), appearance: appearance, to: path)
        files.append(path.lastPathComponent)
    }
    return files
}
