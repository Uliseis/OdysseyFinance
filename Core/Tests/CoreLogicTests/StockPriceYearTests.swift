import XCTest
import SwiftData
import CoreModel
import CoreIntegrations
@testable import CoreLogic

// A held stock's year of closes and its currency's euro rates, fetched once for its chart. The
// fund fakes live in FundPriceRefreshTests.
@MainActor
final class StockPriceYearTests: XCTestCase {
    private typealias R = CoreLogic.InvestmentRefresh
    private typealias StockEntry = CoreLogic.FundPriceCache.StockEntry

    private let s = "ZZ0000000S01"
    private let t = "ZZ0000000S02"
    private let g = "ZZ0000000S03"
    private let e = "ZZ0000000S04"
    private let a = "ZZ0000000A00"
    private let b = "ZZ0000000B09"
    private let key = "test-eodhd-key"
    private let capReached = "no EODHD requests left today"
    private let askedToday = "a year of prices was already asked for today"

    private func d(_ s: String) -> Decimal { Decimal(string: s)! }

    private let cal: Calendar = {
        var cal = Calendar(identifier: .iso8601)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal
    }()

    // March 2030: Wednesday the 13th is today.
    private func day(_ dd: Int, month: Int = 3) -> Date {
        cal.date(from: DateComponents(year: 2030, month: month, day: dd))!
    }

    private var now: Date { day(13).addingTimeInterval(9 * 3600) }
    private func yearSince(_ today: Date) -> Date { cal.date(byAdding: .day, value: -365, to: today)! }

    // Every weekday of the year up to `end`, at `base` plus a little.
    private func year(through end: Date, base: Decimal, step: Decimal) -> [DailyClose] {
        var days: [Date] = []
        var current = cal.date(byAdding: .day, value: -364, to: end)!
        while current <= end {
            if ![1, 7].contains(Calendar(identifier: .gregorian).component(.weekday, from: current)) { days.append(current) }
            current = cal.date(byAdding: .day, value: 1, to: current)!
        }
        return days.enumerated().map { i, day in DailyClose(day: day, close: base + Decimal(i % 7) * step) }
    }

    private var closesOfS: [DailyClose]!
    private var usdRates: [DailyClose]!
    private var source: FakeStockSource!
    private var funds: FakeFundSource!
    private var cache: MemoryFundPriceCache!
    private var keys: FakeKeys!

    override func setUp() async throws {
        closesOfS = year(through: day(12), base: d("141.37"), step: d("0.25"))
        usdRates = year(through: day(12), base: d("1.0834"), step: d("0.0012"))
        source = FakeStockSource()
        source.listings = [
            s: StockListing(code: "ZZA", exchange: "US"), t: StockListing(code: "ZZB", exchange: "US"),
            g: StockListing(code: "ZZL", exchange: "LSE"), e: StockListing(code: "ZZE", exchange: "XETRA"),
        ]
        source.closes = [
            "ZZA.US": closesOfS, "ZZB.US": year(through: day(12), base: d("23.5"), step: d("0.1")),
            "ZZL.LSE": year(through: day(12), base: d("1234.5"), step: d("1.5")),
            "ZZE.XETRA": year(through: day(12), base: d("56.78"), step: d("0.2")),
        ]
        source.rates = ["USD": usdRates, "GBP": year(through: day(12), base: d("0.8412"), step: d("0.0005"))]
        funds = FakeFundSource()
        funds.infos = [
            a: FundInfo(isin: a, name: "Example Fund A", currency: "EUR"),
            b: FundInfo(isin: b, name: "Example Fund B", currency: "EUR"),
        ]
        funds.quotes[a] = FundQuote(isin: a, day: day(12), price: d("7.4321"), currency: "EUR")
        funds.quotes[b] = FundQuote(isin: b, day: day(12), price: d("2.0468"), currency: "EUR")
        cache = MemoryFundPriceCache()
        keys = FakeKeys(eodhd: key)
    }

