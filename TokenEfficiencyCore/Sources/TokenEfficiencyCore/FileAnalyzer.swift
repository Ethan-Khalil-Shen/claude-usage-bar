import CryptoKit
import Foundation

/// 每个文件的解析状态。和读到的偏移放在同一个事务里存盘，下次从这里接着解析。
/// 哈希和 ID 都是 64 位的键（`Key`），存成二进制 plist。
struct FileState: Codable {
    var version = 5
    var seq = 0
    var lastRequestId: Int64?
    var lastRequestDigest: Int64?
    var lastRequestAnswered = true
    var syntheticSinceLastRequest = false
    var interruptMarkerSinceLastRequest = false
    /// 上一条请求还原出的消息列表（哈希），是下一条请求的 base。
    var context: [Int64] = []
    var contextOwner: Int64?
    /// 还有哈希没对上的请求：等这些消息出现后补算大小。
    var pending: [PendingRequest] = []
    /// 当前一轮（上一条请求之后）的起点：重启后从这里重放，恢复合并消息需要的内容。
    var replayOffset: UInt64 = 0
    var episode: Int?
    var nextEpisode = 0
    /// promptId 的键 → episode。
    var promptEpisodes: [Int64: Int] = [:]
    var pendingCommand: PendingCommand?
    var ratioSamples: [Double] = []
    var sawCwd = false
    /// 上一条请求的 tail 和其中 user blob 的文字哈希：输入记录写在它的请求之后时，用来把请求改归到新 episode。
    var lastTail: [Int64] = []
    var lastTailTexts: [Int64] = []
    /// 探索类调用（Read、Bash 的搜索 / 列表 / 读文件）还没等到结果的：tool_use.id → 类别。
    var callKinds: [Int64: String] = [:]
    /// Read 和 Bash 读文件的路径键（每个 8 字节），等结果到了再登记。
    var callKeys: [Int64: Data] = [:]
    /// 结果还没被后续内容引用的探索调用（死路探索的候选）。
    var explorations: [Exploration] = []
    /// 还在等写入时间的 `cost-state` 账本行（文件里的字节位置）：之后第一条带时间的记录就是上界。
    var pendingLedgers: [UInt64] = []

    static func decode(_ data: Data?) -> FileState? {
        guard let data else { return nil }
        return try? PropertyListDecoder().decode(FileState.self, from: data)
    }

    func encoded() throws -> Data {
        let e = PropertyListEncoder()
        e.outputFormat = .binary
        return try e.encode(self)
    }
}

struct Exploration: Codable {
    var id: Int64
    /// 键（路径、文件名、标识符的哈希），每个 8 字节，存成 Data 让状态小一些。
    var keys: Data
}

struct PendingRequest: Codable {
    var id: Int64
    var waiting: [Int64]
    var age = 0
}

/// 还没判定是否触发了模型请求的斜杠命令。
struct PendingCommand: Codable {
    var uuid: Int64
    var name: String
    var ts: Double?
    var hashes: [Int64]
    var textHashes: [Int64]
    var offset: UInt64?
}

/// 一次处理（一个事务）里的变化计数。
struct BatchCounters {
    var lines = 0
    var badLines = 0
    var unknownTypes = 0
    /// 不认识的记录类型 → 条数（跨会话模式的“有 N 条记录未识别”，2026-11-08）
    var unknownTypeNames: [String: Int] = [:]
    var newReplies = 0
    var newRequests = 0
}

/// 增量解析一个会话文件（主会话或子 agent）。规则见开发说明“数据源与解析规则”。
final class FileAnalyzer {
    let file: TranscriptFile
    let fileId: Int64
    private let writer: StoreWriter
    private let rules: AnalysisRules
    private(set) var state: FileState

    // 本文件的消息表：哈希 → 整数 ID；info 为 nil 表示只在请求里出现过、还没登记
    private var hashIndex: [Int64: Int] = [:]
    private var hashes: [Int64] = []
    private var infos: [MessageInfo?] = []
    private var presence: [Int] = []
    private var dirtyPresence: [Int] = []
    private var waiters: [Int: [Int64]] = [:]

    // 当前上下文（上一条请求的消息列表）和前缀和：新请求只算新增的 tail
    private var context: [Int] = []
    private var cumChars: [Int] = [0]
    private var cumImages: [Int] = [0]
    private var cumImageTokens: [Int] = [0]
    /// PDF 块数的前缀和，和块数未知的消息条数（结构版本 6 的旧行）：有未知的，请求的累计就记为未知。
    private var cumDocuments: [Int] = [0]
    private var cumDocumentsUnknown: [Int] = [0]
    private var cumUnresolved: [Int] = [0]
    private var cumDirty = false

    private var shapes: [Int64: ShapeInfo]
    private var requestIds: Set<Int64>
    private var seenReplies: Set<Int64>
    private var answered: Set<Int64>
    private var blobUserTexts: [Int64: [Int64]] = [:]
    private var blobOrder: [Int64] = []
    private var recentRequests: [(id: Int64, chars: Int, images: Int, documents: Int?, unresolved: Int)] = []
    private var notFoundElsewhere: Set<Int64> = []

    // 当前一轮的内容（重放可以恢复）
    private var groups: [String: [(index: Int, blocks: [JValue])]] = [:]
    private var groupOrder: [String] = []
    private var dirtyGroups: Set<String> = []
    /// 两条 assistant 记录之间的 user 记录合成一条（流式哈希，不保留内容）。
    private var segmentMerge = MergeAccumulator()
    /// 同一条回复的多个 tool_result 合成一条：按所属回复分别累加（看整轮，工具调用和结果可能交错写入）。
    private var ownerMerges: [String: MergeAccumulator] = [:]
    private var ownerOrder: [String] = []
    private var toolUseOwner: [String: String] = [:]

    // 会话信息
    private var firstTs: Double?
    private var lastTs: Double?
    private var cwd: String?
    private var title: String?
    private var episodeEnd: [Int: Double] = [:]
    private(set) var counters = BatchCounters()

    init(file: TranscriptFile, fileId: Int64, writer: StoreWriter, state: FileState?, rules: AnalysisRules = .standard) throws {
        self.file = file
        self.fileId = fileId
        self.writer = writer
        self.rules = rules
        self.state = (state?.version == FileState().version ? state : nil) ?? FileState()
        shapes = try writer.loadShapes(fileId: fileId)
        requestIds = try writer.loadKeys("SELECT id FROM requests WHERE file_id = ?", fileId)
        seenReplies = try writer.loadKeys("SELECT mid FROM replies WHERE file_id = ?", fileId)
        answered = try writer.loadKeys("SELECT id FROM requests WHERE file_id = ? AND status = 'answered'", fileId)
        for (hash, info) in try writer.loadMessages(fileId: fileId) {
            let id = idFor(hash)
            infos[id] = info
        }
        context = self.state.context.map { idFor($0) }
        cumDirty = true
        for p in self.state.pending {
            for h in p.waiting { waiters[idFor(h), default: []].append(p.id) }
        }
    }

