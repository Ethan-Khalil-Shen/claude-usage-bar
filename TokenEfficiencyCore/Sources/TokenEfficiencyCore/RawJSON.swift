import Foundation

/// 一行 JSON 的原始字节。解析出的字符串和数字只记字节位置，用到时才解码。
final class LineBuffer {
    let bytes: [UInt8]
    init(_ bytes: [UInt8]) { self.bytes = bytes }
}

struct JMember {
    let key: String
    let value: JValue
}

/// 轻量 JSON 值。字符串、数字指向原始行里的字节：算哈希时原样复制，
/// 和 Claude Code 用 `JSON.stringify` 写出的转义、数字格式天然一致。
indirect enum JValue {
    case object([JMember])
    case array([JValue])
    /// 原始字节范围（含两侧引号）；`escaped` 表示里面有反斜杠转义。
    case string(LineBuffer, Int, Int, Bool)
    case number(LineBuffer, Int, Int)
    case bool(Bool)
    case null
    /// 程序里合成的字符串（如合并消息里的 `"role": "user"`）。
    case text(String)

    subscript(key: String) -> JValue? {
        guard case .object(let ms) = self else { return nil }
        for m in ms where m.key == key { return m.value }
        return nil
    }

    var members: [JMember]? { if case .object(let m) = self { return m }; return nil }
    var array: [JValue]? { if case .array(let a) = self { return a }; return nil }
    var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    var isString: Bool {
        switch self { case .string, .text: return true; default: return false }
    }

    var string: String? {
        switch self {
        case .text(let s): return s
        case let .string(buf, s, e, escaped): return JSONParser.decodeString(buf.bytes, s, e, escaped)
        default: return nil
        }
    }

    /// 数字取原始文字，字符串解码，布尔值转成文字；其他为 nil。
    var scalarText: String? {
        switch self {
        case let .number(buf, s, e): return String(decoding: buf.bytes[s..<e], as: UTF8.self)
        case .string, .text: return string
        case .bool(let b): return b ? "true" : "false"
        default: return nil
        }
    }

    /// 递归访问所有字符串值（不含键名）。
    func forEachString(_ body: (String) -> Void) {
        switch self {
        case .object(let ms): for m in ms { m.value.forEachString(body) }
        case .array(let a): for x in a { x.forEachString(body) }
        case .string, .text: if let s = string { body(s) }
        default: break
        }
    }

    /// 原始字节长度（字符串含引号）；不解码。
    var rawLength: Int {
        switch self {
        case let .string(_, s, e, _), let .number(_, s, e): return e - s
        case .text(let t): return t.utf8.count + 2
        default: return 0
        }
    }

    var int: Int? {
        guard case let .number(buf, s, e) = self else { return nil }
        var v = 0, neg = false, i = s
        if i < e && buf.bytes[i] == 0x2D { neg = true; i += 1 }
        guard i < e else { return nil }
        while i < e {
            let d = Int(buf.bytes[i]) - 48
            guard d >= 0 && d <= 9 else { return double.map { Int($0) } }
            v = v &* 10 &+ d
            i += 1
        }
        return neg ? -v : v
    }

    var double: Double? {
        guard case let .number(buf, s, e) = self else { return nil }
        return Double(String(decoding: buf.bytes[s..<e], as: UTF8.self))
    }

    /// 字符串内容里的 UTF-8 字节（不解码转义），给 base64 这类纯 ASCII 数据用。
    func withRawContent<T>(_ body: (ArraySlice<UInt8>) -> T) -> T? {
        guard case let .string(buf, s, e, _) = self, e - s >= 2 else { return nil }
        return body(buf.bytes[(s + 1)..<(e - 1)])
    }
}

/// 递归下降的 JSON 解析器。只认标准 JSON（Claude Code 的记录都是 `JSON.stringify` 的输出）。
struct JSONParser {
    private let buf: LineBuffer
    private let p: UnsafeBufferPointer<UInt8>
    private var i = 0

    private init(buf: LineBuffer, p: UnsafeBufferPointer<UInt8>) {
        self.buf = buf
        self.p = p
    }

    static func parse(_ bytes: [UInt8]) -> JValue? {
        let buf = LineBuffer(bytes)
        return buf.bytes.withUnsafeBufferPointer { ptr -> JValue? in
            guard ptr.count > 0 else { return nil }
            var parser = JSONParser(buf: buf, p: ptr)
            guard let v = parser.value() else { return nil }
            parser.skipWS()
            return parser.i == ptr.count ? v : nil
        }
    }

    private mutating func skipWS() {
        while i < p.count, p[i] == 0x20 || p[i] == 0x0A || p[i] == 0x0D || p[i] == 0x09 { i += 1 }
    }

    private mutating func value() -> JValue? {
        skipWS()
        guard i < p.count else { return nil }
        switch p[i] {
        case 0x7B: return object()
        case 0x5B: return array()
        case 0x22: return string()
        case 0x74: return literal("true", .bool(true))
        case 0x66: return literal("false", .bool(false))
        case 0x6E: return literal("null", .null)
        default: return number()
        }
    }