    private var currencies: [String: String] { [s: "USD", t: "USD", g: "GBX", e: "EUR"] }

    private func loadStockYear(_ isin: String? = nil, held: Bool = true, at time: Date? = nil) async -> R.YearOutcome {
        let isin = isin ?? s
        let source = self.source!
        return await R.loadStockYear(isin: isin, currency: currencies[isin]!, held: held, keychain: keys!,
                                     stockPrices: { [key] apiKey in
                                         XCTAssertEqual(apiKey, key)
                                         return source
                                     }, fundPriceCache: cache!, now: time ?? now)
    }

    private func loadFundYear(_ isin: String, at time: Date? = nil) async -> R.YearOutcome {
        let funds = self.funds!
        return await R.loadYear(isin: isin, keychain: keys!, fundPrices: { _ in funds }, fundPriceCache: cache!,
                                now: time ?? now)
    }

    private func run(_ ctx: ModelContext, at time: Date? = nil) async -> R.Outcome {
        let funds = self.funds!
        return await R.run(in: ctx, keychain: keys!, fundPrices: { _ in funds }, fundPriceCache: cache!, now: time ?? now)
    }

    // 10 units of A and 4 of B, 25.50 cash at the broker.
    private func makeFundAccount(_ ctx: ModelContext) throws -> Account {
        let acc = Account(
            externalId: "funds", type: .broker, institution: "Broker", name: "Funds", currency: "EUR",
            liveValueSource: R.fundsSource)
        ctx.insert(acc)
        ctx.insert(FundTrade(account: acc, isin: a, tradeDate: day(4, month: 2), side: .buy, units: 10, amountEur: 70))
        ctx.insert(FundTrade(account: acc, isin: b, tradeDate: day(5, month: 2), side: .buy, units: 4, amountEur: 8))
        try ctx.save()
        try CoreLogic.FundTrades.setBrokerCashAnchor(acc, amountEur: d("25.5"), at: day(1), in: ctx)
        return acc
    }

    func testAHeldStockIsLookedUpThenItsYearAndItsCurrencysRatesAreFetchedOnce() async throws {
        let outcome = await loadStockYear()

        XCTAssertEqual(outcome, .fetched)
        XCTAssertEqual(source.requests, ["lookup \(s) USD", "closes ZZA.US", "rates USD"])
        XCTAssertEqual(source.sinces["ZZA.US"], yearSince(day(13)))
        XCTAssertEqual(source.sinces["USD"], yearSince(day(13)))
        XCTAssertEqual(cache.cache.stocks[s], StockEntry(symbol: "ZZA.US", currency: "USD", closes: closesOfS,
                                                         yearFetchedDay: day(13)))
        XCTAssertEqual(cache.cache.forex["USD"], .init(rates: usdRates, fetchedDay: day(13)))
        XCTAssertEqual(cache.cache.requestCount, 3)

        let again = await loadStockYear(at: now.addingTimeInterval(3600))
        let later = await loadStockYear(at: day(20))

        XCTAssertEqual(again, .alreadyHad)
        XCTAssertEqual(later, .alreadyHad)
        XCTAssertEqual(source.requests.count, 3, "nothing more once it has its year and rates")
    }

    func testAStockPricedInEurosNeedsNoRates() async throws {
        let outcome = await loadStockYear(e)

        XCTAssertEqual(outcome, .fetched)
        XCTAssertEqual(source.requests, ["lookup \(e) EUR", "closes ZZE.XETRA"])
        XCTAssertEqual(cache.cache.requestCount, 2)
        XCTAssertEqual(cache.cache.forex, [:])
    }

    func testAStockPricedInPenceTakesThePoundsRates() async throws {
        let outcome = await loadStockYear(g)

        XCTAssertEqual(outcome, .fetched)
        XCTAssertEqual(source.requests, ["lookup \(g) GBX", "closes ZZL.LSE", "rates GBP"])
        XCTAssertEqual(cache.cache.stocks[g]?.currency, "GBX")
        XCTAssertEqual(cache.cache.forex["GBP"]?.fetchedDay, day(13))
    }

