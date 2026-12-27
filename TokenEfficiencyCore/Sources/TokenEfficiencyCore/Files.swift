import Foundation

// MARK: - 文件身份

struct FileStatInfo: Equatable {
    var device: UInt64
    var inode: UInt64
    var size: UInt64
    var mtime: Double
}

func statFile(_ path: String) -> FileStatInfo? {
    var st = stat()
    guard stat(path, &st) == 0 else { return nil }
    let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
    return FileStatInfo(device: UInt64(UInt32(bitPattern: st.st_dev)), inode: UInt64(st.st_ino),
                        size: UInt64(st.st_size), mtime: mtime)
}

// MARK: - 流式读行

struct ReadResult {
    /// 最后一个完整行之后的偏移；后面不完整的行留到下次读。
    var endOffset: UInt64
    var bytesRead: UInt64 = 0
    var lines = 0
    var skippedLongLines = 0
}

/// 固定大小的读块（默认 1 MiB）读文件，跨块的半行先暂存；只把完整的行交给回调。
enum LineReader {
    static let chunkSize = 1 << 20
    static let maxLineBytes = 64 << 20

    /// 从 `start` 开始读到 `fileSize`；处理过的字节超过 `softLimit` 后，在下一个行边界停下。
    /// 回调参数：一行的内容（不含换行符）、这一行的起点偏移、这一行的结束偏移（含换行符）。
    static func read(path: String, from start: UInt64, fileSize: UInt64, softLimit: UInt64 = .max,
                     noCache: Bool = false, _ body: ([UInt8], UInt64, UInt64) throws -> Void) throws -> ReadResult {
        var result = ReadResult(endOffset: start)
        guard fileSize > start else { return result }
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw EngineError.io("open \(errno)") }
        defer { close(fd) }
        if noCache { _ = fcntl(fd, F_NOCACHE, 1) }

        var chunk = [UInt8](repeating: 0, count: chunkSize)
        var pending = [UInt8]()
        var skipping = false            // 当前行超过上限：丢掉，直到下一个换行符
        var offset = start
        var lineStart = start
        readLoop: while offset < fileSize {
            let want = Int(min(UInt64(chunkSize), fileSize - offset))
            let n = chunk.withUnsafeMutableBytes { pread(fd, $0.baseAddress, want, off_t(offset)) }
            if n <= 0 { break }
            result.bytesRead += UInt64(n)
            try chunk.withUnsafeBytes { raw in
                let base = raw.baseAddress!
                var s = 0
                while s < n {
                    guard let nl = memchr(base + s, 0x0A, n - s) else {
                        if !skipping {
                            if pending.count + (n - s) > maxLineBytes {
                                skipping = true
                                pending.removeAll(keepingCapacity: false)
                            } else {
                                pending.append(contentsOf: UnsafeRawBufferPointer(start: base + s, count: n - s))
                            }
                        }
                        break
                    }
                    let p = base.distance(to: UnsafeRawPointer(nl))
                    let lineEnd = offset + UInt64(p) + 1
                    if skipping {
                        result.skippedLongLines += 1
                        skipping = false
                    } else if pending.isEmpty {
                        if p > s { try body(Array(UnsafeRawBufferPointer(start: base + s, count: p - s)), lineStart, lineEnd) }
                    } else {
                        pending.append(contentsOf: UnsafeRawBufferPointer(start: base + s, count: p - s))
                        try body(pending, lineStart, lineEnd)
                        pending.removeAll(keepingCapacity: true)
                    }
                    result.lines += 1
                    result.endOffset = lineEnd
                    lineStart = lineEnd
                    s = p + 1
                }
            }
            offset += UInt64(n)
            if result.endOffset - start >= softLimit && pending.isEmpty && !skipping { break readLoop }
        }
        return result
    }
}

// MARK: - 找会话文件

struct TranscriptFile: Equatable, Sendable {
    enum Kind: String, Sendable { case main, subagent }
    let path: String
    let kind: Kind
    /// 主会话：文件名；子 agent：所在目录名（父会话 ID）。
    let sessionId: String
    let agentId: String?
    /// `~/.claude/projects` 下的编码目录名。
    let projectDir: String
    let metaPath: String?
}

