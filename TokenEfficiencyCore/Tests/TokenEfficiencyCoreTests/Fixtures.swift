import Foundation
@testable import TokenEfficiencyCore

/// 对外接口里的 ID 是键（16 位十六进制），测试里用原文换算后比较。
func K(_ s: String) -> String { Key.string(Key.id(s)) }

/// 测试用的临时目录：`projects/<项目>/<会话>.jsonl` 和子 agent 文件，加一个临时数据库。
final class Fixture {
    let root: URL
    let projects: URL
    let project = "-tmp-fixture-project"
    var live: Set<String> = []
    /// 设了就用带 busy / idle 状态的会话登记（优先于 `live`）。
    var states: [String: LiveSessionState]?
    var retentionDays: Int?
    /// 回填结束后自动做 PDF 扫描（迁移测试里关掉，手动调 `pdfScanSync`）。
    var autoStartPDFScan = true
    /// 回填结束后自动补文件名和第一条 prompt（迁移测试里关掉，手动调 `historyBackfillSync`）。
    var autoStartHistoryBackfill = true

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("tec-test-\(UUID().uuidString)")
        projects = root.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: projects.appendingPathComponent(project), withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var dbURL: URL { root.appendingPathComponent("db.sqlite") }

    func engine() throws -> TokenEfficiencyEngine {
        var c = TokenEfficiencyEngine.Configuration.standard()
        c.projectRoots = [projects]
        c.databaseURL = dbURL
        c.sessionsDirectory = root.appendingPathComponent("sessions")
        c.pauseBetweenFiles = 0
        let live = self.live
        c.liveSessions = { live }
        if let states { c.liveSessionStates = { states } }
        c.detailRetentionDays = retentionDays
        c.autoStartPDFScan = autoStartPDFScan
        c.autoStartHistoryBackfill = autoStartHistoryBackfill
        return try TokenEfficiencyEngine(configuration: c)
    }

    /// 把当前版本（8）的库改成结构版本 7 的样子：去掉会话历史的三张表、评审的三张表（2026-11-08）、三个新列和相关的记录。
    func downgradeToV7() throws {
        let db = try SQLiteDB(path: dbURL.path)
        try db.exec("""
            ALTER TABLE sessions DROP COLUMN first_prompt;
            ALTER TABLE edits DROP COLUMN file_name;
            ALTER TABLE session_rollups DROP COLUMN history;
            DROP TABLE IF EXISTS windows;
            DROP TABLE IF EXISTS window_sessions;
            DROP TABLE IF EXISTS session_summaries;
            DROP TABLE IF EXISTS prompt_reviews;
            DROP TABLE IF EXISTS llm_call_failures;
            DROP TABLE IF EXISTS llm_cost_archive;
            DELETE FROM meta WHERE key IN ('history_backfill_pending', 'history_backfill_report', 'windows_imported');
            UPDATE meta SET value = '7' WHERE key = 'schema_version';
            """)
    }

    func mainURL(_ sid: String) -> URL { projects.appendingPathComponent(project).appendingPathComponent("\(sid).jsonl") }

    func subagentURL(_ sid: String, _ agent: String) -> URL {
        projects.appendingPathComponent(project).appendingPathComponent(sid).appendingPathComponent("subagents")
            .appendingPathComponent("agent-\(agent).jsonl")
    }

    func write(_ url: URL, _ text: String, append: Bool = false) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if append, let h = FileHandle(forWritingAtPath: url.path) {
            h.seekToEndOfFile()
            h.write(Data(text.utf8))
            h.closeFile()
        } else {
            try Data(text.utf8).write(to: url)
        }
    }

    func writeMeta(_ sid: String, _ agent: String, _ meta: [String: Any]) throws {
        let url = subagentURL(sid, agent).deletingPathExtension().appendingPathExtension("meta.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: meta).write(to: url)
    }
}

