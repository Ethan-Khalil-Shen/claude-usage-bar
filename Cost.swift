// Cost.swift：把本机 Claude Code 用掉的 token 按 Anthropic 官方 API 标价折算成美元。
//
// 数据来源（只读）：~/.claude/projects/**/*.jsonl，即 Claude Code 自己写的会话记录。
//   1. 每条助手回复（"type":"assistant"）都带着这次请求的真实用量：输入、输出、缓存读取、
//      缓存写入（分 5 分钟 / 1 小时两种价格）、speed、inference_geo、网页搜索次数。
//      同一条回复会按内容块写成好几行，按 message.id + requestId 去重。
//   2. 会话结束时 Claude Code 会写一行 "cost-state"，这是它自己的计费账本（和 /cost 同源），
//      还包括没写进记录的后台调用（auto 模式的权限判断、网页搜索/抓取用的 Haiku 等）。
//      账本的 startTime 相同就是同一本连续的账（恢复会话、继续会话都会接着记），
//      取这本账最新的一行，减去它覆盖的回复，差额就是后台调用，按这本账各天的花费比例分摊。
//
// 价格表：https://platform.claude.com/docs/en/about-claude/pricing（2026-10-26 核对）
//
// 2026-10-29 起，会话记录由 TokenEfficiencyCore 引擎解析、存库（只解析一遍，给计费和效率分析共用）。
// 原来的读文件代码（引擎回填完之前、隐藏开关 costLegacyReader 打开时用）2026-11-07 删掉了：删之前 2026-10-30 到 11-06
// 每天对比两条路径的 --dump-cost 都一致；删之前冻结了金额回归基准（testdata/golden-cost，自检「金额回归基准」）。

import Foundation
import TokenEfficiencyCore

// MARK: - API 价格（美元 / 百万 tokens）
//
// 同一页面的计价规则：
//   · 缓存写入：5 分钟缓存 = 输入价 × 1.25，1 小时缓存 = 输入价 × 2
//   · 缓存读取：输入价 × 0.1；Opus 5.5、Sonnet 5.5 为 × 0.05；Fable 5.1、Mythos 5.1 为 × 0.025
//   · Haiku 5.5：一次请求的提示（输入 + 缓存读写）超过 10 万 tokens，整次按 $0.50 / $2.50 计
//   · 快速模式（speed = fast）：Opus 5.5 $8 / $40；Opus 5、Opus 4.8 $10 / $50；缓存倍数照常叠加
//   · inference_geo = "us"：4.6 及以后的模型所有 token 价格 × 1.1
//   · 网页搜索每次 $0.01（$10 / 1000 次）；网页抓取不另收费
// 价格变了只改这一段。

struct ModelPrice: Sendable {
    let name: String
    let input: Double
    let output: Double
    let cacheReadRate: Double       // 缓存读取 = 输入价 × 这个倍数
    let usOnlySurcharge: Bool       // 是否适用 inference_geo = "us" 的 × 1.1
}

let modelPrices: [String: ModelPrice] = [
    "claude-fable-5-1":  ModelPrice(name: "Fable 5.1", input: 10, output: 50, cacheReadRate: 0.025, usOnlySurcharge: true),
    "claude-mythos-5-1": ModelPrice(name: "Mythos 5.1", input: 10, output: 50, cacheReadRate: 0.025, usOnlySurcharge: true),
    "claude-fable-5":    ModelPrice(name: "Fable 5", input: 10, output: 50, cacheReadRate: 0.1, usOnlySurcharge: true),
    "claude-mythos-5":   ModelPrice(name: "Mythos 5", input: 10, output: 50, cacheReadRate: 0.1, usOnlySurcharge: true),
    "claude-opus-5-5":   ModelPrice(name: "Opus 5.5", input: 4, output: 20, cacheReadRate: 0.05, usOnlySurcharge: true),
    "claude-opus-5":     ModelPrice(name: "Opus 5", input: 5, output: 25, cacheReadRate: 0.1, usOnlySurcharge: true),
    "claude-opus-4-8":   ModelPrice(name: "Opus 4.8", input: 5, output: 25, cacheReadRate: 0.1, usOnlySurcharge: true),
    "claude-opus-4-7":   ModelPrice(name: "Opus 4.7", input: 5, output: 25, cacheReadRate: 0.1, usOnlySurcharge: true),
    "claude-opus-4-6":   ModelPrice(name: "Opus 4.6", input: 5, output: 25, cacheReadRate: 0.1, usOnlySurcharge: true),
    "claude-opus-4-5":   ModelPrice(name: "Opus 4.5", input: 5, output: 25, cacheReadRate: 0.1, usOnlySurcharge: false),
    "claude-opus-4-1":   ModelPrice(name: "Opus 4.1", input: 15, output: 75, cacheReadRate: 0.1, usOnlySurcharge: false),
    "claude-opus-4":     ModelPrice(name: "Opus 4", input: 15, output: 75, cacheReadRate: 0.1, usOnlySurcharge: false),
    "claude-sonnet-5-5": ModelPrice(name: "Sonnet 5.5", input: 2, output: 10, cacheReadRate: 0.05, usOnlySurcharge: true),
    "claude-sonnet-5":   ModelPrice(name: "Sonnet 5", input: 2, output: 10, cacheReadRate: 0.1, usOnlySurcharge: true),
    "claude-sonnet-4-6": ModelPrice(name: "Sonnet 4.6", input: 3, output: 15, cacheReadRate: 0.1, usOnlySurcharge: true),
    "claude-sonnet-4-5": ModelPrice(name: "Sonnet 4.5", input: 3, output: 15, cacheReadRate: 0.1, usOnlySurcharge: false),
    "claude-sonnet-4":   ModelPrice(name: "Sonnet 4", input: 3, output: 15, cacheReadRate: 0.1, usOnlySurcharge: false),
    "claude-haiku-5-5":  ModelPrice(name: "Haiku 5.5", input: 0.10, output: 0.50, cacheReadRate: 0.1, usOnlySurcharge: true),
    "claude-haiku-4-5":  ModelPrice(name: "Haiku 4.5", input: 1, output: 5, cacheReadRate: 0.1, usOnlySurcharge: false),
    "claude-3-5-haiku":  ModelPrice(name: "Haiku 3.5", input: 0.80, output: 4, cacheReadRate: 0.1, usOnlySurcharge: false),
]

let fastModePrices: [String: (input: Double, output: Double)] = [
    "claude-opus-5-5": (8, 40),
    "claude-opus-5": (10, 50),
    "claude-opus-4-8": (10, 50),
]
let haiku55LongPrompt = (threshold: 100_000, input: 0.50, output: 2.50)
let webSearchUSD = 0.01
// 下面三个倍数原来直接写在算式里（2026-11-06 提成常数，数值不变）：金额摘要的缓存要按价格表算版本，倍数也算在里面
let cacheWrite5mMultiplier = 1.25   // 5 分钟缓存写入 = 输入价 × 1.25
let cacheWrite1hMultiplier = 2.0    // 1 小时缓存写入 = 输入价 × 2
let usOnlyMultiplier = 1.1          // inference_geo = "us"：× 1.1（适用的模型见 usOnlySurcharge）

