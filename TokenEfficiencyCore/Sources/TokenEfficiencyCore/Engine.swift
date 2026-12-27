import Foundation

/// Token 效率分析的核心引擎：读 Claude Code 的会话记录，增量解析，结果存进 SQLite，对外提供查询和订阅。
///
/// - 解析和写库都在一个串行队列上；查询用另一个只读连接，任何线程都可以调用。
/// - 引擎自己不开定时器：宿主在已有的时机调用 `refresh()`，首次启动时调用一次 `startBackfill()`。
public final class TokenEfficiencyEngine: @unchecked Sendable {

    /// 这一版引擎用的库结构版本（宿主记缓存时用：版本变了，按旧库算出的东西就作废）
    public static let schemaVersion = Schema.version

    public struct Configuration: Sendable {
        /// 会话记录的根目录，默认 `~/.claude/projects`（设置了 `CLAUDE_CONFIG_DIR` 时还包括它下面的 `projects`）。
        public var projectRoots: [URL]
        /// 统计结果存放的 SQLite 文件。
        public var databaseURL: URL
        /// Claude Code 的进程登记目录，用来判断会话是否还在运行。
        public var sessionsDirectory: URL
        public var weights: WeightTable
        /// 首次回填的优先级，默认 `.background`（能效核）。
        public var backfillQoS: DispatchQoS.QoSClass
        /// 回填时每处理完一个文件、或每处理这么多字节，暂停一下。
        public var pauseBetweenFiles: TimeInterval
        public var pauseEveryBytes: UInt64
        /// 每处理这么多字节提交一次事务（结果和偏移一起提交）。
        public var commitEveryBytes: UInt64
        /// 刷新时，第一次见到、比这个大的文件交给后台回填，不在刷新里解析。
        public var refreshInlineLimit: UInt64
        /// 读文件时不进系统页缓存（测量冷启动时用）。
        public var bypassPageCache: Bool
        /// 宿主提供“正在运行的会话 ID”；为 nil 时读 `sessionsDirectory`。
        public var liveSessions: (@Sendable () -> Set<String>)?
        /// 宿主提供正在运行的会话及其状态（busy / idle）；优先于 `liveSessions`。
        public var liveSessionStates: (@Sendable () -> [String: LiveSessionState])?
        /// 这些目录下的会话不出现在查询结果里（如手动评审用的临时目录）。
        public var excludedCwdPrefixes: [String]
        /// 找会话文件时跳过名字以这些开头的项目目录（2026-11-07，history-ui 第 7 步：宿主生成摘要的临时目录，
        /// 万一留下了会话记录也不计；会话统计和计费都在找文件这一层排除）。项目目录名是 cwd 编码以后的
        /// （`projectDirectoryName(forPath:)`）。默认空的：什么都不跳过
        public var excludedProjectDirectoryPrefixes: [String] = []
        /// 浪费分类、纠正检测和可疑标记的阈值。
        public var analysisRules: AnalysisRules = .standard
        /// 请求级明细保留的天数：会话最后一次活动超过这么多天，只保留会话级和 episode 级汇总。nil 表示不删。
        public var detailRetentionDays: Int? = 90
        /// 回填结束后自动开始 PDF 扫描（只有从结构版本 6 迁移过来的库才有要扫的，见 `startPDFScan`）。
        public var autoStartPDFScan = true
        /// 回填结束后自动补结构版本 7 留下的旧行的文件名和第一条 prompt（History.swift）。测试里可以关掉，手动调。
        public var autoStartHistoryBackfill = true

        public static func standard() -> Configuration {
            let home = FileManager.default.homeDirectoryForCurrentUser
            var roots: [URL] = []
            if let custom = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !custom.isEmpty {
                for part in custom.split(separator: ",") {
                    roots.append(URL(fileURLWithPath: String(part)).appendingPathComponent("projects"))
                }
            }
            roots.append(home.appendingPathComponent(".claude/projects"))
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? home.appendingPathComponent("Library/Application Support")
            return Configuration(
                projectRoots: roots,
                databaseURL: support.appendingPathComponent("TokenEfficiencyCore/efficiency.sqlite"),
                sessionsDirectory: home.appendingPathComponent(".claude/sessions"),
                weights: .standard, backfillQoS: .background, pauseBetweenFiles: 0.05, pauseEveryBytes: 32 << 20,
                commitEveryBytes: 8 << 20, refreshInlineLimit: 1 << 20, bypassPageCache: false, liveSessions: nil,
                liveSessionStates: nil, excludedCwdPrefixes: [])
        }
    }

