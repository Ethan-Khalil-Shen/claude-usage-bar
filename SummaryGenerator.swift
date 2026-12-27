import AppKit
import TokenEfficiencyCore

// MARK: - 生成摘要（2026-11-07，history-ui 第 7 步）
//
// 详情窗口 ⓪ 点「生成摘要」：
// 1. 拼输入包：点的那一刻现读会话文件（引擎 summaryInput：每轮 prompt 前 200 字、这一轮最后一段回复前 200 字），
//    按计划第三节第 5 条的截断规则拼（SummaryPackageBuilder：总上限约 4,000 token）；
// 2. 确认框写明预计消耗（输入、输出约多少 token，约多少美元，按 App 的价格表、Haiku 5.5；2026-11-08 按真调用校准，见 summaryEstimate）；
// 3. 在 <App 的临时目录>/ClaudeUsageBar-summary/run/（正式版以外的 Bundle ID 是 run-<Bundle ID>/）里跑 claude -p（SummaryRunner：参数见 arguments，环境变量用白名单，
//    输入从标准输入送；不传 --settings；超时 120 秒，可以取消）；
// 4. 解析 JSON（摘要不超过 120 字、关键词最多 5 个，不对就提示、不存）；按 App 的价格表从 usage 算金额，
//    连同 total_cost_usd（只作对照）存进 session_summaries；删掉临时目录。
// 没有“批量生成”：每次都是用户点按钮、确认以后才调用。摘要的花费不算进菜单栏的总额（10/31 用户定），历史列表、详情、历史窗口底部看得到。
// 摘要的临时目录：会话统计和计费在引擎找文件时跳过（excludedProjectDirectoryPrefixes），面板、窗口记录不理这个 cwd 的登记文件。

/// 摘要的临时目录（和窗口记录排除的是同一个：WindowHistoryRecorder.summaryPrefixes）
enum SummaryWorkspace {
    /// 原样的路径和 /var ↔ /private/var 的另一种写法
    static var paths: [String] { WindowHistoryRecorder.summaryPrefixes() }
    /// 跑 claude 的地方：第一个路径（App 的临时目录下）
    static var base: URL { URL(fileURLWithPath: paths[0], isDirectory: true) }
    /// 引擎找会话文件时跳过的项目目录名前缀：每种写法加 “/” 再编码（…-ClaudeUsageBar-summary-），不会误伤
    /// 名字只是含 ClaudeUsageBar-summary 的文件夹
    static var projectDirectoryPrefixes: [String] {
        paths.map { TokenEfficiencyEngine.projectDirectoryName(forPath: $0 + "/") }
    }
    /// cwd 在摘要的临时目录下吗（登记文件用；按整段路径前缀比）
    static func contains(cwd: String) -> Bool {
        paths.contains { cwd == $0 || cwd.hasPrefix($0 + "/") }
    }

    /// App 启动时：上次中途退出留下的运行目录删掉（App 自己建的临时目录，按设计清理）。只删自己这个 Bundle ID 的
    static func cleanLeftovers(base: URL = SummaryWorkspace.base, bundleID: String? = Bundle.main.bundleIdentifier) {
        try? FileManager.default.removeItem(at: base.appendingPathComponent(SummaryRunner.runDirectoryName(bundleID: bundleID),
                                                                            isDirectory: true))
    }
}

/// 拼好的输入包
struct SummaryPackage: Sendable, Equatable {
    let text: String
    /// 按这个会话的字符 / token 估的输入 token（不含 claude 自己加的部分）
    let estimatedInputTokens: Int
    let includedEpisodes: Int
    let omittedEpisodes: Int
    let totalEpisodes: Int
}

/// 输入包的截断规则（计划第三节第 5 条；改了规则 version 加 1，存进库的 input_version）
enum SummaryPackageBuilder {
    /// 2：2026-11-08 要求的字数从“不超过 120 字”改成“60 到 90 个字”（加 --effort low 以后，两次真调用都写了 147、152 字，
    /// 超过上限没存；上限照旧是 120 字，见 SummaryRunner.parse）
    static let version = 2
    static let budgetTokens = 4000
    static let defaultCharactersPerToken = 2.8
    static let instruction = """
        下面是一个 Claude Code 会话的概况和每一轮的开头（“你”是用户输入，“Claude”是这一轮最后一段回复的开头）。\
        用中文写一段 60 到 90 个字的摘要（汉字、字母、数字、标点每个都算一个字），说清这个会话做了什么、结果怎样；\
        再给最多 5 个关键词。只输出一行 JSON，不要别的文字：{"summary": "……", "keywords": ["……"]}
        """

    static func tokens(_ s: String, ratio: Double) -> Int { Int((Double(s.count) / ratio).rounded(.up)) }

    /// 固定部分：标题、改过的文件名（最多 20 个，多了写“等 N 个”）、工具调用统计
    static func fixedPart(_ input: SummaryInput) -> String {
        var lines: [String] = []
        if let title = input.title, !title.isEmpty { lines.append("标题：\(title)") }
        let files = input.editedFiles.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        if !files.isEmpty {
            var names = files.prefix(20).map { $0.value > 1 ? "\($0.key) ×\($0.value)" : $0.key }
            if files.count > 20 { names.append("等 \(files.count) 个") }
            lines.append("改过的文件：" + names.joined(separator: "、"))
        }
        let tools = input.tools.sorted { $0.value.calls != $1.value.calls ? $0.value.calls > $1.value.calls : $0.key < $1.key }
        if !tools.isEmpty {
            lines.append("工具调用：" + tools.map { $0.value.errors > 0 ? "\($0.key) \($0.value.calls) 次（报错 \($0.value.errors)）"
                                                             : "\($0.key) \($0.value.calls) 次" }.joined(separator: "、"))
        }
        return lines.joined(separator: "\n")
    }

    /// 一轮写成一段：第几轮、你说的、Claude 最后说的（读不到写明）
    static func block(_ e: SummaryInputEpisode, limit: Int? = nil) -> String {
        var text: String
        if let p = e.prompt {
            text = "你：\(p)"
            if let r = e.reply, !r.isEmpty { text += "\nClaude：\(r)" }
        } else {
            text = "（这一轮的文字读不到了：会话文件已被清理）"
        }
        if let limit { text = String(text.prefix(limit)) }
        return "第 \(e.index) 轮\n" + text
    }

