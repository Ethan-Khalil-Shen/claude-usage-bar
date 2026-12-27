import Foundation

/// 按会话做浪费分类（开发说明第 5 节）、episode 指标和纠正检测（第 6 节）。只读库。
///
/// 做法：按文件顺序重放每次请求的上下文（`base` 的前 `keep` 条 + `tail`），
/// - 实测每块新增内容的 token：相邻两次有回复请求的实际输入总量（input + cache_read + cache_creation）之差，
///   就是这期间新加入内容的 token；一次加入多块时才按估算比例分摊；
/// - 被中断请求的“记录外估算”：以前一条有回复请求的实际 token 为基准，只估算新增部分；
/// - 上下文携带、冗余读取、缓存重建、中断去掉的结果都在重放里判断。
struct SessionClassifier {
    let reader: StoreReader
    let rules: AnalysisRules
    let sessionId: String

    private var db: SQLiteDB { reader.db }

    // MARK: 载入的数据

    private struct CFile {
        let id: Int
        let kind: String
        let agentId: String?
        let mtime: Double?
        let ratio: Double
        var isMain: Bool { kind == "main" }
    }

    private struct CRequest {
        let file: Int
        let seq: Int
        let id: Int64
        let ts: Double?
        let tail: Int
        /// 本次新增的消息（哈希的键，按顺序）。
        let tailHashes: [Int64]
        let messages: Int
        let shapeChars: Int
        let shapeHash: Int64?
        let images: Int
        let unresolved: Int
        let ttl: Int
        let status: RequestStatus
        let episode: Int?
        let digest: Int64?
        let usage: TokenUsage?
        let model: String
        let cacheMiss: String?
        /// 上下文里累计的 PDF 块数；nil 表示未知（结构版本 6 留下、没法重新解析的行）。
        let documents: Int?
    }

    /// 消息表里的一条（按文件、哈希查）。
    private struct CMessage {
        let role: String?
        let chars: Int
        let imageTokens: Int
        let toolIds: [Int64]
        /// PDF 块数；nil 表示未知。
        let documents: Int?
    }

    private struct CTool {
        let file: Int
        let id: Int64
        let name: String
        let requestRef: Int64?
        let episode: Int?
        let target: Int64?
        let isError: Bool
        let denial: String?
        let rci: Bool
        let resultChars: Int
        let resultImageTokens: Int
        let ts: Double?
        let offset: Int?
        let readKey: Int64?
        let resultHash: Int64?
        let explore: String?
        let referenced: Int?
        let exploreKeys: Int?
        /// 结果里的 PDF 块数；nil 表示未知或还没有结果。
        let resultDocuments: Int?
        var useful: Bool { !isError && denial == nil }
    }

    private struct CEdit {
        let file: Int
        let id: Int64
        let ts: Double?
        let path: Int64
        let kind: String
        let added: [UInt64]
        let removed: [UInt64]
    }

    private struct EpisodeRow {
        let idx: Int
        let kind: EpisodeStart
        let promptOffset: Int?
        let correction: String?
        let weakSignal: String?
        let promptHash: Int64?
    }

    /// 重放时上下文里的一条消息。
    private struct Entry {
        let hash: Int64
        let role: String?
        let est: Double
        var measured: Double?
        /// 第几条请求（本文件内的下标）把它加进上下文。
        let intro: Int
        let toolIds: [Int64]
        /// PDF 块数（nil：未知，分摊时当作没有）。
        let documents: Int?
        /// 实测值来自含 PDF 的一次分摊（PDF 的 token 从字符数估不出来）：由它算出的判定标为“估算（含 PDF）”。
        var pdfEstimate = false
        /// 已实测、要算上下文携带的工具结果：(tool_use.id, token, 类别, 是否来自含 PDF 的分摊)。
        var tracked: [(Int64, Double, WasteCategory, Bool)] = []
    }

    /// 冗余读取的比对键：同一范围（路径 + offset / limit）、同一结果。
    private struct ReadSeen: Hashable {
        let key: Int64
        let result: Int64
    }

    private struct EditFate {
        var contributed = 0
        var removedLater = 0
        var deleted = 0
        var restoredLater = 0
        var exactRevertBy: Int64?
        var byEdits: [Int64: Int] = [:]
        var overturned = false
        /// 推翻它的编辑（`analyzeEdits` 重放完再定）：原样改回的那次；否则是改掉、覆盖或加回它的行最多的那次，
        /// 一样多时取最早的那次（先比时间，再比所在文件和文件里的字节位置）。
        var overturnedBy: Int64?
    }

    private struct CarryItem {
        let toolId: Int64
        let category: WasteCategory
        let tokens: Double
        var weighted: Double
        let pdfEstimate: Bool
    }

    /// 判定的估算标注（`WasteJudgment.estimateNote`）。
    static let notePDF = "估算（含 PDF）"
    static let notePDFNotCounted = "估算（含 PDF，PDF 部分没算）"

    // MARK: 入口

    /// `documents`：上下文里累计的 PDF 块数（nil 表示未知）。
    typealias Sample = (pure: Double, anchored: Double?, actual: Double, images: Bool, documents: Int?)

    func run() throws -> SessionAnalysis { try runWithSamples().analysis }

