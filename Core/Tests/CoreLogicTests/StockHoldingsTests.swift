import XCTest
import SwiftData
@testable import CoreLogic
@testable import CoreModel
import CoreIntegrations

// Invented tickers, ISINs, names and amounts only: the repository is public.
final class StockHoldingsTests: XCTestCase {
    private typealias S = CoreLogic.Stocks
    private typealias R = CoreLogic.Trading212Reconciliation

    private func d(_ s: String) -> Decimal { Decimal(string: s)! }

    // 10:00 UTC, n days after 1 January 2030.
    private func at(_ n: Int, hours: Int = 0) -> Date {
        var cal = Calendar(identifier: .iso8601)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let base = cal.date(from: DateComponents(year: 2030, month: 1, day: 1, hour: 10))!
        return cal.date(byAdding: .day, value: n, to: base)!.addingTimeInterval(Double(hours) * 3600)
    }

    private let isinA = "ZZ0000000A00", isinB = "ZZ0000000B09", isinC = "ZZ0000000C08"

    private func event(_ kind: BrokerEventKind, _ n: Int, key: String? = nil, units: String? = nil,
                       _ amount: String, _ currency: String = "EUR", eur: String? = nil,
                       counter: String? = nil, counterCurrency: String? = nil,
                       withholding: String? = nil, id: String) -> S.Event {
        let names = ["ZZA": "Example A", "ZZB": "Example B", "ZZC": "Example C"]
        let isins = ["ZZA": isinA, "ZZB": isinB, "ZZC": isinC]
        return S.Event(kind: kind, occurredAt: at(n), instrumentKey: key, ticker: key, isin: key.flatMap { isins[$0] },
                       name: key.flatMap { names[$0] }, units: units.map(d), amount: d(amount), currency: currency,
                       amountEur: eur.map(d), counterAmount: counter.map(d), counterCurrency: counterCurrency,
                       withholdingTax: withholding.map(d), withholdingCurrency: withholding == nil ? nil : "USD",
                       importKey: "test:v1:\(id)")
    }

    // Worked through by hand: ZZA 10 at 300.00, 4 sold for 150.00 (cost 120.00, realised 30.00), 6
    // left at 180.00. ZZB 4 at 200.00, split 4 → 8. ZZC 5 at 100.00, sold out for 130.00 (realised
    // 30.00). Dividends 1.20 (ZZB) and 0.80 (ZZC), interest 0.33, a fee of 0.06. EUR wallet 682.27.
    private func history() -> [S.Event] {
        [
            event(.deposit, 0, "1000.00", id: "D1"),
            event(.buy, 1, key: "ZZA", units: "10", "-300.00", id: "B1"),
            event(.buy, 2, key: "ZZB", units: "4", "-200.00", id: "B2"),
            event(.buy, 3, key: "ZZC", units: "5", "-100.00", id: "B3"),
            event(.dividend, 4, key: "ZZB", "1.20", withholding: "0.21", id: "V1"),
            event(.dividend, 4, key: "ZZC", "0.80", id: "V2"),
            event(.sell, 5, key: "ZZC", units: "5", "130.00", id: "S1"),
            event(.splitClose, 6, key: "ZZB", units: "4", "0", id: "P1"),
            event(.splitOpen, 6, key: "ZZB", units: "8", "0", id: "P2"),
            event(.sell, 7, key: "ZZA", units: "4", "150.00", id: "S2"),
            event(.interest, 8, "0.33", id: "I1"),
            event(.fee, 8, key: "ZZB", "-0.06", id: "F1"),
        ]
    }

