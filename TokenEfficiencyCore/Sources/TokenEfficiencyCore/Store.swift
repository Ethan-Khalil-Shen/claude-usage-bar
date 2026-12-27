import Foundation

/// 库结构。只存数字、哈希、ID、斜杠命令名和命中的纠正说法，不存对话原文。
/// 哈希和 ID 存成 64 位整数（`Key`）；只有回复的 message.id / requestId 原文各留一份，给计费对账（`replies()`）用。
/// 结构版本 8 起（会话历史，2026-10-31 用户同意）另存几样文字：改过的文件名（只有文件名，不含路径）、每个会话第一条亲手输入的
/// 前 60 个字（不含粘贴内容）、窗口名字（登记文件里 Claude Code 的会话名）、生成的摘要（标“推断”）。
/// 2026-11-08 起（不升结构版本，见 `reviewSQL`）还存手动评审的结果：结论、问题和依据、模型自己的失误、改写、CLAUDE.md 建议
/// （模型写的，常引用 prompt 的原文），和没成功的 claude 调用的提示。除此之外仍不存对话原文。
enum Schema {
    static let version = 8
    /// 能直接迁移的最旧版本：更旧的（只在开发时出现过）备份后重建。
    static let oldestMigratable = 6

    static let sql = """
    PRAGMA auto_vacuum=INCREMENTAL;
    PRAGMA journal_mode=WAL;
    PRAGMA synchronous=NORMAL;
    PRAGMA cache_size=-2000;
    CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
    CREATE TABLE IF NOT EXISTS files(
      id INTEGER PRIMARY KEY,
      path TEXT NOT NULL UNIQUE,
      kind TEXT NOT NULL,
      session_id TEXT NOT NULL,
      agent_id TEXT,
      project_dir TEXT,
      parent_tool_use_id TEXT,
      parent_agent_id TEXT,
      agent_type TEXT,
      device INTEGER DEFAULT 0, inode INTEGER DEFAULT 0, size INTEGER DEFAULT 0, offset INTEGER DEFAULT 0, mtime REAL,
      lines INTEGER DEFAULT 0, bad_lines INTEGER DEFAULT 0, long_lines INTEGER DEFAULT 0, unknown_types INTEGER DEFAULT 0,
      ratio REAL,
      -- PDF 扫描（结构版本 7 起）：NULL 待扫描（版本 6 的旧行）；0 不用扫（新文件，或扫过没有 PDF）；
      -- 1 有 PDF，已重新解析；-1 文件已删除（或会话已转成汇总），各行的 PDF 块数未知
      pdf_scan INTEGER DEFAULT 0);
    CREATE INDEX IF NOT EXISTS files_session ON files(session_id);
    -- 解析状态单独一张表：会话转成汇总时整行删掉，空出整页（放在 files 里删掉后页会一直半空）
    CREATE TABLE IF NOT EXISTS file_states(file_id INTEGER PRIMARY KEY, state BLOB);
    CREATE TABLE IF NOT EXISTS sessions(
      session_id TEXT PRIMARY KEY, project_dir TEXT, cwd TEXT, title TEXT, first_ts REAL, last_ts REAL,
      pruned INTEGER DEFAULT 0, owner_gen INTEGER DEFAULT 0,
      -- 结构版本 8 起：第一条亲手输入的前 60 个字（`FirstPrompt`），解析时存，会话转成汇总后也留着
      first_prompt TEXT);
    CREATE TABLE IF NOT EXISTS replies(
      file_id INTEGER NOT NULL, mid INTEGER NOT NULL, message_id TEXT, request_ref INTEGER, request_id TEXT,
      sidechain INTEGER, family TEXT, owned INTEGER, model TEXT, ts REAL, lines INTEGER,
      input INTEGER, cache_5m INTEGER, cache_1h INTEGER, cache_read INTEGER, output INTEGER, thinking INTEGER,
      web_search INTEGER, web_fetch INTEGER, speed TEXT, geo TEXT, stop_reason TEXT, error TEXT, cache_miss TEXT,
      episode INTEGER, cc_total INTEGER, has_usage INTEGER, line_session TEXT, line_agent TEXT,
      ref_foreign INTEGER DEFAULT 0, no_request INTEGER DEFAULT 0,
      PRIMARY KEY(file_id, mid)) WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS replies_mid ON replies(mid);
    -- requestRef 不在本文件的 Claude 回复（fork 副本，或 fork 子 agent 自己的回复）：每读完一批新数据核对一次归属
    CREATE INDEX IF NOT EXISTS replies_foreign ON replies(ref_foreign) WHERE ref_foreign = 1;
    CREATE TABLE IF NOT EXISTS requests(
      id INTEGER NOT NULL PRIMARY KEY, file_id INTEGER NOT NULL, seq INTEGER, ts REAL, query_source TEXT, model TEXT,
      digest INTEGER, shape_hash INTEGER, base INTEGER, keep INTEGER, tail INTEGER, tail_hashes BLOB, messages INTEGER,
      dropped INTEGER, chars INTEGER, shape_chars INTEGER, images INTEGER, image_tokens INTEGER, unresolved INTEGER,
      cc_valid INTEGER, ttl INTEGER, status TEXT, reply_mid INTEGER, episode INTEGER,
      documents INTEGER) WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS requests_file ON requests(file_id, seq);
    CREATE TABLE IF NOT EXISTS messages(
      file_id INTEGER NOT NULL, hash INTEGER NOT NULL, source TEXT, role TEXT, chars INTEGER, images INTEGER,
      image_tokens INTEGER, blocks INTEGER, tool_ids BLOB, presence INTEGER DEFAULT 0, documents INTEGER,
      PRIMARY KEY(file_id, hash)) WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS messages_hash ON messages(hash);
    CREATE TABLE IF NOT EXISTS shapes(
      file_id INTEGER NOT NULL, hash INTEGER NOT NULL, chars INTEGER, system_blocks INTEGER, tools INTEGER,
      PRIMARY KEY(file_id, hash)) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS episodes(
      session_id TEXT NOT NULL, idx INTEGER NOT NULL, kind TEXT, command TEXT, prompt_uuid INTEGER, prompt_id TEXT,
      start_ts REAL, end_ts REAL, prompt_chars INTEGER DEFAULT 0, system_turns INTEGER DEFAULT 0,
      interjections INTEGER DEFAULT 0, prompt_offset INTEGER, correction TEXT, weak_signal TEXT, prompt_hash INTEGER,
      PRIMARY KEY(session_id, idx)) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS tool_calls(
      file_id INTEGER NOT NULL, tool_use_id INTEGER NOT NULL, name TEXT, mid INTEGER, request_ref INTEGER,
      owned INTEGER, episode INTEGER, target_hash INTEGER, is_error INTEGER, denial TEXT, rci INTEGER,
      result_chars INTEGER, result_images INTEGER, result_image_tokens INTEGER, result_hash INTEGER,
      ts REAL, offset INTEGER, read_key INTEGER, explore TEXT, explore_keys INTEGER, referenced INTEGER,
      result_documents INTEGER,
      PRIMARY KEY(file_id, tool_use_id)) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS edits(
      file_id INTEGER NOT NULL, tool_use_id INTEGER NOT NULL, ts REAL, path_hash INTEGER, kind TEXT, added BLOB,
      removed BLOB,
      -- 结构版本 8 起：改的文件的文件名（不含路径），解析时存
      file_name TEXT,
      PRIMARY KEY(file_id, tool_use_id)) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS session_rollups(
      session_id TEXT PRIMARY KEY, summary BLOB, analysis BLOB, hourly BLOB, pruned_at REAL,
      -- 结构版本 8 起：只有明细才算得出的会话历史数字（`FrozenHistory`），转成汇总时冻结
      history BLOB);
    CREATE TABLE IF NOT EXISTS usage_rollups(
      hour INTEGER NOT NULL, model TEXT NOT NULL, input INTEGER DEFAULT 0, cache_5m INTEGER DEFAULT 0,
      cache_1h INTEGER DEFAULT 0, cache_read INTEGER DEFAULT 0, output INTEGER DEFAULT 0, thinking INTEGER DEFAULT 0,
      PRIMARY KEY(hour, model)) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS ledgers(
      file_id INTEGER NOT NULL, offset INTEGER NOT NULL, session_id TEXT, start_time REAL, total_cost REAL, models BLOB,
      written_before REAL,
      PRIMARY KEY(file_id, offset)) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS commands(
      file_id INTEGER NOT NULL, uuid INTEGER NOT NULL, ts REAL, name TEXT, triggered INTEGER, episode INTEGER,
      PRIMARY KEY(file_id, uuid)) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS compacts(
      file_id INTEGER NOT NULL, uuid INTEGER NOT NULL, ts REAL, trigger TEXT, pre_tokens INTEGER, post_tokens INTEGER,
      PRIMARY KEY(file_id, uuid)) WITHOUT ROWID;
    """ + historySQL + reviewSQL + crossSessionSQL

