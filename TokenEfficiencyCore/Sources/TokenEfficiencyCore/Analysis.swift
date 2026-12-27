import Foundation

// MARK: - 浪费分类（开发说明第 5 节）

/// 浪费类别。声明顺序就是一个请求同时命中多类时的判定优先级。
public enum WasteCategory: String, Sendable, Codable, CaseIterable, CodingKeyRepresentable {
    case userInterrupt = "user_interrupt"
    case apiRetry = "api_retry"
    case toolError = "tool_error"
    case overturnedEdit = "overturned_edit"
    case redundantRead = "redundant_read"
    case cacheRebuild = "cache_rebuild"
    case contextCarry = "context_carry"
    case deadEnd = "dead_end"
    /// 被推翻的编辑里，跨 episode、被整文件 Write 覆盖的：可能是需求变化。可靠度低，和死路探索一样不计入合计，单独显示。
    case overwrittenLater = "overwritten_later"
    case effective

    public var title: String {
        switch self {
        case .userInterrupt: return "用户中断"
        case .apiRetry: return "API 重试"
        case .toolError: return "报错重试"
        case .overturnedEdit: return "被推翻的编辑"
        case .redundantRead: return "冗余读取"
        case .cacheRebuild: return "缓存重建"
        case .contextCarry: return "上下文携带"
        case .deadEnd: return "死路探索"
        case .overwrittenLater: return "跨 episode 被覆盖的编辑"
        case .effective: return "有效"
        }
    }

    /// 计入“浪费”合计。上下文携带单独作为一层；死路探索可靠度低，默认不计入。
    public var isWaste: Bool {
        switch self {
        case .userInterrupt, .apiRetry, .toolError, .overturnedEdit, .redundantRead, .cacheRebuild: return true
        case .contextCarry, .deadEnd, .overwrittenLater, .effective: return false
        }
    }

    public var reliability: String {
        switch self {
        case .overturnedEdit: return "中"
        case .deadEnd, .overwrittenLater: return "低"
        default: return "高"
        }
    }
}

/// 被推翻的编辑是在哪里被推翻的。
public enum OverturnScope: String, Sendable, Codable {
    /// 同一 episode 内被改掉、覆盖或改回。
    case sameEpisode = "same_episode"
    /// 之后的 episode 里被整文件 Write 覆盖：后来的需求变了也会这样。
    case laterByWrite = "later_by_write"
    /// 之后的 episode 里被 Edit 改掉或原样改回。
    case laterByEdit = "later_by_edit"
    /// 一条请求里的几处编辑情况不同。
    case mixed
}

/// 判定涉及的一条记录。库里不存原文；`fileOffset` 是记录在会话文件里的字节位置，需要时可以回到原文件查看。
public struct EvidenceRecord: Sendable, Codable, Equatable {
    public enum Kind: String, Sendable, Codable {
        case request, toolUse = "tool_use", toolResult = "tool_result", reply, compact, prompt, edit
    }

    public var kind: Kind
    /// api-request.id、tool_use.id、message.id 等。
    public var id: String
    /// 请求在它所在文件里的序号（从 1 开始）。
    public var sequence: Int?
    /// 子 agent 的 agentId；主线程为 nil。
    public var agentId: String?
    public var fileOffset: Int?
    /// 这条记录在判定里的角色，如“报错的调用”“之后对同一目标的重试”。
    public var role: String
}

/// 一个浪费判定：命中的规则、依据和涉及的记录。
public struct WasteJudgment: Sendable, Codable {
    public var category: WasteCategory
    /// 命中的规则（开发说明第 5 节的哪一条）。
    public var rule: String
    /// 依据：只有数字、工具名、序号和时间，没有对话原文。
    public var detail: String
    /// 这部分 token 记在哪个请求名下（上下文携带：产生大结果的请求）。不透明的 ID（16 位十六进制）。
    public var requestId: String?
    public var requestSequence: Int?
    public var agentId: String?
    public var episodeIndex: Int?
    /// 计入的加权 token（额度估算）。
    public var weighted: Double
    /// 计入的原始 token。
    public var tokens: Int
    /// 是否计入各类别合计（死路探索、没有 usage 的请求为 false）。
    public var countedInTotals: Bool
    public var records: [EvidenceRecord]
    /// 这条判定的可靠度和类别默认值不同时才有。
    public var reliabilityOverride: String?
    /// 被推翻的编辑：在哪里被推翻的（其他类别为 nil）。
    public var overturnScope: OverturnScope?
    /// 估算的标注（结构版本 7 起）。PDF 的 token 按页计，从字符数估不出来：
    /// - “估算（含 PDF）”：上下文携带、冗余读取的携带，实测值来自含 PDF 的一次分摊（不含 PDF 的内容只按自己的估算，剩下的归 PDF）；
    /// - “估算（含 PDF，PDF 部分没算）”：被中断请求的记录外估算，估算的部分里有 PDF。
    /// 没有标注时为 nil（也包括 PDF 块数未知的旧数据）。
    public var estimateNote: String?