    func testEveryStockInACurrencySharesItsRates() async throws {
        _ = await loadStockYear(s)
        let outcome = await loadStockYear(t, at: day(20).addingTimeInterval(3600))

        XCTAssertEqual(outcome, .fetched)
        XCTAssertEqual(source.requests, ["lookup \(s) USD", "closes ZZA.US", "rates USD", "lookup \(t) USD", "closes ZZB.US"],
                       "rates a week old still reach the end of the second stock's year")
        XCTAssertEqual(cache.cache.forex["USD"]?.fetchedDay, day(13))
    }

    func testRatesEndingMoreThanAWeekBeforeAStocksYearAreFetchedAgainAndMerged() async throws {
        _ = await loadStockYear(s)
        let later = day(21)
        let newer = year(through: day(20), base: d("1.0901"), step: d("0.0012"))
        source.rates["USD"] = newer

        let outcome = await loadStockYear(t, at: later.addingTimeInterval(3600))

        XCTAssertEqual(outcome, .fetched)
        XCTAssertEqual(source.requests.suffix(3), ["lookup \(t) USD", "closes ZZB.US", "rates USD"])
        XCTAssertEqual(source.sinces["USD"], yearSince(later))
        let rates = try XCTUnwrap(cache.cache.forex["USD"])
        XCTAssertEqual(rates.fetchedDay, later)
        XCTAssertEqual(rates.rates.map(\.day), (usdRates.filter { $0.day < newer[0].day } + newer).map(\.day))
        XCTAssertEqual(rates.rates.last, newer.last, "a day both answers hold takes the newer rate")
        XCTAssertEqual(cache.cache.requestCount, 3)
    }

    // A stock's closes are never fetched again, so rates past 400 days stay while it needs them.
    func testRatesFetchedAgainForANewerStockKeepTheDaysAnOlderStocksClosesNeed() async throws {
        _ = await loadStockYear(s)
        let later = cal.date(byAdding: .day, value: 60, to: day(13))!
        let lastClose = cal.date(byAdding: .day, value: -1, to: later)!
        source.closes["ZZB.US"] = year(through: lastClose, base: d("23.5"), step: d("0.1"))
        source.rates["USD"] = year(through: lastClose, base: d("1.0901"), step: d("0.0012"))

        let outcome = await loadStockYear(t, at: later.addingTimeInterval(3600))

        XCTAssertEqual(outcome, .fetched)
        XCTAssertEqual(source.requests.suffix(1), ["rates USD"])
        XCTAssertEqual(cache.cache.forex["USD"]?.rates.first, usdRates.first)
        XCTAssertEqual(cache.cache.stockEurPrices(isin: s).map(\.date), closesOfS.map(\.day),
                       "every close of the older stock still has a rate")
    }

    func testEachRequestIsCountedAndSavedBeforeItGoesOut() async throws {
        let (store, s) = (cache!, self.s)
        var counted: [Int] = []
        var tried: [Date?] = []
        var ratesTried: [Date?] = []
        source.onRequest = {
            counted.append(store.cache.requestCount)
            tried.append(store.cache.stockAttempts[s])
            ratesTried.append(store.cache.forexAttempts["USD"])
        }

        _ = await loadStockYear()

        XCTAssertEqual(counted, [1, 2, 3], "a process killed mid-request still counts it")
        XCTAssertEqual(tried, [day(13), day(13), day(13)])
        XCTAssertEqual(ratesTried, [nil, nil, day(13)])
        XCTAssertEqual(cache.saves.map(\.requestCount), [1, 1, 2, 2, 3, 3])
    }

