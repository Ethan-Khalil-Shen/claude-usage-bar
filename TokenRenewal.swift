import Foundation

// MARK: - 登录令牌自动续期（2026-12-17 用户要的，分支 auto-renew-token）
//
// 额度接口用的是 Claude Code 存在钥匙串里的登录令牌，8 小时过期。开着的 Claude Code 窗口（闲着也算）会在快过期时
// 自己续（2026-12-17 06:41 实测：唯一开着的窗口 5 个小时没发过请求，照样在过期前 78 秒续了）；一个窗口都没开时，
// 令牌过期以后额度就停住，原来要用户自己打开一次 claude。
//
// 做法（用户定）：App 不碰刷新令牌、不写钥匙串，让 Claude Code 自己续。Claude Code 续期时换掉刷新令牌，几个进程之间
// 靠它自己的锁（~/.claude 下的 .oauth_refresh.lock）和写回前的比对协调（2.1.350 的程序里查到的）；App 自己续会绕开
// 这些，撞上时刷新令牌可能作废、所有窗口都要重新 /login。
//
// 额度请求报“令牌过期”（到期时间已过，或者接口回 401）时，在后台依次试：
//   1. `claude auth status --json`：不调模型、不花额度。它会不会续期没有实测过（2026-12-17 的实测被开着的窗口抢先续了）；
//   2. 到期时间没变，再用 Haiku 发一句极短的话（`claude -p`，参数照摘要的 SummaryRunner：--restricted、不能用工具、
//      不连 MCP、不留会话记录、思考强度 low，再加一个极短的 --system-prompt）。Claude Code 发请求前会先续期；
//      请求本身花一点点额度（claude 报的金额记进续期记录）。不留会话记录，所以不算进菜单栏的金额（和摘要一样）。
//   不用 --bare：它不读钥匙串。
// 续上的标准：钥匙串里的到期时间变了，而且比现在晚 60 秒以上。
// 没续上：15 分钟后再试；连着 3 次没续上，改成 2 小时一次（比如已经退出登录，要用户 /login）。
// 只在正式版里做：测试副本、草稿不调 claude。每次的结果记在 Application Support/ClaudeUsageBar/token-renewal.log（只记时间、
// 哪一步、结果、花费，不记令牌和账号）。

/// 什么时候可以再试、算不算续上（纯函数，自检用）
enum TokenRenewalSchedule {
    static let retryGap: TimeInterval = 15 * 60
    static let longGap: TimeInterval = 2 * 3600
    static let longAfterFailures = 3

    /// 下一次最早什么时候试；nil = 现在就可以
    static func nextAllowed(lastAttempt: Date?, consecutiveFailures: Int) -> Date? {
        guard let lastAttempt else { return nil }
        return lastAttempt.addingTimeInterval(consecutiveFailures >= longAfterFailures ? longGap : retryGap)
    }

    /// 续上了：到期时间和之前不一样，而且比现在晚 60 秒以上
    static func isRenewed(before: Date?, after: Date?, now: Date) -> Bool {
        guard let after, after > now.addingTimeInterval(60) else { return false }
        return after != before
    }
}

/// 一次续期的结果
struct TokenRenewalOutcome: Sendable, Equatable {
    enum Step: String, Sendable { case authStatus = "claude auth status", ping = "Haiku 短调用" }
    /// 续上了的话，是哪一步之后续上的；没续上是 nil
    let renewedBy: Step?
    /// 跑了哪几步（记录用）
    let steps: [Step]
    /// 没续上的原因，或者某一步出错的说明
    let note: String?
    /// Haiku 那次调用 claude 报的花费（美元）；没调用或没报是 nil
    let pingCost: Double?
    let newExpiry: Date?

    var renewed: Bool { renewedBy != nil }
}

/// 续期的几步（真的跑 claude 的版本和自检用的假版本都照这个接口）
struct TokenRenewalSteps: Sendable {
    /// 现在钥匙串里令牌的到期时间
    var readExpiry: @Sendable () -> Date?
    /// 跑 claude auth status；返回出错说明，正常跑完是 nil
    var authStatus: @Sendable () -> String?
    /// 用 Haiku 发一句话；返回出错说明（正常是 nil）和 claude 报的花费
    var ping: @Sendable () -> (error: String?, cost: Double?)
    var now: @Sendable () -> Date = { Date() }
}