    /// 会话历史的三张表（结构版本 8 起）。新库和 7→8 迁移共用。
    /// - windows：一个窗口（一个 claude 进程）一行。id = 进程号-登记毫秒；source = app（App 记的）/ import（从 windows.json 导入的）；
    ///   close_observed = 1：App 看到它关掉的；0：App 没开着时关掉的，closed_at 是最后一次看到的时间。
    /// - window_sessions：窗口用过的会话，position 是在窗口里的先后（/resume 回来的挪到最后）；
    ///   frozen：会话转成汇总时冻结的、它在这个窗口打开期间的用量和活跃时长（`FrozenWindowSession`）。
    /// - session_summaries：生成的摘要（推断）和这次调用自己花的用量、按价格表算的金额、Claude Code 报的金额（对照用）。
    static let historySQL = """
    CREATE TABLE IF NOT EXISTS windows(
      id TEXT PRIMARY KEY, pid INTEGER, opened_at REAL NOT NULL, closed_at REAL, close_observed INTEGER DEFAULT 0,
      last_seen_at REAL, cwd TEXT, tty TEXT, name TEXT, name_source TEXT, kind TEXT, entrypoint TEXT,
      source TEXT NOT NULL DEFAULT 'app');
    CREATE INDEX IF NOT EXISTS windows_opened ON windows(opened_at);
    CREATE TABLE IF NOT EXISTS window_sessions(
      window_id TEXT NOT NULL, session_id TEXT NOT NULL, position INTEGER NOT NULL, first_seen REAL, last_seen REAL,
      frozen BLOB,
      PRIMARY KEY(window_id, session_id)) WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS window_sessions_session ON window_sessions(session_id);
    CREATE TABLE IF NOT EXISTS session_summaries(
      session_id TEXT NOT NULL, created_at REAL NOT NULL, model TEXT, summary TEXT NOT NULL, keywords TEXT,
      input_version INTEGER, usage_by_model BLOB, weighted REAL, cost REAL, reported_cost REAL,
      PRIMARY KEY(session_id, created_at)) WITHOUT ROWID;
    """

