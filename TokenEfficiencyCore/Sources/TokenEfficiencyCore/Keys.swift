import CryptoKit
import Foundation

/// 库里的哈希和 ID 一律存成 64 位整数（开发说明“库的紧凑编码”）。
/// - SHA-256 的十六进制哈希（`api-request.tail`、`api-request-blob.hash`、`requestDigest`、`shapeHash`，以及本库算的消息哈希）：
///   取前 16 位十六进制数；
/// - 其他 ID（api-request 的 UUID、`msg_…`、`req_…`、`toolu_…`、prompt 的 UUID 等）：UTF-8 的 SHA-256 取前 8 字节。
///
/// 只用来判断“是不是同一个”。按一年约一百万个不同的值算，64 位下出现一次碰撞的概率约 3×10⁻⁸。
enum Key {
    /// 64 位十六进制的 SHA-256 哈希取前 16 位；不是这种格式时按普通 ID 处理。
    static func hex(_ s: String) -> Int64 {
        let u = s.utf8
        guard u.count == 64 else { return id(s) }
        var v: UInt64 = 0
        var i = 0
        for c in u {
            if i == 16 { break }
            let d: UInt8
            switch c {
            case 0x30...0x39: d = c - 0x30
            case 0x61...0x66: d = c - 0x61 + 10
            case 0x41...0x46: d = c - 0x41 + 10
            default: return id(s)
            }
            v = v << 4 | UInt64(d)
            i += 1
        }
        return Int64(bitPattern: v)
    }

    static func optHex(_ s: String?) -> Int64? { s.map { hex($0) } }

    /// 普通 ID：SHA-256 的前 8 字节（大端）。
    static func id(_ s: String) -> Int64 {
        let digest = SHA256.hash(data: Data(s.utf8))
        var v: UInt64 = 0
        for b in digest.prefix(8) { v = v << 8 | UInt64(b) }
        return Int64(bitPattern: v)
    }

    static func optID(_ s: String?) -> Int64? { s.map { id($0) } }

    /// 对外接口里的不透明 ID：16 位十六进制。
    static func string(_ k: Int64) -> String {
        let v = UInt64(bitPattern: k)
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8](repeating: 0x30, count: 16)
        for i in 0..<16 { out[15 - i] = digits[Int((v >> (UInt64(i) * 4)) & 0xF)] }
        return String(decoding: out, as: UTF8.self)
    }

    static func optString(_ k: Int64?) -> String? { k.map { string($0) } }

    /// 一组键存成一个 BLOB（每个 8 字节，小端）。
    static func blob(_ v: [Int64]) -> Data {
        LineFingerprint.blob(v.map { UInt64(bitPattern: $0) })
    }

    static func unblob(_ d: Data?) -> [Int64] {
        LineFingerprint.unblob(d).map { Int64(bitPattern: $0) }
    }
}

extension Statement.Row {
    func int64(_ i: Int32) -> Int64 { Int64(int(i)) }
    func optInt64(_ i: Int32) -> Int64? { isNull(i) ? nil : int64(i) }
}

/// 汇总数据（会话汇总、浪费分析、按小时用量）的压缩存储：JSON 再用 LZFSE 压缩。
enum PackedJSON {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let json = try JSONEncoder().encode(value)
        return (try? (json as NSData).compressed(using: .lzfse) as Data) ?? json
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data?) -> T? {
        guard let data else { return nil }
        if let raw = try? (data as NSData).decompressed(using: .lzfse) as Data,
           let v = try? JSONDecoder().decode(type, from: raw) { return v }
        return try? JSONDecoder().decode(type, from: data)
    }
}
