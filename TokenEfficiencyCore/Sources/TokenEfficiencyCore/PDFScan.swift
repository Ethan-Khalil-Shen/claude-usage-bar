import Darwin
import Foundation

// MARK: - PDF 扫描：补上结构版本 6 留下的旧行的 PDF 块数（2026-10-30 起）

/// PDF 扫描的累计结果。一次扫描可能分几次跑完（中途停下或退出 App，下次接着扫），数字是几次加起来的。
public struct PDFScanReport: Sendable, Codable, Equatable {
    /// 第一次开始扫描时待扫描的文件数（结构版本 6 留下的）。
    public var pendingFilesAtStart = 0
    /// 处理过的会话：有 PDF、重新解析的；没有 PDF、把旧行补成 0 的；已转成汇总的（记为未知）。
    public var sessions = 0
    public var sessionsReparsed = 0
    public var sessionsWithoutDocuments = 0
    public var sessionsPruned = 0
    /// 有文件已经被 Claude Code 删掉的会话数，和这些文件的数目（PDF 块数记为未知，不是 0）。
    public var sessionsWithMissingFiles = 0
    public var filesMissing = 0
    /// 为了找 PDF 读过的文件数和字节数；含 PDF 的文件数；重新解析的文件数和字节数。
    public var filesRead = 0
    public var bytesRead: UInt64 = 0
    public var filesWithDocuments = 0
    public var filesReparsed = 0
    public var bytesReparsed: UInt64 = 0
    /// 出错没扫成的会话次数（留着待扫描，下次再试）。
    public var errors = 0
    /// 扫过之后又重新扫的文件数：扫过的文件里还有块数未知的请求（见 `startPDFScan`）。2026-10-31 加的，之前存下的记录里没有，为 nil。
    public var filesRescanned: Int?
    /// 扫描本身花的时间：每个会话的处理时间之和（含解析时的暂停，不含两个会话之间的暂停），和扫描所在线程的 CPU 时间。
    public var wallSeconds = 0.0
    public var cpuSeconds = 0.0
    /// 跑了几次（中途停下又接着扫，会大于 1）。
    public var runs = 0
    public var startedAt: Double?
    public var finishedAt: Double?
    public var isFinished = false

    public init() {}
}

extension TokenEfficiencyEngine {
    /// 还有没扫完的文件吗（从结构版本 6 迁移过来、还没扫完）。
    public var pdfScanPending: Bool {
        (try? withReader { reader -> Bool in
            var pending = false
            try reader.db.prepare("SELECT 1 FROM meta WHERE key = 'pdf_scan_pending'").rows { _ in pending = true }
            return pending
        }) ?? false
    }

    /// 上一次（或正在进行的）扫描的累计结果；没扫过时为 nil。
    public func pdfScanReport() -> PDFScanReport? {
        try? withReader { reader -> PDFScanReport? in
            var text: String?
            try reader.db.prepare("SELECT value FROM meta WHERE key = 'pdf_scan_report'").rows { r in text = r.string(0) }
            return text.flatMap { try? JSONDecoder().decode(PDFScanReport.self, from: Data($0.utf8)) }
        }
    }

