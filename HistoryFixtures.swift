// HistoryFixtures.swift：会话历史、详情窗口的自检和 --render 用的假会话（2026-11-07，分支 history-ui）。
// 照引擎测试的 Transcript（TokenEfficiencyCore/Tests/TokenEfficiencyCoreTests/Fixtures.swift）写：记录的字段和真实的
// Claude Code 记录一样，内容全是编的，不含任何真实的对话。

import Foundation
import TokenEfficiencyCore

/// 一个会话文件的记录（主线程或一个子 agent），时间从 start 开始每条记录加 1 秒（advance 可以跳）
final class FixtureTranscript {
    let sessionId: String
    let agentId: String?
    let cwd: String
    private(set) var lines: [String] = []
    private var clock: Double
    private var lastUuid: String?

    init(sessionId: String, agentId: String? = nil, cwd: String, start: Double) {
        self.sessionId = sessionId
        self.agentId = agentId
        self.cwd = cwd
        clock = start
    }

    var text: String { lines.map { $0 + "\n" }.joined() }
    var now: Double { clock }
    func advance(_ seconds: Double) { clock += seconds }

    static func json(_ obj: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes, .fragmentsAllowed])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// 和引擎同一套规范化算法算出的消息哈希（请求的 tail 用它指向消息）
    static func hash(_ message: [String: Any]) -> String {
        TokenEfficiencyDebug.canonicalHash(jsonLine: Array(json(message).utf8)) ?? ""
    }

    static func usage(input: Int = 10, write5m: Int = 0, write1h: Int = 0, read: Int = 0, output: Int = 50) -> [String: Any] {
        ["input_tokens": input, "cache_creation_input_tokens": write5m + write1h,
         "cache_creation": ["ephemeral_5m_input_tokens": write5m, "ephemeral_1h_input_tokens": write1h],
         "cache_read_input_tokens": read, "output_tokens": output, "service_tier": "standard"]
    }

    /// 共用一个（每条记录新建一个太慢：④ 的计时要造几十万条记录；2026-11-09）
    nonisolated(unsafe) private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private func tick() -> String {
        clock += 1
        return Self.iso.string(from: Date(timeIntervalSince1970: clock))
    }

    private func base(_ type: String) -> [String: Any] {
        let uuid = UUID().uuidString.lowercased()
        var r: [String: Any] = ["type": type, "uuid": uuid, "sessionId": sessionId, "timestamp": tick(),
                                "isSidechain": agentId != nil, "cwd": cwd, "version": "2.1.319"]
        r["parentUuid"] = lastUuid ?? NSNull()
        if let agentId { r["agentId"] = agentId }
        lastUuid = uuid
        return r
    }

    private func add(_ record: [String: Any]) { lines.append(Self.json(record)) }

    /// 亲手输入；返回这条消息的哈希
    @discardableResult
    func typed(_ text: String) -> String {
        var r = base("user")
        r["message"] = ["role": "user", "content": text]
        r["promptId"] = UUID().uuidString.lowercased()
        r["promptSource"] = "typed"
        r["origin"] = ["kind": "human"]
        add(r)
        return Self.hash(["role": "user", "content": text])
    }

    /// 一条回复（每个块一行，usage 相同）；返回合并后的消息哈希
    @discardableResult
    func reply(blocks: [[String: Any]], usage: [String: Any], requestRef: String?, model: String = "claude-opus-5-5",
               stop: String = "tool_use") -> String {
        let id = "msg_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24)
        let requestId = "req_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24)
        for (i, b) in blocks.enumerated() {
            var r = base("assistant")
            r["message"] = ["id": id, "type": "message", "role": "assistant", "model": model, "content": [b],
                            "usage": usage, "stop_reason": stop]
            r["requestId"] = requestId
            if let requestRef { r["requestRef"] = requestRef }
            r["apiBlockIndex"] = i
            add(r)
        }
        return Self.hash(["role": "assistant", "content": blocks])
    }

    /// 工具结果；返回消息哈希
    @discardableResult
    func toolResult(_ toolUseId: String, _ text: String, isError: Bool? = nil) -> String {
        var block: [String: Any] = ["type": "tool_result", "tool_use_id": toolUseId, "content": text]
        if let isError { block["is_error"] = isError }
        var r = base("user")
        r["message"] = ["role": "user", "content": [block]]
        r["toolUseResult"] = ["stdout": "", "stderr": "", "interrupted": false]
        r["promptId"] = "p"
        add(r)
        return Self.hash(["role": "user", "content": [block]])
    }

    func shape() {
        add(["type": "api-request-shape", "shapeHash": "shape1", "sessionId": sessionId,
             "shape": ["system": [["type": "text", "text": "You are Claude Code."]], "tools": [["name": "Bash", "description": "run"]]]])
    }

    @discardableResult
    func request(base: String?, keep: Int, tail: [String], digest: String = UUID().uuidString) -> String {
        let id = UUID().uuidString.lowercased()
        let n = keep + tail.count
        let value: [String: Any] = ["type": "ephemeral", "ttl": "1h"]
        var r: [String: Any] = ["type": "api-request", "id": id, "keep": keep, "tail": tail, "requestDigest": digest,
                                "shapeHash": "shape1", "querySource": agentId == nil ? "repl_main_thread" : "agent:custom",
                                "sessionId": sessionId, "params": ["model": "claude-opus-5-5"], "timestamp": tick(),
                                "cacheControl": [["path": ["system", 0], "value": value],
                                                 ["path": ["messages", max(0, n - 1)], "value": value]]]
        if let base { r["base"] = base }
        if let agentId { r["agentId"] = agentId }
        add(r)
        return id
    }

    func title(_ text: String) {
        add(["type": "ai-title", "aiTitle": text, "sessionId": sessionId])
    }

    static func text(_ s: String) -> [String: Any] { ["type": "text", "text": s] }
    static func toolUse(_ id: String, name: String = "Bash", input: [String: Any] = ["command": "ls"]) -> [String: Any] {
        ["type": "tool_use", "id": id, "name": name, "input": input]
    }
}

