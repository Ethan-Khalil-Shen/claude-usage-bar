import Foundation

// MARK: - token 口径

/// 一条或多条回复的原始 token（来自 `message.usage`）。
public struct TokenUsage: Sendable, Equatable, Codable {
    public var input: Int
    public var cacheWrite5m: Int
    public var cacheWrite1h: Int
    public var cacheRead: Int
    public var output: Int
    /// `output_tokens_details.thinking_tokens`，已经包含在 `output` 里，只作参考。
    public var thinking: Int

    public init(input: Int = 0, cacheWrite5m: Int = 0, cacheWrite1h: Int = 0, cacheRead: Int = 0,
                output: Int = 0, thinking: Int = 0) {
        self.input = input
        self.cacheWrite5m = cacheWrite5m
        self.cacheWrite1h = cacheWrite1h
        self.cacheRead = cacheRead
        self.output = output
        self.thinking = thinking
    }

    public static let zero = TokenUsage()

    public var cacheWrite: Int { cacheWrite5m + cacheWrite1h }

    /// 原始 token：四项 usage 直接相加（缓存写入算两个细分项之和）。
    public var raw: Int { input + cacheWrite5m + cacheWrite1h + cacheRead + output }

    /// 额度估算（加权单位）。
    public func weighted(_ w: TokenWeights) -> Double {
        Double(input) * w.input + Double(cacheWrite5m) * w.cacheWrite5m + Double(cacheWrite1h) * w.cacheWrite1h
            + Double(cacheRead) * w.cacheRead + Double(output) * w.output
    }

    public static func + (a: TokenUsage, b: TokenUsage) -> TokenUsage {
        TokenUsage(input: a.input + b.input, cacheWrite5m: a.cacheWrite5m + b.cacheWrite5m,
                   cacheWrite1h: a.cacheWrite1h + b.cacheWrite1h, cacheRead: a.cacheRead + b.cacheRead,
                   output: a.output + b.output, thinking: a.thinking + b.thinking)
    }

    public static func += (a: inout TokenUsage, b: TokenUsage) { a = a + b }
}

/// 额度估算的权重，以普通输入 token 为 1（开发说明“token 口径”一节）。
public struct TokenWeights: Sendable, Equatable, Codable {
    public var input: Double
    public var cacheWrite5m: Double
    public var cacheWrite1h: Double
    public var cacheRead: Double
    public var output: Double

    public init(input: Double = 1, cacheWrite5m: Double = 1.25, cacheWrite1h: Double = 2,
                cacheRead: Double = 0.1, output: Double = 5) {
        self.input = input
        self.cacheWrite5m = cacheWrite5m
        self.cacheWrite1h = cacheWrite1h
        self.cacheRead = cacheRead
        self.output = output
    }

    public static let standard = TokenWeights()
}

/// 按模型区分的权重表：模型名以某个前缀开头时用对应的权重，否则用默认值。
public struct WeightTable: Sendable, Equatable, Codable {
    public var defaultWeights: TokenWeights
    public var byModelPrefix: [String: TokenWeights]

    public init(defaultWeights: TokenWeights = .standard, byModelPrefix: [String: TokenWeights] = [:]) {
        self.defaultWeights = defaultWeights
        self.byModelPrefix = byModelPrefix
    }

    /// 默认表。缓存读取的倍数按模型区分，其余权重各模型相同（2026-10-29 按 Anthropic 官方定价页核对：
    /// https://platform.claude.com/docs/en/about-claude/pricing ）：
    /// Claude Opus 5.5、Claude Sonnet 5.5 是普通输入的 0.05；Claude Fable 5.1、Claude Mythos 5.1 是 0.025；其他模型 0.1。
    /// 订阅额度和 API 价格没有公开的对应关系，这组权重只是相对比例的代理。
    public static let standard = WeightTable(byModelPrefix: [
        "claude-opus-5-5": TokenWeights(cacheRead: 0.05),
        "claude-sonnet-5-5": TokenWeights(cacheRead: 0.05),
        "claude-fable-5-1": TokenWeights(cacheRead: 0.025),
        "claude-mythos-5-1": TokenWeights(cacheRead: 0.025),
    ])

