import Foundation

/// Reads the files a RAR archive (version 4 or 5) stores without compression.
///
/// Comic book archives (CBR) usually store their pages that way, since the images are
/// already compressed, so this is enough to open most of them without a RAR decoder.
/// Compressed, encrypted and split archives are reported rather than read.
public struct RarArchive: Sendable {
    public struct Entry: Sendable, Hashable {
        /// The path inside the archive, with `/` between folders.
        public var path: String
        /// Where the file's bytes start in the archive.
        public var offset: Int
        public var packedSize: Int
        public var size: Int
        /// Stored as is, so its bytes can be copied out.
        public var isStored: Bool
        public var isDirectory: Bool
    }

    public enum Failure: Error, Equatable, Sendable {
        case notRar
        case encrypted
        case multiVolume
        case damaged
    }

    public let entries: [Entry]
    private let data: Data

    /// RAR 4 ("Rar!\x1A\x07\x00") or RAR 5 ("Rar!\x1A\x07\x01\x00").
    public static func isRar(_ prefix: Data) -> Bool {
        let bytes = [UInt8](prefix.prefix(7))
        return bytes.count == 7 && bytes[0..<6] == [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07] && bytes[6] <= 1
    }

    /// Reads the archive's list of files. Memory-mapped, so a large file isn't loaded at once.
    public init(url: URL) throws {
        let data: Data
        do { data = try Data(contentsOf: url, options: .alwaysMapped) } catch { throw Failure.damaged }
        try self.init(data: data)
    }

    public init(data: Data) throws {
        // A zero-based copy of the indices, so slices index the same way.
        let data = data.startIndex == 0 ? data : Data(data)
        guard Self.isRar(data) else { throw Failure.notRar }
        self.data = data
        var reader = Reader(data: data)
        entries = data[6] == 0 ? try reader.rar4() : try reader.rar5()
    }

    /// The file's bytes, or nil when it's compressed, a folder, or runs past the archive.
    public func contents(of entry: Entry) -> Data? {
        guard entry.isStored, !entry.isDirectory, entry.offset >= 0, entry.packedSize >= 0,
              entry.offset + entry.packedSize <= data.count else { return nil }
        return data.subdata(in: entry.offset..<(entry.offset + entry.packedSize))
    }

    /// Files (not folders) in the archive.
    public var files: [Entry] { entries.filter { !$0.isDirectory } }

    // MARK: - Parsing

    private struct Reader {
        let data: Data

        func byte(_ at: Int) throws -> UInt8 {
            guard at >= 0, at < data.count else { throw Failure.damaged }
            return data[at]
        }

        func u16(_ at: Int) throws -> Int {
            let low = try byte(at)
            let high = try byte(at + 1)
            return Int(low) | Int(high) << 8
        }

        func u32(_ at: Int) throws -> UInt64 {
            var value: UInt64 = 0
            for i in 0..<4 { value |= UInt64(try byte(at + i)) << (8 * UInt64(i)) }
            return value
        }

        /// RAR 5's variable-length number: seven bits a byte, low bits first.
        func vint(_ at: inout Int) throws -> Int {
            var value: UInt64 = 0
            for shift in stride(from: 0, to: 70, by: 7) {
                let b = try byte(at)
                at += 1
                value |= UInt64(b & 0x7F) << UInt64(shift)
                if b & 0x80 == 0 {
                    guard value <= UInt64(Int.max / 2) else { throw Failure.damaged }
                    return Int(value)
                }
            }
            throw Failure.damaged
        }

        func name(_ range: Range<Int>) throws -> String {
            guard range.lowerBound >= 0, range.upperBound <= data.count else { throw Failure.damaged }
            return String(decoding: data[range], as: UTF8.self).replacingOccurrences(of: "\\", with: "/")
        }