    /// 手动评审（开发说明“手动触发 LLM 评审”，2026-11-08）的三张表。只加表、不升结构版本：每次打开库都跑 `sql`
    /// （CREATE TABLE IF NOT EXISTS），已有的库下次打开就有；结构版本 8 的旧引擎打开带这三张表的库照常用（不认、也不碰）。
    /// **所以版本 8 的库不一定有这三张表（包括 llm_cost_archive）：以后升到 9 时，迁移里用到它们要先 IF NOT EXISTS；以后给它们加列也不能靠 CREATE TABLE IF NOT EXISTS
    /// （已有的表不会变），要 ALTER TABLE 并先查有没有这一列。** 和摘要一样永久保留（不在 detailTables 里）。
    /// - prompt_reviews：一次评审（episode = 第几轮，-1 = 整个会话）。prompt_id 是评审时这一轮的，显示时对不上就不显示；
    ///   issues 是 JSON（type、evidence）；用量、金额和摘要一样。同一轮可以有几条（重新评审），以最新的为准。
    /// - llm_call_failures：没成功的 claude 调用（摘要或评审：回答不能用、claude 报错、出错退出、超时、取消、存不进库）。有用量就记金额，
    ///   没有是 NULL（不知道花了多少）。
    /// - llm_cost_archive（2026-11-08 合并前的评审指出）：删掉的摘要、评审的花费挪到这里。结果删了，钱照样花了，会话历史的累计和每一行照算
    static let reviewSQL = """
    CREATE TABLE IF NOT EXISTS prompt_reviews(
      session_id TEXT NOT NULL, episode INTEGER NOT NULL, created_at REAL NOT NULL, prompt_id TEXT, input_version INTEGER,
      model TEXT, verdict TEXT NOT NULL, issues TEXT, model_side_error TEXT, rewrite TEXT, claude_md_suggestion TEXT,
      confidence TEXT, usage_by_model BLOB, weighted REAL, cost REAL, reported_cost REAL,
      PRIMARY KEY(session_id, episode, created_at)) WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS prompt_reviews_created ON prompt_reviews(created_at);
    CREATE TABLE IF NOT EXISTS llm_call_failures(
      id INTEGER PRIMARY KEY, created_at REAL NOT NULL, kind TEXT NOT NULL, session_id TEXT, episode INTEGER,
      outcome TEXT NOT NULL, message TEXT, usage_by_model BLOB, cost REAL, reported_cost REAL);
    CREATE INDEX IF NOT EXISTS llm_call_failures_created ON llm_call_failures(created_at);
    CREATE TABLE IF NOT EXISTS llm_cost_archive(
      kind TEXT NOT NULL, session_id TEXT NOT NULL, episode INTEGER, created_at REAL NOT NULL, deleted_at REAL NOT NULL,
      usage_by_model BLOB, cost REAL, reported_cost REAL);
    CREATE INDEX IF NOT EXISTS llm_cost_archive_created ON llm_cost_archive(created_at);
    """

    /// 跨会话模式（视图 ④，2026-11-08 第 5 阶段）的“有 N 条记录未识别”：解析时按记录类型名另记一张小表（文件、类型名、条数）。
    /// 和评审的三张表一样只加表、不升结构版本（版本 8 的库不一定有它）。但它跟着文件的解析状态走，回退到旧版时旧版不维护它：那段时间
    /// 整个重新解析的文件，原来的行留着；旧版读到的新类型也不记。再升级以后要等文件再整个重新解析才对得上（计数只是提示，不影响金额和统计；
    /// 2026-11-09 第 5 步评审轻 5）。`files.unknown_types` 照旧是累计数（`tecli check` 的基线）；
    /// 这张表在文件整个重新解析、文件那一行删掉时清掉那个文件的行，界面只数现在的引擎还不认识的类型（`FileAnalyzer.knownRecordTypes`）
    static let crossSessionSQL = """
    CREATE TABLE IF NOT EXISTS unknown_record_types(
      file_id INTEGER NOT NULL, type TEXT NOT NULL, count INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY(file_id, type)) WITHOUT ROWID;
    """

    /// 从版本 `from` 升到 `from + 1`。在一个事务里调用（失败时整体回滚，库还是旧版本）。
    static func migrate(_ db: SQLiteDB, from: Int) throws {
        switch from {
        case 6:
            // PDF 块数（`document` 块里的 base64，图片以外的类型）：消息、请求的上下文累计、工具结果。
            // 旧行记为 NULL（未知，不是 0）：回填结束后由 PDF 扫描补上（`TokenEfficiencyEngine.startPDFScan`）。
            try db.exec("""
                ALTER TABLE messages ADD COLUMN documents INTEGER;
                ALTER TABLE requests ADD COLUMN documents INTEGER;
                ALTER TABLE tool_calls ADD COLUMN result_documents INTEGER;
                ALTER TABLE files ADD COLUMN pdf_scan INTEGER DEFAULT 0;
                UPDATE files SET pdf_scan = NULL;
                INSERT OR REPLACE INTO meta(key, value) VALUES ('pdf_scan_pending', '1');
                """)
        case 7:
            // 会话历史：三张新表，三个新列。已有的行不改；改过的文件名、第一条 prompt 的开头留空（NULL），
            // 回填结束后由后台任务从还在的会话文件里补上（`TokenEfficiencyEngine.startHistoryBackfill`）。
            try db.exec("""
                ALTER TABLE sessions ADD COLUMN first_prompt TEXT;
                ALTER TABLE edits ADD COLUMN file_name TEXT;
                ALTER TABLE session_rollups ADD COLUMN history BLOB;
                """)
            try db.exec(historySQL)
            try db.exec("INSERT OR REPLACE INTO meta(key, value) VALUES ('history_backfill_pending', '1')")
        default:
            throw EngineError.sqlite("没有从结构版本 \(from) 升级的方法")
        }
    }

    /// 请求级明细表（文件被换掉、会话过了保留期时整批删除）。
    static let detailTables = ["replies", "requests", "messages", "shapes", "tool_calls", "commands", "compacts", "edits",
                               "ledgers"]
}

/// 一个文件在库里的记录。
struct FileRow {
    var id: Int64
    var device: UInt64
    var inode: UInt64
    var size: UInt64
    var offset: UInt64
    var mtime: Double?
    var state: Data?
    var parentToolUseId: String?
}

/// 写入部分：只在读取队列上用，所有写入都在一个事务里。
final class StoreWriter {
    let db: SQLiteDB
    private let sFileInsert, sFileSelect, sFileSave, sFileState, sFileMeta, sFileTouch, sFindMessage: Statement
    private let sSession, sMessage, sPresence, sShape, sReply, sReplyOwnedElsewhere: Statement
    private let sRequest, sRequestStatus, sRequestStatusIfOpen, sRequestAdd, sRequestEpisode: Statement
    private let sEpisode, sEpisodeBump, sToolUse, sToolResult, sCommand, sCompact: Statement
    private let sEdit, sExplore, sReferenced, sLedger: Statement
    private let sFirstPrompt, sTypedBefore: Statement

