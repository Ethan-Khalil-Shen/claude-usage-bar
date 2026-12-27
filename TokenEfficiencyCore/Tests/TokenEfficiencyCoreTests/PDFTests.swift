import Foundation
import Testing
@testable import TokenEfficiencyCore

/// PDF（`document` 块里的 base64）的计数、分摊和估算标注；结构版本 6→7 的迁移和 PDF 扫描（2026-10-30）。
@Suite("PDF")
struct PDFTests {
    static let pdfData = Data("%PDF-1.4\n%test\n1 0 obj << >> endobj\ntrailer << >>\n%%EOF\n".utf8).base64EncodedString()

    static func pdf() -> [String: Any] {
        ["type": "document", "source": ["type": "base64", "media_type": "application/pdf", "data": pdfData]]
    }

    static func image() -> [String: Any] {
        ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": "iVBORw0KGgo="]]
    }

    /// 一条 user 记录里的几个工具结果（结果内容是块的数组）；返回消息哈希。
    @discardableResult
    static func results(_ t: Transcript, _ items: [(id: String, content: [[String: Any]])]) -> String {
        t.userRecord(items.map { ["type": "tool_result", "tool_use_id": $0.id, "content": $0.content] as [String: Any] },
                     extra: ["toolUseResult": ["type": "text"], "promptId": "p"])
    }

    private func column(_ fx: Fixture, _ sql: String) throws -> [Int?] {
        let db = try SQLiteDB(path: fx.dbURL.path, readOnly: true)
        var out: [Int?] = []
        try db.prepare(sql).rows { out.append($0.optInt(0)) }
        return out
    }

