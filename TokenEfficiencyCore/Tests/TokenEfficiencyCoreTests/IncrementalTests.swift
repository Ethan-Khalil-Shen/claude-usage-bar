import Foundation
import Testing
@testable import TokenEfficiencyCore

@Suite("增量读取")
struct IncrementalTests {
    /// 一个两轮的小会话。
    private func session(input: Int = 10) -> Transcript {
        let t = Transcript()
        t.shape()
        let p = t.typed("你好")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        let a = t.reply(blocks: [Transcript.text("在"), Transcript.toolUse("t1")],
                        usage: Transcript.usage(input: input, output: 5), requestRef: r1)
        let tr = t.toolResult("t1", "ok")
        let r2 = t.request(base: r1, keep: 1, tail: [a, tr])
        t.reply(blocks: [Transcript.text("完成")], usage: Transcript.usage(input: input, output: 7), requestRef: r2)
        return t
    }

    @Test("最后一行没写完时不读，写完后只算一次")
    func partialLine() throws {
        let fx = try Fixture()
        let t = session()
        let full = t.text
        let url = fx.mainURL(t.sessionId)
        // 切在倒数第二行的中间
        let lines = t.lines
        let head = lines.dropLast(2).map { $0 + "\n" }.joined()
        let half = lines[lines.count - 2]
        let cut = half.index(half.startIndex, offsetBy: half.count / 2)
        try fx.write(url, head + half[..<cut])
        let engine = try fx.engine()
        engine.backfillSync()
        let before = engine.diagnostics()
        #expect(before.lines == lines.count - 2)
        try fx.write(url, String(full.dropFirst((head + half[..<cut]).count)), append: true)
        engine.refreshSync()
        let after = engine.diagnostics()
        #expect(after.lines == lines.count)
        #expect(after.badLines == 0)
        let s = try #require(engine.session(id: t.sessionId))
        #expect(s.reconciliation.claudeReplies == 2)
        #expect(s.mainUsage.input == 20)
        #expect(s.reconciliation.holds)
    }