enum TokenRenewer {
    /// 依次试两步，每步之后看到期时间变没变。阻塞调用者的线程（在后台队列上调）
    static func run(_ steps: TokenRenewalSteps) -> TokenRenewalOutcome {
        let before = steps.readExpiry()
        var notes: [String] = []
        if let why = steps.authStatus() { notes.append("auth status：\(why)") }
        var after = steps.readExpiry()
        if TokenRenewalSchedule.isRenewed(before: before, after: after, now: steps.now()) {
            return TokenRenewalOutcome(renewedBy: .authStatus, steps: [.authStatus], note: notes.first, pingCost: nil, newExpiry: after)
        }
        let (pingError, cost) = steps.ping()
        if let pingError { notes.append("Haiku：\(pingError)") }
        after = steps.readExpiry()
        if TokenRenewalSchedule.isRenewed(before: before, after: after, now: steps.now()) {
            return TokenRenewalOutcome(renewedBy: .ping, steps: [.authStatus, .ping], note: notes.isEmpty ? nil : notes.joined(separator: "；"),
                                       pingCost: cost, newExpiry: after)
        }
        if notes.isEmpty { notes.append("两步都跑完了，令牌的到期时间没变") }
        return TokenRenewalOutcome(renewedBy: nil, steps: [.authStatus, .ping], note: notes.joined(separator: "；"),
                                   pingCost: cost, newExpiry: after)
    }

    // MARK: 真的跑 claude

    static let authStatusTimeout: TimeInterval = 60
    /// Haiku 那一步：摘要的参数，再加一个极短的系统提示（不加的话 claude 会带上它自己很长的系统提示）
    static let pingArguments = SummaryRunner.arguments + ["--system-prompt", "Reply with the single word: ok"]
    static let pingInput = "ok"
    static let pingTimeout: TimeInterval = 120

    static func realSteps(claude: URL) -> TokenRenewalSteps {
        TokenRenewalSteps(
            readExpiry: { readCredentials()?.expiresAt },
            authStatus: { runAuthStatus(claude: claude) },
            ping: { runPing(claude: claude) })
    }

    /// `claude auth status --json`：环境变量照摘要的白名单，在摘要的临时目录里跑（面板、计费都不理那里），输出不读
    /// （里面有账号），只看退出码
    static func runAuthStatus(claude: URL, workspace: URL = SummaryWorkspace.base,
                              timeout: TimeInterval = TokenRenewer.authStatusTimeout) -> String? {
        let fm = FileManager.default
        let dir = workspace
        do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) } catch {
            return "建不了临时目录：\(error.localizedDescription)"
        }
        let p = Process()
        p.executableURL = claude
        p.arguments = ["auth", "status", "--json"]
        p.currentDirectoryURL = dir
        p.environment = SummaryRunner.childEnvironment(from: ProcessInfo.processInfo.environment, runDirectory: dir.path)
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "没能启动：\(error.localizedDescription)" }
        let timedOut = TimeoutFlag()
        let timer = DispatchWorkItem {
            guard p.isRunning else { return }
            timedOut.set()
            p.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timer)
        p.waitUntilExit()
        timer.cancel()
        if timedOut.value { return "\(Int(timeout)) 秒没跑完，已经停掉" }
        // 没登录时退出码不是 0：照样往下走（Haiku 那一步会说清楚原因）
        return p.terminationStatus == 0 ? nil : "退出码 \(p.terminationStatus)"
    }

    /// Haiku 发一句话（SummaryRunner.runRaw：固定的运行目录、跑完删掉，同一时间只跑一个 claude）
    static func runPing(claude: URL, workspace: URL = SummaryWorkspace.base) -> (error: String?, cost: Double?) {
        let result = SummaryRunner().runRaw(claude: claude, input: pingInput, workspace: workspace, timeout: pingTimeout,
                                            arguments: pingArguments)
        switch result {
        case .success(let data):
            let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let cost = (o?["total_cost_usd"] as? NSNumber)?.doubleValue
            if o?["is_error"] as? Bool == true { return ("claude 报错：\((o?["result"] as? String)?.prefix(200) ?? "")", cost) }
            return (nil, cost)
        case .failure(let failure):
            return (pingFailureText(failure), nil)
        }
    }

    static func pingFailureText(_ f: SummaryFailure) -> String {
        switch f {
        case .claudeNotFound: return "找不到 claude 程序"
        case .launchFailed(let why): return "claude 没能启动：\(why)"
        case .timedOut: return "claude \(Int(pingTimeout)) 秒内没有回答，已经停掉"
        case .cancelled: return "已取消"
        case .exited(let code, let tail): return "claude 出错退出（\(code)）" + (tail.isEmpty ? "" : "：\(tail)")
        case .badOutput(let why): return "claude 的输出读不了：\(why)"
        case .claudeError(let why, _): return "claude 报错：\(why)"
        case .busy: return "摘要或评审正在调用 claude，这次没跑"
        }
    }
}