    public func weights(for model: String) -> TokenWeights {
        let hit = byModelPrefix.keys.filter { model.hasPrefix($0) }.max { $0.count < $1.count }
        return hit.flatMap { byModelPrefix[$0] } ?? defaultWeights
    }

    /// 按模型分别加权后求和。按模型名的顺序加：字典的遍历顺序每个进程不同，有三个以上模型时末位会有差别。
    public func weighted(_ byModel: [String: TokenUsage]) -> Double {
        byModel.keys.sorted().reduce(0) { $0 + byModel[$1]!.weighted(weights(for: $1)) }
    }
}

// MARK: - 计费用的原始数据

/// 计费用的原始回复记录（一个文件里一条回复一行，不去重）。字段和 ClaudeUsageBar 从记录里读的一样。
public struct BillingReply: Sendable, Equatable {
    /// `message.id`；记录里没有时为 nil（ClaudeUsageBar 不计这种行）。
    public var messageId: String?
    public var requestId: String?
    /// 这一行自己的 sessionId（fork 副本可能和所在文件的会话不同）。
    public var sessionId: String
    public var agentId: String?
    public var isSidechain: Bool
    /// 原始模型名（没有去掉 `[1m]` 和日期后缀）。
    public var model: String
    public var timestamp: Date
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    /// `cache_creation_input_tokens` 原值（5 分钟 + 1 小时）。
    public var cacheWrite: Int
    /// 其中 1 小时缓存的部分（`cache_creation.ephemeral_1h_input_tokens`）。
    public var cacheWrite1h: Int
    public var webSearches: Int
    public var speed: String?
    public var inferenceGeo: String?
    /// 记录里有 `message.usage`。
    public var hasUsage: Bool
    /// claude / synthetic（API 报错的占位回复）/ other（非 Claude 模型）。
    public var family: String
    /// 这一行属于含对应 api-request 的文件；fork 带来的副本为 false。
    public var isOwned: Bool
    public var isSubagentFile: Bool
    /// 所在的会话文件。
    public var filePath: String
    /// 所在文件的会话（子 agent 的文件也是主会话的 ID）：引擎的变化通知按它报，宿主按它增量重取（2026-11-08）
    public var fileSessionId: String
    /// 库里这一行的位置（哪个文件、文件里第几条）：和时间一起定一个确定的先后，整个重取和增量重取按同一个顺序合并（2026-11-08）
    public var fileId: Int64
    public var mid: Int64
}

/// `cost-state` 账本里一个模型的累计用量（原始模型名）。
public struct LedgerModelEntry: Sendable, Codable, Equatable {
    public var model: String
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheWrite: Int
    public var cost: Double
}

/// 一条 `cost-state` 账本行。`startTime` 相同的是同一本连续的账。
public struct LedgerRecord: Sendable, Equatable {
    /// 唯一键：文件路径 # 字节位置（和 ClaudeUsageBar 的写法一样）。
    public var key: String
    public var sessionId: String
    /// 账本起点（毫秒）。
    public var startTime: Double
    public var totalCost: Double
    public var models: [LedgerModelEntry]
    /// 写入时间的上界：之后第一条带时间的记录的时间；后面没有时是文件的修改时间。
    public var writtenBefore: Date?
    /// 所在文件的会话（宿主按它增量重取，2026-11-08）
    public var fileSessionId: String
}

// MARK: - 请求和对账

/// `api-request` 的状态（开发说明规则 1、11）。
public enum RequestStatus: String, Sendable, Codable, CaseIterable {
    /// 有回复（`requestRef` 指向它）。
    case answered
    /// 没有回复，随后重发了 `requestDigest` 相同的请求。
    case retry
    /// 没有回复，随后是 API 报错的占位回复（限流、服务器错误等）。
    case apiError = "api_error"
    /// 没有回复，后面既不是重发也不是报错：用户中断。
    case interrupted
    /// 文件里最后一条、还没有回复的请求，会话进程仍在运行：可能仍在进行。
    case inFlight = "in_flight"
}

