import Foundation

/// Just enough protocol buffers to read and write Tachiyomi and Mihon backups, which have
/// no schema file to generate code from. Fields are read by number, unknown ones skipped.
public struct ProtoMessage: Sendable {
    public enum Value: Sendable {
        case varint(UInt64)
        case fixed64(UInt64)
        case bytes([UInt8])
        case fixed32(UInt32)
    }

    public private(set) var fields: [Int: [Value]] = [:]

    public init(_ data: Data) throws { try self.init(bytes: [UInt8](data)) }

    public init(bytes: [UInt8]) throws {
        var reader = Reader(bytes: bytes)
        while let (field, value) = try reader.next() {
            fields[field, default: []].append(value)
        }
    }

    // MARK: Reading fields

    /// The last value of a field, as proto3 does when a field appears twice.
    private func last(_ field: Int) -> Value? { fields[field]?.last }

    public func has(_ field: Int) -> Bool { fields[field] != nil }

    public func uint(_ field: Int) -> UInt64? {
        switch last(field) {
        case let .varint(v)?: v
        case let .fixed64(v)?: v
        case let .fixed32(v)?: UInt64(v)
        default: nil
        }
    }

    public func int(_ field: Int) -> Int64? { uint(field).map { Int64(bitPattern: $0) } }

    public func bool(_ field: Int) -> Bool? { uint(field).map { $0 != 0 } }

    public func float(_ field: Int) -> Float? {
        switch last(field) {
        case let .fixed32(v)?: Float(bitPattern: v)
        case let .fixed64(v)?: Float(Double(bitPattern: v))
        default: nil
        }
    }

    public func string(_ field: Int) -> String? {
        guard case let .bytes(b)? = last(field) else { return nil }
        return String(decoding: b, as: UTF8.self)
    }

    public func strings(_ field: Int) -> [String] {
        (fields[field] ?? []).compactMap { value in
            if case let .bytes(b) = value { return String(decoding: b, as: UTF8.self) }
            return nil
        }
    }

    public func messages(_ field: Int) -> [ProtoMessage] {
        (fields[field] ?? []).compactMap { value in
            if case let .bytes(b) = value { return try? ProtoMessage(bytes: b) }
            return nil
        }
    }

    /// A repeated integer field, packed or not.
    public func ints(_ field: Int) -> [Int64] {
        var out: [Int64] = []
        for value in fields[field] ?? [] {
            switch value {
            case let .varint(v): out.append(Int64(bitPattern: v))
            case let .bytes(b):
                var reader = Reader(bytes: b)
                while !reader.atEnd, let v = try? reader.varint() { out.append(Int64(bitPattern: v)) }
            default: break
            }
        }
        return out
    }

    // MARK: Wire format

    public enum DecodeError: Error { case truncated, badWireType }

    struct Reader {
        let bytes: [UInt8]
        var index = 0

        var atEnd: Bool { index >= bytes.count }

        mutating func varint() throws -> UInt64 {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while true {
                guard index < bytes.count, shift < 64 else { throw DecodeError.truncated }
                let byte = bytes[index]
                index += 1
                result |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return result }
                shift += 7
            }
        }

        mutating func take(_ count: Int) throws -> [UInt8] {
            guard count >= 0, index + count <= bytes.count else { throw DecodeError.truncated }
            defer { index += count }
            return Array(bytes[index..<(index + count)])
        }

        mutating func little(_ count: Int) throws -> UInt64 {
            let b = try take(count)
            return b.enumerated().reduce(0) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
        }

        mutating func next() throws -> (Int, Value)? {
            guard !atEnd else { return nil }
            let tag = try varint()
            let field = Int(tag >> 3)
            switch tag & 7 {
            case 0: return (field, .varint(try varint()))
            case 1: return (field, .fixed64(try little(8)))
            case 2:
                let length = try varint()
                guard length <= UInt64(bytes.count - index) else { throw DecodeError.truncated }
                return (field, .bytes(try take(Int(length))))
            case 5: return (field, .fixed32(UInt32(try little(4))))
            default: throw DecodeError.badWireType
            }
        }
    }
}

/// Builds a protocol buffer message. Default values are left out, as the backups' own
/// writer does.
public struct ProtoWriter: Sendable {
    public private(set) var bytes: [UInt8] = []

    public init() {}

    public var data: Data { Data(bytes) }

    private mutating func varint(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            bytes.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        bytes.append(UInt8(v))
    }

    private mutating func tag(_ field: Int, _ wire: UInt64) { varint(UInt64(field) << 3 | wire) }

    public mutating func int(_ field: Int, _ value: Int64?) {
        guard let value, value != 0 else { return }
        tag(field, 0)
        varint(UInt64(bitPattern: value))
    }

    public mutating func bool(_ field: Int, _ value: Bool?, default fallback: Bool = false) {
        guard let value, value != fallback else { return }
        tag(field, 0)
        varint(value ? 1 : 0)
    }

    public mutating func float(_ field: Int, _ value: Float?) {
        guard let value, value != 0 else { return }
        tag(field, 5)
        let bits = value.bitPattern
        for i in 0..<4 { bytes.append(UInt8((bits >> (8 * UInt32(i))) & 0xFF)) }
    }