private final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}

// MARK: - 什么时候续、结果怎么显示（主线程）

@MainActor
final class TokenRenewalController {
    private(set) var isRunning = false
    private(set) var lastAttempt: Date?
    private(set) var consecutiveFailures = 0
    private(set) var lastOutcome: TokenRenewalOutcome?
    private(set) var lastFinished: Date?

    /// 只在正式版里做（测试副本、草稿不调 claude）
    let enabled: Bool
    private let makeSteps: () -> TokenRenewalSteps?
    private let logURL: URL?
    /// 续完（不管成没成）调一次：App 重新画菜单；续上了再立刻取一次额度
    var onFinish: ((TokenRenewalOutcome) -> Void)?

    init(enabled: Bool = Bundle.main.bundleIdentifier == AppIdentity.officialBundleID,
         makeSteps: @escaping () -> TokenRenewalSteps? = { SummaryRunner.findClaude().map(TokenRenewer.realSteps) },
         logURL: URL? = TokenRenewalController.defaultLogURL()) {
        self.enabled = enabled
        self.makeSteps = makeSteps
        self.logURL = logURL
    }

    nonisolated static func defaultLogURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ClaudeUsageBar", isDirectory: true)
            .appendingPathComponent("token-renewal.log")
    }

    /// 下一次最早什么时候试（菜单里写“几点再试”用）
    var nextAllowed: Date? { TokenRenewalSchedule.nextAllowed(lastAttempt: lastAttempt, consecutiveFailures: consecutiveFailures) }

    /// 额度请求报令牌过期时调：没在跑、过了间隔才开始。返回这次开始了没有
    @discardableResult
    func tokenExpired(now: Date = Date()) -> Bool {
        guard enabled, !isRunning else { return false }
        if let next = nextAllowed, now < next { return false }
        lastAttempt = now
        guard let steps = makeSteps() else {
            finish(TokenRenewalOutcome(renewedBy: nil, steps: [], note: "找不到 claude 程序", pingCost: nil, newExpiry: nil), now: now)
            return true
        }
        isRunning = true
        DispatchQueue.global(qos: .utility).async {
            let outcome = TokenRenewer.run(steps)
            Task { @MainActor in self.finish(outcome, now: Date()) }
        }
        return true
    }

    private func finish(_ outcome: TokenRenewalOutcome, now: Date) {
        isRunning = false
        lastOutcome = outcome
        lastFinished = now
        consecutiveFailures = outcome.renewed ? 0 : consecutiveFailures + 1
        appendLog(outcome, at: now)
        onFinish?(outcome)
    }

    /// 菜单、提示里令牌过期那一行的字
    func expiredText(now: Date = Date()) -> String {
        if !enabled { return UsageError.tokenExpired.message }
        if isRunning { return "登录令牌已过期，正在让 Claude Code 自动续期…" }
        if let outcome = lastOutcome, !outcome.renewed, let next = nextAllowed, next > now {
            return "登录令牌已过期，自动续期没成功（\(outcome.note ?? "原因不明")），\(shortClock(next)) 再试。"
                + "也可以在终端打开一次 claude。"
        }
        return "登录令牌已过期，马上让 Claude Code 自动续期。"
    }

    /// 一行一次：时间、结果、跑了哪几步、Haiku 的花费、说明。只记这些，不记令牌和账号
    static func logLine(_ o: TokenRenewalOutcome, at date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var parts = [f.string(from: date), o.renewed ? "续上了（\(o.renewedBy!.rawValue) 之后）" : "没续上"]
        parts.append("跑了：" + (o.steps.isEmpty ? "无" : o.steps.map(\.rawValue).joined(separator: "、")))
        if let cost = o.pingCost { parts.append(String(format: "Haiku 花费 $%.6f", cost)) }
        if let e = o.newExpiry { parts.append("新到期 " + f.string(from: e)) }
        if let note = o.note { parts.append(note.replacingOccurrences(of: "\n", with: " ")) }
        return parts.joined(separator: " | ") + "\n"
    }

    private func appendLog(_ o: TokenRenewalOutcome, at date: Date) {
        guard let logURL else { return }
        let data = Data(Self.logLine(o, at: date).utf8)
        let fm = FileManager.default
        try? fm.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let h = try? FileHandle(forWritingTo: logURL) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
        } else {
            try? data.write(to: logURL)
        }
    }
}

