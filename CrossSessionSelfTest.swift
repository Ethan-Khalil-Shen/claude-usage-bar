import AppKit
import TokenEfficiencyCore

// MARK: - 自检（--selftest）：跨会话（第 5 阶段，2026-11-08）
//
// 按天的数和逐个会话的分析对得上、按项目筛、评审的计数（每轮最新一条、一条评审里同一类型只算一次、一轮的和整个会话的分开）、
// CLAUDE.md 建议的合并和「复制全部建议」、项目名、没有评审时、跨会话模式的入口；控制器：待在 ④ 时的补取和限频、点开看是哪几轮、
// 在途的取数作废（2026-11-09 照第 5 步评审补）。按天分、夏令时、只补 30 天的会话、未识别的类型在引擎测试里。

/// 再加两个会话：别的项目的一个、记录里有不认识的类型的一个（④ 的筛选和“有 N 条记录未识别”用）
private func writeCrossExtras(_ projects: URL, now: Date) throws {
    try writeDetailFixtureSecondSession(projects: projects, sessionId: "00000000-0000-4000-8000-00000000c501",
                                        cwd: "/Users/fixture/Projects/other-app", start: now.timeIntervalSince1970 - 2 * 3600)
    let t = FixtureTranscript(sessionId: "00000000-0000-4000-8000-00000000c502", cwd: "/Users/fixture/Projects/other-app",
                              start: now.timeIntervalSince1970 - 3600)
    t.shape()
    let p = t.typed("看看新的记录类型")
    let r = t.request(base: nil, keep: 0, tail: [p])
    _ = t.reply(blocks: [FixtureTranscript.text("好")], usage: FixtureTranscript.usage(input: 20, output: 10), requestRef: r)
    let extra = [FixtureTranscript.json(["type": "brand-new-type", "sessionId": t.sessionId, "n": 1]),
                 FixtureTranscript.json(["type": "brand-new-type", "sessionId": t.sessionId, "n": 2]),
                 FixtureTranscript.json(["type": "session-owner", "sessionId": t.sessionId, "accountUuid": "a"])]
    let dir = projects.appendingPathComponent("-Users-fixture-Projects-other-app")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data((t.text + extra.joined(separator: "\n") + "\n").utf8).write(to: dir.appendingPathComponent(t.sessionId + ".jsonl"))
}

/// 给会话文件后面接一轮（亲手输入、一个请求、一段回复）：“待在 ④ 时这个会话有新数据”用
private func appendCrossRound(projects: URL, sessionId: String, at t0: Double) throws {
    let t = FixtureTranscript(sessionId: sessionId, cwd: "/Users/fixture/Projects/demo-app", start: t0)
    let p = t.typed("再加一轮")
    let r = t.request(base: nil, keep: 0, tail: [p])
    _ = t.reply(blocks: [FixtureTranscript.text("好")], usage: FixtureTranscript.usage(input: 20, output: 10), requestRef: r, stop: "end_turn")
    let url = projects.appendingPathComponent("-Users-fixture-Projects-demo-app").appendingPathComponent(sessionId + ".jsonl")
    let h = try FileHandle(forWritingTo: url)
    defer { try? h.close() }
    try h.seekToEnd()
    try h.write(contentsOf: Data(t.text.utf8))
}

private func crossReview(_ sid: String, _ episode: Int, at t: Double, types: [String], suggestion: String = "") -> PromptReview {
    PromptReview(sessionId: sid, episode: episode, createdAt: Date(timeIntervalSince1970: t), promptId: nil, inputVersion: 1,
                 model: "claude-haiku-5-5", verdict: "neutral", issues: types.map { .init(type: $0, evidence: "依据-\($0)-\(Int(t))") },
                 modelSideError: "", rewrite: "", claudeMdSuggestion: suggestion, confidence: "medium", usageByModel: [:],
                 weighted: 0, cost: nil, reportedCost: nil)
}