enum Discovery {
    /// 主会话 `<项目>/<sessionId>.jsonl`，子 agent `<项目>/<sessionId>/subagents/agent-<agentId>.jsonl`；跳过 `tool-results/`。
    /// excluding：跳过名字以这些开头的项目目录（Configuration.excludedProjectDirectoryPrefixes）
    static func scan(roots: [URL], excluding: [String] = []) -> [TranscriptFile] {
        let fm = FileManager.default
        var out: [TranscriptFile] = []
        for root in roots {
            guard let projects = try? fm.contentsOfDirectory(atPath: root.path) else { continue }
            for proj in projects.sorted() where !proj.hasPrefix(".") && !excluding.contains(where: { proj.hasPrefix($0) }) {
                let projPath = root.appendingPathComponent(proj).path
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: projPath, isDirectory: &isDir), isDir.boolValue,
                      let entries = try? fm.contentsOfDirectory(atPath: projPath) else { continue }
                for e in entries.sorted() where !e.hasPrefix(".") {
                    let p = projPath + "/" + e
                    if e.hasSuffix(".jsonl") {
                        out.append(TranscriptFile(path: p, kind: .main, sessionId: String(e.dropLast(6)),
                                                  agentId: nil, projectDir: proj, metaPath: nil))
                        continue
                    }
                    let subDir = p + "/subagents"
                    guard e != "memory", fm.fileExists(atPath: subDir, isDirectory: &isDir), isDir.boolValue,
                          let subs = try? fm.contentsOfDirectory(atPath: subDir) else { continue }
                    for f in subs.sorted() where f.hasPrefix("agent-") && f.hasSuffix(".jsonl") {
                        let agentId = String(f.dropFirst(6).dropLast(6))
                        let meta = subDir + "/agent-\(agentId).meta.json"
                        out.append(TranscriptFile(path: subDir + "/" + f, kind: .subagent, sessionId: e,
                                                  agentId: agentId, projectDir: proj,
                                                  metaPath: fm.fileExists(atPath: meta) ? meta : nil))
                    }
                }
            }
        }
        return out
    }

    /// `<会话>/subagents/` 里的子 agent 文件（含 fork 出来的）：`agent-<agentId>.jsonl`，旁边有 `.meta.json` 时一起记下。
    /// 规则和 `scan(roots:)` 里的那段一样（那段保持原样，全量扫描的开销不变）；两边一致由测试“按会话找到的文件”保证。
    private static func appendSubagentFiles(_ subDir: String, sessionId: String, projectDir: String, to out: inout [TranscriptFile]) {
        let fm = FileManager.default
        guard let subs = try? fm.contentsOfDirectory(atPath: subDir) else { return }
        for f in subs.sorted() where f.hasPrefix("agent-") && f.hasSuffix(".jsonl") {
            let agentId = String(f.dropFirst(6).dropLast(6))
            let meta = subDir + "/agent-\(agentId).meta.json"
            out.append(TranscriptFile(path: subDir + "/" + f, kind: .subagent, sessionId: sessionId, agentId: agentId,
                                      projectDir: projectDir, metaPath: fm.fileExists(atPath: meta) ? meta : nil))
        }
    }

    /// 只列这些会话的文件，规则和 `scan(roots:)` 一样：主会话 `<项目>/<sessionId>.jsonl`，子 agent 在 `<项目>/<sessionId>/subagents/`。
    /// `projects` 是会话 → 项目目录的完整路径；不在里面的会话跳过（先用 `locate` 找）。
    static func scan(sessions: Set<String>, projects: [String: String]) -> [TranscriptFile] {
        let fm = FileManager.default
        var out: [TranscriptFile] = []
        for sid in sessions.sorted() where !sid.hasPrefix(".") && sid != "memory" {
            guard let projPath = projects[sid] else { continue }
            let proj = (projPath as NSString).lastPathComponent
            let main = projPath + "/" + sid + ".jsonl"
            if fm.fileExists(atPath: main) {
                out.append(TranscriptFile(path: main, kind: .main, sessionId: sid, agentId: nil, projectDir: proj, metaPath: nil))
            }
            appendSubagentFiles(projPath + "/" + sid + "/subagents", sessionId: sid, projectDir: proj, to: &out)
        }
        return out
    }

    /// 在各个项目目录里找这些会话（有 `<sessionId>.jsonl` 或 `<sessionId>/subagents/` 的那个项目目录）。返回会话 → 项目目录的完整路径；
    /// 还没有任何文件的会话（新开的窗口还没发第一条消息）不在结果里。
    static func locate(sessions: Set<String>, roots: [URL], excluding: [String] = []) -> [String: String] {
        let fm = FileManager.default
        var out: [String: String] = [:]
        for root in roots {
            guard let projects = try? fm.contentsOfDirectory(atPath: root.path) else { continue }
            for proj in projects.sorted() where !proj.hasPrefix(".") && !excluding.contains(where: { proj.hasPrefix($0) }) {
                let projPath = root.appendingPathComponent(proj).path
                for sid in sessions where out[sid] == nil {
                    if fm.fileExists(atPath: projPath + "/" + sid + ".jsonl") || fm.fileExists(atPath: projPath + "/" + sid + "/subagents") {
                        out[sid] = projPath
                    }
                }
                if out.count == sessions.count { return out }
            }
        }
        return out
    }
}