// MARK: - 自检「令牌自动续期」

/// 假的 claude：auth 子命令按 authExit 退出（hang 时睡 30 秒）；-p 时记参数、读标准输入、回一个结果 JSON
private func writeFakeRenewalClaude(in dir: URL, name: String, authExit: String, log: URL) throws -> URL {
    let auth = authExit == "hang" ? "sleep 30\nexit 0" : "exit \(authExit)"
    let script = """
        #!/bin/bash
        if [ "$1" = auth ]; then printf '%s\\n' "$@" > '\(log.path)/auth-args.txt'; \(auth); fi
        printf '%s\\n' "$@" > '\(log.path)/ping-args.txt'
        cat > '\(log.path)/ping-stdin.txt'
        echo '{"type":"result","is_error":false,"result":"ok","total_cost_usd":0.000321,"usage":{"input_tokens":20,"output_tokens":2}}'

        """
    let url = dir.appendingPathComponent(name)
    try Data(script.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
}

/// 到期时间的假钥匙串（几步之间改它，模拟 Claude Code 续了期）
private final class FakeExpiry: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date?
    private(set) var pingCalls = 0
    init(_ v: Date?) { value = v }
    func get() -> Date? { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: Date?) { lock.lock(); value = v; lock.unlock() }
    func countPing() { lock.lock(); pingCalls += 1; lock.unlock() }
}