    func testNoRequestGoesOutPastTheDailyCap() async throws {
        cache.cache.requestDay = day(13)
        cache.cache.requestCount = R.fundRequestsPerDay

        let outcome = await loadStockYear()

        XCTAssertEqual(outcome, .notToday(capReached))
        XCTAssertEqual(source.requests, [])
        XCTAssertEqual(cache.saves.count, 0)

        let tomorrow = await loadStockYear(at: day(14).addingTimeInterval(3600))
        XCTAssertEqual(tomorrow, .fetched, "nothing was tried today, so it goes out on the next")
    }

    func testTheCapIsSharedWithFundsAndWhatsLeftWaitsForAnotherDay() async throws {
        cache.cache.requestDay = day(13)
        cache.cache.requestCount = R.fundRequestsPerDay - 4
        funds.series[a] = [FundQuote(isin: a, day: day(12), price: d("7.4321"), currency: "EUR")]

        let fund = await loadFundYear(a)
        let stock = await loadStockYear()

        XCTAssertEqual(fund, .fetched)
        XCTAssertEqual(stock, .notToday(capReached))
        XCTAssertEqual(source.requests, ["lookup \(s) USD", "closes ZZA.US"])
        XCTAssertEqual(cache.cache.requestCount, R.fundRequestsPerDay)
        XCTAssertEqual(cache.cache.stocks[s]?.yearFetchedDay, day(13), "the year is kept")

        let tomorrow = await loadStockYear(at: day(14).addingTimeInterval(3600))
        XCTAssertEqual(tomorrow, .fetched)
        XCTAssertEqual(source.requests.suffix(1), ["rates USD"], "only the rates are left")
        XCTAssertEqual(cache.cache.requestCount, 1)
    }

    func testAYearThatFailsIsAskedForOnceADay() async throws {
        source.closesErrors["ZZA.US"] = FundPriceError.badResponse(status: 500, body: "")

        let first = await loadStockYear()
        let second = await loadStockYear(at: now.addingTimeInterval(8 * 3600))

        XCTAssertEqual(first, .failed("EODHD answered 500"))
        XCTAssertEqual(second, .notToday(askedToday))
        XCTAssertEqual(source.requests, ["lookup \(s) USD", "closes ZZA.US"])
        XCTAssertEqual(cache.cache.requestCount, 2)
        XCTAssertNil(cache.cache.stocks[s]?.yearFetchedDay)

        source.closesErrors = [:]
        let tomorrow = await loadStockYear(at: day(14).addingTimeInterval(3600))
        XCTAssertEqual(tomorrow, .fetched)
        XCTAssertEqual(source.requests, ["lookup \(s) USD", "closes ZZA.US", "closes ZZA.US", "rates USD"],
                       "no second lookup")
    }

    func testRatesThatFailAreAskedForOnceADayWhicheverStockNeedsThem() async throws {
        source.rateErrors["USD"] = FundPriceError.badResponse(status: 503, body: "")

        let first = await loadStockYear(s)
        let other = await loadStockYear(t, at: now.addingTimeInterval(3600))

        XCTAssertEqual(first, .failed("EODHD answered 503"))
        XCTAssertEqual(cache.cache.stocks[s]?.yearFetchedDay, day(13), "the closes are kept")
        XCTAssertEqual(other, .notToday("the euro rates for USD were already asked for today"))
        XCTAssertEqual(source.requests, ["lookup \(s) USD", "closes ZZA.US", "rates USD", "lookup \(t) USD", "closes ZZB.US"])
        XCTAssertNil(cache.cache.forex["USD"])

        source.rateErrors = [:]
        let tomorrow = await loadStockYear(s, at: day(14).addingTimeInterval(3600))
        let otherTomorrow = await loadStockYear(t, at: day(14).addingTimeInterval(7200))
        XCTAssertEqual(tomorrow, .fetched)
        XCTAssertEqual(otherTomorrow, .alreadyHad)
        XCTAssertEqual(source.requests.suffix(1), ["rates USD"])
    }

