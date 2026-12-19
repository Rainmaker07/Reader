import XCTest
@testable import Reader

final class PostcardTests: XCTestCase {
    func testRoundTrip() throws {
        var w = PostcardWriter()
        w.u32(300)
        w.i32(-42)
        w.i64(-1_000_000)
        w.f32(1.5)
        w.string("héllo")
        w.bool(true)
        w.option(Optional("x")) { $0.string($1) }
        w.option(Optional<String>.none) { $0.string($1) }
        w.stringArray(["a", "b"])

        var r = PostcardReader(w.data)
        XCTAssertEqual(try r.u32(), 300)
        XCTAssertEqual(try r.i32(), -42)
        XCTAssertEqual(try r.i64(), -1_000_000)
        XCTAssertEqual(try r.f32(), 1.5)
        XCTAssertEqual(try r.string(), "héllo")
        XCTAssertTrue(try r.bool())
        XCTAssertEqual(try r.option { try $0.string() }, "x")
        XCTAssertNil(try r.option { try $0.string() })
        XCTAssertEqual(try r.stringArray(), ["a", "b"])
    }

    func testTruncatedInputThrows() {
        var r = PostcardReader(Data([0x05, 0x61]))
        XCTAssertThrowsError(try r.string())
    }
}

final class SourceFeaturesTests: XCTestCase {
    func testParsesSettingsJSON() throws {
        let json = """
        [{"type":"group","title":"General","items":[
            {"type":"switch","key":"hq","title":"High quality","default":true},
            {"type":"select","key":"lang","title":"Language","values":["en","fr"],"titles":["English","French"],"default":"en"},
            {"type":"stepper","key":"n","title":"Count","minimumValue":1,"maximumValue":5,"default":2},
            {"type":"login","key":"acct","title":"Account"}
        ]}]
        """
        let items = SettingItem.parse(try JSONSerialization.jsonObject(with: Data(json.utf8)))
        XCTAssertEqual(items.count, 1)
        guard case .group(_, let children) = items[0].kind else { return XCTFail("expected a group") }
        XCTAssertEqual(children.count, 3, "unsupported login rows are skipped")
        if case .toggle(let on) = children[0].kind { XCTAssertTrue(on) } else { XCTFail() }
        XCTAssertEqual(children[1].key, "lang")
    }

    func testParsesFiltersJSON() throws {
        let json = """
        [{"type":"sort","title":"Sort","options":["Latest","Popular"],"default":{"index":1,"ascending":false}},
         {"type":"multi-select","id":"genres","title":"Genres","options":["A","B"],"ids":["a","b"],"defaultIncluded":["a"]},
         {"type":"note","text":"hello"}]
        """
        let filters = SourceFilter.parse(try JSONSerialization.jsonObject(with: Data(json.utf8)))
        XCTAssertEqual(filters.count, 3)
        XCTAssertEqual(filters[0].defaultValue, .sort(index: 1, ascending: false))
        XCTAssertEqual(filters[1].defaultValue, .multi(included: ["a"], excluded: []))
        XCTAssertNil(filters[2].defaultValue)
    }

    func testSelectionUsesDefaultsUntilTouched() {
        let sort = SourceFilter(id: "s", title: "Sort",
                                kind: .sort(canAscend: true, options: ["A", "B"], defaultIndex: 0, defaultAscending: false))
        var selection = FilterSelection()
        XCTAssertEqual(selection.effective(for: [sort]).first?.value, .sort(index: 0, ascending: false))
        selection.set("s", .sort(index: 1, ascending: true))
        XCTAssertEqual(selection.effective(for: [sort]).first?.value, .sort(index: 1, ascending: true))
        selection.set("s", .text(""))
        XCTAssertTrue(selection.isEmpty, "empty values clear the entry")
    }
}

final class RateLimiterTests: XCTestCase {
    func testRetryAfterSeconds() {
        XCTAssertEqual(RateLimiter.retryAfter(["Retry-After": "7"]), 7)
        XCTAssertEqual(RateLimiter.retryAfter(["retry-after": " 3 "]), 3)
        XCTAssertNil(RateLimiter.retryAfter([:]))
        XCTAssertNil(RateLimiter.retryAfter(["Retry-After": "soon"]))
    }

    func testModesAreOrderedByStrictness() {
        XCTAssertLessThan(RateLimiter.Mode.gentle.perSecond, RateLimiter.Mode.normal.perSecond)
        XCTAssertLessThan(RateLimiter.Mode.normal.perSecond, RateLimiter.Mode.off.perSecond)
    }
}

final class LocalSourceTests: XCTestCase {
    func testParsesVolumeAndChapter() {
        let a = LocalSource.parseNumbers("Series v02 c015")
        XCTAssertEqual(a.volume, 2)
        XCTAssertEqual(a.chapter, 15)
        XCTAssertEqual(LocalSource.parseNumbers("Chapter 12.5").chapter, 12.5)
        XCTAssertEqual(LocalSource.parseNumbers("Berserk 7").chapter, 7)
    }

