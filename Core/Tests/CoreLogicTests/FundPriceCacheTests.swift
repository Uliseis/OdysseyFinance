import XCTest
import CoreIntegrations
@testable import CoreLogic

final class FundPriceCacheTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "fund-price-cache-\(UUID())")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testAMissingFileIsAnEmptyCache() {
        let file = FundPriceCacheFile(url: dir.appending(path: "none.json"))
        XCTAssertEqual(file.load(), CoreLogic.FundPriceCache())
    }

    // Not an empty cache: that would reset today's request count.
    func testAnUnreadableFileLoadsAsNothing() throws {
        let url = dir.appending(path: "broken.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        XCTAssertNil(FundPriceCacheFile(url: url).load())
    }

    func testAFundThatCantBeReadOrAnUnknownFieldDoesntWipeTheCache() throws {
        let url = dir.appending(path: "fund-prices.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        {"requestDay": 0, "requestCount": 3, "futureField": true,
         "funds": {
           "ZZ0000000A00": {"name": "Example Fund", "currency": "EUR", "price": 5.1234, "priceDay": 0, "futureField": 1},
           "ZZ0000000B09": {"name": "Example Fund Without Currency"}
         }}
        """.utf8).write(to: url)
        var expected = CoreLogic.FundPriceCache()
        expected.funds["ZZ0000000A00"] = .init(
            name: "Example Fund", currency: "EUR", price: Decimal(string: "5.1234"),
            priceDay: Date(timeIntervalSinceReferenceDate: 0))
        expected.requestDay = Date(timeIntervalSinceReferenceDate: 0)
        expected.requestCount = 3
        XCTAssertEqual(FundPriceCacheFile(url: url).load(), expected)
    }

    func testTheModificationDateIsTheFilesAndNilWithoutOne() throws {
        let url = dir.appending(path: "fund-prices.json")
        XCTAssertNil(FundPriceCacheFile(url: url).modificationDate())
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        let written = Date(timeIntervalSince1970: 21_990 * 86_400 + 3_600)
        try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: url.path(percentEncoded: false))
        XCTAssertEqual(FundPriceCacheFile(url: url).modificationDate(), written)
    }

    func testAFileWithoutARequestCountIsUnreadable() throws {
        let url = dir.appending(path: "fund-prices.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"requestDay": 0, "funds": {}}"#.utf8).write(to: url)
        XCTAssertNil(FundPriceCacheFile(url: url).load())
    }

    func testRoundTripKeepsPricesExact() throws {
        // A folder that doesn't exist yet, like Application Support on a fresh install.
        let file = FundPriceCacheFile(url: dir.appending(path: "nested/fund-prices.json"))
        var cache = CoreLogic.FundPriceCache()
        let day = Date(timeIntervalSince1970: 21_990 * 86_400)
        cache.funds["ZZ0000000A00"] = .init(
            name: "Example Fund", currency: "EUR", price: Decimal(string: "5.1234"), priceDay: day,
            fetchedDay: day, previousPrice: Decimal(string: "2.0468"),
            pendingPrice: Decimal(string: "7.4321"), pendingDay: day,
            history: [.init(date: day.addingTimeInterval(-86_400), priceEur: Decimal(string: "5.0987")!),
                      .init(date: day, priceEur: Decimal(string: "5.1234")!)],
            yearFetchedDay: day)
        cache.requestDay = day
        cache.requestCount = 3
        cache.failedLookups["ZZ0000000B09"] = day
        cache.yearAttempts["ZZ0000000A00"] = day
        try file.save(cache)
        let loaded = try XCTUnwrap(file.load())
        XCTAssertEqual(loaded, cache)
        XCTAssertEqual(loaded.funds["ZZ0000000A00"]?.price?.description, "5.1234")
        XCTAssertEqual(loaded.funds["ZZ0000000A00"]?.history.first?.priceEur.description, "5.0987")
    }

    // Written before daily prices were kept: every fund stays, so none is looked up again.
    func testACacheWrittenBeforeDailyPricesDecodesWithEveryFund() throws {
        let url = dir.appending(path: "fund-prices.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        {"requestDay": 0, "requestCount": 2, "failedLookups": {},
         "funds": {"ZZ0000000A00": {"name": "Example Fund", "currency": "EUR", "price": 5.1234, "priceDay": 0,
                                    "fetchedDay": 0, "previousPrice": 5.1, "pendingPrice": 6.5, "pendingDay": 86400}}}
        """.utf8).write(to: url)
        let entry = try XCTUnwrap(FundPriceCacheFile(url: url).load()?.funds["ZZ0000000A00"])
        let day0 = Date(timeIntervalSinceReferenceDate: 0)
        XCTAssertEqual(entry, .init(
            name: "Example Fund", currency: "EUR", price: Decimal(string: "5.1234"), priceDay: day0,
            fetchedDay: day0, previousPrice: Decimal(string: "5.1"), pendingPrice: Decimal(string: "6.5"),
            pendingDay: day0.addingTimeInterval(86_400)))
        XCTAssertEqual(entry.history, [])
        XCTAssertEqual(entry.dailyPrices, [.init(date: day0, priceEur: Decimal(string: "5.1234")!)],
                       "the newest price values its day even without daily prices")
    }

    // Written before a fund's year could be fetched: none has it, and none was asked for today.
    func testACacheWrittenBeforeYearFetchesDecodesWithoutThem() throws {
        let url = dir.appending(path: "fund-prices.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        {"requestDay": 0, "requestCount": 2, "failedLookups": {},
         "funds": {"ZZ0000000A00": {"name": "Example Fund", "currency": "EUR", "price": 5.1234, "priceDay": 0,
                                    "fetchedDay": 0, "history": [{"date": 0, "priceEur": 5.1234}]}}}
        """.utf8).write(to: url)
        let cache = try XCTUnwrap(FundPriceCacheFile(url: url).load())
        XCTAssertEqual(cache.funds["ZZ0000000A00"]?.history.count, 1, "the fund stays")
        XCTAssertNil(cache.funds["ZZ0000000A00"]?.yearFetchedDay)
        XCTAssertEqual(cache.yearAttempts, [:])
    }

    // Written before stocks had prices: every fund stays, and no stock or rate was fetched or tried.
    func testACacheWrittenBeforeStockPricesDecodesWithoutThem() throws {
        let url = dir.appending(path: "fund-prices.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        {"requestDay": 0, "requestCount": 2, "failedLookups": {}, "yearAttempts": {"ZZ0000000A00": 0},
         "funds": {"ZZ0000000A00": {"name": "Example Fund", "currency": "EUR", "price": 5.1234, "priceDay": 0,
                                    "fetchedDay": 0, "history": [{"date": 0, "priceEur": 5.1234}],
                                    "yearFetchedDay": 0}}}
        """.utf8).write(to: url)
        let cache = try XCTUnwrap(FundPriceCacheFile(url: url).load())
        XCTAssertEqual(cache.funds["ZZ0000000A00"]?.yearFetchedDay, Date(timeIntervalSinceReferenceDate: 0))
        XCTAssertEqual(cache.requestCount, 2)
        XCTAssertEqual(cache.stocks, [:])
        XCTAssertEqual(cache.forex, [:])
        XCTAssertEqual(cache.stockAttempts, [:])
        XCTAssertEqual(cache.forexAttempts, [:])
    }

    func testAStockOrRateThatCantBeReadIsDroppedAlone() throws {
        let url = dir.appending(path: "fund-prices.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        {"requestDay": 0, "requestCount": 1,
         "stocks": {
           "ZZ0000000S01": {"symbol": "ZZA.US", "currency": "USD", "closes": [{"day": 0, "close": 141.37}],
                            "yearFetchedDay": 0, "futureField": 1},
           "ZZ0000000S02": {"currency": "USD"}
         },
         "forex": {
           "USD": {"rates": [{"day": 0, "close": 1.0834}], "fetchedDay": 0},
           "GBP": {"rates": "not a list", "fetchedDay": 0}
         }}
        """.utf8).write(to: url)
        let cache = try XCTUnwrap(FundPriceCacheFile(url: url).load())
        let day0 = Date(timeIntervalSinceReferenceDate: 0)
        XCTAssertEqual(cache.stocks, ["ZZ0000000S01": .init(
            symbol: "ZZA.US", currency: "USD", closes: [DailyClose(day: day0, close: Decimal(string: "141.37")!)],
            yearFetchedDay: day0)])
        XCTAssertEqual(cache.forex, ["USD": .init(rates: [DailyClose(day: day0, close: Decimal(string: "1.0834")!)],
                                                  fetchedDay: day0)])
    }

    func testStockPricesAndRatesRoundTripExact() throws {
        let file = FundPriceCacheFile(url: dir.appending(path: "fund-prices.json"))
        let day = Date(timeIntervalSince1970: 21_990 * 86_400)
        var cache = CoreLogic.FundPriceCache()
        cache.requestCount = 4
        cache.stocks["ZZ0000000S01"] = .init(
            symbol: "ZZL.LSE", currency: "GBX",
            closes: [DailyClose(day: day.addingTimeInterval(-86_400), close: Decimal(string: "1234.5")!),
                     DailyClose(day: day, close: Decimal(string: "1236.25")!)],
            yearFetchedDay: day)
        cache.stocks["ZZ0000000S02"] = .init(symbol: "ZZA.US", currency: "USD")
        cache.forex["GBP"] = .init(rates: [DailyClose(day: day, close: Decimal(string: "0.8412")!)], fetchedDay: day)
        cache.stockAttempts["ZZ0000000S01"] = day
        cache.forexAttempts["GBP"] = day
        try file.save(cache)
        let loaded = try XCTUnwrap(file.load())
        XCTAssertEqual(loaded, cache)
        XCTAssertEqual(loaded.stocks["ZZ0000000S01"]?.closes.last?.close.description, "1236.25")
        XCTAssertEqual(loaded.forex["GBP"]?.rates.first?.close.description, "0.8412")
    }

    // MARK: - Stock prices in euros

    private func utcDay(_ n: Int) -> Date { Date(timeIntervalSince1970: Double(21_990 + n) * 86_400) }
    private func close(_ n: Int, _ value: String) -> DailyClose { DailyClose(day: utcDay(n), close: Decimal(string: value)!) }

    func testAStockPricedInEurosIsPricedAtItsCloses() {
        var cache = CoreLogic.FundPriceCache()
        cache.stocks["ZZ0000000S04"] = .init(symbol: "ZZE.XETRA", currency: "EUR", closes: [close(0, "56.78"), close(1, "57.02")])
        XCTAssertEqual(cache.stockEurPrices(isin: "ZZ0000000S04"), [
            .init(date: utcDay(0), priceEur: Decimal(string: "56.78")!), .init(date: utcDay(1), priceEur: Decimal(string: "57.02")!),
        ])
    }

    func testADollarCloseIsDividedByTheLatestRateOnOrBeforeItsDayAtMostAWeekOld() {
        var cache = CoreLogic.FundPriceCache()
        cache.stocks["ZZ0000000S01"] = .init(symbol: "ZZA.US", currency: "USD", closes: [
            close(0, "140"),        // before the first rate: left out
            close(2, "141.37"),     // its own day's rate
            close(3, "142.5"),      // no rate that day: the day before's
            close(9, "143.25"),     // the last rate is exactly a week old
            close(10, "144"),       // eight days old: left out
            close(12, "145.5"),     // a new rate that day
        ])
        cache.forex["USD"] = .init(rates: [close(12, "1.0901"), close(1, "1.0834"), close(2, "1.0846")], fetchedDay: utcDay(12))
        let prices = cache.stockEurPrices(isin: "ZZ0000000S01")
        XCTAssertEqual(prices.map(\.date), [2, 3, 9, 12].map(utcDay))
        XCTAssertEqual(prices.map(\.priceEur), [
            Decimal(string: "141.37")! / Decimal(string: "1.0846")!,
            Decimal(string: "142.5")! / Decimal(string: "1.0846")!,
            Decimal(string: "143.25")! / Decimal(string: "1.0846")!,
            Decimal(string: "145.5")! / Decimal(string: "1.0901")!,
        ])
    }

    func testPenceArePoundsDividedByThePoundsRate() {
        var cache = CoreLogic.FundPriceCache()
        cache.stocks["ZZ0000000S03"] = .init(symbol: "ZZL.LSE", currency: "GBX", closes: [close(2, "1234.5")])
        cache.forex["GBP"] = .init(rates: [close(2, "0.8412")], fetchedDay: utcDay(2))
        cache.forex["GBX"] = .init(rates: [close(2, "99")], fetchedDay: utcDay(2))
        XCTAssertEqual(cache.stockEurPrices(isin: "ZZ0000000S03"),
                       [.init(date: utcDay(2), priceEur: Decimal(string: "12.345")! / Decimal(string: "0.8412")!)])
    }

    func testAStockWithoutClosesOrRatesHasNoPrices() {
        var cache = CoreLogic.FundPriceCache()
        XCTAssertEqual(cache.stockEurPrices(isin: "ZZ0000000S01"), [])
        cache.stocks["ZZ0000000S01"] = .init(symbol: "ZZA.US", currency: "USD", closes: [close(2, "141.37")])
        XCTAssertEqual(cache.stockEurPrices(isin: "ZZ0000000S01"), [], "no dollar rates")
        cache.forex["GBP"] = .init(rates: [close(2, "0.8412")], fetchedDay: utcDay(2))
        XCTAssertEqual(cache.stockEurPrices(isin: "ZZ0000000S01"), [], "another currency's rates don't convert it")
    }

    func testDailyPricesEndWithTheNewestAcceptedPrice() {
        let d1 = Date(timeIntervalSince1970: 21_990 * 86_400), d2 = d1.addingTimeInterval(86_400)
        var entry = CoreLogic.FundPriceCache.Entry(name: "Example Fund", currency: "EUR")
        XCTAssertEqual(entry.dailyPrices, [])
        entry.history = [.init(date: d1, priceEur: 5)]
        entry.price = 6
        entry.priceDay = d2
        XCTAssertEqual(entry.dailyPrices, [.init(date: d1, priceEur: 5), .init(date: d2, priceEur: 6)])
        entry.history.append(.init(date: d2, priceEur: 6))
        XCTAssertEqual(entry.dailyPrices, entry.history)
    }

    func testPriceDaysSpanTheNewestPriceOfEachFundAsked() {
        let d1 = Date(timeIntervalSince1970: 21_990 * 86_400), d2 = d1.addingTimeInterval(86_400)
        var cache = CoreLogic.FundPriceCache()
        cache.funds["ZZ0000000A00"] = .init(name: "Fund A", currency: "EUR", price: 5, priceDay: d2)
        cache.funds["ZZ0000000B09"] = .init(name: "Fund B", currency: "EUR", price: 7, priceDay: d1)
        cache.funds["ZZ0000000C08"] = .init(name: "Fund Not Priced Yet", currency: "EUR")
        XCTAssertEqual(cache.priceDays(for: ["ZZ0000000A00", "ZZ0000000B09", "ZZ0000000C08"]), d1...d2)
        XCTAssertEqual(cache.priceDays(for: ["ZZ0000000A00"]), d2...d2)
        XCTAssertNil(cache.priceDays(for: ["ZZ0000000C08", "ZZ0000000D07"]))
    }

    func testPriceDaysOfTradesSpanOnlyTheFundsTheyStillHold() {
        let d1 = Date(timeIntervalSince1970: 21_990 * 86_400), d2 = d1.addingTimeInterval(86_400)
        var cache = CoreLogic.FundPriceCache()
        cache.funds["ZZ0000000A00"] = .init(name: "Fund A", currency: "EUR", price: 5, priceDay: d2)
        cache.funds["ZZ0000000B09"] = .init(name: "Fund B", currency: "EUR", price: 7, priceDay: d1)
        let trades = [
            CoreLogic.Funds.Trade(isin: "ZZ0000000A00", date: d1, side: .buy, units: 3, amountEur: 15),
            CoreLogic.Funds.Trade(isin: "ZZ0000000B09", date: d1, side: .buy, units: 2, amountEur: 14),
            CoreLogic.Funds.Trade(isin: "ZZ0000000B09", date: d2, side: .sell, units: 2, amountEur: 14),
        ]
        XCTAssertEqual(cache.priceDays(heldBy: trades), d2...d2, "B is sold out")
        XCTAssertNil(cache.priceDays(heldBy: []))
    }

    func testEuroPricesLeaveOutOtherCurrenciesAndFundsWithoutAPrice() {
        var cache = CoreLogic.FundPriceCache()
        cache.funds["ZZ0000000A00"] = .init(name: "Euro Fund", currency: "EUR", price: 5, pendingPrice: 9)
        cache.funds["ZZ0000000B09"] = .init(name: "Dollar Fund", currency: "USD", price: 7)
        cache.funds["ZZ0000000C08"] = .init(name: "Fund Not Priced Yet", currency: "EUR")
        XCTAssertEqual(cache.eurPrices, ["ZZ0000000A00": 5])
    }
}
