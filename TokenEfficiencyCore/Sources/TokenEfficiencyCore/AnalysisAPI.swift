import Foundation

// MARK: - 浪费分析的对外接口

extension TokenEfficiencyEngine {
    /// 一个会话的浪费分析：各类别的加权 token、每个判定的依据、episode 指标、纠正和可疑标记。
    ///
    /// 结果按会话的数据版本缓存，没有新数据时直接返回。可疑标记要用你本人所有 episode 的分位数作基准，
    /// 所以第一次调用会把全部会话分析一遍（之后只重算有新数据的会话）：一个会话一次短读取（prefillAnalyses），
    /// 不长时间占着只读队列。
    public func analysis(sessionId: String) -> SessionAnalysis? {
        prefillAnalyses()
        return try? withReader { reader in
            let versions = try sessionVersions(reader)
            guard var a = try cachedAnalysis(sessionId, reader: reader, versions: versions) else { return nil }
            let b = try baseline(reader: reader, versions: versions)
            SessionClassifier.applyBaseline(&a, baseline: b, rules: configuration.analysisRules)
            return a
        }
    }

    /// 全部会话合在一起的上下文估算准确度（有回复的请求：估算值 vs usage 里的实际输入）。会把所有会话重算一遍。
    public func estimateAccuracy() -> EstimateAccuracy {
        (try? withReader { reader in
            var all: [SessionClassifier.Sample] = []
            for sid in try sessionVersions(reader).keys where try reader.rollupAnalysis(sid) == nil {
                all += try SessionClassifier(reader: reader, rules: configuration.analysisRules, sessionId: sid).runWithSamples().samples
            }
            return SessionClassifier.accuracy(all)
        }) ?? EstimateAccuracy()
    }

    /// 可疑标记的基准：你本人所有 episode 的浪费占比和加权 token 的分位数。
    public func suspicionBaseline() -> SuspicionBaseline? {
        prefillAnalyses()
        return try? withReader { reader in try baseline(reader: reader, versions: sessionVersions(reader)) }
    }

    /// 可疑的基准要全部会话每轮的（浪费占比, 加权）：缺的（第一次、版本变了）一个会话一次短读取地补上（2026-11-07）。
    /// 原来在一次读取里把全部会话分析完（真实数据第一次约 0.3 秒），这期间 App 开菜单要同步取金额，得等它（停顿点 3 的评审指出）。
    /// 补完以后，调用者自己的那次读取里 baseline 几乎不用再分析（这之间又有新数据的会话除外）。
    /// wanted 里的会话还要补效率那一行的精简记录（efficiencySummaries）。versions 不给就现取
    func prefillAnalyses(versions given: [String: String]? = nil, wanted: Set<String> = []) {
        guard let versions = given ?? (try? withReader({ try sessionVersions($0) })) else { return }
        // 先一次读取挑出要补的（缓存只在只读队列上碰），再一个会话一次短读取地补
        let stale = withReader { _ -> [String] in
            versions.keys.sorted().filter { sid in
                let v = versions[sid]
                return episodeStatCache[sid]?.version != v || (wanted.contains(sid) && efficiencyCache[sid]?.version != v)
            }
        }
        for sid in stale {
            _ = try? withReader { reader in try cachedAnalysisRefreshingRecords(sid, reader: reader, versions: versions) }
        }
    }

    /// prompt 预览：回到会话文件读出开头若干个字（粘贴的内容整段去掉，和库里存的第一条 prompt 同一个截法）。
    /// 库里不存原文；会话文件已被 Claude Code 清理时返回 nil。
    public func promptPreview(sessionId: String, episodeIndex: Int, maxCharacters: Int = 30) -> String? {
        guard let a = analysis(sessionId: sessionId),
              let e = a.episodes.first(where: { $0.metrics.index == episodeIndex }) else { return nil }
        return preview(e, path: filePath(sessionId: sessionId, agentId: nil), maxCharacters: maxCharacters)
    }