    /// 补上结构版本 6 留下的旧行的 PDF 块数（迁移时这些行记成了未知）。回填结束后自动开始（`autoStartPDFScan`）。
    /// - 后台低优先级：一个会话一个任务，放在读取队列上（和回填、刷新排队，不会同时写库），优先级和回填一样（默认 background）；
    ///   读过内容的会话之后暂停 `pauseBetweenFiles`，重新解析时按回填的节奏暂停。
    /// - 按会话判断：会话里还在的文件只要有一个含 PDF，就把这个会话还在的文件全部从头重新解析（fork 出来的子 agent 继承父会话的
    ///   上下文，PDF 块数要一起算对）；没有 PDF 的，把旧行补成 0。已经被删掉的文件没法重新解析，PDF 块数留着未知（NULL），
    ///   `files.pdf_scan` 记为 -1。有文件已删、还在的文件又继承过别的文件的消息时，也重新解析（继承来的块数可能未知）。
    /// - 可以中断：`stopPDFScan()`，或者退出 App。进度按文件记在 `files.pdf_scan`，下次从没扫完的会话接着扫。
    /// - 扫完删掉 meta 里的 `pdf_scan_pending`；累计的耗时和 CPU 记在 `pdf_scan_report`（`pdfScanReport()`）。
    public func startPDFScan(progress: ((PDFScanReport) -> Void)? = nil, completion: ((PDFScanReport) -> Void)? = nil) {
        lock.lock()
        if let completion { pdfScanWaiters.append(completion) }
        if pdfScanRunning { lock.unlock(); return }      // 已经在扫：这一轮结束时一起通知
        pdfScanRunning = true
        pdfScanStopRequested = false
        lock.unlock()
        let qos = configuration.backfillQoS
        ingestQueue.async(qos: DispatchQoS(qosClass: qos, relativePriority: 0)) { [self] in
            markStaleUnknownFiles()
            guard metaExists("pdf_scan_pending") else { finishPDFScan(); return }
            let sessions = (try? pdfScanSessions()) ?? []
            var report = loadPDFScanReport() ?? PDFScanReport()
            if report.startedAt == nil {
                report.startedAt = Date().timeIntervalSince1970
                try? writeDB.prepare("SELECT COUNT(*) FROM files WHERE pdf_scan IS NULL").rows { r in
                    report.pendingFilesAtStart = r.int(0)
                }
            }
            report.runs += 1
            savePDFScanReport(report)
            pdfScanStep(sessions, 0, progress)
        }
    }

    /// 扫完当前这个会话就停下（没扫的留着，下次 `startPDFScan` 接着扫）。
    public func stopPDFScan() {
        lock.lock()
        if pdfScanRunning { pdfScanStopRequested = true }
        lock.unlock()
    }

    /// 同步版（命令行工具和测试用）：扫完（或被 `stopPDFScan` 停下）再返回。
    @discardableResult
    public func pdfScanSync(progress: ((PDFScanReport) -> Void)? = nil) -> PDFScanReport {
        let sem = DispatchSemaphore(value: 0)
        var result = PDFScanReport()
        startPDFScan(progress: progress) { r in
            result = r
            sem.signal()
        }
        sem.wait()
        return result
    }

    // MARK: 内部（只在 ingestQueue 上）

    private func pdfScanStep(_ sessions: [String], _ i: Int, _ progress: ((PDFScanReport) -> Void)?) {
        let qos = configuration.backfillQoS
        ingestQueue.async(qos: DispatchQoS(qosClass: qos, relativePriority: 0)) { [self] in
            lock.lock()
            let stop = pdfScanStopRequested
            lock.unlock()
            guard i < sessions.count, !stop else { finishPDFScan(); return }
            var report = loadPDFScanReport() ?? PDFScanReport()
            var changes = ChangeSet()
            let cpu0 = Self.threadCPUSeconds(), wall0 = Date()
            var readFiles = false
            do {
                readFiles = try scanSession(sessions[i], report: &report, changes: &changes)
            } catch {
                report.errors += 1      // 这个会话这次没扫成：留着待扫描，下次再试，不影响别的会话
            }
            report.cpuSeconds += Self.threadCPUSeconds() - cpu0
            report.wallSeconds += Date().timeIntervalSince(wall0)
            savePDFScanReport(report)
            notify(changes)
            progress?(report)
            let pause = configuration.pauseBetweenFiles
            if pause > 0 && readFiles {
                DispatchQueue.global(qos: qos).asyncAfter(deadline: .now() + pause) { self.pdfScanStep(sessions, i + 1, progress) }
            } else {
                pdfScanStep(sessions, i + 1, progress)
            }
        }
    }