    public let configuration: Configuration
    let ingestQueue = DispatchQueue(label: "TokenEfficiencyCore.ingest")
    private let queryQueue = DispatchQueue(label: "TokenEfficiencyCore.query")
    let writeDB: SQLiteDB
    let writer: StoreWriter
    private var readDB: SQLiteDB?
    var analyzers: [String: FileAnalyzer] = [:]
    var analyzerOrder: [String] = []
    /// 浪费分析的缓存（只在查询队列上用）：会话 → (数据版本, 结果)。
    var analysisCache: [String: (version: String, analysis: SessionAnalysis)] = [:]
    /// 效率那一行和 ④ 用的每轮精简记录（2026-11-07）：按会话的分析版本缓存，不限个数（每轮十几个数，外加按类别的字典，
    /// 2026-11-08 起）
    /// unattributed：没归到任何一轮的加权（子 agent 的文件找不到父调用时；跨会话模式单列，2026-11-08）
    var efficiencyCache: [String: (version: String, records: [EpisodeEfficiency], unattributed: Double)] = [:]
    var analysisOrder: [String] = []
    /// 每个会话 episode 的（浪费占比, 加权 token），算可疑标记的基准用。
    var episodeStatCache: [String: (version: String, stats: [(wasteRatio: Double, weighted: Double)])] = [:]
    /// 已知文件的 inode、大小和偏移（只在 ingestQueue 上用）。空闲时刷新只比对这些，不碰数据库。
    var knownFiles: [String: FileRow]?
    /// 会话 → 它所在项目目录的完整路径（按会话刷新用，只在 ingestQueue 上用）。没见过的会话按需去找，找到后记住；
    /// 全量刷新不碰它，所以全量刷新的开销和没有这个功能时一样。
    var sessionProjects: [String: String] = [:]
    var lastPruneCheck: Double?
    private var backfillRunning = false
    private var backfillWaiters: [(BackfillProgress) -> Void] = []
    /// PDF 扫描（PDFScan.swift）：是否在跑、要不要停下、等它结束的回调。都在 `lock` 下读写。
    var pdfScanRunning = false
    var pdfScanStopRequested = false
    var pdfScanWaiters: [(PDFScanReport) -> Void] = []
    /// 补文件名和第一条 prompt（History.swift）：是否在跑、要不要停下、等它结束的回调。都在 `lock` 下读写。
    var historyBackfillRunning = false
    var historyBackfillStopRequested = false
    var historyBackfillWaiters: [(HistoryBackfillReport) -> Void] = []
    let lock = NSLock()
    private var subscribers: [UUID: (queue: DispatchQueue, handler: (ChangeSet) -> Void)] = [:]
    private var changeCounter = 0
    /// 最近的变化通知：第几次、哪些会话（nil = 没说是哪些）。宿主按它只重取有变化的会话（changedSessions，2026-11-08）
    private var changeLog: [(counter: Int, sessions: Set<String>?)] = []
    static let changeLogLimit = 256

