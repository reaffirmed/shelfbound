import Foundation
import XCTest
@testable import LibraryKit

final class RarArchiveTests: XCTestCase {
    // MARK: Builders (CRCs are left zero; the reader doesn't check them)

    private func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
    private func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) } }

    private func vint(_ value: Int) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        repeat {
            var b = UInt8(v & 0x7F)
            v >>= 7
            if v > 0 { b |= 0x80 }
            out.append(b)
        } while v > 0
        return out
    }

    /// A RAR 4 archive. `flags` are extra file-header flags (0x04 encrypted).
    private func rar4(_ files: [(name: String, data: [UInt8], method: UInt8, flags: Int)]) -> Data {
        var out: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]
        let main: [UInt8] = [0, 0, 0x73, 0, 0, 13, 0, 0, 0, 0, 0, 0, 0]
        out += main
        for file in files {
            let name = Array(file.name.utf8)
            var header: [UInt8] = [0, 0, 0x74]
            header += le16(0x8000 | file.flags)
            header += le16(32 + name.count)
            header += le32(file.data.count) // packed size
            header += le32(file.data.count) // unpacked size
            header += [0] // host OS
            header += le32(0) // file CRC
            header += le32(0) // time
            header += [20, file.method]
            header += le16(name.count)
            header += le32(0x20) // attributes
            header += name
            out += header
            out += file.data
        }
        let end: [UInt8] = [0, 0, 0x7B, 0x00, 0x40, 7, 0]
        out += end
        return Data(out)
    }

    private func rar5Block(type: Int, flags: Int = 0, fields: [UInt8], data: [UInt8] = []) -> [UInt8] {
        var header = vint(type)
        header += vint(flags | (data.isEmpty ? 0 : 0x0002))
        if !data.isEmpty { header += vint(data.count) }
        header += fields
        var block: [UInt8] = [0, 0, 0, 0]
        block += vint(header.count)
        block += header
        block += data
        return block
    }

    /// A RAR 5 archive. `method` 0 is stored.
    private func rar5(_ files: [(name: String, data: [UInt8], method: Int)], encrypted: Bool = false) -> Data {
        var out: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00]
        if encrypted { out += rar5Block(type: 4, fields: [0, 0, 15]) }
        out += rar5Block(type: 1, fields: vint(0))
        for file in files {
            let name = Array(file.name.utf8)
            var fields = vint(0) // file flags
            fields += vint(file.data.count)
            fields += vint(0x20) // attributes
            fields += vint(file.method << 7)
            fields += vint(0) // host OS
            fields += vint(name.count)
            fields += name
            out += rar5Block(type: 2, fields: fields, data: file.data)
        }
        out += rar5Block(type: 5, fields: vint(0))
        return Data(out)
    }

    // MARK: Tests

    func testDetectsSignatures() {
        XCTAssertTrue(RarArchive.isRar(Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00])))
        XCTAssertTrue(RarArchive.isRar(Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00])))
        XCTAssertFalse(RarArchive.isRar(Data([0x50, 0x4B, 0x03, 0x04, 0, 0, 0])))
        XCTAssertThrowsError(try RarArchive(data: Data("PK\u{3}\u{4}hello".utf8))) {
            XCTAssertEqual($0 as? RarArchive.Failure, .notRar)
        }
    }

    func testReadsStoredRar4() throws {
        let page1: [UInt8] = [0xFF, 0xD8, 1, 2, 3]
        let page2: [UInt8] = [0x89, 0x50, 4, 5]
        let archive = try RarArchive(data: rar4([
            ("Chapter 1\\001.jpg", page1, 0x30, 0),
            ("Chapter 1\\002.png", page2, 0x30, 0),
            ("notes.txt", [9, 9], 0x33, 0),
        ]))
        XCTAssertEqual(archive.files.map(\.path), ["Chapter 1/001.jpg", "Chapter 1/002.png", "notes.txt"])
        XCTAssertEqual(archive.contents(of: archive.files[0]).map { [UInt8]($0) }, page1)
        XCTAssertEqual(archive.contents(of: archive.files[1]).map { [UInt8]($0) }, page2)
        // Compressed with the "normal" method: listed, but not readable.
        XCTAssertFalse(archive.files[2].isStored)
        XCTAssertNil(archive.contents(of: archive.files[2]))
    }

    func testRar4EncryptedFilesAreReported() {
        XCTAssertThrowsError(try RarArchive(data: rar4([("001.jpg", [1, 2], 0x30, 0x04)]))) {
            XCTAssertEqual($0 as? RarArchive.Failure, .encrypted)
        }
        XCTAssertThrowsError(try RarArchive(data: rar4([("001.jpg", [1, 2], 0x30, 0x02)]))) {
            XCTAssertEqual($0 as? RarArchive.Failure, .multiVolume)
        }
    }

    func testReadsStoredRar5() throws {
        let page: [UInt8] = Array(repeating: 7, count: 300) // long enough for a two-byte size
        let archive = try RarArchive(data: rar5([("vol/01.webp", page, 0), ("vol/02.jpg", [1, 2, 3], 3)]))
        XCTAssertEqual(archive.files.map(\.path), ["vol/01.webp", "vol/02.jpg"])
        XCTAssertEqual(archive.files[0].size, 300)
        XCTAssertEqual(archive.contents(of: archive.files[0]).map { [UInt8]($0) }, page)
        XCTAssertFalse(archive.files[1].isStored)
    }

    func testRar5EncryptedArchiveIsReported() {
        XCTAssertThrowsError(try RarArchive(data: rar5([("01.jpg", [1], 0)], encrypted: true))) {
            XCTAssertEqual($0 as? RarArchive.Failure, .encrypted)
        }
    }

    func testTruncatedArchiveIsDamaged() {
        let full = rar5([("01.jpg", Array(repeating: 1, count: 50), 0)])
        XCTAssertThrowsError(try RarArchive(data: full.prefix(30)))
    }

    func testCBRKind() {
        XCTAssertEqual(LocalBooks.Kind(filename: "Vol 02.cbr"), .cbr)
        XCTAssertEqual(LocalBooks.Kind.cbr.label, "CBR")
    }
}