    func testAStockEODHDDoesntListIsAskedAboutAgainTheNextDay() async throws {
        source.listings[s] = nil

        let first = await loadStockYear()
        let second = await loadStockYear(at: now.addingTimeInterval(3600))

        XCTAssertEqual(first, .failed("EODHD doesn't list it in USD"))
        XCTAssertEqual(second, .notToday(askedToday))
        XCTAssertEqual(source.requests, ["lookup \(s) USD"])
        XCTAssertNil(cache.cache.stocks[s])
    }

    func testAStockEODHDHasNoPricesForFailsWithoutRates() async throws {
        source.closes["ZZA.US"] = nil

        let outcome = await loadStockYear()

        XCTAssertEqual(outcome, .failed("EODHD has no prices for it"))
        XCTAssertEqual(source.requests, ["lookup \(s) USD", "closes ZZA.US"])
        XCTAssertEqual(cache.cache.stocks[s], StockEntry(symbol: "ZZA.US", currency: "USD"))
    }

    func testASoldStockGetsNoYear() async throws {
        keys = FakeKeys(eodhd: nil)

        let outcome = await loadStockYear(held: false)

        XCTAssertEqual(outcome, .failed("only a held stock gets a year of prices"))
        XCTAssertEqual(source.requests, [])
        XCTAssertEqual(cache.saves.count, 0)
    }

    func testCloseAndRateDaysOlderThan400AreDropped() async throws {
        let tooOld = cal.date(byAdding: .day, value: -401, to: day(13))!
        let kept = cal.date(byAdding: .day, value: -400, to: day(13))!
        source.closes["ZZA.US"] = [DailyClose(day: tooOld, close: 140), DailyClose(day: kept, close: 141)] + closesOfS
        cache.cache.forex["USD"] = .init(rates: [DailyClose(day: tooOld, close: d("1.05")), DailyClose(day: kept, close: d("1.06"))],
                                         fetchedDay: tooOld)

        _ = await loadStockYear()

        XCTAssertEqual(cache.cache.stocks[s]?.closes.map(\.day), [kept] + closesOfS.map(\.day))
        XCTAssertEqual(cache.cache.forex["USD"]?.rates.map(\.day), [kept] + usdRates.map(\.day))
    }

    func testARequestEndingInCancellationIsNotCountedOrTried() async throws {
        cache.cache.stocks[s] = StockEntry(symbol: "ZZA.US", currency: "USD", closes: closesOfS, yearFetchedDay: day(1))
        source.rateErrors["USD"] = URLError(.cancelled)

        let outcome = await loadStockYear()

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(cache.cache.requestCount, 0)
        XCTAssertNil(cache.cache.stockAttempts[s])
        XCTAssertNil(cache.cache.forexAttempts["USD"])

        source.rateErrors = [:]
        let next = await loadStockYear(at: now.addingTimeInterval(60))
        XCTAssertEqual(next, .fetched)
        XCTAssertEqual(source.requests, ["rates USD", "rates USD"])
    }

    func testACancelledRequestForTheYearLeavesAnotherStocksTryAtTheRates() async throws {
        source.rateErrors["USD"] = FundPriceError.badResponse(status: 503, body: "")
        _ = await loadStockYear(t)
        source.closesErrors["ZZA.US"] = URLError(.cancelled)

        let outcome = await loadStockYear(s, at: now.addingTimeInterval(60))

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertNil(cache.cache.stockAttempts[s])
        XCTAssertEqual(cache.cache.forexAttempts["USD"], day(13), "the rates were still asked for today")
    }

    // Each request is answered, then the cancel stops the next one before it goes out.
    func testACancelAfterTheLookupLeavesTheDaysTryUnused() async throws {
        var sent = 0
        source.onRequest = {
            sent += 1
            if sent == 1 { R.cancel() }
        }

        let outcome = await loadStockYear()

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(source.requests, ["lookup \(s) USD"])
        XCTAssertEqual(cache.cache.requestCount, 1, "the lookup went out")
        XCTAssertEqual(cache.cache.stocks[s]?.symbol, "ZZA.US")
        XCTAssertNil(cache.cache.stockAttempts[s])

        let again = await loadStockYear(at: now.addingTimeInterval(60))
        XCTAssertEqual(again, .fetched)
        XCTAssertEqual(source.requests, ["lookup \(s) USD", "closes ZZA.US", "rates USD"])
    }