// MARK: - 哪些会话还在运行

enum Liveness {
    /// `~/.claude/sessions/<进程号>.json` 里进程还活着的会话 ID。
    static func liveSessionIds(sessionsDirectory: URL) -> Set<String> {
        Set(liveSessions(sessionsDirectory: sessionsDirectory).keys)
    }

    /// 进程还活着的会话及其状态：`status` 为 busy（正在生成或运行工具）/ idle，`statusUpdatedAt` 是毫秒时间戳。
    static func liveSessions(sessionsDirectory: URL) -> [String: LiveSessionState] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: sessionsDirectory.path) else { return [:] }
        var out: [String: LiveSessionState] = [:]
        for name in names where name.hasSuffix(".json") {
            let url = sessionsDirectory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let sid = obj["sessionId"] as? String,
                  let pid = (obj["pid"] as? NSNumber)?.int32Value, pid > 0 else { continue }
            guard kill(pid, 0) == 0 || errno == EPERM else { continue }
            let busy: Bool? = (obj["status"] as? String).flatMap { $0 == "busy" ? true : ($0 == "idle" ? false : nil) }
            let updated = (obj["statusUpdatedAt"] as? NSNumber).map { n -> Date in
                let v = n.doubleValue
                return Date(timeIntervalSince1970: v > 1e12 ? v / 1000 : v)
            }
            out[sid] = LiveSessionState(isBusy: busy, statusUpdatedAt: updated)
        }
        return out
    }
}

/// 库里 'open'（文件里最后一条、还没有回复的请求）在查询时怎么算（开发说明规则 1）：
/// - 会话进程已退出：中断。
/// - 主线程：进程状态 busy 为“进行中”；idle 表示这一轮已经结束、没等到回复，算中断
///   （状态刚变成 idle 不到 60 秒时，回复可能还没读进来，先算进行中）。旧版本没有状态字段时，看文件 10 分钟内有没有写入。
/// - 子 agent：后台子 agent 可能在主线程空闲时运行，所以 busy 或文件 10 分钟内有写入都算进行中。
struct StatusResolver {
    let live: [String: LiveSessionState]
    let now: Double
    /// 主线程状态刚变成 idle 不到这么多秒，先算进行中（回复可能还没读进来）
    static let idleGrace: Double = 60
    /// 文件这么多秒内有写入，算最近写过（旧版本没有状态字段时、子 agent 用）
    static let recentWrite: Double = 600

    func resolve(_ status: String, session: String, subagent: Bool, fileMtime: Double?) -> RequestStatus {
        guard status == "open" else { return RequestStatus(rawValue: status) ?? .interrupted }
        guard let s = live[session] else { return .interrupted }
        let recent = fileMtime.map { now - $0 < Self.recentWrite } ?? false
        if subagent { return (s.isBusy == true || recent) ? .inFlight : .interrupted }
        switch s.isBusy {
        case true?: return .inFlight
        case false?:
            if let u = s.statusUpdatedAt?.timeIntervalSince1970, now - u < Self.idleGrace { return .inFlight }
            return .interrupted
        case nil:
            return recent ? .inFlight : .interrupted
        }
    }
}

public enum EngineError: Error, CustomStringConvertible {
    case io(String)
    case sqlite(String)
    /// 库是更新的程序建的：不读也不写它，宿主照常用自己原来的读法。
    case newerSchema(found: Int, supported: Int)
    /// 库里的结构版本读不懂：不动它。
    case unreadableSchema(String)
    /// 动库之前的备份没做成：不动原库。
    case backupFailed(String)

    public var description: String {
        switch self {
        case .io(let s): return "I/O: \(s)"
        case .sqlite(let s): return "SQLite: \(s)"
        case let .newerSchema(found, supported):
            return "库结构版本 \(found) 比这个程序支持的 \(supported) 新（是更新的版本建的），不打开、也不改它"
        case .unreadableSchema(let s): return "库结构版本读不懂（\(s)），不打开、也不改它"
        case .backupFailed(let s): return "动库之前的备份没做成（\(s)），原库没改"
        }
    }
}