/// 生成一个会话文件的记录（字段和真实的 Claude Code 记录一致），并算出 `tail` 要用的消息哈希。
final class Transcript {
    let sessionId: String
    let agentId: String?
    private(set) var lines: [String] = []
    private var clock: Double
    private var lastUuid: String?

    init(sessionId: String = UUID().uuidString.lowercased(), agentId: String? = nil, start: Double = 1_800_000_000) {
        self.sessionId = sessionId
        self.agentId = agentId
        clock = start
    }

    var text: String { lines.map { $0 + "\n" }.joined() }

    /// 时钟往后拨（测闲置超过缓存有效期）。
    func advance(_ seconds: Double) { clock += seconds }

    // MARK: 工具

    static func json(_ obj: Any) -> String {
        let data = try! JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes, .fragmentsAllowed])
        return String(decoding: data, as: UTF8.self)
    }

    /// 和引擎同一套规范化算法算出的消息哈希。
    static func hash(_ message: [String: Any]) -> String {
        TokenEfficiencyDebug.canonicalHash(jsonLine: Array(json(message).utf8))!
    }

    static func usage(input: Int = 10, write5m: Int = 0, write1h: Int = 0, read: Int = 0, output: Int = 50,
                      thinking: Int = 0) -> [String: Any] {
        ["input_tokens": input, "cache_creation_input_tokens": write5m + write1h,
         "cache_creation": ["ephemeral_5m_input_tokens": write5m, "ephemeral_1h_input_tokens": write1h],
         "cache_read_input_tokens": read, "output_tokens": output,
         "output_tokens_details": ["thinking_tokens": thinking], "service_tier": "standard"]
    }

    private func tick() -> String {
        clock += 1
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date(timeIntervalSince1970: clock))
    }

    private func base(_ type: String) -> [String: Any] {
        let uuid = UUID().uuidString.lowercased()
        var r: [String: Any] = ["type": type, "uuid": uuid, "sessionId": sessionId, "timestamp": tick(),
                                "isSidechain": agentId != nil, "cwd": "/tmp/fixture", "version": "2.1.311"]
        if let lastUuid { r["parentUuid"] = lastUuid } else { r["parentUuid"] = NSNull() }
        if let agentId { r["agentId"] = agentId }
        lastUuid = uuid
        return r
    }

    @discardableResult
    func add(_ record: [String: Any]) -> [String: Any] {
        lines.append(Self.json(record))
        return record
    }

    // MARK: 记录

    /// 亲手输入；返回这条 user 消息的哈希。
    @discardableResult
    func typed(_ text: String, promptId: String = UUID().uuidString.lowercased(), source: String = "typed",
               originKind: String? = "human") -> String {
        var r = base("user")
        r["message"] = ["role": "user", "content": text]
        r["promptId"] = promptId
        r["promptSource"] = source
        if let originKind { r["origin"] = ["kind": originKind] }
        add(r)
        return Self.hash(["role": "user", "content": text])
    }

    /// 没有来源字段的 user 记录（命令原文、`<command-name>`、isMeta 注入等）；返回消息哈希。
    @discardableResult
    func userRecord(_ content: Any, isMeta: Bool = false, extra: [String: Any] = [:]) -> String {
        var r = base("user")
        r["message"] = ["role": "user", "content": content]
        if isMeta { r["isMeta"] = true }
        for (k, v) in extra { r[k] = v }
        add(r)
        return Self.hash(["role": "user", "content": content])
    }

    /// 一条回复，每个块写成一行（apiBlockIndex 0、1、2…，usage 相同）；返回合并后的消息哈希。
    @discardableResult
    func reply(id: String = "msg_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24),
               blocks: [[String: Any]], usage: [String: Any] = Transcript.usage(), requestRef: String?,
               model: String = "claude-opus-5-5", extra: [String: Any] = [:]) -> String {
        for (i, b) in blocks.enumerated() {
            var r = base("assistant")
            r["message"] = ["id": id, "type": "message", "role": "assistant", "model": model, "content": [b],
                            "usage": usage, "stop_reason": "tool_use"]
            r["requestId"] = "req_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24)
            if let requestRef { r["requestRef"] = requestRef }
            r["apiBlockIndex"] = i
            for (k, v) in extra { r[k] = v }
            add(r)
        }
        return Self.hash(["role": "assistant", "content": blocks])
    }

    /// API 报错时的占位回复。
    func apiErrorReply(error: String = "rate_limit") {
        var r = base("assistant")
        r["message"] = ["id": UUID().uuidString.lowercased(), "role": "assistant", "model": "<synthetic>",
                        "content": [["type": "text", "text": "API Error"]], "usage": Self.usage(input: 0, output: 0),
                        "stop_reason": "stop_sequence"]
        r["isApiErrorMessage"] = true
        r["error"] = error
        add(r)
    }

    /// 工具结果（一条 user 记录）；返回这条记录的消息哈希。
    @discardableResult
    func toolResult(_ toolUseId: String, _ text: String, isError: Bool? = nil, extra: [String: Any] = [:]) -> String {
        var block: [String: Any] = ["type": "tool_result", "tool_use_id": toolUseId, "content": text]
        if let isError { block["is_error"] = isError }
        var r = base("user")
        r["message"] = ["role": "user", "content": [block]]
        r["toolUseResult"] = ["stdout": "", "stderr": "", "interrupted": false]
        r["promptId"] = "p"
        for (k, v) in extra { r[k] = v }
        add(r)
        return Self.hash(["role": "user", "content": [block]])
    }

    /// 只存在 blob 里的消息（如 system reminder）；返回哈希。
    @discardableResult
    func blob(_ message: [String: Any]) -> String {
        let h = Self.hash(message)
        var r: [String: Any] = ["type": "api-request-blob", "hash": h, "message": message, "sessionId": sessionId]
        if let agentId { r["agentId"] = agentId }
        add(r)
        return h
    }

    func shape(_ hash: String = "shape1", systemText: String = "You are Claude Code.") {
        add(["type": "api-request-shape", "shapeHash": hash, "sessionId": sessionId,
             "shape": ["system": [["type": "text", "text": systemText]], "tools": [["name": "Bash", "description": "run"]]]])
    }

    @discardableResult
    func request(id: String = UUID().uuidString.lowercased(), base: String?, keep: Int, tail: [String],
                 digest: String = UUID().uuidString, ttl1h: Bool = true, messagesAfter: Int? = nil,
                 querySource: String = "repl_main_thread") -> String {
        let n = messagesAfter ?? (keep + tail.count)
        var value: [String: Any] = ["type": "ephemeral"]
        if ttl1h { value["ttl"] = "1h" }
        var r: [String: Any] = ["type": "api-request", "id": id, "keep": keep, "tail": tail, "requestDigest": digest,
                                "shapeHash": "shape1", "querySource": querySource, "sessionId": sessionId,
                                "params": ["model": "claude-opus-5-5"], "timestamp": tick(),
                                "cacheControl": [["path": ["system", 0], "value": value],
                                                 ["path": ["messages", max(0, n - 1)], "value": value]]]
        if let base { r["base"] = base }
        if let agentId { r["agentId"] = agentId }
        add(r)
        return id
    }

    func system(_ subtype: String, extra: [String: Any] = [:]) {
        var r = base("system")
        r["subtype"] = subtype
        for (k, v) in extra { r[k] = v }
        add(r)
    }

    func raw(_ record: [String: Any]) { add(record) }

    static func text(_ s: String) -> [String: Any] { ["type": "text", "text": s] }

    static func toolUse(_ id: String, name: String = "Bash", input: [String: Any] = ["command": "ls"]) -> [String: Any] {
        ["type": "tool_use", "id": id, "name": name, "input": input]
    }
}
