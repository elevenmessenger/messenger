import XCTest
@testable import LChatCore

// 🤖 Eleven's closing plans beat, natively: the Swift twin of
// test/planbook.test.mjs — the same en-IE cases, so web and native say the
// same thing about the same price book.
final class PlanBookTests: XCTestCase {
    private let ie = Locale(identifier: "en_IE")

    // The book as production serves it (docs/tier-economics.md § The price
    // book), plus the storage allowances the provisioner publishes beside it.
    private let book = PlanBook.Book(tiers: [
        .init(key: "family", name: "Family", label: "€5.50/year", eur: 5.5, storage_bytes: 5e9),
        .init(key: "community", name: "Community & Friends", label: "€0.11/member/year", eur: 0.11,
              per_seat: true, min_seats: 100, storage_bytes: 20e9),
        .init(key: "business", name: "Business", label: "€11/person/year", eur: 11,
              per_seat: true, business: true, storage_bytes_per_seat: 11e9),
    ], free_storage_bytes: 1e9)

    func testStickersDropZeroCentsButKeepRealOnes() {
        XCTAssertEqual(PlanBook.formatEuros(5.5, locale: ie), "€5.50")
        XCTAssertEqual(PlanBook.formatEuros(11, locale: ie), "€11")
        XCTAssertEqual(PlanBook.formatEuros(0.11, locale: ie), "€0.11")
        // Localised, not hand-built.
        let de = PlanBook.formatEuros(5.5, locale: Locale(identifier: "de_DE"))
        XCTAssertTrue(de.hasPrefix("5,50"), de)
    }

    func testStorageInDecimalUnitsLocalised() {
        XCTAssertEqual(PlanBook.formatStorage(1e9, locale: ie), "1 GB")
        XCTAssertEqual(PlanBook.formatStorage(11e9, locale: ie), "11 GB")
        XCTAssertEqual(PlanBook.formatStorage(1.5e12, locale: ie), "1.5 TB")
        XCTAssertEqual(PlanBook.formatStorage(1.5e12, locale: Locale(identifier: "de_DE")), "1,5 TB")
        XCTAssertEqual(PlanBook.formatStorage(500e6, locale: ie), "500 MB")
        XCTAssertEqual(PlanBook.formatStorage(0, locale: ie), "")
        XCTAssertEqual(PlanBook.formatStorage(nil, locale: ie), "")
    }

    func testEachTiersPriceSaidPlainly() throws {
        let t = try XCTUnwrap(book.tiers)
        XCTAssertEqual(PlanBook.priceText(t[0], locale: ie), "€5.50 a year")
        XCTAssertEqual(PlanBook.priceText(t[1], locale: ie),
                       "€0.11 per member a year (€11 minimum, covering the first 100 members)")
        XCTAssertEqual(PlanBook.priceText(t[2], locale: ie), "€11 per person a year, excl. VAT")
        var big = t[1]
        big.min_seats = 1000
        XCTAssertTrue(PlanBook.priceText(big, locale: ie).contains("covering the first 1,000 members"))
        XCTAssertEqual(PlanBook.priceText(.init(name: "Legacy", label: "€4/month"), locale: ie), "€4/month")
    }

    func testStoragePerTier() throws {
        let t = try XCTUnwrap(book.tiers)
        XCTAssertEqual(PlanBook.storageText(t[0], locale: ie), "5 GB of storage")
        XCTAssertEqual(PlanBook.storageText(t[1], locale: ie), "20 GB of storage")
        XCTAssertEqual(PlanBook.storageText(t[2], locale: ie), "11 GB of storage per person")
        XCTAssertEqual(PlanBook.storageText(.init(name: "X", eur: 1), locale: ie), "")
    }

    func testBeatListAndFreeAllowance() {
        let beat = PlanBook.beat(book, locale: ie)
        XCTAssertEqual(beat.list,
                       "• Family: €5.50 a year · 5 GB of storage\n" +
                       "• Community & Friends: €0.11 per member a year (€11 minimum, covering the first 100 members) · 20 GB of storage\n" +
                       "• Business: €11 per person a year, excl. VAT · 11 GB of storage per person")
        XCTAssertEqual(beat.freeStorage, "1 GB")
        XCTAssertEqual(PlanBook.beat(PlanBook.Book(tiers: []), locale: ie), PlanBook.Beat(list: "", freeStorage: ""))
        XCTAssertEqual(PlanBook.beat(nil, locale: ie), PlanBook.Beat(list: "", freeStorage: ""))
        XCTAssertNil(PlanBook.line(.init(key: "x", eur: 3), locale: ie))
    }

    func testDecodesHomesWireShape() throws {
        let json = #"{"tiers":[{"key":"family","name":"Family","label":"€5.50/year","eur":5.5,"storage_bytes":5000000000}],"free_storage_bytes":1000000000}"#
        let decoded = try JSONDecoder().decode(PlanBook.Book.self, from: Data(json.utf8))
        XCTAssertEqual(PlanBook.beat(decoded, locale: ie).list, "• Family: €5.50 a year · 5 GB of storage")
        XCTAssertEqual(PlanBook.beat(decoded, locale: ie).freeStorage, "1 GB")
    }

    func testPlansPageIsHomesUpgradeLink() throws {
        let home = try XCTUnwrap(URL(string: "https://home.example.com"))
        XCTAssertEqual(PlanBook.plansPageURL(home: home, host: "abc.11ch.at")?.absoluteString,
                       "https://home.example.com/#upgrade=abc.11ch.at")
        let slash = try XCTUnwrap(URL(string: "https://home.example.com/"))
        XCTAssertEqual(PlanBook.plansPageURL(home: slash, host: "abc.11ch.at")?.absoluteString,
                       "https://home.example.com/#upgrade=abc.11ch.at")
        XCTAssertNil(PlanBook.plansPageURL(home: home, host: ""))
    }
}