    init(db: SQLiteDB) throws {
        self.db = db
        // 库结构版本（2026-10-30 起不再“版本不同就清空”）：库里可能有 Claude Code 已经删掉的会话，清空就永远丢了。
        // - 比自己新：不读也不写，抛错，宿主自己决定怎么办（ClaudeUsageBar 2026-11-06 起提示“引擎打不开库”、不显示金额；
        //   原来是改用旧的读文件代码算）。
        //   必须在建表、写版本号之前抛：否则会把新版本的库标成旧版本。
        // - 比自己旧：先备份整个库（<库>.bak-v<旧版本>），备份核对成功才动它。版本 6 起逐版迁移（`Schema.migrate`），
        //   已有的数据都留着；更旧的没有迁移，才重建（结构版本 6 之前，只在开发时出现过）。
        // - 一样：照常打开。
        var existingText: String?
        if let s = try? db.prepare("SELECT value FROM meta WHERE key = 'schema_version'") {
            try? s.rows { r in existingText = r.string(0) }
        }
        var backupPath: String?
        if let existingText {
            guard let existing = Int(existingText) else { throw EngineError.unreadableSchema(existingText) }
            if existing > Schema.version { throw EngineError.newerSchema(found: existing, supported: Schema.version) }
            if existing < Schema.version {
                backupPath = try Self.backup(db, version: existing)
            }
            if existing < Schema.version && existing >= Schema.oldestMigratable {
                // 逐版迁移，全部在一个事务里：中途失败就回滚，库还是旧版本，抛出的错误交给宿主（宿主显示“引擎打不开库”和原因）
                try db.transaction {
                    for v in existing..<Schema.version { try Schema.migrate(db, from: v) }
                    try db.exec("INSERT OR REPLACE INTO meta(key, value) VALUES ('schema_version', '\(Schema.version)')")
                }
            } else if existing < Schema.version {
                var tables: [String] = []
                try db.prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'").rows { r in
                    if let n = r.string(0) { tables.append(n) }
                }
                for t in tables { try db.exec("DROP TABLE IF EXISTS \"\(t)\"") }
                try? db.exec("PRAGMA incremental_vacuum")
            }
        }
        try db.exec(Schema.sql)
        try db.exec("INSERT OR REPLACE INTO meta(key, value) VALUES ('schema_version', '\(Schema.version)')")
        if let backupPath {
            try db.exec("INSERT OR REPLACE INTO meta(key, value) VALUES ('last_backup', '\(backupPath.replacingOccurrences(of: "'", with: "''"))')")
        }
        sFileInsert = try db.prepare("""
            INSERT INTO files(path, kind, session_id, agent_id, project_dir) VALUES (?,?,?,?,?)
            ON CONFLICT(path) DO NOTHING
            """)
        sFileSelect = try db.prepare("""
            SELECT f.id, f.device, f.inode, f.size, f.offset, f.mtime, s.state, f.parent_tool_use_id
            FROM files f LEFT JOIN file_states s ON s.file_id = f.id WHERE f.path = ?
            """)
        sFileSave = try db.prepare("""
            UPDATE files SET device=?, inode=?, size=?, offset=?, mtime=?, lines=lines+?, bad_lines=bad_lines+?,
              long_lines=long_lines+?, unknown_types=unknown_types+?, ratio=COALESCE(?, ratio) WHERE id=?
            """)
        sFileState = try db.prepare("INSERT OR REPLACE INTO file_states(file_id, state) VALUES (?, ?)")
        sFileMeta = try db.prepare("UPDATE files SET parent_tool_use_id=?, parent_agent_id=?, agent_type=? WHERE id=?")
        sFindMessage = try db.prepare("""
            SELECT m.role, m.chars, m.images, m.image_tokens, m.blocks, m.tool_ids, m.documents FROM messages m
            JOIN files f ON f.id = m.file_id WHERE m.hash = ? AND f.session_id = ? AND f.id <> ? LIMIT 1
            """)
        sFileTouch = try db.prepare("UPDATE files SET mtime=?, size=? WHERE id=?")
        sSession = try db.prepare("""
            INSERT INTO sessions(session_id, project_dir, cwd, title, first_ts, last_ts) VALUES (?,?,?,?,?,?)
            ON CONFLICT(session_id) DO UPDATE SET
              project_dir = COALESCE(sessions.project_dir, excluded.project_dir),
              cwd = COALESCE(sessions.cwd, excluded.cwd),
              title = COALESCE(excluded.title, sessions.title),
              first_ts = CASE WHEN sessions.first_ts IS NULL OR excluded.first_ts < sessions.first_ts
                              THEN COALESCE(excluded.first_ts, sessions.first_ts) ELSE sessions.first_ts END,
              last_ts = CASE WHEN sessions.last_ts IS NULL OR excluded.last_ts > sessions.last_ts
                             THEN COALESCE(excluded.last_ts, sessions.last_ts) ELSE sessions.last_ts END
            """)
        sMessage = try db.prepare("""
            INSERT OR IGNORE INTO messages(file_id, hash, source, role, chars, images, image_tokens, blocks, tool_ids, documents)
            VALUES (?,?,?,?,?,?,?,?,?,?)
            """)
        sPresence = try db.prepare("UPDATE messages SET presence = presence + ? WHERE file_id = ? AND hash = ?")
        sShape = try db.prepare("INSERT OR IGNORE INTO shapes(file_id, hash, chars, system_blocks, tools) VALUES (?,?,?,?,?)")
        sReply = try db.prepare("""
            INSERT INTO replies(file_id, mid, message_id, request_ref, request_id, sidechain, family, owned,
              model, ts, lines, input, cache_5m, cache_1h, cache_read, output, thinking, web_search, web_fetch, speed, geo,
              stop_reason, error, cache_miss, episode, cc_total, has_usage, line_session, line_agent, ref_foreign, no_request)
            VALUES (?,?,?,?,?,?,?,?,?,?,1,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(file_id, mid) DO UPDATE SET
              lines = lines + 1,
              sidechain = MAX(replies.sidechain, excluded.sidechain),
              cc_total = MAX(replies.cc_total, excluded.cc_total),
              has_usage = MAX(replies.has_usage, excluded.has_usage),
              ts = MIN(COALESCE(replies.ts, excluded.ts), COALESCE(excluded.ts, replies.ts)),
              input = MAX(replies.input, excluded.input), cache_5m = MAX(replies.cache_5m, excluded.cache_5m),
              cache_1h = MAX(replies.cache_1h, excluded.cache_1h), cache_read = MAX(replies.cache_read, excluded.cache_read),
              output = MAX(replies.output, excluded.output), thinking = MAX(replies.thinking, excluded.thinking),
              web_search = MAX(replies.web_search, excluded.web_search), web_fetch = MAX(replies.web_fetch, excluded.web_fetch),
              stop_reason = COALESCE(excluded.stop_reason, replies.stop_reason),
              cache_miss = COALESCE(replies.cache_miss, excluded.cache_miss)
            """)
        sReplyOwnedElsewhere = try db.prepare("SELECT 1 FROM replies WHERE mid = ? AND owned = 1 AND file_id <> ? LIMIT 1")
        sRequest = try db.prepare("""
            INSERT OR REPLACE INTO requests(id, file_id, seq, ts, query_source, model, digest, shape_hash, base, keep, tail,
              tail_hashes, messages, dropped, chars, shape_chars, images, image_tokens, unresolved, cc_valid, ttl, status,
              reply_mid, episode, documents)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """)
        sRequestStatus = try db.prepare("UPDATE requests SET status = ?, reply_mid = COALESCE(?, reply_mid) WHERE id = ?")
        sRequestStatusIfOpen = try db.prepare("UPDATE requests SET status = ? WHERE id = ? AND status = 'open'")
        sRequestAdd = try db.prepare("""
            UPDATE requests SET chars = chars + ?, images = images + ?, image_tokens = image_tokens + ?,
              documents = documents + ?, unresolved = MAX(unresolved - 1, 0) WHERE id = ?
            """)
        sRequestEpisode = try db.prepare("UPDATE requests SET episode = ? WHERE id = ?")
        sEpisode = try db.prepare("""
            INSERT OR REPLACE INTO episodes(session_id, idx, kind, command, prompt_uuid, prompt_id, start_ts, end_ts, prompt_chars,
              system_turns, interjections, prompt_offset, correction, weak_signal, prompt_hash)
            VALUES (?,?,?,?,?,?,?,?,?,0,0,?,?,?,?)
            """)
        sEpisodeBump = try db.prepare("""
            UPDATE episodes SET system_turns = system_turns + ?, interjections = interjections + ?,
              end_ts = CASE WHEN ? IS NOT NULL AND (end_ts IS NULL OR ? > end_ts) THEN ? ELSE end_ts END
            WHERE session_id = ? AND idx = ?
            """)
        sToolUse = try db.prepare("""
            INSERT INTO tool_calls(file_id, tool_use_id, name, mid, request_ref, owned, episode, target_hash,
              ts, offset, read_key, explore)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(file_id, tool_use_id) DO UPDATE SET name = excluded.name, mid = excluded.mid,
              request_ref = excluded.request_ref, owned = excluded.owned, episode = excluded.episode,
              target_hash = excluded.target_hash, ts = excluded.ts, offset = excluded.offset,
              read_key = excluded.read_key, explore = excluded.explore
            """)
        sToolResult = try db.prepare("""
            INSERT INTO tool_calls(file_id, tool_use_id, is_error, denial, rci, result_chars, result_images,
              result_image_tokens, result_hash, result_documents)
            VALUES (?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(file_id, tool_use_id) DO UPDATE SET is_error = excluded.is_error, denial = excluded.denial,
              rci = excluded.rci, result_chars = excluded.result_chars, result_images = excluded.result_images,
              result_image_tokens = excluded.result_image_tokens, result_hash = excluded.result_hash,
              result_documents = excluded.result_documents
            """)
        sEdit = try db.prepare("""
            INSERT OR REPLACE INTO edits(file_id, tool_use_id, ts, path_hash, kind, added, removed, file_name)
            VALUES (?,?,?,?,?,?,?,?)
            """)
        // 第一条亲手输入的开头：只在还没有时写（会话行可能还没建，先建一行，其余字段之后由 upsertSession 补上）
        sFirstPrompt = try db.prepare("""
            INSERT INTO sessions(session_id, first_prompt) VALUES (?, ?)
            ON CONFLICT(session_id) DO UPDATE SET first_prompt = COALESCE(sessions.first_prompt, excluded.first_prompt)
            """)
        sTypedBefore = try db.prepare("""
            SELECT 1 FROM episodes WHERE session_id = ? AND idx < ? AND kind IN ('typed', 'queued') LIMIT 1
            """)
        sExplore = try db.prepare("UPDATE tool_calls SET referenced = 0, explore_keys = ? WHERE file_id = ? AND tool_use_id = ?")
        sReferenced = try db.prepare("UPDATE tool_calls SET referenced = 1 WHERE file_id = ? AND tool_use_id = ?")
        sCommand = try db.prepare("INSERT OR REPLACE INTO commands(file_id, uuid, ts, name, triggered, episode) VALUES (?,?,?,?,?,?)")
        sCompact = try db.prepare("""
            INSERT OR IGNORE INTO compacts(file_id, uuid, ts, trigger, pre_tokens, post_tokens) VALUES (?,?,?,?,?,?)
            """)
        sLedger = try db.prepare("""
            INSERT OR REPLACE INTO ledgers(file_id, offset, session_id, start_time, total_cost, models, written_before)
            VALUES (?,?,?,?,?,?,NULL)
            """)
    }

    // MARK: 文件

    func fileRow(for f: TranscriptFile) throws -> FileRow {
        try sFileInsert.bind(f.path, f.kind.rawValue, f.sessionId, f.agentId, f.projectDir).run()
        var row: FileRow?
        try sFileSelect.bind(f.path).rows { r in
            row = FileRow(id: Int64(r.int(0)), device: UInt64(bitPattern: Int64(r.int(1))),
                          inode: UInt64(bitPattern: Int64(r.int(2))), size: UInt64(r.int(3)), offset: UInt64(r.int(4)),
                          mtime: r.optDouble(5), state: r.data(6), parentToolUseId: r.string(7))
        }
        guard let row else { throw EngineError.sqlite("files row missing") }
        return row
    }

    func setFileMeta(_ id: Int64, parentToolUseId: String?, parentAgentId: String?, agentType: String?) throws {
        try sFileMeta.bind(parentToolUseId, parentAgentId, agentType, id).run()
    }

    /// 同会话其他文件里登记过的消息（fork 出来的子 agent 继承父会话的上下文时用）。
    func findMessage(sessionId: String, hash: Int64, excludingFile fileId: Int64) throws -> MessageInfo? {
        var out: MessageInfo?
        try sFindMessage.bind(hash, sessionId, fileId).rows { r in
            out = MessageInfo(role: r.string(0) ?? "", characters: r.int(1), images: r.int(2), imageTokens: r.int(3),
                              blocks: r.int(4), toolUseIds: Key.unblob(r.data(5)), toolResultIds: [], documents: r.optInt(6))
        }
        return out
    }

    func touchFile(_ id: Int64, mtime: Double, size: UInt64) throws {
        try sFileTouch.bind(mtime, size, id).run()
    }

    func saveFile(_ id: Int64, stat st: FileStatInfo, offset: UInt64, state: Data, lines: Int, badLines: Int,
                  longLines: Int, unknownTypes: Int, ratio: Double?, unknownTypeNames: [String: Int] = [:]) throws {
        try sFileSave.bind(st.device, st.inode, st.size, offset, st.mtime, lines, badLines, longLines,
                           unknownTypes, ratio, id).run()
        try sFileState.bind(id, state).run()
        for (type, n) in unknownTypeNames where n > 0 {
            try db.prepare("""
                INSERT INTO unknown_record_types(file_id, type, count) VALUES (?,?,?)
                ON CONFLICT(file_id, type) DO UPDATE SET count = count + excluded.count
                """).bind(id, type, n).run()
        }
    }

    /// 文件被换掉或变短：丢掉这个文件的全部结果，从头解析。从头解析的结果都有 PDF 块数，所以 PDF 扫描不用再管它
    /// （`pdf_scan` 记为 0；原来是 1 的留着）。
    /// 动库之前备份：VACUUM INTO 写一份一致的副本（不用关连接），再只读打开副本核对完整性和结构版本。
    /// 任何一步失败就抛错，原库不动。已经有同名备份时不覆盖，名字后面加 .2、.3……。返回备份的路径。
    static func backup(_ db: SQLiteDB, version: Int) throws -> String {
        let fm = FileManager.default
        var target = db.path + ".bak-v\(version)"
        var n = 2
        while fm.fileExists(atPath: target) {
            target = db.path + ".bak-v\(version).\(n)"
            n += 1
        }
        do {
            try db.exec("VACUUM INTO '\(target.replacingOccurrences(of: "'", with: "''"))'")
            let copy = try SQLiteDB(path: target, readOnly: true)
            var integrity = "", copied = ""
            try copy.prepare("PRAGMA integrity_check").rows { r in if integrity.isEmpty { integrity = r.string(0) ?? "" } }
            try copy.prepare("SELECT value FROM meta WHERE key = 'schema_version'").rows { r in copied = r.string(0) ?? "" }
            guard integrity == "ok", copied == String(version) else {
                throw EngineError.backupFailed("\(target)：完整性 \(integrity)，版本 \(copied)")
            }
        } catch let e as EngineError {
            if case .backupFailed = e { throw e }
            throw EngineError.backupFailed("\(target)：\(e)")
        }
        return target
    }

    func resetFile(_ id: Int64, kind: TranscriptFile.Kind, sessionId: String) throws {
        for table in Schema.detailTables {
            try db.exec("DELETE FROM \(table) WHERE file_id = \(id)")
        }
        if kind == .main {
            try db.prepare("DELETE FROM episodes WHERE session_id = ?").bind(sessionId).run()
        }
        try db.exec("""
            UPDATE files SET device=0, inode=0, size=0, offset=0, lines=0, bad_lines=0, long_lines=0,
              unknown_types=0, ratio=NULL, pdf_scan = CASE WHEN pdf_scan = 1 THEN 1 ELSE 0 END WHERE id=\(id);
            DELETE FROM file_states WHERE file_id = \(id);
            DELETE FROM unknown_record_types WHERE file_id = \(id)
            """)
    }

    func loadMessages(fileId: Int64) throws -> [Int64: MessageInfo] {
        var out: [Int64: MessageInfo] = [:]
        try db.prepare("SELECT hash, role, chars, images, image_tokens, blocks, tool_ids, documents FROM messages WHERE file_id = ?")
            .bind(fileId).rows { r in
                out[r.int64(0)] = MessageInfo(role: r.string(1) ?? "", characters: r.int(2), images: r.int(3),
                                              imageTokens: r.int(4), blocks: r.int(5), toolUseIds: Key.unblob(r.data(6)),
                                              toolResultIds: [], documents: r.optInt(7))
            }
        return out
    }

    func loadShapes(fileId: Int64) throws -> [Int64: ShapeInfo] {
        var out: [Int64: ShapeInfo] = [:]
        try db.prepare("SELECT hash, chars, system_blocks FROM shapes WHERE file_id = ?").bind(fileId).rows { r in
            out[r.int64(0)] = ShapeInfo(characters: r.int(1), systemBlocks: r.int(2))
        }
        return out
    }

    func loadKeys(_ sql: String, _ fileId: Int64) throws -> Set<Int64> {
        var out = Set<Int64>()
        try db.prepare(sql).bind(fileId).rows { r in if !r.isNull(0) { out.insert(r.int64(0)) } }
        return out
    }

    // MARK: 行

    func upsertSession(_ id: String, projectDir: String?, cwd: String?, title: String?, first: Double?, last: Double?) throws {
        try sSession.bind(id, projectDir, cwd, title, first, last).run()
    }

    func insertMessage(_ fileId: Int64, _ hash: Int64, source: String, _ m: MessageInfo) throws {
        let ids = m.toolUseIds + m.toolResultIds
        try sMessage.bind(fileId, hash, source, m.role, m.characters, m.images, m.imageTokens, m.blocks,
                          ids.isEmpty ? nil : Key.blob(ids), m.documents).run()
    }

    /// 返回是否真的更新到了行（消息还没登记时返回 false）。
    func addPresence(_ fileId: Int64, _ hash: Int64, _ n: Int) throws -> Bool {
        try sPresence.bind(n, fileId, hash).run()
        return db.changes > 0
    }

    func insertShape(_ fileId: Int64, _ hash: Int64, _ s: ShapeInfo, tools: Int) throws {
        try sShape.bind(fileId, hash, s.characters, s.systemBlocks, tools).run()
    }

    func upsertReply(_ r: ReplyRow) throws {
        try sReply.bind(r.fileId, r.mid, r.messageId, r.requestRef, r.requestId, r.sidechain,
                        r.family.rawValue, r.owned, r.model, r.ts, r.usage.input, r.usage.cacheWrite5m,
                        r.usage.cacheWrite1h, r.usage.cacheRead, r.usage.output, r.usage.thinking, r.webSearch,
                        r.webFetch, r.speed, r.geo, r.stopReason, r.error, r.cacheMiss, r.episode, r.cacheWriteTotal,
                        r.hasUsage, r.lineSession, r.lineAgent, r.refForeign, r.noRequest).run()
    }

    /// 核对 requestRef 不在本文件的 Claude 回复（`ref_foreign = 1`）该不该算（开发说明规则 1，2026-10-29 补充）：
    /// - 请求在别的文件里：fork 带来的副本，不算；
    /// - 哪个文件里都没有这条请求：fork 出来的子 agent 自己的回复（它的文件里不记 api-request）。按 message.id|requestId
    ///   （和计费同一个键）只算一次：每组取时间最早的一条（同时间按文件路径），标为“没有请求记录”（`no_request = 1`）。
    /// 每读完一批新数据都整体重算，结果不受文件处理的先后影响。工具调用的归属跟着回复。
    /// 返回归属变了的会话（它们的 `owner_gen` 加 1，分析缓存因此失效）。
    func resolveForeignReplies() throws -> Set<String> {
        var changed = Set<String>()
        try db.transaction {
            try db.exec("""
                DROP TABLE IF EXISTS temp.foreign_want;
                CREATE TEMP TABLE foreign_want AS
                WITH c AS (
                  SELECT r.file_id, r.mid, r.message_id, r.request_id, r.ts, f.path,
                         NOT EXISTS (SELECT 1 FROM requests q WHERE q.id = r.request_ref) AS nr
                  FROM replies r JOIN files f ON f.id = r.file_id
                  WHERE r.ref_foreign = 1)
                SELECT file_id, mid, nr,
                       CASE WHEN nr = 1 AND ROW_NUMBER() OVER (
                              PARTITION BY nr, COALESCE(message_id, 'mid:' || mid), request_id
                              ORDER BY ts IS NULL, ts, path) = 1 THEN 1 ELSE 0 END AS own
                FROM c;
                """)
            try db.prepare("""
                SELECT DISTINCT f.session_id FROM temp.foreign_want w
                JOIN replies r ON r.file_id = w.file_id AND r.mid = w.mid JOIN files f ON f.id = w.file_id
                WHERE r.owned IS NOT w.own OR r.no_request IS NOT w.nr
                """).rows { r in if let s = r.string(0) { changed.insert(s) } }
            if !changed.isEmpty {
                try db.exec("""
                    UPDATE replies SET owned = w.own, no_request = w.nr FROM temp.foreign_want w
                    WHERE replies.file_id = w.file_id AND replies.mid = w.mid
                      AND (replies.owned IS NOT w.own OR replies.no_request IS NOT w.nr);
                    UPDATE tool_calls SET owned = w.own FROM temp.foreign_want w
                    WHERE tool_calls.file_id = w.file_id AND tool_calls.mid = w.mid AND tool_calls.owned IS NOT w.own;
                    """)
                let bump = try db.prepare("UPDATE sessions SET owner_gen = owner_gen + 1 WHERE session_id = ?")
                for sid in changed { try bump.bind(sid).run() }
            }
            try db.exec("DROP TABLE IF EXISTS temp.foreign_want")
        }
        return changed
    }

    func replyOwnedElsewhere(_ mid: Int64, fileId: Int64) throws -> Bool {
        var found = false
        try sReplyOwnedElsewhere.bind(mid, fileId).rows { _ in found = true }
        return found
    }

    func insertRequest(_ q: RequestRow) throws {
        try sRequest.bind(q.id, q.fileId, q.seq, q.ts, q.querySource, q.model, q.digest, q.shapeHash, q.base, q.keep,
                          q.tailHashes.count, Key.blob(q.tailHashes), q.messages, q.dropped, q.chars, q.shapeChars,
                          q.images, q.imageTokens, q.unresolved, q.ccValid, q.ttl, q.status, nil, q.episode, q.documents).run()
    }

    func setRequestStatus(_ id: Int64, _ status: String, replyMid: Int64?) throws {
        try sRequestStatus.bind(status, replyMid, id).run()
    }

    func setRequestEpisode(_ id: Int64, _ episode: Int?) throws {
        try sRequestEpisode.bind(episode, id).run()
    }

    func setRequestStatusIfOpen(_ id: Int64, _ status: String) throws {
        try sRequestStatusIfOpen.bind(status, id).run()
    }

    func addRequestContext(_ id: Int64, _ m: MessageInfo) throws {
        // PDF 块数未知的消息（结构版本 6 的旧行、从未知的行继承来的）：请求的累计也变成未知（NULL + x = NULL）
        try sRequestAdd.bind(m.characters, m.images, m.imageTokens, m.documents, id).run()
    }

    func insertEpisode(_ sessionId: String, _ idx: Int, kind: EpisodeStart, command: String?, promptUuid: Int64?,
                       promptId: String?, ts: Double?, promptChars: Int, promptOffset: UInt64?, correction: String?,
                       weakSignal: String? = nil, promptHash: Int64? = nil) throws {
        try sEpisode.bind(sessionId, idx, kind.rawValue, command, promptUuid, promptId, ts, ts, promptChars,
                          promptOffset, correction, weakSignal, promptHash).run()
    }

    func bumpEpisode(_ sessionId: String, _ idx: Int, systemTurns: Int = 0, interjections: Int = 0, endTs: Double? = nil) throws {
        try sEpisodeBump.bind(systemTurns, interjections, endTs, endTs, endTs, sessionId, idx).run()
    }

    func upsertToolUse(_ fileId: Int64, id: Int64, name: String?, mid: Int64, requestRef: Int64?, owned: Bool,
                       episode: Int?, targetHash: Int64?, ts: Double?, offset: UInt64, readKey: Int64?,
                       explore: String?) throws {
        try sToolUse.bind(fileId, id, name, mid, requestRef, owned, episode, targetHash, ts, offset, readKey, explore).run()
    }

    func updateToolResult(_ fileId: Int64, id: Int64, isError: Bool?, denial: String?, rci: Bool, chars: Int, images: Int,
                          imageTokens: Int, resultHash: Int64?, documents: Int) throws {
        try sToolResult.bind(fileId, id, isError, denial, rci, chars, images, imageTokens, resultHash, documents).run()
    }

    func insertEdit(_ fileId: Int64, toolUseId: Int64, ts: Double?, pathHash: Int64?, kind: String, added: Data,
                    removed: Data, fileName: String?) throws {
        try sEdit.bind(fileId, toolUseId, ts, pathHash, kind, added, removed, fileName).run()
    }

    /// 这个会话在第 `idx` 轮之前有没有亲手输入开头的轮次（判断这一条是不是第一条亲手输入）。
    func hasTypedEpisode(_ sessionId: String, before idx: Int) throws -> Bool {
        var found = false
        try sTypedBefore.bind(sessionId, idx).rows { _ in found = true }
        return found
    }

    /// 存第一条亲手输入的开头（已经有了就不改）。
    func setFirstPrompt(_ sessionId: String, _ text: String) throws {
        try sFirstPrompt.bind(sessionId, text).run()
    }

    /// 探索类调用的结果到了：先记为“还没被引用”。
    func setExploration(_ fileId: Int64, id: Int64, keys: Int) throws {
        try sExplore.bind(keys, fileId, id).run()
    }

    func markReferenced(_ fileId: Int64, id: Int64) throws {
        try sReferenced.bind(fileId, id).run()
    }

    func insertCommand(_ fileId: Int64, uuid: Int64, ts: Double?, name: String, triggered: Bool, episode: Int?) throws {
        try sCommand.bind(fileId, uuid, ts, name, triggered, episode).run()
    }

    func insertCompact(_ fileId: Int64, uuid: Int64, ts: Double?, trigger: String?, pre: Int?, post: Int?) throws {
        try sCompact.bind(fileId, uuid, ts, trigger, pre, post).run()
    }

    /// Claude Code 的 `cost-state` 账本行（ClaudeUsageBar 用它算后台调用）。写入时间的上界先空着。
    func insertLedger(_ fileId: Int64, offset: UInt64, sessionId: String, startTime: Double, totalCost: Double,
                      models: Data) throws {
        try sLedger.bind(fileId, offset, sessionId, startTime, totalCost, models).run()
    }

    /// 账本行之后第一条带时间的记录到了：它的时间就是这些账本行写入时间的上界。
    func setLedgerWrittenBefore(_ fileId: Int64, offsets: [UInt64], ts: Double) throws {
        let s = try db.prepare("UPDATE ledgers SET written_before = ? WHERE file_id = ? AND offset = ?")
        for o in offsets { try s.bind(ts, fileId, o).run() }
    }
}

