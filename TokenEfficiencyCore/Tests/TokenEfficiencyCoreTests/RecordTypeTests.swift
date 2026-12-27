import Foundation
import Testing
@testable import TokenEfficiencyCore

/// 记录类型（2026-11-06 加）：认识但不存的类型直接跳过，不算「未识别类型」；没见过的类型照样算进去。
/// 真实数据测试（ReconstructionTests）要求「未识别类型」是 0，这条门槛不改：Claude Code 再加新类型时还会报出来。
@Suite("记录类型")
struct RecordTypeTests {
    /// session-owner 的样子：字段和真实记录一样，只有这四个，没有用量。
    private static func sessionOwner(account: String, organization: String, session: String) -> [String: Any] {
        ["type": "session-owner", "accountUuid": account, "organizationUuid": organization, "sessionId": session]
    }

    /// 一轮对话：输入、请求、带用量的回复
    private static func oneTurn(_ t: Transcript) {
        t.shape()
        let p = t.typed("输入")
        let r = t.request(base: nil, keep: 0, tail: [p])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 100, write1h: 1000, output: 30),
                requestRef: r)
    }

    /// 库里所有表、所有列的值，按文字、整数、二进制分开收集（查某个 ID 有没有落库用）
    private static func allValues(_ dbURL: URL) throws -> (texts: [String], ints: Set<Int64>, blobs: [Data]) {
        let db = try SQLiteDB(path: dbURL.path)
        var tables: [String] = []
        try db.prepare("SELECT name FROM sqlite_master WHERE type = 'table'").rows { r in
            if let name = r.string(0) { tables.append(name) }
        }
        var texts: [String] = [], ints = Set<Int64>(), blobs: [Data] = []
        for table in tables {
            var columns: [String] = []
            try db.prepare("PRAGMA table_info(\"\(table)\")").rows { r in
                if let name = r.string(1) { columns.append(name) }
            }
            for column in columns {
                try db.prepare("SELECT typeof(\"\(column)\"), \"\(column)\" FROM \"\(table)\"").rows { r in
                    switch r.string(0) {
                    case "text": if let s = r.string(1) { texts.append(s) }
                    case "integer": ints.insert(Int64(r.int(1)))
                    case "blob": if let d = r.data(1) { blobs.append(d) }
                    default: break
                    }
                }
            }
        }
        return (texts, ints, blobs)
    }

    /// 这个 ID 以任何形式出现在库里：原文（文字里、二进制里），或者库里用的 64 位键（整数列里、二进制里的大端或小端 8 字节）
    private static func stored(_ id: String, in values: (texts: [String], ints: Set<Int64>, blobs: [Data])) -> Bool {
        let keys = [Key.id(id), Key.hex(id)]
        let raw = Data(id.utf8)
        let keyBytes = keys.flatMap { k -> [Data] in
            let v = UInt64(bitPattern: k)
            return [withUnsafeBytes(of: v.bigEndian) { Data($0) }, withUnsafeBytes(of: v.littleEndian) { Data($0) }]
        }
        return values.texts.contains { $0.contains(id) }
            || keys.contains { values.ints.contains($0) }
            || values.blobs.contains { blob in blob.range(of: raw) != nil || keyBytes.contains { blob.range(of: $0) != nil } }
    }

    @Test("session-owner（Claude Code 2.1.317 起）：认识、跳过，不算未识别；账号、组织、会话三个 ID 都不落库；用量和对账不受影响")
    func sessionOwnerSkipped() throws {
        let fx = try Fixture()
        let t = Transcript()
        // 三个 ID 用这次新造的值；会话 ID 故意和文件的不同（真实记录里它就是文件的会话 ID），库里出现哪一个都查得出来。
        // 和真实文件一样放在开头，中间再来一条（真实文件里会反复出现）
        let account = UUID().uuidString.lowercased(), organization = UUID().uuidString.lowercased()
        let ownerSession = UUID().uuidString.lowercased()
        t.raw(Self.sessionOwner(account: account, organization: organization, session: ownerSession))
        Self.oneTurn(t)
        t.raw(Self.sessionOwner(account: account, organization: organization, session: ownerSession))
        try fx.write(fx.mainURL(t.sessionId), t.text)

        let engine = try fx.engine()
        engine.backfillSync()
        let d = engine.diagnostics()
        #expect(d.unknownRecordTypes == 0)
        #expect(d.badLines == 0)
        #expect(d.lines == t.lines.count)          // 两条 session-owner 也算进行数（只数，不存内容）
        #expect(d.requests == 1)

        let s = try #require(engine.session(id: t.sessionId))
        #expect(s.mainUsage.input == 100)
        #expect(s.mainUsage.cacheWrite1h == 1000)
        #expect(s.mainUsage.output == 30)
        #expect(s.reconciliation.holds)

        let values = try Self.allValues(fx.dbURL)
        #expect(Self.stored(t.sessionId, in: values))          // 对照：文件本身的会话 ID 在库里，说明这样查得到
        #expect(!Self.stored(account, in: values))
        #expect(!Self.stored(organization, in: values))
        #expect(!Self.stored(ownerSession, in: values))
    }

    @Test("2026-12-17 认识的 5 种（data-flow-records 等）：认识、跳过，不算未识别；里面的账号、会话、链接都不落库；用量和对账不受影响")
    func newTypes261217Skipped() throws {
        let fx = try Fixture()
        let t = Transcript()
        // 字段和本机真实记录一样（值是这次新造的）；会话 ID 故意和文件的不同，库里出现就查得出来
        let other = UUID().uuidString.lowercased(), parent = UUID().uuidString.lowercased()
        let account = UUID().uuidString.lowercased(), artifact = UUID().uuidString.lowercased()
        let prURL = "https://example.invalid/pr/\(UUID().uuidString.lowercased())"
        t.raw(["type": "data-flow-records", "v": 1, "sessionId": other, "records": [] as [Any]])
        t.raw(["type": "api-request-route", "provider": "firstParty", "credential": "oauth", "sessionId": other])
        Self.oneTurn(t)
        t.raw(["type": "derived-from", "v": 1, "sessionId": other, "sessions": [["sessionId": parent]]])
        t.raw(["type": "artifact-autoreact-ledger", "v": 1, "sessionId": other, "accountUuid": account,
               "artifacts": [artifact: ["seen": 1]]])
        t.raw(["type": "pr-link", "sessionId": other, "prNumber": 4242, "prUrl": prURL, "prRepository": "example/repo",
               "timestamp": "2026-12-17T10:00:00.000Z"])
        try fx.write(fx.mainURL(t.sessionId), t.text)

        let engine = try fx.engine()
        engine.backfillSync()
        let d = engine.diagnostics()
        #expect(d.unknownRecordTypes == 0)
        #expect(d.badLines == 0)
        #expect(d.lines == t.lines.count)          // 5 条也算进行数（只数，不存内容）
        #expect(d.requests == 1)

        let s = try #require(engine.session(id: t.sessionId))
        #expect(s.mainUsage.input == 100)
        #expect(s.mainUsage.cacheWrite1h == 1000)
        #expect(s.mainUsage.output == 30)
        #expect(s.reconciliation.holds)

        let values = try Self.allValues(fx.dbURL)
        #expect(Self.stored(t.sessionId, in: values))          // 对照：文件本身的会话 ID 在库里，说明这样查得到
        for id in [other, parent, account, artifact] { #expect(!Self.stored(id, in: values)) }
        #expect(!values.texts.contains { $0.contains(prURL) })
    }

    @Test("没见过的新类型仍然算进「未识别类型」；同一个文件里的 session-owner 不算")
    func unknownTypeStillCounted() throws {
        let fx = try Fixture()
        let t = Transcript()
        Self.oneTurn(t)
        t.raw(["type": "made-up-future-record", "sessionId": t.sessionId, "note": "测试里虚构的类型"])
        t.raw(Self.sessionOwner(account: UUID().uuidString.lowercased(), organization: UUID().uuidString.lowercased(),
                                session: t.sessionId))
        t.raw(["type": "made-up-future-record", "sessionId": t.sessionId])
        try fx.write(fx.mainURL(t.sessionId), t.text)

        let engine = try fx.engine()
        engine.backfillSync()
        let d = engine.diagnostics()
        #expect(d.unknownRecordTypes == 2)
        #expect(d.badLines == 0)
        let s = try #require(engine.session(id: t.sessionId))
        #expect(s.mainUsage.output == 30)                      // 未识别的照样跳过，不影响用量
    }
}