    private func finishPDFScan() {
        var report = loadPDFScanReport() ?? PDFScanReport()
        var remaining = 0
        try? writeDB.prepare("SELECT COUNT(*) FROM files WHERE pdf_scan IS NULL").rows { r in remaining = r.int(0) }
        if remaining == 0 {
            if metaExists("pdf_scan_pending") {
                try? writeDB.exec("DELETE FROM meta WHERE key = 'pdf_scan_pending'")
                report.finishedAt = Date().timeIntervalSince1970
            }
            report.isFinished = true
            if report.startedAt != nil { savePDFScanReport(report) }
        }
        lock.lock()
        pdfScanRunning = false
        pdfScanStopRequested = false
        let waiters = pdfScanWaiters
        pdfScanWaiters.removeAll()
        lock.unlock()
        for w in waiters { w(report) }
    }

    /// 已经扫过的文件里还有块数未知的行：重新标为待扫描，交给这一轮扫描处理（没有 PDF 的补成 0，有的重新解析）。
    /// 2026-10-31 装好后发现：补 0 时没有丢掉内存里的解析器，正在写的会话之后的新请求被记成了未知，这些靠它补上。
    /// 会话里有已删文件或还没扫的文件时不算：前者的未知是真的未知，后者这一轮本来就会扫。
    private func markStaleUnknownFiles() {
        var ids: [Int64] = []
        try? writeDB.prepare("""
            SELECT f.id FROM files f
            WHERE f.pdf_scan IN (0, 1)
              AND (EXISTS (SELECT 1 FROM requests q WHERE q.file_id = f.id AND q.documents IS NULL)
                   OR EXISTS (SELECT 1 FROM messages m WHERE m.file_id = f.id AND m.documents IS NULL))
              AND NOT EXISTS (SELECT 1 FROM files g WHERE g.session_id = f.session_id AND (g.pdf_scan = -1 OR g.pdf_scan IS NULL))
            """).rows { r in ids.append(Int64(r.int(0))) }
        guard !ids.isEmpty else { return }
        do {
            try writeDB.transaction {
                try writeDB.exec("UPDATE files SET pdf_scan = NULL WHERE id IN (\(ids.map(String.init).joined(separator: ",")))")
                try writeDB.exec("INSERT OR REPLACE INTO meta(key, value) VALUES ('pdf_scan_pending', '1')")
            }
        } catch { return }
        var report = loadPDFScanReport() ?? PDFScanReport()
        report.filesRescanned = (report.filesRescanned ?? 0) + ids.count
        report.isFinished = false
        savePDFScanReport(report)
    }

    /// 还有待扫描文件的会话，最近活动的在前。
    private func pdfScanSessions() throws -> [String] {
        var out: [String] = []
        try writeDB.prepare("""
            SELECT f.session_id FROM files f LEFT JOIN sessions s ON s.session_id = f.session_id
            WHERE f.pdf_scan IS NULL GROUP BY f.session_id ORDER BY MAX(COALESCE(s.last_ts, 0)) DESC, f.session_id
            """).rows { r in if let s = r.string(0) { out.append(s) } }
        return out
    }

    private struct ScanRow {
        let id: Int64
        let path: String
        let kind: TranscriptFile.Kind
        let agentId: String?
        let projectDir: String
        let pending: Bool
    }

