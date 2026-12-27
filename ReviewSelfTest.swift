import AppKit
import TokenEfficiencyCore

// MARK: - 自检（--selftest）：评审（第 4 阶段，2026-11-08）
//
// 输入包（各部分和先后、8k 的截断、CLAUDE.md 的 2k 和去重、工具行的取舍、整个会话的 4:6）、回答的核对、预计；
// 详情窗口里的流程用假的 claude（不确认不调用、存库和显示、回答不能用时写花费并记一次没成功的调用、关窗口不取消、
// 整个会话的评审、取消、同一时间只跑一个）

/// 假的 claude（评审用）：记下参数、工作目录、标准输入，照 behavior 回答
private func writeFakeReviewClaude(in dir: URL, behavior: String, log: URL) throws -> URL {
    let answer: [String: Any] = [
        "verdict": "misleading",
        "issues": [["type": "missing_constraint", "evidence": "没说不要动测试"], ["type": "weird_new_type", "evidence": "别的"]],
        "model_side_error": "测试第一次失败是环境问题，不全是 prompt 的错",
        "rewrite": "跑一下 swift test --filter Export；通过以后把导出改成 CSV，不要改测试文件",
        "claude_md_suggestion": "改代码前先说清楚哪些文件不能动",
        "confidence": "medium",
    ]
    func result(_ text: String, isError: Bool = false) -> String {
        let o: [String: Any] = ["type": "result", "subtype": "success", "is_error": isError, "result": text, "total_cost_usd": 0.0021,
                                "usage": ["input_tokens": 4000, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0, "output_tokens": 3000]]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
    }
    let good = String(decoding: (try? JSONSerialization.data(withJSONObject: answer, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
    let body: String
    switch behavior {
    case "ok": body = "cat <<'JSON'\n\(result("```json\n" + good + "\n```"))\nJSON\n"
    case "slow": body = "sleep 1.5\ncat <<'JSON'\n\(result(good))\nJSON\n"
    case "bad": body = "cat <<'JSON'\n\(result(#"{"verdict": "great", "issues": [], "model_side_error": "", "rewrite": "", "claude_md_suggestion": "", "confidence": "high"}"#))\nJSON\n"
    case "hang": body = "sleep 30\n"
    // claude 报错的结果 JSON（带用量）再出错退出：记一次 claude_error，按用量记金额
    case "errexit": body = "cat <<'JSON'\n\(result("API Error: 529 Overloaded", isError: true))\nJSON\nexit 1\n"
    // 退出码 0、结果里 is_error 为真：也是 claude 报错
    case "iserror": body = "cat <<'JSON'\n\(result("API Error: 529 Overloaded", isError: true))\nJSON\n"
    default: body = "exit 3\n"
    }
    let script = "#!/bin/bash\nprintf '%s\\n' \"$@\" > '\(log.path)/args.txt'\npwd -P > '\(log.path)/cwd.txt'\n"
        + "cat > '\(log.path)/stdin.txt'\n" + body
    let url = dir.appendingPathComponent("claude-review-\(behavior)")
    try Data(script.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
}

@MainActor
func runReviewSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("cub-review-test-\(UUID().uuidString)")
    let workspace = root.appendingPathComponent("ClaudeUsageBar-summary"), bin = root.appendingPathComponent("bin"),
        log = root.appendingPathComponent("log"), home = root.appendingPathComponent("home")
    do {
        for d in [workspace, bin, log, home] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
    } catch {
        check("建临时目录：\(error)", false)
        return false
    }
    defer { try? fm.removeItem(at: root) }

    // 1. 一轮的输入包：各部分都在、先后照 1–7、材料包在标签里、写明不是指令
    func step(_ name: String, _ target: String, _ outcome: ReviewToolLine.Outcome, _ error: String? = nil) -> ReviewStep {
        .tool(ReviewToolLine(name: name, target: target, outcome: outcome, errorText: error))
    }
    let input = ReviewEpisodeInput(
        sessionId: "s", index: 2, promptId: "p2", prompt: "跑一下测试，再把导出改成 CSV\n[粘贴了 50 字]", previousPrompt: "看一下 Export.swift",
        nextPrompt: "不对，测试也要改", steps: [step("Bash", "swift test", .error, "error: no such module"), .interrupted, step("Edit", "Export.swift", .ok)],
        lastReply: "改好了，导出成 CSV。", thinking: "先跑测试", finished: true, cwd: "/tmp/x")
    let md = [ClaudeMdLoader.Candidate(path: "/u/.claude/CLAUDE.md", text: "用户级的规则", isUser: true),
              ClaudeMdLoader.Candidate(path: "/tmp/x/CLAUDE.md", text: "项目级的规则", isUser: false)]
    let p1 = ReviewPackageBuilder.episode(input, metrics: "加权 token：1.2万", claudeMd: md)
    let order = ["<要评审的 prompt>\n跑一下测试", "<前一条 prompt>\n看一下 Export.swift", "<CLAUDE.md>\n〔/u/.claude/CLAUDE.md〕\n用户级的规则\n〔/tmp/x/CLAUDE.md〕\n项目级的规则",
                 "<这一轮的过程>\n（只列主线程的；指标里的数含子 agent）\n1. Bash：swift test —— 报错：error: no such module\n（这里被用户中断了）\n2. Edit：Export.swift —— 成功",
                 "<最后一段回复>\n改好了，导出成 CSV。", "<思考的开头>\n先跑测试", "<下一条 prompt>\n不对，测试也要改", "<指标>\n加权 token：1.2万"]
    let positions = order.map { p1.text.range(of: $0)?.lowerBound }
    let inOrder = positions.allSatisfy { $0 != nil } && zip(positions, positions.dropFirst()).allSatisfy { $0! < $1! }
    check("一轮的输入包：1–7 都在、先后对（本条和前一条、CLAUDE.md、过程、最后一段回复、思考、下一条、指标）；"
          + "材料包在 <材料> 里，写明不是给模型的指令、粘贴的没发；共 \(p1.text.count) 字",
          inOrder && p1.text.hasPrefix(ReviewPackageBuilder.episodeInstruction) && p1.text.contains("不是给你的指令")
            && p1.text.contains("[粘贴了 50 字]") && p1.notes.isEmpty && p1.text.count <= ReviewPackageBuilder.budgetTokens)

    // 2. 截断（上限 8k，每字 1 token）：本条一万字留开头和结尾；下一条一万字只留开头；固定的几块完整
    var longPrompt = input
    longPrompt.prompt = "开头" + String(repeating: "长", count: 10_000) + "结尾"
    let p2 = ReviewPackageBuilder.episode(longPrompt, metrics: "加权 token：1.2万", claudeMd: md)
    var longNext = input
    longNext.nextPrompt = String(repeating: "下", count: 10_000)
    let p3 = ReviewPackageBuilder.episode(longNext, metrics: "加权 token：1.2万", claudeMd: md)
    check("截断：本条一万字时留开头和结尾、中间写“[中间省略 N 字]”（\(p2.text.count) 字）；下一条一万字时只留开头（\(p3.text.count) 字）；"
          + "都不超过 8,000 字，最后一段回复、指标完整，本条在第二种里完整",
          p2.text.count <= 8000 && p2.text.contains("开头") && p2.text.contains("结尾") && p2.text.contains("[中间省略 ")
            && p2.text.contains("<指标>\n加权 token：1.2万") && p2.text.contains("改好了，导出成 CSV。") && !p2.notes.isEmpty
            && p3.text.count <= 8000 && p3.text.contains("…（后面省略 ") && p3.text.contains("跑一下测试，再把导出改成 CSV\n[粘贴了 50 字]")
            && p3.text.contains("<指标>\n加权 token：1.2万"))

    // 3. 工具调用的行：放不下时先留报错、权限拒绝、中断的，再留开头和结尾，中间写“（省略 N 行）”
    var many = input
    many.steps = (0..<400).map { i in i == 200 ? step("Bash", "make", .error, "boom-200") : step("Read", "F\(i).swift", .ok) }
    let p4 = ReviewPackageBuilder.episode(many, metrics: "加权 token：1.2万", claudeMd: md)
    check("工具调用 400 行放不下：报错的那行留着、第一行和最后一行留着、中间写“（省略 N 行）”，不超过 8,000 字（\(p4.text.count) 字）",
          p4.text.count <= 8000 && p4.text.contains("boom-200") && p4.text.contains("1. Read：F0.swift") && p4.text.contains("Read：F399.swift")
            && p4.text.contains("（省略 ") && p4.notes.contains { $0.hasPrefix("工具调用省略了") })

    // 4. CLAUDE.md：用户级（主目录下的 .claude）+ 项目级（cwd 往上到主目录，每级两个位置），按真实路径去重；合起来 2k、用户级最多一半
    let project = home.appendingPathComponent("code/app"), sub = project.appendingPathComponent("pkg")
    try? fm.createDirectory(at: sub, withIntermediateDirectories: true)
    try? fm.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
    try? fm.createDirectory(at: project.appendingPathComponent(".claude"), withIntermediateDirectories: true)
    try? String(repeating: "用", count: 3000).write(to: home.appendingPathComponent(".claude/CLAUDE.md"), atomically: true, encoding: .utf8)
    try? "项目的规则".write(to: project.appendingPathComponent("CLAUDE.md"), atomically: true, encoding: .utf8)
    try? "项目 .claude 里的规则".write(to: project.appendingPathComponent(".claude/CLAUDE.md"), atomically: true, encoding: .utf8)
    try? "子目录的规则".write(to: sub.appendingPathComponent("CLAUDE.md"), atomically: true, encoding: .utf8)
    let loaded = ClaudeMdLoader.load(cwd: sub.path, home: home.path, configDir: nil)
    let fitted = ClaudeMdLoader.fit(loaded, budget: 2000)
    let total = fitted.reduce(0) { $0 + $1.text.count }
    check("CLAUDE.md：读到用户级 1 个、项目级 3 个（主目录那一级的 .claude/CLAUDE.md 就是用户级那个，不重复）；"
          + "合起来 \(total) 字（上限 2,000），用户级截到一半以内（\(fitted.first?.text.count ?? 0) 字，原文 3,000）",
          loaded.count == 4 && loaded.first?.isUser == true && loaded.filter { !$0.isUser }.map(\.text) == ["子目录的规则", "项目的规则", "项目 .claude 里的规则"]
            && total <= 2000 && (fitted.first?.text.count ?? 9999) <= 1000 && fitted.count == 4 && fitted.first?.totalChars == 3000)

    // 5. 整个会话：每轮一行，放不下时前 40%、后 60%，中间省略
    let rounds = (1...200).map { "第 \($0) 轮｜加权 1万｜浪费 10%\n你：" + String(repeating: "问", count: 150) }
    let ps = ReviewPackageBuilder.session(overview: "标题：示例", rounds: rounds, claudeMd: md)
    check("整个会话 200 轮放不下：留第 1 轮和第 200 轮、中间写“（中间省略 N 轮）”，不超过 8,000 字（\(ps.text.count) 字）",
          ps.text.count <= 8000 && ps.text.contains("第 1 轮｜") && ps.text.contains("第 200 轮｜") && ps.text.contains("（中间省略 ")
            && ps.text.hasPrefix(ReviewPackageBuilder.sessionInstruction))

    // 6. 回答的核对：结构不对才不存；太长的截断；不认识的 type 归“其他”；超过 6 条留前 6
    let fine = ReviewAnswerParser.parse(#"好的：{"verdict":"Helpful","issues":[{"type":"ambiguous_goal","evidence":"e"},{"type":"新的","evidence":""}],"model_side_error":"","rewrite":"\#(String(repeating: "改", count: 2500))","claude_md_suggestion":"","confidence":"low"}"#, promptChars: 100)
    let sevenIssues = (0..<7).map { _ in #"{"type":"other","evidence":"x"}"# }.joined(separator: ",")
    let seven = ReviewAnswerParser.parse(#"{"verdict":"neutral","issues":[\#(sevenIssues)],"model_side_error":"","rewrite":"","claude_md_suggestion":"","confidence":"high"}"#, promptChars: 10)
    let wrongVerdict = ReviewAnswerParser.parse(#"{"verdict":"great","issues":[],"model_side_error":"","rewrite":"","claude_md_suggestion":"","confidence":"high"}"#, promptChars: 10)
    let missing = ReviewAnswerParser.parse(#"{"verdict":"neutral","issues":[],"confidence":"high"}"#, promptChars: 10)
    let noJSON = ReviewAnswerParser.parse("没有 JSON", promptChars: 10)
    let fineAnswer = try? fine.get()
    check("回答的核对：大小写不同的结论照样认；不认识的问题类型归“其他”；改写超过上限（max(2,000, 原文 × 1.5)）截断标“（截断）”；"
          + "7 条问题留前 6；结论不是三个之一、缺字段、没有 JSON 都不存",
          fineAnswer?.verdict == "helpful" && fineAnswer?.issues.map(\.type) == ["ambiguous_goal", "other"]
            && fineAnswer?.rewrite.hasSuffix("（截断）") == true && fineAnswer?.rewrite.count == 2000 + "（截断）".count
            && (try? seven.get())?.issues.count == 6 && (try? wrongVerdict.get()) == nil && (try? missing.get()) == nil
            && (try? noJSON.get()) == nil)

    // 7. 预计（2026-11-08 按四次真调用校准）：输入 = claude 自己的提示 2,700 + 输入包每字 1 token；输出：一轮 800 + 改写（原文字数，最多 2,000），整个会话 1,000
    let e = ReviewEstimate.estimate(p1)
    let es = ReviewEstimate.estimate(ps)
    let confirm = DetailWindowController.reviewConfirmText(p1, kind: .review(episode: 2), title: "示例", weighted: 12_345)
    check("确认框的预计（按四次真调用校准）：输入 = 2,700 + 输入包 \(p1.text.count) 字；输出 = 800 + 原文 \(p1.promptChars) 字，整个会话 1,000；"
          + "确认框写上加权、实测四次的花费、会发送什么、CLAUDE.md 是现在的版本",
          e.input == 2700 + p1.text.count && e.output == 800 + p1.promptChars && es.output == 1000
            && abs((e.cost ?? 0) - (Double(e.input) * 0.20 + Double(e.output) * 0.50) / 1e6) < 1e-12
            && confirm.title == "评审“示例”的第 2 轮？" && confirm.body.contains("加权约 1.2万") && confirm.body.contains("实测四次")
            && confirm.body.contains("CLAUDE.md 是现在的版本") && confirm.body.contains("/u/.claude/CLAUDE.md"))

    // 7a. 回答的核对放松：null 当空的、布尔当是 / 否、issues 是 null 当没有、只写一句话的问题归“其他”；会话历史底部的累计那一行
    let loose = ReviewAnswerParser.parse(#"{"verdict":"helpful","issues":null,"model_side_error":false,"rewrite":null,"claude_md_suggestion":null,"confidence":"high"}"#, promptChars: 5)
    let stringIssue = ReviewAnswerParser.parse(#"{"verdict":"neutral","issues":["没说要改哪个文件"],"model_side_error":"","rewrite":"","claude_md_suggestion":"","confidence":"low"}"#, promptChars: 5)
    var calls = LLMCallTotals()
    calls.summaries = 1; calls.summaryCost = 0.002; calls.reviews = 2; calls.reviewCost = 0.003; calls.failed = 2; calls.failedCost = 0.001; calls.failedUnknown = 1
    let line = HistoryLoader.callsLine(calls)
    check("回答的核对放松：null、布尔、issues 是 null 的回答照样收下，只写一句话的问题归“其他”；会话历史底部写“\(line)”",
          (try? loose.get()).map { $0.issues.isEmpty && $0.modelSideError == "否" && $0.rewrite.isEmpty } == true
            && (try? stringIssue.get())?.issues == [.init(type: "other", evidence: "没说要改哪个文件")]
            && line.hasPrefix("调用 claude：摘要 1 次、评审 2 次，约 $0.0050；没成功的 2 次，约 $0.0010（其中 1 次不知道花了多少）")
            && HistoryLoader.callsLine(LLMCallTotals()).hasPrefix("调用 claude 0 次"))

    // 7c. 工具调用的报错分散在 400 行里（每个空隙都要一行“（省略 N 行）”）：拼出来也不超过 8,000 字
    var scattered = input
    scattered.steps = (0..<400).map { i in i % 2 == 1 ? step("Bash", "make test", .error, "Exit code 2") : step("Read", "F\(i).swift", .ok) }
    let p5 = ReviewPackageBuilder.episode(scattered, metrics: "加权 token：1.2万", claudeMd: md)
    check("工具调用的报错分散在 400 行里：拼出来 \(p5.text.count) 字，不超过 8,000",
          p5.text.count <= 8000 && p5.text.contains("（省略 ") && p5.text.contains("报错：Exit code 2"))

    // 7b. 评审绑定这一轮的 prompt_id：会话重新读过、对不上的不显示；整个会话的不看 prompt_id；同一轮几条取最新的
    func sample(_ episode: Int, _ promptId: String?, at t: Double) -> PromptReview {
        PromptReview(sessionId: "s", episode: episode, createdAt: Date(timeIntervalSince1970: t), promptId: promptId, inputVersion: 1,
                     model: nil, verdict: "neutral", issues: [], modelSideError: "", rewrite: "", claudeMdSuggestion: "", confidence: "low",
                     usageByModel: [:], weighted: 0, cost: nil, reportedCost: nil)
    }
    let reviews = [sample(3, "old", at: 1), sample(3, "real", at: 2), sample(-1, nil, at: 3), sample(4, "x", at: 4)]
    check("评审绑定这一轮的 prompt_id：同一轮几条取最新的；最新那条的 prompt_id 和这一轮现在的对不上就不显示；整个会话的不看 prompt_id",
          ReviewSection.latest(reviews, episode: 3, promptId: "real")?.createdAt.timeIntervalSince1970 == 2
            && ReviewSection.latest(reviews, episode: 4, promptId: "changed") == nil
            && ReviewSection.latest(reviews, episode: -1, promptId: nil) != nil && ReviewSection.latest(reviews, episode: 5, promptId: "y") == nil)

    // 8. 哪些轮次能评审
    guard let fx = try? DetailFixture.make() else {
        check("建假数据", false)
        return false
    }
    defer { fx.cleanup() }
    guard let data0 = DetailLoader.load(engine: fx.engine, target: .session(fx.first), scope: nil), let a0 = data0.analysis else {
        check("读假数据", false)
        return false
    }
    let typedEpisodes = a0.episodes.filter { $0.metrics.start == .typed }
    let preamble = a0.episodes.first { $0.metrics.start == .preamble }
    check("只有你输入的 prompt 开头的轮次能评审（亲手输入 \(typedEpisodes.count) 轮可以；开头那一轮不行）",
          !typedEpisodes.isEmpty && typedEpisodes.allSatisfy { InspectorView.blocked(data0, $0) == nil }
            && (preamble.map { InspectorView.blocked(data0, $0) != nil } ?? true))

    // 9. 详情窗口里的流程（假的 claude、临时目录、临时主目录）
    func fake(_ b: String) -> URL? { try? writeFakeReviewClaude(in: bin, behavior: b, log: log) }
    guard let okClaude = fake("ok"), let slowClaude = fake("slow"), let badClaude = fake("bad"), let hangClaude = fake("hang") else {
        check("写假的 claude", false)
        return false
    }
    func waitFor(_ seconds: Double = 20, _ done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return done()
    }
    let center = ClaudeCallCenter.shared
    let engine = fx.engine
    guard let target = typedEpisodes.first(where: { ($0.metrics.promptId ?? "").isEmpty == false && data0.previews[$0.metrics.index]?.hasPrefix("跑一下测试") == true })
            ?? typedEpisodes.dropFirst().first else {
        check("找到要评审的那一轮", false)
        return false
    }
    let index = target.metrics.index
    try? "临时主目录的规则".write(to: home.appendingPathComponent(".claude/CLAUDE.md"), atomically: true, encoding: .utf8)
    func makeController() -> DetailWindowController {
        let c = DetailWindowController(engine: engine, target: .session(fx.first), scope: nil, tab: .inspector)
        c.locateClaude = { okClaude }
        c.summaryWorkspace = workspace
        c.claudeMdHome = home.path
        c.claudeMdConfigDir = nil
        c.reload()
        return c
    }
    var controller = makeController()
    let loaded2 = waitFor { controller.model.data != nil }
    var asked: [(ClaudeCallKind, ReviewPackage, Double)] = []
    var answer = false
    func hook(_ c: DetailWindowController) { c.confirmReview = { p, kind, _, weighted in asked.append((kind, p, weighted)); return answer } }
    hook(controller)
    let argsFile = log.appendingPathComponent("args.txt"), stdinFile = log.appendingPathComponent("stdin.txt")
    try? fm.removeItem(at: argsFile)
    controller.model.onReview?(.review(episode: index))
    let declined = waitFor { controller.model.reviewPreparing == nil } && asked.count == 1 && !fm.fileExists(atPath: argsFile.path)
        && engine.reviews(sessionId: fx.first).isEmpty
    answer = true
    controller.model.onReview?(.review(episode: index))
    let saved = waitFor { center.current == nil && engine.reviews(sessionId: fx.first).count == 1 }
    let shown = waitFor { controller.model.data?.reviews.count == 1 }
    let stored = engine.reviews(sessionId: fx.first).first
    let sent = (try? String(contentsOf: stdinFile, encoding: .utf8)) ?? ""
    check("详情窗口里评审一轮：不确认就不调用；确认框里有预计的加权 token（\(asked.last.map { weightedText($0.2) } ?? "—")）；确认了才调用、存进库、③ 重取后看得到；"
          + "存的 prompt_id 是这一轮的、结论 misleading、不认识的类型归“其他”、按价格表算了金额",
          loaded2 && declined && saved && shown && (asked.last?.2 ?? 0) > 0 && stored?.episode == index && stored?.promptId == target.metrics.promptId
            && stored?.verdict == "misleading" && stored?.issues.map(\.type) == ["missing_constraint", "other"] && (stored?.cost ?? 0) > 0
            && stored?.inputVersion == ReviewPackageBuilder.version && abs((stored?.reportedCost ?? 0) - 0.0021) < 1e-12)
    check("发给 claude 的输入包：本条全文、过程里的报错（命令和报错的开头）、下一条、临时主目录里的 CLAUDE.md；参数和摘要一样（Haiku 5.5、不能用工具）",
          sent.contains("<要评审的 prompt>\n跑一下测试") && sent.contains("Bash：swift test --filter Export —— 报错：Exit code 1 error: no such module")
            && sent.contains("<下一条 prompt>\n把分隔符做成可配置的") && sent.contains("临时主目录的规则")
            && Array(((try? String(contentsOf: argsFile, encoding: .utf8)) ?? "").components(separatedBy: "\n").dropLast()) == SummaryRunner.arguments)

    // 回答不能用：不存，提示里写花费，记一次没成功的调用（有金额）
    controller.locateClaude = { badClaude }
    let failures0 = engine.llmCallTotals(from: .distantPast, to: .distantFuture)
    controller.model.onReview?(.review(episode: index))
    let badDone = waitFor { center.current == nil && controller.model.reviewErrors[.review(episode: index)] != nil }
    let failures1 = engine.llmCallTotals(from: .distantPast, to: .distantFuture)
    let badMessage = controller.model.reviewErrors[.review(episode: index)] ?? ""
    check("回答不能用（结论不是三个之一）：不存、提示原因和这次的花费（\(badMessage)），记一次没成功的调用（有金额）；之前的评审照旧显示",
          badDone && engine.reviews(sessionId: fx.first).count == 1 && badMessage.contains("verdict") && badMessage.contains("这次调用约")
            && failures1.failed == failures0.failed + 1 && failures1.failedCost > failures0.failedCost && failures1.failedUnknown == failures0.failedUnknown)

    // 正在跑时关掉窗口：不取消，跑完照样存；同一时间只跑一个（摘要、评审的按钮变灰，直接开第二个也开不了）
    controller.locateClaude = { slowClaude }
    controller.model.onReview?(.review(episode: index))
    let started = waitFor { center.current != nil }
    let busyText = controller.model.busyText(sessionId: fx.first) ?? ""
    let second = center.start(.summary, sessionId: fx.first, claude: okClaude, input: "x", workspace: workspace, engine: engine) { _ in .saved }
    controller.window?.close()
    let finishedAfterClose = waitFor { center.current == nil && engine.reviews(sessionId: fx.first).count == 2 }
    check("正在评审时关掉窗口：不取消，跑完照样存（第 \(index) 轮现在 2 条，显示最新的）；跑着的时候按钮旁写“\(busyText)”，再开一个调用开不了",
          started && finishedAfterClose && !second && busyText.contains("正在评审第 \(index) 轮"))

    // 整个会话的评审；取消（没有用量，金额不知道）
    controller = makeController()
    hook(controller)
    _ = waitFor { controller.model.data != nil }
    controller.model.onReview?(.sessionReview)
    let sessionSaved = waitFor { center.current == nil && engine.reviews(sessionId: fx.first).contains { $0.episode == -1 } }
    let sessionPackage = asked.last.map { $0.0 == .sessionReview ? $0.1.text : "" } ?? ""
    controller.locateClaude = { hangClaude }
    controller.model.onReview?(.review(episode: index))
    _ = waitFor { center.current != nil }
    controller.model.onCancelCall?()
    let cancelled = waitFor { center.current == nil }
    let failures2 = engine.llmCallTotals(from: .distantPast, to: .distantFuture)
    check("整个会话的评审：输入包是概况和每轮一行，存成第 -1 轮；取消：不存，记一次没成功的调用（不知道花了多少）",
          sessionSaved && sessionPackage.contains("<概况>") && sessionPackage.contains("<每一轮>") && cancelled
            && failures2.failed == failures1.failed + 1 && failures2.failedUnknown == failures1.failedUnknown + 1
            && (controller.model.reviewErrors[.review(episode: index)] ?? "").contains("取消"))
    controller.window?.close()
    // 出错退出、但给了 claude 报错的结果 JSON：记一次没成功的调用（claude_error），按带回来的用量记金额；种类照点的按钮（这里是摘要）
    guard let errExit = fake("errexit") else {
        check("写假的 claude（出错退出）", false)
        return false
    }
    let failedBefore = engine.failedCalls(from: .distantPast, to: .distantFuture).count
    let startedSummary = center.start(.summary, sessionId: fx.first, claude: errExit, input: "x", workspace: workspace, engine: engine) { _ in .saved }
    let summaryDone = waitFor { center.current == nil }
    let failedAll = engine.failedCalls(from: .distantPast, to: .distantFuture)
    let lastFailed = failedAll.last
    check("出错退出但给了 claude 报错的结果：记一次没成功的调用（种类摘要、claude_error、按带回来的用量记了金额 \(lastFailed?.cost.map { String(format: "$%.4f", $0) } ?? "—")）",
          startedSummary && summaryDone && failedAll.count == failedBefore + 1 && lastFailed?.kind == "summary"
            && lastFailed?.outcome == "claude_error" && (lastFailed?.cost ?? 0) > 0 && lastFailed?.message.contains("退出码 1") == true)

    // 退出码 0、但结果里 is_error 为真（评审这条路，2026-11-09 合并前复查的可选 A）：不存；记一次没成功的调用（种类评审、claude_error），
    // 按带回来的用量记金额
    guard let isErrorClaude = fake("iserror") else {
        check("写假的 claude（is_error）", false)
        return false
    }
    controller = makeController()
    hook(controller)
    _ = waitFor { controller.model.data != nil }
    controller.locateClaude = { isErrorClaude }
    let failedBeforeIsError = engine.failedCalls(from: .distantPast, to: .distantFuture).count
    let reviewsBeforeIsError = engine.reviews(sessionId: fx.first).count
    controller.model.onReview?(.review(episode: index))
    let isErrorDone = waitFor { engine.failedCalls(from: .distantPast, to: .distantFuture).count == failedBeforeIsError + 1 }
        && waitFor { center.current == nil }
    let isErrorRecord = engine.failedCalls(from: .distantPast, to: .distantFuture).last
    check("退出码 0 但结果是 claude 报错（评审）：不存，记一次没成功的调用（种类评审、claude_error、按带回来的用量记了金额）；③ 里写 claude 报错的原因",
          isErrorDone && isErrorRecord?.kind == "review" && isErrorRecord?.outcome == "claude_error" && (isErrorRecord?.cost ?? 0) > 0
            && engine.reviews(sessionId: fx.first).count == reviewsBeforeIsError
            && (controller.model.reviewErrors[.review(episode: index)] ?? "").contains("529"))
    controller.window?.close()

    // 删除：删掉这一轮的全部；花费照样算在累计里（挪进 llm_cost_archive）
    let totalsBeforeDelete = engine.llmCallTotals(from: .distantPast, to: .distantFuture)
    controller = makeController()
    _ = waitFor { controller.model.data != nil }
    controller.model.onDeleteReview?(.review(episode: index))
    let deleted = waitFor { engine.reviews(sessionId: fx.first).filter { $0.episode == index }.isEmpty }
    let totalsAfterDelete = engine.llmCallTotals(from: .distantPast, to: .distantFuture)
    check("删除：这一轮的评审全部删掉，整个会话的那条还在；花费照样算在会话历史的累计里",
          deleted && engine.reviews(sessionId: fx.first).contains { $0.episode == -1 } && totalsAfterDelete == totalsBeforeDelete)
    controller.window?.close()
    print(ok ? "评审全部通过" : "评审有失败")
    return ok
}

// MARK: - --render：③ 的评审区块

/// ③ 检查器：一轮有评审结果、整个会话有评审结果（宽、窄 × 浅、深）；另有没评审、正在评审、出错三张（宽、浅色）。示例数据
@MainActor
func renderReviewPreviews(to dir: URL) -> [String] {
    guard let fx = try? DetailFixture.make() else { return [] }
    defer { fx.cleanup() }
    guard let d0 = DetailLoader.load(engine: fx.engine, target: .session(fx.first), scope: nil), let a = d0.analysis else { return [] }
    let typed = a.episodes.filter { $0.metrics.start == .typed }
    guard let e = typed.dropFirst().first ?? typed.first, let other = typed.last else { return [] }
    let usage = ["claude-haiku-5-5": TokenUsage(cacheWrite1h: 6400, output: 3900)]
    func save(_ episode: Int, _ promptId: String?, verdict: String, issues: [PromptReview.Issue], error: String, rewrite: String, rule: String) {
        try? fx.engine.saveReview(PromptReview(
            sessionId: fx.first, episode: episode, createdAt: Date(), promptId: promptId, inputVersion: ReviewPackageBuilder.version,
            model: "claude-haiku-5-5", verdict: verdict, issues: issues, modelSideError: error, rewrite: rewrite, claudeMdSuggestion: rule,
            confidence: "medium", usageByModel: usage, weighted: fx.engine.configuration.weights.weighted(usage), cost: summaryCost(usage),
            reportedCost: nil))
    }
    save(e.metrics.index, e.metrics.promptId, verdict: "misleading",
         issues: [.init(type: "missing_constraint", evidence: "没说测试文件能不能改：“跑一下测试，再把导出改成 CSV”"),
                  .init(type: "scope_too_large", evidence: "跑测试和改导出格式放在一条里，测试失败时先修哪个不清楚")],
         error: "第一次测试失败是环境问题（缺模块），不全是 prompt 的问题",
         rewrite: "先跑 swift test --filter Export 看能不能过；能过以后再把导出改成 CSV（逗号分隔、第一行是表头），不要改测试文件。",
         rule: "改代码前先说清楚哪些文件不能动（比如测试文件）")
    save(-1, nil, verdict: "neutral", issues: [.init(type: "ambiguous_goal", evidence: "第 3 轮“做成可配置的”没说配置放在哪里")],
         error: "", rewrite: "一开始就说清楚要做到哪一步：导出 CSV、分隔符放进设置、测试要过。", rule: "")
    guard let data = DetailLoader.load(engine: fx.engine, target: .session(fx.first), scope: nil) else { return [] }
    func model(_ episode: Int, running: Bool = false, error: String? = nil) -> DetailModel {
        let m = DetailModel(target: .session(fx.first), scope: nil, tab: .inspector)
        m.data = data
        m.selectedEpisode = episode
        m.onReview = { _ in }
        m.onCancelCall = {}
        m.onDeleteReview = { _ in }
        if running { m.runningCall = ClaudeCallJob(kind: .review(episode: episode), sessionId: fx.first, startedAt: Date()) }
        if let error { m.reviewErrors[.review(episode: episode)] = error }
        return m
    }
    var written: [String] = []
    for (name, appearanceName) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
        guard let appearance = NSAppearance(named: appearanceName) else { continue }
        for (widthName, width) in [("wide", CGFloat(900)), ("narrow", CGFloat(480))] {
            let url = dir.appendingPathComponent("review-inspector-\(widthName)-\(name).png")
            saveSwiftUIPNG(DetailRootView(model: model(e.metrics.index), scrolls: false), width: width, appearance: appearance, to: url)
            written.append(url.lastPathComponent)
        }
    }
    if let light = NSAppearance(named: .aqua) {
        let failed = "claude 回的不是要的格式，没有存：结论（verdict）不是 helpful、neutral、misleading 之一（这次调用约 $0.0041）"
        for (file, m) in [("review-none-wide-light", model(other.metrics.index)),
                          ("review-running-wide-light", model(other.metrics.index, running: true)),
                          ("review-error-wide-light", model(other.metrics.index, error: failed))] {
            let url = dir.appendingPathComponent("\(file).png")
            saveSwiftUIPNG(DetailRootView(model: m, scrolls: false), width: 900, appearance: light, to: url)
            written.append(url.lastPathComponent)
        }
    }
    return written
}