    public var reliability: String { reliabilityOverride ?? category.reliability }

    public init(category: WasteCategory, rule: String, detail: String, requestId: String?, requestSequence: Int?,
                agentId: String?, episodeIndex: Int?, weighted: Double, tokens: Int, countedInTotals: Bool,
                records: [EvidenceRecord], reliabilityOverride: String? = nil, estimateNote: String? = nil) {
        self.category = category
        self.rule = rule
        self.detail = detail
        self.requestId = requestId
        self.requestSequence = requestSequence
        self.agentId = agentId
        self.episodeIndex = episodeIndex
        self.weighted = weighted
        self.tokens = tokens
        self.countedInTotals = countedInTotals
        self.records = records
        self.reliabilityOverride = reliabilityOverride
        self.estimateNote = estimateNote
    }
}

/// 纠正判定：第 `correctedEpisode` 个 episode 被下一条亲手输入（第 `correctingEpisode` 个 episode 的开头）纠正。
public struct CorrectionJudgment: Sendable, Codable {
    public enum Reason: String, Sendable, Codable {
        /// 下一条 prompt 命中纠正关键词。
        case keyword
        /// 下一条 prompt 紧随中断（规则 11）。单独不算纠正，只在同时命中关键词或编辑被推翻时作为附加原因。
        case afterInterrupt = "after_interrupt"
        /// 本 episode 的编辑在下一个 episode 中被推翻。
        case editsOverturned = "edits_overturned"
    }

    public var correctedEpisode: Int
    public var correctingEpisode: Int
    public var reasons: [Reason]
    public var keyword: String?
    public var detail: String
    public var records: [EvidenceRecord]
}

/// 纠正的“弱信号”：下一条亲手输入的 prompt 里（整条扫描）出现了强纠正说法，如“不一致”“没有按”。
/// 单独一层：不计入“被纠正”，也不触发可疑标记，只在报告里列出，等人工标注评估后再决定要不要升级成正式规则。
public struct WeakCorrectionSignal: Sendable, Codable {
    public var correctedEpisode: Int
    public var correctingEpisode: Int
    /// 命中的说法（库里只存这些词，不存原文）。
    public var phrases: [String]
    /// 正式规则是否也判为纠正。
    public var alsoCorrected: Bool
    public var records: [EvidenceRecord]
}

/// 一个 episode 的完整指标（开发说明第 6 节）。
public struct EpisodeAnalysis: Sendable, Codable {
    /// 第 1 阶段的基础指标（用量、请求、工具调用、插话等）。
    public var metrics: EpisodeMetrics
    /// 各类别的加权 token（含记在本 episode 名下的上下文携带）。
    public var byCategory: [WasteCategory: Double]
    /// 浪费合计（不含上下文携带和死路探索）。
    public var wasteWeighted: Double
    /// 浪费占比 = 浪费合计 ÷（本 episode 加权 token − 未分析）。
    public var wasteRatio: Double
    /// 未分析：没有请求记录的回复（fork 子 agent 自己的回复）的加权 token。含在 `metrics.weighted` 里，不归入任何类别。
    public var unanalyzedWeighted: Double
    public var carryWeighted: Double
    /// 死路探索涉及的加权 token（不计入合计，单独显示）。
    public var deadEndWeighted: Double
    /// 跨 episode 被整文件 Write 覆盖的编辑涉及的加权 token（可能是需求变化，不计入合计，单独显示）。
    public var overwrittenLaterWeighted: Double
    /// 被中断请求的“记录外估算”（输入 token，不计入合计）。
    public var offRecordTokens: Int
    public var toolErrorRate: Double?
    public var editsApplied: Int
    public var editsRetained: Int
    /// 产出保留率：本 episode 的编辑中，保留到会话结束的比例（没有编辑时为 nil）。
    public var retention: Double?
    public var corrected: Bool
    public var correction: CorrectionJudgment?
    /// 下一条 prompt 的纠正弱信号（不影响 `corrected` 和可疑标记）。
    public var weakSignal: WeakCorrectionSignal?
    public var interrupted: Bool
    public var suspicious: Bool
    public var suspiciousReasons: [String]
    /// 开启这个 episode 的记录在主会话文件里的字节位置（读 prompt 预览用）。
    public var promptOffset: Int?
}