        /// RAR 1.5 to 4.x: blocks of CRC, type, flags and size, the marker block first.
        mutating func rar4() throws -> [Entry] {
            var entries: [Entry] = []
            var pos = 7
            while pos + 7 <= data.count {
                let type = try byte(pos + 2)
                let flags = try u16(pos + 3)
                let headSize = try u16(pos + 5)
                guard headSize >= 7 else { throw Failure.damaged }
                var addSize = try flags & 0x8000 != 0 ? Int(u32(pos + 7)) : 0
                switch type {
                case 0x73:
                    // Encrypted headers: nothing can be listed without the password.
                    if flags & 0x0080 != 0 { throw Failure.encrypted }
                case 0x74:
                    var packed = try u32(pos + 7)
                    var size = try u32(pos + 11)
                    let method = try byte(pos + 25)
                    let nameSize = try u16(pos + 26)
                    var nameStart = pos + 32
                    if flags & 0x0100 != 0 {
                        packed |= try u32(pos + 32) << 32
                        size |= try u32(pos + 36) << 32
                        nameStart += 8
                    }
                    guard nameStart + nameSize <= pos + headSize, packed < UInt64(Int.max / 2), size < UInt64(Int.max / 2)
                    else { throw Failure.damaged }
                    var nameEnd = nameStart + nameSize
                    // A Unicode name follows the plain one after a zero byte.
                    if flags & 0x0200 != 0, let zero = data[nameStart..<nameEnd].firstIndex(of: 0) { nameEnd = zero }
                    if flags & 0x0004 != 0 { throw Failure.encrypted }
                    if flags & 0x0003 != 0 { throw Failure.multiVolume }
                    addSize = Int(packed)
                    entries.append(Entry(
                        path: try name(nameStart..<nameEnd), offset: pos + headSize, packedSize: Int(packed), size: Int(size),
                        isStored: method == 0x30, isDirectory: flags & 0x00E0 == 0x00E0))
                case 0x7B:
                    return entries
                default:
                    break
                }
                let next = pos + headSize + addSize
                guard next > pos else { throw Failure.damaged }
                pos = next
            }
            return entries
        }

        /// RAR 5: blocks of CRC, size, type and flags as variable-length numbers.
        mutating func rar5() throws -> [Entry] {
            var entries: [Entry] = []
            var pos = 8
            while pos + 4 < data.count {
                var p = pos + 4
                let headerSize = try vint(&p)
                let headerEnd = p + headerSize
                guard headerSize > 0, headerEnd <= data.count else { throw Failure.damaged }
                let type = try vint(&p)
                let flags = try vint(&p)
                let extraSize = try flags & 0x0001 != 0 ? vint(&p) : 0
                let dataSize = try flags & 0x0002 != 0 ? vint(&p) : 0
                switch type {
                case 4:
                    throw Failure.encrypted
                case 2:
                    let fileFlags = try vint(&p)
                    let size = try vint(&p)
                    _ = try vint(&p) // attributes
                    if fileFlags & 0x0002 != 0 { p += 4 } // modification time
                    if fileFlags & 0x0004 != 0 { p += 4 } // CRC32
                    let compression = try vint(&p)
                    _ = try vint(&p) // host OS
                    let nameLength = try vint(&p)
                    guard p + nameLength <= headerEnd, extraSize <= headerSize else { throw Failure.damaged }
                    let path = try name(p..<(p + nameLength))
                    if try hasEncryptionRecord(from: headerEnd - extraSize, to: headerEnd) { throw Failure.encrypted }
                    if flags & 0x0018 != 0 { throw Failure.multiVolume }
                    entries.append(Entry(
                        path: path, offset: headerEnd, packedSize: dataSize, size: size,
                        isStored: (compression >> 7) & 0x7 == 0, isDirectory: fileFlags & 0x0001 != 0))
                case 5:
                    return entries
                default:
                    break
                }
                let next = headerEnd + dataSize
                guard next > pos else { throw Failure.damaged }
                pos = next
            }
            return entries
        }

        /// Whether a file header's extra area holds an encryption record (type 1).
        func hasEncryptionRecord(from start: Int, to end: Int) throws -> Bool {
            var at = start
            while at < end {
                let size = try vint(&at)
                let recordStart = at
                if try vint(&at) == 1 { return true }
                guard size > 0 else { throw Failure.damaged }
                at = recordStart + size
            }
            return false
        }
    }
}