/// claude-opus-5-5[1m] → claude-opus-5-5；claude-haiku-4-5-20251001 → claude-haiku-4-5
func baseModelID(_ raw: String) -> String {
    var id = raw
    if let bracket = id.firstIndex(of: "[") { id = String(id[..<bracket]) }
    if let date = id.range(of: #"-\d{8}$"#, options: .regularExpression) { id.removeSubrange(date) }
    return id
}

func modelDisplayName(_ id: String) -> String { modelPrices[id]?.name ?? id }

// MARK: - 数据结构

struct TokenCounts: Equatable, Sendable {
    var input = 0
    var output = 0
    var cacheRead = 0
    var cacheWrite = 0

    var total: Int { input + output + cacheRead + cacheWrite }

    static func + (a: TokenCounts, b: TokenCounts) -> TokenCounts {
        TokenCounts(input: a.input + b.input, output: a.output + b.output,
                    cacheRead: a.cacheRead + b.cacheRead, cacheWrite: a.cacheWrite + b.cacheWrite)
    }
    static func += (a: inout TokenCounts, b: TokenCounts) { a = a + b }

    /// 每一项 self − other，不小于 0
    func positiveDifference(_ other: TokenCounts) -> TokenCounts {
        TokenCounts(input: max(0, input - other.input), output: max(0, output - other.output),
                    cacheRead: max(0, cacheRead - other.cacheRead), cacheWrite: max(0, cacheWrite - other.cacheWrite))
    }

    func scaled(_ factor: Double) -> TokenCounts {
        func s(_ v: Int) -> Int { Int((Double(v) * factor).rounded()) }
        return TokenCounts(input: s(input), output: s(output), cacheRead: s(cacheRead), cacheWrite: s(cacheWrite))
    }
}

/// 一笔花费按 token 类型拆开（美元）
struct CostParts: Sendable {
    var input = 0.0
    var output = 0.0
    var cacheRead = 0.0
    var cacheWrite = 0.0
    var webSearch = 0.0

    var total: Double { input + output + cacheRead + cacheWrite + webSearch }

    static func += (a: inout CostParts, b: CostParts) {
        a.input += b.input; a.output += b.output; a.cacheRead += b.cacheRead
        a.cacheWrite += b.cacheWrite; a.webSearch += b.webSearch
    }
}

/// 一条助手回复（同一个 message.id + requestId 只算一次）
struct Reply {
    var time: Date
    var model: String               // 规范化后的模型 ID
    var tokens = TokenCounts()
    var cacheWrite1h = 0            // tokens.cacheWrite 里按 1 小时缓存计价的部分
    var webSearches = 0
    var fast = false
    var usOnly = false
    var sidechain = false           // 子代理（Agent 工具开的）的回复
    var agent: String?              // 子代理 ID
    var sessions: Set<String> = []

    /// 同一条回复写成多行时，每项取最大值（最后一行是最终数字）
    mutating func merge(_ other: Reply) {
        time = min(time, other.time)
        tokens.input = max(tokens.input, other.tokens.input)
        tokens.output = max(tokens.output, other.tokens.output)
        tokens.cacheRead = max(tokens.cacheRead, other.tokens.cacheRead)
        tokens.cacheWrite = max(tokens.cacheWrite, other.tokens.cacheWrite)
        cacheWrite1h = max(cacheWrite1h, other.cacheWrite1h)
        webSearches = max(webSearches, other.webSearches)
        fast = fast || other.fast
        usOnly = usOnly || other.usOnly
        sidechain = sidechain || other.sidechain
        if agent == nil { agent = other.agent }
        sessions.formUnion(other.sessions)
    }

    /// 按 API 标价折算；没有价格（非 Claude 模型、价格表里没有的模型）返回 nil
    var cost: CostParts? {
        guard let price = modelPrices[model] else { return nil }
        var input = price.input, output = price.output
        let t = tokens
        if model == "claude-haiku-5-5", t.input + t.cacheRead + t.cacheWrite > haiku55LongPrompt.threshold {
            input = haiku55LongPrompt.input
            output = haiku55LongPrompt.output
        }
        if fast, let f = fastModePrices[model] { input = f.input; output = f.output }
        let unit = (usOnly && price.usOnlySurcharge ? usOnlyMultiplier : 1.0) / 1_000_000
        let write1h = min(cacheWrite1h, t.cacheWrite), write5m = t.cacheWrite - write1h
        return CostParts(input: Double(t.input) * input * unit,
                         output: Double(t.output) * output * unit,
                         cacheRead: Double(t.cacheRead) * input * price.cacheReadRate * unit,
                         cacheWrite: (Double(write5m) * cacheWrite5mMultiplier + Double(write1h) * cacheWrite1hMultiplier)
                             * input * unit,
                         webSearch: Double(webSearches) * webSearchUSD)
    }
}

/// Claude Code 自己的账本（"cost-state" 行）
struct LedgerSnapshot {
    struct Model {
        var tokens = TokenCounts()
        var cost = 0.0
    }
    let sessionID: String
    let startTime: Double           // 账本起点（毫秒）。值相同 = 同一本连续的账
    let totalCost: Double
    let models: [String: Model]     // 规范化后的模型 ID
    var writtenBefore: Date?        // 写入时间的上界：之后第一条带时间的记录，或文件修改时间

    /// 从引擎的账本行建（模型名照样规范化、同一模型相加）
    init(record: LedgerRecord) {
        var models: [String: Model] = [:]
        for m in record.models {
            let id = baseModelID(m.model)
            var x = models[id] ?? Model()
            x.tokens += TokenCounts(input: m.input, output: m.output, cacheRead: m.cacheRead, cacheWrite: m.cacheWrite)
            x.cost += m.cost
            models[id] = x
        }
        sessionID = record.sessionId
        startTime = record.startTime
        totalCost = record.totalCost
        self.models = models
        writtenBefore = record.writtenBefore
    }
}

// MARK: - 引擎（TokenEfficiencyCore）

/// 引擎的库。正式版：~/Library/Application Support/ClaudeUsageBar/efficiency.sqlite（可以删，删了会从会话记录重新解析，
/// 但 Claude Code 已经删掉的会话就读不回来了）。
/// 测试用（2026-10-30）：环境变量 CUB_ENGINE_DB 指定库的路径；正式版以外的 Bundle ID
/// （例如测试副本 .test）没指定时用 efficiency.<Bundle ID>.sqlite，绝不打开正式版的库。
func costEngineDatabaseURL(environment: [String: String] = ProcessInfo.processInfo.environment,
                           bundleID: String? = Bundle.main.bundleIdentifier) -> URL {
    if let path = environment["CUB_ENGINE_DB"], !path.isEmpty {
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
    let dir = support.appendingPathComponent("ClaudeUsageBar")
    if bundleID == AppIdentity.officialBundleID { return dir.appendingPathComponent("efficiency.sqlite") }
    return dir.appendingPathComponent("efficiency.\(bundleID ?? "unbundled").sqlite")
}

/// 自检：引擎的库放在哪（正式版以外绝不打开正式版的库）
func runEngineDatabaseSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    let official = costEngineDatabaseURL(environment: [:], bundleID: AppIdentity.officialBundleID)
    check("正式版用 ClaudeUsageBar/efficiency.sqlite", official.path.hasSuffix("/ClaudeUsageBar/efficiency.sqlite"))
    for id in ["local.claude-usage-bar.other", "local.claude-usage-bar.test", nil] as [String?] {
        let url = costEngineDatabaseURL(environment: [:], bundleID: id)
        check("\(id ?? "没有 Bundle ID") 不用正式版的库（用 \(url.lastPathComponent)）", url != official)
    }
    let custom = costEngineDatabaseURL(environment: ["CUB_ENGINE_DB": "/tmp/cub-test/x.sqlite"],
                                       bundleID: AppIdentity.officialBundleID)
    check("设了 CUB_ENGINE_DB 就用它", custom.path == "/tmp/cub-test/x.sqlite")
    print(ok ? "引擎的库位置全部通过" : "引擎的库位置有失败")
    return ok
}

/// 建引擎：会话目录和计费的一样。`foreground` 为 true 时首次回填用正常优先级（命令行和自检用）
/// keepsAllDetails：不做 90 天的清理（命令行带 --now 时用：清理按真实的日期算，夹具过了 90 天就会被换成汇总，金额回归基准就变了）
func makeCostEngine(roots: [URL], databaseURL: URL, foreground: Bool = false,
                    keepsAllDetails: Bool = false) throws -> TokenEfficiencyEngine {
    var c = TokenEfficiencyEngine.Configuration.standard()
    c.projectRoots = roots
    c.databaseURL = databaseURL
    // 生成摘要的临时目录（history-ui 第 7 步）：万一 claude -p 留下了会话记录，找文件时跳过，会话统计和计费都不计
    c.excludedProjectDirectoryPrefixes = SummaryWorkspace.projectDirectoryPrefixes
    if keepsAllDetails { c.detailRetentionDays = nil }
    if foreground {
        c.backfillQoS = .userInitiated
        c.pauseBetweenFiles = 0
    }
    return try TokenEfficiencyEngine(configuration: c)
}

/// 某一天的花费
struct DayCost: Sendable {
    let day: Date                   // 当天 0 点（本地时区）
    var replyCost = CostParts()     // 有记录的回复
    var replyTokens = TokenCounts()
    var replies = 0
    var webSearches = 0
    var background = 0.0            // 后台调用（已结束会话的账本差额）
    var backgroundTokens = TokenCounts()
    var byModel: [String: Double] = [:]

    var total: Double { replyCost.total + background }
    var tokens: Int { replyTokens.total + backgroundTokens.total }
    var figures: DayFigures { DayFigures(day: day, total: total, tokens: tokens, replies: replies, background: background) }
}

/// 一天的几个数，下拉菜单那几行显示用：引擎算出的 DayCost，或者回填期间存下的摘要（CostCache.swift）
struct DayFigures: Equatable, Sendable {
    var day: Date                   // 当天 0 点（本地时区）
    var total: Double
    var tokens: Int
    var replies: Int
    var background: Double
}

/// 一本账的核对结果（--dump-cost 用）
struct LedgerCheck: Sendable {
    let startTime: Date
    let sessions: [String]
    let ledgerCost: Double          // Claude Code 账本里的 Claude 模型花费
    let coveredReplies: Double      // 账本覆盖的、有记录的回复按标价算出的花费
    let background: Double          // 差额 = 后台调用
}

struct CostSummary: Sendable {
    var days: [DayCost]             // 最近 7 天，最早的在前，最后一个是今天
    var excluded: [String: Int]     // 非 Claude 模型 → 回复数（不计入）
    var unpriced: [String: Int]     // 价格表里没有的 Claude 模型 → 回复数（不计入）
    var ledgers: [LedgerCheck]
    var lastActivity: Date?         // 最近一条回复的时间
    var computedAt: Date

    var today: DayCost { days[days.count - 1] }
    var weekTotal: Double { days.reduce(0) { $0 + $1.total } }
    var weekTokens: Int { days.reduce(0) { $0 + $1.tokens } }
    var maxDayTotal: Double { days.map(\.total).max() ?? 0 }
}

/// 把时刻分到最近几天里的某一天。Calendar.startOfDay 很慢（每次都要查时区规则），汇总时每条回复都调一次，
/// 就占了汇总的大半时间；所以先算好每天 0 点，每条回复只比大小。
/// 少数在 0 点切换夏令时的时区（例如开罗、哈瓦那），切换前后几天按「今天减 N 天」算出的边界不是当天 0 点，
/// 这时照旧逐条用 startOfDay 查，结果和以前完全一样。
struct DayBuckets {
    let starts: [Date]              // 每天 0 点，最早的在前
    let isExact: Bool               // 边界都是真正的 0 点、一天接一天：可以直接比大小
    private let end: Date?          // 最后一天的下一天 0 点
    private let calendar: Calendar
    private let byStart: [Date: Int]

    init(starts: [Date], end: Date?, calendar: Calendar) {
        self.starts = starts
        self.end = end
        self.calendar = calendar
        var byStart: [Date: Int] = [:]
        for (i, day) in starts.enumerated() { byStart[day] = i }
        self.byStart = byStart
        if let end, !starts.isEmpty {
            let bounds = starts + [end]
            isExact = bounds.allSatisfy { calendar.startOfDay(for: $0) == $0 }
                && starts.indices.allSatisfy { calendar.startOfDay(for: bounds[$0 + 1].addingTimeInterval(-0.001)) == bounds[$0] }
        } else {
            isExact = false
        }
    }

    /// 第几天（不在这几天里为 nil），和「startOfDay 再按 0 点查」的结果相同
    func index(of time: Date) -> Int? {
        guard isExact, let end else { return byStart[calendar.startOfDay(for: time)] }
        guard time >= starts[0], time < end else { return nil }
        var i = starts.count - 1
        while time < starts[i] { i -= 1 }
        return i
    }

    /// 那天的 0 点；index 是 index(of:) 的结果，在这几天里就不用再算
    func dayStart(of time: Date, index: Int?) -> Date {
        index.map { starts[$0] } ?? calendar.startOfDay(for: time)
    }

    /// 已经知道那天 0 点时的第几天（不在这几天里为 nil），和 index(of:) 不能直接比大小时的结果相同（2026-11-07，按天的表用）
    func index(ofDay day: Date) -> Int? { byStart[day] }
}

// MARK: - 读取与汇总

/// 增量重取时内存里留的一行（2026-11-08，合并前的评审指出：原来整行 BillingReply 都留着，31 天两万多行，文件路径、
/// message.id 这些字符串每行一份，常驻内存多十几 MB）。只留合并和维护要用的；字符串用 StringPool 共用
struct CostRow: Sendable {
    let timestamp: Date
    let fileId: Int64
    let mid: Int64
    /// 所在文件的会话（引擎的变化通知按它报）
    let fileSessionId: String
    /// 这一行自己的会话 ID（fork 副本可能是别的会话）
    let sessionId: String
    /// 规范化后的模型 ID
    let model: String
    let agentId: String?
    let input: Int
    let output: Int
    let cacheRead: Int
    let cacheWrite: Int
    let cacheWrite1h: Int
    let webSearches: Int
    let fast: Bool
    let usOnly: Bool
    let sidechain: Bool
    let owned: Bool

    init(_ b: BillingReply, pool: inout StringPool) {
        timestamp = b.timestamp
        fileId = b.fileId
        mid = b.mid
        fileSessionId = pool.intern(b.fileSessionId)
        sessionId = pool.intern(b.sessionId)
        model = pool.intern(baseModelID(b.model))
        agentId = b.agentId.map { pool.intern($0) }
        input = b.input
        output = b.output
        cacheRead = b.cacheRead
        cacheWrite = b.cacheWrite
        cacheWrite1h = b.cacheWrite1h
        webSearches = b.webSearches
        fast = b.speed == "fast"
        usOnly = b.inferenceGeo == "us"
        sidechain = b.isSidechain
        owned = b.isOwned
    }
}

/// 一样的字符串只留一份（Swift 的 String 复制时共用存储）
struct StringPool: Sendable {
    private var strings: [String: String] = [:]
    mutating func intern(_ s: String) -> String {
        if let found = strings[s] { return found }
        strings[s] = s
        return s
    }
}

final class CostTracker: @unchecked Sendable {
    static let keepDays = 31.0      // 内存里保留 31 天的回复（Claude Code 默认 30 天后清理记录）
    /// 这一个实例从引擎取几天的回复和账本：App 的金额、面板都是 31 天；会话历史窗口选“全部”时另建一个 90 天的
    /// （引擎的明细留 90 天，2026-11-07，history-ui），只给历史窗口算金额，关掉就放掉
    let keepDays: Double

    private let queue = DispatchQueue(label: "local.claude-usage-bar.cost", qos: .utility)
    // 以下状态只在 queue 上访问
    private var replies: [String: Reply] = [:]
    private var snapshots: [String: LedgerSnapshot] = [:]
    private var sessionIndex: [String: Set<String>] = [:]   // 会话 ID → 它的回复（replies 的键）
    private var aiTitles: [String: String] = [:]            // 会话 ID → Claude Code 自动起的标题（最新一条）
    private var dataVersion = 0                             // 每从引擎取到新数据加 1；汇总结果按它判断是否过期
    private var cachedVersion = -1
    private var cached: CostSummary?
    // 引擎：回填完以后从引擎取每条回复和账本，按 Reply.merge 的规则合并。回填完之前不算金额、不算窗口用量（canCompute 为 false），
    // 界面显示存下的摘要或“读取中…”
    private let engine: TokenEfficiencyEngine?
    private let readyLock = NSLock()
    private var engineReadyFlag = false
    private var loadedChangeCount = -1
    private var lastEngineLoad = Date.distantPast
    // 增量重取（2026-11-08，开发笔记 2.10）：正在用时几乎每次刷新都有新数据，原来每次都把 31 天的回复和账本整个重取、整个合并一遍
    // （sample 里约三成的时间）。现在按引擎的变化通知（changedSessions）只重取有变化的会话（文件所在的会话）的行，只重新合并涉及的回复；
    // 31 天的边界往后挪时去掉早于边界的行。和整个重取的结果逐条相同（自检「金额的增量重取」核对）；满一小时整个重取一次兜底。
    private var rowsByKey: [String: [CostRow]] = [:]            // 回复的键 → 它的各行（精简过的，按时间、文件、文件里第几条排）
    private var stringPool = StringPool()                       // 行里的会话 ID、模型、子代理 ID 共用一份（整个重取时换新的）
    private var keysByFileSession: [String: Set<String>] = [:]  // 会话文件 → 它的行涉及的回复的键
    private var ledgerKeysByFileSession: [String: Set<String>] = [:]   // 会话文件 → 它的账本行的键
    private var loadedCutoff = Date.distantPast                 // 现在内存里的数据是从哪个时刻起的（31 天的边界）
    private var fullLoads = 0                                   // 自检用：整个重取了几次、只重取有变化的会话几次
    private var incrementalLoads = 0
    // 每条回复属于哪天（2026-11-07，分支 panel-idle-cpu）：回复的时刻 → 那天 0 点，就是 calendar.startOfDay(for: 时刻)。
    // startOfDay 要查时区规则，很慢，面板每次刷新、汇总每次重算都要对上万条回复各调一次：所以第一次用到时算，以后查表。
    // 从引擎重新取数据时表留着（回复的时刻不变），有新数据也只给新回复算。跨过 0 点、日历（时区、日历类型等）变了就清空
    private var dayOfTime: [Date: Date] = [:]
    private var dayOfTimeContext: (calendar: Calendar, today: Date)?
    private var dayOfTimeMisses = 0                         // 一共调了几次 startOfDay（自检用）
    // 窗口金额上次的输入和结果：输入（WindowStatsInputs）完全一样时直接用，不重算（2026-11-07，分支 panel-idle-cpu）
    private var windowCache: WindowStatsCache?
    private var windowCacheHits = 0                         // 用了几次上次的结果（自检、--dump-windows 用）

    /// 读库出错时叫它（在 cost 队列上，带着原因；App 启动时设一次，2026-11-10 验收 中-1）。只在出错时调用
    var onLoadFailure: (@Sendable (String) -> Void)?
    /// 读库出错时记不记日志（自检里关掉，免得插进抓下来的自检输出）。只在出错时看
    nonisolated(unsafe) static var logsLoadFailures = true
    /// 最近一次读库出错的原因、上次记日志的原因和时刻（只在出错时写；只在出错以后读）
    private var lastFailureReason: String?
    private var lastFailureLog: (reason: String, at: Date)?

    init(engine: TokenEfficiencyEngine?, keepDays: Double = CostTracker.keepDays) {
        self.engine = engine
        self.keepDays = keepDays
    }

    /// 现在能不能算金额和窗口用量：引擎回填完了（之前不算，什么都不读）
    var canCompute: Bool { usesEngine }

    /// 引擎的首次回填完成：之后改用引擎的数据
    func markEngineReady() {
        readyLock.lock()
        engineReadyFlag = true
        readyLock.unlock()
    }

    /// 现在算金额用的是不是引擎的数据（测试日志 --test-log 也用）
    var usesEngine: Bool {
        readyLock.lock()
        defer { readyLock.unlock() }
        return engine != nil && engineReadyFlag
    }

    static func defaultRoots() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var dirs: [URL] = []
        if let custom = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !custom.isEmpty {
            for part in custom.split(separator: ",") {
                let path = part.trimmingCharacters(in: .whitespaces)
                if !path.isEmpty { dirs.append(URL(fileURLWithPath: path).appendingPathComponent("projects")) }
            }
        }
        dirs.append(home.appendingPathComponent(".claude/projects"))
        dirs.append(home.appendingPathComponent(".config/claude/projects"))
        var seen = Set<String>()
        return dirs.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    /// 在后台读新增内容并汇总；completion 在后台线程调用。现在不能算（引擎还没回填完）时马上回 nil，什么都不读
    func refresh(_ completion: @escaping @Sendable (CostSummary?) -> Void) {
        guard let engine, usesEngine else { completion(nil); return }
        // 先让引擎读新增内容（在别的线程，不占 cost 队列），再在 cost 队列上取数据、汇总
        DispatchQueue.global(qos: .utility).async {
            engine.refreshSync()
            self.queue.async { completion(self.update(now: Date())) }
        }
    }

    /// 同步版本（命令行调试用）。now 可以指定（命令行的 --now，金额回归基准用，2026-11-07）。读库出错时是 nil（见 update）
    func refreshNow(now: Date = Date()) -> CostSummary? {
        queue.sync { update(now: now) }
    }

    /// 对账用（--dump-replies）：读到最新后，合并好的每条回复和每行账本。只有 ID 和数字，没有对话内容。
    func debugRecords(now: Date = Date()) -> (replies: [(key: String, reply: Reply)],
                                              ledgers: [(key: String, ledger: LedgerSnapshot)]) {
        queue.sync {
            _ = update(now: now)
            return (replies.map { (key: $0.key, reply: $0.value) }.sorted { $0.key < $1.key },
                    snapshots.map { (key: $0.key, ledger: $0.value) }.sorted { $0.key < $1.key })
        }
    }

    /// 读库出错时返回 nil（App 显示 ⚠ 和原因，不显示 $0、不存摘要；2026-11-10 验收 中-1）
    private func update(now: Date) -> CostSummary? {
        if usesEngine { loadFromEngine(now: now) }
        // 窗口面板也会从引擎取数据，所以按数据版本判断要不要重算（loadFromEngine 每次只取最近 31 天，不用另外清理旧的）。
        // 读库出错以后 cached 是 nil、cachedVersion 等于 dataVersion（只有 loadFromEngine 的出错处理这样设）：不给金额。
        // 判断的次数和原来的 `if cachedVersion == dataVersion, let cached, isDate(…)` 一样，只是 cached 是 nil 时返回 nil，不往下重算
        if cachedVersion == dataVersion {
            guard let cached else { return nil }
            if Calendar.current.isDate(cached.computedAt, inSameDayAs: now) { return cached }
        }
        let summary = summarize(now: now)
        cached = summary
        cachedVersion = dataVersion
        return summary
    }

    /// 从引擎取最近 31 天的每条回复和账本，按 Reply.merge 的规则合并（只在 queue 上调用）。
    /// 引擎没有新数据、而且不到一小时，就不重取。有新数据时只重取有变化的会话（见上面“增量重取”）；满一小时、
    /// 变化记录不全（引擎只留最近 256 次通知）、边界往回挪（时钟往回调了，或者调用的地方给的 now 比上一次早）、或者读不出来时整个重取
    /// 读库出错时（2026-11-10 验收 中-1）见 loadFailed：只在 catch 里调。标题先读（读不出来就一点不动），回复的行和账本在
    /// loadEverything 里也是先读出来再动内存
    private func loadFromEngine(now: Date) {
        guard let engine else { return }
        let count = engine.changeCount
        let stale = now.timeIntervalSince(lastEngineLoad) > 3600
        guard count != loadedChangeCount || stale else { return }
        let cutoff = now.addingTimeInterval(-keepDays * 86400)
        do {
            let titles = try engine.readSessionTitles()
            if !stale, loadedChangeCount >= 0, cutoff >= loadedCutoff,
               let changed = engine.changedSessions(after: loadedChangeCount, upTo: count),
               loadChanged(engine, sessions: changed, cutoff: cutoff, now: now) {
                incrementalLoads += 1
            } else {
                try loadEverything(engine, cutoff: cutoff, now: now)
                lastEngineLoad = now
                fullLoads += 1
            }
            loadedChangeCount = count
            aiTitles = titles
        } catch {
            loadFailed(error, count: count, now: now)
            return
        }
        dataVersion += 1
    }

    /// 读库出错（只在 loadFromEngine 的 catch 里调，2026-11-10 验收 中-1）。内存里的数一点没动（上面先读后改）。
    /// - 金额的摘要作废：update 返回 nil，App 显示 ⚠ 和原因，不显示 $0、不存摘要；dataVersion 不加。
    /// - 一次都没读成过（内存里没有数）：把自己标成“还不能算”，面板和会话历史显示提示（不是 $0），App 每分钟重新标一次再试。
    /// - 读成过：内存里的数留着（面板照旧显示上次的数）；60 秒内没有新数据就不再试（库一直坏着时不要每次刷新都整个重取一遍），
    ///   有新数据马上试；下次一律整个重取（loadedCutoff 设成很远的将来，增量重取那一支走不进去）。
    /// - 原因去掉报错里带的 SQL（“ in: SELECT …”）；日志只在原因变了、或者离上次记满 10 分钟时记一行
    private func loadFailed(_ error: Error, count: Int, now: Date) {
        let reason = Self.failureReasonText(error)
        lastFailureReason = reason
        cached = nil
        cachedVersion = dataVersion
        if fullLoads == 0 && incrementalLoads == 0 {
            readyLock.lock()
            engineReadyFlag = false
            readyLock.unlock()
        } else {
            loadedChangeCount = count
            loadedCutoff = .distantFuture
            lastEngineLoad = now.addingTimeInterval(-3600 + 60)
        }
        if Self.logsLoadFailures, lastFailureLog.map({ $0.reason != reason || now.timeIntervalSince($0.at) >= 600 }) ?? true {
            NSLog("ClaudeUsageBar：读库出错（%@），下次刷新再试", reason)
            lastFailureLog = (reason, now)
        }
        onLoadFailure?(reason)
    }

    /// 最近一次读库出错的原因（打开菜单时 refreshNow 给了 nil，用它马上显示 ⚠；只在出错以后读）
    func loadFailureReason() -> String? { queue.sync { lastFailureReason } }

    /// 出错的原因写成给人看的：去掉报错里带的 SQL（“ in: SELECT …”），太长的截断（只在出错时调）
    static func failureReasonText(_ error: Error) -> String {
        var reason = String(describing: error)
        if let sql = reason.range(of: " in: ") { reason = String(reason[..<sql.lowerBound]) }
        if reason.count > 160 { reason = String(reason.prefix(160)) + "…" }
        return reason
    }

    /// 一次都没读成过、标成“还不能算”以后再试（App 的重试计时器调，只在出错以后）：在 cost 队列上整个重取一次，读成了
    /// 才标成能算（先标成能算的话，面板正好这时去算、又出错，会显示一帧 $0）。completion 在 cost 队列上调，给的是读成了没有
    func retryFirstLoad(now: Date = Date(), _ completion: @escaping @Sendable (Bool) -> Void) {
        queue.async {
            self.loadFromEngine(now: now)
            let ok = self.fullLoads + self.incrementalLoads > 0
            if ok { self.markEngineReady() }
            completion(ok)
        }
    }

    /// 计费只算有 message.id 和 usage 的行；键是 message.id|requestId（只在 queue 上调用）
    private static func replyKey(_ b: BillingReply) -> String? {
        guard let id = b.messageId, b.hasUsage else { return nil }
        return id + "|" + (b.requestId ?? "")
    }

    /// 一条回复的各行（已经按时间、文件、文件里第几条排好）按 Reply.merge 合并。
    /// fork 副本会带着别的子代理的 ID：子代理 ID 取原件（owned）的，不取决于先读到哪个文件；没有原件时取第一个有的
    private static func mergedReply(_ rows: [CostRow]) -> Reply? {
        var out: Reply?
        var ownerAgent: String?
        for b in rows {
            var reply = Reply(time: b.timestamp, model: b.model)
            reply.tokens = TokenCounts(input: b.input, output: b.output, cacheRead: b.cacheRead, cacheWrite: b.cacheWrite)
            reply.cacheWrite1h = min(b.cacheWrite1h, b.cacheWrite)
            reply.webSearches = b.webSearches
            reply.fast = b.fast
            reply.usOnly = b.usOnly
            reply.sidechain = b.sidechain
            if b.sidechain {
                reply.agent = b.agentId
                if b.owned, let a = b.agentId { ownerAgent = a }
            }
            reply.sessions = [b.sessionId]
            if out == nil { out = reply } else { out!.merge(reply) }
        }
        if let ownerAgent { out?.agent = ownerAgent }
        return out
    }

    /// 一条回复的几行按什么先后合并：时间、文件、文件里第几条（和引擎给的顺序一样）。整个重取和增量重取都按它排，先后只由这里定
    private static func rowOrder(_ a: CostRow, _ b: CostRow) -> Bool {
        (a.timestamp, a.fileId, a.mid) < (b.timestamp, b.fileId, b.mid)
    }

    /// 整个重取（只在 queue 上调用）。引擎按（时间、文件、文件里第几条）给行，每条回复的行按这个顺序合并。
    /// 回复的行和账本都先读出来、再动内存里的数据：读不出来就抛错，原来的数据一点不动（2026-11-10 验收 中-1）。
    /// 回复的行那个数组在 do 里，建完 rowsByKey 就放（读账本的时候它还在）
    private func loadEverything(_ engine: TokenEfficiencyEngine, cutoff: Date, now: Date) throws {
        let ledgerRecords: [LedgerRecord]
        do {
            let billing = try engine.readBillingReplies(from: cutoff, to: now.addingTimeInterval(3600))
            ledgerRecords = try engine.readLedgers(writtenSince: cutoff)
            rowsByKey = [:]
            keysByFileSession = [:]
            stringPool = StringPool()
            for b in billing {
                guard let key = Self.replyKey(b) else { continue }
                let row = CostRow(b, pool: &stringPool)
                rowsByKey[key, default: []].append(row)
                keysByFileSession[row.fileSessionId, default: []].insert(key)
            }
        }
        replies = [:]
        replies.reserveCapacity(rowsByKey.count)
        sessionIndex = [:]
        for (key, unsorted) in rowsByKey {
            // 引擎已经按同样的先后给了；这里再排一次，先后只由 rowOrder 定（增量重取也按它排，两边不会不一样）
            let rows = unsorted.count > 1 ? unsorted.sorted(by: Self.rowOrder) : unsorted
            guard let reply = Self.mergedReply(rows) else { continue }
            replies[key] = reply
            for session in reply.sessions { sessionIndex[session, default: []].insert(key) }
        }
        snapshots = [:]
        ledgerKeysByFileSession = [:]
        for record in ledgerRecords {
            snapshots[record.key] = LedgerSnapshot(record: record)
            ledgerKeysByFileSession[record.fileSessionId, default: []].insert(record.key)
        }
        loadedCutoff = cutoff
    }

    /// 只重取这几个会话（文件所在的会话）的行和账本，只重新合并涉及的回复；31 天的边界往后挪了就去掉早于边界的
    /// （只在 queue 上调用）。读不出来时返回 false，由调用的地方改成整个重取。结果和同一时刻整个重取的逐条相同：
    /// 整个重取时 SQL 用的过滤（行的时间不早于边界、不晚于现在 + 1 小时；账本写入时间不早于边界）这里一样做，
    /// 只有一种例外：没变的会话里时间晚于（上次取的时候 + 1 小时）的行（时钟不对时才有），要等满一小时整个重取时才进来
    private func loadChanged(_ engine: TokenEfficiencyEngine, sessions changed: Set<String>, cutoff: Date, now: Date) -> Bool {
        var affected = Set<String>()
        if !changed.isEmpty {
            guard let rows = engine.billingReplies(fileSessions: changed, from: cutoff, to: now.addingTimeInterval(3600)),
                  let ledgers = engine.ledgers(fileSessions: changed, writtenSince: cutoff) else { return false }
            for s in changed {
                for key in keysByFileSession.removeValue(forKey: s) ?? [] {
                    affected.insert(key)
                    rowsByKey[key]?.removeAll { $0.fileSessionId == s }
                }
                for key in ledgerKeysByFileSession.removeValue(forKey: s) ?? [] { snapshots[key] = nil }
            }
            for b in rows {
                guard let key = Self.replyKey(b) else { continue }
                let row = CostRow(b, pool: &stringPool)
                rowsByKey[key, default: []].append(row)
                keysByFileSession[row.fileSessionId, default: []].insert(key)
                affected.insert(key)
            }
            for record in ledgers {
                snapshots[record.key] = LedgerSnapshot(record: record)
                ledgerKeysByFileSession[record.fileSessionId, default: []].insert(record.key)
            }
        }
        if cutoff > loadedCutoff {
            // 边界往后挪了：早于边界的行去掉（回复的时间是它各行里最早的，早于边界的回复才可能有要去掉的行）
            for (key, reply) in replies where reply.time < cutoff {
                guard let rows = rowsByKey[key] else { continue }
                let kept = rows.filter { $0.timestamp >= cutoff }
                guard kept.count != rows.count else { continue }
                affected.insert(key)
                rowsByKey[key] = kept
                for s in Set(rows.map(\.fileSessionId)) where !kept.contains(where: { $0.fileSessionId == s }) {
                    keysByFileSession[s]?.remove(key)
                    if keysByFileSession[s]?.isEmpty == true { keysByFileSession[s] = nil }
                }
            }
            // 账本：写入时间早于边界（或者没有）的去掉，和 SQL 的 COALESCE(written_before, mtime) >= 边界一样
            for (key, snap) in snapshots where snap.writtenBefore.map({ $0 < cutoff }) ?? true {
                snapshots[key] = nil
                for (s, keys) in ledgerKeysByFileSession where keys.contains(key) {
                    ledgerKeysByFileSession[s]?.remove(key)
                    if ledgerKeysByFileSession[s]?.isEmpty == true { ledgerKeysByFileSession[s] = nil }
                }
            }
            loadedCutoff = cutoff
        }
        for key in affected {
            for session in replies[key]?.sessions ?? [] {
                sessionIndex[session]?.remove(key)
                if sessionIndex[session]?.isEmpty == true { sessionIndex[session] = nil }
            }
            guard var rows = rowsByKey[key], !rows.isEmpty else {
                rowsByKey[key] = nil
                replies[key] = nil
                continue
            }
            rows.sort(by: Self.rowOrder)
            rowsByKey[key] = rows
            guard let reply = Self.mergedReply(rows) else { replies[key] = nil; continue }
            replies[key] = reply
            for session in reply.sessions { sessionIndex[session, default: []].insert(key) }
        }
        return true
    }

    /// 自检用：整个重取、只重取有变化的会话各几次；内存里的数据整理成一段文字（键排好序），两个实例比较是否逐条相同
    func loadCounters() -> (full: Int, incremental: Int) { queue.sync { (fullLoads, incrementalLoads) } }

    func debugStateText(now: Date) -> String {
        queue.sync {
            loadFromEngine(now: now)
            var lines: [String] = []
            for key in replies.keys.sorted() {
                let r = replies[key]!
                let t = r.tokens
                lines.append("R \(key) \(r.time.timeIntervalSince1970) \(r.model) \(t.input) \(t.output) \(t.cacheRead) \(t.cacheWrite) "
                             + "\(r.cacheWrite1h) \(r.webSearches) \(r.fast) \(r.usOnly) \(r.sidechain) \(r.agent ?? "-") "
                             + r.sessions.sorted().joined(separator: ","))
            }
            for key in snapshots.keys.sorted() {
                let s = snapshots[key]!
                lines.append("L \(key) \(s.sessionID) \(s.startTime) \(s.totalCost) \(s.writtenBefore?.timeIntervalSince1970 ?? -1) "
                             + s.models.keys.sorted().map { "\($0):\(s.models[$0]!.cost)" }.joined(separator: ","))
            }
            for session in sessionIndex.keys.sorted() {
                lines.append("S \(session) " + sessionIndex[session]!.sorted().joined(separator: ","))
            }
            for session in aiTitles.keys.sorted() { lines.append("T \(session) \(aiTitles[session]!)") }
            return lines.joined(separator: "\n")
        }
    }

    /// 按天的表：这次用的日历和“现在”。今天的日期或日历和表建起来时不一样，就清空（只在 queue 上调用）。返回今天 0 点
    private func prepareDayCache(calendar: Calendar, now: Date) -> Date {
        let today = calendar.startOfDay(for: now)
        if let context = dayOfTimeContext, context.today == today, context.calendar == calendar { return today }
        dayOfTime = [:]
        dayOfTimeContext = (calendar, today)
        return today
    }

    /// 这个时刻那天的 0 点：查表，没有才调 startOfDay（只在 queue 上调用；calendar 要和刚才 prepareDayCache 的一样）
    private func dayStart(of time: Date, calendar: Calendar) -> Date {
        if let day = dayOfTime[time] { return day }
        let day = calendar.startOfDay(for: time)
        dayOfTime[time] = day
        dayOfTimeMisses += 1
        return day
    }

    /// 自检用：一共用了几次上次的窗口金额、按天的表一共调了几次 startOfDay（不要在 queue 上调用）
    func cacheCounters() -> (windowHits: Int, dayMisses: Int) {
        queue.sync { (windowCacheHits, dayOfTimeMisses) }
    }

    /// 每本账（startTime 相同）总额最大、也就是最新的一行，以及这本账涉及的会话
    private func finalLedgers() -> [Double: (ledger: LedgerSnapshot, sessions: Set<String>)] {
        var finals: [Double: (ledger: LedgerSnapshot, sessions: Set<String>)] = [:]
        for s in snapshots.values {
            var entry = finals[s.startTime] ?? (s, [])
            entry.sessions.insert(s.sessionID)
            let f = entry.ledger
            if !(f.totalCost > s.totalCost
                 || (f.totalCost == s.totalCost && (f.writtenBefore ?? .distantPast) >= (s.writtenBefore ?? .distantPast))) {
                entry.ledger = s
            }
            finals[s.startTime] = entry
        }
        return finals
    }

    // MARK: 汇总

    private func summarize(now: Date) -> CostSummary {
        let calendar = Calendar.current
        let today = prepareDayCache(calendar: calendar, now: now)
        let starts = (0..<7).reversed().compactMap { calendar.date(byAdding: .day, value: -$0, to: today) }
        var days = starts.map { DayCost(day: $0) }
        var dayIndex: [Date: Int] = [:]
        for (i, day) in starts.enumerated() { dayIndex[day] = i }
        let buckets = DayBuckets(starts: starts, end: calendar.date(byAdding: .day, value: 1, to: today), calendar: calendar)
        let windowStart = starts.first ?? today
        var excluded: [String: Int] = [:], unpriced: [String: Int] = [:]
        var lastActivity: Date?

        // 账本按 startTime 分组；每本账取总额最大（也就是最新）的一行
        let ledgerGroups = finalLedgers()
        let finals = ledgerGroups.mapValues(\.ledger)
        let sessionsOfLedger = ledgerGroups.mapValues(\.sessions)
        var ledgersOfSession: [String: Set<Double>] = [:]
        for (start, group) in ledgerGroups {
            for session in group.sessions { ledgersOfSession[session, default: []].insert(start) }
        }

        struct Covered {
            var byModel: [String: (tokens: TokenCounts, cost: Double)] = [:]
            var byDay: [Date: Double] = [:]
        }
        var covered: [Double: Covered] = [:]

        for reply in replies.values {
            let named = !reply.model.isEmpty && reply.model != "<synthetic>"
            if named, reply.time >= windowStart, lastActivity.map({ reply.time > $0 }) ?? true { lastActivity = reply.time }
            guard let parts = reply.cost else {
                if named, reply.time >= windowStart {
                    if reply.model.hasPrefix("claude") {
                        unpriced[reply.model, default: 0] += 1
                    } else {
                        excluded[reply.model, default: 0] += 1
                    }
                }
                continue
            }
            // 边界能直接比大小时按边界分；不能（在 0 点切换夏令时的时区，切换前后几天）时查按天的表，和逐条 startOfDay 的结果一样
            let index = buckets.isExact ? buckets.index(of: reply.time)
                : buckets.index(ofDay: dayStart(of: reply.time, calendar: calendar))
            if let i = index {
                days[i].replyCost += parts
                days[i].replyTokens += reply.tokens
                days[i].replies += 1
                days[i].webSearches += reply.webSearches
                days[i].byModel[reply.model, default: 0] += parts.total
            }
            // 这条回复被哪本账覆盖：同一会话、在账本起点之后、在账本写入之前
            var ledgers = Set<Double>()
            for session in reply.sessions { ledgers.formUnion(ledgersOfSession[session] ?? []) }
            guard !ledgers.isEmpty else { continue }
            // 账本按天分摊要用；不在这 7 天里的查按天的表（原来每次现算）
            let day = index.map { buckets.starts[$0] } ?? dayStart(of: reply.time, calendar: calendar)
            for start in ledgers {
                guard let ledger = finals[start],
                      reply.time.timeIntervalSince1970 * 1000 >= start - 1000,
                      reply.time <= ledger.writtenBefore ?? .distantFuture else { continue }
                var c = covered[start] ?? Covered()
                let old = c.byModel[reply.model] ?? (TokenCounts(), 0)
                c.byModel[reply.model] = (old.tokens + reply.tokens, old.cost + parts.total)
                c.byDay[day, default: 0] += parts.total
                covered[start] = c
            }
        }

        // 后台调用 = 账本 − 账本覆盖的回复，按这本账各天的花费比例分摊
        var checks: [LedgerCheck] = []
        for (start, ledger) in finals {
            let c = covered[start] ?? Covered()
            var extra = 0.0, extraTokens = TokenCounts(), extraByModel: [String: Double] = [:], ledgerCost = 0.0
            for (model, m) in ledger.models where modelPrices[model] != nil {
                ledgerCost += m.cost
                let mine = c.byModel[model]
                let diff = m.cost - (mine?.cost ?? 0)
                guard diff > 0.000_001 else { continue }
                extra += diff
                extraByModel[model] = diff
                extraTokens += m.tokens.positiveDifference(mine?.tokens ?? TokenCounts())
            }
            let coveredTotal = c.byDay.values.reduce(0, +)
            let latest = c.byDay.keys.max() ?? calendar.startOfDay(for: ledger.writtenBefore ?? now)
            if latest >= windowStart {
                checks.append(LedgerCheck(startTime: Date(timeIntervalSince1970: start / 1000),
                                          sessions: (sessionsOfLedger[start] ?? []).sorted(),
                                          ledgerCost: ledgerCost, coveredReplies: coveredTotal, background: extra))
            }
            guard extra > 0 else { continue }
            let shares: [(Date, Double)] = coveredTotal > 0
                ? c.byDay.map { ($0.key, $0.value / coveredTotal) }
                : [(calendar.startOfDay(for: ledger.writtenBefore ?? now), 1)]
            for (day, share) in shares {
                guard let i = dayIndex[day] else { continue }
                days[i].background += extra * share
                days[i].backgroundTokens += extraTokens.scaled(share)
                for (model, value) in extraByModel { days[i].byModel[model, default: 0] += value * share }
            }
        }
        checks.sort { $0.startTime < $1.startTime }

        return CostSummary(days: days, excluded: excluded, unpriced: unpriced, ledgers: checks,
                           lastActivity: lastActivity, computedAt: now)
    }
}

// MARK: - 按窗口算（窗口用量面板用）

/// 一个窗口（一个 claude 进程）要算的范围。Equatable：窗口金额的缓存（WindowStatsInputs）拿它比
struct WindowQuery: Sendable, Equatable {
    let id: String
    let sessions: [String]          // 这个窗口里先后用过的会话（/clear、/resume 会换会话），最后一个是当前的
    let start: Date                 // 窗口打开的时间：只算这之后的回复（/resume 进来的旧对话不重复算）
    /// 窗口关掉的时间（还开着是 nil）：只算这之前的回复（2026-11-06）。同一个会话后来在别的窗口里接着用时，
    /// 后来的回复不再算进这个已关闭的窗口（原来没有这个上限，一条回复会算进好几个窗口）。
    /// App 没开着时关掉的窗口，这是最后一次看到它的时间（windows.json 的 endedAt），和会话历史（引擎的 History.swift）一样
    var end: Date? = nil
}

/// 一个窗口的用量
struct WindowStats: Sendable {
    static let minutes = 30         // 小曲线覆盖最近 30 分钟
    static let rateMinutes = 10     // 花费速度 = 最近 10 分钟平均每分钟

    var cost = CostParts()          // 有记录的回复（含子代理）
    var tokens = TokenCounts()
    var replies = 0
    var webSearches = 0
    var background = 0.0            // 后台调用：窗口退出或 /clear、Claude Code 写进账本后才有
    var backgroundTokens = TokenCounts()
    var subagentCost = 0.0
    var subagentTokens = TokenCounts()
    var subagents = 0               // 用过几个子代理
    var perMinute = [Double](repeating: 0, count: WindowStats.minutes)   // 每分钟花费，最后一个是当前这一分钟
    var lastReplyAt: Date?
    var model: String?              // 主对话最近一次回复用的模型
    var title: String?              // Claude Code 自动起的标题
    var unpriced = 0                // 没有价格的回复（非 Claude 模型等），不计入
    /// 每天花了多少（本地日期的 0 点 → 美元，2026-11-06）：回复按回复的时间；后台调用和菜单栏每天的金额一样，
    /// 按这本账覆盖到的回复各天的金额分到各天（账没覆盖到回复的，算在账写下的那天）。卡片上的“跨 N 天”“其中今天”用
    var dayTotals: [Date: Double] = [:]
    /// 和别的窗口共用会话、开着的时间又有重叠，而且重叠那段有回复（2026-11-06，做法 A）
    var sharings: [WindowSharing] = []

    var total: Double { cost.total + background }
    var totalTokens: Int { tokens.total + backgroundTokens.total }
    var ratePerMinute: Double { perMinute.suffix(Self.rateMinutes).reduce(0, +) / Double(Self.rateMinutes) }

    /// 花了钱的第一天到最后一天一共几天（只有一天或没花钱是 1）
    var spanDays: Int {
        let days = dayTotals.filter { $0.value > 0 }.keys
        guard let first = days.min(), let last = days.max() else { return 1 }
        return (Calendar.current.dateComponents([.day], from: first, to: last).day ?? 0) + 1
    }

    /// 今天（本地日期）花的
    func todayTotal(now: Date) -> Double { dayTotals[Calendar.current.startOfDay(for: now)] ?? 0 }

    /// 速度曲线（perMinute）：这些回复按“现在”放进最近 30 分钟的格子里，最后一格是现在这一分钟。
    /// 2026-11-07 从 stats(for:) 里拿出来（算法、累加的先后都没变）：用上次的窗口金额时，按新的“现在”现算这一样
    static func perMinute(_ priced: [PricedReply], now: Date) -> [Double] {
        var perMinute = [Double](repeating: 0, count: minutes)
        let minuteNow = floor(now.timeIntervalSince1970 / 60)
        for p in priced {
            let ago = Int(minuteNow - floor(p.time / 60))
            if ago >= 0 && ago < minutes { perMinute[minutes - 1 - ago] += p.cost }
        }
        return perMinute
    }
}

/// 窗口算到的一条有价格的回复：时刻（1970 年起的秒）和金额。速度曲线用（WindowStats.perMinute）
struct PricedReply: Sendable {
    let time: Double
    let cost: Double
}

/// computeWindowStats 读到的全部输入（2026-11-07，分支 panel-idle-cpu）。这些都和上次一样时，算出来的窗口金额和上次完全相同，
/// 直接用上次的结果（WindowStatsCache）；有一样不同就整个重算。以后 computeWindowStats 多读了什么，要加进这里。
/// 逐项（读代码核对过）：
/// - 回复、会话索引、账本、标题：只在 loadFromEngine 里换（整个重取，或者只重取有变化的会话，2026-11-08），换了就 dataVersion 加 1
///   （引擎解析到任何会话文件的新内容、或者满一小时重取一次）。所以用 dataVersion 代表。
/// - usesEngine：引擎回填完了没有（computeWindowStats 只在回填完以后才调，也放进来）。
/// - 窗口：每个窗口的 ID、用过的会话（按顺序）、打开和关掉的时间，连窗口的先后顺序（共用会话按这个顺序记）；要算合计的几组窗口。
/// - 日历：按天分（startOfDay）用的，含时区、日历类型等。
/// - “现在”：只在三处用到，这里放的是它们实际看的东西：今天 0 点（没覆盖到回复的账，写入时间未知时算在今天）；
///   每个窗口的打开时间是否不晚于现在（没写完的账算给哪个窗口）。第三处是速度曲线和共用会话那段的终点（两个窗口都开着时是现在），
///   不进键、每次按新的“现在”现算（WindowStatsCache.result）。时钟往回调也照样对。
/// - 不进键的：价格表、缓存写入的倍数、网页搜索的单价、曲线的格数这些是程序里写死的常量；这段代码不读设置项、环境变量和文件
///   （引擎从哪些文件夹读，在启动时就定了，读到的东西体现在 dataVersion 里）。
private struct WindowStatsInputs: Equatable {
    let dataVersion: Int
    let usesEngine: Bool
    let queries: [WindowQuery]
    let groups: [[String]]
    let calendar: Calendar
    let today: Date
    let openedByNow: [Bool]
}

/// 上次算的窗口金额（只存一份，只在 cost 队列上读写）
private struct WindowStatsCache {
    let inputs: WindowStatsInputs
    let stats: [String: WindowStats]
    let totals: [Double]
    let priced: [String: [PricedReply]]     // 每个窗口算到的有价格的回复，按 stats(for:) 累加的先后

    /// 用上次的结果：金额原样用，只按新的“现在”现算速度曲线和共用会话那段的终点（和 computeWindowStats 里一样算）
    func result(queries: [WindowQuery], now: Date) -> (stats: [String: WindowStats], totals: [Double]) {
        var ends: [String: Date?] = [:]
        for q in queries where ends[q.id] == nil { ends[q.id] = q.end }
        func end(_ id: String) -> Date { (ends[id] ?? nil) ?? now }
        var out = stats
        for id in stats.keys {
            guard var st = out[id] else { continue }
            st.perMinute = WindowStats.perMinute(priced[id] ?? [], now: now)
            for i in st.sharings.indices { st.sharings[i].to = min(end(id), end(st.sharings[i].otherID)) }
            out[id] = st
        }
        return (out, totals)
    }
}

/// 两份窗口金额逐项比（--dump-windows 的“缓存与重算一致”、自检「窗口金额的缓存」用）。不一样的列出来，一样就是空的。
/// 金额允许差 0.000 000 001 美元：两次重算时回复的先后可能不同（每次新建的 Set 遍历顺序不一样），浮点数加法的最后一位会变，
/// 这是原来就有的；数、时刻、会话、标题、模型一律要完全相同
func windowStatsDifferences(_ a: (stats: [String: WindowStats], totals: [Double]),
                            _ b: (stats: [String: WindowStats], totals: [Double])) -> [String] {
    func near(_ x: Double, _ y: Double) -> Bool { abs(x - y) <= 1e-9 }
    func nearParts(_ x: CostParts, _ y: CostParts) -> Bool {
        near(x.input, y.input) && near(x.output, y.output) && near(x.cacheRead, y.cacheRead)
            && near(x.cacheWrite, y.cacheWrite) && near(x.webSearch, y.webSearch)
    }
    var diffs: [String] = []
    if Set(a.stats.keys) != Set(b.stats.keys) { diffs.append("窗口不一样") }
    for id in a.stats.keys.sorted() {
        guard let x = a.stats[id], let y = b.stats[id] else { continue }
        var fields: [String] = []
        if !nearParts(x.cost, y.cost) || x.tokens != y.tokens || x.replies != y.replies || x.webSearches != y.webSearches {
            fields.append("回复的金额")
        }
        if !near(x.background, y.background) || x.backgroundTokens != y.backgroundTokens { fields.append("后台调用") }
        if x.subagents != y.subagents || !near(x.subagentCost, y.subagentCost) || x.subagentTokens != y.subagentTokens {
            fields.append("子代理")
        }
        if x.perMinute.count != y.perMinute.count || zip(x.perMinute, y.perMinute).contains(where: { !near($0, $1) }) {
            fields.append("速度曲线")
        }
        if Set(x.dayTotals.keys) != Set(y.dayTotals.keys)
            || x.dayTotals.contains(where: { !near($0.value, y.dayTotals[$0.key] ?? .nan) }) {
            fields.append("每天的金额")
        }
        if x.sharings != y.sharings { fields.append("共用会话") }
        if x.lastReplyAt != y.lastReplyAt || x.model != y.model || x.title != y.title || x.unpriced != y.unpriced {
            fields.append("最后回复、模型、标题或没有价格的回复")
        }
        if !fields.isEmpty { diffs.append("\(id)：" + fields.joined(separator: "、")) }
    }
    if a.totals.count != b.totals.count || zip(a.totals, b.totals).contains(where: { !near($0, $1) }) { diffs.append("合计") }
    return diffs
}

/// 和另一个窗口共用会话、开着的时间有重叠（2026-11-06，做法 A）：重叠那段的回复只算给后打开的窗口
struct WindowSharing: Sendable, Equatable {
    var otherID: String             // 另一个窗口的 ID
    var session: String             // 共用的会话（有几个就取第一个）
    var from: Date                  // 两个窗口都算“开着”的那段
    var to: Date
    var repliesHere: Int            // 重叠那段里算给这个窗口的回复
    var repliesThere: Int           // 重叠那段里算给另一个窗口的回复
}

extension CostTracker {
    /// 只读这些窗口用到的记录文件的新增部分，算出每个窗口的用量（同步，可在任何线程调用）
    func windowStats(_ queries: [WindowQuery], now: Date = Date()) -> [String: WindowStats] {
        // 现在不能算（引擎还没回填完）：什么都不读，返回空的；面板按 canCompute 显示“读取中…”
        guard canCompute else { return [:] }
        // 用引擎时，先在调用者的线程上让引擎读这些窗口用到的会话的新增内容（主记录和子代理记录，含 fork 出来的）。
        // 只看这几个会话；其他会话的新内容由金额刷新时读。面板在后台队列上调用；命令行在主线程
        if let engine, usesEngine {
            var sessions = Set<String>()
            for q in queries { sessions.formUnion(q.sessions) }
            engine.refreshSync(sessions: sessions)
        }
        return windowStatsWithTotals(queries, groups: [], now: now).stats
    }

    /// 同上，另外算几组窗口各自的合计（groups 是每组的窗口 ID，比如开着的、关掉的）。合计按回复去重、直接按回复算
    /// （2026-11-06 用户定：任何合计都不按窗口金额相加）：这组分到的回复取并集再加，后台调用每本账只算一次
    /// useCache 为 false 时不用、也不改上次的结果，整个重算（自检、--dump-windows 拿它和用缓存的比）
    /// refreshSessions 为 false 时不让引擎先读这些会话的新内容（会话历史窗口：几百个会话里很多文件已被清理，
    /// 每次都要到各个项目目录里找一遍、还占着引擎读文件的队列；新内容由面板和金额的刷新读，停顿点 3 的评审指出）
    func windowStatsWithTotals(_ queries: [WindowQuery], groups: [[String]], now: Date = Date(), useCache: Bool = true,
                               refreshSessions: Bool = true) -> (stats: [String: WindowStats], totals: [Double]) {
        // 现在不能算（引擎还没回填完）：什么都不读，返回空的；面板按 canCompute 显示“读取中…”
        guard canCompute else { return ([:], groups.map { _ in 0 }) }
        // 用引擎时，先在调用者的线程上让引擎读这些窗口用到的会话的新增内容（主记录和子代理记录，含 fork 出来的）。
        // 只看这几个会话；其他会话的新内容由金额刷新时读。面板在后台队列上调用；命令行在主线程
        if refreshSessions, let engine, usesEngine {
            var sessions = Set<String>()
            for q in queries { sessions.formUnion(q.sessions) }
            engine.refreshSync(sessions: sessions)
        }
        return queue.sync { computeWindowStats(queries, groups: groups, now: now, useCache: useCache) }
    }

    /// 只在 queue 上调用。输入（WindowStatsInputs）和上次一样就直接用上次的结果（2026-11-07，分支 panel-idle-cpu）：
    /// 面板每次刷新都调这里，空闲时数据、窗口、日期都不变，原来每次都从头重算一遍，结果都一样
    private func computeWindowStats(_ queries: [WindowQuery], groups: [[String]], now: Date, useCache: Bool = true)
        -> (stats: [String: WindowStats], totals: [Double]) {
        loadFromEngine(now: now)
        let calendar = Calendar.current
        let today = prepareDayCache(calendar: calendar, now: now)
        let inputs = WindowStatsInputs(dataVersion: dataVersion, usesEngine: usesEngine, queries: queries, groups: groups,
                                       calendar: calendar, today: today, openedByNow: queries.map { $0.start <= now })
        if useCache, let cache = windowCache, cache.inputs == inputs {
            windowCacheHits += 1
            return cache.result(queries: queries, now: now)
        }
        let extras = ledgerExtras(finalLedgers(), calendar: calendar)
        let assigned = assignedReplyKeys(queries)
        let zeroOwners = zeroCoverageOwners(extras, queries: queries, now: now)
        var result: [String: WindowStats] = [:]
        var priced: [String: [PricedReply]] = [:]
        for q in queries {
            let computed = stats(for: q, keys: assigned[q.id] ?? [], extras: extras, zeroOwners: zeroOwners, now: now,
                                 calendar: calendar)
            result[q.id] = computed.stats
            priced[q.id] = computed.priced
        }
        // 共用会话、开着的时间又重叠的窗口（做法 A）：重叠那段有回复才记
        let candidates = Dictionary(queries.map { ($0.id, windowReplyKeys(for: $0)) }, uniquingKeysWith: { a, _ in a })
        for (i, q1) in queries.enumerated() {
            for q2 in queries[(i + 1)...] {
                let shared = Set(q1.sessions).intersection(q2.sessions)
                guard let session = shared.sorted().first else { continue }
                let both = (candidates[q1.id] ?? []).intersection(candidates[q2.id] ?? [])
                guard !both.isEmpty else { continue }
                let here = both.filter { assigned[q1.id]?.contains($0) == true }.count
                let from = max(q1.start, q2.start).addingTimeInterval(-1)
                let to = min(q1.end ?? now, q2.end ?? now)
                result[q1.id]?.sharings.append(WindowSharing(otherID: q2.id, session: session, from: from, to: to,
                                                             repliesHere: here, repliesThere: both.count - here))
                result[q2.id]?.sharings.append(WindowSharing(otherID: q1.id, session: session, from: from, to: to,
                                                             repliesHere: both.count - here, repliesThere: here))
            }
        }
        let totals = groups.map { groupTotal($0, queries: queries, assigned: assigned, extras: extras, zeroOwners: zeroOwners) }
        if useCache { windowCache = WindowStatsCache(inputs: inputs, stats: result, totals: totals, priced: priced) }
        return (result, totals)
    }

    /// 一个窗口可能算哪些回复（replies 的键）：它用过的会话里、窗口开着的时候的回复，即打开时间 − 1 秒到关掉的时间
    /// （还开着就不设上限）。最后算给哪个窗口由 assignedReplyKeys 定
    private func windowReplyKeys(for q: WindowQuery) -> Set<String> {
        let from = q.start.addingTimeInterval(-1)
        let to = q.end ?? .distantFuture
        var keys = Set<String>()
        for session in q.sessions {
            for key in sessionIndex[session] ?? [] {
                guard let reply = replies[key], reply.time >= from, reply.time <= to else { continue }
                keys.insert(key)
            }
        }
        return keys
    }

    /// 每个窗口算哪些回复（窗口 ID → replies 的键）。先按 windowReplyKeys 找出每个窗口开着时的回复；一条回复落在好几个窗口里时
    /// （同一个会话、时间范围有重叠），只算给后打开的那个，打开时间一样就按窗口 ID（2026-11-06 用户定）。会重叠的情况：
    /// 前一个窗口关掉的时间是 App 发现它关掉的时候（最多晚一个面板刷新间隔），后一个窗口在那之前、或者关掉后 1 秒内就打开了；
    /// 两个窗口同时开着、用同一个会话。窗口的统计（stats）和核对（windowAttributionCheck）都用这一个，免得两边的规则不一样
    private func assignedReplyKeys(_ queries: [WindowQuery]) -> [String: Set<String>] {
        var owner: [String: WindowQuery] = [:]
        for q in queries {
            for key in windowReplyKeys(for: q) {
                if let current = owner[key], (current.start, current.id) >= (q.start, q.id) { continue }
                owner[key] = q
            }
        }
        var result: [String: Set<String>] = [:]
        for q in queries { result[q.id] = [] }
        for (key, q) in owner { result[q.id, default: []].insert(key) }
        return result
    }

    /// 一本账的后台调用，不分窗口（账里的 Claude 模型花费 − 账覆盖到的有记录的回复）。顺序和 ledgers 一样，免得加的先后变了
    private struct LedgerExtra {
        let start: Double                   // 账的起点（毫秒）
        let ledger: LedgerSnapshot
        let sessions: Set<String>
        let coveredKeys: [String]           // 账覆盖到的回复，和金额、日期一一对应
        let coveredCosts: [Double]
        let coveredDays: [Date]             // 回复那天（本地日期的 0 点）
        let coveredTotal: Double
        let extra: Double
        let extraTokens: TokenCounts
    }

    private func ledgerExtras(_ ledgers: [Double: (ledger: LedgerSnapshot, sessions: Set<String>)],
                              calendar: Calendar) -> [LedgerExtra] {
        ledgers.map { start, group in
            let ledger = group.ledger
            var coveredByModel: [String: (tokens: TokenCounts, cost: Double)] = [:]
            var keys: [String] = [], costs: [Double] = [], days: [Date] = []
            var coveredTotal = 0.0
            var ledgerKeys = Set<String>()
            for session in group.sessions { ledgerKeys.formUnion(sessionIndex[session] ?? []) }
            for key in ledgerKeys {
                guard let reply = replies[key], let parts = reply.cost,
                      reply.time.timeIntervalSince1970 * 1000 >= start - 1000,
                      reply.time <= ledger.writtenBefore ?? .distantFuture else { continue }
                let old = coveredByModel[reply.model] ?? (TokenCounts(), 0)
                coveredByModel[reply.model] = (old.tokens + reply.tokens, old.cost + parts.total)
                coveredTotal += parts.total
                keys.append(key)
                costs.append(parts.total)
                days.append(dayStart(of: reply.time, calendar: calendar))
            }
            var extra = 0.0, extraTokens = TokenCounts()
            for (model, m) in ledger.models where modelPrices[model] != nil {
                let covered = coveredByModel[model]
                let diff = m.cost - (covered?.cost ?? 0)
                guard diff > 0.000_001 else { continue }
                extra += diff
                extraTokens += m.tokens.positiveDifference(covered?.tokens ?? TokenCounts())
            }
            return LedgerExtra(start: start, ledger: ledger, sessions: group.sessions, coveredKeys: keys, coveredCosts: costs,
                               coveredDays: days, coveredTotal: coveredTotal, extra: extra, extraTokens: extraTokens)
        }
    }

    /// 没有覆盖到任何回复的账（只有后台调用的那次进程）算给哪个窗口：账在它开着时开始记（账在窗口打开以后写的、
    /// 账的起点不晚于窗口关掉）、又用这本账的会话的窗口里，后打开的那个（和回复的规则一样，做法 A）
    private func zeroCoverageOwners(_ extras: [LedgerExtra], queries: [WindowQuery], now: Date) -> [Double: String] {
        var owners: [Double: String] = [:]
        for le in extras where le.extra > 0 && le.coveredTotal <= 0 {
            let ledgerStart = Date(timeIntervalSince1970: le.start / 1000)
            let fits = queries.filter { q in
                !le.sessions.isDisjoint(with: q.sessions) && (le.ledger.writtenBefore ?? now) >= q.start
                    && (q.end.map { ledgerStart <= $0 } ?? true)
            }
            if let owner = fits.max(by: { ($0.start, $0.id) < ($1.start, $1.id) }) { owners[le.start] = owner.id }
        }
        return owners
    }

    /// keys 这些回复在一本账覆盖到的回复里占多少（按金额）
    private func coveredShare(_ le: LedgerExtra, keys: Set<String>) -> Double {
        var mine = 0.0
        for (i, key) in le.coveredKeys.enumerated() where keys.contains(key) { mine += le.coveredCosts[i] }
        return mine / le.coveredTotal
    }

    /// 一个窗口的用量；另外返回它算到的有价格的回复（时刻和金额，按累加的先后），用上次的结果时拿来现算速度曲线
    private func stats(for q: WindowQuery, keys: Set<String>, extras: [LedgerExtra], zeroOwners: [Double: String],
                       now: Date, calendar: Calendar) -> (stats: WindowStats, priced: [PricedReply]) {
        var st = WindowStats()
        let mine = Set(q.sessions)
        var agents = Set<String>()
        var lastMain: Date?
        var priced: [PricedReply] = []
        for key in keys {
            guard let reply = replies[key] else { continue }
            guard let parts = reply.cost else {
                if !reply.model.isEmpty && reply.model != "<synthetic>" { st.unpriced += 1 }
                continue
            }
            st.cost += parts
            st.tokens += reply.tokens
            st.replies += 1
            st.webSearches += reply.webSearches
            st.dayTotals[dayStart(of: reply.time, calendar: calendar), default: 0] += parts.total
            if reply.sidechain {
                st.subagentCost += parts.total
                st.subagentTokens += reply.tokens
                if let agent = reply.agent { agents.insert(agent) }
            } else if lastMain.map({ reply.time > $0 }) ?? true {
                lastMain = reply.time
                st.model = reply.model
            }
            if st.lastReplyAt.map({ reply.time > $0 }) ?? true { st.lastReplyAt = reply.time }
            priced.append(PricedReply(time: reply.time.timeIntervalSince1970, cost: parts.total))
        }
        st.perMinute = WindowStats.perMinute(priced, now: now)
        st.subagents = agents.count
        for session in q.sessions.reversed() {
            if let title = aiTitles[session] { st.title = title; break }
        }

        // 后台调用：和整体汇总同一个算法（账本 − 账本覆盖的回复），按这个窗口分到的回复占这本账的花费比例分摊；
        // 账没覆盖到任何回复时，整本算给 zeroCoverageOwners 定的那个窗口
        for le in extras where le.extra > 0 && !le.sessions.isDisjoint(with: mine) {
            let share = le.coveredTotal > 0 ? coveredShare(le, keys: keys) : (zeroOwners[le.start] == q.id ? 1 : 0)
            guard share > 0 else { continue }
            st.background += le.extra * share
            st.backgroundTokens += le.extraTokens.scaled(share)
            // 分到各天：和菜单栏每天的金额同一个分法（summarize 里“按这本账各天的花费比例分摊”）
            if le.coveredTotal > 0 {
                for (i, key) in le.coveredKeys.enumerated() where keys.contains(key) {
                    st.dayTotals[le.coveredDays[i], default: 0] += le.extra * le.coveredCosts[i] / le.coveredTotal
                }
            } else {
                st.dayTotals[calendar.startOfDay(for: le.ledger.writtenBefore ?? now), default: 0] += le.extra
            }
        }
        return (st, priced)
    }

    /// 一组窗口的合计：分到的回复取并集再加，后台调用每本账只算一次（按这组分到的回复占的比例；账没覆盖到回复的，
    /// 算给它的那个窗口在这组里才算）。各窗口金额加起来应该和它一样（核对里比）
    private func groupTotal(_ ids: [String], queries: [WindowQuery], assigned: [String: Set<String>],
                            extras: [LedgerExtra], zeroOwners: [Double: String]) -> Double {
        let members = Set(ids)
        var keys = Set<String>(), sessions = Set<String>()
        for q in queries where members.contains(q.id) {
            keys.formUnion(assigned[q.id] ?? [])
            sessions.formUnion(q.sessions)
        }
        var total = 0.0
        for key in keys { total += replies[key]?.cost?.total ?? 0 }
        for le in extras where le.extra > 0 && !le.sessions.isDisjoint(with: sessions) {
            if le.coveredTotal > 0 {
                total += le.extra * coveredShare(le, keys: keys)
            } else if let owner = zeroOwners[le.start], members.contains(owner) {
                total += le.extra
            }
        }
        return total
    }

    /// 窗口金额的核对（2026-11-06，查到同一条回复算进了好几个窗口以后加的）：
    /// 1. 每条回复最多算进一个窗口；2. 每一天，各窗口在这天的回复金额加起来不超过这天的回复总额（都不含后台调用）。
    /// 用和窗口统计同一份分配（assignedReplyKeys）。--dump-windows 的最后一段、自检「窗口金额不重复」用它
    /// 3. 各窗口的金额加起来 = 按回复去重算的合计（2026-11-06，做法 A）
    /// 4. 近 7 天每一天：各窗口那天的金额加起来 + 不在这些窗口里的 = 菜单栏那天的总额（2026-11-07，见 menuDayCheck）
    /// 5. 缓存与重算一致（2026-11-07，分支 panel-idle-cpu，见 checkWindowCache）
    func windowAttributionCheck(_ queries: [WindowQuery], now: Date = Date()) -> WindowAttributionCheck {
        guard canCompute else { return WindowAttributionCheck() }     // 和窗口统计一样：不能算就什么都不读
        // 先照常读一遍新增的内容：核对的是面板看到的同一份数据
        _ = windowStatsWithTotals(queries, groups: [], now: now)
        // 下面几项在同一次 queue.sync 里算，用的是同一份回复和账
        return queue.sync {
            let groups = [queries.map(\.id)]
            let computed = computeWindowStats(queries, groups: groups, now: now)
            var result = computeAttributionCheck(queries, now: now)
            result.cardsTotal = computed.stats.values.reduce(0) { $0 + $1.total }
            result.replyTotal = computed.totals.first ?? 0
            result.menuDays = menuDayCheck(queries, stats: computed.stats, now: now)
            result.cache = checkWindowCache(queries, groups: groups, now: now)
            return result
        }
    }

    /// 缓存与重算（2026-11-07）：刚才算过一遍、输入没变，这时再算一次应该直接用上次的结果；再关掉缓存从头重算一次，两边逐项比。
    /// 顺便记下两次各用了多少 CPU 时间（只在 queue 上调用）
    private func checkWindowCache(_ queries: [WindowQuery], groups: [[String]], now: Date) -> WindowCacheCheck {
        let hits = windowCacheHits
        let t0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let cached = computeWindowStats(queries, groups: groups, now: now)
        let t1 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let fresh = computeWindowStats(queries, groups: groups, now: now, useCache: false)
        let t2 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        return WindowCacheCheck(windows: queries.count, usedCache: windowCacheHits == hits + 1,
                                differences: windowStatsDifferences(cached, fresh),
                                cachedSeconds: Double(t1 - t0) / 1e9, freshSeconds: Double(t2 - t1) / 1e9)
    }

    /// 菜单栏每天的金额和窗口每天的金额对账（2026-11-07 用户要的）。各窗口加起来一般比菜单栏少：有的用量不在这些窗口里
    /// （没在 App 看到的窗口里跑的会话、窗口打开以前的回复、前几天关掉的窗口、某个窗口关掉以后会话里的回复）。
    /// 所以比的是：各窗口那天的金额加起来 + 不在这些窗口里的 = 菜单栏那天的总额。“不在这些窗口里的”= 没算给任何窗口的回复、
    /// 它们分到的后台调用、没覆盖到回复又没算给窗口的账；后台调用和菜单栏一样，按这本账覆盖到的回复各天的金额分（summarize）。
    /// 菜单栏这边直接调 summarize，不另写一遍：窗口按天的分法和菜单栏的不一样时，这里就对不上
    private func menuDayCheck(_ queries: [WindowQuery], stats: [String: WindowStats], now: Date) -> [MenuDayCheck] {
        let calendar = Calendar.current
        _ = prepareDayCache(calendar: calendar, now: now)
        let extras = ledgerExtras(finalLedgers(), calendar: calendar)
        let zeroOwners = zeroCoverageOwners(extras, queries: queries, now: now)
        var inWindows = Set<String>()
        for keys in assignedReplyKeys(queries).values { inWindows.formUnion(keys) }
        var windows: [Date: Double] = [:], outside: [Date: Double] = [:]
        for st in stats.values {
            for (day, value) in st.dayTotals { windows[day, default: 0] += value }
        }
        for (key, reply) in replies where !inWindows.contains(key) {
            guard let parts = reply.cost else { continue }
            outside[dayStart(of: reply.time, calendar: calendar), default: 0] += parts.total
        }
        for le in extras where le.extra > 0 {
            if le.coveredTotal > 0 {
                for (i, key) in le.coveredKeys.enumerated() where !inWindows.contains(key) {
                    outside[le.coveredDays[i], default: 0] += le.extra * le.coveredCosts[i] / le.coveredTotal
                }
            } else if zeroOwners[le.start] == nil {
                outside[calendar.startOfDay(for: le.ledger.writtenBefore ?? now), default: 0] += le.extra
            }
        }
        return summarize(now: now).days.map {
            MenuDayCheck(day: $0.day, windows: windows[$0.day] ?? 0, outside: outside[$0.day] ?? 0, menu: $0.total)
        }
    }

    private func computeAttributionCheck(_ queries: [WindowQuery], now: Date) -> WindowAttributionCheck {
        let calendar = Calendar.current
        _ = prepareDayCache(calendar: calendar, now: now)
        var result = WindowAttributionCheck()
        result.windows = queries.count
        var owners: [String: Int] = [:]
        var windowDays: [Date: Double] = [:]
        for (_, keys) in assignedReplyKeys(queries) {
            for key in keys {
                owners[key, default: 0] += 1
                if let reply = replies[key], let parts = reply.cost {
                    windowDays[dayStart(of: reply.time, calendar: calendar), default: 0] += parts.total
                }
            }
        }
        result.replies = owners.count
        for (key, n) in owners where n > 1 {
            result.sharedReplies += 1
            result.sharedCost += (replies[key]?.cost?.total ?? 0) * Double(n - 1)
        }
        var dayTotals: [Date: Double] = [:]
        for reply in replies.values {
            guard let parts = reply.cost else { continue }
            let day = dayStart(of: reply.time, calendar: calendar)
            if windowDays[day] != nil { dayTotals[day, default: 0] += parts.total }
        }
        for (day, sum) in windowDays where sum > (dayTotals[day] ?? 0) + 0.000_001 {
            result.dayExcess.append((day: day, windows: sum, total: dayTotals[day] ?? 0))
        }
        result.dayExcess.sort { $0.day < $1.day }
        return result
    }
}

/// 窗口金额的核对结果（--dump-windows、自检用）
struct WindowAttributionCheck: Sendable {
    var windows = 0                 // 核对了几个窗口
    var replies = 0                 // 这些窗口一共算了多少条回复（去重后）
    var sharedReplies = 0           // 算进了不止一个窗口的回复
    var sharedCost = 0.0            // 因此多算的金额（一条回复算进 n 个窗口，多算 n − 1 份）
    /// 各窗口在这天的回复金额加起来，超过了这天的回复总额
    var dayExcess: [(day: Date, windows: Double, total: Double)] = []
    var cardsTotal = 0.0            // 各窗口的金额（含后台调用）加起来
    var replyTotal = 0.0            // 按回复去重算的合计（含后台调用，每本账只算一次）
    var totalsMatch: Bool { abs(cardsTotal - replyTotal) <= 0.000_001 }
    /// 菜单栏近 7 天每天的对账，最早的在前，最后一个是今天（2026-11-07）
    var menuDays: [MenuDayCheck] = []
    var menuDaysMatch: Bool { !menuDays.isEmpty && menuDays.allSatisfy(\.matches) }
    /// 缓存与重算（2026-11-07）
    var cache = WindowCacheCheck()
    var isClean: Bool { sharedReplies == 0 && dayExcess.isEmpty && totalsMatch && menuDaysMatch && cache.matches }
}

/// 缓存与重算一致（--dump-windows 最后一行，2026-11-07）：输入没变时再算一次用了上次的结果，而且和关掉缓存重算的逐项相同
struct WindowCacheCheck: Sendable {
    var windows = 0
    var usedCache = false           // 再算一次时确实用了上次的结果
    var differences: [String] = []  // 和重算的不一样的（windowStatsDifferences）
    var cachedSeconds = 0.0         // 用上次的结果那次的 CPU 时间
    var freshSeconds = 0.0          // 关掉缓存重算那次的 CPU 时间
    var matches: Bool { usedCache && differences.isEmpty }
}

/// 菜单栏某一天的对账（含后台调用）：各窗口这天的金额加起来 + 不在这些窗口里的 = 菜单栏这天的总额
struct MenuDayCheck: Sendable {
    let day: Date                   // 本地日期的 0 点
    let windows: Double             // 各窗口这天的金额加起来（卡片上“其中今天”的那个数，按天分好的）
    let outside: Double             // 不在这些窗口里的
    let menu: Double                // 菜单栏这天的总额
    var difference: Double { windows + outside - menu }
    var matches: Bool { abs(difference) <= 0.000_001 }
}

/// --dump-windows 最后一段
func windowAttributionText(_ c: WindowAttributionCheck) -> String {
    var lines = ["核对（每条回复最多算进一个窗口，各窗口加起来等于按回复算的合计；每天各窗口的回复金额加起来不超过那天的总额，不含后台调用；"
                 + "近 7 天每天各窗口的金额加上不在这些窗口里的，等于菜单栏那天的总额，含后台调用）："]
    if c.sharedReplies == 0 && c.totalsMatch {
        lines.append("  ✓ \(c.windows) 个窗口一共 \(c.replies) 条回复，没有一条算进两个窗口；各窗口加起来 \(moneyText(c.cardsTotal))，"
                     + "和按回复算的合计一样")
    } else if c.sharedReplies > 0 {
        lines.append("  ⚠ \(c.sharedReplies) 条回复算进了不止一个窗口，多算 \(moneyText(c.sharedCost))")
    } else {
        lines.append("  ⚠ 各窗口加起来 \(moneyText(c.cardsTotal))，按回复算的合计是 \(moneyText(c.replyTotal))")
    }
    if c.dayExcess.isEmpty {
        lines.append("  ✓ 每天各窗口的金额加起来都不超过那天的总额")
    } else {
        for d in c.dayExcess {
            lines.append("  ⚠ \(dayDateText(d.day, format: "M/d"))：各窗口加起来 \(moneyText(d.windows))，那天的回复总共 \(moneyText(d.total))")
        }
    }
    if c.menuDaysMatch, let today = c.menuDays.last {
        lines.append("  ✓ 今天各窗口加起来 \(moneyText(today.windows))，加上不在这些窗口里的 \(moneyText(today.outside))，"
                     + "等于菜单栏今天的 \(moneyText(today.menu))；近 7 天每天都对得上（后台调用两边同一个分法）")
    } else if c.menuDays.isEmpty {
        lines.append("  ⚠ 没算出菜单栏每天的金额")
    } else {
        for d in c.menuDays where !d.matches {
            lines.append("  ⚠ \(dayDateText(d.day, format: "M/d"))：各窗口加起来 \(moneyText(d.windows))，不在这些窗口里的 \(moneyText(d.outside))，"
                         + "菜单栏那天是 \(moneyText(d.menu))，差 \(String(format: "%+.6f", d.difference)) 美元")
        }
    }
    // 缓存与重算（2026-11-07，分支 panel-idle-cpu）
    let cache = c.cache
    func ms(_ seconds: Double) -> String { String(format: "%.1f", seconds * 1000) }
    if cache.matches {
        lines.append("  ✓ 缓存与重算一致：输入没变，再算一次用了上次的结果，\(cache.windows) 个窗口的金额、每天的金额、速度曲线、共用会话和合计"
                     + "都和关掉缓存重算的一样（重算一次用了 \(ms(cache.freshSeconds)) 毫秒 CPU，用上次的结果 \(ms(cache.cachedSeconds)) 毫秒）")
    } else if !cache.usedCache {
        lines.append("  ⚠ 缓存没用上：输入没变，再算一次却又从头重算了"
                     + (cache.differences.isEmpty ? "" : "；和重算的也不一样：" + cache.differences.prefix(5).joined(separator: "；")))
    } else {
        lines.append("  ⚠ 缓存与重算不一致：" + cache.differences.prefix(5).joined(separator: "；"))
    }
    return lines.joined(separator: "\n")
}

// MARK: - 文字格式

func moneyText(_ value: Double) -> String {
    if value <= 0 { return "$0" }
    if value < 0.01 { return "<$0.01" }
    if value >= 1000 { return "$" + groupedNumber(Int(value.rounded())) }
    return String(format: "$%.2f", value)
}

/// 8,532 / 47.1万 / 122万 / 1.32亿
func tokenText(_ n: Int) -> String {
    if n >= 100_000_000 { return String(format: "%.2f亿", Double(n) / 1e8) }
    if n >= 1_000_000 { return String(format: "%.0f万", Double(n) / 1e4) }
    if n >= 10_000 { return String(format: "%.1f万", Double(n) / 1e4) }
    return groupedNumber(n)
}

func groupedNumber(_ n: Int) -> String {
    let digits = String(abs(n))
    var out = ""
    for (i, ch) in digits.enumerated() {
        if i > 0, (digits.count - i) % 3 == 0 { out.append(",") }
        out.append(ch)
    }
    return n < 0 ? "-" + out : out
}

/// 今天 / 昨天 / 10/24 周六
func dayLabel(_ day: Date, now: Date = Date()) -> String {
    let calendar = Calendar.current
    if calendar.isDate(day, inSameDayAs: now) { return "今天" }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) {
        return "昨天"
    }
    return dayDateText(day, format: "M/d EEE")
}

