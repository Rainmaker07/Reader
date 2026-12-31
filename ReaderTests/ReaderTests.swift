import SwiftData
import SwiftUI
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

    @MainActor
    func testHidingSettingAlsoCoversHistory() {
        var manga = Manga(sourceId: "s", id: "m", title: "T")
        manga.tags = ["18+"]
        let record = ChapterProgress(manga: manga, chapter: Chapter(id: "1"))
        XCTAssertFalse(ContentAccess.shared.lists(record, hideAdult: true))
        XCTAssertTrue(ContentAccess.shared.lists(record, hideAdult: false))
        // The downloads screen goes by the same rule.
        XCTAssertFalse(ContentAccess.shared.lists(manga, hideAdult: true))
        XCTAssertTrue(ContentAccess.shared.lists(manga, hideAdult: false))
    }
}

final class KnownAdultSourceTests: XCTestCase {
    @MainActor
    func testRemovedAdultSourceStaysAdult() {
        var info = SourceInfo(id: "test.removed.source", name: "N", version: "1", kind: .paperback)
        info.isNSFW = true
        KnownAdultSources.note(info)
        XCTAssertTrue(ContentAccess.shared.isAdultSource(info.id))
        XCTAssertFalse(ContentAccess.shared.lists(Manga(sourceId: info.id, id: "m", title: "T"), hideAdult: true))
        info.isNSFW = false
        KnownAdultSources.note(info)
        XCTAssertFalse(ContentAccess.shared.isAdultSource(info.id))
    }
}

final class VaultCryptoTests: XCTestCase {
    func testSealRoundTripAndWrongKey() throws {
        let key = VaultCrypto.newKey()
        let blob = try VaultCrypto.seal(Data("hello".utf8), with: key)
        XCTAssertEqual(try VaultCrypto.open(blob, with: key), Data("hello".utf8))
        XCTAssertThrowsError(try VaultCrypto.open(blob, with: VaultCrypto.newKey()))
    }

    func testFileSealingHeader() throws {
        let key = VaultCrypto.newKey()
        let plain = Data([1, 2, 3, 4, 5, 6, 7, 8, 9])
        let sealed = try FileVault.seal(plain, adult: true, key: key)
        XCTAssertTrue(FileVault.isSealed(sealed))
        XCTAssertFalse(FileVault.isSealed(plain))
        XCTAssertEqual(try FileVault.open(sealed, key: key), plain)
    }

    func testPasscodeWrapRoundTrip() throws {
        let key = VaultCrypto.newKey()
        let blob = try Vault.wrap(key, pin: "123456", rounds: 1_000)
        XCTAssertEqual(Vault.unwrap(blob, pin: "123456", rounds: 1_000).map(VaultCrypto.bytes), VaultCrypto.bytes(key))
        XCTAssertNil(Vault.unwrap(blob, pin: "654321", rounds: 1_000))
    }

    func testBackupEncryption() throws {
        let data = Data("{\"version\":1}".utf8)
        let sealed = try BackupCrypto.encrypt(data, password: "pw", rounds: 1_000)
        XCTAssertTrue(BackupCrypto.isEncrypted(sealed))
        XCTAssertFalse(BackupCrypto.isEncrypted(data))
        XCTAssertEqual(try BackupCrypto.decrypt(sealed, password: "pw", rounds: 1_000), data)
        XCTAssertThrowsError(try BackupCrypto.decrypt(sealed, password: "nope", rounds: 1_000))
    }

    func testSplitKeepsAdultApartAndSharedShelvesInBoth() {
        func entry(_ id: String, shelves: [String]) -> Backup.Entry {
            Backup.Entry(key: "s|\(id)", sourceId: "s", mangaId: id, title: id, coverURLString: nil, mangaData: nil,
                         addedAt: .now, lastReadAt: nil, categoryIds: shelves, lastChapterCount: 0, unreadCount: 0)
        }
        var full = Backup()
        full.entries = [entry("a", shelves: ["x", "y"]), entry("b", shelves: ["x", "z"])]
        full.categories = [.init(id: "x", name: "X", order: 0), .init(id: "y", name: "Y", order: 1),
                           .init(id: "z", name: "Z", order: 2), .init(id: "w", name: "W", order: 3)]
        let parts = Vault.split(full, sticky: ["s|b"]) { _, _ in false }
        XCTAssertEqual(parts.sfw.entries.map(\.mangaId), ["a"])
        XCTAssertEqual(parts.adult.entries.map(\.mangaId), ["b"])
        XCTAssertEqual(Set(parts.sfw.categories.map(\.id)), ["x", "y", "w"])
        XCTAssertEqual(Set(parts.adult.categories.map(\.id)), ["x", "z"])
    }

    func testSnapshotFileRoundTrip() throws {
        let key = VaultCrypto.newKey()
        let url = FileManager.default.temporaryDirectory.appending(path: "snap-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: url) }
        var backup = Backup()
        backup.categories = [.init(id: "c", name: "C", order: 0, colorName: "red")]
        try Vault.writeSnapshot(backup, to: url, adult: false, key: key)
        let back = try Vault.readSnapshot(url, key: key)
        XCTAssertEqual(back.categories.first?.colorName, "red")
        XCTAssertThrowsError(try Vault.readSnapshot(url, key: VaultCrypto.newKey()))
    }
}

final class RobustnessTests: XCTestCase {
    func testChapterNumbersOutOfRangeDontTrap() {
        XCTAssertEqual(12.0.cleanNumber, "12")
        XCTAssertEqual(12.5.cleanNumber, "12.5")
        XCTAssertFalse(1e300.cleanNumber.isEmpty)
        XCTAssertFalse(Double.nan.cleanNumber.isEmpty)
        XCTAssertFalse(Double.infinity.cleanNumber.isEmpty)
    }