    private func json<T: Encodable>(_ v: T) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return try e.encode(v)
    }

    // MARK: 计数

    @Test("PDF 块单独计数：消息、请求的上下文累计、工具结果；图片不算 PDF；正文里提到的 media_type 不算；样本进“含图片或 PDF”组")
    func counting() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p1 = t.userRecord([Transcript.text("看看这份"), Self.pdf()])
        let r1 = t.request(base: nil, keep: 0, tail: [p1])
        let a1 = t.reply(blocks: [Transcript.toolUse("t1", name: "Read", input: ["file_path": "/tmp/a.pdf"])],
                         usage: Transcript.usage(input: 10, write1h: 3000), requestRef: r1)
        let o1 = Self.results(t, [("t1", [Self.pdf(), Self.pdf(), Transcript.text("2 份")])])
        let r2 = t.request(base: r1, keep: 1, tail: [a1, o1])
        let a2 = t.reply(blocks: [Transcript.text("看完了")], usage: Transcript.usage(input: 10, write1h: 6000, read: 3000),
                         requestRef: r2)
        let p3 = t.typed(#"字段是 "media_type":"application/pdf" 的块"#)
        let r3 = t.request(base: r2, keep: 3, tail: [a2, p3])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 50, read: 9000), requestRef: r3)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()

        func messageDocs(_ h: String) throws -> Int? { try column(fx, "SELECT documents FROM messages WHERE hash = \(Key.hex(h))").first ?? nil }
        func requestDocs(_ id: String) throws -> Int? { try column(fx, "SELECT documents FROM requests WHERE id = \(Key.id(id))").first ?? nil }
        #expect(try messageDocs(p1) == 1)
        #expect(try messageDocs(o1) == 2)
        #expect(try messageDocs(a1) == 0)
        #expect(try messageDocs(p3) == 0)
        #expect(try requestDocs(r1) == 1)
        #expect(try requestDocs(r2) == 3)
        #expect(try requestDocs(r3) == 3)
        #expect(try column(fx, "SELECT result_documents FROM tool_calls WHERE tool_use_id = \(Key.id("t1"))") == [2])
        // 新建的库：不用扫，也没有待扫描的文件
        #expect(try column(fx, "SELECT pdf_scan FROM files") == [0])
        #expect(!engine.pdfScanPending)

        // 图片不算 PDF；PDF 也不算图片
        let mixed = MessageHasher.measure(content: .array([JSONParser.parse(Array(Transcript.json(Self.image()).utf8))!,
                                                           JSONParser.parse(Array(Transcript.json(Self.pdf()).utf8))!]),
                                          role: "user", hash: false).info
        #expect(mixed.images == 1 && mixed.documents == 1)
        // 找 PDF 时的快速筛选：只认 media_type 不是图片、不是空串的；转义过的（正文里提到的）不认
        #expect(TokenEfficiencyEngine.mayContainDocument(Array(Transcript.json(Self.pdf()).utf8)))
        #expect(!TokenEfficiencyEngine.mayContainDocument(Array(Transcript.json(Self.image()).utf8)))
        #expect(!TokenEfficiencyEngine.mayContainDocument(Array(#"{"source":{"type":"base64","media_type":"","data":"x"}}"#.utf8)))
        #expect(!TokenEfficiencyEngine.mayContainDocument(Array(Transcript.json(["text": #"见 "media_type":"application/pdf""#]).utf8)))

        // 三条有回复的请求上下文里都有 PDF：都进“含图片或 PDF”组
        let a = try #require(engine.analysis(sessionId: t.sessionId))
        #expect(a.estimates.pureWithImages.samples == 3)
        #expect(a.estimates.pureWithoutImages.samples == 0)
        #expect(a.estimates.pureUnknownDocuments?.samples == 0)
        // 只有 PDF 的请求不进字符 / token 比值的样本（和图片一样）
        #expect(try column(fx, "SELECT ratio FROM files") == [nil])
        let d = engine.diagnostics()
        #expect(d.requestsWithDocuments == 3 && d.requestsWithUnknownDocuments == 0 && d.sizeTokenSamples == 0)
    }

    @Test("读 PDF 的结果不算死路探索的候选（和图片一样，没法用文字引用）")
    func pdfReadIsNotDeadEnd() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("读一下")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a1 = t.reply(blocks: [Transcript.toolUse("tr", name: "Read", input: ["file_path": "/tmp/spec.pdf"])],
                         usage: Transcript.usage(input: 10, write1h: 500), requestRef: r1)
        let o1 = Self.results(t, [("tr", [Self.pdf()])])
        let r2 = t.request(base: r1, keep: 1, tail: [a1, o1])
        let a2 = t.reply(blocks: [Transcript.text("好的")], usage: Transcript.usage(input: 10, write1h: 3000, read: 500),
                         requestRef: r2)
        let p3 = t.typed("下一个")
        let r3 = t.request(base: r2, keep: 3, tail: [a2, p3])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 50, read: 3500), requestRef: r3)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        #expect(try column(fx, "SELECT explore_keys FROM tool_calls WHERE tool_use_id = \(Key.id("tr"))") == [nil])
        let a = try #require(engine.analysis(sessionId: t.sessionId))
        #expect(!a.judgments.contains { $0.category == .deadEnd })
    }

    // MARK: 分摊（计划第四节“第 6 步之前：PDF”第 2、3 项）

    /// 前面几条不含 PDF 的请求，让文件的字符 / token 比值来自正常的样本（比值约 2.8）；返回最后一条请求和它的回复。
    private func warmUp(_ t: Transcript, rounds: Int = 5) -> (request: String, reply: String, messages: Int, tokens: Int) {
        var base: String?
        var keep = 0
        var tokens = 0
        var tail: [String] = []
        var last = ("", "")
        for i in 0..<rounds {
            let text = "第 \(i) 步：" + String(repeating: "说明", count: 200)
            let p = t.typed(text)
            tail.append(p)
            let r = t.request(base: base, keep: keep, tail: tail)
            keep += tail.count
            // 实际 token 按“字符数 ÷ 2.8”给：这些请求的比值都差不多是 2.8
            let chars = MessageHasher.characters(of: JSONParser.parse(Array(Transcript.json(["content": text, "role": "user"]).utf8))!)
            tokens += chars * 10 / 28 + 60
            let a = t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: tokens - 10), requestRef: r)
            tail = [a]
            base = r
            last = (r, a)
        }
        return (last.0, last.1, keep, tokens)
    }

    /// 一批里有 PDF 时的场景：读一个 PDF、跑一个 Bash（结果约 1000 字符），下一条请求实际多了约 3 万 token；
    /// 之后两条请求都带着这两个结果。`sameMessage` 为 true 时两个结果在同一条消息里。
    private func batchWithPDF(_ fx: Fixture, sameMessage: Bool) throws -> SessionAnalysis {
        let t = Transcript()
        t.shape()
        let w = warmUp(t)
        let p = t.typed("读这两个")
        let r1 = t.request(base: w.request, keep: w.messages, tail: [w.reply, p])
        var n = w.messages + 2
        let a1 = t.reply(blocks: [Transcript.toolUse("tp", name: "Read", input: ["file_path": "/tmp/spec.pdf"]),
                                  Transcript.toolUse("tb", name: "Bash", input: ["command": "make"])],
                         usage: Transcript.usage(input: 10, write1h: w.tokens + 100), requestRef: r1)
        let text = String(repeating: "y", count: 1_000)
        let results: [String] = sameMessage
            ? [Self.results(t, [("tp", [Self.pdf()]), ("tb", [Transcript.text(text)])])]
            : [Self.results(t, [("tp", [Self.pdf()])]), t.toolResult("tb", text)]
        let r2 = t.request(base: r1, keep: n, tail: [a1] + results)
        n += 1 + results.count
        var T = w.tokens + 110 + 30_000
        var prevReply = t.reply(blocks: [Transcript.text("看完了")],
                                usage: Transcript.usage(input: 10, write1h: 30_000, read: w.tokens + 100), requestRef: r2)
        var base = r2
        for i in 0..<2 {
            let pi = t.typed("继续 \(i)")
            let ri = t.request(base: base, keep: n, tail: [prevReply, pi])
            n += 2
            prevReply = t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 40, read: T - 10),
                                requestRef: ri)
            T += 40
            base = ri
        }
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        return try #require(engine.analysis(sessionId: t.sessionId))
    }

    @Test("一批里有 PDF（结果在不同消息里）：不含 PDF 的只给自己的估算，剩下的归 PDF；PDF 结果记成携带并标“估算（含 PDF）”，文字结果不会多分")
    func allocationAcrossMessages() throws {
        let a = try batchWithPDF(try Fixture(), sameMessage: false)
        let carry = a.judgments.filter { $0.category == .contextCarry }
        #expect(carry.count == 1)
        let c = try #require(carry.first)
        #expect(c.records.contains { $0.kind == .toolUse && $0.id == K("tp") })
        #expect(!carry.contains { $0.records.contains { $0.id == K("tb") } })
        #expect(c.estimateNote == SessionClassifier.notePDF)
        #expect(c.detail.contains("之后 2 次有回复的请求"))
        #expect(c.tokens > 2 * 25_000)                     // 约 3 万减去同批其他内容的估算，带了 2 次
        #expect(a.judgments.filter { $0.estimateNote != nil }.count == 1)
    }

    @Test("同一条消息里一个 PDF 结果、一个文字结果：文字结果只给自己的估算，剩下的归 PDF 结果")
    func allocationWithinMessage() throws {
        let a = try batchWithPDF(try Fixture(), sameMessage: true)
        let carry = a.judgments.filter { $0.category == .contextCarry }
        #expect(carry.count == 1)
        let c = try #require(carry.first)
        #expect(c.records.contains { $0.kind == .toolUse && $0.id == K("tp") })
        #expect(c.estimateNote == SessionClassifier.notePDF)
        #expect(c.tokens > 2 * 25_000)
    }

    @Test("被中断请求的记录外估算：新增部分里有 PDF 时标“估算（含 PDF，PDF 部分没算）”，没有的不标")
    func offRecordNote() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let w = warmUp(t)
        let p = t.userRecord([Transcript.text("再看这份"), Self.pdf()])
        let r1 = t.request(base: w.request, keep: w.messages, tail: [w.reply, p])           // 没有回复：被中断
        let p2 = t.typed("算了，不看了")
        let r2 = t.request(base: r1, keep: w.messages + 1, tail: [p2])                      // 去掉了附 PDF 的那条
        let a2 = t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 200, read: w.tokens),
                         requestRef: r2)
        let p3 = t.typed("再来一个")
        let r3 = t.request(base: r2, keep: w.messages + 2, tail: [a2, p3])                  // 没有回复：被中断（没有 PDF）
        let p4 = t.typed("好吧")
        let r4 = t.request(base: r3, keep: w.messages + 3, tail: [p4])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 100, read: w.tokens + 200),
                requestRef: r4)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let a = try #require(engine.analysis(sessionId: t.sessionId))
        let ui = a.judgments.filter { $0.category == .userInterrupt && $0.weighted == 0 }
        let withPDF = try #require(ui.first { $0.requestId == K(r1) })
        let without = try #require(ui.first { $0.requestId == K(r3) })
        #expect(withPDF.estimateNote == SessionClassifier.notePDFNotCounted)
        #expect(withPDF.detail.contains("以前一条有回复请求的实际 token 为基准"))
        #expect(without.estimateNote == nil)
    }

    // MARK: 迁移和 PDF 扫描

    /// 把当前版本的库改成版本 6 的样子（先去掉版本 8 的会话历史，再去掉版本 7 的新字段和 PDF 扫描的记录）。
    private func downgradeToV6(_ fx: Fixture) throws {
        try fx.downgradeToV7()
        let db = try SQLiteDB(path: fx.dbURL.path)
        try db.exec("""
            ALTER TABLE messages DROP COLUMN documents;
            ALTER TABLE requests DROP COLUMN documents;
            ALTER TABLE tool_calls DROP COLUMN result_documents;
            ALTER TABLE files DROP COLUMN pdf_scan;
            DELETE FROM meta WHERE key IN ('pdf_scan_pending', 'pdf_scan_report');
            UPDATE meta SET value = '6' WHERE key = 'schema_version';
            """)
    }

    /// 会话 A：主文件读了一个 PDF、派了子 agent，子 agent 的第一条请求继承了主文件里一条附 PDF 的消息。
    private func sessionWithPDF(_ fx: Fixture) throws -> String {
        let main = Transcript()
        main.shape()
        let p1 = main.typed("读一下这份 PDF，再派个子 agent")
        let r1 = main.request(base: nil, keep: 0, tail: [p1])
        let a1 = main.reply(blocks: [Transcript.toolUse("tp", name: "Read", input: ["file_path": "/tmp/spec.pdf"])],
                            usage: Transcript.usage(input: 10, write1h: 1000), requestRef: r1)
        let op = Self.results(main, [("tp", [Self.pdf()])])
        let r2 = main.request(base: r1, keep: 1, tail: [a1, op])
        let a2 = main.reply(blocks: [Transcript.toolUse("toolu_sub", name: "Agent", input: ["prompt": "x"])],
                            usage: Transcript.usage(input: 10, write1h: 20_000, read: 1000), requestRef: r2)
        let tr = main.toolResult("toolu_sub", "已启动", extra: ["toolUseResult": ["agentId": "s1", "status": "async_launched"]])
        let shared = main.blob(["role": "user", "content": [Transcript.text("附件"), Self.pdf()]])
        let r3 = main.request(base: r2, keep: 3, tail: [a2, tr])
        let a3 = main.reply(blocks: [Transcript.text("等结果")], usage: Transcript.usage(input: 10, write1h: 100, read: 21_000),
                            requestRef: r3)
        let p4 = main.typed("继续")
        let r4 = main.request(base: r3, keep: 5, tail: [a3, p4])
        main.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 50, read: 21_100), requestRef: r4)
        try fx.write(fx.mainURL(main.sessionId), main.text)
        let sub = Transcript(sessionId: main.sessionId, agentId: "s1", start: 1_800_000_100)
        let task = sub.userRecord("子任务")
        let s1 = sub.request(base: nil, keep: 0, tail: [shared, task], ttl1h: false, querySource: "agent:builtin:general-purpose")
        sub.reply(blocks: [Transcript.text("完成")], usage: Transcript.usage(input: 20, write5m: 3000, output: 40), requestRef: s1)
        try fx.write(fx.subagentURL(main.sessionId, "s1"), sub.text)
        try fx.writeMeta(main.sessionId, "s1", ["toolUseId": "toolu_sub", "agentType": "general-purpose", "spawnDepth": 1])
        return main.sessionId
    }

    /// 不含 PDF 的会话（正文里提到 media_type 也不算）。
    private func plainSession(_ fx: Fixture, start: Double = 1_800_000_500) throws -> String {
        let t = Transcript(start: start)
        t.shape()
        let p = t.typed(#"字段 "media_type":"application/pdf" 是什么意思"#)
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a1 = t.reply(blocks: [Transcript.toolUse("tb_\(Int(start))", name: "Bash", input: ["command": "ls"])],
                         usage: Transcript.usage(input: 10, write1h: 800), requestRef: r1)
        let o1 = t.toolResult("tb_\(Int(start))", "a.txt\nb.txt")
        let r2 = t.request(base: r1, keep: 1, tail: [a1, o1])
        t.reply(blocks: [Transcript.text("是 PDF 的类型")], usage: Transcript.usage(input: 10, write1h: 60, read: 800), requestRef: r2)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        return t.sessionId
    }

    private struct Snapshot: Equatable {
        var summary: Data
        var episodes: Data
        var requests: Data
        var analysis: Data
    }

    private func snapshot(_ engine: TokenEfficiencyEngine, _ sid: String) throws -> Snapshot {
        Snapshot(summary: try json(try #require(engine.session(id: sid))), episodes: try json(engine.episodes(sessionId: sid)),
                 requests: try json(engine.requests(sessionId: sid)),
                 analysis: try json(try #require(engine.analysis(sessionId: sid))))
    }

    private func daily(_ engine: TokenEfficiencyEngine) -> [String] {
        engine.dailyUsage(days: 30, now: Date(timeIntervalSince1970: 1_800_100_000)).map { d in
            "\(d.day.timeIntervalSince1970)|" + d.usageByModel.sorted { $0.key < $1.key }
                .map { "\($0.key):\($0.value.input),\($0.value.cacheWrite5m),\($0.value.cacheWrite1h),\($0.value.cacheRead),\($0.value.output)" }
                .joined(separator: ";")
        }
    }

    @Test("迁移 6→7：先备份；已有统计不变，旧行的 PDF 块数记为未知；扫描后和直接用新版解析的结果逐项相同；删掉的文件记为未知、单独列出")
    func migrationAndScan() throws {
        let fx = try Fixture()
        fx.autoStartPDFScan = false
        let a = try sessionWithPDF(fx)
        let b = try plainSession(fx)
        let c = try plainSession(fx, start: 1_800_000_900)

        // 1. 新版直接解析的结果
        var expected: [String: Snapshot] = [:]
        var expectedDaily: [String] = []
        do {
            let engine = try fx.engine()
            engine.backfillSync()
            for sid in [a, b, c] { expected[sid] = try snapshot(engine, sid) }
            expectedDaily = daily(engine)
            let ea = try #require(engine.analysis(sessionId: a))
            #expect(ea.judgments.contains { $0.estimateNote == SessionClassifier.notePDF })
        }
        // 2. 改成版本 6 的样子；C 的文件被 Claude Code 删掉
        try downgradeToV6(fx)
        try FileManager.default.removeItem(at: fx.mainURL(c))

        // 3. 新版打开：先备份，再迁移
        let engine = try fx.engine()
        let backup = fx.dbURL.path + ".bak-v6"
        #expect(FileManager.default.fileExists(atPath: backup))
        do {
            let old = try SQLiteDB(path: backup, readOnly: true)
            var v = ""
            try old.prepare("SELECT value FROM meta WHERE key = 'schema_version'").rows { v = $0.string(0) ?? "" }
            #expect(v == "6")
        }
        #expect(try column(fx, "SELECT value FROM meta WHERE key = 'schema_version'") == [Schema.version])
        #expect(engine.pdfScanPending)
        #expect(try column(fx, "SELECT COUNT(*) FROM files WHERE pdf_scan IS NULL") == [4])
        #expect(try column(fx, "SELECT COUNT(*) FROM messages WHERE documents IS NOT NULL") == [0])
        // 迁移本身不改已有的统计：会话、episode、请求、按天用量逐项相同
        for sid in [a, b, c] {
            let s = try snapshot(engine, sid)
            #expect(s.summary == expected[sid]?.summary)
            #expect(s.episodes == expected[sid]?.episodes)
            #expect(s.requests == expected[sid]?.requests)
        }
        #expect(daily(engine) == expectedDaily)
        // 扫描前：样本都在“PDF 未知”组，没有标注（分摊照旧，当作没有 PDF）
        let beforeA = try #require(engine.analysis(sessionId: a))
        #expect((beforeA.estimates.pureUnknownDocuments?.samples ?? 0) > 0)
        #expect(beforeA.estimates.pureWithoutImages.samples == 0)
        #expect(beforeA.judgments.allSatisfy { $0.estimateNote == nil })
        // 诊断：文件还在、块数未知的行，扫描前都在待扫描的文件里（C 的文件已删，不算）
        let dBefore = engine.diagnostics()
        #expect(dBefore.unknownDocumentRowsInExistingFiles > 0)
        #expect(dBefore.unknownDocumentRowsInExistingFiles == dBefore.unknownDocumentRowsPendingScan)

        // 4. PDF 扫描
        let r = engine.pdfScanSync()
        #expect(r.isFinished && !engine.pdfScanPending)
        #expect(r.pendingFilesAtStart == 4 && r.sessions == 3 && r.runs == 1 && r.errors == 0)
        #expect(r.sessionsReparsed == 1 && r.filesReparsed == 2 && r.filesWithDocuments == 1)
        #expect(r.sessionsWithoutDocuments == 1)                    // B；C 的文件全删了，两边都不算
        #expect(r.filesMissing == 1 && r.sessionsWithMissingFiles == 1)
        #expect(r.cpuSeconds >= 0 && r.wallSeconds >= 0 && r.bytesRead > 0)
        #expect(engine.pdfScanReport() == r)
        // A、B：和直接用新版解析的结果逐项相同（分析缓存也跟着失效了）
        for sid in [a, b] { #expect(try snapshot(engine, sid) == expected[sid]) }
        // 子 agent 继承来的 PDF 也算上了
        let subDocs = try column(fx, """
            SELECT q.documents FROM requests q JOIN files f ON f.id = q.file_id WHERE f.kind = 'subagent'
            """)
        #expect(subDocs == [1])
        // C：文件删了，PDF 块数未知（不是 0），样本单独列出；会话、episode、请求还是原来的
        #expect(try column(fx, """
            SELECT f.pdf_scan FROM files f WHERE f.session_id = '\(c)'
            """) == [-1])
        #expect(try column(fx, """
            SELECT COUNT(*) FROM messages m JOIN files f ON f.id = m.file_id WHERE f.session_id = '\(c)' AND m.documents IS NOT NULL
            """) == [0])
        let sc = try snapshot(engine, c)
        #expect(sc.summary == expected[c]?.summary && sc.episodes == expected[c]?.episodes && sc.requests == expected[c]?.requests)
        let ac = try #require(engine.analysis(sessionId: c))
        #expect((ac.estimates.pureUnknownDocuments?.samples ?? 0) == 2 && ac.estimates.pureWithoutImages.samples == 0)
        #expect(engine.diagnostics().requestsWithUnknownDocuments == 2)
        // 扫完：文件还在、块数未知的行为 0（C 的那些在已删的文件里，不算）
        #expect(engine.diagnostics().unknownDocumentRowsInExistingFiles == 0)
        #expect(daily(engine) == expectedDaily)
    }

    @Test("PDF 扫描可以中断：停下后没扫的会话留着，下次接着扫；新建的库没有要扫的")
    func scanIsInterruptible() throws {
        let fx = try Fixture()
        fx.autoStartPDFScan = false
        let ids = try [1_800_000_500.0, 1_800_000_700, 1_800_000_900].map { try plainSession(fx, start: $0) }
        do {
            let engine = try fx.engine()
            engine.backfillSync()
            let fresh = engine.pdfScanSync()
            #expect(fresh.isFinished && fresh.startedAt == nil && engine.pdfScanReport() == nil)
        }
        try downgradeToV6(fx)
        let engine = try fx.engine()
        let sem = DispatchSemaphore(value: 0)
        var first = PDFScanReport()
        engine.startPDFScan(progress: { _ in engine.stopPDFScan() }) { r in
            first = r
            sem.signal()
        }
        sem.wait()
        #expect(!first.isFinished && first.sessions == 1 && first.runs == 1)
        #expect(engine.pdfScanPending)
        #expect(try column(fx, "SELECT COUNT(*) FROM files WHERE pdf_scan IS NULL") == [2])
        let second = engine.pdfScanSync()
        #expect(second.isFinished && second.sessions == 3 && second.runs == 2 && second.sessionsWithoutDocuments == 3)
        #expect(!engine.pdfScanPending)
        #expect(try column(fx, "SELECT COUNT(*) FROM requests WHERE documents IS NULL") == [0])
        #expect(ids.count == 3)
    }

    @Test("扫描把会话补成 0 之后，正在写的会话里新来的请求不会记成未知；已经留下的未知下次扫描时自动补上；真的未知（文件已删）不会反复扫")
    func cachedAnalyzerAfterZeroing() throws {
        let fx = try Fixture()
        fx.autoStartPDFScan = false
        let t = Transcript()
        t.shape()
        let p1 = t.typed("第一条")
        let r1 = t.request(base: nil, keep: 0, tail: [p1])
        let a1 = t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 100), requestRef: r1)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let gone = try plainSession(fx, start: 1_800_000_900)          // 之后被删掉：块数是真的未知
        do {
            let e = try fx.engine()
            e.backfillSync()
        }
        try downgradeToV6(fx)
        try FileManager.default.removeItem(at: fx.mainURL(gone))
        // 迁移之后、扫描之前先读到新内容：这个文件的解析器留在内存里（10 分钟内写过的文件），载入的是“未知”的旧行
        let p2 = t.typed("第二条")
        let r2 = t.request(base: r1, keep: 1, tail: [a1, p2])
        let a2 = t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 50, read: 100), requestRef: r2)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        func docs(_ id: String) throws -> [Int?] { try column(fx, "SELECT documents FROM requests WHERE id = \(Key.id(id))") }
        #expect(try docs(r2) == [nil])                                   // 扫描前：未知
        let first = engine.pdfScanSync()
        #expect(first.isFinished && first.sessionsWithoutDocuments == 1 && first.filesMissing == 1)
        #expect(try docs(r2) == [0])
        // 补 0 之后同一个会话又来了新请求：不能再记成未知
        let p3 = t.typed("第三条")
        let r3 = t.request(base: r2, keep: 3, tail: [a2, p3])
        t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 10, write1h: 50, read: 150), requestRef: r3)
        try fx.write(fx.mainURL(t.sessionId), t.text)
        engine.refreshSync()
        #expect(try docs(r3) == [0])
        // 装好的版本留下的未知（这里直接改库模拟）：下次扫描时这个文件重新扫，补上
        try SQLiteDB(path: fx.dbURL.path).exec("UPDATE requests SET documents = NULL WHERE id = \(Key.id(r3))")
        let stale = engine.diagnostics()
        #expect(stale.unknownDocumentRowsInExistingFiles == 1 && stale.unknownDocumentRowsPendingScan == 0)   // 诊断报出来
        let second = engine.pdfScanSync()
        #expect(second.isFinished && second.runs == 2 && second.filesRescanned == 1)
        #expect(try docs(r3) == [0])
        // 被删掉的会话：块数是真的未知，不会因此反复扫
        let third = engine.pdfScanSync()
        #expect(third.isFinished && third.runs == 2 && third.filesRescanned == 1 && !engine.pdfScanPending)
        #expect(engine.diagnostics().unknownDocumentRowsInExistingFiles == 0)
        #expect(try column(fx, """
            SELECT COUNT(*) FROM requests q JOIN files f ON f.id = q.file_id WHERE f.session_id = '\(gone)' AND q.documents IS NULL
            """) == [2])
    }

    @Test("事务可以嵌套：里层失败只回滚里层；外层失败连里层一起回滚（扫描把一个会话的重置和重新解析放在一个事务里）")
    func nestedTransactions() throws {
        let fx = try Fixture()
        let db = try SQLiteDB(path: fx.dbURL.path)
        try db.exec("CREATE TABLE t(x INTEGER)")
        struct Boom: Error {}
        var innerFailed = false, outerFailed = false
        try db.transaction {
            try db.exec("INSERT INTO t VALUES (1)")
            try db.transaction { try db.exec("INSERT INTO t VALUES (2)") }
            do {
                try db.transaction {
                    try db.exec("INSERT INTO t VALUES (3)")
                    throw Boom()
                }
            } catch is Boom { innerFailed = true }
        }
        do {
            try db.transaction {
                try db.exec("INSERT INTO t VALUES (4)")
                try db.transaction { try db.exec("INSERT INTO t VALUES (5)") }
                throw Boom()
            }
        } catch is Boom { outerFailed = true }
        #expect(innerFailed && outerFailed)
        var rows: [Int] = []
        try db.prepare("SELECT x FROM t ORDER BY x").rows { rows.append($0.int(0)) }
        #expect(rows == [1, 2])
    }

    @Test("回填结束后自动开始 PDF 扫描（App 的用法）")
    func autoStartAfterBackfill() throws {
        let fx = try Fixture()
        _ = try plainSession(fx)
        do {
            let engine = try fx.engine()
            engine.backfillSync()
        }
        try downgradeToV6(fx)
        let engine = try fx.engine()          // autoStartPDFScan 默认打开
        #expect(engine.pdfScanPending)
        engine.backfillSync()
        let r = engine.pdfScanSync()          // 已经在扫的话，等这一轮结束
        #expect(r.isFinished && !engine.pdfScanPending && r.sessions == 1)
    }
}
