import XCTest
@testable import CoreLogic
import CoreModel
import CoreIntegrations

// Invented tickers, ISINs and amounts only: the repository is public.
final class StocksTests: XCTestCase {
    private typealias S = CoreLogic.Stocks

    private func d(_ s: String) -> Decimal { Decimal(string: s)! }

    // n days after 1 March 2030 at 14:30 UTC, plus some seconds.
    private func at(_ n: Int, _ seconds: Int = 0) -> Date {
        var cal = Calendar(identifier: .iso8601)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let base = cal.date(from: DateComponents(year: 2030, month: 3, day: 1, hour: 14, minute: 30))!
        return cal.date(byAdding: .day, value: n, to: base)!.addingTimeInterval(Double(seconds))
    }

    private func dayStart(_ n: Int) -> Date {
        var cal = Calendar(identifier: .iso8601)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal.startOfDay(for: at(n))
    }

    private var serial = 0
    private func key(_ prefix: String) -> String {
        serial += 1
        return "test:\(prefix):\(serial)"
    }

    private func trade(_ kind: BrokerEventKind, _ ticker: String, _ when: Date, _ units: String, _ eur: String,
                       isin: String? = nil) -> S.Event {
        S.Event(kind: kind, occurredAt: when, instrumentKey: ticker, ticker: ticker, isin: isin, units: d(units),
                amount: d(eur), currency: "EUR", importKey: key(kind.rawValue))
    }

    private func buy(_ ticker: String, _ n: Int, _ units: String, _ eur: String, isin: String? = nil) -> S.Event {
        trade(.buy, ticker, at(n), units, "-" + eur, isin: isin)
    }

    private func sell(_ ticker: String, _ n: Int, _ units: String, _ eur: String) -> S.Event {
        trade(.sell, ticker, at(n), units, eur)
    }

    private func split(_ ticker: String, _ when: Date, close: String, open: String) -> [S.Event] {
        [trade(.splitClose, ticker, when, close, "0"), trade(.splitOpen, ticker, when, open, "0")]
    }

    // MARK: - FIFO

    func test_partialLotsCostInCents_andAFullExitLeavesExactlyNothing() throws {
        let ledger = try S.ledger([
            buy("ZZA", 0, "3", "100.00"),
            buy("ZZA", 1, "2", "70.00"),
            sell("ZZA", 2, "1", "40.00"),
        ])
        let open = try XCTUnwrap(ledger.position("ZZA"))
        // A third of a 100.00 lot is 33.33, and the lot keeps the other 66.67.
        XCTAssertEqual(open.lots, [S.Lot(units: 2, costEur: d("66.67"), acquiredAt: at(0)),
                                   S.Lot(units: 2, costEur: d("70.00"), acquiredAt: at(1))])
        XCTAssertEqual(ledger.sales.map(\.costEur), [d("33.33")])
        XCTAssertEqual(open.realisedEur, d("6.67"))

        let closed = try S.ledger([
            buy("ZZA", 0, "3", "100.00"),
            buy("ZZA", 1, "2", "70.00"),
            sell("ZZA", 2, "1", "40.00"),
            sell("ZZA", 3, "4", "150.00"),
        ])
        let gone = try XCTUnwrap(closed.position("ZZA"))
        XCTAssertEqual(gone.units, 0)
        XCTAssertEqual(gone.costEur, 0)
        XCTAssertEqual(gone.lots, [])
        XCTAssertEqual(closed.sales.map(\.realisedEur), [d("6.67"), d("13.33")])
        XCTAssertEqual(gone.realisedEur, d("20.00"))
        XCTAssertFalse(gone.isHeld)
    }

    func test_sellingMoreThanIsHeld_isAnError() {
        let events = [buy("ZZA", 0, "2", "50.00"), sell("ZZA", 1, "2.0000000001", "60.00")]
        XCTAssertThrowsError(try S.ledger(events)) { error in
            XCTAssertEqual(error as? S.LedgerError,
                           .oversold(instrumentKey: "ZZA", at: at(1), units: d("2.0000000001"), held: 2))
            XCTAssertTrue("\(error)".contains("History incomplete for ZZA"), "\(error)")
        }
    }