    public init(configuration: Configuration = .standard()) throws {
        self.configuration = configuration
        try FileManager.default.createDirectory(at: configuration.databaseURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        writeDB = try SQLiteDB(path: configuration.databaseURL.path)
        writer = try StoreWriter(db: writeDB)
    }

    // MARK: - 读取

    /// 首次回填：在后台低优先级逐个文件处理（按修改时间从新到旧），读了新内容的文件之后暂停一下，不和前台抢 CPU。
    /// 可以在任何时候调用；已经处理到最新的文件直接跳过，也不暂停（平常启动时的补读因此只要一两秒）。
    public func startBackfill(progress: ((BackfillProgress) -> Void)? = nil,
                              completion: ((BackfillProgress) -> Void)? = nil) {
        lock.lock()
        if let completion { backfillWaiters.append(completion) }
        if backfillRunning { lock.unlock(); return }      // 已经在回填：这一轮结束时一起通知
        backfillRunning = true
        lock.unlock()
        let files = Self.backfillOrder(Discovery.scan(roots: configuration.projectRoots,
                                                      excluding: configuration.excludedProjectDirectoryPrefixes)
            .compactMap { f in statFile(f.path).map { (f, $0) } })
        let total = files.reduce(UInt64(0)) { $0 + $1.1.size }
        let started = Date()
        var done = 0
        var bytes: UInt64 = 0
        let qos = configuration.backfillQoS
        func step(_ i: Int) {
            guard i < files.count else {
                // 回填结束：核对 requestRef 不在本文件的回复归谁，到期的会话转成汇总，再通知等待的人
                ingestQueue.async(qos: DispatchQoS(qosClass: qos, relativePriority: 0)) { [self] in
                    resolveForeignReplies()
                    autoPruneIfDue()
                    lock.lock()
                    backfillRunning = false
                    let waiters = backfillWaiters
                    backfillWaiters.removeAll()
                    lock.unlock()
                    let p = BackfillProgress(filesDone: done, filesTotal: files.count, bytesDone: bytes, bytesTotal: total,
                                             elapsed: Date().timeIntervalSince(started), isFinished: true)
                    for w in waiters { w(p) }
                    // 从结构版本 6 迁移过来的库：回填完再补 PDF 块数（没有要扫的就直接结束）
                    if configuration.autoStartPDFScan { startPDFScan() }
                    // 从结构版本 7 迁移过来的库：补改过的文件名和第一条 prompt 的开头（没有要补的就直接结束）
                    if configuration.autoStartHistoryBackfill { startHistoryBackfill() }
                }
                return
            }
            ingestQueue.async(qos: DispatchQoS(qosClass: qos, relativePriority: 0)) { [self] in
                var changes = ChangeSet()
                var readNew = true
                do { readNew = try processFile(files[i].0, changes: &changes, pacing: true) } catch {
                    dropAnalyzer(files[i].0.path)
                    // 解析中途出错：之前可能已经提交了改动（撤掉汇总、文件换了先清空），通知里也要有这个会话，宿主才会重取它（2026-11-08）
                    changes.sessionIds.insert(files[i].0.sessionId)
                }
                done += 1
                bytes += files[i].1.size
                notify(changes)
                progress?(BackfillProgress(filesDone: done, filesTotal: files.count, bytesDone: bytes, bytesTotal: total,
                                           elapsed: Date().timeIntervalSince(started), isFinished: false))
                let pause = configuration.pauseBetweenFiles
                if pause > 0 && readNew {
                    DispatchQueue.global(qos: qos).asyncAfter(deadline: .now() + pause) { step(i + 1) }
                } else {
                    step(i + 1)
                }
            }
        }
        step(0)
    }

    /// 会话按最近活动从新到旧；同一会话里先主文件，再按创建时间处理子 agent（fork 引用的消息在更早的文件里）。
    static func backfillOrder(_ files: [(TranscriptFile, FileStatInfo)]) -> [(TranscriptFile, FileStatInfo)] {
        let bySession = Dictionary(grouping: files) { $0.0.sessionId }
        let sessionOrder = bySession.keys.sorted { a, b in
            (bySession[a]!.map(\.1.mtime).max() ?? 0) > (bySession[b]!.map(\.1.mtime).max() ?? 0)
        }
        return sessionOrder.flatMap { sid in
            bySession[sid]!.sorted { x, y in
                if (x.0.kind == .main) != (y.0.kind == .main) { return x.0.kind == .main }
                return birthTime(x.0.path) < birthTime(y.0.path)
            }
        }
    }

    static func birthTime(_ path: String) -> Double {
        var st = stat()
        guard stat(path, &st) == 0 else { return 0 }
        return Double(st.st_birthtimespec.tv_sec) + Double(st.st_birthtimespec.tv_nsec) / 1e9
    }

    /// 同步版回填（命令行工具和测试用）：在后台优先级的线程上跑完再返回。
    @discardableResult
    public func backfillSync(progress: ((BackfillProgress) -> Void)? = nil) -> BackfillProgress {
        let sem = DispatchSemaphore(value: 0)
        var result = BackfillProgress(filesDone: 0, filesTotal: 0, bytesDone: 0, bytesTotal: 0, elapsed: 0, isFinished: true)
        startBackfill(progress: progress) { p in
            result = p
            sem.signal()
        }
        sem.wait()
        return result
    }

    /// 增量刷新：只读各文件新增的完整行。第一次见到的大文件交给后台回填。
    public func refresh(completion: ((ChangeSet) -> Void)? = nil) {
        ingestQueue.async(qos: .utility) { [self] in
            let changes = refreshNow()
            completion?(changes)
        }
    }

    @discardableResult
    public func refreshSync() -> ChangeSet {
        ingestQueue.sync { refreshNow() }
    }

    /// 只刷新这些会话的文件：主记录和 `subagents/` 里的子 agent 记录（含 fork 出来的），规则和全量刷新一样。
    /// 宿主只关心几个会话时用（如窗口面板每次刷新）：不列其他会话的目录，也不 stat 其他会话的文件。
    /// 没见过的会话（新开的窗口、/clear 后的新会话）到各个项目目录里找一次，找到后记住。
    public func refresh(sessions: Set<String>, completion: ((ChangeSet) -> Void)? = nil) {
        ingestQueue.async(qos: .utility) { [self] in
            let changes = refreshNow(files: sessionFiles(sessions))
            completion?(changes)
        }
    }

    @discardableResult
    public func refreshSync(sessions: Set<String>) -> ChangeSet {
        ingestQueue.sync { refreshNow(files: sessionFiles(sessions)) }
    }

    /// 这些会话现在的文件（只在 ingestQueue 上调用）。
    private func sessionFiles(_ sessions: Set<String>) -> [TranscriptFile] {
        let missing = sessions.filter { sessionProjects[$0] == nil }
        if !missing.isEmpty {
            for (sid, path) in Discovery.locate(sessions: missing, roots: configuration.projectRoots,
                                                excluding: configuration.excludedProjectDirectoryPrefixes) { sessionProjects[sid] = path }
        }
        return Discovery.scan(sessions: sessions, projects: sessionProjects)
    }

    private func refreshNow() -> ChangeSet {
        refreshNow(files: Discovery.scan(roots: configuration.projectRoots, excluding: configuration.excludedProjectDirectoryPrefixes))
    }

    private func refreshNow(files: [TranscriptFile]) -> ChangeSet {
        var changes = ChangeSet()
        var needsBackfill = false
        let known = loadKnownFiles()
        for f in files {
            guard let st = statFile(f.path) else { continue }
            let row = known[f.path]
            let replaced = row.map { $0.inode != 0 && ($0.inode != st.inode || $0.device != st.device) } ?? false
            if let row, !replaced, st.size == row.offset { continue }
            if (row?.offset ?? 0) == 0 && st.size > configuration.refreshInlineLimit && !replaced {
                needsBackfill = true
                continue
            }
            do {
                try processFile(f, changes: &changes, pacing: false)
            } catch {
                dropAnalyzer(f.path)
                knownFiles?[f.path] = nil
                changes.sessionIds.insert(f.sessionId)     // 同上：中途出错前可能已经提交了改动（2026-11-08）
            }
        }
        if changes.filesProcessed > 0 { changes.sessionIds.formUnion(foreignReplyChanges()) }
        notify(changes)
        if needsBackfill { startBackfill() }
        autoPruneIfDue()
        return changes
    }

    /// 读完一批新数据后，核对 requestRef 不在本文件的回复归谁（见 `StoreWriter.resolveForeignReplies`）。只在 ingestQueue 上调用。
    /// 返回归属变了的会话。
    func foreignReplyChanges() -> Set<String> {
        (try? writer.resolveForeignReplies()) ?? []
    }

    /// 回填结束时用：归属有变化就单独通知一次。
    private func resolveForeignReplies() {
        let changed = foreignReplyChanges()
        guard !changed.isEmpty else { return }
        var c = ChangeSet()
        c.sessionIds = changed
        notify(c)
    }

    // MARK: - 处理一个文件（只在 ingestQueue 上）

    /// 第一次刷新时从库里载入全部文件的偏移。
    private func loadKnownFiles() -> [String: FileRow] {
        if let k = knownFiles { return k }
        var out: [String: FileRow] = [:]
        try? writeDB.prepare("SELECT path, id, device, inode, size, offset, mtime, parent_tool_use_id FROM files").rows { r in
            out[r.string(0) ?? ""] = FileRow(id: Int64(r.int(1)), device: UInt64(bitPattern: Int64(r.int(2))),
                                             inode: UInt64(bitPattern: Int64(r.int(3))), size: UInt64(r.int(4)),
                                             offset: UInt64(r.int(5)), mtime: r.optDouble(6), state: nil,
                                             parentToolUseId: r.string(7))
        }
        knownFiles = out
        return out
    }

    /// 读一个文件新增的完整行。返回是否读了新内容（没变的文件返回 false，回填时不用暂停）。
    @discardableResult
    func processFile(_ f: TranscriptFile, changes: inout ChangeSet, pacing: Bool) throws -> Bool {
        guard let st = statFile(f.path) else { return false }
        _ = loadKnownFiles()
        if let k = knownFiles?[f.path], k.inode == st.inode, k.device == st.device, k.offset == st.size { return false }
        var row = try writer.fileRow(for: f)
        // 已转成汇总的会话又有了新数据：撤掉汇总，整个会话从头解析
        if try unpruneIfNeeded(f.sessionId) { row = try writer.fileRow(for: f) }
        if f.kind == .subagent, row.parentToolUseId == nil, let meta = f.metaPath,
           let data = FileManager.default.contents(atPath: meta),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            try writer.setFileMeta(row.id, parentToolUseId: obj["toolUseId"] as? String,
                                   parentAgentId: obj["parentAgentId"] as? String, agentType: obj["agentType"] as? String)
        }
        // 文件被换掉（inode 变了）或变短了：丢掉这个文件的结果，从头解析
        let replaced = row.inode != 0 && (row.inode != st.inode || row.device != st.device)
        if replaced || st.size < row.offset {
            try writeDB.transaction { try writer.resetFile(row.id, kind: f.kind, sessionId: f.sessionId) }
            dropAnalyzer(f.path)
            row.offset = 0
            row.state = nil
        }
        guard st.size > row.offset else {
            if row.mtime != st.mtime { try writer.touchFile(row.id, mtime: st.mtime, size: st.size) }
            knownFiles?[f.path] = FileRow(id: row.id, device: st.device, inode: st.inode, size: st.size, offset: row.offset,
                                          mtime: st.mtime, state: nil, parentToolUseId: row.parentToolUseId)
            return false
        }
        // 解析器升级后旧的状态用不了：丢掉这个文件的结果，从头解析
        if row.offset > 0, FileState.decode(row.state)?.version != FileState().version {
            try writeDB.transaction { try writer.resetFile(row.id, kind: f.kind, sessionId: f.sessionId) }
            dropAnalyzer(f.path)
            row.offset = 0
            row.state = nil
        }
        let analyzer = try analyzerFor(f, row: row)
        var offset = row.offset
        var sincePause: UInt64 = 0
        while offset < st.size {
            var res = ReadResult(endOffset: offset)
            analyzer.resetCounters()
            try writeDB.transaction {
                res = try LineReader.read(path: f.path, from: offset, fileSize: st.size,
                                          softLimit: configuration.commitEveryBytes,
                                          noCache: configuration.bypassPageCache) { line, start, end in
                    try analyzer.ingest(line: line, start: start, end: end)
                }
                try analyzer.flush()
                let c = analyzer.counters
                try writer.saveFile(row.id, stat: st, offset: res.endOffset, state: analyzer.encodedState(),
                                    lines: c.lines, badLines: c.badLines, longLines: res.skippedLongLines,
                                    unknownTypes: c.unknownTypes, ratio: analyzer.ratio, unknownTypeNames: c.unknownTypeNames)
            }
            changes.bytesRead += res.endOffset - offset
            changes.newReplies += analyzer.counters.newReplies
            changes.newRequests += analyzer.counters.newRequests
            if res.endOffset == offset { break }       // 只剩不完整的最后一行
            sincePause += res.endOffset - offset
            offset = res.endOffset
            if pacing && sincePause >= configuration.pauseEveryBytes && configuration.pauseBetweenFiles > 0 {
                Thread.sleep(forTimeInterval: configuration.pauseBetweenFiles)
                sincePause = 0
            }
        }
        changes.filesProcessed += 1
        changes.sessionIds.insert(f.sessionId)
        knownFiles?[f.path] = FileRow(id: row.id, device: st.device, inode: st.inode, size: st.size, offset: offset,
                                      mtime: st.mtime, state: nil, parentToolUseId: row.parentToolUseId)
        // 10 分钟内还在写的文件（正在用的会话），把解析器留在内存里，下次不用从库里重新载入；最多留 4 个
        if Date().timeIntervalSince1970 - st.mtime < 600 {
            analyzers[f.path] = analyzer
            analyzerOrder.removeAll { $0 == f.path }
            analyzerOrder.append(f.path)
            while analyzerOrder.count > 4 { analyzers[analyzerOrder.removeFirst()] = nil }
        } else {
            analyzers[f.path] = nil
            analyzerOrder.removeAll { $0 == f.path }
        }
        return true
    }

