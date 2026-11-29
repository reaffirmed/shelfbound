import XCTest
@testable import ShelfCore

final class ReaderFeatureTests: XCTestCase {
    func testTapZonesMatchTheOldReaderByDefault() {
        XCTAssertEqual(TapZones.action(x: 0.1, y: 0.5, layout: .sides), .previous)
        XCTAssertEqual(TapZones.action(x: 0.9, y: 0.5, layout: .sides), .next)
        XCTAssertEqual(TapZones.action(x: 0.5, y: 0.5, layout: .sides), .menu)
        // Right to left: going on is to the left.
        XCTAssertEqual(TapZones.action(x: 0.1, y: 0.5, layout: .sides, mirrored: true), .next)
        XCTAssertEqual(TapZones.action(x: 0.1, y: 0.5, layout: .sides, invert: .horizontal, mirrored: true), .previous)
        XCTAssertEqual(TapZones.action(x: 0.5, y: 0.1, layout: .kindle), .menu)
        XCTAssertEqual(TapZones.action(x: 0.5, y: 0.9, layout: .edges), .previous)
        XCTAssertEqual(TapZones.action(x: 0.5, y: 0.1, layout: .lShape), .previous)
        XCTAssertEqual(TapZones.action(x: 0.5, y: 0.1, layout: .lShape, invert: .vertical), .next)
        XCTAssertEqual(TapZones.grid(.off).flatMap { $0 }.filter { $0 != .menu }.count, 0)
    }

    func testBorderCropFindsWhiteMargins() {
        let width = 40, height = 40
        var gray = [UInt8](repeating: 255, count: width * height)
        for y in 8..<32 { for x in 5..<35 { gray[y * width + x] = 20 } }
        let insets = BorderCrop.insets(gray: gray, width: width, height: height)
        XCTAssertNotNil(insets)
        XCTAssertEqual(insets!.left, 4.0 / 40, accuracy: 0.001)
        XCTAssertEqual(insets!.top, 7.0 / 40, accuracy: 0.001)
        let sides = BorderCrop.insets(gray: gray, width: width, height: height, sidesOnly: true)
        XCTAssertEqual(sides?.top, 0)
        // A busy page with no margin is left alone.
        let noise = (0..<(width * height)).map { UInt8(($0 * 37) % 256) }
        XCTAssertNil(BorderCrop.insets(gray: noise, width: width, height: height))
        // A blank page too.
        XCTAssertNil(BorderCrop.insets(gray: [UInt8](repeating: 255, count: width * height), width: width, height: height))
    }

    func testDeepLinks() {
        let key = WorkKey(sourceID: "org.example", workID: "42")
        for link in [DeepLink.open(key), .read(key, chapterID: "c 1"), .search(query: "hollow tide", sourceID: nil),
                     .tab(.history), .updates, .downloads, .insights, .browse(URL(string: "https://example.org/a?b=1")!),
                     .addRepo("https://example.github.io/repo")] {
            XCTAssertEqual(DeepLink.parse(link.url), link)
        }
        XCTAssertEqual(DeepLink.parse(URL(string: "shelfbound://search")!), .tab(.search))
        XCTAssertNil(DeepLink.parse(URL(string: "shelfbound://browse?url=javascript:alert(1)")!))
        XCTAssertNil(DeepLink.parse(URL(string: "https://example.org/open")!))
    }

    func testServerAddresses() {
        XCTAssertEqual(ServerConfig.host(of: "http://192.168.1.4:25600/"), "192.168.1.4")
        XCTAssertEqual(ServerConfig.host(of: "komga.example.org"), "komga.example.org")
        XCTAssertNil(ServerConfig.host(of: "ftp://x"))
        XCTAssertEqual(ServerConfig.normalized("komga.example.org/"), "https://komga.example.org")
    }
}
