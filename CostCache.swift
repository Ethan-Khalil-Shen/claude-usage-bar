// CostCache.swift：金额摘要的缓存，和引擎回填完之前金额怎么显示（删旧代码第 4 步 a–c，2026-11-06）。
//
// 引擎第一次回填完之前（全新安装、库被删、升级时重建，要从头读一遍，1–2 分钟；平常启动补读约 0.02 秒）没有数可显示。
// 以前这段时间用旧的读文件代码算，旧代码删掉以后：
// - a. 每次用引擎算完金额，把下拉菜单和菜单栏要显示的摘要（最近 7 天每天的日期、金额、token 数、回复数、后台调用）
//      存进偏好设置（键 costSummaryCache，一段 JSON）。和上次写的一样就不写。
//      存在偏好设置、不进引擎的库：要的就是库在重建时也读得到；也就不用改库的结构。
// - b. 回填期间显示存下的摘要，标“更新中”；存的不是今天的，“今天”只标“更新中”，不显示旧数字。
// - c. 从没存过（全新安装）显示“读取中…”；窗口用量面板卡片上的金额也一样（Panel.swift 的 PanelCostNotice）。
// 摘要里记下库结构版本、App 可执行文件的 SHA-256、价格表的 SHA-256 和时区：有一样和现在的不一致，就当作从没存过，
// 免得显示旧算法、旧价格算出的数。可执行文件的哈希只在第一次用到时算一次（CostCacheIdentity.current）。
// 回填卡住（连续 60 秒没读完任何文件，或者 5 分钟还没读完，BackfillLimits）、或者引擎打不开库：醒目提示（菜单栏“⚠”），
// 不一直显示“更新中”“读取中…”。
// 文件末尾是这一组自检。

import AppKit
import CryptoKit
import SQLite3
import TokenEfficiencyCore

// MARK: - 存下的摘要

/// 摘要里的一天
struct CostCacheDay: Codable, Equatable, Sendable {
    var day: String             // 本地日期 yyyy-MM-dd（按存的时候的时区）
    var total: Double
    var tokens: Int
    var replies: Int
    var background: Double
}

/// 存进偏好设置的那一份（JSON）
struct CostCache: Codable, Equatable, Sendable {
    static let defaultsKey = "costSummaryCache"
    static let currentFormat = 1

    var format: Int
    var engineSchema: Int       // 引擎的库结构版本
    var appBuild: String        // App 可执行文件 SHA-256 的前 16 位
    var priceTable: String      // 价格表 SHA-256 的前 16 位
    var timeZone: String        // 存的时候的时区
    var savedAt: Date
    var days: [CostCacheDay]    // 7 天，最早的在前，最后一项是存的那天

    init(summary: CostSummary, identity: CostCacheIdentity, timeZone: TimeZone, now: Date) {
        format = Self.currentFormat
        engineSchema = identity.engineSchema
        appBuild = identity.appBuild
        priceTable = identity.priceTable
        self.timeZone = timeZone.identifier
        savedAt = now
        days = summary.days.map {
            CostCacheDay(day: Self.dayString($0.day, timeZone: timeZone), total: Self.rounded($0.total), tokens: $0.tokens,
                         replies: $0.replies, background: Self.rounded($0.background))
        }
    }

    /// 金额存到百万分之一美元。同样的回复，每次启动加起来的先后可能不同（字典的遍历顺序每个进程都不一样，开发笔记坑 1.9），
    /// 合计的最后几位差一点浮点误差；不取整的话，每次启动都会把一样的数重写一遍（2026-11-06 测试副本上看到的）
    static func rounded(_ dollars: Double) -> Double { (dollars * 1_000_000).rounded() / 1_000_000 }

    /// 除了存的时间，内容一样（一样就不重写）
    func sameContent(as other: CostCache) -> Bool {
        var a = self, b = other
        a.savedAt = .distantPast
        b.savedAt = .distantPast
        return a == b
    }

    /// 每一天的数，按当天 0 点（本地时区）
    func figuresByDay(timeZone: TimeZone = .current) -> [Date: DayFigures] {
        var result: [Date: DayFigures] = [:]
        for d in days {
            guard let date = Self.date(fromDayString: d.day, timeZone: timeZone) else { continue }
            result[date] = DayFigures(day: date, total: d.total, tokens: d.tokens, replies: d.replies,
                                      background: d.background)
        }
        return result
    }

    /// 今天的数：存的就是今天的才有；存的是昨天或更早的，就是 nil（“今天”只标“更新中”，不显示旧数字）
    func todayFigures(now: Date, timeZone: TimeZone = .current) -> DayFigures? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return figuresByDay(timeZone: timeZone)[calendar.startOfDay(for: now)]
    }

    /// 近 7 天的合计（2026-11-07 用户定）：存的是今天的才有（存下的 7 天就是现在的 7 天）；存的是昨天或更早的是 nil，
    /// 下拉菜单的表头不写合计（今天的数还没有，存下的 7 天也不是现在的 7 天）
    func weekTotal(now: Date, timeZone: TimeZone = .current) -> Double? {
        guard todayFigures(now: now, timeZone: timeZone) != nil else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = calendar.startOfDay(for: now)
        guard let first = calendar.date(byAdding: .day, value: -6, to: today) else { return nil }
        return figuresByDay(timeZone: timeZone).filter { $0.key >= first && $0.key <= today }
            .sorted { $0.key < $1.key }.reduce(0) { $0 + $1.value.total }
    }

    static func dayString(_ date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func date(fromDayString s: String, timeZone: TimeZone) -> Date? {
        let parts = s.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    enum Check: Equatable {
        case usable(CostCache)
        case missing
        case unusable(String)     // 原因（只说哪一项不一致，不写金额）
    }

    /// 启动时读到的那一份能不能用：读不出来、或者版本有一样和现在的不一致，就当作从没存过
    static func check(_ data: Data?, identity: CostCacheIdentity, timeZone: TimeZone) -> Check {
        guard let data else { return .missing }
        guard let cache = try? decoder().decode(CostCache.self, from: data) else { return .unusable("读不出来") }
        if cache.format != currentFormat { return .unusable("格式版本是 \(cache.format)，现在是 \(currentFormat)") }
        if cache.engineSchema != identity.engineSchema {
            return .unusable("库结构版本是 \(cache.engineSchema)，现在是 \(identity.engineSchema)")
        }
        if cache.appBuild != identity.appBuild { return .unusable("存的时候是另一个版本的 App") }
        if cache.priceTable != identity.priceTable { return .unusable("价格表变了") }
        if cache.timeZone != timeZone.identifier { return .unusable("时区变了（\(cache.timeZone) → \(timeZone.identifier)）") }
        if cache.days.count != 7 { return .unusable("天数不对（\(cache.days.count) 天）") }
        return .usable(cache)
    }
}

// MARK: - 这一份 App 的“版本”

/// 摘要要和哪一份 App 对得上：库结构版本 + App 可执行文件的哈希 + 价格表的哈希
struct CostCacheIdentity: Equatable, Sendable {
    var engineSchema: Int
    var appBuild: String
    var priceTable: String

    /// 这一份 App 的：第一次用到时算一次（读一遍约 4 MB 的可执行文件、算 SHA-256，几毫秒），之后一直用这一份，
    /// 不在每 30 秒的金额比较里重算。static let 只初始化一次（线程安全）
    static let current: CostCacheIdentity = {
        computations.add()
        return CostCacheIdentity(engineSchema: TokenEfficiencyEngine.schemaVersion,
                                 appBuild: executableFingerprint(), priceTable: priceTableFingerprint())
    }()

    /// 自检用：current 算了几次（应该是 1）
    static let computations = CallCounter()

    /// App 可执行文件 SHA-256 的前 16 位。引擎是静态编进 App 的：引擎、合并规则、价格表哪一样改了，这个都会变。
    /// 读不到时每次启动给一个不一样的值，存下的摘要就永远对不上（当作从没存过）
    static func executableFingerprint(_ url: URL? = Bundle.main.executableURL) -> String {
        guard let url, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return "unknown-" + UUID().uuidString
        }
        return hexPrefix(SHA256.hash(data: data))
    }

    /// 价格表 SHA-256 的前 16 位：每个模型的各项价格、快速模式价格、Haiku 5.5 长提示的价格、网页搜索单价和几个倍数，
    /// 按固定顺序拼起来算。价格一改就变（可执行文件的哈希也会变；单独记一份，以后价格表改成从文件读也照样管用）
    static func priceTableFingerprint(prices: [String: ModelPrice] = modelPrices,
                                      fast: [String: (input: Double, output: Double)] = fastModePrices,
                                      multipliers: [Double] = [cacheWrite5mMultiplier, cacheWrite1hMultiplier,
                                                               usOnlyMultiplier, webSearchUSD]) -> String {
        var lines = prices.sorted { $0.key < $1.key }.map { id, p in
            "model \(id) \(p.name) input=\(p.input) output=\(p.output) cacheRead=\(p.cacheReadRate) us=\(p.usOnlySurcharge)"
        }
        lines += fast.sorted { $0.key < $1.key }.map { "fast \($0.key) input=\($0.value.input) output=\($0.value.output)" }
        lines.append("haiku55Long threshold=\(haiku55LongPrompt.threshold) input=\(haiku55LongPrompt.input) "
                     + "output=\(haiku55LongPrompt.output)")
        lines.append("multipliers " + multipliers.map { "\($0)" }.joined(separator: " "))
        return hexPrefix(SHA256.hash(data: Data(lines.joined(separator: "\n").utf8)))
    }

    private static func hexPrefix(_ digest: SHA256.Digest) -> String {
        String(digest.map { String(format: "%02x", $0) }.joined().prefix(16))
    }
}