    func testClampedConversions() {
        XCTAssertEqual(Double.nan.clampedInt64, 0)
        XCTAssertEqual(1e300.clampedInt64, .max)
        XCTAssertEqual((-Double.infinity).clampedInt64, .min)
        XCTAssertEqual(1e12.clampedInt32, .max)
        XCTAssertEqual((-3.7).clampedInt32, -3)
    }

    func testPostcardRejectsImpossibleLengths() {
        // A length of 2^64 - 1, as a corrupt answer could claim.
        let huge = Data([0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01])
        var text = PostcardReader(huge)
        XCTAssertThrowsError(try text.string())
        var list = PostcardReader(huge)
        XCTAssertThrowsError(try list.stringArray())
    }

    func testDamagedWasmThrows() {
        let header: [UInt8] = [0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]
        XCTAssertThrowsError(try WasmBinary(header + [0x01, 0xff, 0xff, 0xff, 0xff, 0x0f]))
    }

    func testLogExcerpt() {
        XCTAssertEqual(RequestLog.excerpt(Data("hello".utf8)), "hello")
        XCTAssertEqual(RequestLog.excerpt(Data([0x89, 0x50, 0x00, 0x01])), "(4 bytes of binary data)")
        XCTAssertLessThanOrEqual(RequestLog.excerpt(Data(repeating: 0x61, count: 1_000_000)).count, 3000)
    }

    func testMangaCoderReturnsTheStoredTitle() throws {
        let manga = Manga(sourceId: "s", id: "1", title: "One")
        let data = try JSONEncoder().encode(manga)
        XCTAssertEqual(MangaCoder.decode(data), manga)
        XCTAssertEqual(MangaCoder.decode(data), manga)
        XCTAssertNil(MangaCoder.decode(Data("nope".utf8)))
    }

    func testSavesFromAnEarlierTurnAreSkipped() {
        let writer = VaultWriter()
        let old = writer.turn
        XCTAssertEqual(writer.write(turn: old) { 1 }, 1)
        writer.retire()
        XCTAssertNil(writer.write(turn: old) { 1 })
        XCTAssertEqual(writer.write(turn: writer.turn) { 2 }, 2)
    }

    func testDamagedArchiveThrows() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "bad-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: url) }
        // An end record that points at a directory which isn't there.
        let bytes: [UInt8] = [0x50, 0x4b, 0x05, 0x06, 0, 0, 0, 0, 5, 0, 5, 0, 0xff, 0, 0, 0, 0xff, 0xff, 0, 0, 0, 0]
        try Data(bytes).write(to: url)
        XCTAssertTrue((try? ZipArchive(url: url))?.entries.isEmpty ?? true)
    }

    func testLongStripsAreDecodedByWidth() {
        XCTAssertEqual(ImageLoader.decodeLimit(width: 1000, height: 1500, limit: ImageLoader.pageDimension), ImageLoader.pageDimension)
        let strip = ImageLoader.decodeLimit(width: 800, height: 12_000, limit: ImageLoader.pageDimension)
        XCTAssertGreaterThan(strip, ImageLoader.pageDimension)
        XCTAssertLessThanOrEqual(strip, 16_000)
        // Thumbnails stay small whatever the shape.
        XCTAssertEqual(ImageLoader.decodeLimit(width: 800, height: 12_000, limit: 600), 600)
    }
}

final class CoverStoreTests: XCTestCase {
    @MainActor
    func testKeepsOneCoverPerTitle() {
        let key = "test|\(UUID().uuidString)"
        let record = CoverStore.Record(url: "https://example.com/a.jpg", digest: CoverStore.digest(Data([1])), image: Data([2, 3]))
        XCTAssertNil(CoverStore.load(key))
        CoverStore.save(record, for: key, sealing: nil)
        XCTAssertEqual(CoverStore.load(key), record)
        CoverStore.remove(key)
        XCTAssertNil(CoverStore.load(key))
    }
}

final class RenameTests: XCTestCase {
    func testRenameKeepsTheSourceTitle() {
        let entry = LibraryEntry(manga: Manga(sourceId: "s", id: "1", title: "Original", coverURL: nil))
        entry.rename(to: "  Mine ")
        XCTAssertEqual(entry.displayTitle, "Mine")
        XCTAssertEqual(entry.title, "Original")
        entry.rename(to: "")
        XCTAssertNil(entry.customTitle)
        XCTAssertEqual(entry.displayTitle, "Original")
    }
}