    func testACancelAfterTheClosesLeavesTheDaysTriesUnused() async throws {
        var sent = 0
        source.onRequest = {
            sent += 1
            if sent == 2 { R.cancel() }
        }

        let outcome = await loadStockYear()

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(source.requests, ["lookup \(s) USD", "closes ZZA.US"])
        XCTAssertEqual(cache.cache.requestCount, 2)
        XCTAssertEqual(cache.cache.stocks[s]?.yearFetchedDay, day(13), "the closes are kept")
        XCTAssertNil(cache.cache.stockAttempts[s])
        XCTAssertNil(cache.cache.forexAttempts["USD"])

        let again = await loadStockYear(at: now.addingTimeInterval(60))
        XCTAssertEqual(again, .fetched)
        XCTAssertEqual(source.requests, ["lookup \(s) USD", "closes ZZA.US", "rates USD"])
    }

    func testCancelStopsAStockYear() async throws {
        source.delay = .seconds(30)
        source.onRequest = { R.cancel() }

        let outcome = await loadStockYear()

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(source.requests, ["lookup \(s) USD"])
        XCTAssertEqual(cache.cache.requestCount, 0)
        XCTAssertNil(cache.cache.stockAttempts[s])
    }

    func testAMissingOrRejectedKeyIsReported() async throws {
        keys = FakeKeys(eodhd: nil)
        let missing = await loadStockYear()
        XCTAssertEqual(missing, .failed("add the EODHD key in Settings"))
        XCTAssertEqual(source.requests, [])
        XCTAssertEqual(cache.saves.count, 0)

        keys = FakeKeys(eodhd: key)
        source.lookupErrors[s] = FundPriceError.unauthorized
        let rejected = await loadStockYear()
        XCTAssertEqual(rejected, .failed("EODHD rejected the key; check it in Settings"))
        XCTAssertEqual(source.requests, ["lookup \(s) USD"])
    }

    func testAnUnreadableCacheMakesNoRequestAndIsLeftAsItIs() async throws {
        cache.unreadable = true

        let outcome = await loadStockYear()

        XCTAssertEqual(outcome, .notToday("the fund price cache couldn't be read; no fund prices are fetched today"))
        XCTAssertEqual(source.requests, [])
        XCTAssertEqual(cache.saves.count, 0)
    }

    // MARK: - Alongside the refresh and fund years

    func testAStockYearWaitsForARunningRefresh() async throws {
        let ctx = try S.makeContext()
        let acc = try makeFundAccount(ctx)
        funds.delay = .milliseconds(20)
        let (source, funds, cache, keys, s, now) = (self.source!, self.funds!, self.cache!, self.keys!, self.s, self.now)
        var log: [String] = []
        var year: Task<R.YearOutcome, Never>?
        source.onRequest = { log.append("stock") }
        funds.onRequest = {
            log.append("fund")
            guard year == nil else { return }
            year = Task {
                await R.loadStockYear(isin: s, currency: "USD", held: true, keychain: keys, stockPrices: { _ in source },
                                      fundPriceCache: cache, now: now)
            }
        }

        let outcome = await run(ctx)
        let yearOutcome = await year?.value

        XCTAssertEqual(outcome.updated, [acc.id], "\(outcome.failures)")
        XCTAssertEqual(yearOutcome, .fetched)
        XCTAssertEqual(log, ["fund", "fund", "fund", "fund", "stock", "stock", "stock"])
        XCTAssertEqual(cache.saves.map(\.requestCount), [1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7],
                       "the stock year starts from the refresh's count")
        XCTAssertEqual(cache.cache.funds[b]?.price, d("2.0468"), "the refresh's prices are kept")
    }