    private func reading(_ takenAt: Date, a: String, b: String, bUnits: String = "8",
                         extra: [CoreLogic.T212Reading.Position] = []) -> CoreLogic.T212Reading {
        let positions: [CoreLogic.T212Reading.Position] = [
            .init(apiTicker: "ZZA_EQ", isin: isinA, name: "Example A", currency: "EUR", quantity: 6,
                  averagePricePaid: nil, currentPrice: nil, currentValueEur: d(a), totalCostEur: nil),
            .init(apiTicker: "ZZB_US_EQ", isin: isinB, name: "Example B", currency: "USD", quantity: d(bUnits),
                  averagePricePaid: nil, currentPrice: nil, currentValueEur: d(b), totalCostEur: nil),
        ] + extra
        let value = positions.reduce(Decimal(0)) { $0 + CoreLogic.Funds.cents($1.currentValueEur) }
        return CoreLogic.T212Reading(takenAt: takenAt, summary: .init(total: value + d("682.27"), cash: d("682.27"), invested: nil),
                                     positions: positions)
    }

    // The previous day's evening, and the latest: ZZA 195.555 rounds to 195.56.
    private var earlier: CoreLogic.T212Reading { reading(at(9, hours: 11), a: "190.004", b: "210.0049") }
    private var latest: CoreLogic.T212Reading { reading(at(10), a: "195.555", b: "205.10") }

    private func holdings(
        _ events: [S.Event]? = nil, readings: [CoreLogic.T212Reading]? = nil, valuation: R.Valuation? = nil,
        pnl: String? = "82.93", costBasis: String? = "1000.00"
    ) -> S.Holdings {
        S.holdings(events: events ?? history(), readings: readings ?? [earlier, latest], valuation: valuation,
                   pnlEur: pnl.map(d), costBasisEur: costBasis.map(d), rates: [:], missingScopes: ["history:orders"])
    }

    // MARK: - The account's rows

    func test_rowsAreValuedFromTheLatestReading_inTheCentsTheBreakdownSums() throws {
        let h = holdings()
        XCTAssertNil(h.problem)
        XCTAssertEqual(h.readingAt, at(10))
        XCTAssertEqual(h.asOf, at(10))
        XCTAssertEqual(h.held.map(\.id), ["ZZA", "ZZB"])
        XCTAssertEqual(h.held.map(\.label), ["Example A", "Example B"])
        XCTAssertEqual(h.held.map(\.valueEur), [d("195.56"), d("205.10")])
        XCTAssertEqual(h.held.map(\.unrealisedEur), [d("15.56"), d("5.10")])
        XCTAssertEqual(h.held.map(\.priceCurrency), ["EUR", "USD"])
        XCTAssertEqual(h.held.map(\.readingIsin), [isinA, isinB])
        XCTAssertEqual(h.sold.map(\.id), ["ZZC"])
        XCTAssertEqual(h.sold.map(\.position.realisedEur), [d("30.00")])
        XCTAssertEqual(h.sold.map(\.position.dividendsEur), [d("0.80")])
        XCTAssertEqual(h.cashEur, d("682.27"))
        XCTAssertEqual(h.missingScopes, ["history:orders"])

        let b = try XCTUnwrap(h.breakdown)
        XCTAssertEqual(b.mode, .reading)
        XCTAssertTrue(b.addsUp)
        XCTAssertEqual(b.pnlEur, d("82.93"))
        // What the rows show adds up to the breakdown's lines exactly.
        XCTAssertEqual(h.held.compactMap(\.unrealisedEur).reduce(0, +), b.unrealisedEur)
        XCTAssertEqual(h.realisedEur, b.realisedEur)
        XCTAssertEqual(h.realisedEur, d("60.00"))
    }

    func test_theChangeIsSinceAnEarlierDaysReading_onlyWhenTheUnitsDidntMove() {
        let sameDay = reading(at(10, hours: -2), a: "999.00", b: "999.00")
        let moved = reading(at(9, hours: 11), a: "190.004", b: "180.00", bUnits: "7.5")
        let h = holdings(readings: [moved, sameDay, latest])
        XCTAssertEqual(h.held.first { $0.id == "ZZA" }?.change, .init(since: at(9, hours: 11), amountEur: d("5.56")),
                       "against the reading of the day before, not one earlier the same day")
        XCTAssertNil(h.held.first { $0.id == "ZZB" }?.change, "ZZB's units moved")

        XCTAssertEqual(holdings().held.map(\.change?.amountEur), [d("5.56"), d("-4.90")])
        XCTAssertEqual(holdings(readings: [latest]).held.map(\.change), [nil, nil], "no earlier reading")
    }