final class ReviewTests: XCTestCase {
    private func folder(_ files: [String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "import-\(UUID().uuidString)", directoryHint: .isDirectory)
        for file in files {
            let url = root.appending(path: file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        return root
    }

    func testFolderOfChaptersBecomesASeries() throws {
        let root = try folder(["Berserk/Vol 1.cbz", "Berserk/Vol 2.cbz", "Berserk/Extra/1.jpg", "Other/Ch 1.pdf"])
        defer { try? FileManager.default.removeItem(at: root) }
        let one = LocalSource.chapters(toImport: root.appending(path: "Berserk", directoryHint: .isDirectory))
        XCTAssertEqual(Set(one.map(\.series)), ["Berserk"])
        XCTAssertEqual(Set(one.map(\.file.lastPathComponent)), ["Vol 1.cbz", "Vol 2.cbz", "Extra"])
        // A folder of series gives each its own.
        XCTAssertEqual(Set(LocalSource.chapters(toImport: root).map(\.series)), ["Berserk", "Other"])
    }

    func testFolderOfImagesIsOneChapter() throws {
        let root = try folder(["Naruto Ch 5/1.jpg", "Naruto Ch 5/2.jpg"])
        defer { try? FileManager.default.removeItem(at: root) }
        let found = LocalSource.chapters(toImport: root.appending(path: "Naruto Ch 5", directoryHint: .isDirectory))
        XCTAssertEqual(found.map(\.series), ["Naruto"])
        XCTAssertEqual(found.map(\.file.lastPathComponent), ["Naruto Ch 5"])
    }

    func testRefererKeepsTwoPartSuffixes() {
        XCTAssertEqual(HTTP.refererRoot(for: URL(string: "https://example.co.uk/a.jpg"))?.contains("example.co.uk"), true)
        XCTAssertEqual(HTTP.refererRoot(for: URL(string: "https://cdn.example.com/a.jpg"))?.contains("cdn."), false)
    }

    func testAbandonedTitlesCountAsCancelled() {
        XCTAssertEqual(PublishingStatus(fuzzy: "Abandoned"), .cancelled)
        XCTAssertEqual(PublishingStatus(fuzzy: "Discontinued"), .cancelled)
        XCTAssertEqual(PublishingStatus(fuzzy: "Ongoing"), .ongoing)
    }

    func testSampledHashSeesTheMiddleAndTheEnd() {
        let base = Data(repeating: 7, count: 10_000)
        var end = base, middle = base
        end[9_999] = 1
        middle[5_001] = 1
        XCTAssertEqual(base.sampledHash, Data(repeating: 7, count: 10_000).sampledHash)
        XCTAssertNotEqual(base.sampledHash, end.sampledHash)
        XCTAssertNotEqual(base.sampledHash, middle.sampledHash)
        // Slices don't start at index 0.
        XCTAssertEqual(base[100..<1100].sampledHash, Data(repeating: 7, count: 1000).sampledHash)
    }

    func testChangeFlagIsTakenOnce() {
        let flag = ChangeFlag()
        XCTAssertFalse(flag.lower())
        flag.raise()
        XCTAssertTrue(flag.lower())
        XCTAssertFalse(flag.lower())
    }

    func testUnchangedTitleIsNotWrittenAgain() {
        let manga = Manga(sourceId: "s", id: "1", title: "One")
        let entry = LibraryEntry(manga: manga)
        let stored = entry.mangaData
        entry.update(with: manga)
        XCTAssertEqual(entry.mangaData, stored)
        var renamed = manga
        renamed.title = "Two"
        entry.update(with: renamed)
        XCTAssertEqual(entry.title, "Two")
        XCTAssertEqual(entry.manga.title, "Two")
    }

    func testWebtoonsAlwaysScroll() {
        var manga = Manga(sourceId: "s", id: "1", title: "One")
        XCTAssertEqual(manga.readingMode(default: .rightToLeft, sourceChooses: false), .rightToLeft)
        manga.viewer = .vertical
        XCTAssertEqual(manga.readingMode(default: .rightToLeft, sourceChooses: false), .rightToLeft)
        XCTAssertEqual(manga.readingMode(default: .rightToLeft, sourceChooses: true), .vertical)
        manga.viewer = .webtoon
        XCTAssertEqual(manga.readingMode(default: .rightToLeft, sourceChooses: false), .webtoon)
        manga.viewer = nil
        manga.tags = ["Action", "Long Strip"]
        XCTAssertEqual(manga.readingMode(default: .rightToLeft, sourceChooses: false), .webtoon)
        manga.viewer = .leftToRight
        XCTAssertEqual(manga.readingMode(default: .rightToLeft, sourceChooses: true), .leftToRight)
    }
}

final class TranslationTests: XCTestCase {
    private func line(_ text: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> TextLine {
        TextLine(text: text, box: CGRect(x: x, y: y, width: width, height: height))
    }

    func testLinesAreGroupedIntoBubbles() {
        let groups = BubbleLayout.groups([
            line("second", 110, 135, 100, 30), line("other bubble", 100, 400, 100, 30), line("first", 100, 100, 120, 30),
            line("first, continued", 225, 102, 60, 28), line("beside", 500, 100, 100, 30), line("SOUND", 100, 170, 300, 90),
        ])
        XCTAssertEqual(groups.map { $0.map(\.text) },
                       [["first", "first, continued", "second"], ["beside"], ["SOUND"], ["other bubble"]])
    }

    func testStripsAreReadInOverlappingPieces() {
        XCTAssertEqual(BubbleLayout.tiles(width: 800, height: 1200).count, 1)
        let tiles = BubbleLayout.tiles(width: 800, height: 8000)
        XCTAssertEqual(tiles.first?.minY, 0)
        XCTAssertEqual(tiles.last?.maxY, 8000)
        for (a, b) in zip(tiles, tiles.dropFirst()) { XCTAssertEqual(a.maxY - b.minY, 200) }
        XCTAssertEqual(BubbleLayout.unique([line("a", 10, 10, 100, 20), line("a", 11, 10, 100, 21), line("b", 10, 40, 100, 20)]).count, 2)
    }

    func testEnglishFitsItsBubble() {
        let page = CGRect(x: 0, y: 0, width: 390, height: 800), box = CGRect(x: 100, y: 100, width: 120, height: 60)
        let (frame, size) = BubbleLayer.fit("What are you doing here at this hour?", in: box, inside: page, largest: 20)
        XCTAssertGreaterThanOrEqual(size, 9)
        XCTAssertLessThanOrEqual(size, 20)
        XCTAssertTrue(page.contains(frame))
    }

    /// Draws a strip with two Korean bubbles and reads it back.
    func testKoreanIsReadFromAStrip() async throws {
        let size = CGSize(width: 800, height: 3000)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let style: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 40), .foregroundColor: UIColor.black]
            ("안녕하세요" as NSString).draw(at: CGPoint(x: 200, y: 300), withAttributes: style)
            ("오늘 날씨가" as NSString).draw(at: CGPoint(x: 200, y: 2400), withAttributes: style)
            ("정말 좋네요" as NSString).draw(at: CGPoint(x: 200, y: 2455), withAttributes: style)
        }
        let found: [PageTextReader.Bubble]
        do { found = try await PageTextReader.bubbles(in: image) } catch { throw XCTSkip("No text recognition here: \(error)") }
        print("RECOGNISED", found.map { "\($0.text) \($0.box)" })
        try XCTSkipIf(found.isEmpty, "The simulator has no Korean text recognition")
        XCTAssertEqual(found.count, 2)
        XCTAssertEqual(found.first?.text, "안녕하세요")
        XCTAssertEqual(found.first?.background.first ?? 0, 1, accuracy: 0.05)
        XCTAssertEqual(Double(found.last?.box.midY ?? 0), 0.82, accuracy: 0.03)
    }
}

