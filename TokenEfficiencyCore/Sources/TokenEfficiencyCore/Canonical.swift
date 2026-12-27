import CryptoKit
import Foundation

/// 图片的尺寸和估算 token（不存图片内容）。
struct ImageInfo: Codable, Equatable {
    var width: Int?
    var height: Int?
    var tokens: Int
}

/// 一条消息的大小信息（不存内容）。
struct MessageInfo: Codable, Equatable {
    var role: String
    /// 规范化 JSON 的字符数（Unicode 标量），不含图片等 base64 数据。
    var characters: Int
    var images: Int
    var imageTokens: Int
    /// content 的块数；字符串内容算 1 块。
    var blocks: Int
    /// tool_use.id / tool_result.tool_use_id 的键（`Key.id`）。
    var toolUseIds: [Int64]
    var toolResultIds: [Int64]
    /// PDF 块数（base64 数据里图片以外的类型，`document` 块）。nil 表示未知：结构版本 6 留下的旧行，
    /// 文件已经删掉、没法重新解析的。PDF 的 token 按页计，从字符数估不出来，所以单独记。
    var documents: Int?
}

/// 规范化 JSON：键按 UTF-16 排序、紧凑分隔符、不转义非 ASCII，和 Claude Code 给消息算哈希
/// （`api-request.tail`、`api-request-blob.hash`）的方式一致。
/// 原始字符串和数字直接复制记录里的字节（本来就是 `JSON.stringify` 的输出），大段数据直接送进 SHA-256。
/// 同时统计字符数（不含 base64）、图片、PDF 块数和工具 ID。`hash` 为 false 时只统计。
struct CanonicalWriter {
    private var hasher: SHA256?
    private var staging: [UInt8] = []
    private(set) var characters = 0
    private(set) var images: [ImageInfo] = []
    /// base64 数据里图片以外的（PDF 等文档）：不计字符，也不算图片。
    private(set) var documents = 0
    private(set) var toolUseIds: [String] = []
    private(set) var toolResultIds: [String] = []
    /// 调试用：把输出的字节也留一份。
    private var keepBytes: Bool
    private(set) var bytes: [UInt8] = []

    init(hash: Bool, keepBytes: Bool = false) {
        self.keepBytes = keepBytes
        if hash {
            hasher = SHA256()
            staging.reserveCapacity(1 << 16)
        }
    }

    /// 接着一个已有的哈希状态往下写（流式合并消息用）。
    init(continuing state: SHA256) {
        keepBytes = false
        hasher = state
    }

    /// 写完的哈希状态（不结束，可以复制后继续写）。
    mutating func state() -> SHA256? {
        flush()
        return hasher
    }

    /// 原样写一段 ASCII（结构字符）。
    mutating func writeRaw(_ s: String) {
        characters += s.utf8.count
        guard hasher != nil || keepBytes else { return }
        putBytes(Array(s.utf8))
    }

    mutating func write(_ v: JValue) {
        switch v {
        case .object(let ms):
            writeObject(ms)
        case .array(let items):
            putByte(0x5B)
            for (i, x) in items.enumerated() {
                if i > 0 { putByte(0x2C) }
                write(x)
            }
            putByte(0x5D)
        case let .string(buf, s, e, _):
            putRaw(buf, s, e)
            characters += Self.scalars(buf.bytes, s, e)
        case let .number(buf, s, e):
            putRaw(buf, s, e)
            characters += e - s
        case .bool(let b):
            putASCII(b ? "true" : "false")
        case .null:
            putASCII("null")
        case .text(let t):
            writeText(t)
        }
    }