    func test_withoutAReading_rowsCarryNoValue_andTheBreakdownIsTheAccounts() throws {
        let h = holdings(readings: [], valuation: .init(asOf: at(10), marketValueEur: d("1082.93"), cashValueEur: d("682.27")))
        XCTAssertNil(h.readingAt)
        XCTAssertEqual(h.asOf, at(10))
        XCTAssertEqual(h.held.map(\.id), ["ZZA", "ZZB"])
        XCTAssertEqual(h.held.map(\.valueEur), [nil, nil])
        XCTAssertEqual(h.held.map(\.change), [nil, nil])
        XCTAssertEqual(h.cashEur, d("682.27"))
        let b = try XCTUnwrap(h.breakdown)
        XCTAssertEqual(b.mode, .account)
        XCTAssertTrue(b.addsUp)
    }

    func test_anIncompleteHistory_isAProblem_withNoRows() {
        let h = holdings(history() + [event(.sell, 8, key: "ZZA", units: "7", "200.00", id: "S9")])
        XCTAssertEqual(h.held, [])
        XCTAssertEqual(h.sold, [])
        XCTAssertNil(h.breakdown)
        XCTAssertTrue(h.problem?.contains("History incomplete for ZZA") == true, h.problem ?? "")
    }

    func test_withoutACostBasis_theRowsStay_andTheBreakdownSaysWhy() {
        let h = holdings(pnl: nil, costBasis: nil)
        XCTAssertEqual(h.held.map(\.valueEur), [d("195.56"), d("205.10")])
        XCTAssertNil(h.breakdown)
        XCTAssertTrue(h.problem?.contains("cost-basis opening") == true, h.problem ?? "")
    }

    func test_aDollarWalletWithoutARate_isAProblemForTheBreakdownOnly() {
        let usd = event(.conversion, 8, "-100.00", counter: "108.00", counterCurrency: "USD", id: "C1")
        let h = holdings(history() + [usd])
        XCTAssertEqual(h.held.count, 2)
        XCTAssertNil(h.breakdown)
        XCTAssertTrue(h.problem?.contains("USD") == true, h.problem ?? "")
    }

    // Counted among the held, so the rows' unrealised still adds up to the breakdown's.
    func test_aStockOnlyTheReadingLists_isHeld() throws {
        let unknown = CoreLogic.T212Reading.Position(
            apiTicker: "ZZD_EQ", isin: "ZZ0000000D07", name: "Example D", currency: "EUR", quantity: 1,
            averagePricePaid: nil, currentPrice: nil, currentValueEur: d("50.00"), totalCostEur: nil)
        let h = holdings(readings: [reading(at(10), a: "195.555", b: "205.10", extra: [unknown])], pnl: "132.93")
        XCTAssertEqual(h.held.map(\.id), ["ZZA", "ZZB", "ZZD_EQ"])
        XCTAssertEqual(h.held.last?.unrealisedEur, d("50.00"))
        let b = try XCTUnwrap(h.breakdown)
        XCTAssertEqual(h.held.compactMap(\.unrealisedEur).reduce(0, +), b.unrealisedEur)
        XCTAssertEqual(b.failing, [.units])
    }

    // MARK: - One stock