/// 浪费最多的请求（视图 ① 用）。
public struct RequestWaste: Sendable, Codable {
    public var requestId: String
    public var sequence: Int
    public var agentId: String?
    public var episodeIndex: Int?
    public var weighted: Double
    public var waste: Double
    public var byCategory: [WasteCategory: Double]
}

/// 上下文估算的准确度：拿有回复的请求，比较估算值和 usage 里的实际输入（input + cache_read + cache_creation）。
public struct EstimateAccuracy: Sendable, Codable {
    public struct Group: Sendable, Codable {
        public var samples = 0
        public var medianError: Double?
        public var p90Error: Double?
        /// 估算合计 ÷ 实际合计。
        public var aggregateRatio: Double?
    }

    /// 纯估算：字符数 ÷ 比值 + 图片估算。
    /// 分组（结构版本 7 起）：“WithoutImages”是上下文里不含图片、也不含 PDF 的请求；“WithImages”是含图片或 PDF 的
    /// （名字沿用以前的，免得已经存下的汇总解不出来）。
    public var pureWithoutImages = Group()
    public var pureWithImages = Group()
    /// 以前一条有回复请求的实际 token 为基准，只估算新增部分。
    public var anchoredWithoutImages = Group()
    public var anchoredWithImages = Group()
    /// 不含图片、PDF 块数未知的请求（上下文里有结构版本 6 留下、文件已经删掉没法重新解析的消息），单独列出。
    /// 结构版本 7 之前存下的汇总里没有，为 nil。
    public var pureUnknownDocuments: Group?
    public var anchoredUnknownDocuments: Group?

    public init() {}
}

/// 可疑标记用的基准：你本人所有 episode 的分位数。
public struct SuspicionBaseline: Sendable, Codable {
    public var episodes: Int
    public var wasteRatioPercentile: Double
    public var weightedPercentile: Double
}

/// 一条请求的加权 token 按类别分成几段（2026-11-07，详情窗口的时间线）：
/// 自己归入的类别（有效、报错重试……，缓存重建只算被迫重写的那部分），加上从它的缓存读取里扣出的上下文携带（按携带的类别记，
/// 和 byCategory 一样：携带计在这条请求的加权里，判定记在产生结果的请求名下）。没有回复的请求分量是空的。
public struct RequestParts: Sendable, Codable, Equatable {
    public var requestId: String
    /// 文件里的序号（主线程和每个子 agent 各自从 1 数）
    public var sequence: Int
    public var agentId: String?
    public var episodeIndex: Int?
    public var timestamp: Date?
    public var status: RequestStatus
    /// 这条请求的加权 token（有回复的请求的 usage 按权重）；没有回复的是 0
    public var weighted: Double
    public var parts: [WasteCategory: Double]

    public init(requestId: String, sequence: Int, agentId: String?, episodeIndex: Int?, timestamp: Date?,
                status: RequestStatus, weighted: Double, parts: [WasteCategory: Double]) {
        self.requestId = requestId
        self.sequence = sequence
        self.agentId = agentId
        self.episodeIndex = episodeIndex
        self.timestamp = timestamp
        self.status = status
        self.weighted = weighted
        self.parts = parts
    }
}