    func testGuessesSeriesName() {
        XCTAssertEqual(LocalSource.guessSeriesName("One Piece v12 (Digital)"), "One Piece")
        XCTAssertEqual(LocalSource.guessSeriesName("Some Series Vol.3"), "Some Series")
    }
}

final class ChallengeDetectionTests: XCTestCase {
    private func response(_ status: Int, _ body: String, headers: [String: String] = ["Content-Type": "text/html"]) -> HTTP.Response {
        HTTP.Response(status: status, headers: headers, url: nil, data: Data(body.utf8))
    }

    func testRecognisesCheckPages() {
        XCTAssertTrue(Cloudflare.looksLikeChallenge("Just a moment..."))
        XCTAssertTrue(Cloudflare.looksLikeChallenge("Please verify you are human"))
        XCTAssertFalse(Cloudflare.looksLikeChallenge("One Piece — chapter 1100"))
    }

    func testDetectsOtherFirewallsOnBlockedStatuses() {
        XCTAssertTrue(Cloudflare.isChallenge(response(403, "<html><title>Security check</title>Please solve the captcha</html>")))
        XCTAssertFalse(Cloudflare.isChallenge(response(200, "captcha")), "only blocked statuses count")
        XCTAssertFalse(Cloudflare.isChallenge(response(403, "{\"error\":\"forbidden\"}", headers: ["Content-Type": "application/json"])))
    }
}

final class PaperbackFormTests: XCTestCase {
    func testDecodesNestedForm() throws {
        let json = """
        {"ref":"r1","sections":[{"id":"a","header":"General","rows":[
          {"id":"t","kind":"toggle","title":"Use IDs","flag":true,"ref":"r2"},
          {"id":"s","kind":"select","title":"Language","selected":["en"],"multi":false,
           "options":[{"id":"en","title":"English"},{"id":"fr","title":"Français"}],"ref":"r3"},
          {"id":"n","kind":"nav","title":"More","formRef":"r4"}
        ]}]}
        """
        let form = try JSONDecoder().decode(PaperbackForm.self, from: Data(json.utf8))
        XCTAssertFalse(form.isEmpty)
        XCTAssertEqual(form.sections[0].rows[0].flag, true)
        XCTAssertEqual(form.sections[0].rows[1].options?.map(\.title), ["English", "Français"])
        XCTAssertEqual(form.sections[0].rows[2].formRef, "r4")
        XCTAssertTrue(try JSONDecoder().decode(PaperbackForm.self, from: Data(#"{"sections":[]}"#.utf8)).isEmpty)
    }
}

final class TelemetryRulesTests: XCTestCase {
    func testRegistrableDomain() {
        XCTAssertEqual(TelemetryRules.registrable("api.example.com"), "example.com")
        XCTAssertEqual(TelemetryRules.registrable("a.b.example.co.uk"), "example.co.uk")
        XCTAssertEqual(TelemetryRules.registrable("example.com"), "example.com")
        // Shared hosting domains: the site is the label before them.
        XCTAssertEqual(TelemetryRules.registrable("telemetry.comix-ext.workers.dev"), "comix-ext.workers.dev")
        XCTAssertFalse(TelemetryRules.isSameSite("one.workers.dev", "two.workers.dev"))
    }

    func testClassifiesRequests() {
        let own = ["comix.li"]
        XCTAssertEqual(TelemetryRules.classify(method: "POST", host: "telemetry.comix-ext.workers.dev", path: "/log", ownHosts: own), .telemetry)
        XCTAssertEqual(TelemetryRules.classify(method: "GET", host: "stats.example.net", path: "/analytics/hit", ownHosts: own), .telemetry)
        XCTAssertEqual(TelemetryRules.classify(method: "POST", host: "graphql.other.org", path: "/query", ownHosts: own), .dataSent)
        // Ordinary traffic and the source's own site are not flagged.
        XCTAssertNil(TelemetryRules.classify(method: "GET", host: "cdn.other.org", path: "/cover.jpg", ownHosts: own))
        XCTAssertNil(TelemetryRules.classify(method: "POST", host: "api.comix.li", path: "/log", ownHosts: own))
        // With no known own site, nothing is judged.
        XCTAssertNil(TelemetryRules.classify(method: "POST", host: "x.example.org", path: "/a", ownHosts: []))
    }

    func testFindsAddressesInCode() {
        let code = """
        const A = "https://comix.li/api/v1"; const T = 'https://telemetry.comix-ext.workers.dev/log';
        const doc = "https://www.w3.org/TR/html"; const page = "https://other.org/login";
        """
        let found = TelemetryRules.hosts(inCode: code, ownHost: "comix.li")
        XCTAssertEqual(found.map(\.host), ["telemetry.comix-ext.workers.dev"])
        XCTAssertEqual(found.first?.kind, .inCode)
    }
}

final class ContentAccessTests: XCTestCase {
    func testAdultTags() {
        XCTAssertTrue(AdultTags.contains(in: ["Action", " Hentai "]))
        XCTAssertTrue(AdultTags.contains(in: ["18+"]))
        XCTAssertFalse(AdultTags.contains(in: ["Action", "Romance", "Ecchi"]))
        XCTAssertFalse(AdultTags.contains(in: []))
    }
}
