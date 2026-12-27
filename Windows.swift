// Windows.swift：找出正在运行的 Claude Code 窗口（每个 claude 进程算一个窗口），记住每个窗口先后用过哪些会话，
// 算出每个窗口从打开到现在花了多少。窗口用量面板（Panel.swift）和 --dump-windows 用。
//
// 数据来源（只读）：
//   ~/.claude/sessions/<进程号>.json —— Claude Code 自己给每个运行中的 claude 进程写的登记文件：
//   会话 ID、工作目录、开始时间、状态（busy / idle …）。进程退出时文件被删掉；
//   /clear、/resume 换会话时，文件里的会话 ID 跟着更新。
//   进程号 → 终端设备（ttys002）、进程开始时间用 sysctl 查。
// 应用自己只写一个小文件：~/Library/Application Support/ClaudeUsageBar/windows.json，
// 记着每个窗口用过的会话和关闭时间，应用重启后接着累计；关掉的窗口第二天清掉。
// 正式版以外的 Bundle ID（测试副本、没打包的）写自己的 windows.<Bundle ID>.json，不写正式版的（WindowStore.appFileURL）。

import AppKit
import Darwin
import TokenEfficiencyCore

// MARK: - 进程信息

struct ProcessFacts {
    let startTime: Date
    let parent: Int32
    let tty: String?        // "ttys002"；没有终端时为 nil
}

/// 进程开始时间、父进程；withTTY 时再查终端名（devname 要扫 /dev，慢，只在新窗口出现时查一次）
func processFacts(_ pid: Int32, withTTY: Bool = false) -> ProcessFacts? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0,
          size >= MemoryLayout<kinfo_proc>.stride else { return nil }
    let started = info.kp_proc.p_un.__p_starttime
    let startTime = Date(timeIntervalSince1970: TimeInterval(started.tv_sec) + TimeInterval(started.tv_usec) / 1_000_000)
    var tty: String?
    let device = info.kp_eproc.e_tdev
    if withTTY, device != -1, let name = devname(device, mode_t(S_IFCHR)) {
        let text = String(cString: name)
        if !text.isEmpty && text != "??" { tty = text }
    }
    return ProcessFacts(startTime: startTime, parent: info.kp_eproc.e_ppid, tty: tty)
}

// MARK: - Claude Code 的登记文件

/// 登记文件里的一条：一个正在运行的 claude 进程
struct LiveSession: Sendable {
    let pid: Int32
    let sessionID: String
    let startedAt: Date
    let startedMillis: Int64
    let cwd: String
    let status: String?             // busy / idle / shell …
    let waitingFor: String?         // 在等用户操作时才有
    let statusSince: Date?
    let name: String?
    let nameSource: String?         // derived = 按目录自动起的名字
    let kind: String?
    let entrypoint: String?

    var windowID: String { "\(pid)-\(startedMillis)" }
}

