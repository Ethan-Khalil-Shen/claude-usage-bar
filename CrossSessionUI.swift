import AppKit
import Charts
import SwiftUI
import TokenEfficiencyCore

// MARK: - ④ 跨会话模式（开发说明“界面”④；2026-11-08 第 5 阶段，方案第二版）
//
// 近 30 天所有会话：各浪费类别的占比趋势（每天一根，只画浪费、按类别堆叠；有效率在悬停和下面那行合计里）；评审里反复出现的
// 问题类型（每轮只取最新一条评审，一条评审里同一类型只算一次）；CLAUDE.md 建议按出现次数排、「复制全部建议」；按项目筛；
// 有 N 条记录未识别。只用加权 token，口径切换在 ④ 不起作用。趋势是规则判断（标“规则判断，尚未评估”），评审那两块是推断。

/// 一种问题类型出现了几次（有这个类型的评审条数）
struct CrossIssueCount: Sendable, Equatable {
    let type: String
    var count: Int
    /// 最近一次评审里这个类型的依据
    var latestEvidence: String
    var latestAt: Date
    /// 出现在哪几轮（会话、第几轮；整个会话的评审是 -1）
    var refs: [CrossReviewRef]
}

struct CrossReviewRef: Sendable, Equatable, Hashable {
    let sessionId: String
    let episode: Int
}

/// 一条 CLAUDE.md 建议（去掉首尾空白、合并连续空白、统一全半角和大小写以后完全相同的算一条）
struct CrossSuggestion: Sendable, Equatable {
    /// 最近一次的原文
    var text: String
    var count: Int
    var latestAt: Date
    /// 来自哪几个会话（按先后）
    var sessions: [String]
    /// 来自哪几个项目
    var projects: [String]
    /// 最近一次出现在哪个项目（「复制全部建议」按它分组；评审轻 3：原来用 projects.last，是“最后一个第一次出现的项目”）
    var latestProject: String?
}

/// 一个项目（会话的工作目录，没有就用项目目录）：完整路径、显示的名字（文件夹名，重名时带上一级）、30 天的加权
struct CrossProject: Sendable, Equatable, Hashable {
    let path: String
    let label: String
    let weighted: Double
}

struct CrossSessionReport: Sendable {
    /// 筛过项目的（没筛就是全部）
    let data: CrossSessionData
    /// 全部项目（不受筛选影响），按 30 天的加权从大到小
    let projects: [CrossProject]
    let project: String?
    /// 一轮的评审、整个会话的评审里的问题类型，按次数排
    let issues: [CrossIssueCount]
    let sessionIssues: [CrossIssueCount]
    let suggestions: [CrossSuggestion]
    /// 近 30 天（按评审时间）一共几条评审（每轮最新的一条）
    let reviewCount: Int
    let sessionTitles: [String: String]
    let loadSeconds: Double
    let loadedAt: Date
    /// 分天用的日历（界面上悬停、点哪天也用它，和引擎分天的一样）
    let calendar: Calendar

    static let days = 30