    /// 结束并返回十六进制哈希（`hash` 为 false 时返回 nil）。
    mutating func finish() -> String? {
        guard hasher != nil else { return nil }
        flush()
        let digest = hasher!.finalize()
        var out = [UInt8]()
        out.reserveCapacity(64)
        for b in digest {
            out.append(hexDigits[Int(b >> 4)])
            out.append(hexDigits[Int(b & 0xF)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    // MARK: 内部

    private mutating func writeObject(_ ms: [JMember]) {
        let type = ms.first { $0.key == "type" }?.value.string
        var binaryData = false
        if type == "base64", let data = ms.first(where: { $0.key == "data" })?.value {
            binaryData = true
            let media = ms.first { $0.key == "media_type" }?.value.string ?? ""
            if media.hasPrefix("image/") || media.isEmpty {
                images.append(data.withRawContent { ImageSizer.info(base64: $0) }
                              ?? ImageInfo(width: nil, height: nil, tokens: ImageSizer.unknownTokens))
            } else {
                documents += 1
            }
        } else if type == "tool_use", let id = ms.first(where: { $0.key == "id" })?.value.string {
            toolUseIds.append(id)
        } else if type == "tool_result", let id = ms.first(where: { $0.key == "tool_use_id" })?.value.string {
            toolResultIds.append(id)
        }
        putByte(0x7B)
        let sorted = ms.count > 1 ? ms.sorted { $0.key.utf16.lexicographicallyPrecedes($1.key.utf16) } : ms
        for (i, m) in sorted.enumerated() {
            if i > 0 { putByte(0x2C) }
            writeText(m.key)
            putByte(0x3A)
            if binaryData && m.key == "data", case let .string(buf, s, e, _) = m.value {
                putRaw(buf, s, e)           // base64：参与哈希，不计字符数
            } else {
                write(m.value)
            }
        }
        putByte(0x7D)
    }

    /// 合成的字符串：按 `JSON.stringify` 的规则转义。
    private mutating func writeText(_ s: String) {
        putByte(0x22, count: false)
        var scalars = 0
        for b in s.utf8 {
            if b & 0xC0 != 0x80 { scalars += 1 }
            switch b {
            case 0x22: putBytes([0x5C, 0x22])
            case 0x5C: putBytes([0x5C, 0x5C])
            case 0x08: putBytes([0x5C, 0x62])
            case 0x0C: putBytes([0x5C, 0x66])
            case 0x0A: putBytes([0x5C, 0x6E])
            case 0x0D: putBytes([0x5C, 0x72])
            case 0x09: putBytes([0x5C, 0x74])
            case 0x00..<0x20: putBytes([0x5C, 0x75, 0x30, 0x30, hexDigits[Int(b >> 4)], hexDigits[Int(b & 0xF)]])
            default: putByte(b, count: false)
            }
        }
        putByte(0x22, count: false)
        characters += scalars + 2
    }

    private mutating func putASCII(_ s: StaticString) {
        characters += s.utf8CodeUnitCount
        guard hasher != nil || keepBytes else { return }
        s.withUTF8Buffer { putBuffer(UnsafeRawBufferPointer($0)) }
    }

    private mutating func putByte(_ b: UInt8, count: Bool = true) {
        if count { characters += 1 }
        guard hasher != nil || keepBytes else { return }
        if keepBytes { bytes.append(b) }
        guard hasher != nil else { return }
        staging.append(b)
        if staging.count >= 60_000 { flush() }
    }

    private mutating func putBytes(_ b: [UInt8]) {
        if keepBytes { bytes.append(contentsOf: b) }
        guard hasher != nil else { return }
        staging.append(contentsOf: b)
    }

    private mutating func putRaw(_ buf: LineBuffer, _ s: Int, _ e: Int) {
        guard hasher != nil || keepBytes else { return }
        buf.bytes.withUnsafeBufferPointer { p in
            putBuffer(UnsafeRawBufferPointer(UnsafeBufferPointer(rebasing: p[s..<e])))
        }
    }

    private mutating func putBuffer(_ raw: UnsafeRawBufferPointer) {
        if keepBytes { bytes.append(contentsOf: raw) }
        guard hasher != nil else { return }
        if raw.count >= 4096 {
            flush()
            hasher!.update(bufferPointer: raw)
        } else {
            staging.append(contentsOf: raw)
            if staging.count >= 60_000 { flush() }
        }
    }

    private mutating func flush() {
        guard !staging.isEmpty, hasher != nil else { return }
        staging.withUnsafeBytes { hasher!.update(bufferPointer: $0) }
        staging.removeAll(keepingCapacity: true)
    }

    /// 原始字节里的 Unicode 标量数（UTF-8 非续字节的个数）。
    static func scalars(_ b: [UInt8], _ s: Int, _ e: Int) -> Int {
        var n = 0
        b.withUnsafeBufferPointer { p in
            for i in s..<e where p[i] & 0xC0 != 0x80 { n += 1 }
        }
        return n
    }
}

private let hexDigits = Array("0123456789abcdef".utf8)

enum MessageHasher {
    /// 编码一条消息（blob 里存的整个 message，或合成的 `{"content": …, "role": …}`），返回哈希和大小。
    static func measure(_ message: JValue, hash: Bool) -> (hash: String?, info: MessageInfo) {
        var w = CanonicalWriter(hash: hash)
        w.write(message)
        let h = w.finish()
        let content = message["content"]
        let blocks = content?.array?.count ?? (content?.isString == true ? 1 : 0)
        let info = MessageInfo(role: message["role"]?.string ?? "", characters: w.characters, images: w.images.count,
                               imageTokens: w.images.reduce(0) { $0 + $1.tokens }, blocks: blocks,
                               toolUseIds: w.toolUseIds.map(Key.id), toolResultIds: w.toolResultIds.map(Key.id),
                               documents: w.documents)
        return (h, info)
    }

    /// 合成一条消息再编码：`{"content": content, "role": role}`。
    static func measure(content: JValue, role: String, hash: Bool) -> (hash: String?, info: MessageInfo) {
        measure(.object([JMember(key: "content", value: content), JMember(key: "role", value: .text(role))]), hash: hash)
    }

    /// 任意值的字符数（不含 base64），用于 system / tools 的大小。
    static func characters(of value: JValue) -> Int {
        var w = CanonicalWriter(hash: false)
        w.write(value)
        return w.characters
    }

    static func sha256Hex(of text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        var out = [UInt8]()
        out.reserveCapacity(64)
        for b in digest {
            out.append(hexDigits[Int(b >> 4)])
            out.append(hexDigits[Int(b & 0xF)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}

/// 从 base64 开头的字节读出图片尺寸，按 Anthropic 的规则估算 token。
enum ImageSizer {
    static let unknownTokens = 1600

    static func info(base64: ArraySlice<UInt8>) -> ImageInfo {
        guard let (w, h) = dimensions(base64: base64) else { return ImageInfo(width: nil, height: nil, tokens: unknownTokens) }
        return ImageInfo(width: w, height: h, tokens: tokens(width: w, height: h))
    }

    /// 长边超过 1568 像素、或总像素超过约 115 万时先按比例缩小，token ≈ 宽 × 高 ÷ 750。
    static func tokens(width: Int, height: Int) -> Int {
        guard width > 0, height > 0 else { return unknownTokens }
        var w = Double(width), h = Double(height)
        let longEdge = max(w, h)
        if longEdge > 1568 { let s = 1568 / longEdge; w *= s; h *= s }
        let pixels = w * h
        if pixels > 1_150_000 { let s = (1_150_000 / pixels).squareRoot(); w *= s; h *= s }
        return max(1, Int((w * h / 750).rounded(.up)))
    }

    static func dimensions(base64: ArraySlice<UInt8>) -> (Int, Int)? {
        if let head = decode(base64, maxChars: 88), let d = pngGifWebp(head) { return d }
        if let head = decode(base64, maxChars: 65_536), let d = jpeg(head) { return d }
        return nil
    }

    private static func decode(_ s: ArraySlice<UInt8>, maxChars: Int) -> [UInt8]? {
        var n = min(s.count, maxChars)
        n -= n % 4
        guard n > 0, let data = Data(base64Encoded: Data(s.prefix(n))) else { return nil }
        return [UInt8](data)
    }

    private static func be16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) << 8 | Int(b[i + 1]) }
    private static func be32(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3]) }
    private static func le16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
    private static func le24(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 }

    private static func pngGifWebp(_ b: [UInt8]) -> (Int, Int)? {
        if b.count >= 24, b[0] == 0x89, b[1] == 0x50, b[2] == 0x4E, b[3] == 0x47 {
            return (be32(b, 16), be32(b, 20))
        }
        if b.count >= 10, b[0] == 0x47, b[1] == 0x49, b[2] == 0x46 {
            return (le16(b, 6), le16(b, 8))
        }
        if b.count >= 30, b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46,
           b[8] == 0x57, b[9] == 0x45, b[10] == 0x42, b[11] == 0x50 {
            switch String(decoding: b[12..<16], as: UTF8.self) {
            case "VP8 ": return (le16(b, 26) & 0x3FFF, le16(b, 28) & 0x3FFF)
            case "VP8L":
                return (1 + (Int(b[21]) | (Int(b[22]) & 0x3F) << 8),
                        1 + (Int(b[22]) >> 6 | Int(b[23]) << 2 | (Int(b[24]) & 0x0F) << 10))
            case "VP8X": return (1 + le24(b, 24), 1 + le24(b, 27))
            default: return nil
            }
        }
        return nil
    }

    private static func jpeg(_ b: [UInt8]) -> (Int, Int)? {
        guard b.count > 4, b[0] == 0xFF, b[1] == 0xD8 else { return nil }
        var i = 2
        while i + 9 < b.count {
            guard b[i] == 0xFF else { i += 1; continue }
            let marker = b[i + 1]
            if marker == 0xD8 || marker == 0x01 || (0xD0...0xD7).contains(marker) || marker == 0xFF { i += 1; continue }
            let len = be16(b, i + 2)
            if (0xC0...0xCF).contains(marker) && marker != 0xC4 && marker != 0xC8 && marker != 0xCC {
                return (be16(b, i + 7), be16(b, i + 5))
            }
            i += 2 + len
        }
        return nil
    }
}

/// 调试接口：规范化 JSON 的字节和哈希（和其他实现比对用）。
public enum TokenEfficiencyDebug {
    /// 库里每张表和索引占的字节数（用 SQLite 的 dbstat 虚拟表；没有这个表时返回空）。
    public static func tableSizes(databaseURL: URL) -> [(name: String, bytes: Int)] {
        guard let db = try? SQLiteDB(path: databaseURL.path, readOnly: true) else { return [] }
        var out: [(String, Int)] = []
        try? db.prepare("SELECT name, SUM(pgsize) FROM dbstat GROUP BY name ORDER BY 2 DESC").rows { r in
            out.append((r.string(0) ?? "", r.int(1)))
        }
        return out
    }

    public static func canonicalBytes(jsonLine: [UInt8]) -> [UInt8]? {
        guard let v = JSONParser.parse(jsonLine) else { return nil }
        var w = CanonicalWriter(hash: false, keepBytes: true)
        w.write(v)
        return w.bytes
    }

    public static func canonicalHash(jsonLine: [UInt8]) -> String? {
        guard let v = JSONParser.parse(jsonLine) else { return nil }
        var w = CanonicalWriter(hash: true)
        w.write(v)
        return w.finish()
    }
}

extension TokenEfficiencyDebug {
    /// 重算全部 `api-request-blob` 的规范化哈希，和记录里的 `hash` 比对：返回（比对条数，一致条数）。
    public static func verifyBlobHashes(roots: [URL]) -> (checked: Int, matched: Int) {
        var checked = 0, matched = 0
        for f in Discovery.scan(roots: roots) {
            guard let st = statFile(f.path) else { continue }
            _ = try? LineReader.read(path: f.path, from: 0, fileSize: st.size) { line, _, _ in
                guard let rec = JSONParser.parse(line), rec["type"]?.string == "api-request-blob",
                      let h = rec["hash"]?.string, let m = rec["message"] else { return }
                checked += 1
                if MessageHasher.measure(m, hash: true).hash == h { matched += 1 }
            }
        }
        return (checked, matched)
    }
}