/// 一个会话的浪费分析结果。
public struct SessionAnalysis: Sendable, Codable {
    public var sessionId: String
    /// 主线程 + 子 agent 的加权合计（= 各类别之和 + 未分析）。
    public var weighted: Double
    public var byCategory: [WasteCategory: Double]
    /// 未分析：没有请求记录的回复的加权 token。fork 出来的子 agent 自己的回复，它的文件里不记 api-request，
    /// 还原不了上下文，所以不归入任何类别（不算“有效”），也不进浪费占比的分母。
    public var unanalyzedWeighted: Double
    /// 没有请求记录的回复数。
    public var unanalyzedReplies: Int
    /// 每个类别的判定条数（API 重试、用户中断里没有回复的请求也计数）。
    public var judgmentCounts: [WasteCategory: Int]
    public var offRecordTokens: Int
    public var episodes: [EpisodeAnalysis]
    public var judgments: [WasteJudgment]
    public var corrections: [CorrectionJudgment]
    /// 纠正的弱信号（单独一层，不计入纠正）。
    public var weakSignals: [WeakCorrectionSignal]
    public var topRequests: [RequestWaste]
    public var estimates: EstimateAccuracy
    public var baseline: SuspicionBaseline?
    /// 明细已过保留期，只剩会话级和 episode 级汇总。
    public var isRollup: Bool
    /// 每条请求的加权 token 按类别的分量（详情窗口的时间线用，2026-11-07）：按时间先后（主线程和子 agent 排在一起），
    /// 没有回复的请求也在里面（分量是空的）。各请求的分量加起来等于 byCategory（未分析的回复没有请求，不在这里）。
    /// 只剩汇总的会话、以前存进库的汇总分析是 nil。
    public var requestParts: [RequestParts]?
    /// 有浪费的全部请求，按浪费从多到少（topRequests 是它的前 3 个）。详情窗口看整个窗口时，要从窗口打开以后的轮次里重新挑前 3 个
    /// （2026-11-07：原来从各会话自己的前 3 个里挑，会漏，停顿点 3 的评审指出）。只剩汇总的会话、以前存进库的汇总分析是 nil
    public var wasteRequests: [RequestWaste]? = nil

    public var wasteWeighted: Double { SessionClassifier.total(byCategory) { $0.isWaste } }
    /// 做了浪费分类的部分 = 加权合计 − 未分析（= 各类别之和）。
    public var analyzedWeighted: Double { weighted - unanalyzedWeighted }
    /// 浪费占比 = 浪费合计 ÷（加权合计 − 未分析）。
    public var wasteRatio: Double { analyzedWeighted > 0 ? wasteWeighted / analyzedWeighted : 0 }
    public var suspiciousEpisodes: Int { episodes.filter(\.suspicious).count }
}

// MARK: - 规则参数