    public mutating func string(_ field: Int, _ value: String?) {
        guard let value, !value.isEmpty else { return }
        raw(field, Array(value.utf8))
    }

    public mutating func strings(_ field: Int, _ values: [String]) {
        for value in values { raw(field, Array(value.utf8)) }
    }

    public mutating func message(_ field: Int, _ message: ProtoWriter) {
        raw(field, message.bytes)
    }

    /// A repeated integer field, unpacked, which every reader accepts.
    public mutating func ints(_ field: Int, _ values: [Int64]) {
        for value in values {
            tag(field, 0)
            varint(UInt64(bitPattern: value))
        }
    }

    private mutating func raw(_ field: Int, _ payload: [UInt8]) {
        tag(field, 2)
        varint(UInt64(payload.count))
        bytes += payload
    }
}

// MARK: - Gzip framing

/// The gzip wrapper around a DEFLATE stream (RFC 1952). The compressing itself is left to
/// the platform (Apple's zlib codec reads and writes raw DEFLATE); this adds and checks the
/// header and trailer.
public enum Gzip {
    public enum FormatError: Error { case notGzip, truncated }

    public static func isGzip(_ data: Data) -> Bool { data.count > 18 && data.starts(with: [0x1F, 0x8B]) }

    /// The DEFLATE payload, and the uncompressed size the trailer gives (mod 2^32).
    public static func payload(of data: Data) throws -> (deflate: Data, size: UInt32, crc: UInt32) {
        let b = [UInt8](data)
        guard b.count > 18, b[0] == 0x1F, b[1] == 0x8B, b[2] == 8 else { throw FormatError.notGzip }
        let flags = b[3]
        var i = 10
        if flags & 0x04 != 0 {
            guard i + 2 <= b.count else { throw FormatError.truncated }
            i += 2 + (Int(b[i]) | (Int(b[i + 1]) << 8))
        }
        if flags & 0x08 != 0 { while i < b.count, b[i] != 0 { i += 1 }; i += 1 }
        if flags & 0x10 != 0 { while i < b.count, b[i] != 0 { i += 1 }; i += 1 }
        if flags & 0x02 != 0 { i += 2 }
        guard i <= b.count - 8 else { throw FormatError.truncated }
        let trailer = b.count - 8
        func le(_ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(b[at + $1]) << (8 * UInt32($1)) } }
        return (Data(b[i..<trailer]), le(trailer + 4), le(trailer))
    }

    /// Wraps a raw DEFLATE stream of `original` in a gzip header and trailer.
    public static func wrap(deflate: Data, original: Data) -> Data {
        var out = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 0xFF])
        out.append(deflate)
        func append(_ v: UInt32) { for i in 0..<4 { out.append(UInt8((v >> (8 * UInt32(i))) & 0xFF)) } }
        append(CRC32.checksum(original))
        append(UInt32(truncatingIfNeeded: original.count))
        return out
    }
}

public enum CRC32 {
    static let table: [UInt32] = (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    public static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }
}

/// MD5, for the source IDs Tachiyomi derives from a source's name. Not for anything secret.
public enum MD5 {
    private static let s: [UInt32] = [
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
        5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
        4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
        6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
    ]
    private static let k: [UInt32] = (0..<64).map { UInt32(truncatingIfNeeded: Int64(abs(sin(Double($0 + 1))) * 4_294_967_296)) }

    public static func digest(_ input: [UInt8]) -> [UInt8] {
        var message = input
        let bitLength = UInt64(input.count) &* 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for i in 0..<8 { message.append(UInt8((bitLength >> (8 * UInt64(i))) & 0xFF)) }

        var a0: UInt32 = 0x6745_2301, b0: UInt32 = 0xEFCD_AB89, c0: UInt32 = 0x98BA_DCFE, d0: UInt32 = 0x1032_5476
        for chunk in stride(from: 0, to: message.count, by: 64) {
            var m = [UInt32](repeating: 0, count: 16)
            for i in 0..<16 {
                let j = chunk + i * 4
                m[i] = UInt32(message[j]) | UInt32(message[j + 1]) << 8 | UInt32(message[j + 2]) << 16 | UInt32(message[j + 3]) << 24
            }
            var a = a0, b = b0, c = c0, d = d0
            for i in 0..<64 {
                var f: UInt32
                let g: Int
                switch i {
                case 0..<16: f = (b & c) | (~b & d); g = i
                case 16..<32: f = (d & b) | (~d & c); g = (5 * i + 1) % 16
                case 32..<48: f = b ^ c ^ d; g = (3 * i + 5) % 16
                default: f = c ^ (b | ~d); g = (7 * i) % 16
                }
                f = f &+ a &+ k[i] &+ m[g]
                a = d
                d = c
                c = b
                b = b &+ (f << s[i] | f >> (32 - s[i]))
            }
            a0 = a0 &+ a; b0 = b0 &+ b; c0 = c0 &+ c; d0 = d0 &+ d
        }
        return [a0, b0, c0, d0].flatMap { v in (0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xFF) } }
    }

    public static func hex(_ string: String) -> String {
        digest(Array(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