    // A reverse split re-unitises every lot in proportion, at the same cost and date, and the
    // last lot takes what rounding leaves so the total is the open row's units exactly.
    func test_aReverseSplit_reunitisesEveryLot_thenAPartialSaleAndAFullExit() throws {
        let splitAt = at(5)
        let held = [buy("ZZA", 0, "10", "100.00"), buy("ZZA", 1, "7", "80.00"), buy("ZZA", 2, "3.5", "45.00")]
            + split("ZZA", splitAt, close: "20.5", open: "6.8333333333")

        let afterSplit = try XCTUnwrap(try S.ledger(held).position("ZZA"))
        XCTAssertEqual(afterSplit.lots, [
            S.Lot(units: d("3.3333333333"), costEur: d("100.00"), acquiredAt: at(0)),
            S.Lot(units: d("2.3333333333"), costEur: d("80.00"), acquiredAt: at(1)),
            S.Lot(units: d("1.1666666667"), costEur: d("45.00"), acquiredAt: at(2)),
        ])
        XCTAssertEqual(afterSplit.units, d("6.8333333333"))
        XCTAssertEqual(afterSplit.costEur, d("225.00"))

        // 4 units: all of the first lot, and 0.6666666667 of the second at cents(80 × 0.6666666667 / 2.3333333333).
        let partial = try S.ledger(held + [sell("ZZA", 10, "4", "250.00")])
        let left = try XCTUnwrap(partial.position("ZZA"))
        XCTAssertEqual(partial.sales.map(\.costEur), [d("122.86")])
        XCTAssertEqual(partial.sales.map(\.realisedEur), [d("127.14")])
        XCTAssertEqual(left.lots, [
            S.Lot(units: d("1.6666666666"), costEur: d("57.14"), acquiredAt: at(1)),
            S.Lot(units: d("1.1666666667"), costEur: d("45.00"), acquiredAt: at(2)),
        ])

        let exit = try S.ledger(held + [sell("ZZA", 10, "4", "250.00"), sell("ZZA", 20, "2.8333333333", "200.00")])
        let gone = try XCTUnwrap(exit.position("ZZA"))
        XCTAssertEqual(gone.units, 0)
        XCTAssertEqual(gone.costEur, 0)
        XCTAssertEqual(exit.sales.map(\.realisedEur), [d("127.14"), d("97.86")])
        XCTAssertEqual(gone.realisedEur, d("225.00"))
    }

    func test_splitRows_mustComeInPairs_andCloseExactlyWhatIsHeld() {
        let held = buy("ZZA", 0, "10", "100.00")
        let pair = split("ZZA", at(3), close: "10", open: "20")
        XCTAssertThrowsError(try S.ledger([held, pair[0]])) { error in
            XCTAssertEqual(error as? S.LedgerError, .unpairedSplit(instrumentKey: "ZZA", at: at(3)))
        }
        XCTAssertThrowsError(try S.ledger([held, pair[1]])) { error in
            XCTAssertEqual(error as? S.LedgerError, .unpairedSplit(instrumentKey: "ZZA", at: at(3)))
        }
        // Legs at different instants don't pair.
        let apart = [trade(.splitClose, "ZZA", at(3), "10", "0"), trade(.splitOpen, "ZZA", at(3, 1), "20", "0")]
        XCTAssertThrowsError(try S.ledger([held] + apart))
        XCTAssertThrowsError(try S.ledger([held] + split("ZZA", at(3), close: "9.9999999999", open: "20"))) { error in
            XCTAssertEqual(error as? S.LedgerError, .splitDoesNotMatchHolding(
                instrumentKey: "ZZA", at: at(3), closeUnits: d("9.9999999999"), held: 10))
        }
    }