/// 详情窗口的假会话：一个会话里有冗余读取、报错重试、改过的文件、被中断、紧接着纠正的一轮，最后一轮正常结束。
/// 返回会话 ID。时间从 start 开始，大约 2 分钟写完
@discardableResult
func writeDetailFixtureSession(projects: URL, sessionId: String = "00000000-0000-4000-8000-00000000d001",
                               cwd: String = "/Users/fixture/Projects/demo-app", start: Double) throws -> String {
    let t = FixtureTranscript(sessionId: sessionId, cwd: cwd, start: start)
    t.shape()
    t.title("给示例程序加导出功能")
    // 第 0 轮：读同一个文件两次（第二次是冗余读取）
    let p0 = t.typed("看一下 Export.swift 现在怎么写的")
    let read = ["file_path": cwd + "/Sources/Export.swift"]
    let r1 = t.request(base: nil, keep: 0, tail: [p0])
    let a1 = t.reply(blocks: [FixtureTranscript.toolUse("t1", name: "Read", input: read)],
                     usage: FixtureTranscript.usage(input: 10, write1h: 4000, output: 40), requestRef: r1)
    let o1 = t.toolResult("t1", "1\tstruct Exporter { func run() {} }")
    let r2 = t.request(base: r1, keep: 1, tail: [a1, o1])
    let a2 = t.reply(blocks: [FixtureTranscript.toolUse("t2", name: "Read", input: read)],
                     usage: FixtureTranscript.usage(input: 10, write1h: 200, read: 4000, output: 40), requestRef: r2)
    let o2 = t.toolResult("t2", "1\tstruct Exporter { func run() {} }")
    let r3 = t.request(base: r2, keep: 3, tail: [a2, o2])
    let a3 = t.reply(blocks: [FixtureTranscript.text("它只有一个空的 run()。")],
                     usage: FixtureTranscript.usage(input: 10, write1h: 200, read: 4200, output: 120), requestRef: r3, stop: "end_turn")
    t.advance(20)
    // 第 1 轮：命令报错、对同一目标重试成功；改一个文件
    let p1 = t.typed("跑一下测试，再把导出改成 CSV")
    let r4 = t.request(base: r3, keep: 5, tail: [a3, p1])
    let a4 = t.reply(blocks: [FixtureTranscript.toolUse("t3", input: ["command": "swift test --filter Export"])],
                     usage: FixtureTranscript.usage(input: 10, write1h: 300, read: 4400, output: 60), requestRef: r4)
    let e4 = t.toolResult("t3", "Exit code 1\nerror: no such module", isError: true)
    let r5 = t.request(base: r4, keep: 7, tail: [a4, e4])
    let a5 = t.reply(blocks: [FixtureTranscript.toolUse("t4", input: ["command": "swift test --filter Export"])],
                     usage: FixtureTranscript.usage(input: 10, write1h: 300, read: 4700, output: 60), requestRef: r5)
    let o5 = t.toolResult("t4", "ok")
    let r6 = t.request(base: r5, keep: 9, tail: [a5, o5])
    let edit = ["file_path": cwd + "/Sources/Export.swift", "old_string": "func run() {}",
                "new_string": "func run() -> String {\n    rows.map { $0.joined(separator: \",\") }.joined(separator: \"\\n\")\n}"]
    let a6 = t.reply(blocks: [FixtureTranscript.toolUse("e1", name: "Edit", input: edit)],
                     usage: FixtureTranscript.usage(input: 10, write1h: 300, read: 5000, output: 200), requestRef: r6)
    let o6 = t.toolResult("e1", "The file has been updated")
    let r7 = t.request(base: r6, keep: 11, tail: [a6, o6])
    let a7 = t.reply(blocks: [FixtureTranscript.text("改好了，导出成 CSV。")],
                     usage: FixtureTranscript.usage(input: 10, write1h: 200, read: 5300, output: 80), requestRef: r7, stop: "end_turn")
    t.advance(30)
    // 第 2 轮：开始改配置，请求发出后被中断（没有回复）
    let p2 = t.typed("把分隔符做成可配置的")
    let r8 = t.request(base: r7, keep: 13, tail: [a7, p2])
    let a8 = t.reply(blocks: [FixtureTranscript.toolUse("t5", input: ["command": "cat Config.swift"])],
                     usage: FixtureTranscript.usage(input: 10, write1h: 300, read: 5500, output: 40), requestRef: r8)
    let o8 = t.toolResult("t5", "struct Config {}")
    let r9 = t.request(base: r8, keep: 15, tail: [a8, o8])        // 没有回复：被中断
    _ = r9
    t.advance(10)
    // 第 3 轮：紧接着纠正（“我是说”），去掉了被中断的那一轮
    let p3 = t.typed("我是说分隔符放进设置里，不是 Config")
    let r10 = t.request(base: r9, keep: 13, tail: [p3])
    _ = t.reply(blocks: [FixtureTranscript.text("明白，放进设置。")],
                usage: FixtureTranscript.usage(input: 10, write1h: 200, read: 5600, output: 90), requestRef: r10, stop: "end_turn")
    let url = projects.appendingPathComponent("-Users-fixture-Projects-demo-app").appendingPathComponent(sessionId + ".jsonl")
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(t.text.utf8).write(to: url)
    return sessionId
}