final class FavoritesTests: XCTestCase {
    private func favorite(_ manga: String, _ number: Double, tags: [String] = [], nsfw: Bool = false) -> FavoriteChapter {
        let favorite = FavoriteChapter(manga: Manga(sourceId: "s", id: manga, title: manga, isNSFW: nsfw),
                                       chapter: Chapter(id: "\(number)", number: number))
        favorite.categoryIds = tags
        return favorite
    }

    @MainActor
    func testGrouping() {
        let all = [favorite("B", 10, tags: ["fun"]), favorite("A", 1), favorite("B", 2, tags: ["fun", "sad"]), favorite("C", 1, tags: ["deleted"])]
        let manga = FavoriteGroup.make(all, by: .manga, names: ["s|A": "Z"], tagOrder: [])
        XCTAssertEqual(manga.map(\.title), ["B", "C", "Z"])
        XCTAssertEqual(manga[0].cells.map(\.favorite.chapterId), ["2.0", "10.0"])
        let tags = FavoriteGroup.make(all, by: .tag, names: [:], tagOrder: ["sad", "fun", "empty"], tagNames: ["sad": "Sad", "fun": "Fun"])
        XCTAssertEqual(tags.map(\.title), ["Sad", "Fun", "No Tag"])
        XCTAssertEqual(tags.map(\.cells.count), [1, 2, 2])
    }

    @MainActor
    func testFavoritesSurviveABackup() throws {
        let from = ModelContext(try ContainerHost.make(inMemory: true)), to = ModelContext(try ContainerHost.make(inMemory: true))
        let kept = favorite("A", 1, tags: ["fun"])
        kept.coverData = Data([1, 2, 3])
        from.insert(kept)
        try from.save()
        let data = try JSONEncoder.iso.encode(BackupManager.libraryBackup(from))
        let result = BackupManager.merge(try JSONDecoder.iso.decode(Backup.self, from: data), into: to)
        XCTAssertEqual(result.favorites, 1)
        let restored = try XCTUnwrap(to.fetch(FetchDescriptor<FavoriteChapter>()).first)
        XCTAssertEqual(restored.categoryIds, ["fun"])
        XCTAssertEqual(restored.coverData, Data([1, 2, 3]))
        XCTAssertEqual(restored.manga?.title, "A")
        XCTAssertEqual(restored.chapter?.number, 1)
    }

    func testBackupsWithoutFavoritesStillOpen() throws {
        let old = #"{"version":1,"createdAt":"2026-01-01T00:00:00Z","entries":[],"categories":[],"progress":[],"repositories":[],"extensions":[]}"#
        XCTAssertNil(try JSONDecoder.iso.decode(Backup.self, from: Data(old.utf8)).favorites)
    }

    @MainActor
    func testRestrictedFavoritesAreKeptApart() throws {
        let context = ModelContext(try ContainerHost.make(inMemory: true))
        context.insert(favorite("open", 1, tags: ["a"]))
        context.insert(favorite("hidden", 1, tags: ["b"], nsfw: true))
        context.insert(LibraryCategory(name: "a", order: 0, id: "a"))
        context.insert(LibraryCategory(name: "b", order: 1, id: "b"))
        try context.save()
        let parts = Vault.split(BackupManager.libraryBackup(context), sticky: []) { $1?.isNSFW ?? false }
        XCTAssertEqual(parts.sfw.favorites?.map(\.mangaTitle), ["open"])
        XCTAssertEqual(parts.adult.favorites?.map(\.mangaTitle), ["hidden"])
        XCTAssertEqual(parts.sfw.categories.map(\.id), ["a"])
        XCTAssertEqual(parts.adult.titleKeys, ["s|hidden"])
    }