public struct RequestCounts: Sendable, Equatable, Codable {
    public var total = 0
    public var answered = 0
    public var retry = 0
    public var apiError = 0
    public var interrupted = 0
    public var inFlight = 0

    public init() {}

    /// 浪费分类里的“API 重试”：重试 + API 报错（没有 usage，只计次数）。
    public var apiRetry: Int { retry + apiError }

    mutating func add(_ status: RequestStatus, _ n: Int = 1) {
        total += n
        switch status {
        case .answered: answered += n
        case .retry: retry += n
        case .apiError: apiError += n
        case .interrupted: interrupted += n
        case .inFlight: inFlight += n
        }
    }
}

/// 对账：有请求记录的 Claude 回复都对上一条 api-request；没有回复的请求全部归类。
public struct Reconciliation: Sendable, Equatable, Codable {
    /// 去重后、本会话自己的 Claude 回复数（不含 fork 带来的副本、占位回复和非 Claude 模型）。
    public var claudeReplies: Int
    /// 其中 `requestRef` 能对上本文件 api-request 的回复数。
    public var repliesWithRequest: Int
    public var requests: RequestCounts
    /// 其中没有请求记录的回复数：fork 出来的子 agent 自己的回复（它的文件里不记 api-request），按 message.id|requestId 只算一次。
    /// 计入用量，不做浪费分类（“未分析”）。
    public var repliesWithoutRequest: Int = 0

    /// 公式：回复数 = 有请求记录的回复数 + 没有请求记录的回复数；有请求记录的回复数 = 有回复的请求数；
    /// 请求数 − 有回复的请求数 = 重试 + API 报错 + 中断 + 进行中。
    public var holds: Bool {
        claudeReplies == repliesWithRequest + repliesWithoutRequest
            && repliesWithRequest == requests.answered
            && requests.total - requests.answered == requests.retry + requests.apiError + requests.interrupted + requests.inFlight
    }
}

/// 一次 `api-request` 的记录和还原出的上下文大小。
public struct RequestRecord: Sendable, Codable {
    public var id: String
    public var sessionId: String
    public var agentId: String?
    public var sequence: Int
    public var timestamp: Date?
    public var querySource: String?
    public var model: String?
    public var status: RequestStatus
    public var episodeIndex: Int?
    /// 还原出的消息条数（`base` 的前 `keep` 条 + `tail`）。
    public var messageCount: Int
    /// 下一次请求在 `base` 上去掉的末尾消息数（中断、重试时会去掉）。
    public var droppedFromBase: Int
    /// 还原出的上下文字符数（不含图片），加上 system 和 tools 的字符数。
    public var contextCharacters: Int
    public var imageCount: Int
    /// 估算的上下文 token：字符数 ÷ 本文件实测的字符/token 比值 + 图片估算。
    public var estimatedContextTokens: Int
    /// 还原时哈希对不上的消息数；大于 0 时上下文大小是估算。
    public var unresolvedMessages: Int
    public var cacheBreakpointsValid: Bool
    public var cacheTTLSeconds: Int
    /// 有回复时，回复的 usage。
    public var usage: TokenUsage?
    public var cacheMissReason: String?
}

/// 一条去重后的回复的用量（给计费等宿主模块用）。
public struct ReplyUsage: Sendable, Codable {
    public var messageId: String
    public var requestId: String?
    public var sessionId: String
    public var agentId: String?
    public var isSidechain: Bool
    public var model: String
    public var timestamp: Date?
    public var usage: TokenUsage
    public var webSearchRequests: Int
    public var webFetchRequests: Int
    public var speed: String?
    public var inferenceGeo: String?
}