/// 第一个会话的子 agent（一条请求、一条回复）：会话的合计、子 agent 数要算上它
func writeDetailFixtureSubagent(projects: URL, sessionId: String = "00000000-0000-4000-8000-00000000d001",
                                agentId: String = "a0fixture01", cwd: String = "/Users/fixture/Projects/demo-app",
                                start: Double) throws {
    let t = FixtureTranscript(sessionId: sessionId, agentId: agentId, cwd: cwd, start: start)
    let p = t.typed("找出所有导出相关的文件")
    let r1 = t.request(base: nil, keep: 0, tail: [p])
    _ = t.reply(blocks: [FixtureTranscript.text("Export.swift 和 ExportTests.swift。")],
                usage: FixtureTranscript.usage(input: 10, write5m: 1500, output: 60), requestRef: r1,
                model: "claude-haiku-5-5", stop: "end_turn")
    let dir = projects.appendingPathComponent("-Users-fixture-Projects-demo-app").appendingPathComponent(sessionId)
        .appendingPathComponent("subagents")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data(t.text.utf8).write(to: dir.appendingPathComponent("agent-\(agentId).jsonl"))
    try JSONSerialization.data(withJSONObject: ["toolUseId": "t-agent-fixture"])
        .write(to: dir.appendingPathComponent("agent-\(agentId).meta.json"))
}