/// 线程安全的计数（自检用）
final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

// MARK: - 读写偏好设置

/// 存摘要用的偏好设置。App 里就是 UserDefaults；自检用只在内存里的字典
/// （自检不用临时的设置域：清空以后 ~/Library/Preferences 里照样留下一个空的 plist，开发笔记坑 1.16）
protocol CostCacheDefaults: AnyObject {
    func data(forKey defaultName: String) -> Data?
    func set(_ value: Any?, forKey defaultName: String)
}

extension UserDefaults: CostCacheDefaults {}

final class MemoryCostCacheDefaults: CostCacheDefaults {
    var values: [String: Data] = [:]
    func data(forKey defaultName: String) -> Data? { values[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value as? Data }
}

/// App 里的那一份：启动时读一次（核对版本），每次引擎算完金额时比一下，变了才写
@MainActor
final class CostCacheStore {
    private let defaults: CostCacheDefaults
    private let identity: CostCacheIdentity
    /// 启动时读到的、核对过能用的摘要（回填期间显示它）；没有、或对不上，就是 nil
    private(set) var cache: CostCache?
    /// 最近一次写进去的（或启动时读到、能用的那一份）：内容一样就不再写
    private var lastWritten: CostCache?
    /// 自检用：写了几次
    private(set) var writes = 0

    init(defaults: CostCacheDefaults = UserDefaults.standard, identity: CostCacheIdentity = .current,
         timeZone: TimeZone = .current, logsProblems: Bool = true) {
        self.defaults = defaults
        self.identity = identity
        switch CostCache.check(defaults.data(forKey: CostCache.defaultsKey), identity: identity, timeZone: timeZone) {
        case .usable(let cache):
            self.cache = cache
            lastWritten = cache
        case .missing:
            break
        case .unusable(let reason):
            if logsProblems { NSLog("ClaudeUsageBar：存下的金额摘要不能用（%@），当作从没存过", reason) }
        }
    }

    /// 引擎算完一次金额以后调用。和上次写的一样就不写
    func save(_ summary: CostSummary, now: Date, timeZone: TimeZone = .current) {
        let next = CostCache(summary: summary, identity: identity, timeZone: timeZone, now: now)
        if let lastWritten, lastWritten.sameContent(as: next) { return }
        guard let data = try? CostCache.encoder().encode(next) else { return }
        defaults.set(data, forKey: CostCache.defaultsKey)
        lastWritten = next
        writes += 1
    }
}

// MARK: - 回填期间怎么显示

/// 引擎回填多久算超时（2026-11-07 用户定；原来是从启动算起 3 分钟）：连续 60 秒没读完任何文件，或者从开始算超过 5 分钟。
/// 依据（2026-11-07 实测：照 App 的设置，在会话记录的快照上从头回填两次）：201 个文件、3.4 GB，83.9、82.8 秒；两个文件读完之间
/// 最长隔 1.9 秒，最大的文件（309 MB）1.8 秒。时间都按开机以来醒着的秒数（systemUptime）算，回填时合上盖子睡眠不算进去
struct BackfillLimits: Equatable, Sendable {
    var stall: TimeInterval         // 连续多久没读完任何文件
    var total: TimeInterval         // 从开始算最多多久
    static let standard = BackfillLimits(stall: 60, total: 300)

    enum Reason: Equatable, Sendable { case stalled, tooLong }

    /// 这次启动用的时长。正式版一律 standard；只有测试副本认两个启动参数，在屏幕上看超时的样子：
    /// `--test-backfill-timeout <秒>` 改总时长（卡住的时长也不超过它）；`--test-backfill-stall <秒>`（2026-11-07 加）只改卡住的时长，
    /// 总时长不变。只给总时长的话卡住和总时长同时到、按总时长报，测不到卡住那一条，所以分开。
    /// 正式版、其他 Bundle ID 的副本、拷到 .app 外面跑的草稿（没有 Bundle ID）都不认。写成带 Bundle ID 和参数的函数，自检里能换着试
    static func forLaunch(bundleID: String?, arguments: [String]) -> BackfillLimits {
        guard bundleID == TestCopy.bundleID else { return .standard }
        func seconds(_ flag: String) -> TimeInterval? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count,
                  let value = TimeInterval(arguments[i + 1]), value.isFinite, value > 0 else { return nil }
            return value
        }
        var limits = standard
        if let total = seconds("--test-backfill-timeout") { limits = BackfillLimits(stall: min(total, standard.stall), total: total) }
        if let stall = seconds("--test-backfill-stall") { limits.stall = stall }
        return limits
    }