    func resetCounters() { counters = BatchCounters() }

    private func idFor(_ hash: Int64) -> Int {
        if let id = hashIndex[hash] { return id }
        let id = hashes.count
        hashIndex[hash] = id
        hashes.append(hash)
        infos.append(nil)
        presence.append(0)
        return id
    }

    // MARK: 入口

    /// 处理一行。`replay` 为 true 时只恢复当前一轮的内容，不写库、不改状态。
    func ingest(line: [UInt8], start: UInt64, end: UInt64, replay: Bool = false) throws {
        guard let rec = JSONParser.parse(line), rec.members != nil else {
            if !replay { counters.badLines += 1; counters.lines += 1 }
            return
        }
        try process(rec, line: line, start: start, end: end, replay: replay)
    }

    private static let assistantMarker = Array(#""type":"assistant""#.utf8)

    private func process(_ rec: JValue, line: [UInt8], start: UInt64, end: UInt64, replay: Bool) throws {
        let type = rec["type"]?.string ?? ""
        if replay {
            switch type {
            case "assistant": bufferAssistant(rec)
            case "user": bufferUser(rec)
            default: break
            }
            return
        }
        counters.lines += 1
        let ts = Self.timestamp(rec["timestamp"])
        if let ts {
            firstTs = min(firstTs ?? ts, ts)
            lastTs = max(lastTs ?? ts, ts)
        }
        // 账本行的写入时间上界：之后第一条带时间的记录（和 ClaudeUsageBar 一样：不看账本行和 ai-title 行；
        // 1 MiB 以上的行只有含 "type":"assistant" 的才看）
        if !state.pendingLedgers.isEmpty, type != "cost-state", type != "ai-title", let ts,
           line.count < 1 << 20 || Self.contains(line, Self.assistantMarker) {
            try writer.setLedgerWrittenBefore(fileId, offsets: state.pendingLedgers, ts: ts)
            state.pendingLedgers.removeAll()
        }
        if file.kind == .main, !state.sawCwd, let c = rec["cwd"]?.string {
            cwd = c
            state.sawCwd = true
        }
        // 认不认识只看 knownRecordTypes（2026-11-09 第 5 步评审轻 2：原来 switch 里和集合里各写一遍，会对不上）
        guard Self.knownRecordTypes.contains(type) else {
            counters.unknownTypes += 1
            counters.unknownTypeNames[type.isEmpty ? "（没有 type）" : type, default: 0] += 1
            return
        }
        switch type {
        case "assistant": try handleAssistant(rec, ts: ts, start: start)
        case "user": try handleUser(rec, ts: ts, start: start)
        case "api-request": try handleRequest(rec, ts: ts, end: end)
        case "api-request-blob": try handleBlob(rec)
        case "api-request-shape": try handleShape(rec)
        case "system": try handleSystem(rec, ts: ts)
        case "cost-state": try handleCostState(rec, start: start)
        case "ai-title": if let t = rec["aiTitle"]?.string { title = t }
        default: break                                     // 认识、直接跳过的（见 knownRecordTypes）
        }
    }

    /// 现在认识的记录类型：上面 switch 里处理的（第一行），和认识、直接跳过的（其余）。解析时先查这个集合，不在里面的才算未识别
    /// （按类型名记）；跨会话模式也只数不在这里面的：以前记下、后来认识了的类型（比如 session-owner）不再算。
    /// 它是唯一的依据：switch 里加了新的处理、忘了加进来，那种记录走不到 switch（新功能的测试马上会发现）；要跳过的类型只加在这里。
    /// session-owner：Claude Code 2.1.317 起写的（本机最早 2026-11-03），只有 accountUuid、organizationUuid、sessionId 三个 ID，没有用量。
    /// 认识它、直接跳过：三个 ID 都不落库（不存进任何表，也不算进「未识别类型」）。switch 之前对每条记录只数行数、读时间戳和 cwd；
    /// 这种记录没有时间戳和 cwd，所以除了算进行数，什么都不留
    /// 2026-12-17 又认识了 5 种（2026-11-11 到 12-17 之间 Claude Code 新加的，本机真实数据里共 15062 行；都没有用量），同样直接跳过、
    /// 内容不落库：data-flow-records（版本号、会话 ID、一个列表）、api-request-route（provider、credential、会话 ID）、
    /// derived-from（版本号、会话 ID、派生自哪些会话的列表）、artifact-autoreact-ledger（版本号、会话 ID、账号 ID、artifact 的记录）、
    /// pr-link（会话 ID、PR 编号、链接、仓库、时间戳）。pr-link 带时间戳：switch 之前照常读它（和认识之前一样，算进最后的时间、
    /// 账本行的写入时间上界），所以认识它不改变这两样
    static let knownRecordTypes: Set<String> = [
        "assistant", "user", "api-request", "api-request-blob", "api-request-shape", "system", "cost-state", "ai-title",
        "attachment", "mode", "permission-mode", "atis-latch", "last-prompt", "file-history-delta", "file-history-snapshot",
        "queue-operation", "agent-name", "tools-used", "agent-setting", "continued-in", "fork-context-ref", "session-owner",
        "data-flow-records", "api-request-route", "derived-from", "artifact-autoreact-ledger", "pr-link",
    ]

    // MARK: assistant

    private func bufferAssistant(_ rec: JValue) {
        guard let msg = rec["message"], let mid = msg["id"]?.string ?? rec["requestId"]?.string else { return }
        let blocks = msg["content"]?.array ?? []
        if groups[mid] == nil { groupOrder.append(mid) }
        groups[mid, default: []].append((index: rec["apiBlockIndex"]?.int ?? groups[mid]?.count ?? 0, blocks: blocks))
        dirtyGroups.insert(mid)
        for b in blocks where b["type"]?.string == "tool_use" {
            if let id = b["id"]?.string { toolUseOwner[id] = mid }
        }
        segmentMerge = MergeAccumulator()
    }

    private func handleAssistant(_ rec: JValue, ts: Double?, start: UInt64) throws {
        guard let msg = rec["message"], let midText = msg["id"]?.string ?? rec["requestId"]?.string else { return }
        let mid = Key.id(midText)
        let lineSession = rec["sessionId"]?.string
        let lineAgent = rec["agentId"]?.string
        bufferAssistant(rec)
        let model = msg["model"]?.string ?? ""
        let family: ReplyFamily = (rec["isApiErrorMessage"]?.bool == true || model == "<synthetic>") ? .synthetic
            : (model.hasPrefix("claude") ? .claude : .other)
        let ref = Key.optID(rec["requestRef"]?.string)
        let owned: Bool
        var refForeign = false, noRequest = false
        switch family {
        case .claude:
            // 只有含对应 api-request 的文件算这条回复；fork 带来的副本不算（开发说明规则 1）。
            // requestRef 不在本文件的先记为不算，读完一批新数据后统一核对（StoreWriter.resolveForeignReplies）：
            // 请求在别的文件里的是副本；哪个文件里都没有的是 fork 子 agent 自己的回复，按 message.id|requestId 只算一次
            if let ref {
                owned = requestIds.contains(ref)
                refForeign = !owned
            } else {
                owned = try !writer.replyOwnedElsewhere(mid, fileId: fileId)
                noRequest = true
            }
        case .synthetic: owned = true
        case .other: owned = try !writer.replyOwnedElsewhere(mid, fileId: fileId)
        }
        let u = msg["usage"]
        let usage = Self.usage(u)
        let miss = msg["diagnostics"]?["cache_miss_reason"]?["type"]?.string
        let episode = file.kind == .main ? try currentEpisode(ts: ts) : nil
        try writer.upsertReply(ReplyRow(
            fileId: fileId, mid: mid, messageId: msg["id"]?.string, requestRef: ref, requestId: rec["requestId"]?.string,
            sidechain: rec["isSidechain"]?.bool ?? false, family: family, owned: owned, model: model, ts: ts,
            usage: usage, webSearch: u?["server_tool_use"]?["web_search_requests"]?.int ?? 0,
            webFetch: u?["server_tool_use"]?["web_fetch_requests"]?.int ?? 0,
            speed: u?["speed"]?.string, geo: u?["inference_geo"]?.string,
            stopReason: msg["stop_reason"]?.string, error: rec["error"]?.string, cacheMiss: miss, episode: episode,
            cacheWriteTotal: u?["cache_creation_input_tokens"]?.int ?? 0, hasUsage: u?.members != nil,
            lineSession: lineSession == file.sessionId ? nil : lineSession,
            lineAgent: lineAgent == file.agentId ? nil : lineAgent, refForeign: refForeign, noRequest: noRequest))
        if seenReplies.insert(mid).inserted { counters.newReplies += 1 }
        if family == .synthetic {
            state.syntheticSinceLastRequest = true
            // 没有回复的请求后面紧跟 API 报错：马上记为 API 报错（文件里最后一条请求也能分对）
            if let last = state.lastRequestId, !state.lastRequestAnswered { try writer.setRequestStatusIfOpen(last, "api_error") }
        }
        if family == .claude, let ref, owned, answered.insert(ref).inserted {
            try writer.setRequestStatus(ref, "answered", replyMid: mid)
            if ref == state.lastRequestId { state.lastRequestAnswered = true }
            // 字符/token 比值：只取不含图片和 PDF、上下文完整还原的请求（PDF 的 token 按页计，字符数里没有它）。
            // PDF 块数未知的（结构版本 6 的旧行还没扫）照旧算进去：有 PDF 的文件扫描时会整个重新解析
            if let r = recentRequests.first(where: { $0.id == ref }), r.images == 0, (r.documents ?? 0) == 0, r.unresolved == 0 {
                let tokens = usage.input + usage.cacheRead + usage.cacheWrite
                if tokens > 0 && r.chars > 0 {
                    state.ratioSamples.append(Double(r.chars) / Double(tokens))
                    if state.ratioSamples.count > 400 { state.ratioSamples.removeFirst(state.ratioSamples.count - 400) }
                }
            }
        }
        let blocks = msg["content"]?.array ?? []
        // 之前的探索结果被这条回复引用了（提到了其中的文件路径或文件名）
        if !state.explorations.isEmpty { try scanReferences(blocks) }
        for b in blocks where b["type"]?.string == "tool_use" {
            guard let idText = b["id"]?.string else { continue }
            let id = Key.id(idText)
            let name = b["name"]?.string
            let input = b["input"]
            var readKey: Int64?
            var explore: String?
            switch name {
            case "Read":
                if let p = input?["file_path"]?.string {
                    let range = ["offset", "limit", "pages"].map { input?[$0]?.scalarText ?? "" }.joined(separator: "|")
                    readKey = Key.id("read|\(p)|\(range)")
                    explore = "Read"
                    state.callKeys[id] = LineFingerprint.blob(PathKeys.keys(forPath: p))
                }
            case "Bash":
                if let cmd = input?["command"]?.string {
                    let c = BashCommand.classify(cmd)
                    explore = c.kind
                    if c.kind == "bash:read" { state.callKeys[id] = LineFingerprint.blob(c.paths.flatMap(PathKeys.keys(forPath:))) }
                }
            case "Edit", "Write", "MultiEdit", "NotebookEdit":
                try recordEdit(id: id, name: name!, input: input, ts: ts)
            default:
                break
            }
            if let explore { state.callKinds[id] = explore }
            try writer.upsertToolUse(fileId, id: id, name: name, mid: mid, requestRef: ref, owned: owned,
                                     episode: episode, targetHash: Self.targetHash(input), ts: ts, offset: start,
                                     readKey: readKey, explore: explore)
        }
        if state.callKinds.count > 500 { state.callKinds.removeAll() }      // 结果一直没来的调用，不再等
        if state.callKeys.count > 500 { state.callKeys.removeAll() }
        if let episode, let ts { episodeEnd[episode] = max(episodeEnd[episode] ?? ts, ts) }
    }

    /// 回复里的文字、思考和工具输入提到了某个探索结果里的路径：这个探索算被引用了。
    private func scanReferences(_ blocks: [JValue]) throws {
        var seen = Set<UInt64>()
        for b in blocks {
            switch b["type"]?.string {
            case "text": if let s = b["text"]?.string { PathKeys.referenceKeys(in: s, into: &seen) }
            case "thinking": if let s = b["thinking"]?.string { PathKeys.referenceKeys(in: s, into: &seen) }
            case "tool_use": b["input"]?.forEachString { PathKeys.referenceKeys(in: $0, into: &seen) }
            default: break
            }
        }
        guard !seen.isEmpty else { return }
        var remaining: [Exploration] = []
        for e in state.explorations {
            if LineFingerprint.unblob(e.keys).contains(where: seen.contains) {
                try writer.markReferenced(fileId, id: e.id)
            } else {
                remaining.append(e)
            }
        }
        state.explorations = remaining
    }

    /// Edit / Write 的行指纹（开发说明规则 6）：Edit 记被替换和替换后的行，Write 记写入的全部行。不存原文。
    private func recordEdit(id: Int64, name: String, input: JValue?, ts: Double?) throws {
        guard let input else { return }
        let n = rules.minSignificantLineLength
        var added: [UInt64] = [], removed: [UInt64] = []
        var kind = "edit"
        switch name {
        case "Edit":
            removed = LineFingerprint.lines(input["old_string"]?.string, minLength: n)
            added = LineFingerprint.lines(input["new_string"]?.string, minLength: n)
        case "MultiEdit":
            for e in input["edits"]?.array ?? [] {
                removed += LineFingerprint.lines(e["old_string"]?.string, minLength: n)
                added += LineFingerprint.lines(e["new_string"]?.string, minLength: n)
            }
        case "Write":
            kind = "write"
            added = LineFingerprint.lines(input["content"]?.string, minLength: n)
        default:
            kind = "notebook"
            added = LineFingerprint.lines(input["new_source"]?.string, minLength: n)
        }
        // 改的文件的文件名（不含路径）：会话历史显示“改过的文件”用。会话文件 30 天就被清理，到时候已经读不到，所以解析时就存
        let path = input["file_path"]?.string ?? input["notebook_path"]?.string
        let fileName = path.map { ($0 as NSString).lastPathComponent }.flatMap { $0.isEmpty ? nil : $0 }
        try writer.insertEdit(fileId, toolUseId: id, ts: ts, pathHash: Self.targetHash(input), kind: kind,
                              added: LineFingerprint.blob(added), removed: LineFingerprint.blob(removed), fileName: fileName)
    }

    // MARK: user

    private func bufferUser(_ rec: JValue) {
        guard let content = rec["message"]?["content"] else { return }
        let blocks: [JValue] = content.array
            ?? (content.isString ? [.object([JMember(key: "text", value: content), JMember(key: "type", value: .text("text"))])] : [])
        segmentMerge.add(blocks)
        if blocks.contains(where: { $0["type"]?.string == "tool_result" }),
           let first = blocks.lazy.compactMap({ $0["tool_use_id"]?.string }).first, let owner = toolUseOwner[first] {
            if ownerMerges[owner] == nil { ownerOrder.append(owner) }
            ownerMerges[owner, default: MergeAccumulator()].add(blocks)
        }
    }

    private func handleUser(_ rec: JValue, ts: Double?, start: UInt64) throws {
        guard let content = rec["message"]?["content"] else { return }
        bufferUser(rec)
        // 单条记录本身可能就是某次请求里的一条消息
        let (h1, info1) = MessageHasher.measure(content: content, role: "user", hash: true)
        let k1 = Key.hex(h1!)
        try register(k1, info1, source: "user")
        var recordHashes = [k1]
        if content.isString {
            let (h2, info2) = MessageHasher.measure(
                content: .array([.object([JMember(key: "text", value: content), JMember(key: "type", value: .text("text"))])]),
                role: "user", hash: true)
            let k2 = Key.hex(h2!)
            try register(k2, info2, source: "user_text")
            recordHashes.append(k2)
        }
        // 工具结果
        if let blocks = content.array {
            let tur = rec["toolUseResult"]
            for b in blocks where b["type"]?.string == "tool_result" {
                guard let idText = b["tool_use_id"]?.string else { continue }
                let id = Key.id(idText)
                let result = b["content"] ?? .text("")
                let kind = state.callKinds.removeValue(forKey: id)
                let isRead = kind == "Read"
                // Read 的结果算哈希（判断冗余读取：同一范围、内容完全相同）；其他工具只统计大小
                var w = CanonicalWriter(hash: isRead)
                w.write(result)
                let resultHash = isRead ? w.finish().map(Key.hex) : nil
                let isError = b["is_error"]?.bool
                try writer.updateToolResult(fileId, id: id, isError: isError,
                                            denial: rec["toolDenialKind"]?.string,
                                            rci: tur?["returnCodeInterpretation"] != nil,
                                            chars: w.characters, images: w.images.count,
                                            imageTokens: w.images.reduce(0) { $0 + $1.tokens }, resultHash: resultHash,
                                            documents: w.documents)
                // 死路探索的候选：之后的回复有没有提到结果里的路径、文件名或标识符。读图片、PDF 的结果没法用文字引用，不算
                let pathKeys = state.callKeys.removeValue(forKey: id).map(LineFingerprint.unblob) ?? []
                guard let kind, isError != true, w.images.isEmpty, w.documents == 0 else { continue }
                let text = Self.texts(result).joined(separator: "\n")
                let found = kind == "bash:search" || kind == "bash:list" ? PathKeys.keys(fromResult: text) : pathKeys
                let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let keys = empty ? [] : PathKeys.resultKeys(paths: found, resultText: text)
                // 结果不为空、却取不出路径和标识符（如只有一个数字）：没法判断后来有没有用到，不作为候选
                guard empty || !keys.isEmpty else { continue }
                try writer.setExploration(fileId, id: id, keys: keys.count)
                if !keys.isEmpty {
                    state.explorations.append(Exploration(id: id, keys: LineFingerprint.blob(keys)))
                    if state.explorations.count > 200 { state.explorations.removeFirst(state.explorations.count - 200) }
                }
            }
        }
        guard file.kind == .main else { return }
        try classifyPrompt(rec, content: content, hashes: recordHashes, ts: ts, start: start)
    }

    /// 亲手输入、斜杠命令和系统注入（开发说明规则 4）。
    private func classifyPrompt(_ rec: JValue, content: JValue, hashes: [Int64], ts: Double?, start: UInt64) throws {
        if let blocks = content.array, blocks.contains(where: { $0["type"]?.string == "tool_result" }) { return }
        let texts = Self.texts(content)
        let text = texts.first ?? ""
        let source = rec["promptSource"]?.string
        let originKind = rec["origin"]?["kind"]?.string
        let isMeta = rec["isMeta"]?.bool == true
        let promptId = rec["promptId"]?.string
        let uuid = Key.id(rec["uuid"]?.string ?? UUID().uuidString)

        if text.hasPrefix("[Request interrupted by user") {          // 旧版本的中断标记
            state.interruptMarkerSinceLastRequest = true
            if let last = state.lastRequestId, !state.lastRequestAnswered { try writer.setRequestStatusIfOpen(last, "interrupted") }
            return
        }
        if source == "typed" || (source == "queued" && originKind == "human") {
            try closeCommand(triggered: false)
            if source == "queued", let cur = state.episode { try writer.bumpEpisode(file.sessionId, cur, interjections: 1) }
            // 上一个 episode 里没被引用的探索结果就此定为“没被引用”
            state.explorations.removeAll()
            // 文字哈希只用来认出“中断后原样重发”，不存原文；纠正说法只存命中的词
            let weak = CorrectionMatcher.weakSignals(text, rules: rules)
            try startEpisode(source == "typed" ? .typed : .queued, command: nil, uuid: uuid, promptId: promptId, ts: ts,
                             promptChars: text.count, promptOffset: start,
                             correction: CorrectionMatcher.match(text, rules: rules),
                             weakSignal: weak.isEmpty ? nil : weak.joined(separator: "、"),
                             promptHash: Key.id(PromptText.clean(text)))
            // 会话的第一条亲手输入：存开头 60 个字（会话历史用，2026-10-31 用户同意的例外）。按库里有没有更早的亲手输入轮次判断，
            // 不按这个文件的解析状态：结构版本 7 迁移过来的会话，第一条早就解析过了，它的开头由后台补，不能把后来的一条当成第一条
            if file.kind == .main, let idx = state.episode, try !writer.hasTypedEpisode(file.sessionId, before: idx) {
                try writer.setFirstPrompt(file.sessionId, FirstPrompt.extract(texts))
            }
            // 这条输入的请求可能先写进文件（还没有回复）：请求带上了这条输入，就改归到新 episode
            if let last = state.lastRequestId, !state.lastRequestAnswered {
                let textHashes = Set(texts.map(Key.id))
                if hashes.contains(where: state.lastTail.contains) || state.lastTailTexts.contains(where: textHashes.contains) {
                    try writer.setRequestEpisode(last, state.episode)
                }
            }
            return
        }
        if source == "system" {
            if let cur = state.episode, let promptId, state.promptEpisodes[Key.id(promptId)] == nil {
                state.promptEpisodes[Key.id(promptId)] = cur
                try writer.bumpEpisode(file.sessionId, cur, systemTurns: 1)
            }
            return
        }
        if source == nil, !isMeta, rec["isCompactSummary"]?.bool != true, let name = Self.slashCommand(text) {
            if var pc = state.pendingCommand, pc.name == name {
                pc.hashes += hashes                         // 同一条命令的第二条记录（原文 + <command-name>）
                pc.textHashes.append(Key.id(text))
                state.pendingCommand = pc
            } else {
                try closeCommand(triggered: false)
                state.pendingCommand = PendingCommand(uuid: uuid, name: name, ts: ts, hashes: hashes,
                                                      textHashes: [Key.id(text)], offset: start)
            }
            return
        }
        if isMeta, var pc = state.pendingCommand {                // 命令展开出的内容
            pc.hashes += hashes
            pc.textHashes += texts.map(Key.id)
            state.pendingCommand = pc
        }
    }

    // MARK: api-request

    private func handleRequest(_ rec: JValue, ts: Double?, end: UInt64) throws {
        guard let idText = rec["id"]?.string else { return }
        let id = Key.id(idText)
        let digest = Key.optHex(rec["requestDigest"]?.string)
        // 上一条请求没有回复：看紧接着的是什么（开发说明规则 1、11）
        if let last = state.lastRequestId, !state.lastRequestAnswered {
            let status: String
            if state.syntheticSinceLastRequest { status = "api_error" }
            else if state.interruptMarkerSinceLastRequest { status = "interrupted" }
            else if digest != nil && digest == state.lastRequestDigest { status = "retry" }
            else { status = "interrupted" }
            try writer.setRequestStatusIfOpen(last, status)
        }
        state.syntheticSinceLastRequest = false
        state.interruptMarkerSinceLastRequest = false
        state.seq += 1
        try finalizeGroups()

        // 还原消息列表：base 的前 keep 条 + tail（前缀和只截断、再补上 tail）
        let base = Key.optID(rec["base"]?.string)
        let keep = rec["keep"]?.int ?? 0
        let tail = (rec["tail"]?.array ?? []).compactMap { $0.string.map(Key.hex) }
        var dropped = 0
        var k = 0
        if let base, base == state.contextOwner {
            k = min(keep, context.count)
            dropped = max(0, context.count - keep)
        }
        if cumDirty { recomputeCumulative() }
        context.removeSubrange(k...)
        truncateCumulative(to: k)
        for h in tail { append(idFor(h)) }
        if cumUnresolved.last! > 0 {
            try registerMerges()
            // fork 出来的子 agent 继承父会话的上下文：本文件找不到的消息，到同会话的其他文件里找
            for idx in Set(context) where infos[idx] == nil && !notFoundElsewhere.contains(hashes[idx]) {
                if let info = try writer.findMessage(sessionId: file.sessionId, hash: hashes[idx], excludingFile: fileId) {
                    try register(hashes[idx], info, source: "inherited")
                } else {
                    notFoundElsewhere.insert(hashes[idx])
                }
            }
            if cumDirty { recomputeCumulative() }
        }
        let chars = cumChars.last!, images = cumImages.last!, imageTokens = cumImageTokens.last!
        let documents: Int? = cumDocumentsUnknown.last! > 0 ? nil : cumDocuments.last!
        let unresolvedCount = cumUnresolved.last!
        for idx in context {
            if presence[idx] == 0 { dirtyPresence.append(idx) }
            presence[idx] += 1
        }
        // system 和 tools
        let shapeHash = Key.optHex(rec["shapeHash"]?.string)
        let shape = shapeHash.flatMap { shapes[$0] }
        // 缓存断点都应落在还原结果内；有 1h 的断点就按 1 小时有效期
        var ccValid = true
        var ttl = 300
        for cc in rec["cacheControl"]?.array ?? [] {
            if cc["value"]?["ttl"]?.string == "1h" { ttl = 3600 }
            let path = cc["path"]?.array ?? []
            guard path.count >= 2, let first = path[0].string, let i = path[1].int else { continue }
            if first == "messages" {
                if i >= context.count { ccValid = false }
                else if path.count >= 4, path[2].string == "content", let j = path[3].int,
                        let m = infos[context[i]], j >= m.blocks { ccValid = false }
            } else if first == "system", let shape, i >= shape.systemBlocks {
                ccValid = false
            }
        }
        // 斜杠命令：这条请求带上了命令或它展开出的内容，就算触发了模型请求
        if let pc = state.pendingCommand {
            let tailSet = Set(tail)
            let textSet = Set(pc.textHashes)
            let carried = pc.hashes.contains(where: tailSet.contains)
                || tail.contains { blobUserTexts[$0]?.contains(where: textSet.contains) ?? false }
            if carried {
                state.explorations.removeAll()
                try startEpisode(.slashCommand, command: pc.name, uuid: pc.uuid, promptId: nil, ts: pc.ts, promptChars: 0,
                                 promptOffset: pc.offset, correction: nil)
                try writer.insertCommand(fileId, uuid: pc.uuid, ts: pc.ts, name: pc.name, triggered: true, episode: state.episode)
                state.pendingCommand = nil
            }
        }
        let episode = file.kind == .main ? try currentEpisode(ts: ts) : nil
        // 本次新增的消息存在请求行里（浪费分类时重放上下文用：实测每块新增内容的 token、上下文携带、冗余读取）
        try writer.insertRequest(RequestRow(
            id: id, fileId: fileId, seq: state.seq, ts: ts, querySource: rec["querySource"]?.string,
            model: rec["params"]?["model"]?.string, digest: digest, shapeHash: shapeHash, base: base, keep: keep,
            tailHashes: tail, messages: context.count, dropped: dropped, chars: chars, shapeChars: shape?.characters ?? 0,
            images: images, imageTokens: imageTokens, unresolved: unresolvedCount, ccValid: ccValid, ttl: ttl,
            status: "open", episode: episode, documents: documents))
        requestIds.insert(id)
        counters.newRequests += 1
        recentRequests.append((id: id, chars: chars + (shape?.characters ?? 0), images: images, documents: documents,
                               unresolved: unresolvedCount))
        if recentRequests.count > 16 { recentRequests.removeFirst() }
        // 还有没对上的哈希：登记等待，消息出现后补算
        for i in state.pending.indices { state.pending[i].age += 1 }
        for p in state.pending where p.age > 20 { forget(p) }
        state.pending.removeAll { $0.age > 20 }
        if unresolvedCount > 0 {
            let missing = Set(context.filter { infos[$0] == nil })
            state.pending.append(PendingRequest(id: id, waiting: missing.map { hashes[$0] }))
            for idx in missing { waiters[idx, default: []].append(id) }
        }
        state.contextOwner = id
        state.lastTail = tail
        state.lastTailTexts = tail.flatMap { blobUserTexts[$0] ?? [] }
        state.lastRequestId = id
        state.lastRequestDigest = digest
        state.lastRequestAnswered = false
        state.replayOffset = end
        groups.removeAll()
        groupOrder.removeAll()
        dirtyGroups.removeAll()
        segmentMerge = MergeAccumulator()
        ownerMerges.removeAll()
        ownerOrder.removeAll()
        toolUseOwner.removeAll()
        if let episode, let ts { episodeEnd[episode] = max(episodeEnd[episode] ?? ts, ts) }
    }

    private func append(_ idx: Int) {
        context.append(idx)
        let m = infos[idx]
        cumChars.append(cumChars.last! + (m?.characters ?? 0))
        cumImages.append(cumImages.last! + (m?.images ?? 0))
        cumImageTokens.append(cumImageTokens.last! + (m?.imageTokens ?? 0))
        cumDocuments.append(cumDocuments.last! + (m?.documents ?? 0))
        cumDocumentsUnknown.append(cumDocumentsUnknown.last! + (m != nil && m?.documents == nil ? 1 : 0))
        cumUnresolved.append(cumUnresolved.last! + (m == nil ? 1 : 0))
    }

    private func truncateCumulative(to k: Int) {
        cumChars.removeSubrange((k + 1)...)
        cumImages.removeSubrange((k + 1)...)
        cumImageTokens.removeSubrange((k + 1)...)
        cumDocuments.removeSubrange((k + 1)...)
        cumDocumentsUnknown.removeSubrange((k + 1)...)
        cumUnresolved.removeSubrange((k + 1)...)
    }

    private func recomputeCumulative() {
        let ctx = context
        context.removeAll(keepingCapacity: true)
        cumChars = [0]; cumImages = [0]; cumImageTokens = [0]; cumDocuments = [0]; cumDocumentsUnknown = [0]; cumUnresolved = [0]
        for idx in ctx { append(idx) }
        cumDirty = false
    }

    private func forget(_ p: PendingRequest) {
        for h in p.waiting {
            guard let idx = hashIndex[h] else { continue }
            waiters[idx]?.removeAll { $0 == p.id }
            if waiters[idx]?.isEmpty == true { waiters[idx] = nil }
        }
    }

    /// 本轮 assistant 回复合成一条消息（同 message.id 的行按 apiBlockIndex 排序）。
    private func finalizeGroups() throws {
        for mid in groupOrder where dirtyGroups.contains(mid) {
            let blocks = (groups[mid] ?? []).sorted { $0.index < $1.index }.flatMap(\.blocks)
            let (h, info) = MessageHasher.measure(content: .array(blocks), role: "assistant", hash: true)
            try register(Key.hex(h!), info, source: "assistant")
        }
        dirtyGroups.removeAll()
    }

    /// 哈希对不上时才算的合并消息：同一条回复的多个 tool_result 合成一条（看整轮，工具调用和结果可能交错写入）；
    /// 两条 assistant 记录之间的全部 user 记录合成一条。
    private func registerMerges() throws {
        for owner in ownerOrder {
            guard let acc = ownerMerges[owner], acc.records > 1 else { continue }
            let (h, info) = acc.finished()
            try register(Key.hex(h), info, source: "merge_tool_results")
        }
        if segmentMerge.records > 1 {
            let (h, info) = segmentMerge.finished()
            try register(Key.hex(h), info, source: "merge_segment")
        }
    }

    private func register(_ hash: Int64, _ info: MessageInfo, source: String) throws {
        let placeholder = hashIndex[hash] != nil       // 之前只在请求里出现过：可能已经在上下文里
        let idx = idFor(hash)
        guard infos[idx] == nil else { return }
        infos[idx] = info
        try writer.insertMessage(fileId, hash, source: source, info)
        if placeholder { cumDirty = true }
        // 之前没对上、在等这条消息的请求：补算大小
        if let ids = waiters.removeValue(forKey: idx) {
            for id in ids {
                try writer.addRequestContext(id, info)
                if let i = state.pending.firstIndex(where: { $0.id == id }) {
                    state.pending[i].waiting.removeAll { $0 == hash }
                    if state.pending[i].waiting.isEmpty { state.pending.remove(at: i) }
                }
            }
        }
    }

    // MARK: blob、shape、system

    private func handleBlob(_ rec: JValue) throws {
        guard let hText = rec["hash"]?.string, let m = rec["message"] else { return }
        let h = Key.hex(hText)
        if hashIndex[h] == nil || infos[hashIndex[h]!] == nil {
            let (_, info) = MessageHasher.measure(m, hash: false)
            try register(h, info, source: "blob")
        }
        if m["role"]?.string == "user", let blocks = m["content"] {
            blobUserTexts[h] = Self.texts(blocks).map(Key.id)
            blobOrder.append(h)
            if blobOrder.count > 256 { blobUserTexts[blobOrder.removeFirst()] = nil }
        }
    }

    private func handleShape(_ rec: JValue) throws {
        guard let hText = rec["shapeHash"]?.string, let shape = rec["shape"] else { return }
        let h = Key.hex(hText)
        guard shapes[h] == nil else { return }
        let info = ShapeInfo(characters: MessageHasher.characters(of: shape), systemBlocks: shape["system"]?.array?.count ?? 0)
        shapes[h] = info
        try writer.insertShape(fileId, h, info, tools: shape["tools"]?.array?.count ?? 0)
    }

    /// `cost-state`：Claude Code 自己记的账本（会话的累计花费，含后台调用）。字段和 ClaudeUsageBar 读的一样，
    /// 缺 sessionId、startTime 或 modelUsage 的不记。按模型的用量存成 JSON（原始模型名）。
    private func handleCostState(_ rec: JValue, start: UInt64) throws {
        guard let sid = rec["sessionId"]?.string, let startTime = rec["startTime"]?.double,
              let usage = rec["modelUsage"], let members = usage.members else { return }
        var models: [[String: Double]] = []
        var names: [String] = []
        var sum = 0.0
        for m in members {
            let v = m.value
            guard v.members != nil else { continue }
            let cost = v["costUSD"]?.double ?? 0
            sum += cost
            names.append(m.key)
            models.append(["i": Double(v["inputTokens"]?.int ?? 0), "o": Double(v["outputTokens"]?.int ?? 0),
                           "r": Double(v["cacheReadInputTokens"]?.int ?? 0),
                           "w": Double(v["cacheCreationInputTokens"]?.int ?? 0), "c": cost])
        }
        let entries = zip(names, models).map { LedgerModelEntry(model: $0.0, input: Int($0.1["i"]!), output: Int($0.1["o"]!),
                                                                 cacheRead: Int($0.1["r"]!), cacheWrite: Int($0.1["w"]!),
                                                                 cost: $0.1["c"]!) }
        let total = rec["totalCostUSD"]?.double ?? sum
        try writer.insertLedger(fileId, offset: start, sessionId: sid, startTime: startTime, totalCost: total,
                                models: try JSONEncoder().encode(entries))
        state.pendingLedgers.append(start)
    }

    private static func contains(_ hay: [UInt8], _ needle: [UInt8]) -> Bool {
        guard hay.count >= needle.count else { return false }
        return hay.withUnsafeBytes { h in needle.withUnsafeBytes { n in
            memmem(h.baseAddress, h.count, n.baseAddress, n.count) != nil
        } }
    }

    private func handleSystem(_ rec: JValue, ts: Double?) throws {
        guard rec["subtype"]?.string == "compact_boundary" else { return }
        let cm = rec["compactMetadata"]
        try writer.insertCompact(fileId, uuid: Key.id(rec["uuid"]?.string ?? UUID().uuidString), ts: ts,
                                 trigger: cm?["trigger"]?.string, pre: cm?["preTokens"]?.int, post: cm?["postTokens"]?.int)
    }

    // MARK: episode 和斜杠命令

    private func startEpisode(_ kind: EpisodeStart, command: String?, uuid: Int64?, promptId: String?, ts: Double?,
                              promptChars: Int, promptOffset: UInt64?, correction: String?, weakSignal: String? = nil,
                              promptHash: Int64? = nil) throws {
        let idx = state.nextEpisode
        state.nextEpisode += 1
        state.episode = idx
        if let promptId { state.promptEpisodes[Key.id(promptId)] = idx }
        try writer.insertEpisode(file.sessionId, idx, kind: kind, command: command, promptUuid: uuid, promptId: promptId,
                                 ts: ts, promptChars: promptChars, promptOffset: promptOffset, correction: correction,
                                 weakSignal: weakSignal, promptHash: promptHash)
    }

    /// 当前 episode；文件里还没有亲手输入时，先开一个“开头”episode。
    private func currentEpisode(ts: Double?) throws -> Int {
        if let e = state.episode { return e }
        try startEpisode(.preamble, command: nil, uuid: nil, promptId: nil, ts: ts, promptChars: 0, promptOffset: nil,
                         correction: nil)
        return state.episode!
    }

    /// 遇到下一条亲手输入或下一条命令时，没触发请求的命令记为排除。
    private func closeCommand(triggered: Bool) throws {
        guard let pc = state.pendingCommand else { return }
        try writer.insertCommand(fileId, uuid: pc.uuid, ts: pc.ts, name: pc.name, triggered: triggered, episode: state.episode)
        state.pendingCommand = nil
    }

    // MARK: 一个事务结束时

    func flush() throws {
        notFoundElsewhere.removeAll()
        var keep: [Int] = []
        for idx in dirtyPresence where presence[idx] > 0 {
            // 还没登记的消息（等迟到的记录）留到下次
            if infos[idx] != nil, try writer.addPresence(fileId, hashes[idx], presence[idx]) { presence[idx] = 0 } else { keep.append(idx) }
        }
        dirtyPresence = keep.count > 5000 ? [] : keep
        for (idx, t) in episodeEnd { try writer.bumpEpisode(file.sessionId, idx, endTs: t) }
        episodeEnd.removeAll()
        // 还没判定的斜杠命令先按“没有触发请求”记下；以后判定为触发时会覆盖这一行
        if let pc = state.pendingCommand {
            try writer.insertCommand(fileId, uuid: pc.uuid, ts: pc.ts, name: pc.name, triggered: false, episode: state.episode)
        }
        try writer.upsertSession(file.sessionId, projectDir: file.projectDir, cwd: cwd, title: title,
                                 first: firstTs, last: lastTs)
        cwd = nil
        title = nil
        firstTs = nil
        lastTs = nil
    }

    /// 本文件实测的“字符 / 输入 token”中位数。
    var ratio: Double? {
        guard state.ratioSamples.count >= 3 else { return nil }
        let s = state.ratioSamples.sorted()
        return s[s.count / 2]
    }

    func encodedState() throws -> Data {
        state.context = context.map { hashes[$0] }
        return try state.encoded()
    }

    // MARK: 工具函数

    static func timestamp(_ v: JValue?) -> Double? {
        guard let s = v?.string else { return nil }
        if let t = fastISO(s) { return t }
        return isoWithFraction.date(from: s)?.timeIntervalSince1970 ?? isoPlain.date(from: s)?.timeIntervalSince1970
    }

    /// 快速解析 `YYYY-MM-DDTHH:MM:SS(.fff)Z`（记录里的时间都是这种格式）；其他格式交给 ISO8601DateFormatter。
    static func fastISO(_ s: String) -> Double? {
        let u = Array(s.utf8)
        guard u.count >= 20, u[4] == 0x2D, u[7] == 0x2D, u[10] == 0x54, u[13] == 0x3A, u[16] == 0x3A, u.last == 0x5A else {
            return nil
        }
        func num(_ a: Int, _ b: Int) -> Int? {
            var v = 0
            for i in a..<b {
                let d = Int(u[i]) - 48
                guard d >= 0 && d <= 9 else { return nil }
                v = v * 10 + d
            }
            return v
        }
        guard let y = num(0, 4), let mo = num(5, 7), let d = num(8, 10), let h = num(11, 13), let mi = num(14, 16),
              let sec = num(17, 19) else { return nil }
        var frac = 0.0
        if u.count > 21, u[19] == 0x2E {
            var scale = 0.1
            for i in 20..<(u.count - 1) {
                let dgt = Int(u[i]) - 48
                guard dgt >= 0 && dgt <= 9 else { return nil }
                frac += Double(dgt) * scale
                scale /= 10
            }
        } else if u.count != 20 {
            return nil
        }
        // 公历日期转为 1970-01-01 起的天数（Howard Hinnant 的 days_from_civil）
        let yy = mo <= 2 ? y - 1 : y
        let era = (yy >= 0 ? yy : yy - 399) / 400
        let yoe = yy - era * 400
        let doy = (153 * (mo + (mo > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        return Double(days * 86_400 + h * 3_600 + mi * 60 + sec) + frac
    }

    private static let isoWithFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain = ISO8601DateFormatter()

    static func usage(_ u: JValue?) -> TokenUsage {
        guard let u else { return .zero }
        let cc = u["cache_creation"]
        let total = u["cache_creation_input_tokens"]?.int ?? 0
        let w1h = cc?["ephemeral_1h_input_tokens"]?.int ?? 0
        let w5m = cc?["ephemeral_5m_input_tokens"]?.int ?? (cc == nil ? total : max(0, total - w1h))
        return TokenUsage(input: u["input_tokens"]?.int ?? 0, cacheWrite5m: w5m, cacheWrite1h: w1h,
                          cacheRead: u["cache_read_input_tokens"]?.int ?? 0, output: u["output_tokens"]?.int ?? 0,
                          thinking: u["output_tokens_details"]?["thinking_tokens"]?.int ?? 0)
    }

    /// user 内容里的文字：字符串原样；列表取 text 块。
    static func texts(_ content: JValue) -> [String] {
        if content.isString { return [content.string ?? ""] }
        return (content.array ?? []).compactMap { b in b["type"]?.string == "text" ? b["text"]?.string : nil }
    }

    /// 斜杠命令名：以 `/` 开头的原文取第一个词；或 `<command-name>/xxx</command-name>`。
    static func slashCommand(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var name: Substring?
        if t.hasPrefix("/") {
            name = t.dropFirst().split(whereSeparator: { $0.isWhitespace }).first
        } else if t.hasPrefix("<command-"), let r = t.range(of: "<command-name>"),
                  let e = t.range(of: "</command-name>", range: r.upperBound..<t.endIndex) {
            var s = t[r.upperBound..<e.lowerBound].trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("/") { s.removeFirst() }
            name = Substring(s)
        }
        guard let name, !name.isEmpty else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_:."))
        let clean = String(name.prefix(60).unicodeScalars.filter { allowed.contains($0) }.map(Character.init))
        return clean.isEmpty ? nil : clean
    }

    /// 工具调用目标（文件路径、命令等）的哈希，只用来判断“是不是同一个目标”，不存原文。
    static func targetHash(_ input: JValue?) -> Int64? {
        guard let input else { return nil }
        for key in ["file_path", "notebook_path", "path", "command", "pattern", "url", "query"] {
            if let s = input[key]?.string { return Key.id("\(key):\(s)") }
        }
        return nil
    }
}

/// 流式合并几条 user 记录成一条消息 `{"content":[…],"role":"user"}` 的哈希：只保留 SHA-256 的中间状态和计数，不保留内容。
struct MergeAccumulator {
    private var hasher: SHA256?
    private(set) var records = 0
    private var characters = 0
    private var images = 0
    private var imageTokens = 0
    private var documents = 0
    private var blocks = 0
    private var toolUseIds: [String] = []
    private var toolResultIds: [String] = []

    mutating func add(_ newBlocks: [JValue]) {
        guard !newBlocks.isEmpty else { return }
        var w = hasher.map { CanonicalWriter(continuing: $0) } ?? CanonicalWriter(hash: true)
        w.writeRaw(records == 0 && blocks == 0 ? "{\"content\":[" : ",")
        for (i, b) in newBlocks.enumerated() {
            if i > 0 { w.writeRaw(",") }
            w.write(b)
        }
        hasher = w.state()
        records += 1
        characters += w.characters
        images += w.images.count
        imageTokens += w.images.reduce(0) { $0 + $1.tokens }
        documents += w.documents
        blocks += newBlocks.count
        toolUseIds += w.toolUseIds
        toolResultIds += w.toolResultIds
    }

    func finished() -> (String, MessageInfo) {
        var w = CanonicalWriter(continuing: hasher ?? SHA256())
        w.writeRaw("],\"role\":\"user\"}")
        let h = w.finish() ?? ""
        return (h, MessageInfo(role: "user", characters: characters + w.characters, images: images, imageTokens: imageTokens,
                               blocks: blocks, toolUseIds: toolUseIds.map(Key.id), toolResultIds: toolResultIds.map(Key.id),
                               documents: documents))
    }
}