    /// 一个会话全部轮次的 prompt 预览（详情窗口的 Prompt 检查器，2026-11-07）：只分析一次、打开一次文件路径，
    /// 读不到的轮次（会话文件已被清理、没有 prompt）不在结果里
    public func promptPreviews(sessionId: String, maxCharacters: Int = 60) -> [Int: String] {
        guard let a = analysis(sessionId: sessionId) else { return [:] }
        let path = filePath(sessionId: sessionId, agentId: nil)
        var out: [Int: String] = [:]
        for e in a.episodes {
            if let text = preview(e, path: path, maxCharacters: maxCharacters) { out[e.metrics.index] = text }
        }
        return out
    }

    private func preview(_ e: EpisodeAnalysis, path: String?, maxCharacters: Int) -> String? {
        if e.metrics.start == .slashCommand { return "/" + (e.metrics.commandName ?? "") }
        guard let offset = e.promptOffset, let path, let line = RecordReader.line(path: path, offset: UInt64(offset)),
              let rec = JSONParser.parse(line), let content = rec["message"]?["content"] else { return nil }
        // 和库里存的第一条 prompt 同一个截法：粘贴的内容整段去掉，空白合成一个空格（FirstPrompt.extract）
        return FirstPrompt.extract(FileAnalyzer.texts(content), maxCharacters: maxCharacters)
    }

    /// 会话主线程里 compact 的时刻（详情窗口时间线上的竖线，2026-11-07），从早到晚
    public func compactTimes(sessionId: String) -> [Date] {
        (try? withReader { reader -> [Date] in
            var out: [Date] = []
            try reader.db.prepare("""
                SELECT c.ts FROM compacts c JOIN files f ON f.id = c.file_id
                WHERE f.session_id = ? AND f.kind = 'main' AND c.ts IS NOT NULL ORDER BY c.ts
                """).bind(sessionId).rows { r in out.append(Date(timeIntervalSince1970: r.double(0))) }
            return out
        }) ?? []
    }

    /// 工具调用的目标文件名（只给 Read / Edit / Write 这类文件工具；Bash 不返回命令原文）。
    public func toolTargetName(sessionId: String, record: EvidenceRecord) -> String? {
        guard record.kind == .toolUse, let offset = record.fileOffset,
              let path = filePath(sessionId: sessionId, agentId: record.agentId),
              let line = RecordReader.line(path: path, offset: UInt64(offset)), let rec = JSONParser.parse(line) else { return nil }
        // 判定里的 ID 是键（Key.string(Key.id(tool_use.id))），在原记录里按同样的方式比对
        for b in rec["message"]?["content"]?.array ?? [] where b["type"]?.string == "tool_use"
            && b["id"]?.string.map({ Key.string(Key.id($0)) }) == record.id {
            guard let p = b["input"]?["file_path"]?.string ?? b["input"]?["notebook_path"]?.string else { return nil }
            return (p as NSString).lastPathComponent
        }
        return nil
    }

    // MARK: 内部

    func filePath(sessionId: String, agentId: String?) -> String? {
        try? withReader { reader in
            var out: String?
            let sql = agentId == nil ? "SELECT path FROM files WHERE session_id = ? AND kind = 'main'"
                : "SELECT path FROM files WHERE session_id = ? AND agent_id = ?"
            let s = try reader.db.prepare(sql)
            if let agentId { s.bind(sessionId, agentId) } else { s.bind(sessionId) }
            try s.rows { r in out = r.string(0) }
            return out
        }
    }