enum SessionRegistry {
    static func defaultDirs() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var dirs: [URL] = []
        if let custom = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !custom.isEmpty {
            for part in custom.split(separator: ",") {
                let path = part.trimmingCharacters(in: .whitespaces)
                if !path.isEmpty { dirs.append(URL(fileURLWithPath: path).appendingPathComponent("sessions")) }
            }
        }
        dirs.append(home.appendingPathComponent(".claude/sessions"))
        var seen = Set<String>()
        return dirs.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    /// 正在运行的会话。进程已经退出、进程号被别的程序复用、预热的备用进程都不算。
    /// Claude Code 是原地改写这个文件的，偶尔会读到写了一半的内容：那一条这次跳过，窗口不会因此算作关闭（见 isGone）。
    /// 工作目录在“生成摘要”的临时目录下的不算（App 自己调的 claude -p，history-ui 第 7 步）：面板不显示，也不记成窗口
    static func read(_ dirs: [URL], excluding isExcluded: (String) -> Bool = SummaryWorkspace.contains(cwd:)) -> [LiveSession] {
        var byPID: [Int32: LiveSession] = [:]
        for dir in dirs {
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                                            options: [.skipsHiddenFiles]) else { continue }
            for url in files where url.pathExtension == "json" {
                guard let data = try? Data(contentsOf: url), data.count < 1 << 20,
                      let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let pid = (o["pid"] as? NSNumber)?.int32Value, pid > 0,
                      let session = o["sessionId"] as? String, !session.isEmpty,
                      let started = (o["startedAt"] as? NSNumber)?.doubleValue,
                      o["spare"] as? Bool != true else { continue }
                let startedAt = Date(timeIntervalSince1970: started / 1000)
                // 进程号被复用的话，那个新进程一定晚于这条登记启动
                guard let facts = processFacts(pid), facts.startTime <= startedAt.addingTimeInterval(60) else { continue }
                func text(_ key: String) -> String? { (o[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
                let since = (o["statusUpdatedAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
                let live = LiveSession(pid: pid, sessionID: session, startedAt: startedAt, startedMillis: Int64(started),
                                       cwd: text("cwd") ?? "", status: text("status"), waitingFor: text("waitingFor"),
                                       statusSince: since, name: text("name"), nameSource: text("nameSource"),
                                       kind: text("kind"), entrypoint: text("entrypoint"))
                if isExcluded(live.cwd) { continue }
                if let existing = byPID[pid], existing.startedMillis > live.startedMillis { continue }
                byPID[pid] = live
            }
        }
        return Array(byPID.values)
    }

    /// 窗口确实关了：进程不在了（或进程号已被复用），或者登记文件已经删掉
    static func isGone(pid: Int32, startedAt: Date, dirs: [URL]) -> Bool {
        guard let facts = processFacts(pid), facts.startTime <= startedAt.addingTimeInterval(60) else { return true }
        return !dirs.contains { FileManager.default.fileExists(atPath: $0.appendingPathComponent("\(pid).json").path) }
    }
}

// MARK: - 窗口记录

/// 一个窗口（一个 claude 进程）
struct TrackedWindow: Codable, Sendable {
    let id: String                  // 进程号-登记时间（毫秒）
    let pid: Int32
    let startedAt: Date
    var sessions: [String]          // 先后用过的会话，最后一个是当前的
    var cwd: String
    var tty: String?
    var kind: String?
    var entrypoint: String?
    var name: String?
    var nameSource: String?
    var lastSeenAt: Date
    var endedAt: Date?
    /// 关掉时 App 开着、亲眼看到的（true）；App 没开着时关掉的（false，`endedAt` 是最后一次看到的时间）。2026-10-31 起才记，之前的为 nil
    var closeObserved: Bool? = nil

    var query: WindowQuery { WindowQuery(id: id, sessions: sessions, start: startedAt, end: endedAt) }
}

/// 记住每个窗口用过的会话、什么时候关的。只在 WindowMonitor 的队列上用
final class WindowStore {
    private(set) var windows: [String: TrackedWindow] = [:]
    private(set) var live: [String: LiveSession] = [:]      // 窗口 ID → 最近一次读到的登记信息
    private let fileURL: URL?
    private let readOnly: Bool
    private var dirty = false
    private var lastSave = Date.distantPast

    /// 正式版的那份。只读的命令行（--dump-windows、--dump-history 等）读它
    static func defaultFileURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ClaudeUsageBar/windows.json")
    }

    /// App 自己读写的那份（2026-11-10 验收 中-2）。正式版就是 windows.json。正式版以外的 Bundle ID（测试副本 .test、
    /// 没打包的）用 windows.<Bundle ID>.json，绝不写正式版的：原来副本写了正式版的 windows.json，
    /// 副本运行期间关掉的窗口只记进了它自己的临时库，正式版重新打开后看 windows.json 没变化，真实库里就一直“进行中”。
    /// 自己那份还没有时，从正式版的那份拷一份当起点（只读正式版的），副本的起点和正式版一样。
    static func appFileURL(bundleID: String? = Bundle.main.bundleIdentifier,
                           supportDirectory: URL? = FileManager.default.urls(for: .applicationSupportDirectory,
                                                                             in: .userDomainMask).first) -> URL? {
        guard let dir = supportDirectory?.appendingPathComponent("ClaudeUsageBar", isDirectory: true) else { return nil }
        let official = dir.appendingPathComponent("windows.json")
        if bundleID == AppIdentity.officialBundleID { return official }
        let own = dir.appendingPathComponent("windows.\(bundleID ?? "unbundled").json")
        let fm = FileManager.default
        if !fm.fileExists(atPath: own.path), fm.fileExists(atPath: official.path) {
            try? fm.copyItem(at: official, to: own)
        }
        return own
    }

    /// 自检里关掉“读不出来”那行日志（免得插进抓下来的自检输出）
    nonisolated(unsafe) static var logsUnreadable = true

    init(fileURL: URL?, readOnly: Bool = false) {
        self.fileURL = fileURL
        self.readOnly = readOnly
        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: fileURL), let list = try? decoder.decode([TrackedWindow].self, from: data) else {
            // 读不了、解不开（坏了，或者是更新的版本写的）：可写时把原文件改名留着、记一行日志，不让下次保存直接盖掉
            // （2026-11-10 验收 轻-12：原来当成空的，下次保存就把原文件覆盖了）。只读时不动文件。
            let kept = Self.keepUnreadable(fileURL, readOnly: readOnly)
            if Self.logsUnreadable {
                NSLog("ClaudeUsageBar：读不出 %@，当成没有窗口记录%@", fileURL.path, kept.map { "；原文件改名留着：\($0.lastPathComponent)" } ?? "")
            }
            return
        }
        for w in list { windows[w.id] = w }
    }

    /// 读不出来的 windows.json 改名成 <原名>.bad-<时间>（同一秒里已经有了就加 -2、-3…），返回改成的名字（只读、改名失败时 nil）
    static func keepUnreadable(_ fileURL: URL, readOnly: Bool, now: Date = Date()) -> URL? {
        guard !readOnly else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let base = fileURL.lastPathComponent + ".bad-" + f.string(from: now)
        let dir = fileURL.deletingLastPathComponent()
        for n in 1...20 {
            let kept = dir.appendingPathComponent(n == 1 ? base : base + "-\(n)")
            if FileManager.default.fileExists(atPath: kept.path) { continue }
            return (try? FileManager.default.moveItem(at: fileURL, to: kept)) != nil ? kept : nil
        }
        return nil
    }

    /// 返回这次有变化的窗口（新窗口、换会话、改名或换目录、关掉、关了又出现），会话历史拿去写库；平时没有变化时是空的。
    @discardableResult
    func update(with sessions: [LiveSession], registryDirs: [URL], now: Date) -> [TrackedWindow] {
        var seen = Set<String>()
        var changed = Set<String>()
        for s in sessions {
            let id = s.windowID
            seen.insert(id)
            live[id] = s
            guard var w = windows[id] else {
                windows[id] = TrackedWindow(id: id, pid: s.pid, startedAt: s.startedAt, sessions: [s.sessionID],
                                            cwd: s.cwd, tty: processFacts(s.pid, withTTY: true)?.tty,
                                            kind: s.kind, entrypoint: s.entrypoint,
                                            name: s.name, nameSource: s.nameSource, lastSeenAt: now, endedAt: nil)
                dirty = true
                changed.insert(id)
                continue
            }
            if w.sessions.last != s.sessionID {
                w.sessions.removeAll { $0 == s.sessionID }      // /resume 回到这个窗口之前用过的会话：挪到最后
                w.sessions.append(s.sessionID)
                dirty = true
                changed.insert(id)
            }
            if w.cwd != s.cwd || w.name != s.name || w.nameSource != s.nameSource || w.endedAt != nil {
                w.cwd = s.cwd
                w.name = s.name
                w.nameSource = s.nameSource
                w.endedAt = nil
                w.closeObserved = nil
                dirty = true
                changed.insert(id)
            }
            w.lastSeenAt = now
            windows[id] = w
        }
        for (id, w) in windows where w.endedAt == nil && !seen.contains(id) {
            guard SessionRegistry.isGone(pid: w.pid, startedAt: w.startedAt, dirs: registryDirs) else { continue }
            var ended = w
            ended.endedAt = live[id] != nil ? now : w.lastSeenAt     // 应用没开着时关掉的：按最后一次看到的时间
            ended.closeObserved = live[id] != nil
            windows[id] = ended
            live[id] = nil
            dirty = true
            changed.insert(id)
        }
        // 先取出有变化的窗口再清过期的：App 没开着时、前一天就关掉的窗口，下面这步会马上清掉，但它的关闭也要交给会话历史
        let result = changed.sorted().compactMap { windows[$0] }
        // 关掉的窗口只留到当天结束
        let today = Calendar.current.startOfDay(for: now)
        for (id, w) in windows where w.endedAt.map({ $0 < today }) ?? false {
            windows[id] = nil
            dirty = true
        }
        save(now: now)
        return result
    }

    private func save(now: Date) {
        guard !readOnly, let fileURL,
              dirty || (!live.isEmpty && now.timeIntervalSince(lastSave) > 60) else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(windows.values.sorted { $0.startedAt < $1.startedAt }) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
        dirty = false
        lastSave = now
    }
}

// MARK: - 会话历史：有变化时交给引擎写库（2026-10-31，计划第 2 步）

/// 窗口有变化（新窗口、换会话、改名、关掉）时，把它的现状交给引擎写库；平时没有变化就什么都不做（引擎在自己的读取队列上异步写）。
/// - 只排除一种：工作目录在“生成摘要”的临时目录下的（计划第三节第 5 条）。kind、entrypoint 不作条件，`claude -p`、SDK 调用照常记。
/// - 隐藏开关 `defaults write local.claude-usage-bar sessionHistoryEnabled -bool false` 关掉就不记（默认开）。
struct WindowHistoryRecorder {
    static let enabledDefaultsKey = "sessionHistoryEnabled"
    /// “生成摘要”在这个临时目录下跑（`<App 的临时目录>/ClaudeUsageBar-summary/run/`，第 7 步；原来每次一个随机目录，停顿点 4 的评审以后固定成 run；正式版以外的 Bundle ID 是 run-<Bundle ID>/，2026-11-10）
    static let summaryDirectoryName = "ClaudeUsageBar-summary"

    let engine: TokenEfficiencyEngine
    var isEnabled: () -> Bool = { UserDefaults.standard.object(forKey: WindowHistoryRecorder.enabledDefaultsKey) as? Bool ?? true }
    var excludedPrefixes: [String] = WindowHistoryRecorder.summaryPrefixes()
    /// 自检用：每次真的交给引擎写库时调用（参数是这次交的窗口）。
    var didRecord: (([WindowRecord]) -> Void)? = nil

    /// 摘要临时目录的路径：原样一份，再加 /var ↔ /private/var 的另一种写法（登记文件里的 cwd 可能是解析过符号链接的）。
    static func summaryPrefixes(temporaryDirectory: String = NSTemporaryDirectory()) -> [String] {
        let base = (temporaryDirectory as NSString).appendingPathComponent(summaryDirectoryName)
        var out = [base]
        if base.hasPrefix("/private/") { out.append(String(base.dropFirst("/private".count))) }
        else if base.hasPrefix("/var/") || base.hasPrefix("/tmp/") { out.append("/private" + base) }
        return out
    }

    /// 按整段路径前缀比（不比目录名里的几个字，免得误伤你自己叫 ClaudeUsageBar-summary 的文件夹）。
    func isExcluded(_ cwd: String) -> Bool {
        excludedPrefixes.contains { cwd == $0 || cwd.hasPrefix($0 + "/") }
    }

    func record(_ windows: [TrackedWindow], now: Date) {
        guard isEnabled() else { return }
        let records = windows.filter { !isExcluded($0.cwd) }.map(Self.record(for:))
        guard !records.isEmpty else { return }
        engine.recordWindows(records, at: now)
        didRecord?(records)
    }

    /// windows.json 里已有的窗口（第一次启动新版本时，标“导入”）。引擎只导入一次。
    func importOnce(_ windows: [TrackedWindow]) {
        guard isEnabled() else { return }
        _ = try? engine.importWindowsOnce(windows.filter { !isExcluded($0.cwd) }.map(Self.record(for:)))
    }

    static func record(for w: TrackedWindow) -> WindowRecord {
        WindowRecord(id: w.id, pid: Int(w.pid), openedAt: w.startedAt, closedAt: w.endedAt, closeObserved: w.closeObserved ?? false,
                     lastSeenAt: w.lastSeenAt, cwd: w.cwd, tty: w.tty, name: w.name, nameSource: w.nameSource, kind: w.kind,
                     entrypoint: w.entrypoint, sessions: w.sessions)
    }
}

// MARK: - 一次刷新的结果

struct WindowRow: Sendable {
    let window: TrackedWindow
    let live: LiveSession?
    let stats: WindowStats

    var isOpen: Bool { window.endedAt == nil }

    /// 卡片标题：自己起的名字 > Claude Code 自动起的标题 > 文件夹名
    var title: String {
        if let name = window.name, window.nameSource == nil || window.nameSource == "hook" { return name }
        if let title = stats.title { return title }
        if let name = window.name, window.nameSource == "auto" { return name }
        return folder
    }

    /// 工作目录的最后一级；主目录显示 ~
    var folder: String {
        guard !window.cwd.isEmpty else { return "Claude Code" }
        let short = (window.cwd as NSString).abbreviatingWithTildeInPath
        return short == "~" ? "~" : (short as NSString).lastPathComponent
    }
}

struct WindowSnapshot: Sendable {
    var open: [WindowRow]           // 正在运行，按打开先后
    var closed: [WindowRow]         // 今天关掉的（有过回复的），最近关的在前
    var computedAt: Date
    /// 开着的、今天关掉的两组各自的合计，按回复去重、直接按回复算（2026-11-06 用户定：任何合计都不按窗口金额相加）。
    /// 没算的（预览图、自检的假数据）按卡片加
    var replyTotals: (open: Double, closed: Double)? = nil
    /// 每个窗口的用量算了没有（2026-11-06）：引擎还没回填完时是 false，卡片上的金额显示“读取中…”，不显示 0
    var costsReady = true

    var openTotal: Double { replyTotals?.open ?? open.reduce(0) { $0 + $1.stats.total } }
    var closedTotal: Double { replyTotals?.closed ?? closed.reduce(0) { $0 + $1.stats.total } }
    /// 小曲线的满格：所有开着的窗口里一分钟花得最多的那一格（至少 $0.05），几张卡片之间可以直接比
    var sparkScale: Double { max(0.05, open.flatMap(\.stats.perMinute).max() ?? 0) }
}

// MARK: - 刷新

final class WindowMonitor: @unchecked Sendable {
    let tracker: CostTracker
    let registryDirs: [URL]
    private let store: WindowStore
    private let queue = DispatchQueue(label: "local.claude-usage-bar.windows", qos: .utility)
    /// 会话历史（2026-10-31）：有变化时交给引擎写库。只有 App 本身传；命令行、自检里的窗口统计不传。
    private let history: WindowHistoryRecorder?
    private var historyImported = false

    init(tracker: CostTracker, registryDirs: [URL] = SessionRegistry.defaultDirs(), store: WindowStore,
         history: WindowHistoryRecorder? = nil) {
        self.tracker = tracker
        self.registryDirs = registryDirs
        self.store = store
        self.history = history
    }

    /// 读登记文件、更新窗口列表；withStats 时再算每个窗口的用量。completion 在后台线程调用
    func refresh(withStats: Bool, completion: @escaping @Sendable (WindowSnapshot) -> Void) {
        queue.async { completion(self.update(withStats: withStats, now: Date())) }
    }

    func refreshNow(now: Date = Date()) -> WindowSnapshot {
        queue.sync { update(withStats: true, now: now) }
    }

    private func update(withStats: Bool, now: Date) -> WindowSnapshot {
        // 第一次（开关开着时）：先把 windows.json 里已有的窗口导入会话历史（只导入一次，引擎记着），再处理这次的变化
        if let history, !historyImported, history.isEnabled() {
            history.importOnce(Array(store.windows.values))
            historyImported = true
        }
        let changed = store.update(with: SessionRegistry.read(registryDirs), registryDirs: registryDirs, now: now)
        if let history, !changed.isEmpty { history.record(changed, now: now) }
        let windows = Array(store.windows.values)
        // 两组合计（开着的、关掉的）和每个窗口的统计一起算：分配回复要看全部窗口。
        // 现在不能算（引擎还没回填完，2026-11-06）就都不算，卡片显示“读取中…”
        let costsReady = tracker.canCompute
        let groups = [windows.filter { $0.endedAt == nil }.map(\.id), windows.filter { $0.endedAt != nil }.map(\.id)]
        let computed = withStats && costsReady
            ? tracker.windowStatsWithTotals(windows.map(\.query), groups: groups, now: now) : nil
        let stats = computed?.stats ?? [:]
        var open: [WindowRow] = [], closed: [WindowRow] = []
        for w in windows {
            let row = WindowRow(window: w, live: w.endedAt == nil ? store.live[w.id] : nil, stats: stats[w.id] ?? WindowStats())
            if w.endedAt == nil {
                open.append(row)
            } else if row.stats.replies > 0 || row.stats.background > 0 {
                closed.append(row)
            }
        }
        open.sort { $0.window.startedAt < $1.window.startedAt }
        closed.sort { ($0.window.endedAt ?? now) > ($1.window.endedAt ?? now) }
        return WindowSnapshot(open: open, closed: closed, computedAt: now,
                              replyTotals: computed.map { (open: $0.totals[0], closed: $0.totals[1]) }, costsReady: costsReady)
    }
}

// MARK: - 状态

enum WindowStatusKind { case working, waiting, shell, idle, other }

struct WindowStatus {
    let kind: WindowStatusKind
    let text: String
}

/// 12 分钟 / 3 小时 / 2 天
func compactDuration(_ seconds: TimeInterval) -> String {
    let minutes = Int(seconds / 60)
    if minutes < 60 { return "\(max(1, minutes)) 分钟" }
    if minutes < 1440 { return "\(minutes / 60) 小时" }
    return "\(minutes / 1440) 天"
}

func windowStatus(_ live: LiveSession?, now: Date) -> WindowStatus? {
    guard let live else { return nil }
    var since = ""
    if let start = live.statusSince, now.timeIntervalSince(start) >= 60 {
        since = " " + compactDuration(now.timeIntervalSince(start))
    }
    if live.waitingFor != nil { return WindowStatus(kind: .waiting, text: "等你操作" + since) }
    switch live.status {
    case "busy": return WindowStatus(kind: .working, text: "工作中" + since)
    case "idle": return WindowStatus(kind: .idle, text: "空闲" + since)
    case "shell": return WindowStatus(kind: .shell, text: "运行命令" + since)
    case let other?: return WindowStatus(kind: .other, text: other)
    case nil: return nil
    }
}

// MARK: - 点卡片切到对应终端

enum TerminalFocus {
    /// Terminal.app：按 tty 找到那个标签页，切到最前。其他终端 App：只把 App 切到前面。
    /// AppleScript 交给 osascript 在后台跑，不卡界面；第一次会弹系统权限「允许控制终端」。
    @MainActor
    static func focus(pid: Int32, tty: String?) {
        var current = pid
        var app: NSRunningApplication?
        for _ in 0..<16 {
            guard let facts = processFacts(current), facts.parent > 1 else { break }
            current = facts.parent
            if let candidate = NSRunningApplication(processIdentifier: current), candidate.bundleIdentifier != nil {
                app = candidate
                break
            }
        }
        let terminalRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Terminal").isEmpty
        if let tty, tty.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }), terminalRunning,
           app == nil || app?.bundleIdentifier == "com.apple.Terminal" {
            runAppleScript("""
                tell application "Terminal"
                    repeat with w in windows
                        repeat with t in tabs of w
                            if tty of t is "/dev/\(tty)" then
                                if miniaturized of w then set miniaturized of w to false
                                set selected tab of w to t
                                set index of w to 1
                                activate
                                return
                            end if
                        end repeat
                    end repeat
                    activate
                end tell
                """)
        } else {
            app?.activate(options: [])
        }
    }