/// 同一个窗口里 /clear 以后的第二个会话：两轮，改了一个文件，正常结束
@discardableResult
func writeDetailFixtureSecondSession(projects: URL, sessionId: String = "00000000-0000-4000-8000-00000000d002",
                                     cwd: String = "/Users/fixture/Projects/demo-app", start: Double) throws -> String {
    let t = FixtureTranscript(sessionId: sessionId, cwd: cwd, start: start)
    t.shape()
    t.title("导出加上表头")
    let p0 = t.typed("CSV 第一行加上表头")
    let r1 = t.request(base: nil, keep: 0, tail: [p0])
    let edit = ["file_path": cwd + "/Sources/Export.swift", "old_string": "rows.map", "new_string": "([header] + rows).map"]
    let a1 = t.reply(blocks: [FixtureTranscript.toolUse("e9", name: "Edit", input: edit)],
                     usage: FixtureTranscript.usage(input: 10, write1h: 3000, output: 90), requestRef: r1)
    let o1 = t.toolResult("e9", "The file has been updated")
    let r2 = t.request(base: r1, keep: 1, tail: [a1, o1])
    let a2 = t.reply(blocks: [FixtureTranscript.text("加好了。")],
                     usage: FixtureTranscript.usage(input: 10, write1h: 200, read: 3000, output: 30), requestRef: r2, stop: "end_turn")
    t.advance(40)
    let p1 = t.typed("跑一下测试")
    let r3 = t.request(base: r2, keep: 3, tail: [a2, p1])
    let a3 = t.reply(blocks: [FixtureTranscript.toolUse("t9", input: ["command": "swift test"])],
                     usage: FixtureTranscript.usage(input: 10, write1h: 200, read: 3200, output: 40), requestRef: r3)
    let o3 = t.toolResult("t9", "ok")
    let r4 = t.request(base: r3, keep: 5, tail: [a3, o3])
    _ = t.reply(blocks: [FixtureTranscript.text("测试都过了。")],
                usage: FixtureTranscript.usage(input: 10, write1h: 100, read: 3400, output: 30), requestRef: r4, stop: "end_turn")
    let url = projects.appendingPathComponent("-Users-fixture-Projects-demo-app").appendingPathComponent(sessionId + ".jsonl")
    try Data(t.text.utf8).write(to: url)
    return sessionId
}

/// 自检和 --render 用的整套假数据：临时目录里的会话记录、一个临时库（引擎从头读一遍）、一个窗口（两个会话先后用）。
/// 用完调 cleanup() 删掉临时目录
struct DetailFixture {
    let root: URL
    let engine: TokenEfficiencyEngine
    let first: String
    let second: String
    let windowID: String
    let windowOpened: Date