    func testARefreshAndAFundYearStartedDuringAStockYearWaitForIt() async throws {
        let ctx = try S.makeContext()
        let acc = try makeFundAccount(ctx)
        source.delay = .milliseconds(20)
        funds.series[a] = [FundQuote(isin: a, day: day(12), price: d("7.4321"), currency: "EUR")]
        let (funds, cache, keys, a, now) = (self.funds!, self.cache!, self.keys!, self.a, self.now)
        var log: [String] = []
        var refresh: Task<R.Outcome, Never>?
        var fundYear: Task<R.YearOutcome, Never>?
        funds.onRequest = { log.append("fund") }
        source.onRequest = {
            log.append("stock")
            guard refresh == nil else { return }
            refresh = Task { await R.run(in: ctx, keychain: keys, fundPrices: { _ in funds }, fundPriceCache: cache, now: now) }
            fundYear = Task { await R.loadYear(isin: a, keychain: keys, fundPrices: { _ in funds }, fundPriceCache: cache, now: now) }
        }

        let yearOutcome = await loadStockYear()
        let outcome = await refresh?.value
        let fundOutcome = await fundYear?.value

        XCTAssertEqual(yearOutcome, .fetched)
        XCTAssertEqual(outcome?.updated, [acc.id], "\(outcome?.failures ?? [])")
        XCTAssertEqual(fundOutcome, .fetched)
        XCTAssertEqual(log, ["stock", "stock", "stock", "fund", "fund", "fund", "fund", "fund"])
        XCTAssertEqual(cache.cache.requestCount, 8)
        XCTAssertEqual(cache.cache.stocks[s]?.yearFetchedDay, day(13), "neither overwrites the stock's year")
        XCTAssertEqual(cache.cache.forex["USD"]?.fetchedDay, day(13))
    }

    // What an expiring background task calls, with a stock year going, a run waiting for it and a
    // fund year waiting for both.
    func testCancelReachesAStockYearAndEverythingWaitingOnIt() async throws {
        let ctx = try S.makeContext()
        _ = try makeFundAccount(ctx)
        source.delay = .seconds(5)
        let first = Task { await loadStockYear() }
        while source.requests.isEmpty { await Task.yield() }
        let refresh = Task { await run(ctx) }
        let second = Task { await loadFundYear(a) }
        try await Task.sleep(for: .milliseconds(50))

        let cancelled = ContinuousClock.now
        R.cancel()
        let outcome = await refresh.value
        let outcomes = [await first.value, await second.value]

        XCTAssertLessThan(ContinuousClock.now - cancelled, .seconds(2), "nothing waits out a request")
        XCTAssertEqual(outcomes, [.cancelled, .cancelled])
        XCTAssertEqual(source.requests, ["lookup \(s) USD"], "no request after the cancel")
        XCTAssertEqual(funds.lookups + funds.latests, [])
        XCTAssertEqual(cache.cache.requestCount, 0)
        XCTAssertTrue(outcome.updated.isEmpty)
    }

    // Called with the day before, it runs after a refresh that counted requests for the new day.
    func testAStockYearThatRunsAfterMidnightKeepsTheNewDaysCount() async throws {
        let ctx = try S.makeContext()
        let acc = try makeFundAccount(ctx)
        funds.delay = .milliseconds(20)
        let (source, funds, cache, keys, s) = (self.source!, self.funds!, self.cache!, self.keys!, self.s)
        let beforeMidnight = day(14).addingTimeInterval(-60)
        var year: Task<R.YearOutcome, Never>?
        funds.onRequest = {
            guard year == nil else { return }
            year = Task {
                await R.loadStockYear(isin: s, currency: "USD", held: true, keychain: keys, stockPrices: { _ in source },
                                      fundPriceCache: cache, now: beforeMidnight)
            }
        }

        let outcome = await run(ctx, at: day(14).addingTimeInterval(1800))
        let yearOutcome = await year?.value

        XCTAssertEqual(outcome.updated, [acc.id], "\(outcome.failures)")
        XCTAssertEqual(yearOutcome, .fetched)
        XCTAssertEqual(cache.cache.requestDay, day(14), "the day never goes back")
        XCTAssertEqual(cache.cache.requestCount, 7, "the refresh's four and the stock's three")
        XCTAssertEqual(cache.cache.stockAttempts[s], day(14))
        XCTAssertEqual(cache.cache.stocks[s]?.yearFetchedDay, day(14))
        XCTAssertEqual(cache.cache.forex["USD"]?.fetchedDay, day(14))
    }