    /// 超时了没有（三个时间都是 systemUptime；还没读完过文件时 lastProgressAt 是 nil，从开始算）；没超时的话，最晚什么时候再看一次
    func verdict(startedAt: TimeInterval, lastProgressAt: TimeInterval?, now: TimeInterval)
        -> (reason: Reason?, nextCheck: TimeInterval) {
        let totalDeadline = startedAt + total
        let stallDeadline = (lastProgressAt ?? startedAt) + stall
        if now >= totalDeadline { return (.tooLong, now) }
        if now >= stallDeadline { return (.stalled, now) }
        return (nil, min(totalDeadline, stallDeadline))
    }

    /// 日志里那一句：“60 秒没读完任何文件”“5 分钟还没完成”
    func logText(_ reason: Reason) -> String {
        reason == .stalled ? "\(Int(stall)) 秒没读完任何文件" : "\(intervalText(seconds: Int(total)))还没完成"
    }
}

/// 测试副本的实机截图放哪（启动参数 `--test-snapshots <文件夹>`，2026-11-07）：只有测试副本认，正式版、其他 Bundle ID、
/// 没有 Bundle ID 的草稿都是 nil。用法见 main.swift 的 writeTestSnapshotIfChanged
func testSnapshotDirectory(bundleID: String?, arguments: [String]) -> URL? {
    guard bundleID == TestCopy.bundleID, let i = arguments.firstIndex(of: "--test-snapshots"), i + 1 < arguments.count,
          !arguments[i + 1].isEmpty, !arguments[i + 1].hasPrefix("--") else { return nil }
    return URL(fileURLWithPath: (arguments[i + 1] as NSString).expandingTildeInPath, isDirectory: true)
}

/// 超时的规则，提示里用（按 standard 写，测试参数不改这几个字）
let costTimeoutRule = "引擎 \(Int(BackfillLimits.standard.stall)) 秒没读完任何文件，或者 \(Int(BackfillLimits.standard.total) / 60) 分钟还没读完"

/// 存的不是今天的时，下拉菜单的说明里多一句：为什么表头没有近 7 天的合计（2026-11-07）
let costNoWeekTotalNote = "今天的数还没有，近 7 天合计等读完再显示。"

/// 下拉菜单里超时的提示
let costTimeoutNotice = "⚠ 金额还没读出来（\(costTimeoutRule)；平常 1–2 分钟就读完）。可以退出 App 再打开；"
    + "还不行，请确认磁盘有足够空间，并且 ~/.claude/projects 可以读取。"

/// 金额这一段现在显示什么
enum CostDisplay {
    /// 算好的（引擎的）
    case fresh(CostSummary)
    /// 引擎还在回填：先显示存下的摘要（cache），没有就“读取中…”；timedOut：回填卡住了（BackfillLimits）
    case pending(cache: CostCache?, timedOut: Bool)
    /// 引擎打不开库（比如库的结构版本比 App 新、库文件坏了）
    case unavailable(reason: String)
    /// 回填完以后读库出错（比如磁盘满、I/O 错误；2026-11-10 验收 中-1）：不显示数字（原来会悄悄变成 $0），下次刷新再试
    case readFailed(reason: String)
}

/// 引擎还在回填时，下拉菜单里写的状态：存过摘要是“更新中”，从没存过是“读取中…”；超时以后一律“⚠ 读取超时”
func pendingStateText(hasCache: Bool, timedOut: Bool) -> String {
    timedOut ? "⚠ 读取超时" : (hasCache ? "更新中" : "读取中…")
}

/// 引擎还在回填时，下拉菜单里灰掉的“每日明细”那一项（按模型、按计费项的明细回填完才有）
func pendingDetailTitle(hasCache: Bool, timedOut: Bool) -> String {
    "每日明细（\(pendingStateText(hasCache: hasCache, timedOut: timedOut))）"
}

/// 菜单栏标题里金额那一段（接在百分比后面；关了“在菜单栏显示今天的花费”就不加）
func menuBarCostText(_ display: CostDisplay, now: Date) -> String {
    switch display {
    case .fresh(let summary):
        return " · " + moneyText(summary.today.total)
    case .pending(let cache, let timedOut):
        if timedOut { return " · ⚠" }
        if let today = cache?.todayFigures(now: now) { return " · " + moneyText(today.total) + "…" }
        return " · …"
    case .unavailable, .readFailed:
        return " · ⚠"
    }
}

/// 鼠标提示里金额那一行
func costTooltipText(_ display: CostDisplay, now: Date) -> String {
    switch display {
    case .fresh(let summary):
        return "今天按 API 标价折算 \(moneyText(summary.today.total))（本机 Claude Code）"
    case .pending(let cache, let timedOut):
        if timedOut { return "⚠ 金额读取超时：\(costTimeoutRule)。可以退出 App 再打开" }
        if let cache, let today = cache.todayFigures(now: now) {
            return "今天按 API 标价折算 \(moneyText(today.total))（更新中：这是 \(shortClock(cache.savedAt)) 存的数，"
                + "引擎读完会话记录就换成最新的）"
        }
        return cache == nil ? "今天的花费：读取中…（要把会话记录读一遍，1–2 分钟）" : "今天的花费：更新中（引擎在读会话记录）"
    case .unavailable(let reason):
        return "⚠ 金额读不出来：引擎打不开库（\(reason)）"
    case .readFailed(let reason):
        return "⚠ 金额读不出来：读库出错（\(reason)），下次刷新再试"
    }
}

/// 读屏的那一句（接在“Claude 5 小时用量 N%”后面）
func costSpokenText(_ display: CostDisplay, now: Date) -> String {
    switch display {
    case .fresh(let summary):
        return "，今天折合 \(moneyText(summary.today.total))"
    case .pending(let cache, let timedOut):
        if timedOut { return "，金额读取超时" }
        if let today = cache?.todayFigures(now: now) { return "，今天折合 \(moneyText(today.total))，更新中" }
        return cache == nil ? "，金额读取中" : "，今天的花费更新中"
    case .unavailable, .readFailed:
        return "，金额读不出来"
    }
}