    private static func runAppleScript(_ source: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }
}

// MARK: - 文字

/// 按显示宽度补空格（中文算两格），命令行表格用
func padded(_ text: String, _ width: Int) -> String {
    let w = text.unicodeScalars.reduce(0) { $0 + ($1.value > 0x2E80 ? 2 : 1) }
    return text + String(repeating: " ", count: max(1, width - w))
}

/// 悬停时显示的完整信息（卡片和「今天已关闭」共用）
/// 在提示里怎么称呼一个窗口：终端 + 标题
func windowShortLabel(_ row: WindowRow) -> String {
    (row.window.tty.map { "\($0) · " } ?? "") + row.title
}

/// others：面板上其他窗口（窗口 ID → 那一行），提示里说“和哪个窗口共用会话”时用。
/// costNote：金额还没算好时的说明（“读取中…”之类，2026-11-06）；有它就不列花费和 tokens（这时都是 0，不是真的数）
func windowTooltip(_ row: WindowRow, now: Date, clickable: Bool, others: [String: WindowRow] = [:],
                   costNote: String? = nil) -> String {
    let w = row.window, s = row.stats
    var lines = [row.title]
    if !w.cwd.isEmpty { lines.append((w.cwd as NSString).abbreviatingWithTildeInPath) }
    var opened = "\(dayDateText(w.startedAt, format: "M/d HH:mm")) 打开"
    if let ended = w.endedAt {
        opened += " · \(shortClock(ended)) 关闭（开了 \(durationText(ended.timeIntervalSince(w.startedAt)))）"
    } else {
        opened += "（已 \(durationText(now.timeIntervalSince(w.startedAt)))）"
    }
    lines.append((w.tty.map { "终端 \($0) · " } ?? "") + opened)
    if let current = w.sessions.last {
        lines.append("会话 \(current.prefix(8))" + (w.sessions.count > 1 ? "（这个窗口用过 \(w.sessions.count) 个会话，都算在内）" : ""))
    }
    lines.append("")
    if let costNote {
        lines.append(costNote)
        if clickable { lines.append("点击切到这个终端") }
        return lines.joined(separator: "\n")
    }
    lines.append("花费 \(moneyText(s.total))：输出 \(moneyText(s.cost.output)) · 缓存写入 \(moneyText(s.cost.cacheWrite))"
                 + " · 缓存读取 \(moneyText(s.cost.cacheRead)) · 输入 \(moneyText(s.cost.input))")
    // 跨天（2026-11-06）：窗口金额是从打开到现在（关掉的是开着的那段）的合计，按天拆开
    if s.spanDays > 1 {
        let days = s.dayTotals.filter { $0.value > 0 }.sorted { $0.key < $1.key }
        lines.append("跨 \(s.spanDays) 天：" + days.map { "\(dayDateText($0.key, format: "M/d")) \(moneyText($0.value))" }
            .joined(separator: " · ") + "（其中今天 \(moneyText(s.todayTotal(now: now)))；菜单栏的「今天」只算今天）")
    }
    // 和另一个窗口共用会话、开着的时间又重叠（做法 A）：重叠那段的回复只算给后打开的那个窗口
    for sharing in s.sharings {
        let other = others[sharing.otherID].map(windowShortLabel) ?? "另一个窗口"
        let span = "\(shortClock(sharing.from))–\(shortClock(sharing.to))"
        let whereTo = sharing.repliesHere > 0 && sharing.repliesThere == 0 ? "都算在这个窗口（后打开的）"
            : (sharing.repliesHere == 0 ? "都算在那个窗口（后打开的）" : "这里 \(sharing.repliesHere) 条、那边 \(sharing.repliesThere) 条")
        lines.append("与另一窗口共用会话 \(sharing.session.prefix(8))：和 \(other) \(span) 都开着，"
                     + "这段时间的 \(sharing.repliesHere + sharing.repliesThere) 条回复\(whereTo)，合计里只算一次")
    }
    if s.webSearches > 0 { lines.append("网页搜索 \(s.webSearches) 次 \(moneyText(s.cost.webSearch))") }
    if s.background > 0 { lines.append("后台调用 \(moneyText(s.background))（Claude Code 账本里有、记录里没有的部分）") }
    if s.subagentCost > 0 {
        lines.append("子代理\(s.subagents > 0 ? " \(s.subagents) 个" : "") \(moneyText(s.subagentCost))"
                     + " · \(tokenText(s.subagentTokens.total)) tokens")
    }
    lines.append("tokens：输出 \(tokenText(s.tokens.output)) · 缓存写 \(tokenText(s.tokens.cacheWrite))"
                 + " · 缓存读 \(tokenText(s.tokens.cacheRead)) · 输入 \(tokenText(s.tokens.input))")
    lines.append((s.model.map { "模型 \(modelDisplayName($0)) · " } ?? "") + "\(groupedNumber(s.replies)) 次回复")
    if s.unpriced > 0 { lines.append("另有 \(s.unpriced) 次非 Claude 模型的回复，不计入") }
    if row.isOpen { lines.append("还在运行：后台调用（约 2–5%）要等这个窗口退出或 /clear 后才补上") }
    if clickable { lines.append("点击切到这个终端") }
    return lines.joined(separator: "\n")
}

/// --dump-windows 每行最后：跨天的写今天花了多少，共用会话的写一声
func windowReportNotes(_ st: WindowStats, now: Date) -> String {
    var notes: [String] = []
    if st.spanDays > 1 { notes.append("跨 \(st.spanDays) 天 · 其中今天 \(moneyText(st.todayTotal(now: now)))") }
    if !st.sharings.isEmpty { notes.append("与另一窗口共用会话") }
    return notes.isEmpty ? "" : "（" + notes.joined(separator: "；") + "）"
}

/// 命令行 --dump-windows 的输出。标题和文件夹默认不打，加 --titles 才打（2026-11-10 验收 隐私 3-3：标题常常是会话内容的概括，
/// 安装后检查清单每次都把这份输出存进结果文件夹；--dump-detail、--dump-history 本来就这样）
func windowsReport(_ s: WindowSnapshot, now: Date = Date(), titles: Bool = false) -> String {
    func label(_ row: WindowRow) -> String { titles ? "\(row.title) · \(row.folder)" : row.window.id }
    var out: [String] = []
    out.append("正在运行的 Claude Code 窗口：\(s.open.count) 个，累计 \(moneyText(s.openTotal))（从各自打开到现在，可能跨天；按回复算，"
               + "共用会话的不重复；按 API 标价折算）")
    out.append("")
    let header = padded("终端", 10) + padded("状态", 16) + padded("花费", 11) + padded("后台调用", 10)
        + padded("子代理", 11) + padded("tokens", 10) + padded("速度/分钟", 11) + padded("会话", 6)
        + (titles ? "标题 · 文件夹" : "窗口 ID（加 --titles 打标题和文件夹）")
    out.append(header)
    for row in s.open {
        let st = row.stats
        out.append(padded(row.window.tty ?? "-", 10) + padded(windowStatus(row.live, now: now)?.text ?? "-", 16)
                   + padded(moneyText(st.total), 11) + padded(moneyText(st.background), 10)
                   + padded(moneyText(st.subagentCost), 11) + padded(tokenText(st.totalTokens), 10)
                   + padded(moneyText(st.ratePerMinute), 11) + padded("\(row.window.sessions.count)", 6)
                   + label(row) + windowReportNotes(st, now: now))
    }
    if !s.closed.isEmpty {
        out.append("")
        out.append("今天已关闭：\(s.closed.count) 个，累计 \(moneyText(s.closedTotal))")
        for row in s.closed {
            let ended = row.window.endedAt.map(shortClock) ?? "-"
            out.append(padded(row.window.tty ?? "-", 10) + padded("\(ended) 关闭", 16)
                       + padded(moneyText(row.stats.total), 11) + padded(moneyText(row.stats.background), 10)
                       + padded(moneyText(row.stats.subagentCost), 11) + padded(tokenText(row.stats.totalTokens), 10)
                       + padded("", 11) + padded("\(row.window.sessions.count)", 6) + label(row)
                       + windowReportNotes(row.stats, now: now))
        }
    }
    out.append("")
    out.append("说明：花费含子代理；还在运行的窗口暂不含后台调用（约 2–5%），退出或 /clear 后 Claude Code 写进账本时补上。")
    return out.joined(separator: "\n")
}

// MARK: - 自检（--selftest）：用临时目录里的假记录核对窗口统计