func dayDateText(_ day: Date, format: String) -> String {
    cachedDateFormatter(format, locale: chineseLocale).string(from: day)
}

private let chineseLocale = Locale(identifier: "zh_CN")
private let dateFormatters = NSCache<NSString, DateFormatter>()

/// 按「格式、地区、时区」缓存的日期格式器。新建一个要加载 ICU 规则，很慢，而面板每次刷新都要给每张卡片写悬停提示。
/// 地区和时区也算在键里：系统改了时区或地区，照样用新的，结果和每次新建一样
func cachedDateFormatter(_ format: String, locale: Locale = .current) -> DateFormatter {
    let key = "\(format)|\(locale.identifier)|\(TimeZone.current.identifier)" as NSString
    if let formatter = dateFormatters.object(forKey: key) { return formatter }
    let formatter = DateFormatter()
    formatter.locale = locale
    formatter.dateFormat = format
    dateFormatters.setObject(formatter, forKey: key)
    return formatter
}

/// 命令行 --dump-cost 的输出
/// --dump-replies：每条回复和每行账本一行，制表符分隔（和引擎的数据逐条对账用；只有 ID 和数字）。
/// N 现在的时间（毫秒）；R 键、模型、最早时间、输入、输出、缓存读、缓存写、其中 1 小时、网页搜索、快速、美国境内、子代理、子代理 ID、会话；
/// L 键（文件路径#字节位置）、会话、startTime、总花费、写入上界、按模型（模型:输入,输出,缓存读,缓存写,花费;…）
func repliesReport(_ tracker: CostTracker, now: Date = Date()) -> String {
    let (replies, ledgers) = tracker.debugRecords(now: now)
    func ms(_ d: Date?) -> String { d.map { String(Int64(($0.timeIntervalSince1970 * 1000).rounded())) } ?? "-" }
    var lines = ["N\t\(ms(now))"]
    for (key, r) in replies {
        let flags = [r.fast, r.usOnly, r.sidechain].map { $0 ? "1" : "0" }.joined(separator: "\t")
        lines.append(["R", key, r.model, ms(r.time), String(r.tokens.input), String(r.tokens.output),
                      String(r.tokens.cacheRead), String(r.tokens.cacheWrite), String(r.cacheWrite1h),
                      String(r.webSearches), flags, r.agent ?? "-", r.sessions.sorted().joined(separator: ",")]
            .joined(separator: "\t"))
    }
    for (key, l) in ledgers {
        let models = l.models.keys.sorted().map { id -> String in
            let m = l.models[id]!
            return "\(id):\(m.tokens.input),\(m.tokens.output),\(m.tokens.cacheRead),\(m.tokens.cacheWrite),"
                + String(format: "%.10f", m.cost)
        }.joined(separator: ";")
        lines.append(["L", key, l.sessionID, String(format: "%.3f", l.startTime), String(format: "%.10f", l.totalCost),
                      ms(l.writtenBefore), models].joined(separator: "\t"))
    }
    return lines.joined(separator: "\n")
}

