import XCTest
import SwiftData
import CoreModel
import CoreIntegrations
@testable import CoreLogic

// A fund's year of prices, fetched once for its page. The fakes live in FundPriceRefreshTests.
@MainActor
final class FundPriceYearTests: XCTestCase {
    private typealias R = CoreLogic.InvestmentRefresh
    private typealias Entry = CoreLogic.FundPriceCache.Entry

    private let a = "ZZ0000000A00"
    private let b = "ZZ0000000B09"
    private let key = "test-eodhd-key"
    private let capReached = "no EODHD requests left today"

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
    private var yearSince: Date { cal.date(byAdding: .day, value: -365, to: day(13))! }

    // Every weekday of the year up to `end`, at prices a cent or so apart.
    private func year(_ isin: String, through end: Date) -> [FundQuote] {
        var days: [Date] = []
        var current = cal.date(byAdding: .day, value: -364, to: end)!
        while current <= end {
            if ![1, 7].contains(Calendar(identifier: .gregorian).component(.weekday, from: current)) { days.append(current) }
            current = cal.date(byAdding: .day, value: 1, to: current)!
        }
        return days.enumerated().map { i, day in
            FundQuote(isin: isin, day: day, price: Decimal(700 + i % 7) / 100, currency: "EUR")
        }
    }

    private var yearOfA: [FundQuote]!
    private var source: FakeFundSource!
    private var cache: MemoryFundPriceCache!
    private var keys: FakeKeys!

    override func setUp() async throws {
        yearOfA = year(a, through: day(12))
        source = FakeFundSource()
        source.infos = [
            a: FundInfo(isin: a, name: "Example Fund A", currency: "EUR"),
            b: FundInfo(isin: b, name: "Example Fund B", currency: "EUR"),
        ]
        source.series[a] = yearOfA
        source.quotes[b] = FundQuote(isin: b, day: day(12), price: d("2.0468"), currency: "EUR")
        cache = MemoryFundPriceCache()
        keys = FakeKeys(eodhd: key)
    }

    private func loadYear(_ isin: String? = nil, at time: Date? = nil) async -> R.YearOutcome {
        let source = self.source!
        return await R.loadYear(isin: isin ?? a, keychain: keys!, fundPrices: { [key] apiKey in
            XCTAssertEqual(apiKey, key)
            return source
        }, fundPriceCache: cache!, now: time ?? now)
    }

    private func run(_ ctx: ModelContext, at time: Date? = nil) async -> R.Outcome {
        let source = self.source!
        return await R.run(in: ctx, keychain: keys!, fundPrices: { _ in source }, fundPriceCache: cache!, now: time ?? now)
    }