    private func analyzerFor(_ f: TranscriptFile, row: FileRow) throws -> FileAnalyzer {
        if let a = analyzers[f.path], a.fileId == row.id { return a }
        let state = FileState.decode(row.state).flatMap {
            $0.version == FileState().version ? $0 : nil
        }
        let a = try FileAnalyzer(file: f, fileId: row.id, writer: writer, state: state, rules: configuration.analysisRules)
        // 重启后：从当前一轮的起点重放到已读位置，恢复合并消息需要的内容（不写库）
        if let state, state.replayOffset < row.offset {
            _ = try LineReader.read(path: f.path, from: state.replayOffset, fileSize: row.offset) { line, start, end in
                try a.ingest(line: line, start: start, end: end, replay: true)
            }
        }
        return a
    }

    func dropAnalyzer(_ path: String) { analyzers[path] = nil }

    // MARK: - 订阅

    public final class Subscription: @unchecked Sendable {
        private let cancelBlock: () -> Void
        init(_ cancel: @escaping () -> Void) { cancelBlock = cancel }
        public func cancel() { cancelBlock() }
    }

    /// 有新数据被解析后，在指定队列上回调一次（回填时每个文件一次，刷新时每次一次）。
    @discardableResult
    public func subscribe(on queue: DispatchQueue = .main, _ handler: @escaping (ChangeSet) -> Void) -> Subscription {
        let id = UUID()
        lock.lock()
        subscribers[id] = (queue, handler)
        lock.unlock()
        return Subscription { [weak self] in
            self?.lock.lock()
            self?.subscribers[id] = nil
            self?.lock.unlock()
        }
    }