func costReport(_ s: CostSummary) -> String {
    var out: [String] = []
    let asOf = s.lastActivity.map { dayDateText($0, format: "M月d日 HH:mm:ss") } ?? "无记录"
    out.append("本机 Claude Code · 按 Anthropic 官方 API 标价折算（美元）· 最近一条回复：\(asOf)")
    out.append("")
    func pad(_ text: String, _ width: Int) -> String {
        let w = text.unicodeScalars.reduce(0) { $0 + ($1.value > 0x2E80 ? 2 : 1) }
        return text + String(repeating: " ", count: max(1, width - w))
    }
    out.append(pad("日期", 14) + pad("花费", 12) + pad("其中后台调用", 14) + pad("tokens", 16) + "回复")
    for d in s.days {
        out.append(pad(dayDateText(d.day, format: "M/d EEE"), 14) + pad(moneyText(d.total), 12)
                   + pad(moneyText(d.background), 14) + pad(groupedNumber(d.tokens), 16) + "\(d.replies)")
    }
    out.append(pad("近 7 天合计", 14) + pad(moneyText(s.weekTotal), 12)
               + pad(moneyText(s.days.reduce(0) { $0 + $1.background }), 14) + groupedNumber(s.weekTokens))
    var byModel: [String: Double] = [:]
    for d in s.days { for (m, v) in d.byModel { byModel[m, default: 0] += v } }
    if !byModel.isEmpty {
        out.append("按模型：" + byModel.sorted { $0.value > $1.value }
            .map { "\(modelDisplayName($0.key)) \(moneyText($0.value))" }.joined(separator: " · "))
    }
    if !s.excluded.isEmpty {
        out.append("未计入（非 Claude 模型）：" + s.excluded.sorted { $0.key < $1.key }
            .map { "\($0.key) \($0.value) 次回复" }.joined(separator: "，"))
    }
    if !s.unpriced.isEmpty {
        out.append("未计入（价格表里没有）：" + s.unpriced.sorted { $0.key < $1.key }
            .map { "\($0.key) \($0.value) 次回复" }.joined(separator: "，"))
    }
    if !s.ledgers.isEmpty {
        out.append("")
        out.append("和 Claude Code 自己的账本核对（已结束的会话）：")
        for l in s.ledgers {
            out.append("  账本 \(dayDateText(l.startTime, format: "M/d HH:mm:ss")) 会话 "
                       + l.sessions.map { String($0.prefix(8)) }.joined(separator: ",")
                       + "：账本 \(String(format: "$%.4f", l.ledgerCost))，有记录的回复 \(String(format: "$%.4f", l.coveredReplies))，"
                       + "后台调用 \(String(format: "$%.4f", l.background))")
        }
    }
    return out.joined(separator: "\n")
}