@MainActor
func runCrossSessionSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    let now = Date()
    guard let fx = try? DetailFixture.make(now: now, extraSessions: { try writeCrossExtras($0, now: now) }) else {
        check("建假数据", false)
        return false
    }
    defer { fx.cleanup() }
    let engine = fx.engine
    let other = "00000000-0000-4000-8000-00000000c501", odd = "00000000-0000-4000-8000-00000000c502"

    // 1. 没有评审时；和引擎逐项相同；项目列表
    let r0 = CrossSessionReport.build(engine: engine, project: nil, now: now)
    check("没有评审时：评审 0 条、问题和建议都是空的（界面写“近 30 天还没有评审，评审在 ③ 里”）",
          r0.reviewCount == 0 && r0.issues.isEmpty && r0.sessionIssues.isEmpty && r0.suggestions.isEmpty)
    let t0 = r0.total
    // 对照不经过 crossSessionSummary：每个会话的分析里，开始时间在这 30 天里的轮按天数（第 5 步评审轻 7：原来是同一个函数跟自己比）
    let lower = r0.data.days.first?.start ?? now
    let upper = CrossSessionData.nextDayStart(after: r0.data.days.last?.start ?? now, calendar: .current)
    var expectedByDay: [Date: Int] = [:]
    for s in engine.sessions() {
        for e in engine.analysis(sessionId: s.sessionId)?.episodes ?? [] {
            guard let t = e.metrics.startTime, t >= lower, t < upper else { continue }
            expectedByDay[Calendar.current.startOfDay(for: t), default: 0] += 1
        }
    }
    let gotByDay = Dictionary(uniqueKeysWithValues: r0.data.days.filter { $0.episodes > 0 }.map { ($0.start, $0.episodes) })
    check("30 天、每天一格；按天的轮数和逐个会话的分析里数出来的一样（\(t0.episodes) 轮、\(t0.sessions.count) 个会话）；"
          + "项目两个（demo-app、other-app），按加权从大到小",
          r0.data.days.count == 30 && gotByDay == expectedByDay && t0.episodes == expectedByDay.values.reduce(0, +) && t0.episodes > 0
            && Set(r0.projects.map(\.label)) == ["demo-app", "other-app"] && r0.projects.count == 2
            && zip(r0.projects, r0.projects.dropFirst()).allSatisfy { $0.weighted >= $1.weighted })

    // 2. 按项目筛：只剩这个项目的会话，按天的数跟着变
    let r1 = CrossSessionReport.build(engine: engine, project: "/Users/fixture/Projects/other-app", now: now)
    check("筛到 other-app：只剩它的 2 个会话；项目列表不受筛选影响；按天的合计变少",
          Set(r1.data.sessions.map(\.id)) == [other, odd] && r1.projects == r0.projects && r1.total.episodes < t0.episodes
            && r1.total.episodes == r1.data.sessions.reduce(0) { $0 + $1.episodes })

    // 3. 有 N 条记录未识别：只数现在不认识的类型（session-owner 不算）
    check("有 N 条记录未识别：other-app 那个会话里 brand-new-type 2 条（session-owner 不算）",
          r0.data.unknownTypes == ["brand-new-type": 2] && r0.unknownTotal == 2 && r0.data.unknownBySession[odd] == ["brand-new-type": 2])

    // 4. 评审的计数：每轮只取最新的一条；一条评审里同一类型只算一次；一轮的和整个会话的分开
    let base = now.timeIntervalSince1970 - 3600
    let saved: [PromptReview] = [
        crossReview(fx.first, 1, at: base, types: ["missing_context"], suggestion: "改代码前先说清楚哪些文件不能动。"),
        crossReview(fx.first, 1, at: base + 10, types: ["ambiguous_goal", "ambiguous_goal"], suggestion: "改代码前先说清楚哪些文件不能动"),
        crossReview(fx.first, 2, at: base + 20, types: ["ambiguous_goal"], suggestion: "  改代码前先说清楚  哪些文件不能动；"),
        crossReview(fx.first, -1, at: base + 30, types: ["scope_too_large"]),
        crossReview(other, 0, at: base + 40, types: ["missing_context"], suggestion: "先跑 ＴＥＳＴ 再改"),
        crossReview(other, 1, at: base + 50, types: [], suggestion: "先跑 test 再改。"),
    ]
    for r in saved { try? engine.saveReview(r) }
    let r2 = CrossSessionReport.build(engine: engine, project: nil, now: now)
    let issues = Dictionary(uniqueKeysWithValues: r2.issues.map { ($0.type, $0) })
    check("评审的计数：5 条（第 1 轮那两条只算最新的）；“目标含糊”2 次（一条评审里写了两遍只算一次）、“缺上下文”1 次（旧的那条不算）、"
          + "整个会话的“范围太大”1 次单列；最近一次的依据是最新那条的",
          r2.reviewCount == 5 && issues["ambiguous_goal"]?.count == 2 && issues["missing_context"]?.count == 1
            && r2.issues.first?.type == "ambiguous_goal" && r2.sessionIssues.map(\.type) == ["scope_too_large"]
            && issues["ambiguous_goal"]?.latestEvidence == "依据-ambiguous_goal-\(Int(base + 20))"
            && issues["missing_context"]?.refs == [CrossReviewRef(sessionId: other, episode: 0)])
    let top = r2.suggestions.first
    check("CLAUDE.md 建议合并（首尾空白、连续空白、全角字母、句末标点不同的算一条）：两条，各 2 次；来自哪几个会话",
          r2.suggestions.count == 2 && r2.suggestions.map(\.count) == [2, 2] && top?.sessions.count == 1
            && r2.suggestions.contains { CrossSessionReport.normalizedSuggestion($0.text) == CrossSessionReport.normalizedSuggestion("先跑 test 再改") }
            && CrossSessionReport.normalizedSuggestion("  改代码前先说清楚  哪些文件不能动；") == CrossSessionReport.normalizedSuggestion("改代码前先说清楚哪些文件不能动")
            && CrossSessionReport.normalizedSuggestion("use a b") != CrossSessionReport.normalizedSuggestion("use ab"))
    let copied = r2.copyAllText()
    check("「复制全部建议」：看全部项目时按项目分组（“## 项目名”），一条一行、“- ”开头；筛了项目时不分组",
          copied.contains("## demo-app\n- ") && copied.contains("## other-app\n- 先跑 test 再改") && !copied.contains("\n\n\n")
            && CrossSessionReport.build(engine: engine, project: "/Users/fixture/Projects/other-app", now: now).copyAllText()
                == "- 先跑 test 再改。")

    // 5. 跨会话模式的入口：没有打开的对象，只有 ④；再打开一个会话就回到平常的样子
    func waitFor(_ seconds: Double = 20, _ done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return done()
    }
    let controller = DetailWindowController(engine: engine, target: .session(""), scope: nil, tab: .crossSession)
    controller.showCrossOnly(on: nil)
    let crossLoaded = waitFor { controller.model.cross != nil }
    let crossState = controller.model.crossOnly && controller.model.tab == .crossSession && controller.model.data == nil
        && controller.window?.title == "Claude 用量 · 跨会话"
    controller.model.onCrossProject?("/Users/fixture/Projects/other-app")
    let filtered = waitFor { controller.model.cross?.project == "/Users/fixture/Projects/other-app" }
    controller.model.onOpenSession?(fx.first)
    let opened = waitFor { controller.model.data != nil } && !controller.model.crossOnly && controller.model.tab == .overview
    check("跨会话模式（会话历史的「跨会话模式…」）：没有打开的会话、只有 ④、窗口标题写“跨会话”；换项目重取；点一个会话回到平常的详情（停在 ①）",
          crossLoaded && crossState && filtered && opened)
    controller.window?.close()

    // 6. 「复制全部建议」按最近一次出现的项目分组；合并时不管弯引号、句末的！？…、开头的“- ”（第 5 步评审轻 3 和可选项）
    let seq = [crossReview("sA1", 0, at: base + 100, types: [], suggestion: "提交前先跑“测试”"),
               crossReview("sB1", 0, at: base + 110, types: [], suggestion: "提交前先跑\"测试\"！"),
               crossReview("sA2", 0, at: base + 120, types: [], suggestion: "- 提交前先跑“测试”…")]
    let aba = CrossSessionReport.aggregate(seq, projectOf: ["sA1": "/p/a", "sB1": "/p/b", "sA2": "/p/a"])
    let abaReport = CrossSessionReport(
        data: CrossSessionData(days: [], sessions: [], unattributed: 0, unknownTypes: [:], unknownBySession: [:]),
        projects: [CrossProject(path: "/p/a", label: "a", weighted: 1), CrossProject(path: "/p/b", label: "b", weighted: 1)],
        project: nil, issues: [], sessionIssues: [], suggestions: aba.suggestions, reviewCount: 3, sessionTitles: [:], loadSeconds: 0,
        loadedAt: now, calendar: .current)
    check("「复制全部建议」：同一条依次出现在项目 a、b、a，算在 a 下；弯引号、句末的！…、开头的“- ”不同的算一条，复制时不再多加一个“- ”；"
          + "“--no-verify”开头的不当成列表记号",
          aba.suggestions.count == 1 && aba.suggestions.first?.count == 3 && aba.suggestions.first?.latestProject == "/p/a"
            && abaReport.copyAllText() == "## a\n- 提交前先跑“测试”…"
            && CrossSessionReport.normalizedSuggestion("--no-verify 不要用") == "--no-verify不要用")

    // 7. 项目名：重名的带上一级，上一级也重名就写完整路径；没有路径的写“（不知道是哪个项目）”
    func session(_ id: String, _ project: String, _ w: Double) -> CrossSessionSession {
        var s = CrossSessionSession(id: id, title: nil, project: project)
        s.weighted = w
        return s
    }
    let labels = Dictionary(uniqueKeysWithValues: CrossSessionReport.projectList([
        session("1", "/x/a/app", 3), session("2", "/y/a/app", 2), session("3", "/z/b/app", 1), session("4", "", 0.5), session("5", "/w/solo", 4),
    ]).map { ($0.path, $0.label) })
    check("项目名：文件夹名不重名的只写文件夹名；重名的带上一级（b/app），上一级也重名的写完整路径；没有路径的写“（不知道是哪个项目）”",
          labels == ["/w/solo": "solo", "/z/b/app": "b/app", "/x/a/app": "/x/a/app", "/y/a/app": "/y/a/app", "": "（不知道是哪个项目）"])

    // 8. 待在 ④ 时打开的会话有新数据：④ 的重取排到 30 秒以后（限频），切回 ① 时排好的那次作废、马上补取 ①；
    //    评审（或摘要）跑完时开着 ④ 就重取 ④（第 5 步评审中 2 和可选项）
    let c2 = DetailWindowController(engine: engine, target: .session(fx.first), scope: nil, tab: .overview)
    c2.show(target: .session(fx.first), scope: nil, tab: .overview, on: nil)
    _ = waitFor { c2.model.data != nil }
    let episodesBefore = c2.model.data?.episodes ?? 0
    c2.model.tab = .crossSession
    c2.model.onTabChange?(.crossSession)
    // 切到 ④ 时先填缓存里的、后台再算一次（2026-11-09）：等这次算完再记下现在的
    _ = waitFor { c2.model.cross != nil && !CrossSessionCache.shared.isComputing(for: engine) }
    let crossLoadedAt = c2.model.cross?.loadedAt
    let appended = (try? appendCrossRound(projects: fx.root.appendingPathComponent("projects"), sessionId: fx.first,
                                          at: now.timeIntervalSince1970 - 60)) != nil
    _ = engine.refreshSync()
    let pendingWhileCross = waitFor(5) { c2.hasPendingCross }
    let notYet = c2.model.cross?.loadedAt == crossLoadedAt
    c2.model.tab = .overview
    c2.model.onTabChange?(.overview)
    let stoppedCross = !c2.hasPendingCross
    let refreshed = waitFor { (c2.model.data?.episodes ?? 0) > episodesBefore }
    c2.model.tab = .crossSession
    c2.model.onTabChange?(.crossSession)
    _ = waitFor { c2.model.cross?.loadedAt != crossLoadedAt && !CrossSessionCache.shared.isComputing(for: engine) }
    let backAt = c2.model.cross?.loadedAt
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    NotificationCenter.default.post(name: .claudeCallChanged, object: nil, userInfo: ["sessionId": other, "finished": true])
    let crossAfterCall = waitFor { c2.model.cross?.loadedAt != backAt }
    // 从 ④ 点会话离开（不经过切标签）：排好的那次 ④ 重取也作废（复查指出）
    let appended2 = (try? appendCrossRound(projects: fx.root.appendingPathComponent("projects"), sessionId: fx.first,
                                           at: now.timeIntervalSince1970 - 30)) != nil
    _ = engine.refreshSync()
    let pendingAgain = waitFor(5) { c2.hasPendingCross }
    c2.model.onOpenSession?(fx.first)
    let leftByClick = !c2.hasPendingCross && c2.model.tab == .overview
    check("待在 ④ 时打开的会话有新数据：④ 的重取排在 30 秒以后、不马上取；切回 ① 时排好的那次作废、马上补取 ①"
          + "（\(episodesBefore) → \(c2.model.data?.episodes ?? 0) 轮）；开着 ④ 时评审跑完，④ 马上重取；从 ④ 点会话离开时排好的那次也作废",
          appended && pendingWhileCross && notYet && stoppedCross && refreshed && crossAfterCall && appended2 && pendingAgain && leftByClick)

    // 9. 评审的问题点开看是哪几轮；点一条在这个窗口打开那个会话的 ③，选中那一轮（第 5 步评审中 3）
    _ = waitFor { c2.model.cross?.issues.isEmpty == false && c2.model.cross?.loadedAt != backAt }
    let rc = c2.model.cross
    let goalRefs = rc?.issues.first { $0.type == "ambiguous_goal" }?.refs ?? []
    let refTexts = rc.map { r in goalRefs.reversed().map { CrossSessionView.refText($0, r) } } ?? []
    let sessionRef = rc.flatMap { r in r.sessionIssues.first?.refs.first.map { CrossSessionView.refText($0, r) } }
    c2.model.onOpenReview?(fx.first, 2)
    let openedReview = waitFor { c2.model.data != nil && !c2.model.loading } && c2.model.tab == .inspector && c2.model.selectedEpisode == 2
    check("评审的问题点开：“目标含糊”列出“给示例程序加导出功能 · 第 2 轮”“… · 第 1 轮”（最近的在前），整个会话的写“整个会话”；"
          + "点一条在这个窗口打开那个会话的 ③、选中第 2 轮",
          refTexts == ["给示例程序加导出功能 · 第 2 轮", "给示例程序加导出功能 · 第 1 轮"] && sessionRef == "给示例程序加导出功能 · 整个会话"
            && openedReview)
    c2.window?.close()

    // 10. 打开一个会话、马上切成跨会话模式：在途的那次取数回来也不用（窗口标题还是“跨会话”；评审的可选项）
    let c3 = DetailWindowController(engine: engine, target: .session(fx.first), scope: nil, tab: .overview)
    c3.show(target: .session(fx.first), scope: nil, tab: .overview, on: nil)
    c3.showCrossOnly(on: nil)
    _ = waitFor { c3.model.cross != nil }
    // 等取数队列把在途的那次做完（它排在前面），再让主线程转一下处理它回主线程的那一步：确定它回来过、没被用上
    c3.waitForLoadQueue()
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    check("打开一个会话、马上切成跨会话模式：在途的那次取数回来不用（没有打开的会话，窗口标题还是“跨会话”）",
          c3.model.data == nil && c3.model.crossOnly && c3.window?.title == "Claude 用量 · 跨会话")
    c3.window?.close()

    // 11–14. 打开窗口时在后台算、存起来下次直接用（2026-11-09 用户定）：新的一套假数据，缓存里还没有它的
    guard let fx2 = try? DetailFixture.make(now: now, extraSessions: { try writeCrossExtras($0, now: now) }) else {
        check("建第二套假数据", false)
        return false
    }
    defer { fx2.cleanup() }
    let cache = CrossSessionCache.shared
    let hc = HistoryWindowController(engine: fx2.engine, tracker: CostTracker(engine: fx2.engine))
    hc.onOpenCrossSession = {}
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    check("只建会话历史窗口、还没打开：不算 ④（缓存里没有、也没在算；App 启动、空闲时不算）",
          cache.report(for: fx2.engine) == nil && !cache.isComputing(for: fx2.engine))
    let shown = Date()
    hc.show(on: nil)
    let showSeconds = Date().timeIntervalSince(shown)
    let firstLine = hc.model.crossLine
    let filled = waitFor { hc.model.crossLine?.hasSuffix("算的）") == true }
    let computed = cache.report(for: fx2.engine)
    check(String(format: "打开会话历史窗口：窗口马上出现（%.3f 秒，要求 1 秒内），底部先写“计算中…”；取完历史列表以后在后台算完，填上近 30 天的数", showSeconds)
            + "（\(hc.model.crossLine ?? "-")）",
          hc.window?.isVisible == true && showSeconds < 1 && firstLine == CrossSessionReport.computingLine && filled
            && computed != nil && hc.model.crossLine == computed?.historySummary(updating: false))
    hc.window?.close()
    let hc2 = HistoryWindowController(engine: fx2.engine, tracker: CostTracker(engine: fx2.engine))
    hc2.onOpenCrossSession = {}
    hc2.show(on: nil)
    let reopenLine = hc2.model.crossLine
    let reopenRefreshed = waitFor { cache.report(for: fx2.engine).map { $0.loadedAt > (computed?.loadedAt ?? .distantFuture) } == true
        && hc2.model.crossLine?.hasSuffix("算的）") == true }
    check("关掉再打开：底部直接写上次算好的（注明“更新中…”，不写“计算中…”）；后台补完新数据再换成新算的",
          reopenLine == computed?.historySummary(updating: true) && reopenLine?.hasSuffix("（更新中…）") == true && reopenRefreshed)
    hc2.window?.close()
    // 另一边（会话历史窗口）已经在算的时候才打开 ④：“开始算”的通知已经发过了，④ 也要马上显示存的
    // （先让缓存开始算，再建详情窗口、马上切到 ④，中间不让主线程空转，在算的那次回不来）
    let storedBefore = cache.report(for: fx2.engine)?.loadedAt
    cache.refresh(engine: fx2.engine)
    let dc = DetailWindowController(engine: fx2.engine, target: .session(fx2.first), scope: nil, tab: .overview)
    dc.model.tab = .crossSession
    dc.model.onTabChange?(.crossSession)
    let seededAt = dc.model.cross?.loadedAt
    let seeded = seededAt != nil && seededAt == storedBefore
    let dcUpdated = waitFor { (dc.model.cross?.loadedAt ?? .distantPast) > (seededAt ?? .distantFuture) && !cache.isComputing(for: fx2.engine) }
    check("切到 ④（没筛项目）：马上显示缓存里算好的（不等；另一边正在算时也一样）；后台补完新数据再换上",
          seeded && dcUpdated && dc.model.cross?.loadedAt == cache.report(for: fx2.engine)?.loadedAt)

    // 15. ④ 筛着项目时：后台算完的全部项目的结果不盖掉筛过的；切回全部项目时马上显示存的，在途的按项目筛的那次回来也不用
    let otherApp = "/Users/fixture/Projects/other-app"
    dc.model.onCrossProject?(otherApp)
    let filteredOK = waitFor { dc.model.cross?.project == otherApp && !dc.model.crossUpdating }
    cache.refresh(engine: fx2.engine)
    let cacheDone = waitFor { !cache.isComputing(for: fx2.engine) }
    let keptFilter = dc.model.cross?.project == otherApp
    // 先挡住取数队列，让按项目筛的那次一定比缓存那次晚回来（复查指出：两边在不同的队列上，先后不保证）
    let release = dc.holdLoadQueueForSelfTest()
    dc.model.onCrossProject?(otherApp)               // 再排一次按项目筛的……
    dc.model.onCrossProject?(nil)                    // ……马上切回全部项目
    let backToAll = dc.model.cross?.project == nil && dc.model.cross?.loadedAt == cache.report(for: fx2.engine)?.loadedAt
    _ = waitFor { !cache.isComputing(for: fx2.engine) }
    release()
    dc.waitForLoadQueue()                            // 按项目筛的那次做完了
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    check("④ 筛着项目时，后台算完的全部项目的结果不盖掉筛过的；切回全部项目时马上显示存的，在途的按项目筛的那次回来也不用",
          filteredOK && cacheDone && keptFilter && backToAll && dc.model.cross?.project == nil
            && dc.model.cross?.loadedAt == cache.report(for: fx2.engine)?.loadedAt && !dc.model.crossUpdating)
    dc.window?.close()
    print(ok ? "跨会话全部通过" : "跨会话有失败")
    return ok
}