    func test_aHeldStocksDetail_matchesItsRow_andListsItsTradesNewestFirst_aSplitAsOneRow() throws {
        let row = try XCTUnwrap(holdings().held.first { $0.id == "ZZB" })
        let detail = try XCTUnwrap(try S.detail(
            instrumentKey: "ZZB", events: history(), readings: [earlier, latest], valuation: nil,
            prices: CoreLogic.FundPriceCache(), now: at(11)))
        XCTAssertEqual(detail.holding, row)
        XCTAssertEqual(detail.readingAt, at(10))
        XCTAssertEqual(detail.trades.map(\.kind), [.split, .buy])
        XCTAssertEqual(detail.trades.first?.unitsBefore, 4)
        XCTAssertEqual(detail.trades.first?.units, 8)
        XCTAssertEqual(detail.trades.last?.amountEur, d("-200.00"))
        XCTAssertEqual(detail.trades.map(\.realisedEur), [nil, nil])
        XCTAssertEqual(detail.dividends.map(\.amountEur), [d("1.20")])
        XCTAssertEqual(detail.withheld, ["USD": d("0.21")])
        XCTAssertEqual(detail.totalReturnEur, d("6.30"))        // 5.10 unrealised + 1.20 dividends

        let a = try XCTUnwrap(try S.detail(
            instrumentKey: "ZZA", events: history(), readings: [earlier, latest], valuation: nil,
            prices: CoreLogic.FundPriceCache(), now: at(11)))
        XCTAssertEqual(a.trades.map(\.kind), [.sell, .buy])
        XCTAssertEqual(a.trades.map(\.realisedEur), [d("30.00"), nil])
        XCTAssertEqual(a.totalReturnEur, d("45.56"))
        // Valued from the two readings, which hold the day's units.
        XCTAssertEqual(a.series.map(\.valueEur), [d("190.00"), d("195.56")])
        XCTAssertEqual(a.series.map(\.costEur), [d("180.00"), d("180.00")])
    }

    func test_aSoldStocksDetail_hasItsRealisedAndDividends_andAsksForNoYear() throws {
        let c = try XCTUnwrap(try S.detail(
            instrumentKey: "ZZC", events: history(), readings: [earlier, latest], valuation: nil,
            prices: CoreLogic.FundPriceCache(), now: at(11)))
        XCTAssertFalse(c.holding.position.isHeld)
        XCTAssertEqual(c.holding.valueEur, 0)
        XCTAssertEqual(c.totalReturnEur, d("30.80"))
        XCTAssertFalse(c.wantsYear)
        XCTAssertEqual(c.series, [])
        XCTAssertNil(try S.detail(instrumentKey: "ZZX", events: history(), readings: [latest], valuation: nil,
                                  prices: CoreLogic.FundPriceCache(), now: at(11)))
    }

    func test_tradesAfterTheReading_areListed_butNotCounted() throws {
        let later = event(.buy, 11, key: "ZZA", units: "1", "-33.00", id: "B9")
        let a = try XCTUnwrap(try S.detail(
            instrumentKey: "ZZA", events: history() + [later], readings: [latest], valuation: nil,
            prices: CoreLogic.FundPriceCache(), now: at(12)))
        XCTAssertEqual(a.trades.map(\.afterAsOf), [true, false, false])
        XCTAssertEqual(a.holding.position.units, 6)
        XCTAssertEqual(a.holding.unrealisedEur, d("15.56"))
    }

    // The rows count up to the reading and the chart runs to now, so a gap after the reading costs
    // the chart only: the stock's figures are its row's, and the chart says why it's missing.
    func test_anIncompleteHistoryAfterTheReading_leavesTheFigures_andNamesWhyThereIsNoChart() throws {
        let oversold = event(.sell, 11, key: "ZZA", units: "7", "250.00", id: "S9")
        let row = try XCTUnwrap(holdings(history() + [oversold], readings: [earlier, latest]).held.first { $0.id == "ZZA" })
        let a = try XCTUnwrap(try S.detail(
            instrumentKey: "ZZA", events: history() + [oversold], readings: [earlier, latest], valuation: nil,
            prices: CoreLogic.FundPriceCache(), now: at(12)))
        XCTAssertEqual(a.holding, row)
        XCTAssertEqual(a.series, [])
        XCTAssertTrue(a.seriesProblem?.contains("History incomplete for ZZA") == true, a.seriesProblem ?? "")
        XCTAssertEqual(a.trades.first?.afterAsOf, true)
        XCTAssertNil(a.trades.first?.realisedEur, "a sale of more than is held realises nothing")
        XCTAssertEqual(a.trades.dropFirst().first?.realisedEur, d("30.00"))
        XCTAssertNil(try XCTUnwrap(try S.detail(
            instrumentKey: "ZZA", events: history(), readings: [earlier, latest], valuation: nil,
            prices: CoreLogic.FundPriceCache(), now: at(12))).seriesProblem)
    }