// MARK: - 金额回归基准（2026-11-07，删旧的读文件代码之前冻结）

/// gzip -n 压出来的数据解开：10 字节的头（没有文件名和时间）、raw deflate、最后 8 字节是 CRC 和长度（长度对不上就当坏了）
func gunzipped(_ data: Data) -> Data? {
    let s = data.startIndex
    guard data.count > 18, data[s] == 0x1f, data[s + 1] == 0x8b, data[s + 2] == 8, data[s + 3] == 0 else { return nil }
    guard let out = try? (data.subdata(in: (s + 10)..<(data.endIndex - 8)) as NSData).decompressed(using: .zlib) as Data
    else { return nil }
    let size = data.subdata(in: (data.endIndex - 4)..<data.endIndex).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
    return UInt32(truncatingIfNeeded: out.count) == UInt32(littleEndian: size) ? out : nil
}

/// 自检「金额回归基准」：仓库 testdata/golden-cost 的夹具（从真实记录里截的、打过码：子代理和 fork 副本、后台调用、跨 0 点、
/// session-owner、Haiku、非 Claude 模型、<synthetic>、7 天以外、几种账）由 build.sh 编进 App（GoldenCostData.swift）。
/// 写进临时文件夹（文件的修改时间设成固定的时刻），用这个程序自己跑 `--dump-cost --projects <夹具> --now <固定的时刻>`
/// （环境变量 TZ 设成固定的时区），输出要和存下的标准答案逐字相同。标准答案是删旧代码之前存的，当时引擎和旧代码给出一样的结果。
/// 有意改了金额、要更新标准答案：先列出全部差异、逐条说明原因，用户确认后才改 testdata 里的文件（testdata/golden-cost/README.md）
func runGoldenCostSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    func text(_ base64: String) -> String? { Data(base64Encoded: base64).flatMap { String(data: $0, encoding: .utf8) } }
    guard let settings = text(goldenCostSettingsBase64), let expected = text(goldenCostExpectedBase64),
          let archive = Data(base64Encoded: goldenCostArchiveBase64).flatMap(gunzipped).flatMap({ String(data: $0, encoding: .utf8) })
    else {
        check("编进 App 的夹具和标准答案读得出来", false)
        return false
    }
    var values: [String: String] = [:]
    for line in settings.split(separator: "\n") {
        let parts = line.split(separator: "=", maxSplits: 1)
        if parts.count == 2 { values[String(parts[0])] = String(parts[1]) }
    }
    // 拆开：每个文件前面一行“=== 相对路径”
    var files: [(path: String, content: String)] = []
    for line in archive.split(separator: "\n", omittingEmptySubsequences: false) {
        if line.hasPrefix("=== ") {
            files.append((String(line.dropFirst(4)), ""))
        } else if !files.isEmpty, !line.isEmpty {
            files[files.count - 1].content += line + "\n"
        }
    }
    let replies = files.reduce(0) { $0 + $1.content.components(separatedBy: #""type":"assistant""#).count - 1 }
    guard let nowText = values["now"], let now = ISO8601DateFormatter().date(from: nowText), let zone = values["timeZone"],
          TimeZone(identifier: zone) != nil else {
        check("夹具的设置（固定的时刻、时区）读得出来", false)
        return false
    }
    check("夹具：\(files.count) 个会话记录文件（其中子代理 \(files.filter { $0.path.contains("/subagents/") }.count) 个）、"
          + "\(replies) 行助手回复；固定在 \(nowText)、\(zone) 时区",
          files.count == 15 && replies > 150)

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("cub-golden-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    let projects = root.appendingPathComponent("projects")
    var written = true
    for f in files {
        let url = projects.appendingPathComponent(f.path)
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try f.content.write(to: url, atomically: true, encoding: .utf8)
            // 最后一本账后面没有带时间的记录时，写入时间按文件的修改时间算：设成固定的时刻
            try fm.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
        } catch { written = false }
    }
    guard written else { check("夹具写进临时文件夹", false); return false }

    // 用这个程序自己跑 --dump-cost：时区用环境变量 TZ 定死，免得换了时区按天分得不一样
    let process = Process()
    process.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
    process.arguments = ["--dump-cost", "--projects", projects.path, "--now", nowText]
    var environment = ProcessInfo.processInfo.environment
    environment["TZ"] = zone
    environment["CUB_ENGINE_DB"] = nil
    process.environment = environment
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    var output = ""
    do {
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        output = String(data: data, encoding: .utf8) ?? ""
    } catch {
        check("跑得起 --dump-cost（\(error.localizedDescription)）", false)
        return false
    }
    let same = process.terminationStatus == 0 && output == expected
    check("引擎算出的 --dump-cost 和标准答案逐字相同（\(expected.split(separator: "\n").count) 行；"
          + "近 7 天的每天、后台调用、按模型、未计入的、账本核对）", same)
    if !same {
        let a = output.split(separator: "\n", omittingEmptySubsequences: false)
        let e = expected.split(separator: "\n", omittingEmptySubsequences: false)
        for i in 0..<max(a.count, e.count) where (i < a.count ? a[i] : "") != (i < e.count ? e[i] : "") {
            print("    第 \(i + 1) 行：标准答案「\(i < e.count ? e[i] : "")」，现在「\(i < a.count ? a[i] : "")」")
        }
        if process.terminationStatus != 0 { print("    --dump-cost 的退出码 \(process.terminationStatus)") }
    }
    print(ok ? "金额回归基准全部通过" : "金额回归基准有失败")
    return ok
}

// MARK: - 自检（--selftest）：金额的增量重取（2026-11-08，开发笔记 2.10）

/// 金额回归基准的夹具写进临时文件夹，引擎从头读。一个 CostTracker 一直开着：第一次整个重取，之后引擎有新数据时只重取有变化的
/// 会话；每一步都和新建的 CostTracker（整个重取）在同一时刻比：内存里的回复、账本、会话索引、标题逐条相同，金额报告逐字相同
func runIncrementalLoadSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    guard let archive = Data(base64Encoded: goldenCostArchiveBase64).flatMap(gunzipped).flatMap({ String(data: $0, encoding: .utf8) }),
          let settings = Data(base64Encoded: goldenCostSettingsBase64).flatMap({ String(data: $0, encoding: .utf8) }) else {
        check("编进 App 的夹具读得出来", false)
        return false
    }
    var files: [(path: String, content: String)] = []
    for line in archive.split(separator: "\n", omittingEmptySubsequences: false) {
        if line.hasPrefix("=== ") { files.append((String(line.dropFirst(4)), "")) }
        else if !files.isEmpty, !line.isEmpty { files[files.count - 1].content += line + "\n" }
    }
    let nowText = settings.split(separator: "\n").first { $0.hasPrefix("now=") }.map { String($0.dropFirst(4)) } ?? ""
    guard let now = ISO8601DateFormatter().date(from: nowText) else { check("夹具的固定时刻读得出来", false); return false }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("cub-incremental-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    let projects = root.appendingPathComponent("projects")
    do {
        for f in files {
            let url = projects.appendingPathComponent(f.path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try f.content.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
        }
    } catch { check("夹具写进临时文件夹", false); return false }
    guard let engine = try? makeCostEngine(roots: [projects], databaseURL: root.appendingPathComponent("efficiency.sqlite"),
                                           foreground: true, keepsAllDetails: true) else {
        check("引擎打得开（临时库）", false)
        return false
    }
    engine.backfillSync()
    engine.refreshSync()
    let kept = CostTracker(engine: engine)
    kept.markEngineReady()
    func fresh() -> CostTracker { let t = CostTracker(engine: engine); t.markEngineReady(); return t }
    func same(_ at: Date) -> (Bool, Int) {
        let a = kept.debugStateText(now: at), b = fresh().debugStateText(now: at)
        let ra = kept.refreshNow(now: at).map(costReport), rb = fresh().refreshNow(now: at).map(costReport)
        return (a == b && ra != nil && ra == rb && !a.isEmpty, a.split(separator: "\n").count)
    }
    // 夹具里的一行（按类型找），改几样再追加到同一个文件末尾
    func lines(_ path: String) -> [[String: Any]] {
        ((try? String(contentsOf: projects.appendingPathComponent(path), encoding: .utf8)) ?? "").split(separator: "\n")
            .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
    }
    func append(_ path: String, _ records: [[String: Any]]) {
        guard let h = try? FileHandle(forWritingTo: projects.appendingPathComponent(path)) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        for r in records {
            if let d = try? JSONSerialization.data(withJSONObject: r, options: [.sortedKeys]) { try? h.write(contentsOf: d + Data("\n".utf8)) }
        }
    }
    func stamp(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: d)
    }
    let mainFiles = files.map(\.path).filter { !$0.contains("/subagents/") }.sorted()
    let agentFiles = files.map(\.path).filter { $0.contains("/subagents/") }.sorted()
    let withUsage: (String) -> [[String: Any]] = { path in
        lines(path).filter { ($0["type"] as? String) == "assistant" && (($0["message"] as? [String: Any])?["usage"] != nil) }
    }

    // 0. 第一次：整个重取
    var (equal, n) = same(now)
    var counters = kept.loadCounters()
    check("第一次整个重取（\(n) 行状态），和新建的一样", equal && counters.full == 1 && counters.incremental == 0)

    // 1. 一个主会话追加两条新回复，另一条已有的回复多写一行（用量更大：合并取大的）
    var t = now.addingTimeInterval(120)
    if let target = mainFiles.first(where: { withUsage($0).count >= 2 }) {
        let base = withUsage(target)
        var news: [[String: Any]] = []
        for (i, src) in base.prefix(2).enumerated() {
            var r = src
            var m = r["message"] as? [String: Any] ?? [:]
            m["id"] = "msg_incremental_\(i)"
            r["message"] = m
            r["requestId"] = "req_incremental_\(i)"
            r["uuid"] = "00000000-0000-4000-8000-0000000c0de\(i)"
            r["timestamp"] = stamp(now.addingTimeInterval(Double(60 + i)))
            news.append(r)
        }
        var grown = base[base.count - 1]
        var m = grown["message"] as? [String: Any] ?? [:]
        var u = m["usage"] as? [String: Any] ?? [:]
        u["output_tokens"] = ((u["output_tokens"] as? Int) ?? 0) + 777
        m["usage"] = u
        grown["message"] = m
        grown["uuid"] = "00000000-0000-4000-8000-0000000c0dee"
        news.append(grown)
        append(target, news)
    }
    engine.refreshSync()
    (equal, n) = same(t)
    counters = kept.loadCounters()
    check("一个会话有新回复、一条回复用量变大：只重取这个会话，结果和整个重取一样", equal && counters.full == 1 && counters.incremental == 1)

    // 2. 子代理的文件追加一行（它算在主会话名下）
    t = t.addingTimeInterval(120)
    if let agent = agentFiles.first(where: { !withUsage($0).isEmpty }), var r = withUsage(agent).first {
        var m = r["message"] as? [String: Any] ?? [:]
        m["id"] = "msg_incremental_agent"
        r["message"] = m
        r["requestId"] = "req_incremental_agent"
        r["uuid"] = "00000000-0000-4000-8000-0000000c0da0"
        r["timestamp"] = stamp(now.addingTimeInterval(200))
        append(agent, [r])
    }
    engine.refreshSync()
    (equal, n) = same(t)
    counters = kept.loadCounters()
    check("子代理的文件有新回复：只重取它的主会话，结果和整个重取一样", equal && counters.full == 1 && counters.incremental == 2)

    // 3. 一个会话写了新的账本（cost-state）
    t = t.addingTimeInterval(120)
    if let target = mainFiles.first(where: { lines($0).contains { ($0["type"] as? String) == "cost-state" } }),
       var r = lines(target).last(where: { ($0["type"] as? String) == "cost-state" }) {
        r["totalCostUSD"] = ((r["totalCostUSD"] as? Double) ?? 0) + 1.5
        append(target, [r])
    }
    engine.refreshSync()
    (equal, n) = same(t)
    counters = kept.loadCounters()
    check("一个会话写了新的账本：只重取这个会话，账本、后台调用和整个重取一样", equal && counters.full == 1 && counters.incremental == 3)

    // 一条回复（换了 ID）：时间、会话 ID 照给的
    func copied(_ src: [String: Any], id: String, uuid: String, at: Date, session: String? = nil, extraOutput: Int = 0) -> [String: Any] {
        var r = src
        var m = r["message"] as? [String: Any] ?? [:]
        m["id"] = id
        if extraOutput != 0 {
            var u = m["usage"] as? [String: Any] ?? [:]
            u["output_tokens"] = ((u["output_tokens"] as? Int) ?? 0) + extraOutput
            m["usage"] = u
        }
        r["message"] = m
        r["requestId"] = "req_" + id
        r["uuid"] = uuid
        r["timestamp"] = stamp(at)
        if let session { r["sessionId"] = session }
        return r
    }

    // 3b. 同一次刷新里两个会话都有新回复
    t = t.addingTimeInterval(120)
    let twoTargets = mainFiles.filter { !withUsage($0).isEmpty }.prefix(2)
    for (i, path) in twoTargets.enumerated() {
        append(path, [copied(withUsage(path)[0], id: "msg_incremental_two_\(i)", uuid: "00000000-0000-4000-8000-0000000c0db\(i)",
                             at: now.addingTimeInterval(Double(300 + i)))])
    }
    engine.refreshSync()
    (equal, n) = same(t)
    counters = kept.loadCounters()
    check("同一次刷新里 \(twoTargets.count) 个会话都有新回复：一次只重取这几个会话，结果和整个重取一样",
          twoTargets.count == 2 && equal && counters.full == 1 && counters.incremental == 4)

    // 3c. 新开一个会话文件，里面是另一个会话的几条回复的原样副本（同一个 message.id 和 requestId，像 --fork-session）：
    //     同一条回复的行分在两个会话的文件里；再只改新的那一边（一条副本的用量变大），原来那边的行要留着一起合并
    t = t.addingTimeInterval(120)
    let forkSession = "00000000-0000-4000-8000-0000000f0f01"
    var forkFile: String?
    if let source = mainFiles.first(where: { withUsage($0).count >= 3 }) {
        let dir = (source as NSString).deletingLastPathComponent
        let path = (dir as NSString).appendingPathComponent(forkSession + ".jsonl")
        let originals = Array(withUsage(source).prefix(3))
        let copies = originals.enumerated().map { i, r -> [String: Any] in
            var c = r
            c["uuid"] = "00000000-0000-4000-8000-0000000f0f1\(i)"
            c["sessionId"] = forkSession
            let when = ((r["timestamp"] as? String).flatMap(isoDate) ?? now).addingTimeInterval(30)
            c["timestamp"] = stamp(when)
            return c
        }
        let url = projects.appendingPathComponent(path)
        let text = copies.compactMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
            .map { String(decoding: $0, as: UTF8.self) + "\n" }.joined()
        try? text.write(to: url, atomically: true, encoding: .utf8)
        forkFile = path
    }
    engine.refreshSync()
    (equal, n) = same(t)
    counters = kept.loadCounters()
    let forkOK = equal && counters.incremental == 5
    t = t.addingTimeInterval(120)
    if let forkFile, var grown = lines(forkFile).first {
        grown["uuid"] = "00000000-0000-4000-8000-0000000f0f20"
        var m = grown["message"] as? [String: Any] ?? [:]
        var u = m["usage"] as? [String: Any] ?? [:]
        u["output_tokens"] = ((u["output_tokens"] as? Int) ?? 0) + 555
        m["usage"] = u
        grown["message"] = m
        append(forkFile, [grown])
    }
    engine.refreshSync()
    (equal, n) = same(t)
    counters = kept.loadCounters()
    check("新会话文件里是另一个会话几条回复的副本（行分在两个会话里），再只改副本那边：两次都只重取新会话，原来那边的行留着一起合并，结果和整个重取一样",
          forkFile != nil && forkOK && equal && counters.full == 1 && counters.incremental == 6)

    // 3d. 带 fork 副本的会话（子代理的文件里是主线程回复的副本，各带不同的子代理 ID）：截短其中一个子代理的文件
    t = t.addingTimeInterval(120)
    // 挑和别的文件共用 message.id 最多的那个子代理文件（fork 副本最多的）
    var idsByFile: [String: Set<String>] = [:]
    for f in files.map(\.path) { idsByFile[f] = Set(withUsage(f).compactMap { ($0["message"] as? [String: Any])?["id"] as? String }) }
    func sharedIds(_ f: String) -> Int {
        let mine = idsByFile[f] ?? []
        var total = 0
        for (other, ids) in idsByFile where other != f { total += mine.intersection(ids).count }
        return total
    }
    let forkAgentFile = agentFiles.max { sharedIds($0) < sharedIds($1) }
    if let forkAgentFile {
        let url = projects.appendingPathComponent(forkAgentFile)
        let all = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n", omittingEmptySubsequences: true)
        try? (all.prefix(max(1, all.count / 2)).joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
    engine.refreshSync()
    (equal, n) = same(t)
    counters = kept.loadCounters()
    check("带 fork 副本的会话截短一个子代理的文件：只重取这个会话，副本那几条回复重新合并，结果和整个重取一样",
          forkAgentFile != nil && equal && counters.full == 1 && counters.incremental == 7)

    // 4. 31 天的边界往后挪过最早的那本账：早于边界的回复和账本去掉；有一条回复的两行横跨边界，只去掉早的那行
    let earliestLedger = engine.ledgers(writtenSince: .distantPast).compactMap(\.writtenBefore).min() ?? now
    let later = earliestLedger.addingTimeInterval(CostTracker.keepDays * 86400 + 900)   // 挪过以后边界 = 那本账 + 15 分钟
    let ledgerFiles = Set(files.map(\.path).filter { p in lines(p).contains { ($0["type"] as? String) == "cost-state" } })
    let straddleHome = mainFiles.first { !ledgerFiles.contains($0) && !withUsage($0).isEmpty }
    let straddleOther = mainFiles.last { !ledgerFiles.contains($0) && !withUsage($0).isEmpty && $0 != straddleHome }
    var straddle: [String: Any]?
    if let straddleHome {
        let r = copied(withUsage(straddleHome)[0], id: "msg_incremental_straddle", uuid: "00000000-0000-4000-8000-0000000c0da2",
                       at: earliestLedger.addingTimeInterval(300))
        append(straddleHome, [r])
        straddle = r
    }
    engine.refreshSync()
    _ = kept.debugStateText(now: later.addingTimeInterval(-1800))                      // 隔了很久：整个重取一次（边界 = 那本账 − 15 分钟）
    let ledgersBefore = kept.debugStateText(now: later.addingTimeInterval(-1800)).split(separator: "\n").filter { $0.hasPrefix("L ") }.count
    if let straddle, let straddleOther,
       let session = lines(straddleOther).compactMap({ $0["sessionId"] as? String }).first {
        var copy = straddle
        copy["uuid"] = "00000000-0000-4000-8000-0000000c0da3"
        copy["timestamp"] = stamp(later.addingTimeInterval(-120))
        copy["sessionId"] = session
        append(straddleOther, [copy])
    }
    engine.refreshSync()
    (equal, n) = same(later)
    counters = kept.loadCounters()
    let stateAfter = kept.debugStateText(now: later)
    let ledgersAfter = stateAfter.split(separator: "\n").filter { $0.hasPrefix("L ") }.count
    let straddleKept = stateAfter.contains("R msg_incremental_straddle|req_msg_incremental_straddle ")
    check("31 天的边界往后挪过最早的那本账（账本 \(ledgersBefore) → \(ledgersAfter) 本）、一条回复的两行横跨边界（留下晚的那行）："
          + "结果和整个重取一样（\(n) 行状态）",
          straddleOther != nil && equal && ledgersAfter < ledgersBefore && straddleKept && counters.full == 2 && counters.incremental == 8)

    // 5. 一个会话文件被改写（只剩前 60% 的行，换了 inode）：引擎从头重读这个文件，库里后面那些行没了，这里也要去掉
    if let target = mainFiles.max(by: { withUsage($0).count < withUsage($1).count }) {
        let url = projects.appendingPathComponent(target)
        let all = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n", omittingEmptySubsequences: false)
        let keep = all.prefix(Int(Double(all.count) * 0.6)).joined(separator: "\n") + "\n"
        try? keep.write(to: url, atomically: true, encoding: .utf8)
    }
    engine.refreshSync()
    (equal, n) = same(later.addingTimeInterval(120))
    counters = kept.loadCounters()
    check("一个会话文件被改写、少了后面的行：只重取这个会话，去掉没了的回复，结果和整个重取一样（\(n) 行状态）",
          equal && counters.full == 2 && counters.incremental == 9)
    print(ok ? "金额的增量重取全部通过" : "金额的增量重取有失败")
    return ok
}

private func isoDate(_ s: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.date(from: s) ?? ISO8601DateFormatter().date(from: s)
}
