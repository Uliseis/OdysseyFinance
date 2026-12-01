import XCTest
@testable import CoreIntegrations
@testable import CoreLogic

// The Trading 212 cache kept on the device: invented readings and history items only.
final class Trading212CacheTests: XCTestCase {
    private typealias Cache = CoreLogic.Trading212Cache
    private typealias Reading = CoreLogic.T212Reading
    private let day0 = Date(timeIntervalSince1970: 1_893_456_000) // 2030-01-01 00:00 UTC

    private func reading(_ at: Date, value: Decimal = 100, cash: Decimal = 5, quantity: Decimal = 1) -> Reading {
        Reading(takenAt: at, summary: .init(total: value + cash, cash: cash, invested: value),
                positions: [.init(apiTicker: "ZZA_US_EQ", isin: "ZZ00000000A1", name: "Example A", currency: "USD",
                                  quantity: quantity, averagePricePaid: nil, currentPrice: nil, currentValueEur: value,
                                  totalCostEur: nil)])
    }

    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "t212-cache-\(UUID().uuidString)/trading212.json")
    }

    func testOneReadingPerUTCDay_theLatestWins() {
        var cache = Cache()
        cache.add(reading(day0.addingTimeInterval(9 * 3600), value: 100))
        cache.add(reading(day0.addingTimeInterval(15 * 3600), value: 101))
        cache.add(reading(day0.addingTimeInterval(86_400 + 3600), value: 102))
        XCTAssertEqual(cache.readings.map(\.summary.invested), [101, 102])
        XCTAssertEqual(cache.latest?.summary.invested, 102)
    }

    func testReadingsOlderThan400DaysBeforeTheNewestAreDropped() {
        var cache = Cache()
        cache.add(reading(day0))
        cache.add(reading(day0.addingTimeInterval(86_400)))
        cache.add(reading(day0.addingTimeInterval(401 * 86_400)))
        XCTAssertEqual(cache.readings.map(\.takenAt), [day0.addingTimeInterval(86_400), day0.addingTimeInterval(401 * 86_400)])
    }

    // Claude's snapshot is rewritten only when something in it changed, so the reading it carries is
    // replaced on a new UTC day or when the reading says something new, never for the time alone.
    func testThePublishedReadingChangesOnANewDayOrNewContentOnly() {
        var cache = Cache()
        let morning = reading(day0.addingTimeInterval(9 * 3600))
        cache.add(morning)
        XCTAssertEqual(cache.published, morning)

        cache.add(reading(day0.addingTimeInterval(10 * 3600)))
        XCTAssertEqual(cache.published, morning, "the same reading later the same day isn't published again")

        let moved = reading(day0.addingTimeInterval(11 * 3600), value: 103)
        cache.add(moved)
        XCTAssertEqual(cache.published, moved, "a new value is what the valuation now says")

        let traded = reading(day0.addingTimeInterval(12 * 3600), value: 103, quantity: 2)
        cache.add(traded)
        XCTAssertEqual(cache.published, traded)

        let nextDay = reading(day0.addingTimeInterval(86_400 + 3600), value: 103, quantity: 2)
        cache.add(nextDay)
        XCTAssertEqual(cache.published, nextDay, "a new UTC day publishes even an unchanged reading")
    }

    func testTheFileRoundTripsReadingsResumeStateAndScopes() throws {
        let store = Trading212CacheFile(url: tempURL())
        XCTAssertEqual(store.load(), Cache(), "no file is an empty cache")

        var cache = Cache()
        cache.add(reading(day0, value: Decimal(string: "100.1234567891")!))
        cache.orders = .init(items: [Trading212Fill(
            id: "8000000001", orderId: "9000000001", filledAt: day0, type: "TRADE", side: "BUY",
            instrument: Trading212Instrument(ticker: "ZZA_US_EQ", isin: "ZZ00000000A1", name: "Example A", currency: "USD"),
            quantity: Decimal(string: "2.5000000001")!, price: 40, walletCurrency: "EUR", netValue: -100)],
            nextPagePath: "/api/v0/equity/history/orders?limit=50&cursor=8000000001")
        cache.transactions = .init(items: [Trading212Transaction(reference: "tx-1", type: "DEPOSIT", amount: 10, currency: "EUR",
                                                                 dateTime: day0)], nextPagePath: "/next")
        cache.missingScopes = ["history:orders"]
        try store.save(cache)
        XCTAssertEqual(store.load(), cache)
    }

    func testAnUnreadableFileLoadsAsNil_andAResumeStateThatNoLongerDecodesIsDropped() throws {
        let url = tempURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        XCTAssertNil(Trading212CacheFile(url: url).load())

        try Data(#"{"readings": [], "orders": {"items": [{"bad": 1}], "nextPagePath": "/x"}, "missingScopes": ["portfolio"]}"#.utf8)
            .write(to: url)
        let cache = try XCTUnwrap(Trading212CacheFile(url: url).load())
        XCTAssertNil(cache.orders, "fetched again next run")
        XCTAssertEqual(cache.missingScopes, ["portfolio"])
    }
}