    // Given in the worst order: the sale needs both the split and the buy before it.
    func test_withinOneInstant_theSplitComesFirst_thenBuys_thenSales() throws {
        let t = at(4)
        let events = [trade(.sell, "ZZA", t, "22", "300.00")] + [trade(.buy, "ZZA", t, "5", "-60.00")]
            + split("ZZA", t, close: "10", open: "20").reversed() + [buy("ZZA", 0, "10", "100.00")]
        let position = try XCTUnwrap(try S.ledger(events).position("ZZA"))
        XCTAssertEqual(position.units, 3)
        // The split halves each unit's cost: 20 at 100.00, then 5 at 60.00; 22 sold takes the
        // first lot and 2 of the second.
        XCTAssertEqual(position.costEur, d("36.00"))
    }

    func test_anISINChangeUnderOneTicker_staysOnePosition() throws {
        let ledger = try S.ledger([
            buy("ZZA", 0, "4", "40.00", isin: "ZZ0000000A00"),
            buy("ZZA", 9, "1", "12.00", isin: "ZZ0000000A18"),
            sell("ZZA", 10, "2", "25.00"),
        ])
        XCTAssertEqual(ledger.positions.map(\.instrumentKey), ["ZZA"])
        let position = try XCTUnwrap(ledger.position("ZZA"))
        XCTAssertEqual(position.units, 3)
        XCTAssertEqual(position.isin, "ZZ0000000A18")
        XCTAssertEqual(position.realisedEur, d("5.00"))
    }

    // A conversion takes `from` out of its source wallet and puts the net received (to + fee)
    // in the target; an ADR fee comes out of the euro wallet even for a dollar stock.
    func test_walletsFollowConversionsBothWays_andAnADRFeeComesFromEuros() throws {
        let events = [
            S.Event(kind: .deposit, occurredAt: at(0), amount: 500, currency: "EUR", importKey: key("deposit")),
            S.Event(kind: .conversion, occurredAt: at(1), amount: -200, currency: "EUR",
                    counterAmount: d("215.68"), counterCurrency: "USD", fee: d("-0.32"), feeCurrency: "USD",
                    feeEur: d("-0.30"), importKey: key("conversion")),
            S.Event(kind: .buy, occurredAt: at(2), instrumentKey: "ZZB", units: 3, amount: -150, currency: "USD",
                    amountEur: d("-136.36"), importKey: key("buy")),
            S.Event(kind: .conversion, occurredAt: at(3), amount: -60, currency: "USD", amountEur: d("-54.55"),
                    counterAmount: d("54.90"), counterCurrency: "EUR", fee: d("-0.10"), feeCurrency: "EUR",
                    feeEur: d("-0.10"), importKey: key("conversion")),
            S.Event(kind: .fee, occurredAt: at(4), instrumentKey: "ZZB", amount: d("-0.05"), currency: "EUR",
                    importKey: key("fee")),
        ]
        let ledger = try S.ledger(events)
        XCTAssertEqual(ledger.wallets, ["EUR": d("354.85"), "USD": d("5.68")])
        XCTAssertEqual(ledger.position("ZZB")?.costEur, d("136.36"))
    }

    func test_eventsAfterTheCutOff_dontCount() throws {
        let events = [buy("ZZA", 0, "2", "20.00"), buy("ZZA", 5, "3", "36.00")]
        XCTAssertEqual(try S.ledger(events, through: at(5, -1)).position("ZZA")?.units, 2)
        XCTAssertEqual(try S.ledger(events, through: at(5)).position("ZZA")?.units, 5)
    }

    func test_aTradeWithoutAnInstrumentOrUnits_isRefused() {
        let noKey = S.Event(kind: .buy, occurredAt: at(0), units: 1, amount: -10, currency: "EUR", importKey: "test:a")
        let noUnits = S.Event(kind: .sell, occurredAt: at(0), instrumentKey: "ZZA", amount: 10, currency: "EUR",
                              importKey: "test:b")
        let halfConversion = S.Event(kind: .conversion, occurredAt: at(0), amount: -10, currency: "EUR", importKey: "test:c")
        for event in [noKey, noUnits, halfConversion] {
            XCTAssertThrowsError(try S.ledger([event])) { error in
                XCTAssertEqual(error as? S.LedgerError, .incompleteEvent(importKey: event.importKey))
            }
        }
    }