    /// 每个会话的数据版本：文件偏移之和、文件数、最后修改时间、是否已转成汇总、回复归属的变化次数、进程状态（影响“进行中 / 中断”的判定）。
    /// 正在运行的会话，“进行中 / 中断”还随时间变（StatusResolver）：主线程空闲后 idleGrace 秒内、每个文件 recentWrite 秒内有没有写入。
    /// 版本里精确地带这两样（2026-11-07，history-ui 第 6 步）；原来带的是“现在是第几分钟”，正在运行的会话每分钟都算新版本、整段重新分析。
    /// now 只给测试用（默认是这个读取连接建起来的时刻，和 StatusResolver 用的同一个）
    func sessionVersions(_ reader: StoreReader, now override: Double? = nil) throws -> [String: String] {
        let now = override ?? reader.now
        var out: [String: String] = [:]
        // 每个会话里最近写过的文件（按文件判，和 StatusResolver 一样用库里记的修改时间）
        var recent: [String: [Int]] = [:]
        try reader.db.prepare("SELECT session_id, id FROM files WHERE mtime IS NOT NULL AND mtime > ? ORDER BY session_id, id")
            .bind(now - StatusResolver.recentWrite).rows { r in recent[r.string(0) ?? "", default: []].append(r.int(1)) }
        // 从会话表出发：转成汇总时会话文件已经不在的会话，files 表里没有行了，也要列出来
        try reader.db.prepare("""
            SELECT ids.sid, SUM(f.offset), COUNT(f.id), MAX(f.mtime), MAX(COALESCE(s.pruned, 0)), MAX(s.cwd),
              MAX(COALESCE(s.owner_gen, 0))
            FROM (SELECT session_id AS sid FROM sessions UNION SELECT session_id FROM files) ids
            LEFT JOIN files f ON f.session_id = ids.sid
            LEFT JOIN sessions s ON s.session_id = ids.sid
            GROUP BY ids.sid
            """).rows { r in
            let sid = r.string(0) ?? ""
            if let cwd = r.string(5), reader.excludedCwdPrefixes.contains(where: { cwd.hasPrefix($0) }) { return }
            let live = reader.live[sid].map { s -> String in
                let busy = s.isBusy.map { $0 ? "b" : "i" } ?? "?"
                let u = s.statusUpdatedAt?.timeIntervalSince1970
                let fresh = s.isBusy == false && u.map { now - $0 < StatusResolver.idleGrace } == true
                let files = (recent[sid] ?? []).map(String.init).joined(separator: ",")
                return "\(busy)\(Int(u ?? 0))-\(fresh ? "f" : "s")-\(files)"
            } ?? "-"
            out[sid] = "\(r.int(1))|\(r.int(2))|\(r.optDouble(3) ?? 0)|\(r.int(4))|\(r.int(6))|\(live)"
        }
        return out
    }

    func cachedAnalysis(_ sid: String, reader: StoreReader, versions: [String: String]) throws -> SessionAnalysis? {
        guard let version = versions[sid] else { return nil }
        if let c = analysisCache[sid], c.version == version {
            // 命中也挪到最后：真的“最近用过的留着”（原来命中不挪，会话多于 8 个时轮着被挤掉、整段重新分析）
            analysisOrder.removeAll { $0 == sid }
            analysisOrder.append(sid)
            return c.analysis
        }
        let a: SessionAnalysis
        if let rollup = try reader.rollupAnalysis(sid) {
            a = rollup
        } else {
            a = try SessionClassifier(reader: reader, rules: configuration.analysisRules, sessionId: sid).run()
        }
        analysisCache[sid] = (version, a)
        analysisOrder.removeAll { $0 == sid }
        analysisOrder.append(sid)
        while analysisOrder.count > 8 { analysisCache[analysisOrder.removeFirst()] = nil }
        episodeStatCache[sid] = (version, a.episodes.filter { $0.metrics.start != .preamble }
            .map { (wasteRatio: $0.wasteRatio, weighted: $0.metrics.weighted) })
        efficiencyCache[sid] = (version, a.episodes.map(EpisodeEfficiency.init), Self.unattributed(a))
        return a
    }

    func baseline(reader: StoreReader, versions: [String: String]) throws -> SuspicionBaseline? {
        var all: [(wasteRatio: Double, weighted: Double)] = []
        for (sid, v) in versions {
            if let c = episodeStatCache[sid], c.version == v { all += c.stats; continue }
            _ = try cachedAnalysis(sid, reader: reader, versions: versions)
            all += episodeStatCache[sid]?.stats ?? []
        }
        return SessionClassifier.baseline(from: all, percentile: configuration.analysisRules.suspiciousPercentile)
    }
}

/// 回到会话文件读一条记录（给预览和依据用；库里不存原文）。
enum RecordReader {
    static func line(path: String, offset: UInt64, maxBytes: Int = 32 << 20) -> [UInt8]? {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var out: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 1 << 16)
        var pos = off_t(offset)
        while out.count < maxBytes {
            let n = chunk.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, pos) }
            guard n > 0 else { break }
            if let nl = chunk[0..<n].firstIndex(of: 0x0A) {
                out.append(contentsOf: chunk[0..<nl])
                return out
            }
            out.append(contentsOf: chunk[0..<n])
            pos += off_t(n)
        }
        return out.isEmpty ? nil : out
    }
}