    /// 解析到新数据的次数（每次通知加 1）。宿主可以用它判断要不要重新取数据，不必订阅。
    public var changeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return changeCounter
    }

    /// 第 after 次通知以后（不含）到第 upTo 次（含）这几次通知里，有新数据的会话（文件所在的会话）。
    /// 记录已经不全（太久以前）、upTo 不对、或者其中有一次没说是哪些会话时是 nil：宿主就整个重取（2026-11-08）
    public func changedSessions(after: Int, upTo: Int) -> Set<String>? {
        lock.lock()
        defer { lock.unlock() }
        guard after >= 0, after <= upTo, upTo <= changeCounter else { return nil }
        if after == upTo { return [] }
        guard let first = changeLog.first, first.counter <= after + 1 else { return nil }
        var out = Set<String>()
        for e in changeLog where e.counter > after && e.counter <= upTo {
            guard let s = e.sessions else { return nil }
            out.formUnion(s)
        }
        return out
    }

    func notify(_ changes: ChangeSet) {
        guard !changes.isEmpty else { return }
        lock.lock()
        changeCounter += 1
        changeLog.append((changeCounter, changes.sessionIds.isEmpty ? nil : changes.sessionIds))
        if changeLog.count > Self.changeLogLimit { changeLog.removeFirst(changeLog.count - Self.changeLogLimit) }
        let subs = Array(subscribers.values)
        lock.unlock()
        for s in subs { s.queue.async { s.handler(changes) } }
    }

    // MARK: - 查询（只读连接，任何线程都可以调用）

    func withReader<T>(_ body: (StoreReader) throws -> T) rethrows -> T {
        try queryQueue.sync {
            if readDB == nil { readDB = try? SQLiteDB(path: configuration.databaseURL.path, readOnly: true) }
            let reader = StoreReader(db: readDB!, weights: configuration.weights, live: liveStates(),
                                     excludedCwdPrefixes: configuration.excludedCwdPrefixes)
            return try body(reader)
        }
    }

    func liveSessionIds() -> Set<String> { Set(liveStates().keys) }

    /// 正在运行的会话及其状态：宿主提供的优先，否则读 `~/.claude/sessions`。
    func liveStates() -> [String: LiveSessionState] {
        if let p = configuration.liveSessionStates { return p() }
        if let p = configuration.liveSessions { return Dictionary(uniqueKeysWithValues: p().map { ($0, LiveSessionState()) }) }
        return Liveness.liveSessions(sessionsDirectory: configuration.sessionsDirectory)
    }
}