    // 10 units of A and 4 of B, 25.50 cash at the broker.
    private func makeAccount(_ ctx: ModelContext) throws -> Account {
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

    // Refreshed today already: its newest price and the two weeks before.
    private func refreshedToday() -> Entry {
        let recent = yearOfA.suffix(10).map { Funds.PricePoint(date: $0.day, priceEur: $0.price) }
        return Entry(name: "Example Fund A", currency: "EUR", price: recent.last?.priceEur, priceDay: day(12),
                     fetchedDay: day(13), history: recent)
    }

    private typealias Funds = CoreLogic.Funds

    func testAnUnknownFundIsLookedUpThenItsYearIsFetchedOnce() async throws {
        let outcome = await loadYear()

        XCTAssertEqual(outcome, .fetched)
        XCTAssertEqual(source.lookups, [a])
        XCTAssertEqual(source.latests, [a])
        XCTAssertEqual(source.sinces[a], yearSince)
        let entry = try XCTUnwrap(cache.cache.funds[a])
        XCTAssertEqual(entry.name, "Example Fund A")
        XCTAssertEqual(entry.history.map(\.date), yearOfA.map(\.day))
        XCTAssertEqual(entry.price, yearOfA.last?.price)
        XCTAssertEqual(entry.priceDay, day(12))
        XCTAssertEqual(entry.fetchedDay, day(13))
        XCTAssertEqual(entry.yearFetchedDay, day(13))
        XCTAssertEqual(cache.cache.requestCount, 2)

        let again = await loadYear(at: now.addingTimeInterval(3600))
        let later = await loadYear(at: day(20))

        XCTAssertEqual(again, .alreadyHad)
        XCTAssertEqual(later, .alreadyHad)
        XCTAssertEqual(source.lookups, [a])
        XCTAssertEqual(source.latests, [a], "no more history requests once it has its year")
    }

    func testEachRequestIsCountedAndSavedBeforeItGoesOut() async throws {
        let (store, a) = (cache!, self.a)
        var counted: [Int] = []
        var tried: [Date?] = []
        source.onRequest = {
            counted.append(store.cache.requestCount)
            tried.append(store.cache.yearAttempts[a])
        }

        _ = await loadYear()

        XCTAssertEqual(counted, [1, 2], "a process killed mid-request still counts it")
        XCTAssertEqual(tried, [day(13), day(13)])
        XCTAssertEqual(cache.saves.map(\.requestCount), [1, 1, 2, 2])
    }

    func testNoRequestGoesOutPastTheDailyCap() async throws {
        cache.cache.funds[a] = refreshedToday()
        cache.cache.requestDay = day(13)
        cache.cache.requestCount = R.fundRequestsPerDay

        let outcome = await loadYear()

        XCTAssertEqual(outcome, .notToday(capReached))
        XCTAssertEqual(source.latests, [])
        XCTAssertEqual(cache.saves.count, 0)

        let tomorrow = await loadYear(at: day(14).addingTimeInterval(3600))
        XCTAssertEqual(tomorrow, .fetched, "nothing was tried today, so it goes out on the next")
        XCTAssertEqual(source.latests, [a])
    }

    func testALookupTakingTheLastRequestLeavesTheYearForAnotherDay() async throws {
        cache.cache.requestDay = day(13)
        cache.cache.requestCount = R.fundRequestsPerDay - 1

        let outcome = await loadYear()

        XCTAssertEqual(outcome, .notToday(capReached))
        XCTAssertEqual(source.lookups, [a])
        XCTAssertEqual(source.latests, [])
        XCTAssertEqual(cache.cache.funds[a]?.name, "Example Fund A")
        XCTAssertEqual(cache.cache.requestCount, R.fundRequestsPerDay)
    }

    func testAYearThatFailsIsAskedForOnceADay() async throws {
        source.latestErrors[a] = FundPriceError.badResponse(status: 500, body: "")

        let first = await loadYear()
        let second = await loadYear(at: now.addingTimeInterval(8 * 3600))

        XCTAssertEqual(first, .failed("EODHD answered 500"))
        XCTAssertEqual(second, .notToday("a year of prices was already asked for today"))
        XCTAssertEqual(source.latests, [a])
        XCTAssertEqual(cache.cache.requestCount, 2)
        XCTAssertNil(cache.cache.funds[a]?.yearFetchedDay)

        source.latestErrors[a] = nil
        let tomorrow = await loadYear(at: day(14).addingTimeInterval(3600))
        XCTAssertEqual(tomorrow, .fetched)
        XCTAssertEqual(source.lookups, [a])
        XCTAssertEqual(source.latests, [a, a])
    }

    func testALookupThatFailsIsTriedOnceADayToo() async throws {
        source.lookupErrors[a] = FundPriceError.badResponse(status: 503, body: "")

        let first = await loadYear()
        let second = await loadYear(at: now.addingTimeInterval(3600))

        XCTAssertEqual(first, .failed("EODHD answered 503"))
        XCTAssertEqual(second, .notToday("a year of prices was already asked for today"))
        XCTAssertEqual(source.lookups, [a])
        XCTAssertEqual(source.latests, [])
    }

    func testAFundEODHDHasNoPricesForIsntAskedForAgainThatDayByARefreshEither() async throws {
        source.series[a] = nil

        let outcome = await loadYear()

        XCTAssertEqual(outcome, .failed("EODHD has no prices for it"))
        XCTAssertEqual(cache.cache.funds[a]?.fetchedDay, day(13))
        XCTAssertNil(cache.cache.funds[a]?.yearFetchedDay)
    }

    func testAFundNotPricedInEurosGetsNoYear() async throws {
        source.infos[a] = FundInfo(isin: a, name: "Example Fund A", currency: "USD")

        let outcome = await loadYear()

        XCTAssertEqual(outcome, .failed("priced in USD, not EUR"))
        XCTAssertEqual(source.lookups, [a])
        XCTAssertEqual(source.latests, [])
    }

    func testItRunsOnADayTheRefreshAlreadyFetchedTheFund() async throws {
        cache.cache.funds[a] = refreshedToday()
        cache.cache.requestDay = day(13)
        cache.cache.requestCount = 4

        let outcome = await loadYear()

        XCTAssertEqual(outcome, .fetched)
        XCTAssertEqual(source.lookups, [])
        XCTAssertEqual(source.latests, [a])
        XCTAssertEqual(cache.cache.requestCount, 5)
        XCTAssertEqual(cache.cache.funds[a]?.history.map(\.date), yearOfA.map(\.day))
        XCTAssertEqual(cache.cache.funds[a]?.yearFetchedDay, day(13))
    }

    func testTheJumpAndMisprintGuardsStillApply() async throws {
        let cached = [4, 5, 6, 7, 8, 11].map { Funds.PricePoint(date: day($0), priceEur: 7) }
        cache.cache.funds[a] = Entry(name: "Example Fund A", currency: "EUR", price: 7, priceDay: day(11),
                                     fetchedDay: day(12), history: cached)
        // A misprinted NAV in February, far from the days either side, and a jump on the newest day.
        let misprint = day(15, month: 2)
        source.series[a] = yearOfA.map { quote in
            let price: Decimal = quote.day == misprint || quote.day == day(12) ? 9 : 7
            return FundQuote(isin: a, day: quote.day, price: price, currency: "EUR")
        }

        let outcome = await loadYear()

        XCTAssertEqual(outcome, .fetched)
        let entry = try XCTUnwrap(cache.cache.funds[a])
        XCTAssertEqual(entry.history.first?.date, yearOfA.first?.day)
        XCTAssertFalse(entry.history.contains { $0.date == misprint }, "left out as a misprint")
        XCTAssertEqual(entry.priceDay, day(11), "the jump isn't taken")
        XCTAssertEqual(entry.pendingPrice, 9)
        XCTAssertEqual(entry.pendingDay, day(12))
    }

    func testARequestEndingInCancellationIsNotCountedOrTried() async throws {
        cache.cache.funds[a] = refreshedToday()
        source.latestErrors[a] = URLError(.cancelled)

        let outcome = await loadYear()

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(cache.cache.requestCount, 0)
        XCTAssertNil(cache.cache.yearAttempts[a])

        source.latestErrors[a] = nil
        let next = await loadYear(at: now.addingTimeInterval(60))
        XCTAssertEqual(next, .fetched)
        XCTAssertEqual(source.latests, [a, a])
    }

    // The lookup is answered, then the cancel stops the year before it goes out.
    func testACancelAfterTheLookupLeavesTheDaysTryUnused() async throws {
        var cancelled = false
        source.onRequest = {
            guard !cancelled else { return }
            cancelled = true
            R.cancel()
        }

        let outcome = await loadYear()

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(source.lookups, [a])
        XCTAssertEqual(source.latests, [])
        XCTAssertEqual(cache.cache.requestCount, 1, "the lookup went out")
        XCTAssertEqual(cache.cache.funds[a]?.name, "Example Fund A")
        XCTAssertNil(cache.cache.yearAttempts[a])

        let again = await loadYear(at: now.addingTimeInterval(60))
        XCTAssertEqual(again, .fetched)
        XCTAssertEqual(source.lookups, [a])
        XCTAssertEqual(source.latests, [a])
    }

    func testCancelStopsAYearFetch() async throws {
        source.delay = .seconds(30)
        source.onRequest = { R.cancel() }

        let outcome = await loadYear()

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(source.lookups, [a])
        XCTAssertEqual(source.latests, [])
        XCTAssertEqual(cache.cache.requestCount, 0)
    }

    // MARK: - Whether a fund's page asks for its year

    private func trades(_ legs: [(String, Int, CoreLogic.Funds.Side)]) -> [CoreLogic.Funds.Trade] {
        legs.map { CoreLogic.Funds.Trade(isin: $0.0, date: cal.date(byAdding: .day, value: -$0.1, to: day(13))!,
                                         side: $0.2, units: 10, amountEur: 100) }
    }

    func testAHeldFundWithoutItsYearWantsIt() {
        let held = trades([(a, 500, .buy)])
        XCTAssertTrue(R.wantsYear(isin: a, trades: held, cache: cache.cache, now: now), "held, however long ago it was bought")
        cache.cache.funds[a] = Entry(name: "Example Fund A", currency: "EUR", yearFetchedDay: day(1))
        XCTAssertFalse(R.wantsYear(isin: a, trades: held, cache: cache.cache, now: now), "it has its year")
        XCTAssertFalse(R.wantsYear(isin: b, trades: held, cache: cache.cache, now: now), "no trades in it")
    }

    func testASoldFundWantsItsYearOnlyWhileTheYearReachesItsLastSale() {
        let recent = trades([(a, 500, .buy), (a, R.fundYearDays - 1, .sell)])
        let old = trades([(a, 500, .buy), (a, R.fundYearDays + 1, .sell)])
        XCTAssertTrue(R.wantsYear(isin: a, trades: recent, cache: cache.cache, now: now))
        XCTAssertFalse(R.wantsYear(isin: a, trades: old, cache: cache.cache, now: now))
    }

    func testAMissingOrRejectedKeyIsReported() async throws {
        keys = FakeKeys(eodhd: nil)
        let missing = await loadYear()
        XCTAssertEqual(missing, .failed("add the EODHD key in Settings"))
        XCTAssertEqual(source.lookups + source.latests, [])
        XCTAssertEqual(cache.saves.count, 0)

        keys = FakeKeys(eodhd: key)
        source.lookupErrors[a] = FundPriceError.unauthorized
        let rejected = await loadYear()
        XCTAssertEqual(rejected, .failed("EODHD rejected the key; check it in Settings"))
        XCTAssertEqual(source.lookups, [a])
    }

    func testAnUnreadableCacheMakesNoRequestAndIsLeftAsItIs() async throws {
        cache.unreadable = true

        let outcome = await loadYear()

        XCTAssertEqual(outcome, .notToday("the fund price cache couldn't be read; no fund prices are fetched today"))
        XCTAssertEqual(source.lookups + source.latests, [])
        XCTAssertEqual(cache.saves.count, 0)
    }

    // MARK: - Alongside the refresh

    func testAYearFetchWaitsForARunningRefresh() async throws {
        let ctx = try S.makeContext()
        let acc = try makeAccount(ctx)
        source.delay = .milliseconds(20)
        let (source, cache, keys, a, now) = (self.source!, self.cache!, self.keys!, self.a, self.now)
        var year: Task<R.YearOutcome, Never>?
        source.onRequest = {
            guard year == nil else { return }
            year = Task { await R.loadYear(isin: a, keychain: keys, fundPrices: { _ in source }, fundPriceCache: cache, now: now) }
        }

        let outcome = await run(ctx)
        let yearOutcome = await year?.value

        XCTAssertEqual(outcome.updated, [acc.id], "\(outcome.failures)")
        XCTAssertEqual(yearOutcome, .fetched)
        XCTAssertEqual(source.lookups, [a, b])
        XCTAssertEqual(source.latests, [a, b, a])
        XCTAssertEqual(source.sinces[a], yearSince)
        XCTAssertEqual(cache.saves.map(\.requestCount), [1, 1, 2, 2, 3, 3, 4, 4, 5, 5],
                       "the year fetch starts from the refresh's count")
        XCTAssertEqual(cache.cache.funds[a]?.yearFetchedDay, day(13))
        XCTAssertEqual(cache.cache.funds[b]?.price, d("2.0468"))
    }

    func testARefreshStartedDuringAYearFetchWaitsForIt() async throws {
        let ctx = try S.makeContext()
        let acc = try makeAccount(ctx)
        source.delay = .milliseconds(20)
        let (source, cache, keys, now) = (self.source!, self.cache!, self.keys!, self.now)
        var refresh: Task<R.Outcome, Never>?
        source.onRequest = {
            guard refresh == nil else { return }
            refresh = Task { await R.run(in: ctx, keychain: keys, fundPrices: { _ in source }, fundPriceCache: cache, now: now) }
        }

        let yearOutcome = await loadYear()
        let outcome = await refresh?.value

        XCTAssertEqual(yearOutcome, .fetched)
        XCTAssertEqual(outcome?.updated, [acc.id], "\(outcome?.failures ?? [])")
        XCTAssertEqual(source.lookups, [a, b], "the refresh finds the fund the year fetch looked up")
        XCTAssertEqual(source.latests, [a, b], "and doesn't fetch it again the same day")
        XCTAssertEqual(cache.saves.map(\.requestCount), [1, 1, 2, 2, 3, 3, 4, 4])
        XCTAssertEqual(cache.cache.funds[a]?.history.map(\.date), yearOfA.map(\.day))
    }

    // What an expiring background task calls, with a year fetch going, a run waiting for it and
    // another year fetch waiting for both.
    func testCancelReachesEveryQueuedYearFetchAndTheRunWaitingOnThem() async throws {
        let ctx = try S.makeContext()
        _ = try makeAccount(ctx)
        source.delay = .seconds(5)
        let first = Task { await loadYear() }
        while source.lookups.isEmpty { await Task.yield() }
        let refresh = Task { await run(ctx) }
        let second = Task { await loadYear(b) }
        try await Task.sleep(for: .milliseconds(50))

        let cancelled = ContinuousClock.now
        R.cancel()
        let outcome = await refresh.value
        let outcomes = [await first.value, await second.value]

        XCTAssertLessThan(ContinuousClock.now - cancelled, .seconds(2), "nothing waits out a request")
        XCTAssertEqual(outcomes, [.cancelled, .cancelled])
        XCTAssertEqual(source.lookups, [a], "no request after the cancel")
        XCTAssertEqual(source.latests, [])
        XCTAssertEqual(cache.cache.requestCount, 0)
        XCTAssertTrue(outcome.updated.isEmpty)
    }

    // Called with the day before, it runs after a refresh that counted requests for the new day.
    func testAYearFetchThatRunsAfterMidnightKeepsTheNewDaysCount() async throws {
        let ctx = try S.makeContext()
        let acc = try makeAccount(ctx)
        source.delay = .milliseconds(20)
        let (source, cache, keys, a) = (self.source!, self.cache!, self.keys!, self.a)
        let beforeMidnight = day(14).addingTimeInterval(-60)
        var year: Task<R.YearOutcome, Never>?
        source.onRequest = {
            guard year == nil else { return }
            year = Task {
                await R.loadYear(isin: a, keychain: keys, fundPrices: { _ in source }, fundPriceCache: cache, now: beforeMidnight)
            }
        }

        let outcome = await run(ctx, at: day(14).addingTimeInterval(1800))
        let yearOutcome = await year?.value

        XCTAssertEqual(outcome.updated, [acc.id], "\(outcome.failures)")
        XCTAssertEqual(yearOutcome, .fetched)
        XCTAssertEqual(cache.cache.requestDay, day(14), "the day never goes back")
        XCTAssertEqual(cache.cache.requestCount, 5, "the refresh's four and the year's one")
        XCTAssertEqual(cache.cache.yearAttempts[a], day(14))
        XCTAssertEqual(cache.cache.funds[a]?.yearFetchedDay, day(14))
    }

    // Called with the day before, it runs after a year fetch that counted requests for the new day.
    func testARunThatRunsAfterMidnightKeepsTheNewDaysCount() async throws {
        let ctx = try S.makeContext()
        let acc = try makeAccount(ctx)
        source.delay = .milliseconds(20)
        let (source, cache, keys) = (self.source!, self.cache!, self.keys!)
        let beforeMidnight = day(14).addingTimeInterval(-60)
        var refresh: Task<R.Outcome, Never>?
        source.onRequest = {
            guard refresh == nil else { return }
            refresh = Task {
                await R.run(in: ctx, keychain: keys, fundPrices: { _ in source }, fundPriceCache: cache, now: beforeMidnight)
            }
        }

        let yearOutcome = await loadYear(at: day(14).addingTimeInterval(1800))
        let outcome = await refresh?.value

        XCTAssertEqual(yearOutcome, .fetched)
        XCTAssertEqual(outcome?.updated, [acc.id], "\(outcome?.failures ?? [])")
        XCTAssertEqual(source.lookups, [a, b])
        XCTAssertEqual(source.latests, [a, b], "the fund fetched for the new day isn't fetched again")
        XCTAssertEqual(cache.cache.requestDay, day(14), "the day never goes back")
        XCTAssertEqual(cache.cache.requestCount, 4)
        XCTAssertEqual(cache.cache.yearAttempts[a], day(14))
    }

    // Left by a clock set forward and corrected since: only the next day is a run that waited
    // past midnight, so a day further ahead starts again from today.
    func testARequestDayFarAheadIsResetAndItsFundsFetchedAgain() async throws {
        let ctx = try S.makeContext()
        let acc = try makeAccount(ctx)
        let ahead = cal.date(byAdding: .day, value: 30, to: day(13))!
        let cached = [4, 5, 6, 7, 8, 11]
        cache.cache.funds[a] = Entry(name: "Example Fund A", currency: "EUR", price: 7, priceDay: day(11), fetchedDay: ahead,
                                     history: cached.map { .init(date: day($0), priceEur: 7) })
        cache.cache.funds[b] = Entry(name: "Example Fund B", currency: "EUR", price: 2, priceDay: day(11), fetchedDay: ahead,
                                     history: cached.map { .init(date: day($0), priceEur: 2) })
        cache.cache.requestDay = ahead
        cache.cache.requestCount = R.fundRequestsPerDay
        source.series[a] = nil
        source.quotes[a] = FundQuote(isin: a, day: day(12), price: d("7.05"), currency: "EUR")

        let outcome = await run(ctx)

        XCTAssertEqual(outcome.updated, [acc.id], "\(outcome.failures)")
        XCTAssertEqual(source.latests, [a, b])
        XCTAssertEqual(cache.cache.requestDay, day(13))
        XCTAssertEqual(cache.cache.requestCount, 2)
        XCTAssertEqual(cache.cache.funds[a]?.fetchedDay, day(13))
        XCTAssertEqual(cache.cache.funds[a]?.history.map(\.date), (cached + [12]).map { day($0) })
    }

    func testARefreshAfterTheYearKeepsItsDays() async throws {
        let ctx = try S.makeContext()
        _ = try makeAccount(ctx)
        _ = await loadYear()
        source.series[a] = nil
        source.quotes[a] = FundQuote(isin: a, day: day(13), price: d("7.03"), currency: "EUR")
        source.quotes[b] = FundQuote(isin: b, day: day(13), price: d("2.05"), currency: "EUR")

        let outcome = await run(ctx, at: day(14).addingTimeInterval(9 * 3600))

        XCTAssertEqual(outcome.failures, [])
        XCTAssertEqual(source.latests, [a, a, b])
        XCTAssertEqual(cache.cache.funds[a]?.history.map(\.date), yearOfA.map(\.day) + [day(13)])
        XCTAssertEqual(cache.cache.funds[b]?.history.map(\.date), [day(13)], "a fund without its year keeps two weeks")
    }

    func testAFundWithItsYearStillDropsDaysOlderThan400() async throws {
        let ctx = try S.makeContext()
        _ = try makeAccount(ctx)
        let tooOld = cal.date(byAdding: .day, value: -401, to: day(13))!
        let kept = cal.date(byAdding: .day, value: -399, to: day(13))!
        cache.cache.funds[a] = Entry(
            name: "Example Fund A", currency: "EUR", price: d("7.4"), priceDay: day(11), fetchedDay: day(12),
            history: [.init(date: tooOld, priceEur: 7), .init(date: kept, priceEur: 7), .init(date: day(11), priceEur: d("7.4"))],
            yearFetchedDay: cal.date(byAdding: .day, value: -30, to: day(13)))
        source.series[a] = nil
        source.quotes[a] = FundQuote(isin: a, day: day(12), price: d("7.4321"), currency: "EUR")

        _ = await run(ctx)

        XCTAssertEqual(cache.cache.funds[a]?.history.map(\.date), [kept, day(11), day(12)])
    }

    private typealias S = TransferTestSupport
}