    static func make(now: Date = Date(), retentionDays: Int? = nil, extraOldSession: Bool = false,
                     extraSessions: ((URL) throws -> Void)? = nil) throws -> DetailFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cub-detail-\(UUID().uuidString)")
        let projects = root.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let base = now.timeIntervalSince1970 - 3 * 3600          // 三小时前开始，都在今天之内（除非刚过 0 点，自检只比数字）
        let first = try writeDetailFixtureSession(projects: projects, start: base)
        try writeDetailFixtureSubagent(projects: projects, start: base + 30)
        let second = try writeDetailFixtureSecondSession(projects: projects, start: base + 1800)
        if extraOldSession {
            // 只剩汇总用：五天前的会话（保留期设成 2 天时会被转成汇总）
            _ = try writeDetailFixtureSession(projects: projects, sessionId: "00000000-0000-4000-8000-00000000d0aa",
                                              cwd: "/Users/fixture/Projects/old-app", start: now.timeIntervalSince1970 - 5 * 86400)
        }
        try extraSessions?(projects)
        var c = TokenEfficiencyEngine.Configuration.standard()
        c.projectRoots = [projects]
        c.databaseURL = root.appendingPathComponent("efficiency.sqlite")
        c.sessionsDirectory = root.appendingPathComponent("sessions")      // 空的：没有在运行的会话
        c.pauseBetweenFiles = 0
        c.backfillQoS = .userInitiated
        c.liveSessions = { [] }
        c.detailRetentionDays = retentionDays
        c.autoStartPDFScan = false
        c.autoStartHistoryBackfill = false
        let engine = try TokenEfficiencyEngine(configuration: c)
        _ = engine.backfillSync()
        let opened = Date(timeIntervalSince1970: base - 60)
        let windowID = "4242-\(Int(opened.timeIntervalSince1970 * 1000))"
        var w = WindowRecord(id: windowID, pid: 4242, openedAt: opened, closedAt: Date(timeIntervalSince1970: base + 1800 + 300),
                             closeObserved: true, lastSeenAt: Date(timeIntervalSince1970: base + 1800 + 300),
                             cwd: "/Users/fixture/Projects/demo-app", tty: "ttys009", name: nil, nameSource: nil,
                             kind: "interactive", entrypoint: "cli", sessions: [first])
        try engine.recordWindowsSync([w], at: Date(timeIntervalSince1970: base))
        w.sessions = [first, second]
        try engine.recordWindowsSync([w], at: Date(timeIntervalSince1970: base + 1800 + 300))
        return DetailFixture(root: root, engine: engine, first: first, second: second, windowID: windowID, windowOpened: opened)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

/// 时间线计时用的大会话：n 条请求（每条都有回复），每 40 条开一轮新的 prompt，中间夹着读文件和工具报错
@discardableResult
func writeBigFixtureSession(projects: URL, requests n: Int, sessionId: String = "00000000-0000-4000-8000-00000000b200",
                            cwd: String = "/Users/fixture/Projects/big-app", start: Double) throws -> String {
    let t = FixtureTranscript(sessionId: sessionId, cwd: cwd, start: start)
    t.shape()
    t.title("很长的会话")
    var prev: String?
    var keep = 0
    var tail: [String] = [t.typed("开始第 0 轮")]
    var read = 1000
    for i in 0..<n {
        if i > 0 && i % 40 == 0 { tail.append(t.typed("第 \(i / 40) 轮：接着做")) }
        let r = t.request(base: prev, keep: keep, tail: tail)
        keep += tail.count
        let isError = i % 17 == 5
        let tool = FixtureTranscript.toolUse("big\(i)", name: i % 3 == 0 ? "Read" : "Bash",
                                             input: i % 3 == 0 ? ["file_path": cwd + "/F\(i % 50).swift"] : ["command": "make t\(i % 7)"])
        let a = t.reply(blocks: [tool], usage: FixtureTranscript.usage(input: 10, write1h: 300 + (i % 11) * 40, read: read, output: 40 + i % 9),
                        requestRef: r)
        let o = t.toolResult("big\(i)", isError ? "Exit code 1\nerror" : "ok \(i)", isError: isError ? true : nil)
        read += 300
        tail = [a, o]
        prev = r
    }
    let url = projects.appendingPathComponent("-Users-fixture-Projects-big-app").appendingPathComponent(sessionId + ".jsonl")
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(t.text.utf8).write(to: url)
    return sessionId
}

/// 会话历史窗口的假数据：在 DetailFixture（今天一个窗口、先后两个会话；五天前一个已转成汇总的会话）上再加
/// 昨天一个窗口（一个会话）和今天一个不在任何窗口里的会话
struct HistoryFixture {
    let detail: DetailFixture
    let yesterdayWindow: String
    let looseSession: String
    var engine: TokenEfficiencyEngine { detail.engine }

    static func make(now: Date = Date()) throws -> HistoryFixture {
        let detail = try DetailFixture.make(now: now, retentionDays: 2, extraOldSession: true, extraSessions: { projects in
            let calendar = Calendar.current
            let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now))!.addingTimeInterval(15 * 3600)
            try writeDetailFixtureSecondSession(projects: projects, sessionId: "00000000-0000-4000-8000-00000000d0b1",
                                                cwd: "/Users/fixture/Projects/other-app", start: yesterday.timeIntervalSince1970)
            try writeDetailFixtureSecondSession(projects: projects, sessionId: "00000000-0000-4000-8000-00000000d0c1",
                                                cwd: "/Users/fixture/Projects/sdk-script", start: now.timeIntervalSince1970 - 2 * 3600)
        })
        let calendar = Calendar.current
        let opened = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now))!.addingTimeInterval(15 * 3600 - 60)
        let id = "5151-\(Int(opened.timeIntervalSince1970 * 1000))"
        let w = WindowRecord(id: id, pid: 5151, openedAt: opened, closedAt: opened.addingTimeInterval(3600), closeObserved: true,
                             lastSeenAt: opened.addingTimeInterval(3600), cwd: "/Users/fixture/Projects/other-app", tty: "ttys010",
                             name: "我起的名字", nameSource: nil, kind: "interactive", entrypoint: "cli",
                             sessions: ["00000000-0000-4000-8000-00000000d0b1"])
        try detail.engine.recordWindowsSync([w], at: opened.addingTimeInterval(3600))
        return HistoryFixture(detail: detail, yesterdayWindow: id, looseSession: "00000000-0000-4000-8000-00000000d0c1")
    }

    func cleanup() { detail.cleanup() }
}