    /// 1. 固定部分放最前面；2. 余下的额度里，前 40% 从第一轮往后放，后 60% 从最后一轮往前放；
    /// 3. 中间放不下的轮次去掉，写一行“（中间省略 N 轮）”；4. 一轮也放不下时，只放第一轮和最后一轮各自的前 100 字
    static func build(_ input: SummaryInput) -> SummaryPackage {
        let ratio = input.charactersPerToken.flatMap { $0 > 0 ? $0 : nil } ?? defaultCharactersPerToken
        let fixed = fixedPart(input)
        let head = instruction + "\n\n" + (fixed.isEmpty ? "" : fixed + "\n")
        let remaining = max(0, budgetTokens - tokens(head, ratio: ratio))
        let blocks = input.episodes.map { block($0) }
        let cost = blocks.map { tokens($0 + "\n", ratio: ratio) }
        let frontBudget = Int(Double(remaining) * 0.4), backBudget = remaining - frontBudget
        var front: [Int] = [], used = 0, i = 0
        while i < blocks.count, used + cost[i] <= frontBudget {
            front.append(i)
            used += cost[i]
            i += 1
        }
        var back: [Int] = [], usedBack = 0, j = blocks.count - 1
        while j >= i, usedBack + cost[j] <= backBudget {
            back.insert(j, at: 0)
            usedBack += cost[j]
            j -= 1
        }
        var parts: [String] = []
        var included = front.count + back.count
        if included == 0, !blocks.isEmpty {
            // 一轮也放不下：只放第一轮和最后一轮各自的前 100 字
            let ends = blocks.count == 1 ? [0] : [0, blocks.count - 1]
            parts = ends.map { block(input.episodes[$0], limit: 100) }
            if blocks.count > 2 { parts.insert("（中间省略 \(blocks.count - 2) 轮）", at: 1) }
            included = ends.count
        } else {
            parts = front.map { blocks[$0] }
            let omitted = blocks.count - included
            if omitted > 0 { parts.append("（中间省略 \(omitted) 轮）") }
            parts += back.map { blocks[$0] }
        }
        let text = head + parts.joined(separator: "\n") + "\n"
        return SummaryPackage(text: text, estimatedInputTokens: tokens(text, ratio: ratio), includedEpisodes: included,
                              omittedEpisodes: blocks.count - included, totalEpisodes: blocks.count)
    }
}

/// claude -p 的结果（解析好的）
struct SummaryResult: Sendable, Equatable {
    let summary: String
    let keywords: [String]
    /// 按模型的用量（规范化后的模型 ID）；只有一个模型时 1 小时缓存写入按 usage 里的分法
    let usageByModel: [String: TokenUsage]
    let reportedCost: Double?
}

enum SummaryFailure: Error, Equatable {
    case claudeNotFound
    case launchFailed(String)
    case timedOut
    case cancelled
    case exited(Int32, String)
    case badOutput(String)
    /// claude 自己报了错（结果 JSON 的 is_error，或者退出码不是 0）：原因和这次调用的花费已经写在字符串里；用量给调用的地方记账
    case claudeError(String, usage: [String: TokenUsage])
    case busy

    var message: String {
        switch self {
        case .claudeNotFound: return "找不到 claude 程序（PATH、~/.local/bin、/opt/homebrew/bin、/usr/local/bin 里都没有）"
        case .launchFailed(let why): return "claude 没能启动：\(why)"
        case .timedOut: return "claude 120 秒内没有回答，已经停掉（没有存）"
        case .cancelled: return "已取消（没有存）"
        case .exited(let code, let tail): return "claude 出错退出（\(code)）" + (tail.isEmpty ? "" : "：\(tail)")
        case .badOutput(let why): return "claude 回的不是要的格式，没有存：\(why)"
        case .claudeError(let why, _): return "claude 报错（没有存）：\(why)"
        case .busy: return "已经有一个 claude 调用在跑（摘要或评审），等它好了再点"
        }
    }
}

/// 读管道的线程写、run 读（读之前等过 group）
private final class DataBox: @unchecked Sendable { var data = Data() }

/// 调用 claude -p（在后台线程上；一个 runner 跑一次）
final class SummaryRunner: @unchecked Sendable {
    /// 每次调用都带的参数：Haiku 5.5、JSON 输出、--restricted（三层设置文件里的钩子都不触发，10/31、11/08 实测）、不能用工具、
    /// 不连 MCP、不留会话记录、思考强度 low（2026-11-08 用户定：不加时 claude 默认 medium，模型要思考几千 token，花费和用时都翻几倍）。
    /// 不传 --settings（它给的钩子照样触发）
    static let arguments = ["-p", "--model", "claude-haiku-5-5", "--output-format", "json", "--restricted", "--tools", "",
                            "--strict-mcp-config", "--no-session-persistence", "--effort", "low"]
    static let timeout: TimeInterval = 120

    /// 摘要调用的 claude 只继承这几个环境变量（白名单，2026-11-08 用户定），其余一概不传：
    /// - PATH：再补上 ~/.local/bin、/opt/homebrew/bin、/usr/local/bin（从程序坞、登录项打开的 App 的 PATH 很短，claude 是脚本时要找得到 node）
    /// - HOME、USER、LOGNAME、SHELL：找 ~/.claude 和登录信息
    /// - TMPDIR：临时文件
    /// - LANG、LC_ALL、LC_CTYPE：文字编码（输入包是中文）
    /// - CLAUDE_CONFIG_DIR：你自定义的 Claude Code 配置目录（登录信息在那里）
    /// - HTTPS_PROXY、HTTP_PROXY、NO_PROXY（大写、小写两种写法）：要走代理才能联网时
    /// 另外 PWD 设成运行目录。不传的例子：CLAUDE_CODE_*、CLAUDE_EFFORT（App 从 Claude Code 的终端打开时会继承那个会话的 ID、
    /// 思考强度 max、通信用的 socket 等，摘要的 claude 会把自己当成那个会话的子会话，2026-11-08 真调用时查出来的）；
    /// ANTHROPIC_*（API key、接口地址：订阅登录用不到，传了反而可能把调用发到别处）
    static let inheritedEnvironment = ["PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE",
                                       "CLAUDE_CONFIG_DIR", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY",
                                       "https_proxy", "http_proxy", "no_proxy"]