    // Before the readings, a day takes its value from the stock's euro price.
    func test_theSeriesTakesThePricesBeforeTheReadings() throws {
        var cache = CoreLogic.FundPriceCache()
        cache.stocks[isinA] = .init(symbol: "ZZA.XETRA", currency: "EUR", closes: [
            DailyClose(day: CoreLogic.Funds.dayStart(at(7)), close: d("31.00")),
            DailyClose(day: CoreLogic.Funds.dayStart(at(8)), close: d("31.50")),
        ], yearFetchedDay: CoreLogic.Funds.dayStart(at(10)))
        let a = try XCTUnwrap(try S.detail(
            instrumentKey: "ZZA", events: history(), readings: [earlier, latest], valuation: nil, prices: cache, now: at(11)))
        XCTAssertEqual(a.series.map(\.valueEur), [d("186.00"), d("189.00"), d("190.00"), d("195.56")])
        XCTAssertFalse(a.wantsYear)
    }

    func test_aHeldStockWantsItsYear_untilItHasItAndTheRatesItNeeds() throws {
        func wants(_ key: String, _ cache: CoreLogic.FundPriceCache) throws -> Bool {
            try XCTUnwrap(try S.detail(instrumentKey: key, events: history(), readings: [latest], valuation: nil,
                                       prices: cache, now: at(11))).wantsYear
        }
        var cache = CoreLogic.FundPriceCache()
        XCTAssertTrue(try wants("ZZA", cache))
        XCTAssertTrue(try wants("ZZB", cache))
        cache.stocks[isinA] = .init(symbol: "ZZA.XETRA", currency: "EUR", yearFetchedDay: CoreLogic.Funds.dayStart(at(10)))
        cache.stocks[isinB] = .init(symbol: "ZZB.US", currency: "USD", yearFetchedDay: CoreLogic.Funds.dayStart(at(10)))
        XCTAssertFalse(try wants("ZZA", cache), "euros need no rates")
        XCTAssertTrue(try wants("ZZB", cache), "dollars need their rates")
        cache.forex["USD"] = .init(rates: [], fetchedDay: CoreLogic.Funds.dayStart(at(10)))
        XCTAssertFalse(try wants("ZZB", cache))
        // Without a reading there is no currency to look the listing up in.
        XCTAssertFalse(try XCTUnwrap(try S.detail(
            instrumentKey: "ZZA", events: history(), readings: [], valuation: nil,
            prices: CoreLogic.FundPriceCache(), now: at(11))).wantsYear)
    }

    func test_wantsStockYear_followsTheYearFetchsOwnRule() {
        typealias IR = CoreLogic.InvestmentRefresh
        var cache = CoreLogic.FundPriceCache()
        XCTAssertFalse(IR.wantsStockYear(isin: isinB, currency: "USD", held: false, cache: cache, now: at(10)))
        XCTAssertTrue(IR.wantsStockYear(isin: isinB, currency: "USD", held: true, cache: cache, now: at(10)))
        cache.stocks[isinB] = .init(symbol: "ZZB.US", currency: "USD", yearFetchedDay: CoreLogic.Funds.dayStart(at(10)))
        cache.forex["USD"] = .init(rates: [], fetchedDay: CoreLogic.Funds.dayStart(at(1)))
        XCTAssertTrue(IR.wantsStockYear(isin: isinB, currency: "USD", held: true, cache: cache, now: at(10)),
                      "rates fetched more than a week before the year")
        cache.forex["USD"] = .init(rates: [], fetchedDay: CoreLogic.Funds.dayStart(at(4)))
        XCTAssertFalse(IR.wantsStockYear(isin: isinB, currency: "USD", held: true, cache: cache, now: at(10)))
        XCTAssertTrue(IR.wantsStockYear(isin: isinB, currency: "GBX", held: true, cache: cache, now: at(10)),
                      "pence take the pound's rates")
    }
}