/// 下拉菜单金额那一段：引擎还在回填（b、c；超时时最上面加一行醒目的提示）
@MainActor
func pendingCostSectionRows(cache: CostCache?, timedOut: Bool, now: Date) -> [NSView] {
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: now)
    let days = (0..<7).reversed().compactMap { calendar.date(byAdding: .day, value: -$0, to: today) }   // 最早的在前
    let figures = cache?.figuresByDay() ?? [:]
    // 超时以后哪里都不再写“更新中”“读取中…”：表头换成“⚠ 读取超时”，存下的今天的数标“存的数”，没有的写“—”
    let state = pendingStateText(hasCache: cache != nil, timedOut: timedOut)
    // 近 7 天的合计（2026-11-07 用户定）：存的是今天的，回填中写“近 7 天 $X · 更新中”；存的是昨天或更早的不写，说明里写为什么。
    // 超时以后表头照旧“近 7 天 · ⚠ 读取超时”：加上合计放不下（预览图里截成了“⚠ 读…”），存的数在下面每天那几行里
    let week = cache?.weekTotal(now: now)
    let shownWeek = timedOut ? nil : week
    let detail = cache == nil ? state : (shownWeek.map { "近 7 天 \(moneyText($0)) · \(state)" } ?? "近 7 天 · \(state)")
    var rows: [NSView] = [HeaderRow(title: "API 等值花费", detail: detail)]
    if timedOut { rows.append(NoteRow(costTimeoutNotice, color: .labelColor, size: 12)) }
    rows.append(CostTodayRow(figures[today], pending: timedOut ? (figures[today] == nil ? "—" : "存的数") : state))
    if cache != nil {
        let maxTotal = days.compactMap { figures[$0]?.total }.max() ?? 0
        rows += days.reversed().map {
            DayCostRow(figures[$0], date: $0, maxTotal: maxTotal, now: now, missingToday: timedOut ? "—" : state) as NSView
        }
    }
    let note: String
    if let cache {
        // “今天 / 昨天”直接接在“先显示”后面；“11/4 周三”这种以数字开头的，中间空一格
        let day = dayLabel(cache.savedAt, now: now)
        let saved = (day.first?.isNumber == true ? " " : "") + "\(day) \(shortClock(cache.savedAt))"
        note = (timedOut ? "先显示\(saved) 存的数，可能不是最新的。" : "更新中：先显示\(saved) 存的数，引擎读完会话记录就换成最新的。")
            + (week == nil ? costNoWeekTotalNote : "")      // 存的不是今天的；超时、存的是今天的不加这句
    } else {
        note = timedOut ? "还没有能显示的数。"
            : "读取中：第一次打开、或者引擎的库要重建时，要把会话记录从头读一遍，1–2 分钟，读完就显示金额。"
    }
    rows.append(NoteRow(note))
    return rows
}

/// 下拉菜单金额那一段：引擎打不开库
@MainActor
func unavailableCostSectionRows(reason: String) -> [NSView] {
    [HeaderRow(title: "API 等值花费", detail: "⚠ 读不出来"),
     NoteRow("⚠ 引擎打不开库（\(reason)），金额先不显示。请确认用的是最新版 App，并检查磁盘空间后重新打开。", color: .labelColor, size: 12)]
}

/// 下拉菜单金额那一段：读库出错（2026-11-10 验收 中-1）
@MainActor
func readFailedCostSectionRows(reason: String) -> [NSView] {
    [HeaderRow(title: "API 等值花费", detail: "⚠ 读不出来"),
     NoteRow("⚠ 读库出错（\(reason)），金额先不显示，App 下次刷新会再读。一直这样的话，请检查磁盘空间后重新打开 App。",
             color: .labelColor, size: 12)]
}

// MARK: - 自检

/// 一个视图里所有文字（自检用）
@MainActor
func allTexts(in view: NSView) -> [String] {
    var result: [String] = []
    if let field = view as? NSTextField { result.append(field.stringValue) }
    for sub in view.subviews { result += allTexts(in: sub) }
    return result
}