    /// 建报告（后台调用）：引擎给按天、按会话的数，评审从库里读每轮最新的一条。不看评审的 prompt_id：会话重新读过、轮次对不上时
    /// ③ 不显示那条评审，④ 照样数它的问题类型（类型的统计不受编号影响；点开看是哪几轮时，那一轮在 ③ 里不显示那条评审）
    static func build(engine: TokenEfficiencyEngine, project: String?, now: Date = Date(), calendar: Calendar = .current) -> CrossSessionReport {
        let started = Date()
        let all = engine.crossSessionSummary(days: days, now: now, calendar: calendar)
        let data = project == nil ? all : engine.crossSessionSummary(days: days, now: now, calendar: calendar, project: project)
        let projects = projectList(all.sessions)
        let first = all.days.first?.start ?? calendar.startOfDay(for: now)
        // 会话 → 项目：30 天里有轮次的从汇总取，其余（评审得早、最近没轮次的）问引擎
        var projectOf = Dictionary(all.sessions.map { ($0.id, $0.project) }, uniquingKeysWith: { a, _ in a })
        var titles = Dictionary(all.sessions.map { ($0.id, $0.title ?? String($0.id.prefix(8))) }, uniquingKeysWith: { a, _ in a })
        let reviews = engine.latestReviews(since: first).filter { r in
            if projectOf[r.sessionId] == nil, let s = engine.session(id: r.sessionId) {
                projectOf[r.sessionId] = s.cwd ?? s.projectDirectory
                titles[r.sessionId] = s.title ?? String(r.sessionId.prefix(8))
            }
            return project.map { projectOf[r.sessionId] == $0 } ?? true
        }
        let groups = aggregate(reviews, projectOf: projectOf)
        return CrossSessionReport(data: data, projects: projects, project: project, issues: groups.issues,
                                  sessionIssues: groups.sessionIssues, suggestions: groups.suggestions, reviewCount: reviews.count,
                                  sessionTitles: titles, loadSeconds: Date().timeIntervalSince(started), loadedAt: now, calendar: calendar)
    }

    /// 项目列表：按完整路径分，显示文件夹名；重名的带上一级目录，还重名就写完整路径（主目录写成 ~）；没有路径的写“（不知道是哪个项目）”；
    /// 按加权从大到小
    static func projectList(_ sessions: [CrossSessionSession]) -> [CrossProject] {
        var weighted: [String: Double] = [:]
        for s in sessions { weighted[s.project, default: 0] += s.weighted }
        var labels: [String: String] = [:]
        for (_, paths) in Dictionary(grouping: weighted.keys, by: shortLabel) {
            guard paths.count > 1 else { labels[paths[0]] = shortLabel(paths[0]); continue }
            for (label, same) in Dictionary(grouping: paths, by: parentLabel) {
                for path in same { labels[path] = same.count == 1 ? label : (path as NSString).abbreviatingWithTildeInPath }
            }
        }
        return weighted.map { CrossProject(path: $0.key, label: labels[$0.key] ?? shortLabel($0.key), weighted: $0.value) }
            .sorted { $0.weighted != $1.weighted ? $0.weighted > $1.weighted : $0.path < $1.path }
    }

    static func shortLabel(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? (path.isEmpty ? "（不知道是哪个项目）" : path) : name
    }

    private static func parentLabel(_ path: String) -> String {
        let parent = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        return parent.isEmpty || parent == "/" ? shortLabel(path) : parent + "/" + shortLabel(path)
    }

    /// 问题类型和 CLAUDE.md 建议的计数（方案第二版第 8、12 条）
    static func aggregate(_ reviews: [PromptReview], projectOf: [String: String])
        -> (issues: [CrossIssueCount], sessionIssues: [CrossIssueCount], suggestions: [CrossSuggestion]) {
        func count(_ list: [PromptReview]) -> [CrossIssueCount] {
            var out: [String: CrossIssueCount] = [:]
            for r in list.sorted(by: { $0.createdAt < $1.createdAt }) {
                // 一条评审里同一类型只算一次；依据取这条评审里这个类型的第一条
                var seen = Set<String>()
                for issue in r.issues where !seen.contains(issue.type) {
                    seen.insert(issue.type)
                    var c = out[issue.type] ?? CrossIssueCount(type: issue.type, count: 0, latestEvidence: "", latestAt: .distantPast, refs: [])
                    c.count += 1
                    c.latestEvidence = issue.evidence
                    c.latestAt = r.createdAt
                    c.refs.append(CrossReviewRef(sessionId: r.sessionId, episode: r.episode))
                    out[issue.type] = c
                }
            }
            return out.values.sorted { $0.count != $1.count ? $0.count > $1.count : $0.type < $1.type }
        }
        var suggestions: [String: CrossSuggestion] = [:]
        for r in reviews.sorted(by: { $0.createdAt < $1.createdAt }) where !r.claudeMdSuggestion.isEmpty {
            let key = normalizedSuggestion(r.claudeMdSuggestion)
            guard !key.isEmpty else { continue }
            var s = suggestions[key] ?? CrossSuggestion(text: r.claudeMdSuggestion, count: 0, latestAt: .distantPast, sessions: [], projects: [])
            s.count += 1
            s.text = r.claudeMdSuggestion
            s.latestAt = r.createdAt
            if !s.sessions.contains(r.sessionId) { s.sessions.append(r.sessionId) }
            if let p = projectOf[r.sessionId] {
                if !s.projects.contains(p) { s.projects.append(p) }
                s.latestProject = p
            }
            suggestions[key] = s
        }
        let sorted = suggestions.values.sorted { $0.count != $1.count ? $0.count > $1.count : $0.latestAt > $1.latestAt }
        return (count(reviews.filter { $0.episode >= 0 }), count(reviews.filter { $0.episode < 0 }), sorted)
    }