/// 自检：会话历史的窗口记录（2026-10-31，计划第 2 步）。临时目录里的假登记文件和 windows.json，引擎用临时库。
func runWindowHistorySelfTest() -> Bool {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("cub-selftest-history-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    let projects = root.appendingPathComponent("projects")
    let sessionsDir = root.appendingPathComponent("sessions")
    try? fm.createDirectory(at: projects.appendingPathComponent("-tmp-proj"), withIntermediateDirectories: true)
    try? fm.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    func openEngine(_ name: String) -> TokenEfficiencyEngine? {
        guard let e = try? makeCostEngine(roots: [projects], databaseURL: root.appendingPathComponent("\(name)/efficiency.sqlite"),
                                          foreground: true) else { return nil }
        e.backfillSync()
        return e
    }
    guard let engine = openEngine("db") else { print("失败  引擎打不开"); return false }
    let tracker = CostTracker(engine: engine)
    tracker.markEngineReady()
    var enabled = true
    var writes = 0
    var recorder = WindowHistoryRecorder(engine: engine)
    recorder.isEnabled = { enabled }
    recorder.didRecord = { _ in writes += 1 }
    let storeURL = root.appendingPathComponent("windows.json")
    let monitor = WindowMonitor(tracker: tracker, registryDirs: [sessionsDir], store: WindowStore(fileURL: storeURL), history: recorder)

    let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    let start = now.addingTimeInterval(-30)              // 窗口 30 秒前打开（登记时间不能早于进程启动 60 秒以上）
    func register(_ session: String, pid: Int32, cwd: String = "/tmp/proj", entrypoint: String = "cli") {
        let record = #"{"pid":\#(pid),"sessionId":"\#(session)","cwd":"\#(cwd)","startedAt":\#(Int64(start.timeIntervalSince1970 * 1000)),"status":"idle","kind":"interactive","entrypoint":"\#(entrypoint)"}"#
        try? record.write(to: sessionsDir.appendingPathComponent("\(pid).json"), atomically: true, encoding: .utf8)
    }
    func unregister(_ pid: Int32) { try? fm.removeItem(at: sessionsDir.appendingPathComponent("\(pid).json")) }
    func history(_ e: TokenEfficiencyEngine) -> [WindowHistoryEntry] {
        _ = e.refreshSync()                              // 等读取队列上排着的写库做完
        return e.windowHistory(from: start.addingTimeInterval(-3600), to: now.addingTimeInterval(3 * 86_400),
                               now: now.addingTimeInterval(3 * 86_400))
    }
    var sleepers: [Process] = []
    func spawn() -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["120"]
        try? p.run()
        sleepers.append(p)
        return p.processIdentifier
    }
    defer { for p in sleepers where p.isRunning { p.terminate() } }
    let ownPID = ProcessInfo.processInfo.processIdentifier
    let mainID = "\(ownPID)-\(Int64(start.timeIntervalSince1970 * 1000))"

    register("S1", pid: ownPID)
    _ = monitor.refreshNow(now: now)
    var h = history(engine)
    check("新窗口：记下 1 个窗口，会话 S1，还开着", h.count == 1 && h.first?.id == mainID && h.first?.sessions.map(\.sessionId) == ["S1"]
          && h.first?.closedAt == nil && h.first?.imported == false)
    register("S2", pid: ownPID)                          // /clear
    _ = monitor.refreshNow(now: now.addingTimeInterval(10))
    register("S1", pid: ownPID)                          // /resume 回到 S1
    _ = monitor.refreshNow(now: now.addingTimeInterval(20))
    h = history(engine)
    check("/clear 换会话、/resume 回到旧会话：会话按先后是 S2、S1", h.first?.sessions.map(\.sessionId) == ["S2", "S1"])
    let before = writes
    _ = monitor.refreshNow(now: now.addingTimeInterval(30))
    _ = monitor.refreshNow(now: now.addingTimeInterval(40))
    check("没有变化时不写库（3 次变化写了 3 次，之后 2 次刷新没有再写）", before == 3 && writes == 3)

    let cliPID = spawn(), summaryPID = spawn(), hiddenPID = spawn()
    register("S5", pid: cliPID, cwd: "/tmp/other", entrypoint: "sdk-cli")
    let summaryCwd = WindowHistoryRecorder.summaryPrefixes()[0] + "/abc123"
    register("S6", pid: summaryPID, cwd: summaryCwd, entrypoint: "sdk-cli")
    _ = monitor.refreshNow(now: now.addingTimeInterval(50))
    h = history(engine)
    check("entrypoint 是 sdk-cli、目录在别处的：照常记", h.contains { $0.sessions.first?.sessionId == "S5" && $0.entrypoint == "sdk-cli" })
    check("目录在摘要临时目录下的：不记", !h.contains { $0.sessions.first?.sessionId == "S6" } && h.count == 2)
    check("摘要临时目录按整段路径比：两种写法都排除，别的同名文件夹不排除",
          recorder.excludedPrefixes.allSatisfy { recorder.isExcluded($0 + "/x") }
          && !recorder.isExcluded("/Users/me/ClaudeUsageBar-summary/x") && recorder.excludedPrefixes.count == 2)

    unregister(ownPID)                                   // 第一个窗口关掉（App 开着，看到了）
    _ = monitor.refreshNow(now: now.addingTimeInterval(60))
    h = history(engine)
    let closed = h.first { $0.id == mainID }
    check("关掉的窗口：关闭时间是看到它关掉的那一刻", closed?.closedAt == now.addingTimeInterval(60) && closed?.closeObserved == true)

    // 第一次启动新版本：windows.json 里已有的窗口全部导入（摘要临时目录下的除外），只导入一次。
    // 这时 windows.json 里有：关掉的第一个窗口、S5 的窗口、摘要临时目录下的窗口
    guard let fresh = openEngine("db2") else { print("失败  第二个引擎打不开"); return false }
    var recorder2 = WindowHistoryRecorder(engine: fresh)
    recorder2.isEnabled = { true }
    let tracker2 = CostTracker(engine: fresh)
    let monitor3 = WindowMonitor(tracker: tracker2, registryDirs: [sessionsDir], store: WindowStore(fileURL: storeURL, readOnly: true),
                                 history: recorder2)
    _ = monitor3.refreshNow(now: now.addingTimeInterval(70))
    let imported = history(fresh)
    check("导入 windows.json：2 个窗口都标“导入”（含已经关掉的），摘要临时目录下的不导入",
          imported.count == 2 && imported.allSatisfy(\.imported) && imported.contains { $0.id == mainID && $0.closedAt != nil }
          && !imported.contains { $0.sessions.first?.sessionId == "S6" })
    let monitor4 = WindowMonitor(tracker: tracker2, registryDirs: [sessionsDir], store: WindowStore(fileURL: storeURL, readOnly: true),
                                 history: recorder2)
    _ = monitor4.refreshNow(now: now.addingTimeInterval(80))
    check("再次启动不重复导入", history(fresh).count == 2)

    // App 退出期间 S5 那个窗口关了；第二天才重新打开 App（windows.json 里它还开着）：按最后一次看到的时间记关闭。
    // 这个关闭时间在“今天”之前，windows.json 里马上清掉它，会话历史里也要记下关闭
    unregister(cliPID)
    let tomorrow = now.addingTimeInterval(86_400)
    let monitor2 = WindowMonitor(tracker: tracker, registryDirs: [sessionsDir], store: WindowStore(fileURL: storeURL), history: recorder)
    _ = monitor2.refreshNow(now: tomorrow)
    h = history(engine)
    let gone = h.first { $0.sessions.first?.sessionId == "S5" }
    check("App 没开着时关掉的窗口（第二天才打开 App）：关闭时间 = 最后一次看到的时间，标“没看到关掉”",
          gone?.closedAt == now.addingTimeInterval(60) && gone?.closeObserved == false)

    enabled = false                                      // 隐藏开关关掉
    let off = writes
    register("S7", pid: hiddenPID)
    _ = monitor2.refreshNow(now: tomorrow.addingTimeInterval(10))
    h = history(engine)
    check("隐藏开关关掉：不记", writes == off && !h.contains { $0.sessions.first?.sessionId == "S7" })
    enabled = true

    return ok
}