// MARK: - --render：④ 的图，和模拟数据上的计时

/// ④：有数据（宽、窄 × 浅、深），筛到一个项目、没有评审、跨会话模式（没有打开的对象）各一张（宽、浅色）。
/// timing（只在 --only cross 时）：再在放大了的模拟数据上量“30 天汇总在 1 秒内打开”：冷（新引擎、缓存空）、热各一次，打印出来
/// （约 45 秒，临时目录里要放约 150 MB 的库和约 500 MB 的会话文件，所以画全部的图时不跑；第 5 步复查指出）
@MainActor
func renderCrossSessionPreviews(to dir: URL, timing: Bool = false) -> [String] {
    let now = Date()
    guard let fx = try? DetailFixture.make(now: now, extraSessions: { try writeCrossExtras($0, now: now) }) else { return [] }
    defer { fx.cleanup() }
    var written: [String] = []
    func render(_ name: String, width: CGFloat, appearance: NSAppearance.Name, project: String? = nil, crossOnly: Bool = false, day: Date? = nil,
                expanded: Set<String> = []) {
        guard let a = NSAppearance(named: appearance) else { return }
        let m = DetailModel(target: .session(fx.first), scope: nil, tab: .crossSession)
        m.data = crossOnly ? nil : DetailLoader.load(engine: fx.engine, target: .session(fx.first), scope: nil)
        m.crossOnly = crossOnly
        m.crossProject = project
        m.cross = CrossSessionReport.build(engine: fx.engine, project: project, now: now)
        m.crossSelectedDay = day
        m.crossExpanded = expanded
        m.onCrossProject = { _ in }
        let url = dir.appendingPathComponent("\(name).png")
        saveSwiftUIPNG(DetailRootView(model: m, scrolls: false), width: width, appearance: a, to: url)
        written.append(url.lastPathComponent)
    }
    render("cross-none-wide-light", width: 900, appearance: .aqua)
    let base = now.timeIntervalSince1970 - 3600
    for r in [crossReview(fx.first, 1, at: base, types: ["missing_constraint", "scope_too_large"], suggestion: "改代码前先说清楚哪些文件不能动（比如测试文件）"),
              crossReview(fx.first, 2, at: base + 10, types: ["ambiguous_goal"], suggestion: "改代码前先说清楚哪些文件不能动（比如测试文件）。"),
              crossReview("00000000-0000-4000-8000-00000000c501", 0, at: base + 20, types: ["missing_constraint"], suggestion: "先跑测试再改"),
              crossReview(fx.first, -1, at: base + 30, types: ["ambiguous_goal"])] {
        try? fx.engine.saveReview(r)
    }
    for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
        for (w, width) in [("wide", CGFloat(900)), ("narrow", CGFloat(480))] {
            render("cross-\(w)-\(name)", width: width, appearance: appearance, day: .distantPast, expanded: ["一轮-missing_constraint"])
        }
    }
    render("cross-project-wide-light", width: 900, appearance: .aqua, project: "/Users/fixture/Projects/other-app")
    render("cross-only-wide-light", width: 900, appearance: .aqua, crossOnly: true)
    if timing { print(crossSessionTiming()) }
    return written
}