    /// 比较 CLAUDE.md 建议用的写法：去掉首尾空白和行首的“- ”“* ”“• ”、合并连续空白（挨着中文的空格去掉）、全角字母数字和标点换成半角、
    /// 弯引号换成直引号、句末的句号分号问号叹号省略号去掉、大小写不分
    static func normalizedSuggestion(_ s: String) -> String {
        var scalars = String.UnicodeScalarView()
        for u in stripBullet(s.trimmingCharacters(in: .whitespacesAndNewlines)).unicodeScalars {
            switch u.value {
            case 0xFF01...0xFF5E: scalars.append(Unicode.Scalar(u.value - 0xFEE0)!)
            case 0x3000: scalars.append(" ")
            case 0x3002: scalars.append(".")
            case 0x201C, 0x201D: scalars.append("\"")
            case 0x2018, 0x2019: scalars.append("'")
            default: scalars.append(u)
            }
        }
        let collapsed = Array(String(scalars).lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " "))
        var t = ""
        for (i, ch) in collapsed.enumerated() {
            if ch == " ", (i > 0 && !collapsed[i - 1].isASCII) || (i + 1 < collapsed.count && !collapsed[i + 1].isASCII) { continue }
            t.append(ch)
        }
        while let last = t.last, ".;!?…".contains(last) { t.removeLast() }
        return t
    }

    /// 去掉开头的列表记号（“- ”“* ”“• ”“· ”，可以有几个）：模型有时自己写成一条列表，复制时不再多加一个“- ”
    static func stripBullet(_ s: String) -> String {
        var t = Substring(s)
        while let first = t.first, "-*•·".contains(first), t.dropFirst().first?.isWhitespace == true {
            t = t.dropFirst().drop(while: { $0.isWhitespace })
        }
        return String(t)
    }

    /// 「复制全部建议」：按次数排，一条一行（“- ”开头，条内换行换成空格）；看全部项目时按项目分组（一条算在它最近出现的项目下）
    func copyAllText() -> String {
        func line(_ s: CrossSuggestion) -> String {
            "- " + Self.stripBullet(s.text.trimmingCharacters(in: .whitespacesAndNewlines)).split(whereSeparator: { $0.isNewline }).joined(separator: " ")
        }
        guard project == nil else { return suggestions.map(line).joined(separator: "\n") }
        let labels = Dictionary(projects.map { ($0.path, $0.label) }, uniquingKeysWith: { a, _ in a })
        // 按完整路径分组（显示的名字可能重复），组的先后照每组第一条建议的先后
        var groups: [(path: String, list: [CrossSuggestion])] = []
        for s in suggestions {
            let p = s.latestProject ?? ""
            if let i = groups.firstIndex(where: { $0.path == p }) { groups[i].list.append(s) } else { groups.append((p, [s])) }
        }
        return groups.map { g in "## \(labels[g.path] ?? Self.shortLabel(g.path))\n" + g.list.map(line).joined(separator: "\n") }
            .joined(separator: "\n\n")
    }

    /// 30 天合计（和 ① 一样的分母：各类别之和）
    var total: CrossSessionDay {
        var t = CrossSessionDay(start: data.days.first?.start ?? loadedAt)
        for d in data.days {
            t.byCategory.merge(d.byCategory, uniquingKeysWith: +)
            t.unanalyzed += d.unanalyzed
            t.deadEnd += d.deadEnd
            t.overwrittenLater += d.overwrittenLater
            t.episodes += d.episodes
            t.sessions.formUnion(d.sessions)
        }
        return t
    }

    var unknownTotal: Int { data.unknownTypes.values.reduce(0, +) }
}