// MARK: - 会话和 episode

public struct SubagentTotals: Sendable, Equatable, Codable {
    public var count = 0
    public var usageByModel: [String: TokenUsage] = [:]
    public var requests = RequestCounts()
    public var toolCalls = 0

    public init() {}

    public var usage: TokenUsage { usageByModel.values.reduce(.zero, +) }
}

public struct SessionSummary: Sendable, Codable {
    public var sessionId: String
    /// `~/.claude/projects` 下的编码目录名。
    public var projectDirectory: String
    /// 会话第一条带 `cwd` 的记录（开发说明规则 2）。
    public var cwd: String?
    /// 最后一条 `ai-title`。
    public var title: String?
    public var firstActivity: Date?
    public var lastActivity: Date?
    /// 主线程的用量（按模型）。
    public var mainUsageByModel: [String: TokenUsage]
    public var subagents: SubagentTotals
    /// 主线程 + 子 agent 的加权合计。
    public var weighted: Double
    public var reconciliation: Reconciliation
    public var episodes: Int
    public var compacts: Int
    public var slashCommandsTriggered: Int
    public var slashCommandsExcluded: Int
    /// 非 Claude 模型的回复（单独标出，不计入用量）。
    public var nonClaudeReplies: Int
    /// fork 出来的子 agent 继承的回复副本（不计入用量）。fork 子 agent 自己的回复不算副本，见 `Reconciliation.repliesWithoutRequest`。
    public var copiedReplies: Int
    public var isLive: Bool

    public var mainUsage: TokenUsage { mainUsageByModel.values.reduce(.zero, +) }
    /// 主线程 + 子 agent 的原始用量。
    public var totalUsage: TokenUsage { mainUsage + subagents.usage }
}

/// episode 的开始方式（开发说明规则 4）。
public enum EpisodeStart: String, Sendable, Codable {
    /// `promptSource: typed`。
    case typed
    /// `promptSource: queued` 且 `origin.kind: human`。
    case queued
    /// 触发了模型请求的斜杠命令（自定义命令、skill 等）。
    case slashCommand = "slash_command"
    /// 文件里第一条亲手输入之前就有的活动。
    case preamble
}

public struct EpisodeMetrics: Sendable, Codable {
    public var sessionId: String
    public var index: Int
    public var start: EpisodeStart
    /// 斜杠命令开启的 episode：命令名（不含 `/`）。
    public var commandName: String?
    public var promptId: String?
    public var startTime: Date?
    public var endTime: Date?
    /// 亲手输入的字数（只存数字，不存内容）。
    public var promptCharacters: Int
    public var usageByModel: [String: TokenUsage]
    public var subagents: SubagentTotals
    /// 主线程 + 子 agent 的加权合计。
    public var weighted: Double
    public var requests: RequestCounts
    public var toolCalls: Int
    /// `is_error == true` 的工具调用，不含权限拒绝。
    public var toolErrors: Int
    public var permissionDenials: Int
    /// 系统注入开启的轮次（task-notification、auto-continuation、peer）。
    public var systemTriggeredTurns: Int
    /// 这个 episode 进行中你又排队输入的次数（插话）。
    public var interjections: Int

    public var usage: TokenUsage { usageByModel.values.reduce(.zero, +) }
}

// MARK: - 进度和通知

public struct BackfillProgress: Sendable {
    public var filesDone: Int
    public var filesTotal: Int
    public var bytesDone: UInt64
    public var bytesTotal: UInt64
    public var elapsed: TimeInterval
    public var isFinished: Bool
}

/// 一次读取之后发生了变化的内容。
public struct ChangeSet: Sendable, Equatable {
    public var sessionIds: Set<String> = []
    public var filesProcessed = 0
    public var bytesRead: UInt64 = 0
    public var newReplies = 0
    public var newRequests = 0

    public init() {}

    public var isEmpty: Bool { sessionIds.isEmpty && newReplies == 0 && newRequests == 0 }
}