/// 计时用的分布（2026-11-09 从真实库的副本数的：2026-10-25 到 11-07 共 14 天、61 个有轮次的会话、310 轮）：每天开始的会话数中位数 2.5、
/// 90 分位 9；每会话轮数中位数 2、90 分位 11；每轮请求数（主线程）中位数 21.5、90 分位 97；全部请求是主线程的 1.53 倍（子 agent 里的），
/// 每条请求 1.31 个工具调用；每条请求带的上下文中位数 137 条、99 分位 830 条。下面是各十分位里的均值：照它们循环取，均值和真实的一样
enum CrossTimingShape {
    static let sessionsPerDay: [Double] = [0, 0.5, 1, 2, 2, 3, 6, 7, 8.5, 14]
    static let episodesPerSession: [Double] = [1, 1, 1, 1, 1.3, 2.4, 3.3, 4.5, 8.7, 27]
    static let requestsPerEpisode: [Double] = [1.7, 4.1, 7.5, 12.8, 19.3, 27.9, 40.2, 52.6, 75.3, 196.9]
    /// 子 agent 的请求算进主线程（全部请求 / 主线程的请求）
    static let subagentFactor = 1.53
    /// 每 100 条请求里带第二个工具调用的条数（每条 1.31 个）
    static let secondToolPer100 = 31
    /// 上下文超过这么多条就重新开始（像一次 compact）
    static let maxContext = 800
    /// 真实的 30 天有多少条请求（含子 agent）：照 10-25 到 11-08 的速度折算（15 天 20,763 条）
    static let realRequests30Days = 41_526.0
}