/// 自检「回填期间的金额显示」（2026-11-06 加）：摘要的存取和版本核对、菜单栏、下拉菜单、面板、引擎回填完之前不算
@MainActor
func runCostCacheSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    let tz = TimeZone.current
    let identity = CostCacheIdentity(engineSchema: TokenEfficiencyEngine.schemaVersion, appBuild: "0123456789abcdef",
                                     priceTable: CostCacheIdentity.priceTableFingerprint())
    let now = Date()
    let calendar = Calendar.current
    let earlierToday = max(calendar.startOfDay(for: now), now.addingTimeInterval(-2 * 3600))
    let summary = sampleCostSummary(now: now)

    // 1. 格式
    let cache = CostCache(summary: summary, identity: identity, timeZone: tz, now: earlierToday)
    let data = (try? CostCache.encoder().encode(cache)) ?? Data()
    let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    let dayKeys = ((object?["days"] as? [[String: Any]])?.first.map { Set($0.keys) }) ?? []
    let decoded = try? CostCache.decoder().decode(CostCache.self, from: data)
    check("摘要的格式：七个键（format、engineSchema、appBuild、priceTable、timeZone、savedAt、days），days 有 7 天、"
          + "每天五个数（day、total、tokens、replies、background），存进去再读出来一样",
          Set(object?.keys.map { $0 } ?? []) == ["format", "engineSchema", "appBuild", "priceTable", "timeZone", "savedAt", "days"]
            && (object?["days"] as? [Any])?.count == 7
            && dayKeys == ["day", "total", "tokens", "replies", "background"]
            && decoded.map { $0.sameContent(as: cache) && $0.days == cache.days } == true)

    // 2. 变了才写
    let memory = MemoryCostCacheDefaults()
    let store = CostCacheStore(defaults: memory, identity: identity, timeZone: tz, logsProblems: false)
    store.save(summary, now: now)
    store.save(summary, now: now.addingTimeInterval(30))
    store.save(summary, now: now.addingTimeInterval(60))
    let writesWhenSame = store.writes
    // 下次启动重新算出来的：数一样，只是加起来的先后不同，最后几位差一点浮点误差
    var noisy = summary
    noisy.days[noisy.days.count - 1].replyCost.input += 1e-12
    noisy.days[noisy.days.count - 2].background += 1e-12
    let reopenedStore = CostCacheStore(defaults: memory, identity: identity, timeZone: tz, logsProblems: false)
    reopenedStore.save(noisy, now: now.addingTimeInterval(120))
    var changed = summary
    changed.days[changed.days.count - 1].replies += 1
    store.save(changed, now: now.addingTimeInterval(90))
    check("变了才写：同一份金额隔 30 秒存三次，只写了 1 次（存的时间不算）；下次启动算出的数只差浮点误差（1e-12 美元），"
          + "不重写；多了一次回复再存，写到第 2 次",
          writesWhenSame == 1 && reopenedStore.cache != nil && reopenedStore.writes == 0 && store.writes == 2
            && memory.values[CostCache.defaultsKey] != nil)

    // 3. 启动时核对
    func reopened(_ c: CostCache, identity id: CostCacheIdentity = identity, timeZone: TimeZone = tz) -> CostCache? {
        let m = MemoryCostCacheDefaults()
        m.values[CostCache.defaultsKey] = try? CostCache.encoder().encode(c)
        return CostCacheStore(defaults: m, identity: id, timeZone: timeZone, logsProblems: false).cache
    }
    check("启动时：版本都对得上的摘要能用", reopened(cache) != nil)
    var wrongFormat = cache
    wrongFormat.format = CostCache.currentFormat + 1
    var wrongSchema = cache
    wrongSchema.engineSchema += 1
    var wrongBuild = cache
    wrongBuild.appBuild = "fedcba9876543210"
    var wrongPrices = cache
    wrongPrices.priceTable = "0000000000000000"
    let otherZone = TimeZone(identifier: tz.identifier == "Asia/Tokyo" ? "Europe/London" : "Asia/Tokyo") ?? tz
    check("格式版本、库结构版本、App 版本、价格表、时区，有一样对不上就当作从没存过",
          reopened(wrongFormat) == nil && reopened(wrongSchema) == nil && reopened(wrongBuild) == nil
            && reopened(wrongPrices) == nil && reopened(cache, timeZone: otherZone) == nil)
    let broken = MemoryCostCacheDefaults()
    broken.values[CostCache.defaultsKey] = Data("{不是 JSON".utf8)
    check("存的东西读不出来：当作从没存过",
          CostCacheStore(defaults: broken, identity: identity, timeZone: tz, logsProblems: false).cache == nil
            && CostCache.check(broken.values[CostCache.defaultsKey], identity: identity, timeZone: tz) == .unusable("读不出来"))

    // 4. 版本本身
    let a = CostCacheIdentity.current, b = CostCacheIdentity.current, c = CostCacheIdentity.current
    check("可执行文件的哈希只算一次：取了三次是同一份，只算了 1 次；是 16 位十六进制",
          a == b && b == c && CostCacheIdentity.computations.value == 1
            && a.appBuild.count == 16 && a.appBuild.allSatisfy { $0.isHexDigit })
    var cheaper = modelPrices
    if let p = cheaper["claude-opus-5-5"] {
        cheaper["claude-opus-5-5"] = ModelPrice(name: p.name, input: p.input - 1, output: p.output,
                                                cacheReadRate: p.cacheReadRate, usOnlySurcharge: p.usOnlySurcharge)
    }
    let base = CostCacheIdentity.priceTableFingerprint()
    check("价格表的哈希跟着价格变：改一个模型的输入价、改一个倍数，都不一样；不改就一样",
          base == CostCacheIdentity.priceTableFingerprint()
            && base != CostCacheIdentity.priceTableFingerprint(prices: cheaper)
            && base != CostCacheIdentity.priceTableFingerprint(multipliers: [1.25, 2.0, 1.2, 0.01]))

    // 5. 菜单栏和提示
    let yesterday = calendar.date(byAdding: .day, value: -1, to: now) ?? now
    let oldCache = CostCache(summary: sampleCostSummary(now: yesterday), identity: identity, timeZone: tz, now: yesterday)
    let todayTotal = moneyText(summary.today.total)
    check("菜单栏：回填完「 · \(todayTotal)」；回填中存的是今天的「 · \(todayTotal)…」；存的是昨天的、从没存过「 · …」；"
          + "超时、引擎打不开库「 · ⚠」",
          menuBarCostText(.fresh(summary), now: now) == " · " + todayTotal
            && menuBarCostText(.pending(cache: cache, timedOut: false), now: now) == " · " + todayTotal + "…"
            && menuBarCostText(.pending(cache: oldCache, timedOut: false), now: now) == " · …"
            && menuBarCostText(.pending(cache: nil, timedOut: false), now: now) == " · …"
            && menuBarCostText(.pending(cache: cache, timedOut: true), now: now) == " · ⚠"
            && menuBarCostText(.unavailable(reason: "测试"), now: now) == " · ⚠")
    check("鼠标提示：回填中写“更新中”，从没存过写“读取中…”，超时写“读取超时”，打不开库写原因",
          costTooltipText(.pending(cache: cache, timedOut: false), now: now).contains("更新中")
            && costTooltipText(.pending(cache: nil, timedOut: false), now: now).contains("读取中…")
            && costTooltipText(.pending(cache: nil, timedOut: true), now: now).contains("读取超时")
            && costTooltipText(.unavailable(reason: "库的结构版本比 App 新"), now: now).contains("库的结构版本比 App 新"))

    // 6. 下拉菜单（第 0 行是表头，第 1 行是“今天”那一块，后面是每天一行，最新的在前）
    let oldRows = pendingCostSectionRows(cache: oldCache, timedOut: false, now: now)
    let oldYesterday = oldCache.figuresByDay()[calendar.startOfDay(for: yesterday)].map { moneyText($0.total) } ?? "?"
    let oldTodayBlock = oldRows.count > 1 ? allTexts(in: oldRows[1]) : []
    let oldYesterdayRow = oldRows.count > 3 ? allTexts(in: oldRows[3]) : []
    let oldNote = oldRows.last.map { allTexts(in: $0) } ?? []
    check("下拉菜单，存的是昨天的：表头“近 7 天 · 更新中”、不写合计，说明里写为什么；今天那一块只写“更新中”、没有任何金额；"
          + "昨天那一行是存下的 \(oldYesterday)",
          allTexts(in: oldRows[0]).contains("近 7 天 · 更新中") && oldCache.weekTotal(now: now) == nil
            && oldNote.contains { $0.contains(costNoWeekTotalNote) } && oldTodayBlock.contains("更新中")
            && !oldTodayBlock.contains { $0.contains("$") } && oldYesterdayRow.contains(oldYesterday))
    let todayRows = pendingCostSectionRows(cache: cache, timedOut: false, now: now)
    let todayBlock = todayRows.count > 1 ? allTexts(in: todayRows[1]) : []
    let weekText = moneyText(summary.weekTotal)
    let todayNote = todayRows.last.map { allTexts(in: $0) } ?? []
    check("下拉菜单，存的是今天的：表头“近 7 天 \(weekText) · 更新中”（存下的 7 天加起来，和回填完的一样）；"
          + "今天那一块是存下的 \(todayTotal)，标“今天 · 更新中”",
          allTexts(in: todayRows[0]).contains("近 7 天 \(weekText) · 更新中")
            && cache.weekTotal(now: now).map { abs($0 - summary.weekTotal) < 0.000_01 } == true
            && !todayNote.contains { $0.contains(costNoWeekTotalNote) }
            && todayBlock.contains(todayTotal) && todayBlock.contains("今天 · 更新中"))
    let loading = pendingCostSectionRows(cache: nil, timedOut: false, now: now).flatMap { allTexts(in: $0) }
    check("下拉菜单，从没存过：表头和今天都写“读取中…”，没有每天那几行（不显示 $0.00）",
          loading.filter { $0 == "读取中…" }.count == 2 && !loading.contains(moneyText(0)))
    let timedOutRows = pendingCostSectionRows(cache: cache, timedOut: true, now: now)
    let caches: [CostCache?] = [cache, oldCache, nil]
    let allTimedOutTexts = caches.flatMap { pendingCostSectionRows(cache: $0, timedOut: true, now: now).flatMap { allTexts(in: $0) } }
        + caches.flatMap { [pendingDetailTitle(hasCache: $0 != nil, timedOut: true),
                            costTooltipText(.pending(cache: $0, timedOut: true), now: now),
                            costSpokenText(.pending(cache: $0, timedOut: true), now: now)] }
    let oldTimedOutHeader = allTexts(in: pendingCostSectionRows(cache: oldCache, timedOut: true, now: now)[0])
    check("下拉菜单，超时：表头写“近 7 天 · ⚠ 读取超时”（存的是今天的也不加合计，加上放不下），"
          + "下面第一行就是醒目的提示（多久、怎么处理），"
          + "存的数标“今天 · 存的数”“可能不是最新的”；存的是今天的、昨天的、从没存过，都不再写“更新中”“读取中”"
          + "（每日明细那一项、鼠标提示、读屏也一样）",
          timedOutRows.count > 2 && allTexts(in: timedOutRows[0]).contains("近 7 天 · ⚠ 读取超时")
            && oldTimedOutHeader.contains("近 7 天 · ⚠ 读取超时")
            && !timedOutRows.flatMap { allTexts(in: $0) }.contains { $0.contains(costNoWeekTotalNote) }
            && allTexts(in: timedOutRows[1]).contains(costTimeoutNotice)
            && allTexts(in: timedOutRows[2]).contains("今天 · 存的数")
            && timedOutRows.flatMap { allTexts(in: $0) }.contains { $0.contains("可能不是最新的") }
            && !allTimedOutTexts.contains { $0.contains("更新中") || $0.contains("读取中") })
    let unavailable = unavailableCostSectionRows(reason: "库文件坏了").flatMap { allTexts(in: $0) }
    check("下拉菜单，引擎打不开库：写出原因，不显示数字",
          unavailable.contains { $0.contains("库文件坏了") } && !unavailable.contains { $0.contains("$") })

    // 7. 面板
    var notReady = sampleWindowSnapshot(now: now)
    notReady.costsReady = false
    notReady.closed = []
    let content = PanelContentView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: 400))
    content.costNotice = .loading
    _ = content.apply(notReady, options: CardOptions(), collapsed: false, closedExpanded: false, now: now)
    let loadingTexts = allTexts(in: content)
    check("面板，回填中：标题栏写“\(notReady.open.count) 个 · 读取中…”，每张卡片的金额写“读取中…”，不显示 $0.00",
          loadingTexts.contains("\(notReady.open.count) 个 · 读取中…")
            && loadingTexts.filter { $0 == "读取中…" }.count == notReady.open.count
            && !loadingTexts.contains(moneyText(0)))
    content.costNotice = .timedOut
    _ = content.apply(notReady, options: CardOptions(), collapsed: false, closedExpanded: false, now: now)
    let timeoutTexts = allTexts(in: content)
    check("面板，超时：标题栏写“⚠ 金额读取超时”，卡片的金额写“—”，哪里都不再写“读取中”",
          timeoutTexts.contains("⚠ 金额读取超时") && timeoutTexts.filter { $0 == "—" }.count >= notReady.open.count
            && !timeoutTexts.contains { $0.contains("读取中") || $0.contains("更新中") })

    // 8. 引擎还没回填完时不算（2026-11-07 删了旧的读文件代码以后，没有别的来源）
    let tracker = CostTracker(engine: nil)
    let gotNil = CallCounter()
    let done = DispatchSemaphore(value: 0)
    tracker.refresh { summary in
        if summary == nil { gotNil.add() }
        done.signal()
    }
    done.wait()
    let query = WindowQuery(id: "w", sessions: ["s"], start: now.addingTimeInterval(-60))
    let withTotals = tracker.windowStatsWithTotals([query], groups: [["w"]], now: now)
    check("引擎还没回填完（这里干脆没有引擎）：不能算（canCompute 为 false），金额刷新回 nil，窗口用量和合计是空的（什么都不读）",
          !tracker.canCompute && gotNil.value == 1 && tracker.windowStats([query], now: now).isEmpty
            && withTotals.stats.isEmpty && withTotals.totals == [0])

    // 9. 超时的时长和判断（2026-11-07）
    let standard = BackfillLimits.standard
    let testArgs = ["ClaudeUsageBar", "--test-backfill-timeout", "8"]
    func limits(_ id: String?, _ args: [String]) -> BackfillLimits { BackfillLimits.forLaunch(bundleID: id, arguments: args) }
    let stallArgs = ["ClaudeUsageBar", "--test-backfill-stall", "1"]
    let bothArgs = ["ClaudeUsageBar", "--test-backfill-timeout", "20", "--test-backfill-stall", "1"]
    check("--test-backfill-timeout 8、--test-backfill-stall 1：正式版（local.claude-usage-bar）照样是 60 秒 / 5 分钟，"
          + "其他 Bundle ID 的副本、没有 Bundle ID 的草稿也一样；测试副本：只给总时长是 8 秒 / 8 秒，只给卡住的是 1 秒 / 5 分钟，"
          + "两个都给是 1 秒 / 20 秒；写错的秒数（abc、0、-5、inf、nan、没写）测试副本也不认",
          standard == BackfillLimits(stall: 60, total: 300)
            && [testArgs, stallArgs, bothArgs].allSatisfy { args in
                ["local.claude-usage-bar", "local.claude-usage-bar.other", nil].allSatisfy { limits($0, args) == standard } }
            && limits(TestCopy.bundleID, testArgs) == BackfillLimits(stall: 8, total: 8)
            && limits(TestCopy.bundleID, stallArgs) == BackfillLimits(stall: 1, total: 300)
            && limits(TestCopy.bundleID, bothArgs) == BackfillLimits(stall: 1, total: 20)
            && limits(TestCopy.bundleID, ["ClaudeUsageBar"]) == standard
            && ["abc", "0", "-5", "inf", "nan"].allSatisfy {
                limits(TestCopy.bundleID, ["x", "--test-backfill-timeout", $0]) == standard
                    && limits(TestCopy.bundleID, ["x", "--test-backfill-stall", $0]) == standard }
            && limits(TestCopy.bundleID, ["x", "--test-backfill-timeout"]) == standard
            && limits(TestCopy.bundleID, ["x", "--test-backfill-stall"]) == standard)
    let shotArgs = ["ClaudeUsageBar", "--test-snapshots", "/tmp/cub-shots"]
    check("--test-snapshots <文件夹>（实机截图）：只有测试副本认；正式版、其他 Bundle ID、没有 Bundle ID 的草稿都不认；没写文件夹不认",
          testSnapshotDirectory(bundleID: TestCopy.bundleID, arguments: shotArgs)?.path == "/tmp/cub-shots"
            && ["local.claude-usage-bar", "local.claude-usage-bar.other", nil].allSatisfy {
                testSnapshotDirectory(bundleID: $0, arguments: shotArgs) == nil }
            && testSnapshotDirectory(bundleID: TestCopy.bundleID, arguments: ["x", "--test-snapshots"]) == nil
            && testSnapshotDirectory(bundleID: TestCopy.bundleID, arguments: ["x", "--test-snapshots", "--test-panel"]) == nil)
    func verdict(_ last: TimeInterval?, _ at: TimeInterval) -> (reason: BackfillLimits.Reason?, nextCheck: TimeInterval) {
        standard.verdict(startedAt: 1000, lastProgressAt: last.map { 1000 + $0 }, now: 1000 + at)
    }
    check("超时的判断：一直有进展、不到 5 分钟不算；60 秒没读完任何文件算卡住（还没读完过文件时从开始算）；"
          + "5 分钟到了算超时，哪怕一直有进展；没超时时，下一次在“上次读完 + 60 秒”和“开始 + 5 分钟”里早的那个；日志的两种说法",
          verdict(250, 290).reason == nil && verdict(250, 290).nextCheck == 1300
            && verdict(100, 150).reason == nil && verdict(100, 150).nextCheck == 1160
            && verdict(100, 160).reason == .stalled
            && verdict(nil, 59.9).reason == nil && verdict(nil, 60).reason == .stalled
            && verdict(299, 300).reason == .tooLong
            && standard.logText(.stalled) == "60 秒没读完任何文件" && standard.logText(.tooLong) == "5 分钟还没完成"
            && BackfillLimits(stall: 8, total: 8).logText(.tooLong) == "8 秒还没完成")
    let timeoutTextsAll = [costTimeoutNotice, costTooltipText(.pending(cache: nil, timedOut: true), now: now),
                           PanelCostNotice.timedOut.note]
    check("超时的提示（下拉菜单、鼠标提示、面板）都写“60 秒没读完任何文件，或者 5 分钟还没读完”，不再写“3 分钟”",
          timeoutTextsAll.allSatisfy { $0.contains("60 秒没读完任何文件，或者 5 分钟还没读完") && !$0.contains("3 分钟") })

    print(ok ? "回填期间的金额显示全部通过" : "回填期间的金额显示有失败")
    return ok
}