/// 判定规则的阈值（开发说明第 5、6 节；首版取保守值，人工抽查后再调）。
public struct AnalysisRules: Sendable, Codable, Equatable {
    /// 上下文携带：单个工具结果超过这么多 token（实测）才算。
    public var carryThresholdTokens: Double = 4000
    /// 缓存重建：cache_read 比上一次请求下降超过这个比例。
    public var cacheDropRatio: Double = 0.5
    /// 上一次的 cache_read 小于这个数时不判下降（太小的上下文波动大）。
    public var cacheDropMinTokens: Int = 2048
    /// 编辑被推翻：它写入的有效行里，至少这个比例后来被改掉或覆盖。
    public var editOverturnFraction: Double = 0.5
    /// 计入编辑比对的行至少这么多字符（去掉首尾空白后），太短的行（如 `}`）不比。
    public var minSignificantLineLength: Int = 6
    /// 纠正检测：本 episode 生效的编辑里，至少这个比例在下一个 episode 被推翻，才算“编辑被推翻”
    /// （迭代开发时下一个 episode 常会顺手改上一个 episode 写过的几行，不能算纠正）。
    public var correctionOverturnFraction: Double = 0.5
    /// 报错后多少条请求内、对同一目标的调用算重试。
    public var retryWindowRequests: Int = 3
    /// 纠正关键词：出现在 prompt 开头 `correctionScanCharacters` 个字以内即算。
    public var correctionKeywords: [String] = ["不对", "错了", "搞错", "弄错", "撤回", "改回", "撤销", "我是说", "我的意思是",
                                               "不是这个", "不是这样", "不是我要的", "that's wrong", "that is wrong",
                                               "not what i", "i meant", "revert", "undo", "roll back"]
    /// 只在 prompt 最开头才算的纠正词（放在句中常常不是纠正，如“不要修改……”的约束）。
    public var leadingCorrectionKeywords: [String] = ["不是", "不要", "不用", "别", "停", "等等", "等一下", "算了",
                                                      "no", "nope", "don't", "dont", "stop", "wait"]
    /// 命中开头纠正词但其实不是纠正的说法。
    public var correctionExclusions: [String] = ["别忘", "不要忘", "不是很", "no problem", "no need to worry"]
    public var correctionScanCharacters: Int = 40
    /// 弱信号：在整条 prompt 里找的强纠正说法（不限位置）。命中只列为弱信号，不算纠正。
    public var weakCorrectionPhrases: [String] = [
        "不一致", "没有按", "没按", "不对", "不符", "和计划不一", "与计划不一", "跟计划不一", "和要求不一", "与要求不一",
        "错了", "搞错", "弄错", "写错", "改错", "算错", "理解错", "说错", "漏了", "漏掉", "没有遵守", "没遵守", "违反了",
        "不是我要的", "不是我想要的", "我说的是", "我是说", "我的意思是", "我说过", "改回", "还是不对", "为什么又", "怎么又",
        "inconsistent", "doesn't match", "does not match", "didn't follow", "did not follow", "not what i asked",
        "not what i meant", "that's wrong", "that is wrong", "this is wrong", "you missed", "you forgot", "i said",
        "i told you"]
    /// 含弱信号说法、但不是纠正的固定搭配（命中位置落在这些搭配里就不算）。
    public var weakCorrectionExclusions: [String] = ["对不对", "不对外", "不对称"]
    /// 引号或反引号里不超过这么多个字的内容当作“提到这个词”，不当作说法本身（如“紧随中断”“不一致”）。
    public var quotedMentionMaxCharacters: Int = 30
    /// 可疑标记：浪费占比、加权 token 用你本人所有 episode 的这个分位数作基准。
    public var suspiciousPercentile: Double = 0.75
    /// 浪费占比至少这么高才可能标为可疑（多数 episode 没有浪费时，75 分位是 0，不设下限会把有一点浪费的都标上）。
    public var suspiciousMinimumWasteRatio: Double = 0.10
    /// 产出保留率低于这个值算“低”。
    public var lowRetention: Double = 0.5

    public init() {}

    public static let standard = AnalysisRules()
}

/// 会话进程的状态（`~/.claude/sessions/<进程号>.json`）。
public struct LiveSessionState: Sendable, Equatable {
    /// `status: busy`（正在生成或运行工具）为 true，`idle` 为 false；旧版本没有这个字段时为 nil。
    public var isBusy: Bool?
    public var statusUpdatedAt: Date?

    public init(isBusy: Bool? = nil, statusUpdatedAt: Date? = nil) {
        self.isBusy = isBusy
        self.statusUpdatedAt = statusUpdatedAt
    }
}

// MARK: - 内部工具

/// FNV-1a 64 位哈希：稳定（存进库和解析状态），只用来比对“是不是同一个词 / 同一行”。
enum FNV {
    static func hash<S: Sequence>(_ bytes: S) -> UInt64 where S.Element == UInt8 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in bytes {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01B3
        }
        return h
    }

    static func hash(_ s: String) -> UInt64 { hash(s.utf8) }
}

/// 编辑内容的行指纹：去掉首尾空白、足够长的行，各算一个 64 位哈希。不存原文。
enum LineFingerprint {
    static func lines(_ text: String?, minLength: Int) -> [UInt64] {
        guard let text, !text.isEmpty else { return [] }
        var out: [UInt64] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard t.count >= minLength else { continue }
            out.append(FNV.hash(t))
            if out.count >= 5000 { break }
        }
        return out
    }

    static func blob(_ v: [UInt64]) -> Data {
        var d = Data(capacity: v.count * 8)
        for x in v { withUnsafeBytes(of: x.littleEndian) { d.append(contentsOf: $0) } }
        return d
    }

    static func unblob(_ d: Data?) -> [UInt64] {
        guard let d, d.count >= 8 else { return [] }
        var out: [UInt64] = []
        out.reserveCapacity(d.count / 8)
        d.withUnsafeBytes { raw in
            for i in stride(from: 0, to: raw.count - 7, by: 8) {
                out.append(UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: i, as: UInt64.self)))
            }
        }
        return out
    }
}