    // An API instrument takes the key of an event with its raw ticker, else of the stock whose
    // latest ISIN it carries, else its own ticker.
    func test_anAPIInstrument_findsItsKeyByTickerThenLatestISIN() {
        let events = [
            buy("ZZA", 0, "1", "10.00", isin: "ZZ0000000A00"),
            buy("ZZA", 5, "1", "10.00", isin: "ZZ0000000A18"),
            S.Event(kind: .buy, occurredAt: at(6), instrumentKey: "ZZB", ticker: "ZZB_US_EQ", isin: "ZZ0000000B09",
                    units: 1, amount: -10, currency: "EUR", importKey: key("buy")),
        ]
        XCTAssertEqual(S.instrumentKey(apiTicker: "ZZB_US_EQ", isin: "ZZ0000000B99", in: events), "ZZB")
        XCTAssertEqual(S.instrumentKey(apiTicker: "ZZA_EQ", isin: "ZZ0000000A18", in: events), "ZZA")
        // An ISIN the stock no longer carries isn't its latest.
        XCTAssertEqual(S.instrumentKey(apiTicker: "ZZA_EQ", isin: "ZZ0000000A00", in: events), "ZZA_EQ")
        XCTAssertEqual(S.instrumentKey(apiTicker: "ZZC_EQ", isin: nil, in: events), "ZZC_EQ")
    }

    // MARK: - Series

    private func reading(_ n: Int, _ positions: [(ticker: String, isin: String, quantity: String, value: String)]) -> CoreLogic.T212Reading {
        CoreLogic.T212Reading(
            takenAt: at(n, 3600), summary: .init(total: 0, cash: 0, invested: nil),
            positions: positions.map {
                .init(apiTicker: $0.ticker, isin: $0.isin, name: nil, currency: "EUR", quantity: d($0.quantity),
                      averagePricePaid: nil, currentPrice: nil, currentValueEur: d($0.value), totalCostEur: nil)
            })
    }

    func test_series_keepsUnitsCostAndValueContinuousAcrossASplitDay() throws {
        let events = [buy("ZZA", 0, "30", "300.00", isin: "ZZ0000000A00")]
            + split("ZZA", at(2, -3600), close: "30", open: "3")
        let readings = [
            reading(0, [("ZZA_EQ", "ZZ0000000A00", "30", "310.004")]),
            reading(1, [("ZZA_EQ", "ZZ0000000A00", "30", "320.00")]),
            reading(2, [("ZZA_EQ", "ZZ0000000A00", "3", "318.00")]),
            reading(3, [("ZZA_EQ", "ZZ0000000A00", "3", "330.00")]),
        ]
        let series = try S.series(instrumentKey: "ZZA", events: events, readings: readings, through: at(3))
        XCTAssertEqual(series.map(\.date), (0...3).map(dayStart))
        XCTAssertEqual(series.map(\.units), [30, 30, 3, 3])
        XCTAssertEqual(series.map(\.costEur), [300, 300, 300, 300])
        XCTAssertEqual(series.map(\.valueEur), [d("310.00"), d("320.00"), d("318.00"), d("330.00")])
    }