// The account's page reads its holdings from its saved events and latest Trading 212 valuation.
@MainActor
final class StockHoldingsAccountTests: XCTestCase {
    private typealias S = CoreLogic.Stocks

    private func d(_ s: String) -> Decimal { Decimal(string: s)! }
    private let t0 = Date(timeIntervalSince1970: 1_900_000_000)

    private func account(_ ctx: ModelContext, source: String?) -> Account {
        let account = Account(externalId: UUID().uuidString, type: .broker, institution: "Example", name: "Example Broker",
                              currency: "EUR", costBasisOpeningEur: 0, liveValueSource: source)
        ctx.insert(account)
        return account
    }

    private func save(_ ctx: ModelContext, _ account: Account, _ kind: String, _ key: String, at offset: Double,
                      amount: String, units: String? = nil) {
        ctx.insert(BrokerEvent(
            id: CoreLogic.BrokerEvents.recordId(accountId: account.id, importKey: key), account: account, kind: kind,
            occurredAt: t0.addingTimeInterval(offset), instrumentKey: units == nil ? nil : "ZZA", ticker: units == nil ? nil : "ZZA",
            isin: units == nil ? nil : "ZZ0000000A00", name: units == nil ? nil : "Example A", units: units.map(d),
            amount: d(amount), currency: "EUR", source: "statement", importKey: key))
    }

    func test_anAccountValuedFromTrading212_takesItsLatestTrading212Valuation() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = account(ctx, source: "t212")
        save(ctx, account, "deposit", "test:v1:D1", at: 0, amount: "100.00")
        save(ctx, account, "buy", "test:v1:B1", at: 60, amount: "-60.00", units: "2")
        ctx.insert(PortfolioValuation(account: account, asOf: t0.addingTimeInterval(120), marketValueEur: d("105.00"),
                                      cashValueEur: d("40.00"), notes: "auto: t212"))
        // Typed in later: not Trading 212's.
        ctx.insert(PortfolioValuation(account: account, asOf: t0.addingTimeInterval(180), marketValueEur: d("999.00"),
                                      cashValueEur: d("1.00")))
        try ctx.save()

        let h = try XCTUnwrap(S.holdings(for: account, cache: CoreLogic.Trading212Cache(), pnlEur: d("5.00"),
                                         costBasisEur: d("100.00"), in: ctx))
        XCTAssertEqual(h.asOf, t0.addingTimeInterval(120))
        XCTAssertEqual(h.cashEur, d("40.00"))
        XCTAssertEqual(h.held.map(\.id), ["ZZA"])
        XCTAssertEqual(h.breakdown?.unrealisedEur, d("5.00"))
        XCTAssertEqual(h.breakdown?.addsUp, true)
    }

    func test_otherAccounts_andOnesWithoutEvents_haveNoHoldings() throws {
        let ctx = try TransferTestSupport.makeContext()
        let funds = account(ctx, source: "funds")
        save(ctx, funds, "deposit", "test:v1:D1", at: 0, amount: "100.00")
        let empty = account(ctx, source: "t212")
        try ctx.save()
        XCTAssertNil(S.holdings(for: funds, cache: nil, pnlEur: 0, costBasisEur: 0, in: ctx))
        XCTAssertNil(S.holdings(for: empty, cache: nil, pnlEur: 0, costBasisEur: 0, in: ctx))
    }

    func test_anEventFromANewerBuild_isAProblem() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = account(ctx, source: "t212")
        save(ctx, account, "spinOff", "test:v1:X1", at: 0, amount: "0")
        try ctx.save()
        let h = try XCTUnwrap(S.holdings(for: account, cache: nil, pnlEur: 0, costBasisEur: 0, in: ctx))
        XCTAssertEqual(h.held, [])
        XCTAssertNotNil(h.problem)
    }
}