    /// 同时返回每条有回复请求的估算样本（全局统计估算准确度用）。
    func runWithSamples() throws -> (analysis: SessionAnalysis, samples: [Sample]) {
        // ---------- 载入 ----------
        var files: [Int: CFile] = [:]
        try db.prepare("SELECT id, kind, agent_id, mtime, ratio FROM files WHERE session_id = ?").bind(sessionId).rows { r in
            files[r.int(0)] = CFile(id: r.int(0), kind: r.string(1) ?? "main", agentId: r.string(2), mtime: r.optDouble(3),
                                    ratio: r.optDouble(4) ?? StoreReader.defaultRatio)
        }
        let fileEpisode = try reader.subagentEpisodes(sessionId: sessionId)
        let resolver = reader.resolver

        var reqsByFile: [Int: [CRequest]] = [:]
        try db.prepare("""
            SELECT q.file_id, q.seq, q.id, q.ts, q.tail, q.messages, q.shape_chars, q.shape_hash, q.images, q.unresolved,
              q.ttl, q.status, q.episode, q.digest, q.model,
              r.model, r.input, r.cache_5m, r.cache_1h, r.cache_read, r.output, r.thinking, r.cache_miss, r.mid, q.tail_hashes,
              q.documents
            FROM requests q JOIN files f ON f.id = q.file_id
            LEFT JOIN replies r ON r.file_id = q.file_id AND r.mid = q.reply_mid AND r.family = 'claude'
            WHERE f.session_id = ? ORDER BY q.file_id, q.seq
            """).bind(sessionId).rows { r in
            let fid = r.int(0)
            let f = files[fid]
            let usage: TokenUsage? = r.isNull(23) ? nil
                : TokenUsage(input: r.int(16), cacheWrite5m: r.int(17), cacheWrite1h: r.int(18), cacheRead: r.int(19),
                             output: r.int(20), thinking: r.int(21))
            let status = resolver.resolve(r.string(11) ?? "", session: sessionId, subagent: f?.isMain == false,
                                          fileMtime: f?.mtime)
            reqsByFile[fid, default: []].append(CRequest(
                file: fid, seq: r.int(1), id: r.int64(2), ts: r.optDouble(3), tail: r.int(4), tailHashes: Key.unblob(r.data(24)),
                messages: r.int(5), shapeChars: r.int(6), shapeHash: r.optInt64(7), images: r.int(8), unresolved: r.int(9),
                ttl: r.int(10), status: status, episode: r.optInt(12), digest: r.optInt64(13), usage: usage,
                model: r.string(15) ?? r.string(14) ?? "", cacheMiss: r.string(22), documents: r.optInt(25)))
        }

        var messagesByFile: [Int: [Int64: CMessage]] = [:]
        try db.prepare("""
            SELECT m.file_id, m.hash, m.role, m.chars, m.image_tokens, m.tool_ids, m.documents
            FROM messages m JOIN files f ON f.id = m.file_id WHERE f.session_id = ?
            """).bind(sessionId).rows { r in
            messagesByFile[r.int(0), default: [:]][r.int64(1)] = CMessage(
                role: r.string(2), chars: r.int(3), imageTokens: r.int(4), toolIds: Key.unblob(r.data(5)),
                documents: r.optInt(6))
        }

        var tools: [CTool] = []
        try db.prepare("""
            SELECT t.file_id, t.tool_use_id, t.name, t.request_ref, t.episode, t.target_hash, t.is_error, t.denial, t.rci,
              t.result_chars, t.result_image_tokens, t.ts, t.offset, t.read_key, t.result_hash, t.explore, t.referenced,
              t.explore_keys, t.result_documents
            FROM tool_calls t JOIN files f ON f.id = t.file_id
            WHERE f.session_id = ? AND t.owned = 1 AND t.name IS NOT NULL ORDER BY t.file_id, t.offset
            """).bind(sessionId).rows { r in
            tools.append(CTool(file: r.int(0), id: r.int64(1), name: r.string(2) ?? "", requestRef: r.optInt64(3),
                               episode: r.optInt(4), target: r.optInt64(5), isError: r.int(6) == 1, denial: r.string(7),
                               rci: r.int(8) == 1, resultChars: r.int(9), resultImageTokens: r.int(10), ts: r.optDouble(11),
                               offset: r.optInt(12), readKey: r.optInt64(13), resultHash: r.optInt64(14), explore: r.string(15),
                               referenced: r.optInt(16), exploreKeys: r.optInt(17), resultDocuments: r.optInt(18)))
        }
        let toolById = Dictionary(tools.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let toolsByRequest = Dictionary(grouping: tools.filter { $0.requestRef != nil }, by: { $0.requestRef! })

        var edits: [CEdit] = []
        try db.prepare("""
            SELECT e.file_id, e.tool_use_id, e.ts, e.path_hash, e.kind, e.added, e.removed
            FROM edits e JOIN files f ON f.id = e.file_id WHERE f.session_id = ?
            """).bind(sessionId).rows { r in
            edits.append(CEdit(file: r.int(0), id: r.int64(1), ts: r.optDouble(2), path: r.optInt64(3) ?? 0,
                               kind: r.string(4) ?? "edit", added: LineFingerprint.unblob(r.data(5)),
                               removed: LineFingerprint.unblob(r.data(6))))
        }

        var compacts: [Int: [Double]] = [:]
        try db.prepare("SELECT c.file_id, c.ts FROM compacts c JOIN files f ON f.id = c.file_id WHERE f.session_id = ?")
            .bind(sessionId).rows { r in if let t = r.optDouble(1) { compacts[r.int(0), default: []].append(t) } }
        var synthetic: [Int: [(ts: Double, error: String?)]] = [:]
        try db.prepare("""
            SELECT r.file_id, r.ts, r.error FROM replies r JOIN files f ON f.id = r.file_id
            WHERE f.session_id = ? AND r.family = 'synthetic' ORDER BY r.ts
            """).bind(sessionId).rows { r in
            if let t = r.optDouble(1) { synthetic[r.int(0), default: []].append((t, r.string(2))) }
        }

        var episodeRows: [EpisodeRow] = []
        try db.prepare("""
            SELECT idx, kind, prompt_offset, correction, weak_signal, prompt_hash FROM episodes WHERE session_id = ? ORDER BY idx
            """).bind(sessionId).rows { r in
                episodeRows.append(EpisodeRow(idx: r.int(0), kind: EpisodeStart(rawValue: r.string(1) ?? "") ?? .typed,
                                              promptOffset: r.optInt(2), correction: r.string(3), weakSignal: r.string(4),
                                              promptHash: r.optInt64(5)))
            }
        let baseMetrics = try reader.episodes(sessionId: sessionId)

        // 请求的定位：id → (文件, 本文件内下标)
        var requestIndex: [Int64: (file: Int, index: Int)] = [:]
        for (fid, list) in reqsByFile { for (i, q) in list.enumerated() { requestIndex[q.id] = (fid, i) } }
        func request(_ id: Int64?) -> CRequest? {
            guard let id, let loc = requestIndex[id] else { return nil }
            return reqsByFile[loc.file]?[loc.index]
        }
        func episodeOf(_ q: CRequest) -> Int? { files[q.file]?.isMain == true ? q.episode : fileEpisode[q.file] }
        func episodeOfTool(_ t: CTool) -> Int? { files[t.file]?.isMain == true ? t.episode : fileEpisode[t.file] }
        func agentOf(_ file: Int) -> String? { files[file]?.agentId }
        func weightsFor(_ q: CRequest) -> TokenWeights { reader.weights.weights(for: q.model) }
        func requestRecord(_ q: CRequest, _ role: String) -> EvidenceRecord {
            EvidenceRecord(kind: .request, id: Key.string(q.id), sequence: q.seq, agentId: agentOf(q.file), fileOffset: nil, role: role)
        }
        func toolRecord(_ t: CTool, _ role: String) -> EvidenceRecord {
            EvidenceRecord(kind: .toolUse, id: Key.string(t.id), sequence: request(t.requestRef)?.seq, agentId: agentOf(t.file),
                           fileOffset: t.offset, role: role)
        }

        // ---------- 编辑：被推翻 / 保留（整个会话按时间顺序） ----------
        let fates = analyzeEdits(edits, toolById: toolById)
        let editById = Dictionary(edits.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        /// 一处被推翻的编辑是在哪里被推翻的：同一 episode；之后的 episode 里被整文件 Write 覆盖（可能是需求变化）；
        /// 之后的 episode 里被 Edit 改掉或原样改回。
        func scopeOf(_ t: CTool) -> (scope: OverturnScope, laterEpisode: Int?)? {
            guard let f = fates[t.id], f.overturned, let byId = f.overturnedBy, let by = toolById[byId] else { return nil }
            let e1 = episodeOfTool(t), e2 = episodeOfTool(by)
            if e1 == e2 { return (.sameEpisode, nil) }
            if f.exactRevertBy == nil, editById[byId]?.kind == "write" { return (.laterByWrite, e2) }
            return (.laterByEdit, e2)
        }
        /// 一条请求里生效的编辑合起来是在哪里被推翻的（几处情况不同时为 mixed）。
        func requestScope(_ rid: Int64) -> OverturnScope? {
            let calls = (toolsByRequest[rid] ?? []).filter { ["Edit", "Write", "MultiEdit", "NotebookEdit"].contains($0.name) && $0.useful }
            let scopes = Set(calls.compactMap { scopeOf($0)?.scope })
            return scopes.count == 1 ? scopes.first : (scopes.isEmpty ? nil : .mixed)
        }

        // ---------- 报错重试 ----------
        var errorRequests: [Int64: [CTool]] = [:]
        for (rid, calls) in toolsByRequest {
            let errs = calls.filter { $0.isError && $0.denial == nil && !$0.rci }
            guard !errs.isEmpty, !calls.contains(where: \.useful) else { continue }
            errorRequests[rid] = errs
        }

        // ---------- 冗余读取、上下文携带、缓存重建、中断、实测分摊：逐个文件重放 ----------
        var redundant: [Int64: Int64] = [:]                    // 冗余的 Read → 之前那次内容相同、仍在上下文里的 Read
        var carryOn: [Int64: [CarryItem]] = [:]                 // 携带它的请求 → 携带的结果
        var carryTotals: [Int64: (count: Int, tokens: Double, weighted: Double, measured: Double, pdf: Bool)] = [:]
        var rebuild: [Int64: (tokens: Int, weighted: Double, reason: String, shapeChanged: Bool, prev: CRequest)] = [:]
        var removedByInterrupt: [Int64: (interrupted: CRequest, next: CRequest)] = [:]
        var offRecord: [Int64: (tokens: Int, anchored: Bool, pdf: Bool)] = [:]
        var samples: [Sample] = []

        // 固定顺序：主会话在前，再按文件编号（同一个结果被 fork 的子 agent 继承时，实测值取先重放到的文件）
        let replayOrder = reqsByFile.keys.sorted { (files[$0]?.isMain == true ? 0 : 1, $0) < (files[$1]?.isMain == true ? 0 : 1, $1) }
        for fid in replayOrder {
            guard let file = files[fid], let reqs = reqsByFile[fid] else { continue }
            let ratio = max(0.5, file.ratio)
            var ctx: [Entry] = []
            var present: [Int64: Int] = [:]
            var trackedPositions: [Int] = []
            var anchor: Int?
            var anchorT = 0.0, anchorShape = 0.0, removedFromAnchor = 0.0
            var prevAnswered: Int?
            var replyHash: [Int: Int64] = [:]
            var readsSeen: [ReadSeen: [Int64]] = [:]
            let fileMessages = messagesByFile[fid] ?? [:]
            let fileCompacts = (compacts[fid] ?? []).sorted()

            for (i, q) in reqs.enumerated() {
                // 1. 截断到 keep，再接上 tail
                let k = max(0, min(ctx.count, q.messages - q.tail))
                if k < ctx.count {
                    for e in ctx[k...] {
                        if let a = anchor, e.intro <= a { removedFromAnchor += e.measured ?? e.est }
                        for t in e.toolIds { present[t, default: 1] -= 1; if present[t]! <= 0 { present[t] = nil } }
                    }
                    ctx.removeSubrange(k...)
                    trackedPositions.removeAll { $0 >= k }
                }
                for h in q.tailHashes {
                    let m = fileMessages[h]
                    let ids = m?.role == "user" ? m?.toolIds ?? [] : []
                    ctx.append(Entry(hash: h, role: m?.role, est: Double(m?.chars ?? 0) / ratio + Double(m?.imageTokens ?? 0),
                                     measured: nil, intro: i, toolIds: ids, documents: m?.documents))
                    for t in ids { present[t, default: 0] += 1 }
                }
                // 上一条请求的回复在本次上下文里的位置
                if i > 0, reqs[i - 1].status == .answered, k >= reqs[i - 1].messages, reqs[i - 1].messages < ctx.count,
                   ctx[reqs[i - 1].messages].role == "assistant" {
                    replyHash[i - 1] = ctx[reqs[i - 1].messages].hash
                }
                // 2. 上一条请求被中断：它所在 episode 里、之前那些请求的回复如果不在本次上下文里，结果就被去掉了
                if i > 0, reqs[i - 1].status == .interrupted {
                    let interrupted = reqs[i - 1]
                    let hashes = Set(ctx.map(\.hash))
                    for j in 0..<(i - 1) where reqs[j].status == .answered && removedByInterrupt[reqs[j].id] == nil {
                        guard file.isMain ? reqs[j].episode == interrupted.episode : true,
                              let h = replyHash[j], !hashes.contains(h) else { continue }
                        removedByInterrupt[reqs[j].id] = (interrupted, q)
                    }
                }
                // 3. 估算：纯估算，和以前一条有回复请求为基准的估算
                let shapeEst = Double(q.shapeChars) / ratio
                let pure = shapeEst + ctx.reduce(0) { $0 + $1.est }
                var anchored: Double?
                if let a = anchor {
                    let newEst = ctx.reduce(0) { $0 + ($1.intro > a ? $1.est : 0) }
                    anchored = anchorT - removedFromAnchor + newEst + (shapeEst - anchorShape)
                }
                // 4. 冗余读取：这条请求的回复里的 Read，和之前一次范围相同、内容相同、而且结果还在上下文里的 Read 重复
                for t in toolsByRequest[q.id] ?? [] where t.name == "Read" && t.useful {
                    guard let key = t.readKey, let rh = t.resultHash else { continue }
                    let full = ReadSeen(key: key, result: rh)
                    if let prior = readsSeen[full]?.last(where: { present[$0] != nil }) { redundant[t.id] = prior }
                    readsSeen[full, default: []].append(t.id)
                }
                // 5. 有回复：实测新增内容的 token、上下文携带、缓存重建
                if q.status == .answered, let u = q.usage {
                    let T = Double(u.input + u.cacheRead + u.cacheWrite)
                    if q.unresolved == 0 && T > 0 { samples.append((pure, anchored, T, q.images > 0, q.documents)) }
                    let w = weightsFor(q)
                    // 上下文携带：之前已实测、标记过的结果，这次又被带上（按缓存读取计）
                    var items: [CarryItem] = []
                    for p in trackedPositions where p < ctx.count {
                        for (tid, tokens, cat, pdf) in ctx[p].tracked {
                            items.append(CarryItem(toolId: tid, category: cat, tokens: tokens, weighted: tokens * w.cacheRead,
                                                   pdfEstimate: pdf))
                        }
                    }
                    if !items.isEmpty {
                        let cap = Double(u.cacheRead) * w.cacheRead
                        let sum = items.reduce(0) { $0 + $1.weighted }
                        if sum > cap && sum > 0 { for j in items.indices { items[j].weighted *= cap / sum } }
                        carryOn[q.id] = items
                        for it in items {
                            var c = carryTotals[it.toolId] ?? (0, 0, 0, it.tokens, it.pdfEstimate)
                            c.count += 1
                            c.tokens += it.tokens
                            c.weighted += it.weighted
                            carryTotals[it.toolId] = c
                        }
                    }
                    // 实测：和前一条有回复的请求相比新增的内容。
                    // 新增的内容里有 PDF：PDF 的 token 按页计，从字符数估不出来。每条消息先只给自己的估算（含 PDF 的消息，
                    // 估算是它 PDF 以外的部分），实际多出的剩下部分归 PDF，按 PDF 块数分；这次分摊标为“估算（含 PDF）”。
                    // 估算合计已经不比实际少（分不出 PDF 那部分）时，照旧按估算比例分，同样标出来。PDF 块数未知的当作没有
                    var news: [Int] = []
                    if let a = anchor {
                        for (idx, e) in ctx.enumerated() where e.intro > a { news.append(idx) }
                        let D = T - anchorT + removedFromAnchor - (shapeEst - anchorShape)
                        let sumEst = news.reduce(0) { $0 + ctx[$1].est }
                        let docs = news.reduce(0) { $0 + (ctx[$1].documents ?? 0) }
                        for idx in news {
                            if D > 0 && docs > 0 && D > sumEst {
                                ctx[idx].measured = ctx[idx].est + (D - sumEst) * Double(ctx[idx].documents ?? 0) / Double(docs)
                            } else if D > 0 {
                                ctx[idx].measured = sumEst > 0 ? D * ctx[idx].est / sumEst : D / Double(news.count)
                            } else {
                                ctx[idx].measured = ctx[idx].est
                            }
                            if docs > 0 { ctx[idx].pdfEstimate = true }
                        }
                    } else {
                        // 新链的第一条：按估算比例把实际总量分给 system/tools 和每条消息（有 PDF 时同上，剩下的归 PDF）
                        news = Array(ctx.indices)
                        let sumEst = shapeEst + ctx.reduce(0) { $0 + $1.est }
                        let docs = ctx.reduce(0) { $0 + ($1.documents ?? 0) }
                        for idx in news {
                            if docs > 0 && T > sumEst {
                                ctx[idx].measured = ctx[idx].est + (T - sumEst) * Double(ctx[idx].documents ?? 0) / Double(docs)
                            } else {
                                ctx[idx].measured = sumEst > 0 ? T * ctx[idx].est / sumEst : 0
                            }
                            if docs > 0 { ctx[idx].pdfEstimate = true }
                        }
                    }
                    // 新加入的工具结果：分到每个结果的实测 token；大结果、冗余读取的结果之后要算携带
                    // 消息里有 PDF 时也一样：不含 PDF 的结果只给自己的估算，剩下的归含 PDF 的结果，按它们的 PDF 块数分
                    // （PDF 不在工具结果里时，剩下的留在消息里，不分给结果）
                    for idx in news where !ctx[idx].toolIds.isEmpty {
                        let m = ctx[idx].measured ?? ctx[idx].est
                        let parts = ctx[idx].toolIds.map { id -> Double in
                            guard let t = toolById[id] else { return 0 }
                            return Double(t.resultChars) / ratio + Double(t.resultImageTokens)
                        }
                        let total = parts.reduce(0, +)
                        let resultDocs = ctx[idx].toolIds.map { toolById[$0]?.resultDocuments ?? 0 }
                        let docs = resultDocs.reduce(0, +)
                        let pdfSplit = (ctx[idx].documents ?? 0) > 0 && m > total
                        var tracked: [(Int64, Double, WasteCategory, Bool)] = []
                        for (j, id) in ctx[idx].toolIds.enumerated() {
                            let share: Double
                            if pdfSplit {
                                share = parts[j] + (docs > 0 ? (m - total) * Double(resultDocs[j]) / Double(docs) : 0)
                            } else {
                                share = total > 0 ? m * parts[j] / total : m / Double(parts.count)
                            }
                            let pdf = ctx[idx].pdfEstimate
                            if redundant[id] != nil { tracked.append((id, share, .redundantRead, pdf)) }
                            else if share >= rules.carryThresholdTokens { tracked.append((id, share, .contextCarry, pdf)) }
                        }
                        if !tracked.isEmpty {
                            ctx[idx].tracked = tracked
                            trackedPositions.append(idx)
                        }
                    }
                    // 缓存重建：和本文件上一条有回复的请求比
                    if let p = prevAnswered, let r = cacheRebuild(prev: reqs[p], cur: q, compacts: fileCompacts) {
                        rebuild[q.id] = (r.tokens, r.weighted, r.reason, r.shapeChanged, reqs[p])
                    }
                    prevAnswered = i
                    anchor = i
                    anchorT = T
                    anchorShape = shapeEst
                    removedFromAnchor = 0
                } else if q.status == .interrupted {
                    // 估算的部分（以前一条为基准时只是新增的部分）里有 PDF：PDF 那部分没算进去
                    let pdf = ctx.contains { e in (e.documents ?? 0) > 0 && anchor.map { e.intro > $0 } ?? true }
                    offRecord[q.id] = (Int((anchored ?? pure).rounded()), anchored != nil, pdf)
                }
            }
        }

        // ---------- 死路探索（可靠度低，不计入合计） ----------
        let lastEpisode = episodeRows.last?.idx
        let sessionLive = reader.live[sessionId] != nil
        var deadEndRequests: [Int64: [CTool]] = [:]
        for (rid, calls) in toolsByRequest {
            let explores = calls.filter { $0.explore != nil && $0.useful && $0.referenced == 0 }
            guard !explores.isEmpty, explores.count == calls.count else { continue }
            // 还在进行的最后一个 episode 先不判
            if sessionLive, let e = explores.first.flatMap(episodeOfTool), e == lastEpisode { continue }
            deadEndRequests[rid] = explores
        }

        // ---------- 分摊：每个有回复请求的加权 token 归到各类别 ----------
        var byCategory: [WasteCategory: Double] = [:]
        var judgments: [WasteJudgment] = []
        var episodeCategory: [Int: [WasteCategory: Double]] = [:]
        var requestOwn: [Int64: [WasteCategory: Double]] = [:]
        var requestOrigin: [Int64: [WasteCategory: Double]] = [:]
        var interruptedCount: [Int: Int] = [:]

        func addEpisode(_ e: Int?, _ c: WasteCategory, _ v: Double) {
            guard let e, v != 0 else { return }
            episodeCategory[e, default: [:]][c, default: 0] += v
        }

        let allRequests = reqsByFile.values.flatMap { $0 }.sorted { ($0.ts ?? 0, $0.file, $0.seq) < ($1.ts ?? 0, $1.file, $1.seq) }
        // 时间线用（2026-11-07）：每条请求自己的部分加上它携带的部分，按时间先后；没有回复的请求分量是空的
        var requestParts: [RequestParts] = []
        requestParts.reserveCapacity(allRequests.count)
        for q in allRequests {
            let ep = episodeOf(q)
            var parts = RequestParts(requestId: Key.string(q.id), sequence: q.seq, agentId: agentOf(q.file), episodeIndex: ep,
                                     timestamp: q.ts.map { Date(timeIntervalSince1970: $0) }, status: q.status, weighted: 0, parts: [:])
            defer { requestParts.append(parts) }
            switch q.status {
            case .answered:
                guard let u = q.usage else { continue }
                let w = weightsFor(q)
                let W = u.weighted(w)
                let carry = carryOn[q.id] ?? []
                let carryW = carry.reduce(0) { $0 + $1.weighted }
                let R = max(0, W - carryW)
                var own: [WasteCategory: Double] = [:]
                let main: WasteCategory?
                // 回复里的编辑全部被推翻：都是在之后的 episode 里被整文件 Write 覆盖的，可能是需求变化，不计入浪费，单独列出
                let overturned = overturnedRequest(q.id, toolsByRequest: toolsByRequest, fates: fates)
                let laterWriteOnly = overturned && requestScope(q.id) == .laterByWrite
                if removedByInterrupt[q.id] != nil { main = .userInterrupt }
                else if errorRequests[q.id] != nil { main = .toolError }
                else if overturned && !laterWriteOnly { main = .overturnedEdit }
                else if let calls = toolsByRequest[q.id], !calls.isEmpty, calls.allSatisfy({ redundant[$0.id] != nil }) {
                    main = .redundantRead
                } else { main = nil }
                if main == nil && laterWriteOnly {
                    var j = wholeRequestJudgment(.overturnedEdit, q, weighted: R, ep: ep, removed: nil, errors: nil,
                                                 toolsByRequest: toolsByRequest, redundant: redundant, fates: fates,
                                                 toolById: toolById, reqsByFile: reqsByFile, requestOf: request,
                                                 scopeOf: scopeOf, requestRecord: requestRecord, toolRecord: toolRecord)
                    j.category = .overwrittenLater
                    j.rule = "跨 episode 被覆盖的编辑：编辑写入的内容在之后的 episode 里被整文件 Write 覆盖。可能是需求变化，可靠度低，不计入浪费合计"
                    j.countedInTotals = false
                    j.reliabilityOverride = nil
                    judgments.append(j)
                }
                if let main {
                    own[main] = R
                } else {
                    let rb = min(rebuild[q.id]?.weighted ?? 0, R)
                    if rb > 0 { own[.cacheRebuild] = rb }
                    own[.effective] = R - rb
                }
                requestOwn[q.id] = own
                for (c, v) in own {
                    byCategory[c, default: 0] += v
                    addEpisode(ep, c, v)
                }
                parts.weighted = W
                parts.parts = own
                for it in carry { parts.parts[it.category, default: 0] += it.weighted }
                // 携带部分记在产生结果的请求名下
                for it in carry {
                    byCategory[it.category, default: 0] += it.weighted
                    let origin = request(toolById[it.toolId]?.requestRef)
                    if let origin {
                        requestOrigin[origin.id, default: [:]][it.category, default: 0] += it.weighted
                        addEpisode(episodeOf(origin), it.category, it.weighted)
                    } else {
                        addEpisode(ep, it.category, it.weighted)
                    }
                }
                // 判定（整条请求归入的类别）
                if let main {
                    judgments.append(wholeRequestJudgment(main, q, weighted: R, ep: ep, removed: removedByInterrupt[q.id],
                                                          errors: errorRequests[q.id], toolsByRequest: toolsByRequest,
                                                          redundant: redundant, fates: fates, toolById: toolById,
                                                          reqsByFile: reqsByFile, requestOf: request,
                                                          scopeOf: scopeOf,
                                                          requestRecord: requestRecord, toolRecord: toolRecord))
                } else if let rb = rebuild[q.id], let v = own[.cacheRebuild], v > 0 {
                    judgments.append(rebuildJudgment(q, rb, weighted: v, ep: ep, requestRecord: requestRecord))
                }
            case .interrupted:
                if let ep { interruptedCount[ep, default: 0] += 1 }
                let est = offRecord[q.id]
                judgments.append(WasteJudgment(
                    category: .userInterrupt, rule: "用户中断：没有回复的请求，后面既不是同 requestDigest 的重发，也不是 API 报错（规则 11）",
                    detail: "被中断，不计 token。记录外估算：输入约 \(est?.tokens ?? 0) token"
                        + (est?.anchored == true ? "（以前一条有回复请求的实际 token 为基准，只估算新增部分）" : "（字符数估算，没有可作基准的请求）"),
                    requestId: Key.string(q.id), requestSequence: q.seq, agentId: agentOf(q.file), episodeIndex: ep, weighted: 0,
                    tokens: 0, countedInTotals: false, records: [requestRecord(q, "被中断的请求")],
                    estimateNote: est?.pdf == true ? Self.notePDFNotCounted : nil))
            case .retry, .apiError:
                let detail: String
                var records = [requestRecord(q, "没有回复的请求")]
                if q.status == .retry {
                    let next = reqsByFile[q.file]?.first { $0.seq > q.seq }
                    detail = "随后被重发（下一条请求 #\(next.map { String($0.seq) } ?? "?") 的 requestDigest 相同）。没有 usage，计 0，只计次数"
                    if let next { records.append(requestRecord(next, "重发的请求")) }
                } else {
                    let err = synthetic[q.file]?.first { $0.ts >= (q.ts ?? 0) }?.error
                    detail = "随后是 API 报错的占位回复（error: \(err ?? "未知")）。没有 usage，计 0，只计次数"
                }
                judgments.append(WasteJudgment(
                    category: .apiRetry, rule: "API 重试：没有回复的 api-request，随后被重发或随后是 API 报错占位回复",
                    detail: detail, requestId: Key.string(q.id), requestSequence: q.seq, agentId: agentOf(q.file), episodeIndex: ep,
                    weighted: 0, tokens: 0, countedInTotals: false, records: records))
            case .inFlight:
                break
            }
        }

        // 上下文携带 / 冗余读取结果的携带：每个结果一条判定，记在产生它的请求名下
        for (tid, c) in carryTotals.sorted(by: { $0.key < $1.key }) {       // 固定顺序（字典的遍历顺序每个进程不同）
            guard let t = toolById[tid] else { continue }
            let origin = request(t.requestRef)
            let isRedundant = redundant[tid] != nil
            var records = [toolRecord(t, isRedundant ? "冗余的读取" : "产生大结果的调用")]
            if let origin { records.insert(requestRecord(origin, "产生结果的请求"), at: 0) }
            if isRedundant, let prior = redundant[tid].flatMap({ toolById[$0] }) { records.append(toolRecord(prior, "之前内容相同的读取")) }
            judgments.append(WasteJudgment(
                category: isRedundant ? .redundantRead : .contextCarry,
                rule: isRedundant ? "冗余读取：重复读取的结果在后续上下文中的携带成本"
                    : "上下文携带：单个工具结果超过 \(Int(rules.carryThresholdTokens)) token，按实际留在之后多少次请求里计",
                detail: "\(t.name) 的结果实测约 \(Int(c.measured.rounded())) token，之后 \(c.count) 次有回复的请求都带着它"
                    + "；按缓存读取权重计 \(fmt(c.weighted)) 加权",
                requestId: Key.optString(origin?.id), requestSequence: origin?.seq, agentId: agentOf(t.file),
                episodeIndex: origin.flatMap(episodeOf), weighted: c.weighted, tokens: Int(c.tokens.rounded()),
                countedInTotals: true, records: records, estimateNote: c.pdf ? Self.notePDF : nil))
        }

        // 死路探索（不计入合计）
        for (rid, calls) in deadEndRequests.sorted(by: { $0.key < $1.key }) {
            guard let q = request(rid), q.status == .answered, let u = q.usage else { continue }
            let W = u.weighted(weightsFor(q))
            let empty = calls.filter { ($0.exploreKeys ?? 0) == 0 }.count
            let kinds = calls.map { $0.explore == "Read" ? "Read" : "Bash（\(Self.exploreTitle($0.explore))）" }
            judgments.append(WasteJudgment(
                category: .deadEnd, rule: "死路探索：Read / 搜索 / 列表的结果在之后的回复里从未被引用（文件路径、文件名未再出现）",
                detail: "\(kinds.joined(separator: "、")) 的结果在本 episode 之后的回复里没有再被提到"
                    + (empty > 0 ? "；其中 \(empty) 个结果为空" : "") + "。可靠度低，默认不计入总浪费",
                requestId: Key.string(q.id), requestSequence: q.seq, agentId: agentOf(q.file), episodeIndex: episodeOf(q),
                weighted: W, tokens: u.raw, countedInTotals: false,
                records: [requestRecord(q, "发起探索的请求")] + calls.map { toolRecord($0, "探索调用") }))
        }

        // ---------- 编辑保留率（按 episode） ----------
        var editsApplied: [Int: Int] = [:], editsRetained: [Int: Int] = [:]
        var overturnedByEpisode: [Int: [(edit: CTool, by: CTool?)]] = [:]
        for e in edits {
            guard let t = toolById[e.id], t.useful, let fate = fates[e.id], let ep = episodeOfTool(t) else { continue }
            editsApplied[ep, default: 0] += 1
            if fate.overturned {
                overturnedByEpisode[ep, default: []].append((t, fate.overturnedBy.flatMap { toolById[$0] }))
            } else {
                editsRetained[ep, default: 0] += 1
            }
        }

        // ---------- episode 指标、纠正 ----------
        var lastMainRequestStatus: [Int: RequestStatus] = [:]
        for (fid, reqs) in reqsByFile where files[fid]?.isMain == true {
            for q in reqs { if let e = q.episode { lastMainRequestStatus[e] = q.status } }   // 按序号，最后一条覆盖
        }
        let rowByIdx = Dictionary(episodeRows.map { ($0.idx, $0) }, uniquingKeysWith: { a, _ in a })
        var corrections: [CorrectionJudgment] = []
        var correctionOf: [Int: CorrectionJudgment] = [:]
        var weakSignals: [WeakCorrectionSignal] = []
        var weakOf: [Int: WeakCorrectionSignal] = [:]
        for (k, next) in zip(episodeRows, episodeRows.dropFirst()) where next.kind == .typed || next.kind == .queued {
            var reasons: [CorrectionJudgment.Reason] = []
            var parts: [String] = []
            var records: [EvidenceRecord] = []
            if let kw = next.correction {
                reasons.append(.keyword)
                parts.append("下一条 prompt 开头命中纠正关键词“\(kw)”")
            }
            // 中断后原样重发同一条 prompt：是重试，不是纠正
            let resent = k.promptHash != nil && k.promptHash == next.promptHash
            if lastMainRequestStatus[k.idx] == .interrupted && !resent {
                reasons.append(.afterInterrupt)
                parts.append("下一条 prompt 紧随中断（本 episode 最后一条请求没有回复，规则 11）")
                if let q = reqsByFile.values.flatMap({ $0 }).filter({ files[$0.file]?.isMain == true && $0.episode == k.idx })
                    .max(by: { $0.seq < $1.seq }) { records.append(requestRecord(q, "被中断的请求")) }
            }
            let overturnedNext = (overturnedByEpisode[k.idx] ?? []).filter { $0.by.flatMap(episodeOfTool) == next.idx }
            let applied = editsApplied[k.idx] ?? 0
            if !overturnedNext.isEmpty, applied > 0,
               Double(overturnedNext.count) / Double(applied) >= rules.correctionOverturnFraction {
                reasons.append(.editsOverturned)
                var part = "本 episode 生效的 \(applied) 处编辑中，\(overturnedNext.count) 处在下一个 episode 中被推翻"
                let byWrite = overturnedNext.filter { o in o.by.map { editById[$0.id]?.kind == "write" } ?? false }.count
                if byWrite > 0 { part += "（其中 \(byWrite) 处是被整文件 Write 覆盖，可能是需求变化）" }
                parts.append(part)
                for o in overturnedNext.prefix(3) {
                    records.append(toolRecord(o.edit, "被推翻的编辑"))
                    if let by = o.by { records.append(toolRecord(by, "推翻它的编辑")) }
                }
            }
            // 正式规则：命中开头关键词或编辑被推翻。紧随中断单独不算（中断本身已计入可疑），只作为附加原因
            let formal = reasons.contains(.keyword) || reasons.contains(.editsOverturned)
            // 弱信号：整条 prompt 里的强纠正说法。单独一层，不计入“被纠正”，也不触发可疑标记
            if let w = next.weakSignal, !w.isEmpty {
                let ws = WeakCorrectionSignal(
                    correctedEpisode: k.idx, correctingEpisode: next.idx, phrases: w.components(separatedBy: "、"),
                    alsoCorrected: formal,
                    records: [EvidenceRecord(kind: .prompt, id: "episode-\(next.idx)", sequence: nil, agentId: nil,
                                             fileOffset: next.promptOffset, role: "含纠正说法的 prompt")])
                weakSignals.append(ws)
                weakOf[k.idx] = ws
            }
            guard formal else { continue }
            records.insert(EvidenceRecord(kind: .prompt, id: "episode-\(next.idx)", sequence: nil, agentId: nil,
                                          fileOffset: next.promptOffset, role: "纠正的 prompt"), at: 0)
            let c = CorrectionJudgment(correctedEpisode: k.idx, correctingEpisode: next.idx, reasons: reasons,
                                       keyword: next.correction, detail: parts.joined(separator: "；"), records: records)
            corrections.append(c)
            correctionOf[k.idx] = c
        }

        // ---------- 未分析：没有请求记录的回复（fork 出来的子 agent 自己的回复，它的文件里不记 api-request） ----------
        // 计入加权合计，不归入任何类别（不算“有效”），也不进浪费占比的分母。episode 照常沿 Agent 调用往上找
        var unanalyzed = 0.0
        var unanalyzedCount = 0
        var unanalyzedByEpisode: [Int: Double] = [:]
        try db.prepare("""
            SELECT r.file_id, r.model, r.episode, r.input, r.cache_5m, r.cache_1h, r.cache_read, r.output, r.thinking
            FROM replies r JOIN files f ON f.id = r.file_id
            WHERE f.session_id = ? AND r.owned = 1 AND r.family = 'claude' AND r.no_request = 1
            """).bind(sessionId).rows { r in
            let u = TokenUsage(input: r.int(3), cacheWrite5m: r.int(4), cacheWrite1h: r.int(5), cacheRead: r.int(6),
                               output: r.int(7), thinking: r.int(8))
            let W = u.weighted(reader.weights.weights(for: r.string(1) ?? ""))
            unanalyzed += W
            unanalyzedCount += 1
            let fid = r.int(0)
            if let e = files[fid]?.isMain == true ? r.optInt(2) : fileEpisode[fid] { unanalyzedByEpisode[e, default: 0] += W }
        }

        var offRecordByEpisode: [Int: Int] = [:]
        for (rid, v) in offRecord {
            if let q = request(rid), let e = episodeOf(q) { offRecordByEpisode[e, default: 0] += v.tokens }
        }
        // 判定先排好序，下面按 episode 求和的顺序才固定。排序键都一样的（如几个子 agent 里序号相同的 API 重试），
        // 保持加进来的先后（请求按时间顺序，携带和死路探索按 ID 顺序），同一份数据每次排出来都一样
        func sortKey(_ j: WasteJudgment) -> (Int, Int, String, Int, String) {
            (j.episodeIndex ?? -1, j.requestSequence ?? 0, j.category.rawValue, j.records.last?.fileOffset ?? 0, j.detail)
        }
        judgments = judgments.enumerated().sorted { a, b in
            let x = sortKey(a.element), y = sortKey(b.element)
            return x != y ? x < y : a.offset < b.offset
        }.map(\.element)
        var episodes: [EpisodeAnalysis] = []
        for m in baseMetrics {
            let cats = episodeCategory[m.index] ?? [:]
            let waste = Self.total(cats) { $0.isWaste }
            let applied = editsApplied[m.index] ?? 0
            let retained = editsRetained[m.index] ?? 0
            let deadEnd = judgments.filter { $0.category == .deadEnd && $0.episodeIndex == m.index }.reduce(0) { $0 + $1.weighted }
            let overwritten = judgments.filter { $0.category == .overwrittenLater && $0.episodeIndex == m.index }
                .reduce(0) { $0 + $1.weighted }
            let offRec = offRecordByEpisode[m.index] ?? 0
            let notAnalyzed = unanalyzedByEpisode[m.index] ?? 0
            let analyzed = m.weighted - notAnalyzed
            episodes.append(EpisodeAnalysis(
                metrics: m, byCategory: cats, wasteWeighted: waste, wasteRatio: analyzed > 0 ? waste / analyzed : 0,
                unanalyzedWeighted: notAnalyzed,
                carryWeighted: cats[.contextCarry] ?? 0, deadEndWeighted: deadEnd, overwrittenLaterWeighted: overwritten,
                offRecordTokens: offRec,
                toolErrorRate: m.toolCalls > 0 ? Double(m.toolErrors) / Double(m.toolCalls) : nil,
                editsApplied: applied, editsRetained: retained,
                retention: applied > 0 ? Double(retained) / Double(applied) : nil,
                corrected: correctionOf[m.index] != nil, correction: correctionOf[m.index], weakSignal: weakOf[m.index],
                interrupted: (interruptedCount[m.index] ?? 0) > 0, suspicious: false, suspiciousReasons: [],
                promptOffset: rowByIdx[m.index]?.promptOffset))
        }

        // ---------- 汇总 ----------
        var counts: [WasteCategory: Int] = [:]
        for j in judgments { counts[j.category, default: 0] += 1 }
        let weighted = Self.total(byCategory) + unanalyzed
        var top: [RequestWaste] = []
        for (rid, own) in requestOwn {
            guard let q = request(rid) else { continue }
            var cats = own
            for (c, v) in requestOrigin[rid] ?? [:] { cats[c, default: 0] += v }
            let waste = Self.total(cats) { $0.isWaste }
            guard waste > 0 else { continue }
            top.append(RequestWaste(requestId: Key.string(rid), sequence: q.seq, agentId: agentOf(q.file), episodeIndex: episodeOf(q),
                                    weighted: Self.total(own), waste: waste, byCategory: cats))
        }
        top.sort { $0.waste != $1.waste ? $0.waste > $1.waste : $0.requestId < $1.requestId }

        let analysis = SessionAnalysis(
            sessionId: sessionId, weighted: weighted, byCategory: byCategory, unanalyzedWeighted: unanalyzed,
            unanalyzedReplies: unanalyzedCount, judgmentCounts: counts,
            offRecordTokens: offRecord.values.reduce(0) { $0 + $1.tokens }, episodes: episodes, judgments: judgments,
            corrections: corrections, weakSignals: weakSignals, topRequests: Array(top.prefix(3)),
            estimates: Self.accuracy(samples), baseline: nil, isRollup: false, requestParts: requestParts, wasteRequests: top)
        return (analysis, samples)
    }

    // MARK: - 编辑

    /// 按时间顺序重放这个会话的全部编辑：每一行（指纹）是谁写进去的，后来被谁改掉、覆盖或改回。
    private func analyzeEdits(_ edits: [CEdit], toolById: [Int64: CTool]) -> [Int64: EditFate] {
        let applied = edits.filter { toolById[$0.id]?.useful == true }
            .sorted { ($0.ts ?? 0, $0.file, $0.id) < ($1.ts ?? 0, $1.file, $1.id) }
        var fates: [Int64: EditFate] = [:]
        var live: [Int64: [UInt64: [Int64]]] = [:]           // 路径 → 行 → 写入这一行的编辑（栈）
        var deletedBy: [Int64: [UInt64: [Int64]]] = [:]      // 路径 → 行 → 删掉这一原有行的编辑
        var earlier: [Int64: [CEdit]] = [:]
        func multiset(_ v: [UInt64]) -> [UInt64: Int] { v.reduce(into: [:]) { $0[$1, default: 0] += 1 } }
        for e in applied {
            var fate = EditFate()
            let newMS = multiset(e.added)
            if e.kind == "write" {
                var pathLive = live[e.path] ?? [:]
                for (h, stack) in pathLive {
                    let keep = newMS[h] ?? 0
                    guard stack.count > keep else { continue }
                    for victim in stack.suffix(stack.count - keep) {
                        fates[victim]?.removedLater += 1
                        fates[victim]?.byEdits[e.id, default: 0] += 1
                    }
                    pathLive[h] = Array(stack.prefix(keep))
                }
                for (h, n) in newMS {
                    var d = deletedBy[e.path]?[h] ?? []
                    var r = n
                    while r > 0, let victim = d.popLast() {
                        fates[victim]?.restoredLater += 1
                        fates[victim]?.byEdits[e.id, default: 0] += 1
                        r -= 1
                    }
                    deletedBy[e.path, default: [:]][h] = d
                    let have = pathLive[h]?.count ?? 0
                    if n > have {
                        pathLive[h, default: []].append(contentsOf: repeatElement(e.id, count: n - have))
                        fate.contributed += n - have
                    }
                }
                live[e.path] = pathLive
            } else {
                let oldMS = multiset(e.removed)
                for (h, n) in oldMS {
                    var r = n - (newMS[h] ?? 0)
                    guard r > 0 else { continue }
                    var stack = live[e.path]?[h] ?? []
                    while r > 0, let victim = stack.popLast() {
                        fates[victim]?.removedLater += 1
                        fates[victim]?.byEdits[e.id, default: 0] += 1
                        r -= 1
                    }
                    live[e.path, default: [:]][h] = stack
                    if r > 0 {
                        fate.deleted += r
                        deletedBy[e.path, default: [:]][h, default: []].append(contentsOf: repeatElement(e.id, count: r))
                    }
                }
                for (h, n) in newMS {
                    let a = n - (oldMS[h] ?? 0)
                    guard a > 0 else { continue }
                    var d = deletedBy[e.path]?[h] ?? []
                    var r = a
                    while r > 0, let victim = d.popLast() {
                        fates[victim]?.restoredLater += 1
                        fates[victim]?.byEdits[e.id, default: 0] += 1
                        r -= 1
                    }
                    deletedBy[e.path, default: [:]][h] = d
                    live[e.path, default: [:]][h, default: []].append(contentsOf: repeatElement(e.id, count: a))
                    fate.contributed += a
                }
                // 原样改回：替换前后正好和之前某次编辑相反
                if !(e.added.isEmpty && e.removed.isEmpty) {
                    for prior in earlier[e.path] ?? [] where prior.kind != "write"
                        && multiset(prior.added) == oldMS && multiset(prior.removed) == newMS {
                        fates[prior.id]?.exactRevertBy = e.id
                    }
                }
            }
            fates[e.id] = fate
            earlier[e.path, default: []].append(e)
        }
        // “推翻它的编辑”一样多时取最早的那次。不能直接对字典取最大：打平时取哪个跟着字典的遍历顺序变，
        // 同一份数据每次运行都可能不同，判定在哪里被推翻（同一 episode / 之后被 Write 覆盖）和纠正也会跟着变（2026-10-31 改）
        func position(_ id: Int64) -> (Double, Int, Int, Int64) {
            let t = toolById[id]
            return (t?.ts ?? 0, t?.file ?? 0, t?.offset ?? 0, id)
        }
        for (id, var f) in fates {
            let frac = rules.editOverturnFraction
            f.overturned = f.exactRevertBy != nil
                || (f.contributed > 0 && Double(f.removedLater) / Double(f.contributed) >= frac)
                || (f.contributed == 0 && f.deleted > 0 && Double(f.restoredLater) / Double(f.deleted) >= frac)
            f.overturnedBy = f.exactRevertBy ?? f.byEdits.max { a, b in
                a.value != b.value ? a.value < b.value : position(a.key) > position(b.key)
            }?.key
            fates[id] = f
        }
        return fates
    }

    /// 这条请求的回复里所有生效的编辑都被推翻了（至少一处）。
    private func overturnedRequest(_ rid: Int64, toolsByRequest: [Int64: [CTool]], fates: [Int64: EditFate]) -> Bool {
        let editCalls = (toolsByRequest[rid] ?? []).filter { ["Edit", "Write", "MultiEdit", "NotebookEdit"].contains($0.name) && $0.useful }
        guard !editCalls.isEmpty else { return false }
        return editCalls.allSatisfy { fates[$0.id]?.overturned == true }
    }

    // MARK: - 缓存重建

    private func cacheRebuild(prev p: CRequest, cur r: CRequest, compacts: [Double])
        -> (tokens: Int, weighted: Double, reason: String, shapeChanged: Bool)? {
        guard let up = p.usage, let ur = r.usage else { return nil }
        let drop = up.cacheRead >= rules.cacheDropMinTokens
            && Double(ur.cacheRead) < (1 - rules.cacheDropRatio) * Double(up.cacheRead)
        guard drop || r.cacheMiss != nil else { return nil }
        let prevTotal = up.input + up.cacheRead + up.cacheWrite
        let tokens = min(max(0, prevTotal - ur.cacheRead), ur.cacheWrite)
        guard tokens > 0 else { return nil }
        let w = reader.weights.weights(for: r.model)
        let perToken = ur.cacheWrite > 0
            ? (Double(ur.cacheWrite1h) * w.cacheWrite1h + Double(ur.cacheWrite5m) * w.cacheWrite5m) / Double(ur.cacheWrite)
            : w.cacheWrite1h
        let reason: String
        if let a = p.ts, let b = r.ts, compacts.contains(where: { $0 > a && $0 <= b }) {
            reason = "compact 之后"
        } else if let a = p.ts, let b = r.ts, b - a > Double(p.ttl) {
            reason = "闲置 \(Self.duration(b - a))，超过缓存有效期 \(Self.duration(Double(p.ttl)))（规则 12）"
        } else if let m = r.cacheMiss {
            reason = m == "unavailable" ? "服务器端（unavailable，看不出原因）" : m
        } else {
            reason = "原因不明（cache_read 下降，回复里没有 cache_miss_reason）"
        }
        return (tokens, Double(tokens) * perToken, reason, p.shapeHash != r.shapeHash)
    }

    private func rebuildJudgment(_ q: CRequest, _ rb: (tokens: Int, weighted: Double, reason: String, shapeChanged: Bool, prev: CRequest),
                                 weighted: Double, ep: Int?, requestRecord: (CRequest, String) -> EvidenceRecord) -> WasteJudgment {
        let up = rb.prev.usage ?? .zero, ur = q.usage ?? .zero
        let prevTotal = up.input + up.cacheRead + up.cacheWrite
        var detail = "上一条有回复的请求 #\(rb.prev.seq) cache_read \(up.cacheRead)，本次 \(ur.cacheRead)"
        if ur.cacheRead < up.cacheRead, up.cacheRead > 0 {
            detail += "（下降 \(Int((1 - Double(ur.cacheRead) / Double(up.cacheRead)) * 100))%）"
        }
        if let m = q.cacheMiss { detail += "，回复带 cache_miss_reason: \(m)" }
        detail += "。原因：\(rb.reason)。被迫重新写入 = min(上次输入总量 \(prevTotal) − 本次 cache_read \(ur.cacheRead)，本次缓存写入 \(ur.cacheWrite)) = \(rb.tokens) token"
        if rb.shapeChanged { detail += "（附注：shapeHash 变了）" }
        let records = [requestRecord(rb.prev, "上一条有回复的请求"), requestRecord(q, "缓存重建的请求")]
        return WasteJudgment(
            category: .cacheRebuild,
            rule: "缓存重建：cache_read 比上一次请求下降超过 \(Int(rules.cacheDropRatio * 100))%，或回复带 cache_miss_reason",
            detail: detail, requestId: Key.string(q.id), requestSequence: q.seq, agentId: records[1].agentId, episodeIndex: ep,
            weighted: weighted, tokens: rb.tokens, countedInTotals: true, records: records)
    }

    // MARK: - 整条请求归入一个类别时的判定

    private func wholeRequestJudgment(
        _ category: WasteCategory, _ q: CRequest, weighted: Double, ep: Int?,
        removed: (interrupted: CRequest, next: CRequest)?, errors: [CTool]?, toolsByRequest: [Int64: [CTool]],
        redundant: [Int64: Int64], fates: [Int64: EditFate], toolById: [Int64: CTool],
        reqsByFile: [Int: [CRequest]], requestOf: (Int64?) -> CRequest?,
        scopeOf: (CTool) -> (scope: OverturnScope, laterEpisode: Int?)?,
        requestRecord: (CRequest, String) -> EvidenceRecord, toolRecord: (CTool, String) -> EvidenceRecord
    ) -> WasteJudgment {
        let tokens = q.usage?.raw ?? 0
        var j = WasteJudgment(category: category, rule: "", detail: "", requestId: Key.string(q.id), requestSequence: q.seq,
                              agentId: nil, episodeIndex: ep, weighted: weighted, tokens: tokens, countedInTotals: true,
                              records: [requestRecord(q, "计入的请求")])
        j.agentId = j.records.first?.agentId
        switch category {
        case .userInterrupt:
            j.rule = "用户中断：同一 episode 中在被中断请求之前、结果被下一次请求去掉的请求"
            if let removed {
                j.detail = "请求 #\(removed.interrupted.seq) 被中断后，下一条请求 #\(removed.next.seq) 的上下文里不再有本请求的回复（\(removed.next.messages) 条消息里找不到它的哈希），结果被去掉"
                j.records += [requestRecord(removed.interrupted, "被中断的请求"), requestRecord(removed.next, "去掉结果的下一条请求")]
            }
        case .toolError:
            j.rule = "报错重试：is_error == true 的工具调用所在请求（不含权限拒绝和带 returnCodeInterpretation 的非零退出）"
            let errs = errors ?? []
            var parts: [String] = []
            for e in errs {
                var s = "\(e.name) 调用报错"
                // 之后对同一目标的重试
                if let target = e.target, let seq = requestOf(e.requestRef)?.seq {
                    let later = toolsByRequest.values.flatMap { $0 }.filter {
                        $0.file == e.file && $0.name == e.name && $0.target == target && $0.id != e.id
                            && (requestOf($0.requestRef)?.seq ?? 0) > seq
                            && (requestOf($0.requestRef)?.seq ?? 0) <= seq + rules.retryWindowRequests
                    }.sorted { (requestOf($0.requestRef)?.seq ?? 0, $0.offset ?? 0) < (requestOf($1.requestRef)?.seq ?? 0, $1.offset ?? 0) }
                    if let r = later.first {
                        s += "；之后请求 #\(requestOf(r.requestRef)?.seq ?? 0) 对同一目标重试，\(r.isError ? "仍失败" : "成功")"
                        j.records.append(toolRecord(r, r.isError ? "对同一目标的重试（仍失败）" : "对同一目标的重试（成功）"))
                    }
                }
                parts.append(s)
                j.records.insert(toolRecord(e, "报错的调用"), at: 1)
            }
            j.detail = parts.joined(separator: "；") + "。本请求的回复里没有成功的调用"
        case .overturnedEdit:
            j.rule = "被推翻的编辑：Edit / Write 写入的内容在同一会话内又被改回或覆盖"
            var parts: [String] = []
            var scopes = Set<OverturnScope>()
            for t in (toolsByRequest[q.id] ?? []) where ["Edit", "Write", "MultiEdit", "NotebookEdit"].contains(t.name) && t.useful {
                guard let f = fates[t.id] else { continue }
                let by = f.overturnedBy.flatMap { toolById[$0] }
                var part: String
                if f.exactRevertBy != nil {
                    part = "\(t.name) 被之后的编辑原样改回"
                } else if f.contributed > 0 {
                    part = "\(t.name) 写入 \(f.contributed) 行有效内容，之后 \(f.removedLater) 行被改掉或覆盖"
                } else {
                    part = "\(t.name) 删除 \(f.deleted) 行，之后 \(f.restoredLater) 行被加回"
                }
                // 跨 episode、被整文件 Write 覆盖：后来的需求变了也会这样
                if let s = scopeOf(t) {
                    scopes.insert(s.scope)
                    if s.scope == .laterByWrite {
                        part += "；在第 \(s.laterEpisode.map(String.init) ?? "?") 个 episode 被整文件 Write 覆盖（跨 episode），可能是需求变化"
                    }
                }
                parts.append(part)
                j.records.append(toolRecord(t, "被推翻的编辑"))
                if let by { j.records.append(toolRecord(by, "推翻它的编辑")) }
            }
            j.overturnScope = scopes.count == 1 ? scopes.first : (scopes.isEmpty ? nil : .mixed)
            j.detail = parts.joined(separator: "。") + "（行指纹比对，阈值 \(Int(rules.editOverturnFraction * 100))%）"
        case .redundantRead:
            j.rule = "冗余读取：同一文件、同一范围在两次读取之间未被修改（结果哈希相同），第二次及以后的 Read"
            var parts: [String] = []
            for t in toolsByRequest[q.id] ?? [] {
                guard let prior = redundant[t.id].flatMap({ toolById[$0] }) else { continue }
                parts.append("Read 与请求 #\(requestOf(prior.requestRef)?.seq ?? 0) 的读取范围相同、结果完全相同，而且那次的结果还在上下文里")
                j.records.append(toolRecord(t, "重复的读取"))
                j.records.append(toolRecord(prior, "之前内容相同的读取"))
            }
            j.detail = parts.joined(separator: "；") + "。本请求的回复只做了重复读取"
        default:
            break
        }
        return j
    }

    // MARK: - 工具函数

    static func exploreTitle(_ kind: String?) -> String {
        switch kind {
        case "bash:search": return "搜索"
        case "bash:list": return "列目录"
        case "bash:read": return "读文件"
        default: return kind ?? ""
        }
    }

    static func duration(_ s: Double) -> String {
        if s >= 3600 { return String(format: "%.1f 小时", s / 3600) }
        if s >= 60 { return String(format: "%.0f 分钟", s / 60) }
        return String(format: "%.0f 秒", s)
    }

    private func fmt(_ x: Double) -> String { String(format: "%.0f", x) }

    /// 各类别加权之和，按类别声明的顺序加（字典的遍历顺序每个进程不同，直接 `values.reduce` 在末位会有差别）。
    static func total(_ d: [WasteCategory: Double], where include: (WasteCategory) -> Bool = { _ in true }) -> Double {
        WasteCategory.allCases.reduce(0) { include($1) ? $0 + (d[$1] ?? 0) : $0 }
    }

    static func accuracy(_ samples: [Sample]) -> EstimateAccuracy {
        func group(_ pairs: [(Double, Double)]) -> EstimateAccuracy.Group {
            var g = EstimateAccuracy.Group()
            g.samples = pairs.count
            guard !pairs.isEmpty else { return g }
            let errs = pairs.map { abs($0.0 - $0.1) / $0.1 }.sorted()
            g.medianError = errs[errs.count / 2]
            g.p90Error = errs[min(errs.count - 1, Int(Double(errs.count) * 0.9))]
            let est = pairs.reduce(0) { $0 + $1.0 }, act = pairs.reduce(0) { $0 + $1.1 }
            g.aggregateRatio = act > 0 ? est / act : nil
            return g
        }
        // 三组：不含图片和 PDF；含图片或 PDF；不含图片、PDF 块数未知（上下文里有结构版本 6 留下、没法重新解析的消息）
        let plain = samples.filter { !$0.images && $0.documents == 0 }
        let mixed = samples.filter { $0.images || ($0.documents ?? 0) > 0 }
        let unknown = samples.filter { !$0.images && $0.documents == nil }
        var a = EstimateAccuracy()
        a.pureWithoutImages = group(plain.map { ($0.pure, $0.actual) })
        a.pureWithImages = group(mixed.map { ($0.pure, $0.actual) })
        a.anchoredWithoutImages = group(plain.filter { $0.anchored != nil }.map { ($0.anchored!, $0.actual) })
        a.anchoredWithImages = group(mixed.filter { $0.anchored != nil }.map { ($0.anchored!, $0.actual) })
        a.pureUnknownDocuments = group(unknown.map { ($0.pure, $0.actual) })
        a.anchoredUnknownDocuments = group(unknown.filter { $0.anchored != nil }.map { ($0.anchored!, $0.actual) })
        return a
    }

    /// 可疑标记（开发说明第 6 节）：被纠正或被中断；浪费占比高于基准分位数；加权 token 高于分位数且产出保留率低。
    static func applyBaseline(_ a: inout SessionAnalysis, baseline: SuspicionBaseline?, rules: AnalysisRules) {
        a.baseline = baseline
        for i in a.episodes.indices {
            var e = a.episodes[i]
            let reasons = suspiciousReasons(start: e.metrics.start, corrected: e.corrected, interrupted: e.interrupted,
                                            wasteRatio: e.wasteRatio, weighted: e.metrics.weighted, retention: e.retention,
                                            baseline: baseline, rules: rules)
            e.suspiciousReasons = reasons
            e.suspicious = !reasons.isEmpty
            a.episodes[i] = e
        }
    }

    /// 一轮为什么可疑（没有原因就不可疑）。applyBaseline 和效率那一行（efficiencySummaries）共用，两边的判断逐条相同（2026-11-07）
    static func suspiciousReasons(start: EpisodeStart, corrected: Bool, interrupted: Bool, wasteRatio: Double, weighted: Double,
                                  retention: Double?, baseline: SuspicionBaseline?, rules: AnalysisRules) -> [String] {
        var reasons: [String] = []
        guard start != .preamble else { return reasons }
        if corrected { reasons.append("被纠正") }
        if interrupted { reasons.append("被中断") }
        if let b = baseline, b.episodes >= 4 {
            let threshold = max(b.wasteRatioPercentile, rules.suspiciousMinimumWasteRatio)
            if wasteRatio > threshold {
                // 百分比一位小数，和详情窗口上面写的一样（原来取整：99.6% 写成 100%，停顿点 3 的评审指出）
                reasons.append(String(format: "浪费占比 %.1f%% 高于你所有 episode 的 %.0f 分位（%.1f%%）", wasteRatio * 100,
                                      rules.suspiciousPercentile * 100, b.wasteRatioPercentile * 100))
            }
            if weighted > b.weightedPercentile, let r = retention, r < rules.lowRetention {
                reasons.append(String(format: "加权 token 高于 %.0f 分位且产出保留率 %.1f%%", rules.suspiciousPercentile * 100, r * 100))
            }
        }
        return reasons
    }

    /// 你本人所有 episode 的分位数（不含“开头”episode 和没有 token 的 episode）。
    static func baseline(from episodes: [(wasteRatio: Double, weighted: Double)], percentile: Double) -> SuspicionBaseline? {
        let list = episodes.filter { $0.weighted > 0 }
        guard !list.isEmpty else { return nil }
        func pct(_ v: [Double]) -> Double {
            let s = v.sorted()
            return s[min(s.count - 1, max(0, Int((Double(s.count - 1) * percentile).rounded())))]
        }
        return SuspicionBaseline(episodes: list.count, wasteRatioPercentile: pct(list.map(\.wasteRatio)),
                                 weightedPercentile: pct(list.map(\.weighted)))
    }
}