    // Called with the day before, it runs after a stock year that counted requests for the new day.
    func testARunThatRunsAfterMidnightKeepsTheStockYearsCount() async throws {
        let ctx = try S.makeContext()
        let acc = try makeFundAccount(ctx)
        source.delay = .milliseconds(20)
        let (funds, cache, keys) = (self.funds!, self.cache!, self.keys!)
        let beforeMidnight = day(14).addingTimeInterval(-60)
        var refresh: Task<R.Outcome, Never>?
        source.onRequest = {
            guard refresh == nil else { return }
            refresh = Task {
                await R.run(in: ctx, keychain: keys, fundPrices: { _ in funds }, fundPriceCache: cache, now: beforeMidnight)
            }
        }

        let yearOutcome = await loadStockYear(at: day(14).addingTimeInterval(1800))
        let outcome = await refresh?.value

        XCTAssertEqual(yearOutcome, .fetched)
        XCTAssertEqual(outcome?.updated, [acc.id], "\(outcome?.failures ?? [])")
        XCTAssertEqual(cache.cache.requestDay, day(14), "the day never goes back")
        XCTAssertEqual(cache.cache.requestCount, 7)
        XCTAssertEqual(cache.cache.stockAttempts[s], day(14))
    }

    func testANewDayClearsYesterdaysTries() async throws {
        cache.cache.requestDay = day(12)
        cache.cache.requestCount = 3
        cache.cache.stockAttempts = [t: day(12)]
        cache.cache.forexAttempts = ["GBP": day(12)]

        _ = await loadStockYear(e)

        XCTAssertEqual(cache.cache.stockAttempts, [e: day(13)])
        XCTAssertEqual(cache.cache.forexAttempts, [:])
        XCTAssertEqual(cache.cache.requestCount, 2)
    }

    private typealias S = TransferTestSupport
}

@MainActor
final class FakeStockSource: StockPriceSource {
    var listings: [String: StockListing] = [:]
    // By symbol, and by currency.
    var closes: [String: [DailyClose]] = [:]
    var rates: [String: [DailyClose]] = [:]
    var lookupErrors: [String: any Error] = [:]
    var closesErrors: [String: any Error] = [:]
    var rateErrors: [String: any Error] = [:]
    var delay: Duration = .zero
    // Called as each request goes out.
    var onRequest: (() -> Void)?
    private(set) var requests: [String] = []
    // By symbol or currency.
    private(set) var sinces: [String: Date] = [:]

    private func request(_ name: String) async throws {
        requests.append(name)
        onRequest?()
        if delay > .zero { try await Task.sleep(for: delay) }
    }

    func lookupListing(isin: String, currency: String) async throws -> StockListing {
        try await request("lookup \(isin) \(currency)")
        if let error = lookupErrors[isin] { throw error }
        guard let listing = listings[isin] else { throw FundPriceError.notFound }
        return listing
    }

    func closes(symbol: String, since: Date) async throws -> [DailyClose] {
        sinces[symbol] = since
        try await request("closes \(symbol)")
        if let error = closesErrors[symbol] { throw error }
        guard let closes = closes[symbol] else { throw FundPriceError.notFound }
        return closes
    }

    func euroRates(currency: String, since: Date) async throws -> [DailyClose] {
        sinces[currency] = since
        try await request("rates \(currency)")
        if let error = rateErrors[currency] { throw error }
        guard let rates = rates[currency] else { throw FundPriceError.notFound }
        return rates
    }
}