/// “像路径”的词：死路探索用它判断一个探索结果后来有没有被引用（文件路径、文件名）。
enum PathKeys {
    private static func isTokenByte(_ b: UInt8) -> Bool {
        switch b {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return true          // 0-9 A-Z a-z
        case 0x2D, 0x2E, 0x2F, 0x5F, 0x7E, 0x2B, 0x40: return true       // - . / _ ~ + @
        case 0x80...0xFF: return true                                    // 非 ASCII（中文文件名）
        default: return false
        }
    }

    /// 一段文字里的路径类词：含 `/` 的完整词，以及带扩展名的文件名，各算一个哈希。
    static func tokens(in text: String, into out: inout Set<UInt64>) {
        let u = Array(text.utf8)
        var i = 0
        while i < u.count {
            guard isTokenByte(u[i]) else { i += 1; continue }
            var j = i
            while j < u.count && isTokenByte(u[j]) { j += 1 }
            addToken(u[i..<j], into: &out)
            i = j
        }
    }

    static func tokens(in text: String) -> Set<UInt64> {
        var s = Set<UInt64>()
        tokens(in: text, into: &s)
        return s
    }

    /// 有辨识度的标识符（“关键词”）：至少 6 个字符，含下划线、数字，或第一个字符之后有大写字母
    /// （如 `file_path`、`TokenEfficiencyEngine`），不收 `Foundation`、`return` 这类常见词。
    static func identifiers(in text: String, into out: inout Set<UInt64>, limit: Int = .max) {
        let u = Array(text.utf8)
        var i = 0
        func isStart(_ b: UInt8) -> Bool { (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F }
        func isBody(_ b: UInt8) -> Bool { isStart(b) || (b >= 0x30 && b <= 0x39) }
        while i < u.count && out.count < limit {
            guard isStart(u[i]), i == 0 || !isBody(u[i - 1]) else { i += 1; continue }
            var j = i + 1
            var distinctive = u[i] == 0x5F
            while j < u.count && isBody(u[j]) {
                let b = u[j]
                if b == 0x5F || (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) { distinctive = true }
                j += 1
            }
            if j - i >= 6 && distinctive { out.insert(FNV.hash(u[i..<j])) }
            i = j
        }
    }

    /// 之后的回复里能对上的键：路径类词 + 标识符。
    static func referenceKeys(in text: String, into out: inout Set<UInt64>) {
        tokens(in: text, into: &out)
        identifiers(in: text, into: &out)
    }

    /// 一个探索结果的键：路径（输入或结果里的）+ 结果里的标识符，最多 `limit` 个。
    static func resultKeys(paths: [UInt64], resultText: String, limit: Int = 96) -> [UInt64] {
        var ids = Set<UInt64>()
        identifiers(in: resultText, into: &ids)
        var out = paths
        if ids.count + out.count > limit {
            // 均匀抽一部分，避免只取到文件开头的词
            let sorted = ids.sorted()
            let room = max(0, limit - out.count)
            if room > 0 {
                let step = Double(sorted.count) / Double(room)
                for k in 0..<room { out.append(sorted[Int(Double(k) * step)]) }
            }
        } else {
            out += ids
        }
        return Array(out.prefix(limit))
    }

    private static func addToken(_ raw: ArraySlice<UInt8>, into out: inout Set<UInt64>) {
        var t = raw
        while let last = t.last, last == 0x2E || last == 0x2F { t = t.dropLast() }    // 句末的点、结尾的斜杠
        while t.count > 2, t.first == 0x2E, t[t.startIndex + 1] == 0x2F { t = t.dropFirst(2) }  // ./
        guard t.count >= 3 else { return }
        let hasSlash = t.contains(0x2F)
        let hasLetter = t.contains { ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 >= 0x80 }
        guard hasLetter else { return }
        if hasSlash { out.insert(FNV.hash(t)) }
        let base = t.lastIndex(of: 0x2F).map { t[t.index(after: $0)...] } ?? t[...]
        if base.count >= 3, base.dropFirst().contains(0x2E) { out.insert(FNV.hash(base)) }
    }

    /// 一个路径的键（完整路径、文件名）。
    static func keys(forPath p: String) -> [UInt64] {
        Array(tokens(in: p))
    }

    /// 搜索、列表命令的输出：每行开头的路径（`grep -n` 的 `path:12:…` 取冒号前）。最多 200 个键。
    static func keys(fromResult text: String) -> [UInt64] {
        var out = Set<UInt64>()
        var lines = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            lines += 1
            if lines > 2000 || out.count >= 200 { break }
            let head = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first ?? line
            let s = head.trimmingCharacters(in: .whitespaces)
            guard s.contains("/") || s.contains(".") else { continue }
            tokens(in: String(s), into: &out)
        }
        return Array(out.prefix(200))
    }
}