    // A reading's own value wins over a price; a reading whose quantity isn't the day's units
    // (a trade after it) falls back to the price. Starts at the later of the first trade and the
    // first value, and leaves out days with nothing held.
    func test_series_prefersTheReading_andStartsWithTheFirstValue() throws {
        let events = [buy("ZZA", 1, "2", "20.00", isin: "ZZ0000000A00"), buy("ZZA", 3, "1", "11.00"),
                      sell("ZZA", 5, "3", "36.00")]
        let readings = [reading(2, [("ZZA_EQ", "ZZ0000000A00", "2", "23.40")]),
                        reading(3, [("ZZA_EQ", "ZZ0000000A00", "2", "24.00")])]
        let prices = [2, 3, 4, 5].map { CoreLogic.Funds.PricePoint(date: dayStart($0), priceEur: d("11.50")) }
        let series = try S.series(instrumentKey: "ZZA", events: events, readings: readings, prices: prices, through: at(6))
        XCTAssertEqual(series.map(\.date), [2, 3, 4].map(dayStart))
        XCTAssertEqual(series.map(\.units), [2, 3, 3])
        XCTAssertEqual(series.map(\.valueEur), [d("23.40"), d("34.50"), d("34.50")])
        XCTAssertEqual(series.map(\.costEur), [20, 31, 31])
    }

    // Days before the first reading take the cached EODHD closes, in euros at that day's rate.
    func test_series_valuesTheDaysBeforeTheReadingsAtTheCachedClosesInEuros() throws {
        var cache = CoreLogic.FundPriceCache()
        cache.stocks["ZZ0000000A00"] = .init(
            symbol: "ZZA.US", currency: "USD", closes: [0, 1, 2].map { DailyClose(day: dayStart($0), close: d("21.70")) })
        cache.forex["USD"] = .init(rates: [DailyClose(day: dayStart(0), close: d("1.085"))], fetchedDay: dayStart(3))
        let events = [buy("ZZA", 0, "2", "40.00", isin: "ZZ0000000A00")]
        let readings = [reading(3, [("ZZA_EQ", "ZZ0000000A00", "2", "41.30")])]
        let series = try S.series(instrumentKey: "ZZA", events: events, readings: readings,
                                  prices: cache.stockEurPrices(isin: "ZZ0000000A00"), through: at(3))
        XCTAssertEqual(series.map(\.date), (0...3).map(dayStart))
        XCTAssertEqual(series.map(\.valueEur), [d("40.00"), d("40.00"), d("40.00"), d("41.30")])
    }

    func test_series_withoutAnyValue_isEmpty() throws {
        XCTAssertEqual(try S.series(instrumentKey: "ZZA", events: [buy("ZZA", 0, "1", "10.00")], readings: [], through: at(9)), [])
        XCTAssertEqual(try S.series(instrumentKey: "ZZB", events: [buy("ZZA", 0, "1", "10.00")], readings: [], through: at(9)), [])
    }

    // MARK: - Yearly return

    func test_annualReturn_needsAYear_andCountsDividendsAsMoneyTakenOut() throws {
        let dividend = S.Event(kind: .dividend, occurredAt: at(200), instrumentKey: "ZZA", amount: 50, currency: "EUR",
                               importKey: key("dividend"))
        let events = [buy("ZZA", 0, "10", "1000.00"), dividend]
        XCTAssertNil(try S.annualReturn(instrumentKey: "ZZA", events: events, valueEur: 1100, now: at(364)))
        XCTAssertNil(try S.annualReturn(instrumentKey: "ZZA", events: events, valueEur: nil, now: at(400)))

        let held = try XCTUnwrap(try S.annualReturn(instrumentKey: "ZZA", events: events, valueEur: 1050, now: at(365)))
        XCTAssertEqual(held.since, at(0))
        // 1000 in, 50 out after 200 days, 1050 at a year: just over 10%.
        XCTAssertEqual(NSDecimalNumber(decimal: held.ratePerYear).doubleValue, 0.1022, accuracy: 0.0005)

        // Sold out, it ends at the last sale whatever the value passed.
        let sold = events + [sell("ZZA", 400, "10", "1210.00")]
        let exit = try XCTUnwrap(try S.annualReturn(instrumentKey: "ZZA", events: sold, valueEur: nil, now: at(900)))
        let expected = try XCTUnwrap(CoreLogic.Investments.moneyWeightedRate(
            flows: [(at(0), 1000), (at(200), -50), (at(400), -1210)], endValue: 0, end: at(400)))
        XCTAssertEqual(exit.ratePerYear, expected)
    }
}