// MARK: - ④ 的缓存（2026-11-09 用户定：打开窗口时在后台算，存起来下次直接用）

/// 全部项目的 ④ 报告。打开会话历史窗口（取完历史列表以后）、切到 ④（没筛项目）时在后台算：同一时间只算一个
/// （会话历史那边是顺带算，用 utility；④ 那边是用户在等，用 userInitiated），
/// 算的时候又要了就算完再算一次（用上最新的数据）。算完存在这里、发通知；下次打开先显示存的，再在后台补新数据
/// （引擎的精简记录只重新分析有新数据的会话）。只在打开窗口时算：App 启动、空闲时不算，不挂计时器，不碰每次刷新的路径。
/// 按项目筛的不存（引擎的记录已经算好，筛一次很快）。存的结果跟着引擎：换了引擎（自检的假数据）就不用旧的
@MainActor
final class CrossSessionCache {
    static let shared = CrossSessionCache()
    static let changed = Notification.Name("ClaudeUsageBarCrossSessionCacheChanged")

    private weak var engine: TokenEfficiencyEngine?
    private var stored: CrossSessionReport?
    private var computing = false
    private var again = false
    private var generation = 0
    private var request: (calendar: Calendar, now: () -> Date)?
    /// 下一次算时用户是不是在等（④ 要的）：是就用 userInitiated，不然 utility（第 5 步之后的评审指出原来 ④ 在 userInitiated 上算）
    private var urgent = false

    /// 这个引擎上次算好的；没算过、换了引擎时是 nil
    func report(for engine: TokenEfficiencyEngine) -> CrossSessionReport? { self.engine === engine ? stored : nil }
    func isComputing(for engine: TokenEfficiencyEngine) -> Bool { self.engine === engine && computing }

    /// 在后台算一次全部项目的（已经在算就等它算完再算一次）。urgent：用户在等（④）
    func refresh(engine: TokenEfficiencyEngine, calendar: Calendar = .current, now: @escaping () -> Date = { Date() },
                 urgent: Bool = false) {
        if self.engine !== engine {
            self.engine = engine
            stored = nil
            computing = false
            again = false
            self.urgent = false
            generation += 1                  // 换引擎之前在算的，回来也不用
        }
        request = (calendar, now)
        if urgent { self.urgent = true }
        if computing {
            again = true
            return
        }
        start(engine)
    }

    private func start(_ engine: TokenEfficiencyEngine) {
        guard let req = request else { return }
        computing = true
        generation += 1
        let gen = generation, calendar = req.calendar, now = req.now()
        let queue = DispatchQueue.global(qos: urgent ? .userInitiated : .utility)   // 同一个引擎同一时间只算一个，靠 computing，不靠串行队列
        urgent = false
        NotificationCenter.default.post(name: Self.changed, object: self)
        queue.async { [weak engine] in
            guard let engine else { return }
            let report = CrossSessionReport.build(engine: engine, project: nil, now: now, calendar: calendar)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard gen == self.generation, self.engine === engine else { return }
                    self.stored = report
                    self.computing = false
                    if self.again {
                        self.again = false
                        self.start(engine)
                    }
                    NotificationCenter.default.post(name: Self.changed, object: self)
                }
            }
        }
    }
}