struct ShapeInfo: Codable, Equatable {
    var characters: Int
    var systemBlocks: Int
}

enum ReplyFamily: String {
    case claude, synthetic, other
}

struct ReplyRow {
    var fileId: Int64
    /// 回复的键（message.id，没有时用 requestId）。`messageId` 是 message.id 原文（没有时为 nil），`requestId` 是原文。
    var mid: Int64
    var messageId: String?
    var requestRef: Int64?
    var requestId: String?
    var sidechain: Bool
    var family: ReplyFamily
    var owned: Bool
    var model: String
    var ts: Double?
    var usage: TokenUsage
    var webSearch: Int
    var webFetch: Int
    var speed: String?
    var geo: String?
    var stopReason: String?
    var error: String?
    var cacheMiss: String?
    var episode: Int?
    /// usage 里的 `cache_creation_input_tokens` 原值（ClaudeUsageBar 按它和 1 小时那部分计价）。
    var cacheWriteTotal: Int = 0
    /// 这一行有 `message.usage`（ClaudeUsageBar 不计没有 usage 的行）。
    var hasUsage: Bool = true
    /// 这一行自己的 sessionId、agentId，和文件的不同时才记（fork 带来的副本）。
    var lineSession: String?
    var lineAgent: String?
    /// Claude 回复的 requestRef 不在本文件（fork 副本，或 fork 子 agent 自己的回复）：归属由 `resolveForeignReplies` 定。
    var refForeign: Bool = false
    /// 没有请求记录（没有 requestRef，或哪个文件里都没有这条请求）：计入用量，不做浪费分类（“未分析”）。
    var noRequest: Bool = false
}

struct RequestRow {
    var id: Int64
    var fileId: Int64
    var seq: Int
    var ts: Double?
    var querySource: String?
    var model: String?
    var digest: Int64?
    var shapeHash: Int64?
    var base: Int64?
    var keep: Int
    /// 本次新增的消息（哈希的键，按顺序）；位置是 `messages - tail` 起。
    var tailHashes: [Int64]
    var messages: Int
    var dropped: Int
    var chars: Int
    var shapeChars: Int
    var images: Int
    var imageTokens: Int
    var unresolved: Int
    var ccValid: Bool
    var ttl: Int
    var status: String
    var episode: Int?
    /// 上下文里累计的 PDF 块数；上下文里有块数未知的消息时为 nil。
    var documents: Int?
}