// MARK: - 自检：读库出错时的金额（2026-11-10 验收 中-1）

/// 出错的回调在 cost 队列上调，这里记下来（自检用）
private final class LoadFailureLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ reason: String) { lock.lock(); items.append(reason); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
}

/// 金额回归基准的夹具读进临时库；另开一个连接把表改名，让读库出错，再改回来。只用临时目录
@MainActor
func runReadErrorSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    guard let archive = Data(base64Encoded: goldenCostArchiveBase64).flatMap(gunzipped).flatMap({ String(data: $0, encoding: .utf8) }),
          let settings = Data(base64Encoded: goldenCostSettingsBase64).flatMap({ String(data: $0, encoding: .utf8) }),
          let t0 = settings.split(separator: "\n").first(where: { $0.hasPrefix("now=") })
            .flatMap({ ISO8601DateFormatter().date(from: String($0.dropFirst(4))) }) else {
        check("编进 App 的夹具读得出来", false)
        return false
    }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("cub-readerror-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    let projects = root.appendingPathComponent("projects"), db = root.appendingPathComponent("efficiency.sqlite")
    var sessions = Set<String>()
    var mainFiles: [String] = []
    do {
        var path: String?, content = ""
        func flush() throws {
            guard let path else { return }
            let url = projects.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.modificationDate: t0], ofItemAtPath: url.path)
            if !path.contains("/subagents/") { sessions.insert(url.deletingPathExtension().lastPathComponent); mainFiles.append(path) }
        }
        for line in archive.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("=== ") { try flush(); path = String(line.dropFirst(4)); content = "" }
            else if !line.isEmpty { content += line + "\n" }
        }
        try flush()
    } catch { check("夹具写进临时文件夹", false); return false }
    guard let engine = try? makeCostEngine(roots: [projects], databaseURL: db, foreground: true, keepsAllDetails: true) else {
        check("引擎打得开（临时库）", false)
        return false
    }
    engine.backfillSync()
    engine.refreshSync()
    let tracker = CostTracker(engine: engine)
    tracker.markEngineReady()
    let failures = LoadFailureLog()
    tracker.onLoadFailure = { failures.add($0) }
    CostTracker.logsLoadFailures = false
    defer { CostTracker.logsLoadFailures = true }
    /// 另开一个连接改表名（WAL 模式，引擎的只读连接下次读的时候就看得到）
    func rename(_ from: String, _ to: String) -> Bool {
        var conn: OpaquePointer?
        defer { sqlite3_close(conn) }
        return sqlite3_open(db.path, &conn) == SQLITE_OK
            && sqlite3_exec(conn, "ALTER TABLE \(from) RENAME TO \(to)", nil, nil, nil) == SQLITE_OK
    }
    let query = WindowQuery(id: "w", sessions: sessions.sorted(), start: .distantPast, end: nil)
    func windowTotal(_ at: Date) -> Double? {
        tracker.windowStatsWithTotals([query], groups: [["w"]], now: at, useCache: false, refreshSessions: false).stats["w"]?.total
    }
    func freshReport(_ at: Date) -> String? {
        let t = CostTracker(engine: engine)
        t.markEngineReady()
        return t.refreshNow(now: at).map(costReport)
    }
    let hour = 3600.0
    // 1. 读得出来：照常（顺带在 t0 + 2h 整个重取一次，下面才好按满一小时触发整个重取）
    let before = tracker.refreshNow(now: t0)
    let stateBefore = tracker.debugStateText(now: t0)
    let totalBefore = windowTotal(t0.addingTimeInterval(2 * hour))
    let loadsBefore = tracker.loadCounters()
    check("读得出来时照常有金额（\(before.map { moneyText($0.weekTotal) } ?? "没有")），没有出错的回调",
          before != nil && (before?.weekTotal ?? 0) > 0 && totalBefore != nil && failures.all.isEmpty && sessions.count == 9)
    // 2. 回复的表读不出来：整个重取出错
    let hidden = rename("replies", "replies_hidden")
    let during = tracker.refreshNow(now: t0.addingTimeInterval(4 * hour))
    let reasons = failures.all
    check("回复的表读不出来时：金额是 nil（App 显示 ⚠，不显示 $0、不存摘要），出错的回调带着原因（\(reasons.first ?? "没有")）",
          hidden && during == nil && reasons.count == 1 && reasons.first?.contains("replies") == true)
    let againSoon = tracker.refreshNow(now: t0.addingTimeInterval(4 * hour + 30))
    let againLater = tracker.refreshNow(now: t0.addingTimeInterval(4 * hour + 61))
    check("还读不出来时：60 秒内没有新数据就不再试（照样是 nil，不拿出错之前的摘要冒充），过了 60 秒再试一次",
          againSoon == nil && againLater == nil && failures.all.count == 2)
    let totalDuring = windowTotal(t0.addingTimeInterval(4 * hour + 90))
    let stateDuring = tracker.debugStateText(now: t0.addingTimeInterval(4 * hour + 90))
    // 两次各自重算，Set 的遍历先后可能不同，浮点数加法的最后一位会变：按 1e-9 比（和 windowStatsDifferences 一样）
    let sameTotal = totalDuring.flatMap { d in totalBefore.map { abs(d - $0) <= 1e-9 } } ?? false
    check("出错时内存里原来的回复、账本、标题都留着：面板的窗口金额和出错之前一样（\(totalDuring.map(moneyText) ?? "没有")），不是 $0",
          sameTotal && stateDuring == stateBefore && (totalDuring ?? 0) > 0 && tracker.canCompute)
    let loadsDuring = tracker.loadCounters()
    check("出错的那几次不算整个重取成功（整个重取 \(loadsBefore.full) → \(loadsDuring.full) 次）",
          loadsDuring.full == loadsBefore.full && loadsDuring.incremental == loadsBefore.incremental)
    // 3. 改回来：下一次刷新整个重取，金额回来，和新建的从头读的逐字相同
    let restored = rename("replies_hidden", "replies")
    let afterAt = t0.addingTimeInterval(5 * hour)
    let after = tracker.refreshNow(now: afterAt)
    check("改回来以后，下一次刷新金额就回来了，和新建的从头读的逐字相同",
          restored && after != nil && after.map(costReport) == freshReport(afterAt))
    // 4. 标题的表读不出来（回复和账本读得出来）：同样不给金额；改回来就好
    let titlesHidden = rename("sessions", "sessions_hidden")
    let failuresBeforeTitles = failures.all.count
    let loadsBeforeTitles = tracker.loadCounters()
    let titlesDuring = tracker.refreshNow(now: t0.addingTimeInterval(7 * hour))
    let loadsTitles = tracker.loadCounters()
    let titlesRestored = rename("sessions_hidden", "sessions")
    let titlesAfter = tracker.refreshNow(now: t0.addingTimeInterval(7 * hour + 61))
    check("会话标题的表读不出来时也是 nil、带着原因，回复和账本也没动（标题先读）；改回来以后过 60 秒的那次刷新就好（不用等满一小时）",
          titlesHidden && titlesDuring == nil && failures.all.count == failuresBeforeTitles + 1
            && failures.all.last?.contains("sessions") == true && loadsTitles.full == loadsBeforeTitles.full
            && titlesRestored && titlesAfter != nil && tracker.loadFailureReason()?.contains(" in: ") == false)
    // 6. 一次都没读成过时读库出错（App 回填完以后的第一次、会话历史第一次选“全部”新建的 90 天那个）：标成“还不能算”，
    //    面板、会话历史显示提示而不是 $0；重新标成能算、改回来以后就好
    let firstHidden = rename("replies", "replies_hidden")
    let newcomer = CostTracker(engine: engine)
    newcomer.markEngineReady()
    let newcomerFailures = LoadFailureLog()
    newcomer.onLoadFailure = { newcomerFailures.add($0) }
    let firstDuring = newcomer.refreshNow(now: t0)
    let flipped = !newcomer.canCompute
    let emptyStats = newcomer.windowStatsWithTotals([query], groups: [["w"]], now: t0, refreshSessions: false).stats.isEmpty
    func retry(_ t: CostTracker) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let result = LoadFailureLog()
        t.retryFirstLoad(now: t0) { ok in result.add(ok ? "ok" : "no"); done.signal() }
        done.wait()
        return result.all == ["ok"]
    }
    let retriedWhileBroken = retry(newcomer)
    let stillFlipped = !newcomer.canCompute
    let firstRestored = rename("replies_hidden", "replies")
    let retriedAfter = retry(newcomer)
    let firstAfter = newcomer.refreshNow(now: t0)
    check("一次都没读成过时读库出错：金额是 nil，标成“还不能算”（面板、会话历史就显示提示，不是 $0）；后台重试还读不出来时照旧不能算，"
          + "读得出来以后才标成能算、金额就回来了",
          firstHidden && firstDuring == nil && flipped && emptyStats && !retriedWhileBroken && stillFlipped
            && newcomerFailures.all.count == 2 && firstRestored && retriedAfter && newcomer.canCompute
            && firstAfter.map(costReport) == freshReport(t0))
    // 7. 读成过以后出错、出错期间有新数据（评审的实验 E6）：恢复以后要整个重取，不能只重取后来变了的会话。
    //    会话甲先追加回复 A，标题表坏着时读一次（出错），改回来、会话乙再追加回复 B，60 秒内再取：A、B 都要在
    func appendReply(_ path: String, id: String, at time: Date) -> Bool {
        let url = projects.appendingPathComponent(path)
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              var r = text.split(separator: "\n").compactMap({ (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] })
                .last(where: { ($0["type"] as? String) == "assistant" && (($0["message"] as? [String: Any])?["usage"] != nil) }),
              let h = try? FileHandle(forWritingTo: url) else { return false }
        defer { try? h.close() }
        var m = r["message"] as? [String: Any] ?? [:]
        m["id"] = "msg_readerror_\(id)"
        r["message"] = m
        r["requestId"] = "req_readerror_\(id)"
        r["uuid"] = UUID().uuidString.lowercased()
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        r["timestamp"] = f.string(from: time)
        guard let d = try? JSONSerialization.data(withJSONObject: r, options: [.sortedKeys]) else { return false }
        _ = try? h.seekToEnd()
        return (try? h.write(contentsOf: d + Data("\n".utf8))) != nil
    }
    let e6At = t0.addingTimeInterval(9 * hour)
    let sorted = mainFiles.sorted().filter { path in
        ((try? String(contentsOf: projects.appendingPathComponent(path), encoding: .utf8)) ?? "").contains("\"usage\"")
    }
    let appendedA = sorted.count >= 2 && appendReply(sorted[0], id: "a", at: t0.addingTimeInterval(60))
    engine.refreshSync()
    let e6Hidden = rename("sessions", "sessions_hidden")
    let e6During = tracker.refreshNow(now: e6At)
    let e6Restored = rename("sessions_hidden", "sessions")
    let appendedB = sorted.count >= 2 && appendReply(sorted[1], id: "b", at: t0.addingTimeInterval(120))
    engine.refreshSync()
    let e6After = tracker.refreshNow(now: e6At.addingTimeInterval(10))
    let e6Fresh = freshReport(e6At.addingTimeInterval(10))
    check("出错期间有新数据：恢复以后整个重取，出错之前和之后追加的回复都在，和新建的从头读逐字相同（不会只重取后来变了的会话、丢掉前面那条）",
          appendedA && e6Hidden && e6During == nil && e6Restored && appendedB && e6After != nil
            && e6After.map(costReport) == e6Fresh && e6Fresh?.contains("$") == true)
    // 8. 原因写成给人看的：去掉报错里带的 SQL，太长的截断
    struct SampleError: Error, CustomStringConvertible { let description: String }
    let stripped = CostTracker.failureReasonText(SampleError(description: "SQLite: no such column: x in: SELECT a, b FROM replies r"))
    let long = CostTracker.failureReasonText(SampleError(description: String(repeating: "很长", count: 200)))
    check("出错的原因去掉报错里带的 SQL（“\(stripped)”），超过 160 字截断",
          stripped == "SQLite: no such column: x" && long.count == 161 && long.hasSuffix("…"))
    // 7. 金额那一段怎么显示（菜单栏、鼠标提示、读屏、下拉菜单；面板只在一次都没读成过时显示提示）
    let reason = "disk I/O error"
    let display = CostDisplay.readFailed(reason: reason)
    let rows = readFailedCostSectionRows(reason: reason).flatMap { allTexts(in: $0) }
    check("读库出错时：菜单栏「 · ⚠」，鼠标提示和下拉菜单写出原因，不显示数字",
          menuBarCostText(display, now: t0) == " · ⚠" && costTooltipText(display, now: t0).contains("读库出错（\(reason)）")
            && costSpokenText(display, now: t0) == "，金额读不出来" && rows.contains { $0.contains("读库出错（\(reason)）") }
            && !rows.joined().contains("$") && PanelCostNotice.readFailed.headerText(count: 2) == "⚠ 读库出错"
            && PanelCostNotice.readFailed.cardText == "—")
    print(ok ? "读库出错时的金额全部通过" : "读库出错时的金额有失败")
    return ok
}