/// 模拟数据上的计时（方案第二版第 3 条；2026-11-09 照第 5 步评审中 1 重写：原来每轮只有 1 个请求、没有工具调用，比真实的小得多）。
/// 近 30 天每天的会话数放大 scale 倍，每会话轮数、每轮请求数、工具调用照真实的十分位；再放 30–89 天前的会话（照真实的密度，
/// 不放大）：库里明细留 90 天，它们在库里，但 ④ 不该碰。读完以后新开引擎取 ④ 一次（冷）、再取一次（热）；
/// 再新开一个引擎量原来的做法（冷缓存时把库里全部会话分析一遍，现在 ① 的可疑基准还是这样）要多久
@MainActor
func crossSessionTiming(scale: Double = 2.5) -> String {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("cub-cross-timing-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    let projects = root.appendingPathComponent("projects"), db = root.appendingPathComponent("efficiency.sqlite")
    let starts = CrossSessionData.dayStarts(days: 90, now: Date(), calendar: .current)
    var total = (sessions: 0, episodes: 0, requests: 0, tools: 0), recent = (sessions: 0, episodes: 0, requests: 0, tools: 0)
    var sessionCounter = 0, episodeCounter = 0
    let built = Date()
    do {
        for (d, dayStart) in starts.enumerated() {
            let isRecent = d >= starts.count - 30
            let count = Int((CrossTimingShape.sessionsPerDay[d % 10] * (isRecent ? scale : 1)).rounded())
            for k in 0..<count {
                // 一个会话一个自动释放池：JSONSerialization 留下的临时对象不攒到最后（不然这一步要占两个多 GB）
                try autoreleasepool {
                    let sid = String(format: "00000000-0000-4000-8000-%012d", d * 1000 + k)
                    let project = "/Users/fixture/Projects/app-\(k % 5)"
                    let t = FixtureTranscript(sessionId: sid, cwd: project, start: dayStart.timeIntervalSince1970 + 3600 + Double(k) * 300)
                    t.shape()
                    let episodes = Int(CrossTimingShape.episodesPerSession[(sessionCounter * 7 + d) % 10].rounded())
                    sessionCounter += 1
                    var prev: String?, keep = 0, tail: [String] = []
                    var n = (episodes: 0, requests: 0, tools: 0)
                    for e in 0..<episodes {
                        tail.append(t.typed("第 \(e) 轮：接着做"))
                        let requests = max(1, Int((CrossTimingShape.requestsPerEpisode[(episodeCounter * 3 + d) % 10] * CrossTimingShape.subagentFactor).rounded()))
                        episodeCounter += 1
                        for i in 0..<requests {
                            if keep > CrossTimingShape.maxContext { prev = nil; keep = 0 }
                            let r = t.request(base: prev, keep: keep, tail: tail)
                            keep += tail.count
                            prev = r
                            let usage = FixtureTranscript.usage(input: 10, write1h: 200 + (i % 11) * 40, read: 2000 + min(keep, 800) * 150, output: 40 + i % 9)
                            if i == requests - 1 {
                                tail = [t.reply(blocks: [FixtureTranscript.text("做好了")], usage: usage, requestRef: r, stop: "end_turn")]
                                continue
                            }
                            let tools = (n.requests + i) % 100 < CrossTimingShape.secondToolPer100 ? 2 : 1
                            let ids = (0..<tools).map { "tl\(sessionCounter)-\(e)-\(i)-\($0)" }
                            tail = [t.reply(blocks: ids.enumerated().map { j, id in
                                i % 3 == 0 ? FixtureTranscript.toolUse(id, name: "Read", input: ["file_path": project + "/F\((i + j) % 50).swift"])
                                    : FixtureTranscript.toolUse(id, name: "Bash", input: ["command": "make t\((i + j) % 7)"])
                            }, usage: usage, requestRef: r)]
                            for (j, id) in ids.enumerated() {
                                let isError = (i + j) % 17 == 5
                                tail.append(t.toolResult(id, isError ? "Exit code 1\nerror" : "ok \(i)", isError: isError ? true : nil))
                            }
                            n.tools += tools
                        }
                        n.requests += requests
                        n.episodes += 1
                        t.advance(120)
                    }
                    total = (total.sessions + 1, total.episodes + n.episodes, total.requests + n.requests, total.tools + n.tools)
                    if isRecent { recent = (recent.sessions + 1, recent.episodes + n.episodes, recent.requests + n.requests, recent.tools + n.tools) }
                    let dir = projects.appendingPathComponent("-Users-fixture-Projects-app-\(k % 5)")
                    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                    try Data(t.text.utf8).write(to: dir.appendingPathComponent(sid + ".jsonl"))
                }
            }
        }
        let wrote = Date().timeIntervalSince(built)
        do {
            let engine = try makeCostEngine(roots: [projects], databaseURL: db, foreground: true)
            engine.backfillSync()
        }
        let read = Date().timeIntervalSince(built) - wrote
        let cold = try makeCostEngine(roots: [projects], databaseURL: db, foreground: true)
        let t0 = Date()
        let first = CrossSessionReport.build(engine: cold, project: nil)
        let coldSeconds = Date().timeIntervalSince(t0)
        let second = CrossSessionReport.build(engine: cold, project: nil)
        let all = try makeCostEngine(roots: [projects], databaseURL: db, foreground: true)
        let t1 = Date()
        _ = all.suspicionBaseline()
        let allSeconds = Date().timeIntervalSince(t1)
        let size = ((try? fm.attributesOfItem(atPath: db.path)[.size] as? Int) ?? nil) ?? 0
        var transcripts = 0
        if let files = fm.enumerator(at: projects, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let url as URL in files { transcripts += (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
        }
        return String(format: "跨会话的计时（模拟：近 30 天 %d 个会话、%d 轮、%d 条请求、%d 个工具调用，是真实 30 天的约 %.1f 倍；"
                      + "库里一共 90 天 %d 个会话、%d 条请求，库 %.0f MB、会话文件 %.0f MB（临时目录，跑完删掉）；造数据 %.0f 秒、读进库 %.0f 秒）："
                      + "冷 %.3f 秒，热 %.3f 秒（%d 个会话进了汇总）；"
                      + "原来的做法（冷缓存时全部会话都分析）%.3f 秒",
                      recent.sessions, recent.episodes, recent.requests, recent.tools, Double(recent.requests) / CrossTimingShape.realRequests30Days,
                      total.sessions, total.requests, Double(size) / 1_048_576, Double(transcripts) / 1_048_576, wrote, read,
                      coldSeconds, second.loadSeconds, first.data.sessions.count, allSeconds)
    } catch {
        return "跨会话的计时：模拟数据建不起来（\(error)）"
    }
}