    @MainActor
    func testReadingOrderFollowsTheScreen() {
        let a = favorite("A", 21, tags: ["fun"]), b = favorite("B", 1, tags: ["fun", "sad"]), c = favorite("C", 3, tags: ["sad"])
        let manga = FavoriteGroup.make([c, b, a], by: .manga, names: [:], tagOrder: []).flatMap(\.cells)
        let first = FavoriteGroup.readingOrder(manga, from: manga[0].id)
        XCTAssertEqual(first.favorites.map(\.mangaTitle), ["A", "B", "C"])
        XCTAssertEqual(first.position, 0)
        // "B" is listed under both tags. Opened from the second one, "C" comes next.
        let tags = FavoriteGroup.make([a, b, c], by: .tag, names: [:], tagOrder: ["fun", "sad"]).flatMap(\.cells)
        let opened = tags.last { $0.favorite.key == b.key }!
        let order = FavoriteGroup.readingOrder(tags, from: opened.id)
        XCTAssertEqual(order.favorites.map(\.mangaTitle), ["A", "B", "C"])
        XCTAssertEqual(order.position, 1)
    }

    func testPullIsMeasuredPastTheEnd() {
        func pull(_ offset: CGFloat, content: CGFloat = 3000, either: Bool = false) -> CGFloat {
            PullToNext.overshoot(offset: offset, container: 800, content: content, before: 0, after: 0, eitherSide: either)
        }
        XCTAssertEqual(pull(2200), 0)
        XCTAssertEqual(pull(2280), 80)
        XCTAssertEqual(pull(-80), 0)
        XCTAssertEqual(pull(-80, either: true), 80)
        // A chapter shorter than the screen.
        XCTAssertEqual(pull(50, content: 400), 50)
    }