    private mutating func literal(_ word: StaticString, _ v: JValue) -> JValue? {
        let n = word.utf8CodeUnitCount
        guard i + n <= p.count else { return nil }
        let ok = word.withUTF8Buffer { w in (0..<n).allSatisfy { p[i + $0] == w[$0] } }
        guard ok else { return nil }
        i += n
        return v
    }

    private mutating func number() -> JValue? {
        let start = i
        while i < p.count {
            let c = p[i]
            if (c >= 0x30 && c <= 0x39) || c == 0x2D || c == 0x2B || c == 0x2E || c == 0x65 || c == 0x45 { i += 1 } else { break }
        }
        return i > start ? .number(buf, start, i) : nil
    }

    private mutating func string() -> JValue? {
        let start = i
        i += 1
        var escaped = false
        let base = p.baseAddress!
        while i < p.count {
            // 用 memchr 跳到下一个引号；中间有反斜杠时跳过被转义的字符
            guard let q = memchr(base + i, 0x22, p.count - i) else { return nil }
            let qi = base.distance(to: q.assumingMemoryBound(to: UInt8.self))
            if let bs = memchr(base + i, 0x5C, qi - i) {
                escaped = true
                i = base.distance(to: bs.assumingMemoryBound(to: UInt8.self)) + 2
                continue
            }
            i = qi + 1
            return .string(buf, start, i, escaped)
        }
        return nil
    }

    private mutating func array() -> JValue? {
        i += 1
        var items: [JValue] = []
        skipWS()
        if i < p.count && p[i] == 0x5D { i += 1; return .array(items) }
        while i < p.count {
            guard let v = value() else { return nil }
            items.append(v)
            skipWS()
            guard i < p.count else { return nil }
            if p[i] == 0x2C { i += 1; continue }
            if p[i] == 0x5D { i += 1; return .array(items) }
            return nil
        }
        return nil
    }

    private mutating func object() -> JValue? {
        i += 1
        var members: [JMember] = []
        skipWS()
        if i < p.count && p[i] == 0x7D { i += 1; return .object(members) }
        while i < p.count {
            skipWS()
            guard i < p.count, p[i] == 0x22, case let .string(_, s, e, esc)? = string() else { return nil }
            let key = Self.decodeString(buf.bytes, s, e, esc)
            skipWS()
            guard i < p.count, p[i] == 0x3A else { return nil }
            i += 1
            guard let v = value() else { return nil }
            members.append(JMember(key: key, value: v))
            skipWS()
            guard i < p.count else { return nil }
            if p[i] == 0x2C { i += 1; continue }
            if p[i] == 0x7D { i += 1; return .object(members) }
            return nil
        }
        return nil
    }

    /// 解码字符串（含两侧引号的原始字节）。
    static func decodeString(_ b: [UInt8], _ s: Int, _ e: Int, _ escaped: Bool) -> String {
        guard e - s >= 2 else { return "" }
        if !escaped { return String(decoding: b[(s + 1)..<(e - 1)], as: UTF8.self) }
        var out = [UInt8]()
        out.reserveCapacity(e - s)
        var i = s + 1
        let end = e - 1
        func hex4(_ at: Int) -> UInt32? {
            guard at + 4 <= end else { return nil }
            var v: UInt32 = 0
            for k in 0..<4 {
                let c = b[at + k]
                let d: UInt32
                switch c {
                case 0x30...0x39: d = UInt32(c - 0x30)
                case 0x41...0x46: d = UInt32(c - 0x41 + 10)
                case 0x61...0x66: d = UInt32(c - 0x61 + 10)
                default: return nil
                }
                v = v << 4 | d
            }
            return v
        }
        func appendScalar(_ v: UInt32) {
            let scalar = Unicode.Scalar(v) ?? "\u{FFFD}"
            out.append(contentsOf: Array(String(scalar).utf8))
        }
        while i < end {
            let c = b[i]
            guard c == 0x5C, i + 1 < end else { out.append(c); i += 1; continue }
            let n = b[i + 1]
            switch n {
            case 0x22, 0x5C, 0x2F: out.append(n); i += 2
            case 0x62: out.append(0x08); i += 2
            case 0x66: out.append(0x0C); i += 2
            case 0x6E: out.append(0x0A); i += 2
            case 0x72: out.append(0x0D); i += 2
            case 0x74: out.append(0x09); i += 2
            case 0x75:
                guard let u = hex4(i + 2) else { i += 2; continue }
                i += 6
                if (0xD800...0xDBFF).contains(u), i + 1 < end, b[i] == 0x5C, b[i + 1] == 0x75, let lo = hex4(i + 2),
                   (0xDC00...0xDFFF).contains(lo) {
                    appendScalar(0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00))
                    i += 6
                } else {
                    appendScalar(u)
                }
            default: out.append(n); i += 2
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}