extension CrossSessionReport {
    /// 会话历史窗口底部、还没算好时的那一行
    static let computingLine = "跨会话（近 30 天）：计算中…"

    /// 会话历史窗口底部那一行：近 30 天的轮次、会话数、浪费占比、评审条数；更新中，或者是几点算的
    func historySummary(updating: Bool) -> String {
        let t = total
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        var s = "跨会话（近 30 天）：\(t.episodes) 轮、\(t.sessions.count) 个会话，浪费 \(ratioText(t.analyzed > 0 ? t.waste / t.analyzed : nil))"
        if reviewCount > 0 { s += "，评审 \(reviewCount) 条" }
        return s + (updating ? "（更新中…）" : "（\(f.string(from: loadedAt)) 算的）")
    }
}

// MARK: - 界面

/// 一类浪费在一天里的占比（画堆叠柱用）
private struct CrossBar: Identifiable {
    let id: String
    let day: Date
    let category: WasteCategory
    let share: Double
}

struct CrossSessionView: View {
    let model: DetailModel
    /// 项目选择器里“全部项目”的值（不会是路径；原来用 ""，和没有路径的项目撞上，评审的可选项）
    private static let allProjects = "\u{1}全部项目"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let r = model.cross {
                trend(r)
                Divider()
                reviews(r)
                Divider()
                suggestions(r)
                if r.unknownTotal > 0 {
                    Text("近 30 天的会话记录里有 \(groupedNumber(r.unknownTotal)) 条记录未识别（类型："
                         + r.data.unknownTypes.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value) 条" }.joined(separator: "、")
                         + "；跳过了，可能是 Claude Code 新加的）")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(Self.timeLine(r, updating: model.crossUpdating)).font(.caption2).foregroundStyle(.tertiary)
            } else {
                Text("计算中…").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var header: some View {
        HStack(spacing: 8) {
            Text("近 30 天，所有会话").font(.callout.bold())
            DetailBadge(text: "只用加权")
            Spacer()
            if let r = model.cross, !r.projects.isEmpty {
                Picker("项目", selection: Binding(get: { model.crossProject ?? Self.allProjects },
                                                  set: { model.onCrossProject?($0 == Self.allProjects ? nil : $0) })) {
                    Text("全部项目").tag(Self.allProjects)
                    ForEach(r.projects, id: \.path) { p in Text(p.label).tag(p.path) }
                }
                .frame(maxWidth: 260)
                .help(model.crossProject.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "全部项目")
            }
        }
    }

    // 各浪费类别的占比趋势：每天一根，只画浪费（按类别堆叠），点一根看那天的会话
    @ViewBuilder private func trend(_ r: CrossSessionReport) -> some View {
        let wasteCats = WasteCategory.allCases.filter(\.isWaste)
        let bars = r.data.days.flatMap { d -> [CrossBar] in
            let base = d.analyzed
            return wasteCats.compactMap { c in
                guard base > 0, let v = d.byCategory[c], v > 0 else { return nil }
                return CrossBar(id: "\(d.start.timeIntervalSince1970)-\(c.rawValue)", day: d.start, category: c, share: v / base)
            }
        }
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("各类浪费的占比（每天开始的轮次）").font(.callout.bold())
                DetailBadge(text: "估算")
                DetailBadge(text: "规则判断，尚未评估")
            }
            if bars.isEmpty {
                Text("近 30 天没有浪费（或者没有轮次）。").font(.callout).foregroundStyle(.secondary)
            } else {
                Chart(bars) { b in
                    BarMark(x: .value("日期", b.day, unit: .day), y: .value("占比", b.share))
                        .foregroundStyle(by: .value("类别", b.category.title))
                }
                .chartForegroundStyleScale(domain: wasteCats.map(\.title), range: wasteCats.map(categoryColor))
                // 横轴固定是这 30 天（只有一两天有数据时柱子不会被拉宽）
                .chartXScale(domain: (r.data.days.first?.start ?? r.loadedAt)...CrossSessionData.nextDayStart(after: r.data.days.last?.start ?? r.loadedAt,
                                                                                                         calendar: r.calendar))
                .chartYAxis { AxisMarks(format: Decimal.FormatStyle.Percent.percent.scale(100).precision(.fractionLength(0))) }
                .chartXAxis { AxisMarks(values: .stride(by: .day, count: 5)) { _ in AxisGridLine(); AxisValueLabel(format: .dateTime.month().day()) } }
                .chartOverlay { proxy in
                    GeometryReader { geo in
                        Rectangle().fill(.clear).contentShape(Rectangle())
                            .onContinuousHover { phase in
                                var day: Date?
                                if case .active(let p) = phase, let frame = proxy.plotFrame {
                                    day = proxy.value(atX: p.x - geo[frame].origin.x, as: Date.self).map { r.calendar.startOfDay(for: $0) }
                                }
                                // 换了一天才赋值：每次移动都赋值，整个 ④ 每次都重画（② 也是这样避开的；评审轻 4）
                                if model.crossHoverDay != day { model.crossHoverDay = day }
                            }
                            .onTapGesture { location in
                                guard let frame = proxy.plotFrame else { return }
                                let x = location.x - geo[frame].origin.x
                                model.crossSelectedDay = proxy.value(atX: x, as: Date.self).map { r.calendar.startOfDay(for: $0) }
                            }
                    }
                }
                .frame(height: 160)
            }
            if let day = model.crossHoverDay, let d = r.data.days.first(where: { $0.start == day }) {
                Text(dayLine(d)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            let t = r.total
            Button { model.crossSelectedDay = model.crossSelectedDay == .distantPast ? nil : .distantPast } label: {
                Text(totalLine(t, r)).font(.caption.monospacedDigit()).multilineTextAlignment(.leading)
            }
            .buttonStyle(.plain)
            .help("点一下列出这 30 天的会话")
            if let day = model.crossSelectedDay { sessionList(r, day: day) }
        }
    }

    private func dayLine(_ d: CrossSessionDay) -> String {
        let f = DateFormatter()
        f.dateFormat = "M 月 d 日"
        guard d.episodes > 0 else { return f.string(from: d.start) + "：没有轮次" }
        let base = d.analyzed
        let parts = WasteCategory.allCases.filter(\.isWaste).compactMap { c -> String? in
            guard let v = d.byCategory[c], v > 0 else { return nil }
            return "\(c.title) \(weightedText(v))（\(ratioText(base > 0 ? v / base : nil))）"
        }
        return f.string(from: d.start) + "：\(d.episodes) 轮、\(d.sessions.count) 个会话；有效率 \(ratioText(base > 0 ? (d.byCategory[.effective] ?? 0) / base : nil))；"
            + (parts.isEmpty ? "没有浪费" : parts.joined(separator: "、")) + "（跨 0 点的轮次算在开始那天）"
    }

    private func totalLine(_ t: CrossSessionDay, _ r: CrossSessionReport) -> String {
        let base = t.analyzed
        func share(_ v: Double) -> String { ratioText(base > 0 ? v / base : nil) }
        var s = "30 天合计：\(t.episodes) 轮、\(t.sessions.count) 个会话；有效率 \(share(t.byCategory[.effective] ?? 0))，浪费 \(share(t.waste))，"
            + "上下文携带 \(share(t.byCategory[.contextCarry] ?? 0))（分母是各类别之和 \(weightedText(base))，和 ① 一样）"
        if t.unanalyzed > 0 { s += "；未分析 \(weightedText(t.unanalyzed))" }
        if t.deadEnd + t.overwrittenLater > 0 { s += "；死路探索 \(weightedText(t.deadEnd))、跨 episode 覆盖 \(weightedText(t.overwrittenLater))（不计入）" }
        // 整个会话的（含 30 天以前的部分），不分天；两种加法的误差不到 1 个加权 token，不写（评审的可选项）
        if r.data.unattributed >= 1 { s += "；这些会话没归到轮次的 \(weightedText(r.data.unattributed))（整个会话的，不分天、不进按天的图）" }
        return s
    }

    /// 点某天（或 30 天合计）：列出这些会话，点一下在这个窗口里打开它的 ①
    @ViewBuilder private func sessionList(_ r: CrossSessionReport, day: Date) -> some View {
        let list = r.data.sessions.filter { day == .distantPast || ($0.episodesByDay[day] ?? 0) > 0 }
        VStack(alignment: .leading, spacing: 2) {
            ForEach(list, id: \.id) { s in
                Button { model.onOpenSession?(s.id) } label: {
                    HStack {
                        Text(s.title ?? String(s.id.prefix(8))).lineLimit(1)
                        Spacer()
                        Text("加权 \(weightedText(s.weighted)) · 浪费 \(ratioText(s.wasteRatio))").monospacedDigit().foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if list.isEmpty { Text("这天没有轮次").foregroundStyle(.secondary) }
        }
        .font(.caption)
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.secondary.opacity(0.08)))
    }

    @ViewBuilder private func reviews(_ r: CrossSessionReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("评审里反复出现的问题").font(.callout.bold())
                DetailBadge(text: "推断")
            }
            if r.reviewCount == 0 {
                Text("近 30 天还没有评审，评审在 ③ 里。").font(.callout).foregroundStyle(.secondary)
            } else {
                Text("近 30 天 \(r.reviewCount) 条评审（每轮只算最新的一条；一条评审里同一类问题只算一次）").font(.caption).foregroundStyle(.secondary)
                issueRows("一轮的评审", r.issues, r, key: "一轮")
                if !r.sessionIssues.isEmpty { issueRows("整个会话的评审", r.sessionIssues, r, key: "会话") }
            }
        }
    }