/// Bash 命令属于哪类探索（本机的 Claude Code 没有 Grep / Glob 工具，搜索都走 Bash）。只看程序名，不存命令原文。
enum BashCommand {
    static let search: Set<String> = ["grep", "egrep", "fgrep", "rg", "ag", "ack"]
    static let list: Set<String> = ["find", "fd", "ls", "tree", "mdfind", "locate"]
    static let read: Set<String> = ["cat", "head", "tail", "less", "more", "bat", "nl"]

    /// 返回（类别：bash:search / bash:list / bash:read，读文件命令的路径参数）。
    static func classify(_ command: String) -> (kind: String?, paths: [String]) {
        for segment in segments(command) {
            var words = segment.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            while let w = words.first, w.contains("="), !w.hasPrefix("-"), !w.hasPrefix("/") { words.removeFirst() }  // 环境变量
            guard var program = words.first else { continue }
            if ["cd", "export", "set", "source", ".", "pushd", "popd", "echo", "printf", "true", "time"].contains(program) {
                if program == "time", words.count > 1 { words.removeFirst(); program = words[0] } else { continue }
            }
            program = program.split(separator: "/").last.map(String.init) ?? program
            program = program.trimmingCharacters(in: CharacterSet(charactersIn: "\"'("))
            if program == "git", words.count > 1, words[1] == "grep" { return ("bash:search", []) }
            if search.contains(program) { return ("bash:search", []) }
            if list.contains(program) { return ("bash:list", []) }
            if read.contains(program) || (program == "sed" && words.contains("-n")) {
                let paths = words.dropFirst().filter { !$0.hasPrefix("-") && ($0.contains("/") || $0.contains(".")) }
                    .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
                return ("bash:read", Array(paths.prefix(20)))
            }
            return (nil, [])
        }
        return (nil, [])
    }

    /// 按 `&&`、`||`、`;`、`|`、换行切开，取每一段。
    private static func segments(_ command: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var quote: Character?
        var it = Array(command)
        var i = 0
        if it.count > 4000 { it = Array(it.prefix(4000)) }
        while i < it.count {
            let c = it[i]
            if let q = quote {
                cur.append(c)
                if c == q { quote = nil }
            } else if c == "\"" || c == "'" {
                quote = c
                cur.append(c)
            } else if c == ";" || c == "\n" || c == "|" || (c == "&" && i + 1 < it.count && it[i + 1] == "&") {
                out.append(cur.trimmingCharacters(in: .whitespaces))
                cur = ""
                if (c == "&" || c == "|") && i + 1 < it.count && it[i + 1] == c { i += 1 }
            } else {
                cur.append(c)
            }
            i += 1
        }
        out.append(cur.trimmingCharacters(in: .whitespaces))
        return out.filter { !$0.isEmpty }
    }
}

/// prompt 文字的整理：去掉开头的包装标签（如粘贴内容外面的 `<pasted_content id="…">`）。
enum PromptText {
    static func clean(_ s: String) -> String {
        var t = Substring(s)
        while true {
            t = t.drop(while: { $0.isWhitespace })
            guard t.hasPrefix("<"), let close = t.firstIndex(of: ">") else { break }
            let tag = t[t.index(after: t.startIndex)..<close]
            let name = tag.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
            guard !name.isEmpty, tag.count < 200, !tag.contains("\n") else { break }
            t = t[t.index(after: close)...]
        }
        return String(t)
    }
}

