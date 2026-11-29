import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ShelfCore

final class ShelfCoreTests: XCTestCase {
    func testAccountManifestAndWorkState() throws {
        let json = #"""
        {"id":"org.example.ao3","name":"AO3","version":"1.2.0","kind":"text","languages":["en"],
         "contentRating":"explicit","domains":["archiveofourown.org"],
         "capabilities":["filters","account"],"account":{"loginURL":"https://archiveofourown.org/users/login"}}
        """#
        let manifest = try JSONDecoder().decode(SourceManifest.self, from: Data(json.utf8))
        XCTAssertTrue(manifest.has(.account))
        XCTAssertEqual(manifest.account?.loginURL.absoluteString, "https://archiveofourown.org/users/login")

        // Sources from before accounts still decode, without the field.
        let old = try JSONDecoder().decode(SourceManifest.self, from: Data(json.replacingOccurrences(of: #","account":{"loginURL":"https://archiveofourown.org/users/login"}"#, with: "").utf8))
        XCTAssertNil(old.account)

        let work = try JSONDecoder().decode(Work.self, from: Data(#"{"id":"1","title":"T","authors":[],"account":{"markedForLater":true,"subscribed":false}}"#.utf8))
        XCTAssertEqual(work.account, WorkAccountState(markedForLater: true, subscribed: false, kudos: nil))
    }

    func testNewFilterKindsAndTagSearch() throws {
        let json = #"""
        [{"id":"sort","label":"Sort","type":"select","options":[{"id":"a","label":"A"}],"default":["a"]},
         {"id":"fandom","label":"Fandoms","type":"tags","excludable":true,"suggests":true,"workField":"fandoms"},
         {"id":"genre","label":"Genres","type":"tags","options":[{"id":"Action","label":"Action"}],"workField":"tags"},
         {"id":"rating","label":"Rating","type":"select","options":[{"id":"","label":"Any"},{"id":"13","label":"Explicit"}],"workField":"rating"},
         {"id":"words","label":"Words","type":"range","placeholder":"words"},
         {"id":"future","label":"Later","type":"hologram"}]
        """#
        let filters = try JSONDecoder().decode(LossyArray<SearchFilter>.self, from: Data(json.utf8)).elements
        // A kind this version doesn't know is dropped, not fatal.
        XCTAssertEqual(filters.map(\.id), ["sort", "fandom", "genre", "rating", "words"])
        XCTAssertEqual(filters[1].type, .tags)
        XCTAssertEqual(filters[1].excludable, true)
        XCTAssertEqual(filters[4].placeholder, "words")

        XCTAssertFalse(filters[0].isActive(in: ["sort": ["a"]]))
        XCTAssertTrue(filters[0].isActive(in: ["sort": ["b"]]))
        XCTAssertFalse(filters[4].isActive(in: ["words": ["", ""]]))
        XCTAssertTrue(filters[4].isActive(in: ["words": ["1000", ""]]))
        XCTAssertTrue(filters[1].isActive(in: ["fandom.exclude": ["X"]]))

        let fandom = TagSearch.values(for: "Naruto", field: "fandoms", in: filters)
        XCTAssertEqual(fandom?["fandom"], ["Naruto"])
        XCTAssertEqual(fandom?["sort"], ["a"])
        XCTAssertEqual(TagSearch.values(for: "Naruto", field: "fandoms", in: filters, exclude: true)?["fandom.exclude"], ["Naruto"])
        XCTAssertEqual(TagSearch.values(for: "action", field: "tags", in: filters)?["genre"], ["Action"])
        // Not excludable, so no "without" search.
        XCTAssertNil(TagSearch.values(for: "Action", field: "tags", in: filters, exclude: true))
        XCTAssertEqual(TagSearch.values(for: "Explicit", field: "rating", in: filters)?["rating"], ["13"])
        XCTAssertNil(TagSearch.values(for: "Weird", field: "rating", in: filters))
        XCTAssertNil(TagSearch.values(for: "Hinata", field: "characters", in: filters))
    }

    func testDomainPolicy() {
        let policy = DomainPolicy(patterns: ["example.org", "*.cdn.example.net"])
        XCTAssertTrue(policy.allows(URL(string: "https://example.org/works/1")!))
        XCTAssertFalse(policy.allows(URL(string: "https://evil-example.org/")!))
        XCTAssertTrue(policy.allows(URL(string: "https://img.cdn.example.net/a.png")!))
        XCTAssertTrue(policy.allows(URL(string: "https://cdn.example.net/a.png")!))
        XCTAssertFalse(policy.allows(URL(string: "file:///etc/passwd")!))
    }

    func testChapterContentRoundTrip() throws {
        let content = ChapterContent.text(html: "<p>Hi</p>", notesBefore: "n", notesAfter: nil)
        let data = try JSONEncoder().encode(content)
        XCTAssertEqual(try JSONDecoder().decode(ChapterContent.self, from: data), content)
    }

    func testReaderDocumentEscapesTitleAndBlocksScripts() {
        let html = ReaderDocument.html(title: "<script>", body: "<p>x</p>", style: ReaderStyle())
        XCTAssertTrue(html.contains("&lt;script&gt;"))
        XCTAssertTrue(html.contains("default-src 'none'"))
    }

    func testRatingOrder() {
        XCTAssertTrue(ContentRating.safe < .explicit)
    }
}

final class BrowserVerificationTests: XCTestCase {
    func testDetectsCloudflareChallenges() {
        XCTAssertTrue(BrowserChallenge.isChallenge(status: 403, headers: ["cf-mitigated": "challenge"], body: ""))
        XCTAssertTrue(BrowserChallenge.isChallenge(
            status: 503, headers: ["server": "cloudflare"],
            body: "<!DOCTYPE html><html><head><title>Just a moment...</title>"))
        XCTAssertTrue(BrowserChallenge.isChallenge(
            status: 403, headers: ["cf-ray": "8a1"], body: #"<script src="/cdn-cgi/challenge-platform/h/b/orchestrate/chl_page/v1"></script>"#))
    }

    func testIgnoresOrdinaryErrorsAndPages() {
        XCTAssertFalse(BrowserChallenge.isChallenge(status: 200, headers: ["server": "cloudflare"], body: "<title>Just a moment</title>"))
        XCTAssertFalse(BrowserChallenge.isChallenge(status: 403, headers: ["server": "nginx"], body: "<title>Just a moment</title>"))
        XCTAssertFalse(BrowserChallenge.isChallenge(status: 404, headers: ["server": "cloudflare"], body: "Not found"))
        XCTAssertFalse(BrowserChallenge.isChallenge(status: 403, headers: ["server": "cloudflare"], body: "Forbidden"))
        // Cloudflare puts this script on ordinary pages, including a site's own error pages.
        XCTAssertFalse(BrowserChallenge.isChallenge(
            status: 503, headers: ["server": "cloudflare"],
            body: #"<title>Down for maintenance</title><script src="/cdn-cgi/challenge-platform/scripts/jsd/main.js"></script>"#))
    }

    func testOwnCookieHeaderKeepsStoredCookies() {
        XCTAssertEqual(
            CookieHeader.merge("toonily-mature=1", stored: [("cf_clearance", "abc"), ("__cf_bm", "x")]),
            "toonily-mature=1; cf_clearance=abc; __cf_bm=x")
        // The request's own value wins over a stored one with the same name.
        XCTAssertEqual(CookieHeader.merge("a=1; b=2", stored: [("b", "old"), ("c", "3")]), "a=1; b=2; c=3")
        XCTAssertEqual(CookieHeader.merge("", stored: [("cf_clearance", "abc")]), "cf_clearance=abc")
    }

    func testRequestWithOwnCookieHeaderGetsStoredCookies() throws {
        let storage = try XCTUnwrap(URLSessionConfiguration.ephemeral.httpCookieStorage)
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .domain: ".example.com", .path: "/", .name: "cf_clearance", .value: "abc",
            .expires: Date().addingTimeInterval(3600),
        ]))
        storage.setCookie(cookie)
        var request = URLRequest(url: URL(string: "https://example.com/series/")!)
        request.setValue("mature=1", forHTTPHeaderField: "Cookie")
        XCTAssertTrue(request.includeStoredCookies(from: storage))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "mature=1; cf_clearance=abc")
        XCTAssertFalse(request.httpShouldHandleCookies)

        // Without its own header, URLSession adds the stored cookies itself.
        var plain = URLRequest(url: URL(string: "https://example.com/")!)
        XCTAssertFalse(plain.includeStoredCookies(from: storage))
        XCTAssertNil(plain.value(forHTTPHeaderField: "Cookie"))
        XCTAssertTrue(plain.httpShouldHandleCookies)
    }

    func testClearanceAppliesToSubdomainsOfTheVerifiedDomain() {
        let store = ClearanceStore(defaults: nil)
        store.record(host: "Example.org", userAgent: "UA-1")
        XCTAssertEqual(store.userAgent(for: URL(string: "https://example.org/a")!), "UA-1")
        XCTAssertEqual(store.userAgent(for: URL(string: "https://cdn.example.org/a.jpg")!), "UA-1")
        XCTAssertNil(store.userAgent(for: URL(string: "https://org/")!))
        XCTAssertNil(store.userAgent(for: URL(string: "https://example.com/")!))
        store.remove(host: "example.org")
        XCTAssertNil(store.userAgent(for: URL(string: "https://example.org/a")!))
    }
}

final class WidgetSnapshotTests: XCTestCase {
    func testLinksRoundTripOddIDs() {
        let key = WorkKey(sourceID: "org.example.ao3", workID: "series/42?x=1&y=2")
        XCTAssertEqual(WidgetSnapshot.workKey(from: WidgetSnapshot.link(to: key)), key)
        XCTAssertNil(WidgetSnapshot.workKey(from: URL(string: "shelfbound://add-repo?url=x")!))
    }
}

final class ServerConfigTests: XCTestCase {
    func testFillsImageHeaders() {
        let config = ServerConfig(
            fields: [.init(id: "url", label: "Address", type: .url), .init(id: "apiKey", label: "API key", type: .secret)],
            imageHeaders: ["X-API-Key": "{apiKey}", "X-Note": "fixed", "X-Both": "{url}|{apiKey}"])
        XCTAssertEqual(config.filledImageHeaders(["apiKey": "k1", "url": "https://h"]),
                       ["X-API-Key": "k1", "X-Note": "fixed", "X-Both": "https://h|k1"])
        // A header whose value is missing is left out rather than sent half-filled.
        XCTAssertEqual(config.filledImageHeaders(["url": "https://h"]), ["X-Note": "fixed"])
        XCTAssertNil(ServerConfig.fill("{open", with: [:]))
        XCTAssertEqual(ServerConfig.host(of: "192.168.1.20:25600/"), "192.168.1.20")
        XCTAssertEqual(ServerConfig.normalized("komga.local:25600/"), "https://komga.local:25600")
    }
}