    /// 处理一个会话。返回是否读过文件（之后要不要暂停）。
    private func scanSession(_ sid: String, report: inout PDFScanReport, changes: inout ChangeSet) throws -> Bool {
        var rows: [ScanRow] = []
        try writeDB.prepare("SELECT id, path, kind, agent_id, project_dir, pdf_scan IS NULL FROM files WHERE session_id = ?")
            .bind(sid).rows { r in
                rows.append(ScanRow(id: Int64(r.int(0)), path: r.string(1) ?? "", kind: r.string(2) == "subagent" ? .subagent : .main,
                                    agentId: r.string(3), projectDir: r.string(4) ?? "", pending: r.int(5) == 1))
            }
        report.sessions += 1
        var pruned = false
        try writeDB.prepare("SELECT pruned FROM sessions WHERE session_id = ?").bind(sid).rows { r in pruned = r.int(0) == 1 }
        if pruned {
            // 已转成汇总：明细已经删了，汇总是按没有 PDF 块数的数据算的，记为未知
            try writeDB.prepare("UPDATE files SET pdf_scan = -1 WHERE session_id = ? AND pdf_scan IS NULL").bind(sid).run()
            report.sessionsPruned += 1
            changes.sessionIds.insert(sid)
            return false
        }
        var existing: [(row: ScanRow, file: TranscriptFile, stat: FileStatInfo)] = []
        var missing: [ScanRow] = []
        for r in rows {
            if let st = statFile(r.path) { existing.append((r, transcriptFile(r, sessionId: sid), st)) } else { missing.append(r) }
        }
        var withDocuments = Set<Int64>()
        for e in existing {
            let (found, bytes) = try Self.scanForDocuments(path: e.row.path, size: e.stat.size)
            report.filesRead += 1
            report.bytesRead += bytes
            if found { withDocuments.insert(e.row.id) }
        }
        report.filesWithDocuments += withDocuments.count
        let ids = existing.map { String($0.row.id) }.joined(separator: ",")
        var inherits = false
        if !missing.isEmpty && !existing.isEmpty {
            try writeDB.prepare("SELECT 1 FROM messages WHERE file_id IN (\(ids)) AND source = 'inherited' LIMIT 1")
                .rows { _ in inherits = true }
        }
        let reparse = !withDocuments.isEmpty || inherits
        let before = changes.bytesRead
        // 这个会话的改动全部放在一个事务里：查询的一方（App 取金额、面板）要么看到原来的，要么看到扫完的，
        // 不会看到重置之后、重新解析完之前的样子。解析时每一段的事务成了嵌套的保存点
        do {
            try writeDB.transaction {
                if reparse {
                    // 从头重新解析这个会话还在的文件：主文件在前，子 agent 按创建时间（和回填同一个顺序）
                    for e in existing {
                        try writer.resetFile(e.row.id, kind: e.row.kind, sessionId: sid)
                        dropAnalyzer(e.row.path)
                        if var k = knownFiles?[e.row.path] {
                            k.offset = 0
                            k.inode = 0
                            knownFiles?[e.row.path] = k
                        }
                    }
                    for (f, _) in Self.backfillOrder(existing.map { ($0.file, $0.stat) }) {
                        try processFile(f, changes: &changes, pacing: true)
                    }
                    let docIds = withDocuments.map(String.init).joined(separator: ",")
                    try writeDB.exec("""
                        UPDATE files SET pdf_scan = CASE WHEN id IN (\(docIds.isEmpty ? "NULL" : docIds)) THEN 1 ELSE 0 END
                        WHERE id IN (\(ids))
                        """)
                    changes.sessionIds.formUnion(try writer.resolveForeignReplies())
                } else if !existing.isEmpty {
                    // 没有 PDF：还在的文件的旧行补成 0（工具调用只补有结果的）
                    try writeDB.exec("""
                        UPDATE messages SET documents = 0 WHERE file_id IN (\(ids)) AND documents IS NULL;
                        UPDATE requests SET documents = 0 WHERE file_id IN (\(ids)) AND documents IS NULL;
                        UPDATE tool_calls SET result_documents = 0
                          WHERE file_id IN (\(ids)) AND result_documents IS NULL AND result_chars IS NOT NULL;
                        UPDATE files SET pdf_scan = 0 WHERE id IN (\(ids));
                        """)
                    // 内存里留着的解析器（正在写的会话）载入的还是补 0 之前的“未知”，不丢掉的话，之后的新请求会跟着记成未知
                    // （2026-10-31 装好后发现）。丢掉以后，下次读到新内容时从库里重新载入
                    for e in existing { dropAnalyzer(e.row.path) }
                }
                for m in missing where m.pending {
                    try writeDB.prepare("UPDATE files SET pdf_scan = -1 WHERE id = ?").bind(m.id).run()
                }
                // 分析结果按数据版本缓存（含 owner_gen）：块数变了，让这个会话重新分析
                try writeDB.prepare("UPDATE sessions SET owner_gen = owner_gen + 1 WHERE session_id = ?").bind(sid).run()
            }
        } catch {
            // 回滚了：内存里的解析器和文件偏移可能已经是重新解析后的，丢掉，下次从库里重新载入
            for e in existing { dropAnalyzer(e.row.path) }
            knownFiles = nil
            throw error
        }
        if reparse {
            report.sessionsReparsed += 1
            report.filesReparsed += existing.count
            report.bytesReparsed += changes.bytesRead - before
        } else if !existing.isEmpty {
            report.sessionsWithoutDocuments += 1
        }
        if !missing.isEmpty {
            report.sessionsWithMissingFiles += 1
            report.filesMissing += missing.filter(\.pending).count
        }
        changes.sessionIds.insert(sid)
        return !existing.isEmpty
    }