    /// 问题类型和次数；点一下展开，列出是哪个会话的哪一轮（评审中 3：开发说明“点任何数字都能看到计算依据”）
    @ViewBuilder private func issueRows(_ title: String, _ list: [CrossIssueCount], _ r: CrossSessionReport, key: String) -> some View {
        Text(title).font(.caption.bold())
        if list.isEmpty { Text("没有指出问题").font(.caption).foregroundStyle(.secondary) }
        ForEach(list, id: \.type) { c in
            let id = key + "-" + c.type
            let open = model.crossExpanded.contains(id)
            VStack(alignment: .leading, spacing: 1) {
                Button {
                    if open { model.crossExpanded.remove(id) } else { model.crossExpanded.insert(id) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption2).foregroundStyle(.secondary)
                        Text("\(ReviewAnswerParser.typeTitle(c.type)) · \(c.count) 次").font(.callout)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(open ? "收起" : "列出是哪几轮")
                if !c.latestEvidence.isEmpty { Text("最近一次：" + c.latestEvidence).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                if open { refList(c, r) }
            }
        }
    }

    /// 一种问题出现在哪几轮（最近的在前）：点一条在这个窗口打开那个会话的 ③，选中那一轮
    @ViewBuilder private func refList(_ c: CrossIssueCount, _ r: CrossSessionReport) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(c.refs.reversed().enumerated()), id: \.offset) { _, ref in
                Button { model.onOpenReview?(ref.sessionId, ref.episode) } label: {
                    Text(Self.refText(ref, r)).lineLimit(1).contentShape(Rectangle())
                }
                .buttonStyle(.link)
                .help("在这个窗口打开这个会话的 ③")
            }
        }
        .font(.caption)
        .padding(.leading, 16)
    }

    /// 最下面一行：几点算的、取数用了多久；显示的是存的、后台正在补时注明（2026-11-09 评审的可选项）
    static func timeLine(_ r: CrossSessionReport, updating: Bool) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return String(format: "%@ 算的，取数用了 %.2f 秒", f.string(from: r.loadedAt), r.loadSeconds) + (updating ? "；正在后台更新…" : "")
    }

    static func refText(_ ref: CrossReviewRef, _ r: CrossSessionReport) -> String {
        (r.sessionTitles[ref.sessionId] ?? String(ref.sessionId.prefix(8))) + " · " + (ref.episode >= 0 ? "第 \(ref.episode) 轮" : "整个会话")
    }

    @ViewBuilder private func suggestions(_ r: CrossSessionReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("CLAUDE.md 建议").font(.callout.bold())
                DetailBadge(text: "推断")
                Spacer()
                if !r.suggestions.isEmpty {
                    Button("复制全部建议") { copyToPasteboard(r.copyAllText()) }.buttonStyle(.link).font(.caption)
                }
            }
            if r.suggestions.isEmpty {
                Text(r.reviewCount == 0 ? "还没有。" : "近 30 天的评审没有给出 CLAUDE.md 建议。").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(Array(r.suggestions.enumerated()), id: \.offset) { _, s in
                VStack(alignment: .leading, spacing: 1) {
                    Text("· " + CrossSessionReport.stripBullet(s.text.trimmingCharacters(in: .whitespacesAndNewlines)))
                        .font(.callout).textSelection(.enabled)
                    Text("\(s.count) 次 · " + s.sessions.prefix(3).map { r.sessionTitles[$0] ?? String($0.prefix(8)) }.joined(separator: "、")
                         + (s.sessions.count > 3 ? " 等 \(s.sessions.count) 个会话" : ""))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - --dump-cross-session

func crossSessionDumpText(_ r: CrossSessionReport) -> String {
    var out: [String] = []
    let t = r.total
    out.append(String(format: "跨会话（近 %d 天）：%d 轮、%d 个会话；各类别之和 %.1f，有效 %.1f，浪费 %.1f，携带 %.1f，未分析 %.1f；没归到轮次的 %.1f",
                      CrossSessionReport.days, t.episodes, t.sessions.count, t.analyzed, t.byCategory[.effective] ?? 0, t.waste,
                      t.byCategory[.contextCarry] ?? 0, t.unanalyzed, r.data.unattributed))
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd"
    for d in r.data.days where d.episodes > 0 {
        let cats = WasteCategory.allCases.filter(\.isWaste).compactMap { c in d.byCategory[c].map { String(format: "%@ %.1f", c.title, $0) } }
        out.append("\(f.string(from: d.start)) \(d.episodes) 轮 \(d.sessions.count) 会话 各类别之和 \(String(format: "%.1f", d.analyzed))；" + cats.joined(separator: "、"))
    }
    out.append("项目：" + r.projects.map { "\($0.label) \(String(format: "%.1f", $0.weighted))" }.joined(separator: "、"))
    func refs(_ c: CrossIssueCount) -> String {
        "（" + c.refs.map { "\($0.sessionId.prefix(8))#\($0.episode)" }.joined(separator: " ") + "）"
    }
    out.append("评审 \(r.reviewCount) 条；一轮的问题：" + r.issues.map { "\($0.type) \($0.count)\(refs($0))" }.joined(separator: "、")
               + "；整个会话的问题：" + r.sessionIssues.map { "\($0.type) \($0.count)\(refs($0))" }.joined(separator: "、"))
    out.append("CLAUDE.md 建议 \(r.suggestions.count) 条（次数：" + r.suggestions.map { String($0.count) }.joined(separator: "、") + "）")
    out.append("未识别的记录：" + (r.data.unknownTypes.isEmpty ? "没有" : r.data.unknownTypes.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: "、")))
    out.append(String(format: "取数 %.3f 秒", r.loadSeconds))
    return out.joined(separator: "\n")
}