/// 纠正关键词匹配（只在解析时用 prompt 的文字判断，库里只存命中的关键词，不存原文）。
/// - `match`：正式规则，只看开头几十个字；
/// - `weakSignals`：弱信号，整条扫描强纠正说法。
enum CorrectionMatcher {
    /// 弱信号：整条 prompt 里的强纠正说法。引号、反引号里的短内容（是在“提到”这个词）和 ``` 代码块不算。
    /// 返回命中的说法（按规则里的顺序）；一段文字被较长的说法命中后，不再算其中较短的说法。
    static func weakSignals(_ text: String, rules: AnalysisRules) -> [String] {
        let chars = Array(maskMentions(PromptText.clean(text), maxQuoted: rules.quotedMentionMaxCharacters).lowercased())
        guard !chars.isEmpty else { return [] }
        var excluded = [Bool](repeating: false, count: chars.count)
        for e in rules.weakCorrectionExclusions {
            for r in occurrences(Array(e.lowercased()), in: chars) { for i in r { excluded[i] = true } }
        }
        var used = [Bool](repeating: false, count: chars.count)
        var hits = Set<String>()
        for phrase in rules.weakCorrectionPhrases.sorted(by: { $0.count > $1.count }) {
            let p = Array(phrase.lowercased())
            let ascii = phrase.unicodeScalars.allSatisfy(\.isASCII)
            for r in occurrences(p, in: chars) {
                if r.contains(where: { excluded[$0] || used[$0] }) { continue }
                if ascii {        // 英文要整词匹配
                    if r.lowerBound > 0, chars[r.lowerBound - 1].isASCII, chars[r.lowerBound - 1].isLetter { continue }
                    if r.upperBound < chars.count, chars[r.upperBound].isASCII, chars[r.upperBound].isLetter { continue }
                }
                for i in r { used[i] = true }
                hits.insert(phrase)
            }
        }
        return rules.weakCorrectionPhrases.filter(hits.contains)
    }

    /// 把成对引号（“”「」『』‘’《》"" 和反引号）里不超过 `maxQuoted` 个字的内容、以及 ``` 代码块换成空格。
    static func maskMentions(_ s: String, maxQuoted: Int) -> String {
        var c = Array(s)
        var i = 0
        var fence: Int?
        while i + 2 < c.count {
            if c[i] == "`" && c[i + 1] == "`" && c[i + 2] == "`" {
                if let f = fence {
                    for j in f..<(i + 3) { c[j] = " " }
                    fence = nil
                } else {
                    fence = i
                }
                i += 3
            } else {
                i += 1
            }
        }
        let pairs: [Character: Character] = ["“": "”", "「": "」", "『": "』", "‘": "’", "《": "》", "\"": "\"", "`": "`"]
        i = 0
        while i < c.count {
            if let close = pairs[c[i]] {
                var j = i + 1
                while j < c.count && j - i - 1 <= maxQuoted && c[j] != close && c[j] != "\n" { j += 1 }
                if j < c.count && c[j] == close && j - i - 1 <= maxQuoted {
                    for k in (i + 1)..<j { c[k] = " " }
                    i = j + 1
                    continue
                }
            }
            i += 1
        }
        return String(c)
    }

    private static func occurrences(_ p: [Character], in t: [Character]) -> [Range<Int>] {
        guard !p.isEmpty, p.count <= t.count else { return [] }
        var out: [Range<Int>] = []
        var i = 0
        while i + p.count <= t.count {
            if t[i] == p[0] && t[i..<(i + p.count)].elementsEqual(p) {
                out.append(i..<(i + p.count))
                i += p.count
            } else {
                i += 1
            }
        }
        return out
    }

    static func match(_ text: String, rules: AnalysisRules) -> String? {
        let punct = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，。！？、：；,.!?:;\"'“”‘’「」（）()[]【】—-…"))
        var t = Substring(PromptText.clean(text))
        while let f = t.unicodeScalars.first, punct.contains(f) { t = t.dropFirst() }
        let head = String(t.prefix(rules.correctionScanCharacters)).lowercased()
        guard !head.isEmpty else { return nil }
        if rules.correctionExclusions.contains(where: { head.hasPrefix($0.lowercased()) }) { return nil }
        for kw in rules.leadingCorrectionKeywords {
            let k = kw.lowercased()
            guard head.hasPrefix(k) else { continue }
            // 英文词要整词匹配（"no" 不能匹配 "now"）
            if let c = head.dropFirst(k.count).unicodeScalars.first, k.unicodeScalars.allSatisfy({ $0.isASCII }),
               CharacterSet.letters.contains(c) { continue }
            return kw
        }
        for kw in rules.correctionKeywords where head.contains(kw.lowercased()) { return kw }
        return nil
    }
}