    private func transcriptFile(_ r: ScanRow, sessionId: String) -> TranscriptFile {
        var meta: String?
        if r.kind == .subagent, r.path.hasSuffix(".jsonl") {
            let m = String(r.path.dropLast(6)) + ".meta.json"
            if FileManager.default.fileExists(atPath: m) { meta = m }
        }
        return TranscriptFile(path: r.path, kind: r.kind, sessionId: sessionId, agentId: r.agentId, projectDir: r.projectDir,
                              metaPath: meta)
    }

    private func metaExists(_ key: String) -> Bool {
        var found = false
        try? writeDB.prepare("SELECT 1 FROM meta WHERE key = ?").bind(key).rows { _ in found = true }
        return found
    }

    private func loadPDFScanReport() -> PDFScanReport? {
        var text: String?
        try? writeDB.prepare("SELECT value FROM meta WHERE key = 'pdf_scan_report'").rows { r in text = r.string(0) }
        return text.flatMap { try? JSONDecoder().decode(PDFScanReport.self, from: Data($0.utf8)) }
    }

    private func savePDFScanReport(_ r: PDFScanReport) {
        guard let data = try? JSONEncoder().encode(r) else { return }
        try? writeDB.prepare("INSERT OR REPLACE INTO meta(key, value) VALUES ('pdf_scan_report', ?)")
            .bind(String(decoding: data, as: UTF8.self)).run()
    }

    static func threadCPUSeconds() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }

    // MARK: 找 PDF

    private struct StopReading: Error {}

    /// 文件里有没有 PDF 块（base64 数据里图片以外的类型）。先在原始字节里找 `"media_type":"` 后面不是 `image/` 的行，
    /// 找到了再解析这一行，用和解析时同一套规则（`CanonicalWriter`）数一遍（正文里提到的 media_type 是转义过的，不会命中）。
    /// 找到第一个就停。返回是否找到、读到了哪里（字节数）。
    static func scanForDocuments(path: String, size: UInt64) throws -> (found: Bool, bytes: UInt64) {
        var lastEnd: UInt64 = 0
        do {
            let res = try LineReader.read(path: path, from: 0, fileSize: size) { line, _, end in
                lastEnd = end
                guard mayContainDocument(line), let v = JSONParser.parse(line) else { return }
                var w = CanonicalWriter(hash: false)
                w.write(v)
                if w.documents > 0 { throw StopReading() }
            }
            return (false, res.endOffset)
        } catch is StopReading {
            return (true, lastEnd)
        }
    }

    private static let mediaTypeKey: [UInt8] = Array("\"media_type\":\"".utf8)
    private static let imagePrefix: [UInt8] = Array("image/".utf8)

    /// 这一行里有没有 `"media_type":"…"`，值不是 `image/` 开头、也不是空串（空串按图片算，和 `CanonicalWriter` 一致）。
    static func mayContainDocument(_ line: [UInt8]) -> Bool {
        line.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            let n = raw.count
            var i = 0
            while i < n {
                let hit = mediaTypeKey.withUnsafeBytes { k in memmem(base + i, n - i, k.baseAddress!, k.count) }
                guard let hit else { return false }
                let j = base.distance(to: UnsafeRawPointer(hit)) + mediaTypeKey.count
                guard j < n else { return false }
                if raw[j] != 0x22 {
                    let isImage = j + imagePrefix.count <= n
                        && imagePrefix.withUnsafeBytes { memcmp(base + j, $0.baseAddress!, $0.count) } == 0
                    if !isImage { return true }
                }
                i = j
            }
            return false
        }
    }
}