/// 计费数据走引擎（临时库）。2026-11-07 删旧的读文件代码之前，同一组假记录在旧代码上也跑一遍、逐步逐项比较两边；现在只剩引擎。
/// 返回每一步每个窗口的统计（时间都换成相对值）
func runWindowSelfTest() -> (ok: Bool, steps: [String]) {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("cub-selftest-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    let project = root.appendingPathComponent("projects/-tmp-proj")
    let sessionsDir = root.appendingPathComponent("sessions")
    try? fm.createDirectory(at: project.appendingPathComponent("S1/subagents"), withIntermediateDirectories: true)
    try? fm.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

    // 取整到毫秒：记录里的时间只精确到毫秒，这样两条路径算出的相对时间完全相同
    let now = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 * 1000).rounded(.down) / 1000)
    let start = now.addingTimeInterval(-30)              // 窗口 30 秒前打开
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    func at(_ offset: TimeInterval) -> String { iso.string(from: start.addingTimeInterval(offset)) }
    func reply(_ id: String, _ time: String, session: String, output: Int, input: Int = 1, cacheRead: Int = 0,
               cacheWrite: Int = 0, extra: String = "") -> String {
        #"{"type":"assistant",\#(extra)"sessionId":"\#(session)","requestId":"req_\#(id)","timestamp":"\#(time)","message":{"id":"msg_\#(id)","model":"claude-opus-5-5","usage":{"input_tokens":\#(input),"output_tokens":\#(output),"cache_read_input_tokens":\#(cacheRead),"cache_creation_input_tokens":\#(cacheWrite),"cache_creation":{"ephemeral_5m_input_tokens":\#(cacheWrite),"ephemeral_1h_input_tokens":0},"speed":"standard"}}}"#
    }
    // 价格（Opus 5.5）：输入 $4、输出 $20 / 百万；缓存读 × 0.05；5 分钟缓存写 × 1.25
    let r1 = 2 * 4e-6 + 500 * 20e-6 + 10_000 * 4e-6 * 0.05 + 2_000 * 4e-6 * 1.25   // 0.022008
    let r2 = 3 * 4e-6 + 300 * 20e-6                                                  // 0.006012
    let r3 = 1 * 4e-6 + 200 * 20e-6 + 5_000 * 4e-6 * 0.05                            // 0.005004
    let s1 = [
        #"{"type":"ai-title","aiTitle":"旧标题","sessionId":"S1"}"#,
        reply("old", iso.string(from: start.addingTimeInterval(-600)), session: "S1", output: 1_000),   // 窗口打开前（/resume 的旧对话）
        reply("1", at(2), session: "S1", output: 10, input: 2, cacheRead: 10_000, cacheWrite: 2_000),     // 同一条回复写两行
        reply("1", at(2.5), session: "S1", output: 500, input: 2, cacheRead: 10_000, cacheWrite: 2_000),
        #"{"type":"ai-title","aiTitle":"测试任务","sessionId":"S1"}"#,
    ]
    let agent = [reply("2", at(5), session: "S1", output: 300, input: 3, extra: #""isSidechain":true,"agentId":"a1","#)]
    let ledgerCost = r3 + 0.05                         // 账本比有记录的回复多 $0.05 = 后台调用
    let s2 = [
        reply("3", at(10), session: "S2", output: 200, cacheRead: 5_000),
        #"{"type":"cost-state","sessionId":"S2","startTime":\#(Int((start.timeIntervalSince1970 + 8) * 1000)),"totalCostUSD":\#(ledgerCost),"modelUsage":{"claude-opus-5-5":{"inputTokens":1,"outputTokens":200,"cacheReadInputTokens":5000,"cacheCreationInputTokens":0,"costUSD":\#(ledgerCost)}}}"#,
    ]
    func writeLines(_ lines: [String], _ url: URL) {
        try? (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
    writeLines(s1, project.appendingPathComponent("S1.jsonl"))
    writeLines(agent, project.appendingPathComponent("S1/subagents/agent-a1.jsonl"))
    // 以后 /resume 接回来的旧会话：窗口打开前就有的回复，不算
    writeLines([reply("old3", iso.string(from: start.addingTimeInterval(-900)), session: "S3", output: 2_000)],
               project.appendingPathComponent("S3.jsonl"))
    let ownPID = ProcessInfo.processInfo.processIdentifier
    func register(_ session: String, pid: Int32 = ProcessInfo.processInfo.processIdentifier, status: String = "busy") {
        let record = #"{"pid":\#(pid),"sessionId":"\#(session)","cwd":"/tmp/proj","startedAt":\#(Int64(start.timeIntervalSince1970 * 1000)),"status":"\#(status)","kind":"interactive","entrypoint":"cli"}"#
        try? record.write(to: sessionsDir.appendingPathComponent("\(pid).json"), atomically: true, encoding: .utf8)
    }
    func append(_ line: String, _ url: URL) {
        if let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data((line + "\n").utf8))
            try? handle.close()
        }
    }
    // 不该算进来的登记：进程不存在、预热的备用进程
    try? #"{"pid":999999,"sessionId":"X","cwd":"/tmp","startedAt":1}"#
        .write(to: sessionsDir.appendingPathComponent("999999.json"), atomically: true, encoding: .utf8)
    try? #"{"pid":1,"sessionId":"Y","cwd":"/tmp","startedAt":1,"spare":true}"#
        .write(to: sessionsDir.appendingPathComponent("1.json"), atomically: true, encoding: .utf8)

    let projects = root.appendingPathComponent("projects")
    guard let engine = try? makeCostEngine(roots: [projects], databaseURL: root.appendingPathComponent("db/efficiency.sqlite"),
                                           foreground: true) else {
        print("失败  引擎打不开")
        return (false, [])
    }
    engine.backfillSync()
    let tracker = CostTracker(engine: engine)
    tracker.markEngineReady()
    let monitor = WindowMonitor(tracker: tracker, registryDirs: [sessionsDir], store: WindowStore(fileURL: nil))
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }
    // 每一步每个窗口的全部统计，时间换成相对 now 的秒数（删旧代码之前用来和旧代码逐项比较）
    var steps: [String] = []
    func record(_ name: String, _ snap: WindowSnapshot) {
        func f(_ v: Double) -> String { String(format: "%.12f", v) }
        func t(_ c: TokenCounts) -> String { "\(c.input),\(c.output),\(c.cacheRead),\(c.cacheWrite)" }
        let rows = (snap.open.map { ("开着", $0) } + snap.closed.map { ("已关闭", $0) }).map { kind, r -> String in
            let st = r.stats
            return [kind, r.window.sessions.joined(separator: ","), f(st.cost.input), f(st.cost.output), f(st.cost.cacheRead),
                    f(st.cost.cacheWrite), f(st.cost.webSearch), t(st.tokens), "\(st.replies)", "\(st.webSearches)", f(st.background),
                    t(st.backgroundTokens), f(st.subagentCost), t(st.subagentTokens), "\(st.subagents)",
                    st.perMinute.map(f).joined(separator: ","), st.lastReplyAt.map { f($0.timeIntervalSince(now)) } ?? "-",
                    st.model ?? "-", st.title ?? "-", "\(st.unpriced)"].joined(separator: " | ")
        }
        steps.append(name + "：" + rows.sorted().joined(separator: " ‖ "))   // 打开时间相同的窗口先后不固定，按内容排
    }

    register("S1")
    let first = monitor.refreshNow(now: now)
    record("打开窗口", first)
    check("只认出 1 个活着的窗口（忽略已退出、备用进程）", first.open.count == 1)
    check("S1：同一回复多行取最大、窗口打开前的回复不算、含子代理", near(first.open.first?.stats.cost.total ?? -1, r1 + r2))

    register("S2")                                      // 相当于在窗口里 /clear 换了新会话
    writeLines(s2, project.appendingPathComponent("S2.jsonl"))
    let second = monitor.refreshNow(now: now)
    record("/clear 换成新会话", second)
    guard let row = second.open.first else { print("失败  /clear 后窗口不见了"); return (false, steps) }
    check("/clear 后接着累计：窗口记住了 2 个会话", row.window.sessions == ["S1", "S2"])
    check("花费 = 3 条回复（$0.033024）+ 后台调用 $0.05", near(row.stats.cost.total, 0.033024) && near(row.stats.total, 0.083024))
    check("后台调用 $0.05", near(row.stats.background, 0.05))
    check("子代理 1 个 $0.006012", row.stats.subagents == 1 && near(row.stats.subagentCost, r2))
    check("标题取最新的自动标题", row.title == "测试任务")
    check("状态：工作中", windowStatus(row.live, now: now)?.kind == .working)
    check("最近 30 分钟曲线合计 = 回复花费", near(row.stats.perMinute.reduce(0, +), r1 + r2 + r3))
    check("文件夹名", row.folder == "proj")

    // 记录文件被追加后，下一次刷新要读到新内容（文件大小要现查，不能用 URL 缓存的旧值）
    let r4 = 1 * 4e-6 + 100 * 20e-6                    // 0.002004
    append(reply("4", at(15), session: "S1", output: 100), project.appendingPathComponent("S1.jsonl"))
    let appended = monitor.refreshNow(now: now)
    record("记录追加", appended)
    check("记录追加后下一次刷新就读到", near(appended.open.first?.stats.total ?? -1, 0.083024 + r4))

    // /resume 接回旧会话 S3：窗口打开前的旧回复不算，接回来以后的新回复要读到
    let r7 = 1 * 4e-6 + 150 * 20e-6                    // 0.003004
    let line7 = reply("7", at(20), session: "S3", output: 150)
    append(line7, project.appendingPathComponent("S3.jsonl"))
    register("S3")
    let resumed = monitor.refreshNow(now: now)
    record("/resume 接回旧会话", resumed)
    let total7 = 0.083024 + r4 + r7
    check("/resume 后窗口记住了 3 个会话", resumed.open.first?.window.sessions == ["S1", "S2", "S3"])
    check("/resume 接回的会话：只算窗口打开以后的新回复", near(resumed.open.first?.stats.total ?? -1, total7))

    // 接回的会话派出子代理：普通的 b1，和 fork 出来的 f1（带着回复 7 的副本，另有自己的回复）
    let r5 = 2 * 4e-6 + 400 * 20e-6                    // 0.008008
    let r6 = 1 * 4e-6 + 250 * 20e-6 + 1_000 * 4e-6 * 0.05   // 0.005204
    try? fm.createDirectory(at: project.appendingPathComponent("S3/subagents"), withIntermediateDirectories: true)
    writeLines([reply("5", at(21), session: "S3", output: 400, input: 2, extra: #""isSidechain":true,"agentId":"b1","#)],
               project.appendingPathComponent("S3/subagents/agent-b1.jsonl"))
    try? #"{"agentType":"general-purpose","toolUseId":"toolu_b1"}"#
        .write(to: project.appendingPathComponent("S3/subagents/agent-b1.meta.json"), atomically: true, encoding: .utf8)
    writeLines([#"{"type":"fork-context-ref","agentId":"f1","parentSessionId":"S3","parentLastUuid":"u","contextLength":1}"#,
                line7,                                                                        // 回复 7 的副本：不重复算
                reply("6", at(22), session: "S3", output: 250, cacheRead: 1_000, extra: #""isSidechain":true,"agentId":"f1","#)],
               project.appendingPathComponent("S3/subagents/agent-f1.jsonl"))
    try? #"{"agentType":"fork","isFork":true,"toolUseId":"toolu_f1"}"#
        .write(to: project.appendingPathComponent("S3/subagents/agent-f1.meta.json"), atomically: true, encoding: .utf8)
    let withSubagents = monitor.refreshNow(now: now)
    record("接回的会话派出子代理（含 fork）", withSubagents)
    let total56 = total7 + r5 + r6
    check("接回的会话的子代理记录（普通的和 fork 出来的）都读到；fork 带来的副本不重复算",
          near(withSubagents.open.first?.stats.total ?? -1, total56))
    check("子代理 3 个，花费 $0.019224", withSubagents.open.first?.stats.subagents == 3
          && near(withSubagents.open.first?.stats.subagentCost ?? -1, r2 + r5 + r6))

    // 新开一个窗口（另一个进程），用新会话 S4，也派了一个子代理
    let r8 = 3 * 4e-6 + 120 * 20e-6                    // 0.002412
    let r9 = 1 * 4e-6 + 50 * 20e-6                     // 0.001004
    let other = Process()
    other.executableURL = URL(fileURLWithPath: "/bin/sleep")
    other.arguments = ["120"]
    try? other.run()
    defer { if other.isRunning { other.terminate() } }
    try? fm.createDirectory(at: project.appendingPathComponent("S4/subagents"), withIntermediateDirectories: true)
    writeLines([reply("8", at(23), session: "S4", output: 120, input: 3)], project.appendingPathComponent("S4.jsonl"))
    writeLines([reply("9", at(24), session: "S4", output: 50, extra: #""isSidechain":true,"agentId":"c1","#)],
               project.appendingPathComponent("S4/subagents/agent-c1.jsonl"))
    register("S4", pid: other.processIdentifier, status: "idle")
    let twoWindows = monitor.refreshNow(now: now)
    record("新开的窗口", twoWindows)
    let newRow = twoWindows.open.first { $0.window.sessions == ["S4"] }
    check("新开的窗口：出现第 2 张卡片，读到它的会话和子代理", twoWindows.open.count == 2
          && near(newRow?.stats.total ?? -1, r8 + r9) && newRow?.stats.subagents == 1)
    check("新开的窗口不影响原来的窗口", near(twoWindows.open.first { $0.window.sessions.first == "S1" }?.stats.total ?? -1, total56))

    try? fm.removeItem(at: sessionsDir.appendingPathComponent("\(ownPID).json"))   // 两个窗口都退出
    try? fm.removeItem(at: sessionsDir.appendingPathComponent("\(other.processIdentifier).json"))
    let third = monitor.refreshNow(now: now)
    record("窗口退出", third)
    check("退出后收进「今天已关闭」，金额不变", third.open.isEmpty && third.closed.count == 2
          && near(third.closed.first { $0.window.sessions.first == "S1" }?.stats.total ?? -1, total56)
          && near(third.closed.first { $0.window.sessions == ["S4"] }?.stats.total ?? -1, r8 + r9))

    // 7 天汇总按预先算好的边界分天，结果要和逐条算当天 0 点完全一样。伦敦 10/25 夏令时结束（走比大小的快速路径）；
    // 开罗 4/24 在 0 点开始夏令时，边界不是 0 点（要退回逐条算）；加尔各答是半小时时区。每个边界前后 1 毫秒、1 小时都试
    var sameDays = true
    for (zone, month, day, exact) in [("Europe/London", 10, 27, true), ("Africa/Cairo", 4, 24, false), ("Asia/Kolkata", 10, 27, true)] {
        var calendar = Calendar(identifier: .gregorian)
        guard let timeZone = TimeZone(identifier: zone) else { sameDays = false; continue }
        calendar.timeZone = timeZone
        guard let noon = calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12)) else {
            sameDays = false; continue
        }
        let today = calendar.startOfDay(for: noon)
        let starts = (0..<7).reversed().compactMap { calendar.date(byAdding: .day, value: -$0, to: today) }
        let end = calendar.date(byAdding: .day, value: 1, to: today)
        let buckets = DayBuckets(starts: starts, end: end, calendar: calendar)
        var byStart: [Date: Int] = [:]
        for (i, d) in starts.enumerated() { byStart[d] = i }
        if buckets.isExact != exact { sameDays = false }
        for edge in starts + [end ?? today] {
            for offset in [-129_600, -3600, -0.001, 0, 0.001, 3600, 43_200] as [TimeInterval] {
                let time = edge.addingTimeInterval(offset)
                let expected = calendar.startOfDay(for: time)
                let index = buckets.index(of: time)
                if index != byStart[expected] || buckets.dayStart(of: time, index: index) != expected { sameDays = false }
            }
        }
    }
    check("7 天按日期边界分天，和逐条算当天 0 点一致（伦敦夏令时、开罗 0 点切换夏令时、加尔各答，0 点前后 1 毫秒）", sameDays)
    print(ok ? "窗口统计全部通过" : "窗口统计有失败")
    return (ok, steps)
}

/// 自检：窗口金额不重复（2026-11-06）。照 2026-11-06 真实数据里的会话 8536ae5d 做的：一个会话先后在三个窗口里用
/// （从 SDK 启动的插件每次新开一个进程，接着用同一个会话），第一个窗口前一天打开、当天凌晨关掉；每个进程退出时写一本账。
/// 另加第四个窗口 D：同一个会话、没有回复，只有后台调用（账里没有覆盖到任何回复时，按账开始的时间算给窗口）。
/// 再加两个别的会话：E 关掉 0.5 秒后 F 就打开（同一个会话，重叠那段的回复只算给后打开的 F）；G 关掉以后会话里又有回复
/// （不在任何窗口里，不算进 G）。最后两个窗口 H、I 同时开着、用同一个会话：重叠那段的回复只算给后打开的 I，两边都标共用会话
/// （做法 A，2026-11-06）；两组合计（开着的、关掉的）按回复去重算，等于各窗口加起来。
/// 原来窗口只算“打开以后”的回复、没有“关掉以前”的上限，前面的窗口把后来窗口的回复和后台调用也算进去。
/// 计费数据走引擎（临时库）；2026-11-07 删旧的读文件代码之前，旧代码上也跑一遍、比较两边每个窗口的统计
func runWindowAttributionSelfTest() -> Bool {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("cub-selftest-attribution-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    let project = root.appendingPathComponent("projects/-tmp-pengke")
    try? fm.createDirectory(at: project.appendingPathComponent("S8536/subagents"), withIntermediateDirectories: true)
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }

    // 时间都放在前天和大前天（7 天之内、都已经过去），按本地时间的几点几分，和真实情况一样
    let calendar = Calendar.current
    let now = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 * 1000).rounded(.down) / 1000)
    guard let day = calendar.date(byAdding: .day, value: -2, to: calendar.startOfDay(for: now)),
          let dayBefore = calendar.date(byAdding: .day, value: -1, to: day) else {
        print("失败  算不出日期"); return false
    }
    func at(_ d: Date, _ h: Int, _ m: Int, _ s: Int = 0) -> Date { calendar.date(bySettingHour: h, minute: m, second: s, of: d) ?? d }
    let aStart = at(dayBefore, 13, 48, 49), aEnd = at(day, 1, 44, 23)     // 窗口 A：前一天下午打开，当天凌晨关掉
    let bStart = at(day, 10, 8, 18), bEnd = at(day, 14, 22, 3)            // 窗口 B
    let cStart = at(day, 14, 29, 30), cEnd = at(day, 14, 37, 53)          // 窗口 C
    let dStart = at(day, 15, 0), dEnd = at(day, 15, 5)                     // 窗口 D：没有回复，只有后台调用
    let eStart = at(day, 16, 0), eEnd = at(day, 16, 10)                    // 窗口 E、F：会话 SEF，F 在 E 关掉 0.5 秒后打开
    let fStart = eEnd.addingTimeInterval(0.5), fEnd = at(day, 16, 20)
    let gStart = at(day, 17, 0), gEnd = at(day, 17, 10)                    // 窗口 G：会话 SG
    let hStart = at(day, 18, 0), iStart = at(day, 18, 30)                  // 窗口 H、I：会话 SHI，都还开着
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    func ms(_ d: Date) -> Int64 { Int64((d.timeIntervalSince1970 * 1000).rounded()) }
    func reply(_ id: String, _ time: Date, output: Int, session: String = "S8536", extra: String = "") -> String {
        #"{"type":"assistant",\#(extra)"sessionId":"\#(session)","requestId":"req_\#(id)","timestamp":"\#(iso.string(from: time))","message":{"id":"msg_\#(id)","model":"claude-opus-5-5","usage":{"input_tokens":1,"output_tokens":\#(output),"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":0},"speed":"standard"}}}"#
    }
    func user(_ time: Date) -> String {
        #"{"type":"user","sessionId":"S8536","timestamp":"\#(iso.string(from: time))","message":{"role":"user","content":"继续"}}"#
    }
    // 每个进程退出时写的账：账里的花费 = 它这段时间有记录的回复 + 后台调用
    func ledger(_ start: Date, output: Int, cost: Double) -> String {
        #"{"type":"cost-state","sessionId":"S8536","startTime":\#(ms(start)),"totalCostUSD":\#(cost),"modelUsage":{"claude-opus-5-5":{"inputTokens":2,"outputTokens":\#(output),"cacheReadInputTokens":0,"cacheCreationInputTokens":0,"costUSD":\#(cost)}}}"#
    }
    // 价格（Opus 5.5）：输入 $4、输出 $20 / 百万
    let a1 = 4e-6 + 1_000 * 20e-6, a2 = 4e-6 + 2_000 * 20e-6         // A 开着时：前一天 14:00、当天 01:00
    let b1 = 4e-6 + 3_000 * 20e-6, b2 = 4e-6 + 500 * 20e-6           // B 开着时：11:00、子代理 11:30
    let c1 = 4e-6 + 400 * 20e-6                                       // C 开着时：14:30
    let e1 = 4e-6 + 600 * 20e-6, x = 4e-6 + 700 * 20e-6               // E 开着时 16:05；E、F 重叠的那 0.5 秒里（16:09:59.8）
    let f1 = 4e-6 + 800 * 20e-6                                       // F 开着时：16:12
    let g1 = 4e-6 + 900 * 20e-6, g2 = 4e-6 + 1_100 * 20e-6            // G 开着时 17:05；G 关掉以后 17:30
    let h1 = 4e-6 + 1_200 * 20e-6                                     // 只有 H 开着时：18:15
    let y1 = 4e-6 + 1_300 * 20e-6, y2 = 4e-6 + 1_400 * 20e-6          // H、I 都开着时：18:45、18:50
    let lines = [
        reply("a1", at(dayBefore, 14, 0), output: 1_000),
        reply("a2", at(day, 1, 0), output: 2_000),
        ledger(aStart, output: 3_000, cost: a1 + a2 + 0.03),           // A 的账：后台调用 $0.03
        user(bStart.addingTimeInterval(5)),                            // B 接着用同一个会话
        reply("b1", at(day, 11, 0), output: 3_000),
        ledger(bStart, output: 3_500, cost: b1 + b2 + 0.02),           // B 的账：后台调用 $0.02
        user(cStart.addingTimeInterval(5)),
        reply("c1", at(day, 14, 30), output: 400),
        ledger(cStart, output: 400, cost: c1 + 0.01),                  // C 的账：后台调用 $0.01
        user(dStart.addingTimeInterval(5)),
        ledger(dStart, output: 0, cost: 0.005),                        // D 的账：没有回复，只有后台调用 $0.005
    ]
    try? (lines.joined(separator: "\n") + "\n").write(to: project.appendingPathComponent("S8536.jsonl"), atomically: true, encoding: .utf8)
    try? (reply("b2", at(day, 11, 30), output: 500, extra: #""isSidechain":true,"agentId":"x1","#) + "\n")
        .write(to: project.appendingPathComponent("S8536/subagents/agent-x1.jsonl"), atomically: true, encoding: .utf8)
    try? ([reply("e1", at(day, 16, 5), output: 600, session: "SEF"),
           reply("x", eEnd.addingTimeInterval(-0.2), output: 700, session: "SEF"),
           reply("f1", at(day, 16, 12), output: 800, session: "SEF")].joined(separator: "\n") + "\n")
        .write(to: project.appendingPathComponent("SEF.jsonl"), atomically: true, encoding: .utf8)
    try? ([reply("g1", at(day, 17, 5), output: 900, session: "SG"),
           reply("g2", at(day, 17, 30), output: 1_100, session: "SG")].joined(separator: "\n") + "\n")
        .write(to: project.appendingPathComponent("SG.jsonl"), atomically: true, encoding: .utf8)
    try? ([reply("h1", at(day, 18, 15), output: 1_200, session: "SHI"),
           reply("y1", at(day, 18, 45), output: 1_300, session: "SHI"),
           reply("y2", at(day, 18, 50), output: 1_400, session: "SHI"),
           // H、I 都开着时又开了一个只有后台调用的进程：这本账没覆盖到回复，只算给后打开的 I
           #"{"type":"cost-state","sessionId":"SHI","startTime":\#(ms(at(day, 18, 55))),"totalCostUSD":0.004,"modelUsage":{"claude-opus-5-5":{"inputTokens":1,"outputTokens":10,"cacheReadInputTokens":0,"cacheCreationInputTokens":0,"costUSD":0.004}}}"#,
          ].joined(separator: "\n") + "\n")
        .write(to: project.appendingPathComponent("SHI.jsonl"), atomically: true, encoding: .utf8)

    let projects = root.appendingPathComponent("projects")
    guard let engine = try? makeCostEngine(roots: [projects], databaseURL: root.appendingPathComponent("db/efficiency.sqlite"),
                                           foreground: true) else {
        print("失败  引擎打不开")
        return false
    }
    engine.backfillSync()
    let tracker = CostTracker(engine: engine)
    tracker.markEngineReady()
    func window(_ id: String, _ pid: Int32, _ start: Date, _ end: Date?, session: String = "S8536") -> TrackedWindow {
        TrackedWindow(id: id, pid: pid, startedAt: start, sessions: [session], cwd: "/tmp/pengke", tty: nil, kind: "interactive",
                      entrypoint: "sdk-ts", name: nil, nameSource: nil, lastSeenAt: end?.addingTimeInterval(-10) ?? now, endedAt: end,
                      closeObserved: end == nil ? nil : true)
    }
    let windows = [window("A", 43271, aStart, aEnd), window("B", 4721, bStart, bEnd), window("C", 30916, cStart, cEnd),
                   window("D", 31000, dStart, dEnd), window("E", 32000, eStart, eEnd, session: "SEF"),
                   window("F", 32001, fStart, fEnd, session: "SEF"), window("G", 33000, gStart, gEnd, session: "SG"),
                   window("H", 34000, hStart, nil, session: "SHI"), window("I", 34001, iStart, nil, session: "SHI")]
    let queries = windows.map(\.query)
    let openIDs = windows.filter { $0.endedAt == nil }.map(\.id), closedIDs = windows.filter { $0.endedAt != nil }.map(\.id)
    let computed = tracker.windowStatsWithTotals(queries, groups: [openIDs, closedIDs], now: now)
    let stats = computed.stats
    let attribution = tracker.windowAttributionCheck(queries, now: now)
    let a = stats["A"] ?? WindowStats(), b = stats["B"] ?? WindowStats(), c = stats["C"] ?? WindowStats()
    let d = stats["D"] ?? WindowStats()
    let e = stats["E"] ?? WindowStats(), fw = stats["F"] ?? WindowStats(), g = stats["G"] ?? WindowStats()
    let h = stats["H"] ?? WindowStats(), iw = stats["I"] ?? WindowStats()

    check("A（前一天 13:48 打开、当天 01:44 关掉）只算它开着时的 2 条回复（跨两天）和它自己那本账的后台调用 $0.03",
          a.replies == 2 && near(a.cost.total, a1 + a2) && near(a.background, 0.03))
    check("B 只算它开着时的回复（含子代理 1 个）和它自己的后台调用 $0.02",
          b.replies == 2 && near(b.cost.total, b1 + b2) && b.subagents == 1 && near(b.subagentCost, b2) && near(b.background, 0.02))
    check("C 只算它自己的 1 条回复和后台调用 $0.01", c.replies == 1 && near(c.cost.total, c1) && near(c.background, 0.01))
    check("D 没有回复：它那本账的后台调用 $0.005 只算给 D（账是 D 开着时开始的），不算给前面已关闭的窗口",
          d.replies == 0 && near(d.background, 0.005))
    check("E 16:10 关掉、F 0.5 秒后打开（同一个会话）：重叠那段里的 1 条回复只算给后打开的 F，E 只有它自己的 1 条",
          e.replies == 1 && near(e.cost.total, e1) && fw.replies == 2 && near(fw.cost.total, x + f1))
    check("G 17:10 关掉：之后会话里的回复（17:30，不在任何窗口里）不算进 G", g.replies == 1 && near(g.cost.total, g1))
    let hShare = h.sharings.first, iShare = iw.sharings.first
    check("H、I 同时开着、用同一个会话：两个都开着时的 2 条回复和只有后台调用的那本账（$0.004）只算给后打开的 I，"
          + "H 只有它自己的 1 条；两边都记着和对方共用会话",
          h.replies == 1 && near(h.cost.total, h1) && iw.replies == 2 && near(iw.cost.total, y1 + y2)
            && near(h.background, 0) && near(iw.background, 0.004)
            && h.sharings.count == 1 && hShare?.otherID == "I" && hShare?.repliesHere == 0 && hShare?.repliesThere == 2
            && iw.sharings.count == 1 && iShare?.otherID == "H" && iShare?.repliesHere == 2 && iShare?.repliesThere == 0
            && a.sharings.isEmpty && b.sharings.isEmpty && c.sharings.isEmpty && e.sharings.count == 1 && fw.sharings.count == 1)
    let openCards = h.total + iw.total
    let closedCards = [a, b, c, d, e, fw, g].reduce(0) { $0 + $1.total }
    check("两组合计按回复去重算：开着的 = H + I、关掉的 = 七个已关闭的窗口加起来；核对里各窗口加起来 = 按回复算的合计",
          computed.totals.count == 2 && near(computed.totals[0], openCards) && near(computed.totals[1], closedCards)
            && attribution.totalsMatch)
    check("核对：没有一条回复算进两个窗口（共 \(attribution.replies) 条）",
          attribution.sharedReplies == 0 && attribution.replies == 12)
    check("核对：每天各窗口的回复金额加起来不超过那天的总额", attribution.dayExcess.isEmpty)
    check("四个窗口的后台调用加起来 = 四本账的后台调用 $0.065（没有多分）",
          near(a.background + b.background + c.background + d.background, 0.065))
    // 菜单栏的每天金额（按回复算）：前一天只有 a1，当天是其余 12 条；不在任何窗口里的 g2 只在每天的金额里
    let summary = tracker.refreshNow()      // 临时库，读得出来；读不出来时下面几项按 -1 失败
    let dayCost = summary?.days.first { calendar.isDate($0.day, inSameDayAs: day) }?.replyCost.total ?? -1
    let dayBeforeCost = summary?.days.first { calendar.isDate($0.day, inSameDayAs: dayBefore) }?.replyCost.total ?? -1
    let dayBeforeBackground = summary?.days.first { calendar.isDate($0.day, inSameDayAs: dayBefore) }?.background ?? -1
    let aBefore = a1 + 0.03 * a1 / (a1 + a2), aDay = a2 + 0.03 * a2 / (a1 + a2)
    check("A 跨两天：前一天 \(moneyText(aBefore))、当天 \(moneyText(aDay))（后台调用 $0.03 按这本账两天的回复金额分，"
          + "和菜单栏每天的金额同一个分法）；B 不跨天",
          a.spanDays == 2 && near(a.dayTotals[dayBefore] ?? -1, aBefore) && near(a.dayTotals[day] ?? -1, aDay)
            && near(dayBeforeBackground, aBefore - a1) && b.spanDays == 1)
    // 菜单栏每天的金额对账（2026-11-07）：前一天只有 A 分到的那份；当天不在窗口里的只有 G 关掉以后那 1 条（它的会话没有账）
    let beforeRow = attribution.menuDays.first { calendar.isDate($0.day, inSameDayAs: dayBefore) }
    let dayRow = attribution.menuDays.first { calendar.isDate($0.day, inSameDayAs: day) }
    check("核对：近 7 天每天，各窗口那天的金额加起来 + 不在这些窗口里的 = 菜单栏那天的总额（含后台调用）；"
          + "前一天各窗口加起来 = A 那天的 \(moneyText(aBefore))，当天不在窗口里的 = G 关掉以后那 1 条",
          attribution.menuDays.count == 7 && attribution.menuDaysMatch
            && near(beforeRow?.windows ?? -1, aBefore) && near(beforeRow?.outside ?? -1, 0)
            && near(beforeRow?.menu ?? -1, aBefore) && near(dayRow?.outside ?? -1, g2))
    let windowsTotal = [a, b, c, d, e, fw, g, h, iw].reduce(0) { $0 + $1.cost.total }
    check("每天的金额：前一天 = A 的 1 条，当天 = 其余 12 条；各窗口的回复加起来 = 这两天的回复 − G 关掉以后的那 1 条",
          near(dayBeforeCost, a1) && near(dayCost, a2 + b1 + b2 + c1 + e1 + x + f1 + g1 + g2 + h1 + y1 + y2)
            && near(windowsTotal, dayBeforeCost + dayCost - g2))
    return ok
}

/// 自检「窗口金额的缓存」（2026-11-07，分支 panel-idle-cpu）：输入（WindowStatsInputs）没变时用上次的结果，变了就重算；
/// 每一步都再关掉缓存重算一次，逐项比（windowStatsDifferences）。按天的表：数据没变时不再调 startOfDay，跨过 0 点、换时区时清空
func runWindowCacheSelfTest() -> Bool {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("cub-selftest-window-cache-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    let project = root.appendingPathComponent("projects/-tmp-cache")
    try? fm.createDirectory(at: project, withIntermediateDirectories: true)
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-12 }

    // 时刻都以昨天 23:30（本地时间）为准，往后 40 分钟就跨过 0 点；有一条回复在这之后 5 分钟（还没到它那一分钟时不进速度曲线）
    let calendar = Calendar.current
    guard let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: Date())),
          let base = calendar.date(bySettingHour: 23, minute: 30, second: 0, of: yesterday) else {
        print("失败  算不出日期"); return false
    }
    func minutes(_ m: Double) -> Date { base.addingTimeInterval(m * 60) }
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    func ms(_ d: Date) -> Int64 { Int64((d.timeIntervalSince1970 * 1000).rounded()) }
    func reply(_ id: String, _ time: Date, output: Int, session: String) -> String {
        #"{"type":"assistant","sessionId":"\#(session)","requestId":"req_\#(id)","timestamp":"\#(iso.string(from: time))","message":{"id":"msg_\#(id)","model":"claude-opus-5-5","usage":{"input_tokens":1,"output_tokens":\#(output),"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":0},"speed":"standard"}}}"#
    }
    func ledger(_ start: Date, output: Int, cost: Double, session: String) -> String {
        #"{"type":"cost-state","sessionId":"\#(session)","startTime":\#(ms(start)),"totalCostUSD":\#(cost),"modelUsage":{"claude-opus-5-5":{"inputTokens":2,"outputTokens":\#(output),"cacheReadInputTokens":0,"cacheCreationInputTokens":0,"costUSD":\#(cost)}}}"#
    }
    func price(_ output: Int) -> Double { 4e-6 + Double(output) * 20e-6 }     // Opus 5.5：输入 $4、输出 $20 / 百万
    func write(_ name: String, _ lines: [String]) {
        try? (lines.joined(separator: "\n") + "\n").write(to: project.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
    // A：会话 SZ（只有一本没覆盖到回复的账，后台调用 $0.004）、SA（5 条回复，最后一条在 23:35；账里后台调用 $0.02），一直开着。
    // P、Q：同一个会话 SPQ，都开着、开着的时间重叠（共用会话）。C：会话 SC，已经关掉
    let aOutputs = [1_000, 1_200, 1_300, 1_400, 1_500]
    let aTimes = [-90.0, -20, -5, -1, 5]
    var aLines = zip(aTimes, aOutputs).enumerated().map { reply("a\($0.offset + 1)", minutes($0.element.0), output: $0.element.1, session: "SA") }
    aLines.append(ledger(minutes(-120), output: aOutputs.reduce(0, +), cost: aOutputs.map(price).reduce(0, +) + 0.02, session: "SA"))
    write("SA.jsonl", aLines)
    write("SZ.jsonl", [ledger(minutes(-100), output: 10, cost: 0.004, session: "SZ")])
    write("SPQ.jsonl", [reply("p1", minutes(-40), output: 600, session: "SPQ"), reply("q1", minutes(-25), output: 700, session: "SPQ"),
                        reply("q2", minutes(-10), output: 800, session: "SPQ")])
    write("SC.jsonl", [reply("c1", minutes(-150), output: 900, session: "SC"),
                       ledger(minutes(-180), output: 900, cost: price(900) + 0.01, session: "SC")])

    guard let engine = try? makeCostEngine(roots: [root.appendingPathComponent("projects")],
                                           databaseURL: root.appendingPathComponent("db/efficiency.sqlite"), foreground: true) else {
        print("失败  引擎打不开")
        return false
    }
    engine.backfillSync()
    let tracker = CostTracker(engine: engine)
    tracker.markEngineReady()
    var queries = [WindowQuery(id: "A", sessions: ["SZ", "SA"], start: minutes(-120)),
                   WindowQuery(id: "P", sessions: ["SPQ"], start: minutes(-50)),
                   WindowQuery(id: "Q", sessions: ["SPQ"], start: minutes(-30)),
                   WindowQuery(id: "C", sessions: ["SC"], start: minutes(-180), end: minutes(-120))]
    var groups = [["A", "P", "Q"], ["C"]]
    let original = (queries: queries, groups: groups)
    /// 用缓存算一次，再关掉缓存重算一次：用缓存的结果、这次是不是用了上次的结果、按天的表这次调了几次 startOfDay、和重算的差别
    func step(_ now: Date) -> (result: (stats: [String: WindowStats], totals: [Double]), hit: Bool, dayMisses: Int, diffs: [String]) {
        let before = tracker.cacheCounters()
        let cached = tracker.windowStatsWithTotals(queries, groups: groups, now: now)
        let after = tracker.cacheCounters()
        let fresh = tracker.windowStatsWithTotals(queries, groups: groups, now: now, useCache: false)
        return (cached, after.windowHits == before.windowHits + 1, after.dayMisses - before.dayMisses, windowStatsDifferences(cached, fresh))
    }
    func describe(_ diffs: [String]) -> String { diffs.isEmpty ? "" : "（和重算的不一样：" + diffs.joined(separator: "；") + "）" }

    let s1 = step(base)
    let a = s1.result.stats["A"] ?? WindowStats(), p = s1.result.stats["P"] ?? WindowStats()
    let q = s1.result.stats["Q"] ?? WindowStats(), c = s1.result.stats["C"] ?? WindowStats()
    check("第一次算：从头算（A 5 条回复、后台调用 $0.024，P 1 条、Q 2 条、C 1 条，P 和 Q 共用会话），和关掉缓存重算的一样" + describe(s1.diffs),
          !s1.hit && s1.diffs.isEmpty && a.replies == 5 && abs(a.background - 0.024) < 1e-9 && p.replies == 1 && q.replies == 2
            && c.replies == 1 && p.sharings.count == 1 && q.sharings.count == 1
            && near(a.perMinute.reduce(0, +), price(1_200) + price(1_300) + price(1_400)))
    let s2 = step(base)
    check("同一份数据、同样的窗口再算一次：用上次的结果（关掉缓存重算的那次没动它），和重算的一样；按天的表没有再调 startOfDay" + describe(s2.diffs),
          s2.hit && s2.diffs.isEmpty && s2.dayMisses == 0)
    let s3 = step(minutes(7))
    let a3 = s3.result.stats["A"] ?? WindowStats()
    check("过了 7 分钟、数据没变：用上次的结果；速度曲线跟着挪（23:35 那条回复进了曲线），P、Q 共用那段的终点到了现在；和重算的一样"
          + describe(s3.diffs),
          s3.hit && s3.diffs.isEmpty && near(a3.perMinute[WindowStats.minutes - 3], price(1_500))
            && s3.result.stats["P"]?.sharings.first?.to == minutes(7))
    let s4 = step(minutes(-10))
    check("时钟往回调 10 分钟（还是同一天）：照样用上次的结果，速度曲线和共用那段的终点按新的时刻现算，和重算的一样" + describe(s4.diffs),
          s4.hit && s4.diffs.isEmpty && s4.result.stats["P"]?.sharings.first?.to == minutes(-10))
    groups = [["A", "P", "Q", "C"]]
    let s5 = step(base)
    groups = original.groups
    queries = Array(original.queries.reversed())
    let s6 = step(base)
    queries = original.queries
    queries[0] = WindowQuery(id: "A", sessions: ["SZ", "SA", "SN"], start: minutes(-120))
    let s7 = step(base)
    queries = original.queries
    queries[1] = WindowQuery(id: "P", sessions: ["SPQ"], start: minutes(-50), end: minutes(-5))
    let s8 = step(base)
    queries = original.queries
    check("窗口变了就重算，结果都和重算的一样：要算合计的分组变了、窗口的先后顺序变了、A 换了会话（/clear）、P 关掉了"
          + describe(s5.diffs + s6.diffs + s7.diffs + s8.diffs),
          !s5.hit && !s6.hit && !s7.hit && !s8.hit && (s5.diffs + s6.diffs + s7.diffs + s8.diffs).isEmpty
            && s5.result.totals.count == 1 && s8.result.stats["P"]?.sharings.first?.to == minutes(-5))

    // 会话里来了一条新回复（23:31）：引擎读到新内容，数据版本变了
    if let handle = try? FileHandle(forWritingTo: project.appendingPathComponent("SA.jsonl")) {
        handle.seekToEndOfFile()
        handle.write((reply("a6", minutes(1), output: 1_600, session: "SA") + "\n").data(using: .utf8)!)
        try? handle.close()
    }
    let s9 = step(minutes(2))
    check("会话里来了一条新回复：数据版本变了，重算，新回复算进去了（A 6 条），和重算的一样；按天的表只给新的那条算了一次"
          + describe(s9.diffs),
          !s9.hit && s9.diffs.isEmpty && s9.result.stats["A"]?.replies == 6 && s9.dayMisses == 1)
    let s10 = step(minutes(40))
    check("跨过 0 点（00:10）、数据没变：重算，按天的表清空重建，和重算的一样" + describe(s10.diffs),
          !s10.hit && s10.diffs.isEmpty && s10.dayMisses > 0)

    // 换时区：改这个进程的默认时区（Calendar.current 跟着变），算完改回来
    let originalZone = NSTimeZone.default
    let otherZone = TimeZone(identifier: originalZone.identifier == "Asia/Tokyo" ? "America/New_York" : "Asia/Tokyo")
    var zoneChanged = false
    var s11 = s10, s12 = s10
    if let otherZone {
        NSTimeZone.default = otherZone
        zoneChanged = Calendar.current.timeZone.identifier == otherZone.identifier
        s11 = step(minutes(40))
        NSTimeZone.default = originalZone
        s12 = step(minutes(40))
    }
    check("换时区（\(otherZone?.identifier ?? "?")）：重算、按天的表清空，和重算的一样；换回原来的时区也重算，也一样"
          + describe(s11.diffs + s12.diffs),
          zoneChanged && Calendar.current.timeZone.identifier == originalZone.identifier
            && !s11.hit && s11.diffs.isEmpty && s11.dayMisses > 0 && !s12.hit && s12.diffs.isEmpty)

    // 有个窗口的打开时间晚于现在（00:15 打开，现在 00:10）：等现在过了它的打开时间（00:16），重算
    queries.append(WindowQuery(id: "R", sessions: ["SR"], start: minutes(45)))
    groups[0].append("R")
    let s13 = step(minutes(40))
    let s14 = step(minutes(46))
    check("有个窗口的打开时间晚于现在：等现在过了它的打开时间，重算（没写完的账算给哪个窗口要看它），和重算的一样"
          + describe(s13.diffs + s14.diffs),
          !s13.hit && !s14.hit && (s13.diffs + s14.diffs).isEmpty)
    let s15 = step(minutes(46 + 61))
    check("满一小时从引擎重取一次（数据版本加 1）：重算，和重算的一样" + describe(s15.diffs), !s15.hit && s15.diffs.isEmpty)

    // --dump-windows 的最后一行：刚算过、输入没变时再算一次用了上次的结果，和关掉缓存重算的一样
    let attribution = tracker.windowAttributionCheck(queries, now: minutes(46 + 61))
    let lastLine = windowAttributionText(attribution).split(separator: "\n").last.map(String.init) ?? ""
    check("--dump-windows 的最后一行“缓存与重算一致”打 ✓（用了上次的结果、和重算的一样）" + describe(attribution.cache.differences),
          attribution.cache.matches && lastLine.hasPrefix("  ✓ 缓存与重算一致"))
    return ok
}

// MARK: - 自检：副本不碰正式版的文件（2026-11-10 验收 中-2、轻-10、轻-12）

/// 正式版以外的 Bundle ID 写自己的 windows.json、用自己的摘要运行目录；读不出来的 windows.json 改名留着。只用临时目录
func runCopyFilesSelfTest() -> Bool {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("cub-selftest-copyfiles-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    let dir = root.appendingPathComponent("ClaudeUsageBar")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    let official = dir.appendingPathComponent("windows.json")
    let copies: [String?] = ["local.claude-usage-bar.other", "local.claude-usage-bar.test", nil]
    check("正式版读写 ClaudeUsageBar/windows.json",
          WindowStore.appFileURL(bundleID: AppIdentity.officialBundleID, supportDirectory: root) == official)
    // 正式版的那份还没有：副本不建文件
    let firstNames = copies.map { WindowStore.appFileURL(bundleID: $0, supportDirectory: root)?.lastPathComponent ?? "" }
    check("其他副本、测试副本、没有 Bundle ID 的各写自己的 windows.<Bundle ID>.json（\(firstNames.joined(separator: "、"))）；"
          + "正式版的那份没有时不建文件",
          firstNames == ["windows.local.claude-usage-bar.other.json", "windows.local.claude-usage-bar.test.json",
                         "windows.unbundled.json"]
            && firstNames.allSatisfy { !fm.fileExists(atPath: dir.appendingPathComponent($0).path) })
    // 正式版的那份有了：副本第一次用时拷一份当起点，正式版的那份不动
    let officialText = "[{\"id\":\"w-official\"}]"
    try? officialText.write(to: official, atomically: true, encoding: .utf8)
    let officialDate = (try? fm.attributesOfItem(atPath: official.path)[.modificationDate]) as? Date
    let otherCopy = WindowStore.appFileURL(bundleID: copies[0], supportDirectory: root)
    let seeded = otherCopy.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    check("副本第一次用时从正式版的那份拷一份当起点（内容一样），正式版的那份没变（内容、修改时间）",
          seeded == officialText && (try? String(contentsOf: official, encoding: .utf8)) == officialText
            && ((try? fm.attributesOfItem(atPath: official.path)[.modificationDate]) as? Date) == officialDate)
    // 自己那份有了：正式版的变了也不再拷，不盖掉自己的
    if let otherCopy { try? "[{\"id\":\"w-copy\"}]".write(to: otherCopy, atomically: true, encoding: .utf8) }
    try? "[{\"id\":\"w-official-2\"}]".write(to: official, atomically: true, encoding: .utf8)
    let again = WindowStore.appFileURL(bundleID: copies[0], supportDirectory: root)
    check("自己那份已经有了就不再拷：正式版的那份变了，自己的不跟着变",
          again == otherCopy && again.flatMap { try? String(contentsOf: $0, encoding: .utf8) } == "[{\"id\":\"w-copy\"}]")
    // 读不出来的 windows.json：可写时改名留着，当成没有窗口；只读时不动（这几项不写那行日志）
    WindowStore.logsUnreadable = false
    defer { WindowStore.logsUnreadable = true }
    let broken = dir.appendingPathComponent("windows.broken.json")
    try? "这不是 JSON".write(to: broken, atomically: true, encoding: .utf8)
    let readOnlyStore = WindowStore(fileURL: broken, readOnly: true)
    let untouched = fm.fileExists(atPath: broken.path)
        && ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).allSatisfy { !$0.hasPrefix("windows.broken.json.bad-") }
    check("只读时读不出来的 windows.json 不动（当成没有窗口）", readOnlyStore.windows.isEmpty && untouched)
    let store = WindowStore(fileURL: broken)
    let kept = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("windows.broken.json.bad-") }
    let keptText = kept.first.flatMap { try? String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8) }
    check("可写时读不出来的 windows.json 改名成 windows.broken.json.bad-<时间> 留着（内容不变），原来的位置空出来，当成没有窗口"
          + "（\(kept.first ?? "没有改名")）",
          store.windows.isEmpty && !fm.fileExists(atPath: broken.path) && kept.count == 1 && keptText == "这不是 JSON")
    // 文件在、但读不了（比如权限是 000）：同样改名留着，当成没有窗口（原来当成空的，下次存盘就盖掉）
    let locked = dir.appendingPathComponent("windows.locked.json")
    try? "[]".write(to: locked, atomically: true, encoding: .utf8)
    try? fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
    let lockedStore = WindowStore(fileURL: locked)
    let lockedKept = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("windows.locked.json.bad-") }
    for name in lockedKept { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dir.appendingPathComponent(name).path) }
    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path)
    check("文件在、但读不了（权限 000）：可写时同样改名留着，当成没有窗口（\(lockedKept.first ?? "没有改名")）",
          lockedStore.windows.isEmpty && !fm.fileExists(atPath: locked.path) && lockedKept.count == 1)
    // 同一秒里又坏了一次：加序号，前一份照样留着
    let twice = dir.appendingPathComponent("windows.twice.json"), stamp = Date(timeIntervalSince1970: 1_800_000_000)
    try? "第一份".write(to: twice, atomically: true, encoding: .utf8)
    let first = WindowStore.keepUnreadable(twice, readOnly: false, now: stamp)
    try? "第二份".write(to: twice, atomically: true, encoding: .utf8)
    let second = WindowStore.keepUnreadable(twice, readOnly: false, now: stamp)
    check("同一秒里又读不出来一次：加序号改名，前一份照样留着（\(second?.lastPathComponent ?? "没有改名")）",
          first != nil && second != nil && second?.lastPathComponent == (first?.lastPathComponent ?? "") + "-2"
            && first.flatMap { try? String(contentsOf: $0, encoding: .utf8) } == "第一份"
            && second.flatMap { try? String(contentsOf: $0, encoding: .utf8) } == "第二份")
    // 摘要的运行目录：各用各的，App 启动时只删自己的
    let runNames = ([AppIdentity.officialBundleID] + copies).map { SummaryRunner.runDirectoryName(bundleID: $0) }
    check("摘要的运行目录：正式版 run，副本 run-<Bundle ID>（\(runNames.joined(separator: "、"))），各不相同",
          runNames == ["run", "run-local.claude-usage-bar.other", "run-local.claude-usage-bar.test", "run-unbundled"])
    let base = root.appendingPathComponent("ClaudeUsageBar-summary")
    for name in runNames { try? fm.createDirectory(at: base.appendingPathComponent(name), withIntermediateDirectories: true) }
    SummaryWorkspace.cleanLeftovers(base: base, bundleID: "local.claude-usage-bar.test")
    let left = Set((try? fm.contentsOfDirectory(atPath: base.path)) ?? [])
    check("App 启动时只删自己的运行目录：测试副本启动，正式版和其他副本正在用的还在",
          left == Set(runNames).subtracting(["run-local.claude-usage-bar.test"]))
    print(ok ? "副本不碰正式版的文件全部通过" : "副本不碰正式版的文件有失败")
    return ok
}