    /// 子进程的环境：白名单里有的照抄，PATH 补上常见的位置，PWD 是运行目录
    static func childEnvironment(from parent: [String: String], runDirectory: String) -> [String: String] {
        var env: [String: String] = [:]
        for key in inheritedEnvironment { if let v = parent[key] { env[key] = v } }
        let home = parent["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        env["HOME"] = home
        env["PATH"] = [parent["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin", "\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
            .joined(separator: ":")
        env["PWD"] = runDirectory
        return env
    }

    /// claude 在哪：PATH 里找，没有就看几个常见的位置
    static func findClaude(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let dirs = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.claude/local"]
        for d in dirs where !d.isEmpty {
            let p = (d as NSString).appendingPathComponent("claude")
            if FileManager.default.isExecutableFile(atPath: p) { return URL(fileURLWithPath: p) }
        }
        return nil
    }

    private let lock = NSLock()
    private var process: Process?
    private var stopReason: SummaryFailure?
    private var didLaunch = false
    /// 有没有真的启动 claude：找不到、启动不了、启动前就取消、已经有一个在跑的都不算一次调用（不记进没成功的调用，2026-11-08）
    var launched: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didLaunch
    }

    /// 整个 App 同一时间只跑一个（运行目录是固定的那一个）
    private static let busyLock = NSLock()
    nonisolated(unsafe) private static var busy = false
    /// 固定的运行目录名：Claude Code 会按工作目录记东西（比如 ~/.claude.json 里按目录的一条），每次换一个随机目录的话
    /// 每生成一次就多一条；固定的最多一条（停顿点 4 的评审指出）。2026-11-08 真调用核对过：带 --no-session-persistence 时
    /// ~/.claude.json 里一条都不多，也不留会话记录。
    /// 正式版是 run；正式版以外的 Bundle ID 用 run-<Bundle ID>（2026-11-10 验收 轻-10：测试副本只换了主目录、没换 TMPDIR，
    /// 原来和正式版共用一个 run，启动时、每次跑之前都会删掉对方正在用的目录）。排除摘要临时目录的两处按 base 整个排除，不用改
    static var runDirectoryName: String { runDirectoryName(bundleID: Bundle.main.bundleIdentifier) }
    static func runDirectoryName(bundleID: String?) -> String {
        bundleID == AppIdentity.officialBundleID ? "run" : "run-\(bundleID ?? "unbundled")"
    }

    /// 跑一次、解析成摘要（见 runRaw）。阻塞调用者的线程（在后台队列上调）
    func run(claude: URL, input: String, workspace: URL = SummaryWorkspace.base, timeout: TimeInterval = SummaryRunner.timeout)
        -> Result<SummaryResult, SummaryFailure> {
        runRaw(claude: claude, input: input, workspace: workspace, timeout: timeout).flatMap { Self.parse($0) }
    }

    /// 跑一次：在 workspace 下固定的运行目录（先清空）里跑，输入从标准输入送，跑完（不管成没成）删掉这个目录。
    /// 返回 claude 的标准输出（`--output-format json` 的那一个 JSON），由调用的地方按摘要或评审解析。阻塞调用者的线程
    /// arguments：默认是摘要、评审用的那一组；令牌自动续期（TokenRenewal.swift）在它后面加了 --system-prompt
    func runRaw(claude: URL, input: String, workspace: URL = SummaryWorkspace.base, timeout: TimeInterval = SummaryRunner.timeout,
                arguments: [String] = SummaryRunner.arguments) -> Result<Data, SummaryFailure> {
        Self.busyLock.lock()
        if Self.busy {
            Self.busyLock.unlock()
            return .failure(.busy)
        }
        Self.busy = true
        Self.busyLock.unlock()
        defer {
            Self.busyLock.lock()
            Self.busy = false
            Self.busyLock.unlock()
        }
        let fm = FileManager.default
        let dir = workspace.appendingPathComponent(Self.runDirectoryName, isDirectory: true)
        try? fm.removeItem(at: dir)          // 上次没删掉的（App 中途退出）：App 自己的临时目录，按设计清掉
        do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) } catch {
            return .failure(.launchFailed("建不了临时目录：\(error.localizedDescription)"))
        }
        defer { try? fm.removeItem(at: dir) }
        let p = Process()
        p.executableURL = claude
        p.arguments = arguments
        p.currentDirectoryURL = dir
        p.environment = Self.childEnvironment(from: ProcessInfo.processInfo.environment, runDirectory: dir.path)
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = stderr
        lock.lock()
        if let reason = stopReason { lock.unlock(); return .failure(reason) }      // 还没启动就取消了
        process = p
        lock.unlock()
        do { try p.run() } catch { return .failure(.launchFailed(error.localizedDescription)) }
        // 正好在启动的那一下取消了（那时还停不了）：现在停
        lock.lock()
        didLaunch = true
        let early = stopReason
        lock.unlock()
        if early != nil { p.terminate() }
        // 先排超时，再写标准输入（写放在后台线程上：claude 不读的话，写满管道会卡住）
        let timer = DispatchWorkItem { self.stop(.timedOut) }     // 强引用 self：run 返回前一定取消它，不会循环引用
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timer)
        signal(SIGPIPE, SIG_IGN)             // claude 提前退出时写管道会收到 SIGPIPE：整个 App 忽略它，写失败只当作写不进去
        let writer = stdin.fileHandleForWriting, payload = Data(input.utf8)
        DispatchQueue.global(qos: .utility).async {
            try? writer.write(contentsOf: payload)
            try? writer.close()
        }
        // 读输出放在别的线程上（输出多的时候管道写满会卡住）
        let out = DataBox(), err = DataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            out.data = (try? stdout.fileHandleForReading.readToEnd()) ?? Data()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            err.data = (try? stderr.fileHandleForReading.readToEnd()) ?? Data()
            group.leave()
        }
        p.waitUntilExit()
        timer.cancel()
        // claude 退出了，可它的子进程可能还拿着输出管道：最多再等 5 秒，读不完就不等了
        let drained = group.wait(timeout: .now() + 5) == .success
        lock.lock()
        let reason = stopReason
        process = nil
        lock.unlock()
        if let reason { return .failure(reason) }
        guard drained else { return .failure(.badOutput("claude 退出了，但输出 5 秒内没读完（可能有它启动的进程还开着）")) }
        guard p.terminationStatus == 0 else {
            // 退出码不是 0 一律不算成功，标准输出里的结果就算合格也不存。出错退出时 claude 有时
            // 也在标准输出给了结果 JSON（带这次的用量）：原因照它说的，也写上退出码和这次的花费（2026-11-08，合并前的两次评审指出：
            // 原来只看退出码和标准错误，原因和花费都丢了；后来改成先解析标准输出时，合格的结果会被当成成功存进库）。
            // 退出码是 0 时才把标准输出交给调用的地方（摘要、评审各自解析）
            let tail = String(decoding: err.data.suffix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if let o = (try? JSONSerialization.jsonObject(with: out.data)) as? [String: Any], o["type"] as? String == "result" {
                let u = Self.usage(o)
                let why = o["is_error"] as? Bool == true ? Self.errorReason(o, stderr: tail) : (tail.isEmpty ? "回了结果，但出错退出" : tail)
                return .failure(.claudeError(why + Self.callNote(exitCode: p.terminationStatus, usage: u), usage: u))
            }
            return .failure(.exited(p.terminationStatus, tail))
        }
        return .success(out.data)
    }

    /// 取消（任何线程）：正在跑就停掉，还没启动就不启动
    func cancel() { stop(.cancelled) }

    private func stop(_ reason: SummaryFailure) {
        lock.lock()
        if stopReason == nil { stopReason = reason }
        let p = process
        lock.unlock()
        guard let p, p.isRunning else { return }
        p.terminate()
        // 3 秒还没退就强制
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
    }

    /// 解析 claude -p --output-format json 的输出：result 里是模型回的文字（要是一行 JSON），usage / modelUsage 是这次的用量
    static func parse(_ data: Data) -> Result<SummaryResult, SummaryFailure> {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .failure(.badOutput("输出不是 JSON"))
        }
        let resultText = o["result"] as? String ?? ""
        // 回答不能用时这次调用也花了钱（没存，历史里不算）：提示里写上这次的花费，按 App 的价格表（2026-11-08 加）
        let spent = callNote(exitCode: nil, usage: usage(o))
        if o["is_error"] as? Bool == true {
            return .failure(.claudeError(errorReason(o) + spent, usage: usage(o)))
        }
        // 模型回的文字：去掉可能的代码块标记，取第一个 { 到最后一个 }
        guard let open = resultText.firstIndex(of: "{"), let close = resultText.lastIndex(of: "}"), open < close,
              let inner = (try? JSONSerialization.jsonObject(with: Data(resultText[open...close].utf8))) as? [String: Any] else {
            return .failure(.badOutput("回答里没有 JSON：" + String(resultText.prefix(80)) + spent))
        }
        let summary = ((inner["summary"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let keywords = ((inner["keywords"] as? [Any]) ?? []).compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !summary.isEmpty else { return .failure(.badOutput("摘要是空的" + spent)) }
        guard summary.count <= 120 else { return .failure(.badOutput("摘要 \(summary.count) 字，超过 120 字" + spent)) }
        guard keywords.count <= 5 else { return .failure(.badOutput("关键词 \(keywords.count) 个，超过 5 个" + spent)) }
        return .success(SummaryResult(summary: summary, keywords: keywords, usageByModel: usage(o),
                                      reportedCost: (o["total_cost_usd"] as? NSNumber)?.doubleValue))
    }

    /// claude 报错的原因：result 有字就用它；没有就用 errors（Agent SDK 的 error_during_execution 这类只给这个）；
    /// 再没有就用标准错误的末尾（2026-11-08 合并前的评审指出：原来 result 是空的时候提示里没有原因）
    static func errorReason(_ o: [String: Any], stderr: String = "") -> String {
        let r = ((o["result"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !r.isEmpty { return String(r.prefix(200)) }
        let errors = ((o["errors"] as? [Any]) ?? []).compactMap { e -> String? in
            (e as? String) ?? ((e as? [String: Any])?["message"] as? String)
        }.filter { !$0.isEmpty }
        if !errors.isEmpty { return String(errors.joined(separator: "；").prefix(200)) }
        let t = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "没有说原因" : String(t.suffix(200))
    }

    /// 提示最后的括号：退出码（不是 0 时）和这次调用的花费（按价格表；没有用量时不写）
    static func callNote(exitCode: Int32?, usage: [String: TokenUsage]) -> String {
        var parts: [String] = []
        if let exitCode { parts.append("退出码 \(exitCode)") }
        if let c = summaryCost(usage), c > 0 { parts.append("这次调用约 \(summaryMoneyText(c))") }
        return parts.isEmpty ? "" : "（" + parts.joined(separator: "，") + "）"
    }

    /// 按模型的用量：modelUsage（按模型）；只有一个模型时用 usage（它有 5 分钟、1 小时缓存写入的分法）
    static func usage(_ o: [String: Any]) -> [String: TokenUsage] {
        func int(_ d: [String: Any]?, _ k: String) -> Int { (d?[k] as? NSNumber)?.intValue ?? 0 }
        let models = (o["modelUsage"] as? [String: Any]) ?? [:]
        let u = o["usage"] as? [String: Any]
        if models.count <= 1 {
            let model = models.keys.first.map(baseModelID) ?? "claude-haiku-5-5"
            let creation = u?["cache_creation"] as? [String: Any]
            let write = int(u, "cache_creation_input_tokens")
            let write1h = min(write, int(creation, "ephemeral_1h_input_tokens"))
            return [model: TokenUsage(input: int(u, "input_tokens"), cacheWrite5m: write - write1h, cacheWrite1h: write1h,
                                      cacheRead: int(u, "cache_read_input_tokens"), output: int(u, "output_tokens"))]
        }
        var out: [String: TokenUsage] = [:]
        for (name, value) in models {
            let m = value as? [String: Any]
            let key = baseModelID(name)
            out[key] = (out[key] ?? TokenUsage()) + TokenUsage(
                input: int(m, "inputTokens"), cacheWrite5m: int(m, "cacheCreationInputTokens"),
                cacheRead: int(m, "cacheReadInputTokens"), output: int(m, "outputTokens"))
        }
        return out
    }
}

/// 金额：按 App 的价格表（和其他所有金额同一条规则）；价格表里没有的模型不算（nil）
func summaryCost(_ usage: [String: TokenUsage]) -> Double? {
    var total = 0.0
    for (model, u) in usage {
        var r = Reply(time: Date(), model: model)
        r.tokens = TokenCounts(input: u.input, output: u.output, cacheRead: u.cacheRead, cacheWrite: u.cacheWrite5m + u.cacheWrite1h)
        r.cacheWrite1h = u.cacheWrite1h
        guard let c = r.cost?.total else { return nil }
        total += c
    }
    return total
}

/// 摘要的花费的写法：一次只有零点几美分，不到 1 美分时写 4 位小数（moneyText 会写成 “<$0.01”），其余和 moneyText 一样
func summaryMoneyText(_ value: Double) -> String {
    value > 0 && value < 0.01 ? String(format: "$%.4f", value) : moneyText(value)
}

/// 确认框里的预计，2026-11-08 按真调用校准（用户定的：用 --effort low 在两个会话上实测，费用写进预计）。
/// 原来按“输入包的 token + 输出 200”估，实际是它的 18–50 倍，因为漏了 claude 自己加的提示和模型的思考。现在：
/// - 输入 = claude 自己加的提示 + 输入包。四次真调用（两个会话各两次）里 claude 自己加的都是 2,703–2,707 token，
///   输入包差不多每个字 1 token（中文为主；英文多的会少一些，这样估偏高）。全部按写进 1 小时缓存的价格算（输入价的 2 倍）：
///   隔了 1 小时以上第一次生成就是这样，1 小时内接着生成时 claude 自己的那部分有一些是读缓存，会便宜一点
/// - 输出约 2,300 token：两次实测 2,209、2,244（low 也要先思考，大部分是思考）
enum SummaryEstimate {
    static let claudeOverheadTokens = 2_700
    static let outputTokens = 2_300
    /// 2026-11-08 两次实测（--effort low，要求 60 到 90 个字）：按价格表算的，和 total_cost_usd 一样
    static let measuredCosts = [0.001574, 0.001825]
}

func summaryEstimate(_ package: SummaryPackage) -> (input: Int, output: Int, cost: Double?) {
    let input = SummaryEstimate.claudeOverheadTokens + package.text.count
    let output = SummaryEstimate.outputTokens
    return (input, output, summaryCost(["claude-haiku-5-5": TokenUsage(cacheWrite1h: input, output: output)]))
}

enum SummaryGenerator {
    /// 存进库：金额按价格表从 usage 算，total_cost_usd 一起存着对照
    static func save(_ r: SummaryResult, sessionId: String, engine: TokenEfficiencyEngine, now: Date = Date()) throws -> GeneratedSummary {
        // 存的模型：输出最多的那个（几个模型时，按字母排第一个的不一定是 Haiku，停顿点 4 的评审指出）
        let model = r.usageByModel.max { a, b in a.value.output != b.value.output ? a.value.output < b.value.output : a.key > b.key }?.key
        let s = GeneratedSummary(sessionId: sessionId, createdAt: now, model: model,
                                 text: r.summary, keywords: r.keywords, inputVersion: SummaryPackageBuilder.version,
                                 usageByModel: r.usageByModel, weighted: engine.configuration.weights.weighted(r.usageByModel),
                                 cost: summaryCost(r.usageByModel), reportedCost: r.reportedCost)
        try engine.saveSummary(s)
        return s
    }
}

// MARK: - 自检（--selftest）：生成摘要

/// 假的 claude（shell 脚本）：记下参数、工作目录、标准输入，然后照 behavior 回答
private func writeFakeClaude(in dir: URL, behavior: String, log: URL) throws -> URL {
    let ok = #"{"type":"result","subtype":"success","is_error":false,"result":"```json\n{\"summary\": \"给示例程序加了导出功能，修好了报错的测试\", \"keywords\": [\"导出\", \"CSV\", \"测试\"]}\n```","total_cost_usd":0.000512,"usage":{"input_tokens":3000,"cache_creation_input_tokens":0,"cache_read_input_tokens":1200,"output_tokens":80,"cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens":0}},"modelUsage":{"claude-haiku-5-5-20261001":{"inputTokens":3000,"outputTokens":80,"cacheReadInputTokens":1200,"cacheCreationInputTokens":0,"costUSD":0.000512}}}"#
    let long = String(repeating: "很长", count: 70)
    let answer: String
    switch behavior {
    case "ok": answer = "cat <<'JSON'\n\(ok)\nJSON\n"
    case "bad": answer = "echo '{\"type\":\"result\",\"is_error\":false,\"result\":\"这不是 JSON\"}'\n"
    case "long": answer = "echo '{\"type\":\"result\",\"is_error\":false,\"result\":\"{\\\"summary\\\": \\\"\(long)\\\", \\\"keywords\\\": []}\"}'\n"
    case "hang": answer = "sleep 30\n"
    // 结果合格，但退出码是 1：不算成功、不存（合并前的评审指出）
    case "okexit": answer = "cat <<'JSON'\n\(ok)\nJSON\nexit 1\n"
    // 报错的结果里没有 result、只有 errors（Agent SDK 的 error_during_execution 那类）
    case "errlist": answer = "echo '{\"type\":\"result\",\"subtype\":\"error_during_execution\",\"is_error\":true,\"errors\":[\"Tool execution failed\"],\"usage\":{\"input_tokens\":5000,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0,\"output_tokens\":200}}'\n"
    // 出错退出、标准输出里是 is_error 的 JSON（带用量 5,000 输入 + 200 输出 token → 按价格表 $0.0006）
    case "errjson": answer = "echo '{\"type\":\"result\",\"is_error\":true,\"result\":\"API Error: 529 Overloaded\",\"usage\":{\"input_tokens\":5000,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0,\"output_tokens\":200}}'\nexit 1\n"
    default: answer = "echo boom >&2\nexit 3\n"
    }
    let script = "#!/bin/bash\nprintf '%s\\n' \"$@\" > '\(log.path)/args.txt'\npwd -P > '\(log.path)/cwd.txt'\n/usr/bin/env > '\(log.path)/env.txt'\n"
        + "cat > '\(log.path)/stdin.txt'\n" + answer
    let url = dir.appendingPathComponent("claude-\(behavior)")
    try Data(script.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
}

@MainActor
func runSummarySelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("cub-summary-test-\(UUID().uuidString)")
    let workspace = root.appendingPathComponent("ClaudeUsageBar-summary"), bin = root.appendingPathComponent("bin"),
        log = root.appendingPathComponent("log")
    do {
        for d in [workspace, bin, log] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
    } catch {
        check("建临时目录：\(error)", false)
        return false
    }
    defer { try? fm.removeItem(at: root) }

    // 截断规则
    func episodes(_ n: Int, chars: Int) -> [SummaryInputEpisode] {
        (0..<n).map { SummaryInputEpisode(index: $0, prompt: "第\($0)轮" + String(repeating: "问", count: chars),
                                          reply: String(repeating: "答", count: chars)) }
    }
    let many = SummaryInput(sessionId: "s", title: "很多轮的会话", editedFiles: ["A.swift": 3, "B.swift": 1],
                            tools: [:], episodes: episodes(100, chars: 190), charactersPerToken: 2.8)
    let packed = SummaryPackageBuilder.build(many)
    let firstKept = packed.text.contains("第 0 轮"), lastKept = packed.text.contains("第 99 轮")
    let middle = packed.text.contains("（中间省略 \(packed.omittedEpisodes) 轮）")
    let frontCount = (0..<100).prefix { packed.text.contains("第 \($0) 轮\n") }.count
    let backCount = packed.includedEpisodes - frontCount
    check("截断：100 轮放不下，总共约 \(packed.estimatedInputTokens) token（上限 4,000）；固定部分在最前；前面放了 \(frontCount) 轮、后面放了 \(backCount) 轮"
          + "（约 4 : 6），中间写“（中间省略 \(packed.omittedEpisodes) 轮）”",
          packed.estimatedInputTokens <= SummaryPackageBuilder.budgetTokens + 1 && firstKept && lastKept && middle
            && packed.omittedEpisodes > 0 && packed.text.hasPrefix(SummaryPackageBuilder.instruction)
            && packed.text.contains("标题：很多轮的会话") && packed.text.contains("改过的文件：A.swift ×3、B.swift")
            && frontCount > 0 && backCount > frontCount)
    let few = SummaryPackageBuilder.build(SummaryInput(sessionId: "s", title: nil, editedFiles: [:], tools: [:],
                                                       episodes: episodes(3, chars: 50), charactersPerToken: nil))
    check("放得下时全放、不写省略（比值没有时按 2.8）", few.includedEpisodes == 3 && few.omittedEpisodes == 0 && !few.text.contains("省略")
          && few.estimatedInputTokens == SummaryPackageBuilder.tokens(few.text, ratio: 2.8))
    let tiny = SummaryPackageBuilder.build(SummaryInput(sessionId: "s", title: nil, editedFiles: [:], tools: [:],
                                                        episodes: episodes(5, chars: 190), charactersPerToken: 0.05))
    let tinyBlocks = tiny.text.components(separatedBy: "第 ").count - 1
    check("一轮也放不下（每轮都比额度大）：只放第一轮和最后一轮各自的前 100 字，中间写省略几轮",
          tiny.includedEpisodes == 2 && tiny.text.contains("第 0 轮") && tiny.text.contains("第 4 轮") && tinyBlocks == 2
            && tiny.text.contains("（中间省略 3 轮）") && !tiny.text.contains(String(repeating: "问", count: 120)))

    // 假会话（详情窗口自检用的那个）进临时库
    let fx: DetailFixture
    do { fx = try DetailFixture.make() } catch {
        check("建假数据：\(error)", false)
        return false
    }
    defer { fx.cleanup() }
    let engine = fx.engine
    guard let input = engine.summaryInput(sessionId: fx.first) else {
        check("取输入包", false)
        return false
    }
    let package = SummaryPackageBuilder.build(input)
    check("输入包：假会话的 \(input.episodes.count) 轮都在（prompt 和最后一段回复），第一轮 prompt 和库里存的第一条一样",
          package.omittedEpisodes == 0 && input.episodes.count == package.totalEpisodes
            && input.episodes.first(where: { $0.prompt != nil })?.prompt == engine.sessionDigest(sessionId: fx.first)?.firstPrompt)

    // 调用：假的 claude
    func fake(_ b: String) -> URL? { try? writeFakeClaude(in: bin, behavior: b, log: log) }
    guard let okClaude = fake("ok"), let badClaude = fake("bad"), let longClaude = fake("long"), let hangClaude = fake("hang"),
          let failClaude = fake("fail"), let errClaude = fake("errjson"), let okExitClaude = fake("okexit"),
          let errListClaude = fake("errlist") else {
        check("写假的 claude", false)
        return false
    }
    let before = engine.summaries(sessionId: fx.first).count
    let result = SummaryRunner().run(claude: okClaude, input: package.text, workspace: workspace)
    let args = (try? String(contentsOf: log.appendingPathComponent("args.txt"), encoding: .utf8))?
        .split(separator: "\n", omittingEmptySubsequences: false).map(String.init) ?? []
    let cwd = (try? String(contentsOf: log.appendingPathComponent("cwd.txt"), encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let stdin = (try? String(contentsOf: log.appendingPathComponent("stdin.txt"), encoding: .utf8)) ?? ""
    let leftovers = (try? fm.contentsOfDirectory(atPath: workspace.path)) ?? ["?"]
    // 解析符号链接以后的路径（/var → /private/var）：假 claude 用 pwd -P 记的是这种写法。
    // 不用 resolvingSymlinksInPath：它会把 /private 去掉
    let realWorkspace: String = {
        guard let r = realpath(workspace.path, nil) else { return workspace.path }
        defer { free(r) }
        return String(cString: r)
    }()
    check("调用的参数：-p、Haiku 5.5、JSON 输出、--restricted、--tools \"\"、--strict-mcp-config、--no-session-persistence、--effort low，"
          + "没有 --settings；在摘要临时目录下固定的运行目录（正式版 run，别的 Bundle ID run-<Bundle ID>）里跑，输入从标准输入送；跑完运行目录删掉",
          Array(args.dropLast()) == SummaryRunner.arguments && !args.contains("--settings")
            && Array(args.suffix(3).prefix(2)) == ["--effort", "low"]
            && cwd.hasPrefix(realWorkspace + "/") && cwd.hasSuffix("/" + SummaryRunner.runDirectoryName)
            && stdin == package.text && leftovers.isEmpty)
    // 环境变量白名单（2026-11-08 用户定）：假的 claude 看到的变量只有白名单里的和 PWD（bash 自己加的 SHLVL、_ 除外）
    let childKeys = Set(((try? String(contentsOf: log.appendingPathComponent("env.txt"), encoding: .utf8)) ?? "")
        .split(separator: "\n").compactMap { $0.split(separator: "=", maxSplits: 1).first.map(String.init) })
        .subtracting(["SHLVL", "_", "OLDPWD"])
    let allowed = Set(SummaryRunner.inheritedEnvironment + ["PWD"])
    let parent = ["PATH": "/usr/bin:/bin", "HOME": "/Users/me", "LANG": "zh_CN.UTF-8", "CLAUDE_CONFIG_DIR": "/Users/me/.cc",
                  "CLAUDE_CODE_SESSION_ID": "s", "CLAUDE_CODE_EFFORT_LEVEL": "max", "CLAUDE_EFFORT": "max",
                  "CLAUDE_CODE_MESSAGING_SOCKET": "/tmp/x.sock", "ANTHROPIC_API_KEY": "k", "FOO": "bar", "HTTPS_PROXY": "http://p:1"]
    let child = SummaryRunner.childEnvironment(from: parent, runDirectory: "/tmp/run")
    check("环境变量用白名单：只传 PATH（补上 ~/.local/bin 等）、HOME、USER、LOGNAME、SHELL、TMPDIR、LANG、LC_ALL、LC_CTYPE、CLAUDE_CONFIG_DIR、"
          + "代理（HTTPS_PROXY 等），PWD 是运行目录；CLAUDE_CODE_*、CLAUDE_EFFORT、ANTHROPIC_*、别的都不传（假的 claude 实际看到 \(childKeys.count) 个）",
          !childKeys.isEmpty && childKeys.isSubset(of: allowed) && !childKeys.contains { $0.hasPrefix("CLAUDE_CODE") || $0.hasPrefix("ANTHROPIC") }
            && Set(child.keys) == ["PATH", "HOME", "LANG", "CLAUDE_CONFIG_DIR", "HTTPS_PROXY", "PWD"]
            && child["PATH"]?.hasPrefix("/usr/bin:/bin:") == true && child["PATH"]?.contains("/Users/me/.local/bin") == true
            && child["PWD"] == "/tmp/run" && child["CLAUDE_CONFIG_DIR"] == "/Users/me/.cc")
    var saved: GeneratedSummary?
    if case .success(let r) = result { saved = try? SummaryGenerator.save(r, sessionId: fx.first, engine: engine) }
    let stored = engine.summaries(sessionId: fx.first).last
    let expectedCost = summaryCost(["claude-haiku-5-5": TokenUsage(input: 3000, cacheRead: 1200, output: 80)])
    check("解析和存库：摘要、关键词存进库（标“推断”由界面加）；模型规范成 claude-haiku-5-5；金额按 App 的价格表从 usage 算"
          + "（\(stored?.cost.map { String(format: "$%.6f", $0) } ?? "—")），total_cost_usd 一起存着对照",
          saved != nil && stored?.text == "给示例程序加了导出功能，修好了报错的测试" && stored?.keywords == ["导出", "CSV", "测试"]
            && stored?.model == "claude-haiku-5-5" && stored?.cost == expectedCost && expectedCost != nil
            && stored?.reportedCost == 0.000512 && engine.summaries(sessionId: fx.first).count == before + 1
            && stored?.inputVersion == SummaryPackageBuilder.version)
    if let d = DetailLoader.load(engine: engine, target: .session(fx.first), scope: nil), let s = d.summaries.last {
        check("详情窗口 ⓪ 显示存进库的那段，下面一行写这次的花费（和库里的金额一样）",
              s.text == stored?.text && summaryCostLine(s).contains(summaryMoneyText(s.cost ?? -1)) && summaryCostLine(s).contains("Haiku 5.5")
                && summaryMoneyText(0.000352) == "$0.0004" && summaryMoneyText(0.5) == moneyText(0.5))
    } else {
        check("详情窗口 ⓪ 取不到摘要", false)
    }
    let history = HistoryLoader.load(engine: engine, tracker: CostTracker(engine: engine), range: .all)
    check("会话历史：这个会话所在的窗口那一行标“摘要 约 $X”（不并进金额），底部累计 1 次",
          history.days.flatMap(\.rows).first { $0.id == fx.windowID }.map { $0.summaryCount == 1 && $0.summaryCost == stored?.cost } == true
            && history.calls.summaries == 1)

    let bad = SummaryRunner().run(claude: badClaude, input: "x", workspace: workspace)
    let long = SummaryRunner().run(claude: longClaude, input: "x", workspace: workspace)
    let fail = SummaryRunner().run(claude: failClaude, input: "x", workspace: workspace)
    func failure(_ r: Result<SummaryResult, SummaryFailure>) -> SummaryFailure? { if case .failure(let f) = r { return f }; return nil }
    check("坏的回答不存、给出明确提示：不是 JSON（\(failure(bad)?.message ?? "—")）、摘要超过 120 字、claude 出错退出（退出码和 stderr）",
          failure(bad).map { if case .badOutput = $0 { return true }; return false } == true
            && failure(long).map { if case .badOutput(let w) = $0 { return w.contains("超过 120 字") }; return false } == true
            && failure(fail) == .exited(3, "boom") && engine.summaries(sessionId: fx.first).count == before + 1)
    // 回答不能用时提示里写上这次的花费（2026-11-08 加）：用量是 4,000 输入、200 输出 token，按价格表 $0.0005
    let billedLong = #"{"type":"result","is_error":false,"result":"{\"summary\": \""# + String(repeating: "长", count: 130)
        + #"\", \"keywords\": []}","total_cost_usd":0.0005,"usage":{"input_tokens":4000,"cache_creation_input_tokens":0,"#
        + #""cache_read_input_tokens":0,"output_tokens":200},"modelUsage":{"claude-haiku-5-5":{"inputTokens":4000,"outputTokens":200}}}"#
    let billed = failure(SummaryRunner.parse(Data(billedLong.utf8)))
    let unbilled = failure(SummaryRunner.parse(Data(#"{"type":"result","is_error":false,"result":"没有 JSON"}"#.utf8)))
    check("回答不能用时，提示里写上这次调用的花费（按价格表；没有用量时不写）：\(billed?.message ?? "—")",
          billed?.message.hasSuffix("摘要 130 字，超过 120 字（这次调用约 $0.0005）") == true
            && unbilled.map { if case .badOutput = $0 { return !$0.message.contains("这次调用") }; return false } == true)
    // 白名单正好是用户定的 16 个，父进程有就都传下去（合并前的两次评审指出：上面那项只查了没多传；期望值不能取自被测的数组本身，
    // 否则从数组里删掉几个也照样通过）
    let decided: Set<String> = ["PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "CLAUDE_CONFIG_DIR",
                                "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "no_proxy"]
    var everything: [String: String] = ["CLAUDE_CODE_SESSION_ID": "s", "FOO": "bar"]
    for k in decided { everything[k] = "v-\(k)" }
    let passed = SummaryRunner.childEnvironment(from: everything, runDirectory: "/tmp/run")
    check("白名单正好是用户定的 \(decided.count) 个变量，父进程有就都传下去（PATH 补上常见位置，加上 PWD），白名单以外的不传",
          Set(SummaryRunner.inheritedEnvironment) == decided && SummaryRunner.inheritedEnvironment.count == decided.count
            && Set(passed.keys) == decided.union(["PWD"])
            && decided.allSatisfy { k in k == "PATH" ? passed[k]?.hasPrefix("v-PATH:") == true : passed[k] == "v-\(k)" })
    // claude 报错（is_error）时写原因和花费；退出码不是 0 一律不算成功（合并前的两次评审指出）
    let errored = failure(SummaryRunner.parse(Data(#"{"type":"result","is_error":true,"result":"API Error: 529 Overloaded","usage":{"input_tokens":5000,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":200}}"#.utf8)))
    let exitedJSON = failure(SummaryRunner().run(claude: errClaude, input: "x", workspace: workspace))
    let listed = failure(SummaryRunner().run(claude: errListClaude, input: "x", workspace: workspace))
    let okButExited = failure(SummaryRunner().run(claude: okExitClaude, input: "x", workspace: workspace))
    check("claude 报错时提示原因和这次的花费（\(errored?.message ?? "—")；result 没字时用 errors）；"
          + "退出码不是 0 一律不算成功，结果合格也不存（\(okButExited?.message ?? "当成了成功")）",
          errored?.message == "claude 报错（没有存）：API Error: 529 Overloaded（这次调用约 $0.0006）"
            && exitedJSON?.message == "claude 报错（没有存）：API Error: 529 Overloaded（退出码 1，这次调用约 $0.0006）"
            && listed?.message == "claude 报错（没有存）：Tool execution failed（这次调用约 $0.0006）"
            && okButExited.map { f -> Bool in if case .claudeError = f { return f.message.contains("退出码 1") }; return false } == true)
    // 确认框的预计（2026-11-08 按真调用校准）：两次实测的输入包是 1,756、3,102 字
    func pkg(_ chars: Int) -> SummaryPackage {
        SummaryPackage(text: String(repeating: "字", count: chars), estimatedInputTokens: chars / 3, includedEpisodes: 1,
                       omittedEpisodes: 0, totalEpisodes: 1)
    }
    let e1 = summaryEstimate(pkg(1756)), e2 = summaryEstimate(pkg(3102))
    let fits = zip([e1.cost, e2.cost], SummaryEstimate.measuredCosts).allSatisfy { est, real in est.map { $0 >= real && $0 <= real * 1.5 } ?? false }
    func money(_ v: Double?) -> String { v.map { String(format: "$%.4f", $0) } ?? "—" }
    check("确认框的预计：输入 = claude 自己的提示 2,700 + 输入包每字 1 token，全按 1 小时缓存写入的价格；输出 2,300；"
          + "两个实测的输入包估 \(money(e1.cost))、\(money(e2.cost))，实测 \(money(SummaryEstimate.measuredCosts[0]))、"
          + "\(money(SummaryEstimate.measuredCosts[1]))（不低于实测，也不超过 1.5 倍）",
          e1.input == 4456 && e1.output == 2300 && abs((e1.cost ?? 0) - (4456 * 0.20 + 2300 * 0.50) / 1e6) < 1e-12 && fits)
    let t0 = Date()
    let hung = SummaryRunner().run(claude: hangClaude, input: "x", workspace: workspace, timeout: 1)
    let hungSeconds = Date().timeIntervalSince(t0)
    let runner = SummaryRunner()
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { runner.cancel() }
    let t1 = Date()
    let cancelled = runner.run(claude: hangClaude, input: "x", workspace: workspace, timeout: 20)
    let cancelSeconds = Date().timeIntervalSince(t1)
    check("超时（测试里设 1 秒）停掉 claude（\(String(format: "%.1f", hungSeconds)) 秒），取消也停掉（\(String(format: "%.1f", cancelSeconds)) 秒）；"
          + "都不存，临时目录都删掉",
          failure(hung) == .timedOut && hungSeconds < 5 && failure(cancelled) == .cancelled && cancelSeconds < 5
            && ((try? fm.contentsOfDirectory(atPath: workspace.path)) ?? ["?"]).isEmpty
            && engine.summaries(sessionId: fx.first).count == before + 1)
    if let s = stored { try? engine.deleteSummary(sessionId: s.sessionId, createdAt: s.createdAt) }
    check("可以删：删了以后库里没有这段", engine.summaries(sessionId: fx.first).count == before)
    try? fm.copyItem(at: okClaude, to: bin.appendingPathComponent("claude"))
    let found = SummaryRunner.findClaude(environment: ["PATH": bin.path + ":/usr/bin"])
    check("找 claude：PATH 里有就用 PATH 里的（找不到再看 ~/.local/bin 等几个常见位置）",
          found?.path == bin.appendingPathComponent("claude").path)

    // 排除：登记文件、引擎找会话文件
    let registry = root.appendingPathComponent("sessions")
    try? fm.createDirectory(at: registry, withIntermediateDirectories: true)
    let pid = ProcessInfo.processInfo.processIdentifier
    let started = Int64(Date().timeIntervalSince1970 * 1000)
    func entry(_ name: String, cwd: String, session: String, entrypoint: String) {
        let o: [String: Any] = ["pid": pid, "sessionId": session, "cwd": cwd, "startedAt": started, "status": "idle",
                                "kind": "interactive", "entrypoint": entrypoint]
        try? JSONSerialization.data(withJSONObject: o).write(to: registry.appendingPathComponent(name))
    }
    let summaryCwd = (SummaryWorkspace.paths.last ?? "") + "/0F6A2C"
    entry("a.json", cwd: summaryCwd, session: "s-summary", entrypoint: "sdk-cli")
    let liveSummary = SessionRegistry.read([registry]).map(\.sessionID)
    entry("a.json", cwd: "/Users/me/project", session: "s-normal", entrypoint: "sdk-cli")
    let liveNormal = SessionRegistry.read([registry]).map(\.sessionID)
    check("登记文件：工作目录在摘要临时目录下的不理（两种写法：\(SummaryWorkspace.paths.joined(separator: "、"))）；"
          + "entrypoint 是 sdk-cli、工作目录在别处的照常认",
          liveSummary.isEmpty && liveNormal == ["s-normal"] && SummaryWorkspace.paths.count == 2
            && SummaryWorkspace.paths.allSatisfy { SummaryWorkspace.contains(cwd: $0 + "/x") }
            && !SummaryWorkspace.contains(cwd: "/Users/me/ClaudeUsageBar-summary/x"))
    let projects = root.appendingPathComponent("projects")
    func transcript(_ dir: String, _ sid: String) {
        let t = FixtureTranscript(sessionId: sid, cwd: "/x", start: Date().timeIntervalSince1970 - 600)
        t.shape()
        let p = t.typed("摘要")
        let r = t.request(base: nil, keep: 0, tail: [p])
        _ = t.reply(blocks: [FixtureTranscript.text("好")], usage: FixtureTranscript.usage(input: 10, write5m: 100, output: 20), requestRef: r)
        let d = projects.appendingPathComponent(dir)
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        try? Data(t.text.utf8).write(to: d.appendingPathComponent("\(sid).jsonl"))
    }
    let prefixes = SummaryWorkspace.projectDirectoryPrefixes
    transcript(prefixes[0] + "AAAA", "00000000-0000-4000-8000-0000000005a1")
    transcript(prefixes[1] + "BBBB", "00000000-0000-4000-8000-0000000005a2")
    transcript("-Users-me-ClaudeUsageBar-summary-notes", "00000000-0000-4000-8000-0000000005a3")
    let dbDir = root.appendingPathComponent("db")
    if let made = try? makeCostEngine(roots: [projects], databaseURL: dbDir.appendingPathComponent("efficiency.sqlite"), foreground: true) {
        made.backfillSync()
        let ids = Set(made.sessions().map(\.sessionId))
        check("引擎找会话文件时跳过摘要临时目录对应的项目目录（两种写法都跳过；计费和会话统计都不计）；名字只是含 ClaudeUsageBar-summary 的照常读",
              ids == ["00000000-0000-4000-8000-0000000005a3"])
    } else {
        check("建引擎", false)
    }
    // 详情窗口里的流程（停顿点 4 的评审以后加的）：不确认就不调用；读会话时再点一次不理；读会话的时候换了对象不弹框；
    // 确认了才调用、存进库、重取。确认框和找 claude 换成假的（不弹框、不用真的 claude）
    func waitFor(_ done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(20)
        while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return done()
    }
    let controller = DetailWindowController(engine: engine, target: .session(fx.first), scope: nil, tab: .digest)
    controller.reload()
    let loaded = waitFor { controller.model.data != nil }
    var asked: [String] = []
    var answer = false
    controller.confirmSummary = { _, title in asked.append(title); return answer }
    controller.locateClaude = { okClaude }
    controller.summaryWorkspace = workspace
    let argsFile = log.appendingPathComponent("args.txt")
    try? fm.removeItem(at: argsFile)
    let count0 = engine.summaries(sessionId: fx.first).count
    controller.model.onGenerateSummary?()
    let preparing = controller.model.summaryPreparing
    controller.model.onGenerateSummary?()                // 读会话时又点一次：不理
    let declinedDone = waitFor { !controller.model.summaryPreparing }
    let declined = asked.count == 1 && !fm.fileExists(atPath: argsFile.path) && engine.summaries(sessionId: fx.first).count == count0
    controller.model.onGenerateSummary?()
    controller.model.data = nil                          // 读会话的时候换了对象
    let switchedDone = waitFor { !controller.model.summaryPreparing }
    let notAskedAfterSwitch = asked.count == 1 && !fm.fileExists(atPath: argsFile.path)
    controller.reload()
    let reloaded = waitFor { controller.model.data != nil }
    answer = true
    controller.model.onGenerateSummary?()
    let confirmedDone = waitFor {
        !controller.model.summaryPreparing && !controller.model.summaryRunning && engine.summaries(sessionId: fx.first).count == count0 + 1
    }
    let shown = waitFor { controller.model.data?.summaries.count == count0 + 1 }
    check("详情窗口里：不确认就不调用（假的 claude 没被启动、没存）；读会话时再点一次不理（只问了一次）；读会话的时候换了对象不弹框；"
          + "确认了才调用、存进库、⓪ 重取后看得到；确认框里写的是会话标题（“\(asked.first ?? "")”）",
          loaded && preparing && declinedDone && declined && switchedDone && notAskedAfterSwitch && reloaded && confirmedDone && shown
            && asked.count == 2 && asked.allSatisfy { $0 == "给示例程序加导出功能" } && fm.fileExists(atPath: argsFile.path)
            && controller.model.summaryError == nil)
    controller.window?.close()
    // 运行目录是固定的那一个（停顿点 4 的评审：随机目录的话 Claude Code 按目录记的东西每次多一条），跑完删掉；同一时间只跑一个
    let runDir = workspace.appendingPathComponent(SummaryRunner.runDirectoryName).path
    let cwdLogged = (try? String(contentsOf: log.appendingPathComponent("cwd.txt"), encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let blocker = SummaryRunner()
    DispatchQueue.global().async { _ = blocker.run(claude: hangClaude, input: "x", workspace: workspace, timeout: 20) }
    Thread.sleep(forTimeInterval: 0.3)
    let second = SummaryRunner().run(claude: okClaude, input: "x", workspace: workspace)
    blocker.cancel()
    let freed = waitFor { (try? fm.contentsOfDirectory(atPath: workspace.path))?.isEmpty == true }
    check("运行目录固定是 ClaudeUsageBar-summary/run（别的 Bundle ID 是 run-<Bundle ID>；不是每次一个随机目录），跑完删掉；同一时间只跑一个（第二个直接提示“已经有一个 claude 调用在跑”）",
          cwdLogged.hasSuffix("/" + SummaryRunner.runDirectoryName) && cwdLogged.hasPrefix(realWorkspace + "/")
            && failure(second) == .busy && freed && !fm.fileExists(atPath: runDir))
    print(ok ? "生成摘要全部通过" : "生成摘要有失败")
    return ok
}

// MARK: - --render：⓪ 摘要那一块的图

/// 详情窗口 ⓪：有摘要（下面一行这次的花费、删除、重新生成），宽、窄 × 浅、深；另有正在生成、出错两张（宽、浅色）。示例数据
@MainActor
func renderSummaryPreviews(to dir: URL) -> [String] {
    guard let fx = try? DetailFixture.make() else { return [] }
    defer { fx.cleanup() }
    let usage = ["claude-haiku-5-5": TokenUsage(input: 3120, cacheRead: 1180, output: 96)]
    try? fx.engine.saveSummary(GeneratedSummary(
        sessionId: fx.first, createdAt: Date(), model: "claude-haiku-5-5",
        text: "给示例程序加了导出功能：先看 Export.swift，再把导出改成 CSV；中途测试报错一次，按用户纠正把分隔符放进设置后完成。",
        keywords: ["导出", "CSV", "设置", "测试"], inputVersion: SummaryPackageBuilder.version, usageByModel: usage,
        weighted: fx.engine.configuration.weights.weighted(usage), cost: summaryCost(usage), reportedCost: 0.00041))
    guard let data = DetailLoader.load(engine: fx.engine, target: .session(fx.first), scope: nil) else { return [] }
    var written: [String] = []
    func model(running: Bool = false, error: String? = nil) -> DetailModel {
        let m = DetailModel(target: .session(fx.first), scope: nil, tab: .digest)
        m.data = data
        m.onGenerateSummary = {}
        m.summaryRunning = running
        m.summaryError = error
        return m
    }
    for (name, appearanceName) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
        guard let appearance = NSAppearance(named: appearanceName) else { continue }
        for (widthName, width) in [("wide", CGFloat(780)), ("narrow", CGFloat(480))] {
            let url = dir.appendingPathComponent("summary-digest-\(widthName)-\(name).png")
            saveSwiftUIPNG(DetailRootView(model: model(), scrolls: false), width: width, appearance: appearance, to: url)
            written.append(url.lastPathComponent)
        }
    }
    if let light = NSAppearance(named: .aqua) {
        for (file, m) in [("summary-running-wide-light", model(running: true)),
                          ("summary-error-wide-light", model(error: SummaryFailure.badOutput("摘要 131 字，超过 120 字").message))] {
            let url = dir.appendingPathComponent("\(file).png")
            saveSwiftUIPNG(DetailRootView(model: m, scrolls: false), width: 780, appearance: light, to: url)
            written.append(url.lastPathComponent)
        }
    }
    return written
}