    func testCoverIsCutFromThePage() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let page = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 1200), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 400, height: 600))
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 600, width: 400, height: 600))
        }
        let data = try XCTUnwrap(CoverCrop.cover(from: page, rect: CGRect(x: 100, y: 700, width: 200, height: 300)))
        let cover = try XCTUnwrap(UIImage(data: data)?.cgImage)
        XCTAssertEqual(cover.width, 480)
        XCTAssertEqual(cover.height, 720)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.draw(cover, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertGreaterThan(pixel[2], 200)
        XCTAssertLessThan(pixel[0], 60)
    }

    @MainActor
    private func picture(_ width: CGFloat, _ height: CGFloat, _ hue: CGFloat = 0) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).jpegData(withCompressionQuality: 0.5) {
            UIColor(hue: hue, saturation: 1, brightness: 1, alpha: 1).setFill()
            $0.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    /// Half red, half blue, so it shows where a tile was cut.
    @MainActor
    private func strip(_ width: CGFloat, _ height: CGFloat) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).jpegData(withCompressionQuality: 0.8) {
            UIColor.red.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
            UIColor.blue.setFill()
            $0.fill(CGRect(x: 0, y: height / 2, width: width, height: height / 2))
        }
    }

    @MainActor
    func testLongPagesAreCutIntoTiles() throws {
        let long = try ImageLoader.decodeStrip(strip(800, 12_000))
        XCTAssertEqual(long.size.width, 300, accuracy: 2)
        XCTAssertEqual(CoverCrop.parts(of: long.size), 10)
        func isRed(_ tile: UIImage) throws -> Bool {
            var pixel = [UInt8](repeating: 0, count: 4)
            let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            context?.draw(try XCTUnwrap(tile.cgImage), in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return pixel[0] > pixel[2]
        }
        XCTAssertTrue(try isRed(CoverCrop.tile(of: long, part: 0)))
        XCTAssertTrue(try isRed(CoverCrop.tile(of: long, part: 4)))
        XCTAssertFalse(try isRed(CoverCrop.tile(of: long, part: 5)))
        XCTAssertFalse(try isRed(CoverCrop.tile(of: long, part: 9)))
        // An ordinary page stays one tile.
        XCTAssertEqual(CoverCrop.parts(of: CGSize(width: 1000, height: 1500)), 1)
        XCTAssertEqual(CoverCrop.parts(of: CGSize(width: 1000, height: 1600)), 1)
        XCTAssertEqual(CoverCrop.parts(of: CGSize(width: 1600, height: 1000)), 1)
    }

    /// A webtoon chapter: nine long strips are far more than nine tiles, and all of them can be reached.
    @MainActor
    func testCoverPickerShowsEveryPartOfAWebtoon() async throws {
        let pages = (0..<9).map { Page.data(strip(600 + CGFloat($0), 9_000)) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: CoverPicker(favorite: favorite("A", 1, tags: []), pages: pages)
            .environment(SourceManager.shared))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func scrollView(in view: UIView) -> UIScrollView? {
            if let found = view as? UIScrollView { return found }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        // Ten tiles for each strip, in as many columns as fit.
        let columns = ((window.bounds.width - 32 + 10) / 110).rounded(.down)
        let width = (window.bounds.width - 32 + 10) / columns - 10
        let expected = (90 / columns).rounded(.up) * (min(width, 160) * 1.5 + 10)
        var height: CGFloat = 0
        for _ in 0..<200 {
            if let scroll = scrollView(in: window) {
                height = scroll.contentSize.height
                let end = height + scroll.adjustedContentInset.bottom - scroll.bounds.height
                let next = min(scroll.contentOffset.y + 300, end)
                if next > scroll.contentOffset.y { scroll.setContentOffset(CGPoint(x: 0, y: next), animated: false) }
            }
            try await Task.sleep(for: .milliseconds(100))
            if height > expected * 0.9 { return }
        }
        XCTFail("The grid is \(height) points high instead of about \(expected)")
    }
}

final class CoverAddressTests: XCTestCase {
    private func variant(_ text: String, _ size: CoverAddress.Size) -> String? {
        CoverAddress.variant(of: URL(string: text)!, size)?.absoluteString
    }

    func testKnownSites() {
        let base = "https://uploads.mangadex.org/covers/a-1/b-2.png"
        XCTAssertEqual(variant(base + ".256.jpg", .large), base + ".512.jpg")
        XCTAssertEqual(variant(base + ".512.jpg", .original), base)
        XCTAssertEqual(variant(base + ".512.jpg", .small), base + ".256.jpg")
        XCTAssertEqual(variant(base, .small), base + ".256.jpg")
        // The original isn't traded for a smaller one.
        XCTAssertNil(variant(base, .large))
        XCTAssertNil(variant(base + ".512.jpg", .large))
        XCTAssertEqual(variant("https://example.com/wp-content/uploads/2024/01/a%20b-193x278.jpg", .large),
                       "https://example.com/wp-content/uploads/2024/01/a%20b.jpg")
        XCTAssertEqual(variant("https://i0.wp.com/example.com/a.jpg?ssl=1&resize=193,278", .large), "https://i0.wp.com/example.com/a.jpg?ssl=1")
        XCTAssertEqual(variant("https://cdn.myanimelist.net/images/manga/1/123.jpg", .large), "https://cdn.myanimelist.net/images/manga/1/123l.jpg")
    }

    func testUnknownSitesAreLeftAlone() {
        XCTAssertNil(variant("https://example.com/covers/a-193x278.jpg", .large))
        XCTAssertNil(variant("https://example.com/covers/a.jpg", .small))
        XCTAssertNil(CoverAddress.variant(of: URL(fileURLWithPath: "/covers/a/b.jpg"), .original))
    }

    @MainActor
    func testFallsBackToTheGivenAddress() async throws {
        let url = URL(string: "https://uploads.mangadex.org/covers/x/missing.jpg.256.jpg")!
        var asked: [URL] = []
        for _ in 0..<2 {
            let got = try await CoverAddress.load(url, preferring: .large) { address in
                asked.append(address)
                if address != url { throw SourceError("404") }
                return address
            }
            XCTAssertEqual(got, url)
        }
        // Tried once, then remembered as missing.
        XCTAssertEqual(asked.count, 3)
    }
}

final class UpdateTests: XCTestCase {
    private func chapters(_ ids: String...) -> [Chapter] { ids.map { Chapter(id: $0) } }

    @MainActor
    func testNewChaptersAreCountedById() {
        let old = chapters("3", "2", "1")
        func count(_ new: [Chapter], since old: [Chapter]?, last: Int) -> Int { LibraryUpdater.gained(new, since: old, lastCount: last).count }
        XCTAssertEqual(LibraryUpdater.gained(chapters("4", "3", "2", "1"), since: old, lastCount: 3).map(\.id), ["4"])
        // One taken away as another came.
        XCTAssertEqual(count(chapters("4", "3", "2"), since: old, last: 3), 1)
        XCTAssertEqual(count(old, since: old, last: 3), 0)
        // Never checked before, no saved list, and a source that changed all its ids.
        XCTAssertEqual(count(old, since: nil, last: 0), 0)
        XCTAssertEqual(count(old, since: nil, last: 2), 1)
        XCTAssertEqual(count(chapters("c", "b", "a"), since: old, last: 3), 0)
    }

    func testRepeatsAreDropped() {
        XCTAssertEqual(chapters("2", "2", "1").uniqued().map(\.id), ["2", "1"])
        XCTAssertEqual(chapters("3", "2").uniqued(after: chapters("2", "1")).map(\.id), ["3"])
    }

    func testRestoredTagsJoinThoseWithTheSameName() {
        var backup = Backup()
        backup.categories = [.init(id: "a", name: "Action", order: 0), .init(id: "b", name: "Funny", order: 1), .init(id: "c", name: "New", order: 2)]
        backup.entries = [.init(key: "k", sourceId: "s", mangaId: "m", title: "T", addedAt: .now, categoryIds: ["a", "c"],
                                lastChapterCount: 0, unreadCount: 0)]
        let result = backup.usingTags([(id: "x", name: "action"), (id: "b", name: "Renamed")])
        XCTAssertEqual(result.categories.map(\.id), ["b", "c"])
        XCTAssertEqual(Set(result.entries[0].categoryIds), ["x", "c"])
    }
}

final class FeatureTests: XCTestCase {
    private func chapter(_ id: String, _ number: Double?, volume: Double? = nil, group: String? = nil) -> Chapter {
        Chapter(id: id, number: number, volume: volume, scanlator: group)
    }

    func testContinueGoesOnAfterTheLastFinishedChapter() {
        let list = [chapter("3", 3), chapter("2", 2), chapter("1", 1)]
        XCTAssertEqual(list.toContinue(from: [])?.chapter.id, "1")
        let manga = Manga(sourceId: "s", id: "m", title: "T")
        let second = ChapterProgress(manga: manga, chapter: list[1])
        second.page = 4
        XCTAssertEqual(list.toContinue(from: [second])?.page, 4)
        second.completed = true
        XCTAssertEqual(list.toContinue(from: [second])?.chapter.id, "3")
    }

    func testAnotherGroupsCopyIsTheSameChapter() {
        // Newest first: chapter 2 by two groups, chapter 1 by two groups.
        let list = [chapter("2x", 2, group: "X"), chapter("2y", 2, group: "Y"), chapter("1y", 1, group: "Y"), chapter("1x", 1, group: "X")]
        XCTAssertEqual(list.unread([]).count, 2)
        XCTAssertEqual(list.unread(["1y"]).count, 1)
        XCTAssertEqual(list.neighbour(of: 3, step: -1)?.id, "2x")
        XCTAssertEqual(list.neighbour(of: 2, step: -1)?.id, "2y")
        XCTAssertEqual(list.neighbour(of: 0, step: 1)?.id, "1x")
        XCTAssertNil(list.neighbour(of: 1, step: -1))
        let manga = Manga(sourceId: "s", id: "m", title: "T")
        let first = ChapterProgress(manga: manga, chapter: list[2])
        first.completed = true
        XCTAssertEqual(list.toContinue(from: [first])?.chapter.id, "2y")
        // Two parts from one group are two chapters, and volumes keep equal numbers apart.
        XCTAssertEqual([chapter("b", 1, group: "X"), chapter("a", 1, group: "X")].unread(["a"]).map(\.id), ["b"])
        XCTAssertEqual([chapter("v2", 1, volume: 2, group: "X"), chapter("v1", 1, volume: 1, group: "Y")].unread([]).count, 2)
    }

    func testRestartingNumbersSortByVolume() {
        let restarting = [chapter("1-1", 1, volume: 1), chapter("2-1", 1, volume: 2), chapter("1-2", 2, volume: 1), chapter("2-2", 2, volume: 2)]
        XCTAssertEqual(PaperbackSource.newestFirst(restarting).map(\.id), ["2-2", "2-1", "1-2", "1-1"])
        // A newest chapter without a volume stays on top.
        let running = [chapter("1", 1, volume: 1), chapter("3", 3), chapter("2", 2, volume: 1)]
        XCTAssertEqual(PaperbackSource.newestFirst(running).map(\.id), ["3", "2", "1"])
    }

    func testAdultBundlesAreRecognised() {
        XCTAssertTrue(SourceManager.declaresAdult("info = {contentRating: ContentRating.ADULT}"))
        XCTAssertTrue(SourceManager.declaresAdult(#"{"contentRating":"ADULT"}"#))
        XCTAssertFalse(SourceManager.declaresAdult("contentRating: ContentRating.EVERYONE"))
        XCTAssertFalse(SourceManager.declaresAdult(#"if (m.contentRating === "ADULT") hide()"#))
    }

    @MainActor
    func testMarkedChaptersAreNotHistory() throws {
        let context = ModelContext(try ContainerHost.make(inMemory: true))
        let manga = Manga(sourceId: "marked", id: "m", title: "T")
        let entry = LibraryEntry(manga: manga)
        context.insert(entry)
        ChapterCache.save([chapter("2", 2), chapter("1", 1)], for: manga.key)
        XCTAssertTrue(LibraryUpdater.markAll(entry, read: true, context: context))
        let records = try context.fetch(FetchDescriptor<ChapterProgress>())
        XCTAssertEqual(records.count, 2)
        XCTAssertTrue(records.allSatisfy { $0.updatedAt == .distantPast && $0.completed })
    }

    func testHiddenGroupsAreLeftOut() {
        let list = [chapter("a", 1, group: "X"), chapter("b", 1, group: " Y "), chapter("c", 2)]
        XCTAssertEqual(list.without(groups: ["Y", ""]).map(\.id), ["a"])
        XCTAssertEqual(list.without(groups: [String]()).count, 3)
    }

    @MainActor
    func testMovingKeepsProgressTagsAndFavorites() throws {
        let context = ModelContext(try ContainerHost.make(inMemory: true))
        let old = Manga(sourceId: "a", id: "m", title: "Old"), new = Manga(sourceId: "b", id: "n", title: "New")
        let entry = LibraryEntry(manga: old)
        entry.categoryIds = ["tag"]
        entry.customTitle = "Mine"
        context.insert(entry)
        let read = ChapterProgress(manga: old, chapter: chapter("1", 1))
        read.completed = true
        context.insert(read)
        let missing = ChapterProgress(manga: old, chapter: chapter("9", 9))
        context.insert(missing)
        context.insert(FavoriteChapter(manga: old, chapter: chapter("1", 1)))
        try context.save()

        let chapters = [chapter("y", 2), chapter("x", 1, volume: 1)]
        let plan = SourceMove.plan(for: old.key, to: chapters, context: context)
        XCTAssertEqual(plan.movable, 1)
        SourceMove.move(entry, to: new, chapters: chapters, plan: plan, context: context)

        let entries = try context.fetch(FetchDescriptor<LibraryEntry>())
        XCTAssertEqual(entries.map(\.key), [new.key])
        XCTAssertEqual(entries.first?.categoryIds, ["tag"])
        XCTAssertEqual(entries.first?.customTitle, "Mine")
        XCTAssertEqual(entries.first?.unreadCount, 1)
        let progress = try context.fetch(FetchDescriptor<ChapterProgress>())
        XCTAssertEqual(Set(progress.map(\.key)), ["\(new.key)|x", "\(old.key)|9"])
        XCTAssertEqual(progress.first { $0.chapterId == "x" }?.completed, true)
        XCTAssertEqual(try context.fetch(FetchDescriptor<FavoriteChapter>()).map(\.key), ["\(new.key)|x"])
    }

    func testChaptersAreMatchedByNumberAndVolume() {
        let new = [chapter("v1c1", 1, volume: 1), chapter("v2c1", 1, volume: 2), chapter("c2", 2)]
        let places = [SourceMove.Place(id: "a", number: 1, volume: 2), SourceMove.Place(id: "b", number: 2, volume: 1),
                      SourceMove.Place(id: "c", number: 1, volume: 3), SourceMove.Place(id: "d", number: 1)]
        let found = SourceMove.match(places, to: new).mapValues { $0.map(\.id) }
        XCTAssertEqual(found, ["a": ["v2c1"], "b": ["c2"], "d": ["v1c1", "v2c1"]])
    }

    func testBordersAreFound() {
        let width = 100, height = 120
        var gray = [UInt8](repeating: 255, count: width * height)
        for y in 20..<100 { for x in 10..<90 { gray[y * width + x] = 90 } }
        XCTAssertEqual(BorderCrop.area(gray: gray, width: width, height: height), CGRect(x: 8, y: 18, width: 84, height: 84))
        XCTAssertNil(BorderCrop.area(gray: [UInt8](repeating: 255, count: width * height), width: width, height: height))
        XCTAssertNil(BorderCrop.area(gray: [UInt8](repeating: 120, count: width * height), width: width, height: height))
    }

    @MainActor
    func testReadingIsCountedOnceAndIdleTimeIsCut() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let clock = ReadingClock()
        clock.turned(to: 0, of: "c", at: start)
        clock.turned(to: 1, of: "c", at: start + 10)
        clock.turned(to: 0, of: "c", at: start + 20)
        clock.finished("c")
        clock.finished("c")
        clock.rest(at: start + 1000)
        let read = clock.take()
        XCTAssertEqual(read.pages, 2)
        XCTAssertEqual(read.chapters, 1)
        XCTAssertEqual(read.seconds, 20 + Int(ReadingClock.longestPage))
    }

    func testStreaksAndTheLastDays() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = ReadingStats.date(of: "2026-03-10", calendar: calendar)!
        let stats = ReadingStats(["2026-03-01", "2026-03-02", "2026-03-03", "2026-03-08", "2026-03-09"].map {
            ($0, 5, 1, 60)
        }, calendar: calendar)
        XCTAssertEqual(stats.streaks(now: now).current, 2)
        XCTAssertEqual(stats.streaks(now: now).longest, 3)
        XCTAssertEqual(stats.last(3, from: now).map(\.pages), [5, 5, 0])
    }

    @MainActor
    func testTitleChoicesAndDaysSurviveABackup() throws {
        let from = ModelContext(try ContainerHost.make(inMemory: true)), to = ModelContext(try ContainerHost.make(inMemory: true))
        let manga = Manga(sourceId: "s", id: "m", title: "T")
        TitleSettings.edit(manga, in: from) { $0.mode = .vertical; $0.hiddenGroups = ["X"] }
        let day = ReadingDay(day: "2026-03-01")
        day.pages = 7
        from.insert(day)
        try from.save()
        let data = try JSONEncoder.iso.encode(BackupManager.libraryBackup(from))
        BackupManager.merge(try JSONDecoder.iso.decode(Backup.self, from: data), into: to)
        BackupManager.merge(try JSONDecoder.iso.decode(Backup.self, from: data), into: to)
        XCTAssertEqual(TitleSettings.find(manga.key, in: to)?.mode, .vertical)
        XCTAssertEqual(TitleSettings.find(manga.key, in: to)?.hiddenGroups, ["X"])
        XCTAssertEqual(try to.fetch(FetchDescriptor<ReadingDay>()).map(\.pages), [7])
    }

    func testOnlyKnownSettingsAreRestored() {
        let name = "settings-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "reader.cropBorders")
        defaults.set("secret", forKey: "not.a.setting")
        XCTAssertEqual(AppSettings.snapshot(defaults), ["reader.cropBorders": .bool(true)])
        XCTAssertEqual(AppSettings.apply(["reader.cropBorders": .bool(false), "not.a.setting": .text("x"), "reader.mode": .bool(true)],
                                         to: defaults), 1)
        XCTAssertFalse(defaults.bool(forKey: "reader.cropBorders"))
    }

    func testPageLanguages() {
        XCTAssertEqual(PageLanguage(code: "ja"), .japanese)
        XCTAssertEqual(PageLanguage(code: "zh-HK"), .traditionalChinese)
        XCTAssertNil(PageLanguage(code: "en"))
        XCTAssertTrue(PageLanguage.japanese.isWritten(in: "こんにちは"))
        XCTAssertFalse(PageLanguage.korean.isWritten(in: "こんにちは"))
    }

    /// Japanese is written in columns, read from right to left.
    func testColumnsAreReadRightToLeft() {
        func column(_ text: String, x: CGFloat) -> TextLine { TextLine(text: text, box: CGRect(x: x, y: 10, width: 20, height: 100)) }
        let groups = BubbleLayout.groupsWithColumns([column("うえ", x: 40), column("した", x: 64)])
        XCTAssertEqual(groups.map { $0.map(\.text) }, [["した", "うえ"]])
    }

    @MainActor
    func testZoomKeepsThePlaceUnderTheFingers() {
        XCTAssertEqual(StripControl.shift(finger: 100, from: 0, scale: 1, to: 2, width: 400), -100)
        XCTAssertEqual(StripControl.shift(finger: 200, from: 0, scale: 1, to: 3, width: 400), -400)
        XCTAssertEqual(StripControl.clamp(50, scale: 1, length: 400), 0)
    }
}