@MainActor
func runTokenRenewalSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let expired = now.addingTimeInterval(-30), fresh = now.addingTimeInterval(8 * 3600)

    // 间隔和“续上了”的标准
    let s = TokenRenewalSchedule.self
    check("间隔：没试过时马上可以，没续上 15 分钟后再试，连着 3 次没续上改成 2 小时",
          s.nextAllowed(lastAttempt: nil, consecutiveFailures: 0) == nil
            && s.nextAllowed(lastAttempt: now, consecutiveFailures: 2) == now.addingTimeInterval(15 * 60)
            && s.nextAllowed(lastAttempt: now, consecutiveFailures: 3) == now.addingTimeInterval(2 * 3600))
    check("续上了：到期时间变了且晚于现在 60 秒以上；没变、已过期、只剩 60 秒内、读不到都不算",
          s.isRenewed(before: expired, after: fresh, now: now) && s.isRenewed(before: nil, after: fresh, now: now)
            && !s.isRenewed(before: fresh, after: fresh, now: now) && !s.isRenewed(before: expired, after: expired, now: now)
            && !s.isRenewed(before: expired, after: now.addingTimeInterval(59), now: now)
            && !s.isRenewed(before: expired, after: nil, now: now))

    // 两步的先后（假的几步）
    func steps(_ k: FakeExpiry, authRenews: Bool, pingRenews: Bool, authError: String? = nil) -> TokenRenewalSteps {
        TokenRenewalSteps(readExpiry: { k.get() },
                          authStatus: { if authRenews { k.set(fresh) }; return authError },
                          ping: { k.countPing(); if pingRenews { k.set(fresh) }; return (nil, 0.0004) },
                          now: { now })
    }
    let k1 = FakeExpiry(expired)
    let o1 = TokenRenewer.run(steps(k1, authRenews: true, pingRenews: true))
    check("auth status 续上了就不发 Haiku", o1.renewedBy == .authStatus && k1.pingCalls == 0 && o1.pingCost == nil)
    let k2 = FakeExpiry(expired)
    let o2 = TokenRenewer.run(steps(k2, authRenews: false, pingRenews: true, authError: "退出码 1"))
    check("auth status 没续上再发 Haiku；记下花费和 auth status 的出错",
          o2.renewedBy == .ping && k2.pingCalls == 1 && o2.pingCost == 0.0004 && o2.newExpiry == fresh
            && (o2.note ?? "").contains("退出码 1"))
    let k3 = FakeExpiry(expired)
    let o3 = TokenRenewer.run(steps(k3, authRenews: false, pingRenews: false))
    check("两步都没续上：不算续上，写明到期时间没变", !o3.renewed && o3.steps == [.authStatus, .ping]
            && (o3.note ?? "").contains("没变"))

    // Haiku 那一步的参数：照摘要的，加系统提示；不用 --bare（它不读钥匙串）
    let a = TokenRenewer.pingArguments
    check("Haiku 的参数：摘要那一组（Haiku、--restricted、不能用工具、不连 MCP、不留会话记录）加 --system-prompt，没有 --bare",
          Array(a.prefix(SummaryRunner.arguments.count)) == SummaryRunner.arguments
            && a.contains("claude-haiku-5-5") && a.contains("--no-session-persistence") && a.contains("--restricted")
            && a.contains("--system-prompt") && !a.contains("--bare"))

    // 真的跑：假的 claude
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("cub-renewal-test-\(UUID().uuidString)")
    let workspace = root.appendingPathComponent("ClaudeUsageBar-summary"), bin = root.appendingPathComponent("bin"),
        log = root.appendingPathComponent("log")
    do {
        for d in [workspace, bin, log] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
    } catch {
        check("建临时目录：\(error)", false)
        return false
    }
    defer { try? fm.removeItem(at: root) }
    guard let okClaude = try? writeFakeRenewalClaude(in: bin, name: "claude-ok", authExit: "0", log: log),
          let failClaude = try? writeFakeRenewalClaude(in: bin, name: "claude-fail", authExit: "3", log: log),
          let hangClaude = try? writeFakeRenewalClaude(in: bin, name: "claude-hang", authExit: "hang", log: log) else {
        check("写假的 claude", false)
        return false
    }
    func lines(_ f: String) -> [String] {
        // 空参数（--tools ""）也是一行：保留空行，只去掉结尾换行后的那一个
        var l = ((try? String(contentsOf: log.appendingPathComponent(f), encoding: .utf8)) ?? "")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if l.last == "" { l.removeLast() }
        return l
    }
    let authOK = TokenRenewer.runAuthStatus(claude: okClaude, workspace: workspace)
    check("claude auth status：参数是 auth status --json，退出码 0 不算出错", authOK == nil && lines("auth-args.txt") == ["auth", "status", "--json"])
    check("claude auth status：退出码不是 0 写明退出码", TokenRenewer.runAuthStatus(claude: failClaude, workspace: workspace) == "退出码 3")
    let started = Date()
    let hung = TokenRenewer.runAuthStatus(claude: hangClaude, workspace: workspace, timeout: 1)
    check("claude auth status：超时停掉", hung == "1 秒没跑完，已经停掉" && Date().timeIntervalSince(started) < 10)
    let ping = TokenRenewer.runPing(claude: okClaude, workspace: workspace)
    check("Haiku 短调用：参数照 pingArguments、输入是 ok、读出 claude 报的花费",
          ping.error == nil && ping.cost == 0.000321 && lines("ping-args.txt") == TokenRenewer.pingArguments
            && lines("ping-stdin.txt") == ["ok"])

    // 主线程的控制：只在正式版里做、一次一个、过了间隔才再试、记录、提示的字
    let logURL = root.appendingPathComponent("token-renewal.log")
    let off = TokenRenewalController(enabled: false, makeSteps: { nil }, logURL: logURL)
    check("测试副本、草稿不续期，提示照原来的", !off.tokenExpired(now: now) && off.expiredText(now: now) == UsageError.tokenExpired.message)
    let k4 = FakeExpiry(expired)
    let on = TokenRenewalController(enabled: true, makeSteps: { steps(k4, authRenews: false, pingRenews: false) }, logURL: logURL)
    var finished: [TokenRenewalOutcome] = []
    on.onFinish = { finished.append($0) }
    let first = on.tokenExpired(now: now)
    let whileRunning = on.isRunning ? on.expiredText(now: now) : ""
    let second = on.tokenExpired(now: now)
    let deadline = Date().addingTimeInterval(5)
    while finished.isEmpty && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    check("开始一次；跑着的时候不再开始，提示写正在续期", first && !second && whileRunning.contains("正在"))
    check("没续上：15 分钟内不再试，提示写原因和几点再试",
          finished.count == 1 && !on.tokenExpired(now: now.addingTimeInterval(14 * 60))
            && on.expiredText(now: now).contains("没成功") && on.expiredText(now: now).contains(shortClock(now.addingTimeInterval(15 * 60))))
    let logText = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
    check("记录：一行一次，写结果和跑了哪几步", logText.split(separator: "\n").count == 1 && logText.contains("没续上")
            && logText.contains("claude auth status、Haiku 短调用"))
    let line = TokenRenewalController.logLine(o2, at: now)
    check("记录：续上的写是哪一步之后、Haiku 的花费、新到期时间", line.contains("续上了（Haiku 短调用 之后）")
            && line.contains("$0.000400") && line.contains("新到期"))
    return ok
}