    @Test("文件变短：丢掉这个文件的结果，从头解析，不重复计")
    func shrunk() throws {
        let fx = try Fixture()
        let t = session(input: 10)
        let url = fx.mainURL(t.sessionId)
        try fx.write(url, t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        #expect(try #require(engine.session(id: t.sessionId)).mainUsage.input == 20)
        // 原地改写成一个更短的版本（同一个 inode）
        let short = Transcript(sessionId: t.sessionId)
        let p = short.typed("短")
        let r = short.request(base: nil, keep: 0, tail: [p])
        short.reply(blocks: [Transcript.text("一")], usage: Transcript.usage(input: 3, output: 1), requestRef: r)
        let h = try FileHandle(forWritingTo: url)
        try h.truncate(atOffset: 0)
        try h.write(contentsOf: Data(short.text.utf8))
        try h.close()
        engine.refreshSync()
        let s = try #require(engine.session(id: t.sessionId))
        #expect(s.reconciliation.claudeReplies == 1)
        #expect(s.mainUsage.input == 3)
        #expect(engine.diagnostics().lines == short.lines.count)
    }

    @Test("文件被换掉（inode 变了）：从头解析新文件")
    func replaced() throws {
        let fx = try Fixture()
        let t = session(input: 10)
        let url = fx.mainURL(t.sessionId)
        try fx.write(url, t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        // 写到临时文件再改名覆盖：新 inode，而且比原来长
        let bigger = session(input: 100)
        let other = Transcript(sessionId: t.sessionId)
        for l in bigger.lines { other.add(try #require(try JSONSerialization.jsonObject(with: Data(l.utf8)) as? [String: Any])) }
        let p = other.typed("再来一条")
        let r = other.request(base: nil, keep: 0, tail: [p])
        other.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(input: 1, output: 1), requestRef: r)
        let tmp = url.deletingLastPathComponent().appendingPathComponent("tmp.swap")
        try Data(other.text.utf8).write(to: tmp)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        engine.refreshSync()
        let s = try #require(engine.session(id: t.sessionId))
        #expect(s.reconciliation.claudeReplies == 3)
        #expect(s.mainUsage.input == 201)
        #expect(engine.diagnostics().lines == other.lines.count)
    }

    @Test("订阅：有新数据时回调，带上变化的会话")
    func subscription() throws {
        let fx = try Fixture()
        let t = session()
        let url = fx.mainURL(t.sessionId)
        try fx.write(url, t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let sem = DispatchSemaphore(value: 0)
        var got: ChangeSet?
        let queue = DispatchQueue(label: "test.subscriber")
        let sub = engine.subscribe(on: queue) { c in
            got = c
            sem.signal()
        }
        defer { sub.cancel() }
        let more = Transcript(sessionId: t.sessionId, start: 1_900_000_000)
        let p = more.typed("新的输入")
        let r = more.request(base: nil, keep: 0, tail: [p])
        more.reply(blocks: [Transcript.text("嗯")], usage: Transcript.usage(input: 1, output: 1), requestRef: r)
        try fx.write(url, more.text, append: true)
        engine.refresh()
        #expect(sem.wait(timeout: .now() + 5) == .success)
        #expect(got?.sessionIds == [t.sessionId])
        #expect(got?.newReplies == 1)
        #expect(got?.newRequests == 1)
    }

    @Test("回填进行中再调用一次同步回填：等这一轮结束后一起返回，不会卡住")
    func concurrentBackfill() throws {
        let fx = try Fixture()
        for _ in 0..<5 {
            let t = session()
            try fx.write(fx.mainURL(t.sessionId), t.text)
        }
        let engine = try fx.engine()
        engine.startBackfill()
        let p = engine.backfillSync()
        #expect(p.isFinished)
        #expect(engine.sessions().count == 5)
    }

    @Test("进行中的会话：最后一条请求还没回复时算“进行中”，不算中断或 API 报错；回复写入后改为有回复")
    func inFlightIncremental() throws {
        let fx = try Fixture()
        let t = Transcript()
        let url = fx.mainURL(t.sessionId)
        var mark = 0
        func appendNew() throws {
            try fx.write(url, t.lines[mark...].map { $0 + "\n" }.joined(), append: mark > 0)
            mark = t.lines.count
        }
        t.shape()
        let p = t.typed("开始")
        let r1 = t.request(base: nil, keep: 0, tail: [p])
        try appendNew()
        fx.live = [t.sessionId]
        let engine = try fx.engine()
        engine.backfillSync()
        func counts() throws -> RequestCounts { try #require(engine.session(id: t.sessionId)).reconciliation.requests }

        // 1. 模型还在生成：进行中
        var c = try counts()
        #expect(c.inFlight == 1 && c.interrupted == 0 && c.apiError == 0 && c.retry == 0)
        #expect(engine.requests(sessionId: t.sessionId).last?.status == .inFlight)

        // 2. 期间写入了别的记录（附件、排队操作）：仍然是进行中
        t.raw(["type": "attachment", "sessionId": t.sessionId, "timestamp": "2027-01-15T08:00:00.000Z"])
        t.raw(["type": "queue-operation", "operation": "enqueue", "sessionId": t.sessionId])
        try appendNew()
        engine.refreshSync()
        c = try counts()
        #expect(c.inFlight == 1 && c.interrupted == 0 && c.apiError == 0)

        // 3. 回复写进来：改为有回复
        let a = t.reply(blocks: [Transcript.text("好")], usage: Transcript.usage(), requestRef: r1)
        try appendNew()
        engine.refreshSync()
        c = try counts()
        #expect(c.answered == 1 && c.inFlight == 0 && c.interrupted == 0)

        // 4. 进程还在，但文件超过 10 分钟没有写入：暂时按中断显示（库里仍是未判定）
        let r2 = t.request(base: r1, keep: 1, tail: [a])
        try appendNew()
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-660)], ofItemAtPath: url.path)
        engine.refreshSync()
        c = try counts()
        #expect(c.inFlight == 0 && c.interrupted == 1 && c.apiError == 0)

        // 5. 之后回复写进来：改为有回复，不会留下中断
        #expect(engine.requests(sessionId: t.sessionId).last?.id == K(r2))     // 对外的请求 ID 是键
        t.reply(blocks: [Transcript.text("完成")], usage: Transcript.usage(), requestRef: r2)
        try appendNew()
        engine.refreshSync()
        c = try counts()
        #expect(c.answered == 2 && c.inFlight == 0 && c.interrupted == 0 && c.apiError == 0)
        #expect(try #require(engine.session(id: t.sessionId)).reconciliation.holds)
    }

    @Test("会话进程已经退出：最后一条没回复的请求算中断")
    func openRequestAfterExit() throws {
        let fx = try Fixture()
        let t = Transcript()
        t.shape()
        let p = t.typed("开始")
        t.request(base: nil, keep: 0, tail: [p])
        try fx.write(fx.mainURL(t.sessionId), t.text)
        fx.live = []
        let engine = try fx.engine()
        engine.backfillSync()
        let c = try #require(engine.session(id: t.sessionId)).reconciliation.requests
        #expect(c.interrupted == 1 && c.inFlight == 0 && c.apiError == 0)
    }

    @Test("没有新数据时刷新什么都不做")
    func idleRefresh() throws {
        let fx = try Fixture()
        let t = session()
        try fx.write(fx.mainURL(t.sessionId), t.text)
        let engine = try fx.engine()
        engine.backfillSync()
        let c = engine.refreshSync()
        #expect(c.isEmpty)
        #expect(c.filesProcessed == 0)
        #expect(c.bytesRead == 0)
    }
}
