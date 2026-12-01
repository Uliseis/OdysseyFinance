import XCTest
@testable import CoreLogic
import CoreModel

// Invented tickers, ISINs and amounts only: the repository is public.
final class Trading212ReconciliationTests: XCTestCase {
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

    private func event(_ kind: BrokerEventKind, _ n: Int, key: String? = nil, units: String? = nil,
                       _ amount: String, _ currency: String = "EUR", eur: String? = nil, isin: String? = nil,
                       counter: String? = nil, counterCurrency: String? = nil, fee: String? = nil,
                       feeEur: String? = nil, id: String) -> S.Event {
        S.Event(kind: kind, occurredAt: at(n), instrumentKey: key, ticker: key, isin: isin, units: units.map(d),
                amount: d(amount), currency: currency, amountEur: eur.map(d), counterAmount: counter.map(d),
                counterCurrency: counterCurrency, fee: fee.map(d),
                feeCurrency: fee == nil ? nil : counterCurrency, feeEur: feeEur.map(d), importKey: "test:v1:\(id)")
    }

    // Every kind of event, in both wallets. Worked through by hand:
    // ZZA (euros) 10 at 300.00 and 5 at 160.00, then 12 sold for 420.00: cost 300.00 + cents(160 × 2/5)
    // = 364.00, realised 56.00, 3 left at 96.00. ZZB (dollars) 4 at 181.82, split 4 → 8, 3 sold for
    // 80.36: cost cents(181.82 × 3/8) = 68.18, realised 12.18, 5 left at 113.64.
    // Wallets: EUR 706.39; USD 57.78, worth cents(57.78 / 1.15) = 50.24.
    private func history() -> [S.Event] {
        [
            event(.deposit, 0, "1000.00", id: "D1"),
            event(.conversion, 1, "-200.00", counter: "215.68", counterCurrency: "USD", fee: "-0.32", feeEur: "-0.30", id: "C1"),
            event(.buy, 2, key: "ZZA", units: "10", "-300.00", isin: "ZZ0000000A00", id: "B1"),
            event(.buy, 3, key: "ZZB", units: "4", "-200.00", "USD", eur: "-181.82", isin: "ZZ0000000B09", id: "B2"),
            event(.buy, 4, key: "ZZA", units: "5", "-160.00", isin: "ZZ0000000A18", id: "B3"),
            event(.sell, 5, key: "ZZA", units: "12", "420.00", id: "S1"),
            event(.dividend, 6, key: "ZZB", "2.00", "USD", eur: "1.90", id: "V1"),
            event(.dividend, 6, key: "ZZA", "1.50", id: "V2"),
            event(.interest, 7, "0.45", id: "I1"),
            event(.interest, 7, "0.10", "USD", eur: "0.09", id: "I2"),
            event(.fee, 8, key: "ZZB", "-0.06", id: "F1"),
            event(.splitClose, 9, key: "ZZB", units: "4", "0", "USD", eur: "0", id: "P1"),
            event(.splitOpen, 9, key: "ZZB", units: "8", "0", "USD", eur: "0", id: "P2"),
            event(.sell, 10, key: "ZZB", units: "3", "90.00", "USD", eur: "80.36", id: "S2"),
            event(.conversion, 11, "-50.00", "USD", eur: "-45.05", counter: "44.50", counterCurrency: "EUR",
                  fee: "-0.10", feeEur: "-0.10", id: "C2"),
            event(.withdrawal, 12, "-100.00", id: "W1"),
        ]
    }

    private func reading(total: String = "982.18", cash: String = "756.63", zzaUnits: String = "3") -> CoreLogic.T212Reading {
        CoreLogic.T212Reading(
            takenAt: at(13), summary: .init(total: d(total), cash: d(cash), invested: nil),
            positions: [
                .init(apiTicker: "ZZA_EQ", isin: "ZZ0000000A18", name: "Example A", currency: "EUR", quantity: d(zzaUnits),
                      averagePricePaid: nil, currentPrice: nil, currentValueEur: d("105.30"), totalCostEur: nil),
                .init(apiTicker: "ZZB_US_EQ", isin: "ZZ0000000B09", name: "Example B", currency: "USD", quantity: 5,
                      averagePricePaid: nil, currentPrice: nil, currentValueEur: d("120.254"), totalCostEur: nil),
            ])
    }

    private let rates: [String: Decimal] = ["USD": Decimal(string: "1.15")!]

    private func breakdown(
        _ events: [S.Event]? = nil, reading: CoreLogic.T212Reading?? = nil, valuation: R.Valuation? = nil,
        pnl: String = "82.18", costBasis: String = "900.00", rates: [String: Decimal]? = nil
    ) throws -> R.Breakdown {
        try R.breakdown(events: events ?? history(), reading: reading ?? self.reading(), valuation: valuation,
                        pnlEur: d(pnl), costBasisEur: d(costBasis), rates: rates ?? self.rates)
    }

    private func lines(_ b: R.Breakdown) -> [Decimal] {
        [b.unrealisedEur, b.realisedEur, b.dividendsEur, b.interestEur, b.feesEur, b.currencyEur, b.paidInEur]
    }

    // MARK: - The identity

    func test_everyKindOfEvent_explainsTheWholePnL_toTheCent() throws {
        let b = try breakdown()
        XCTAssertEqual(b.mode, .reading)
        XCTAssertEqual(b.asOf, at(13))
        XCTAssertEqual(b.unrealisedEur, d("15.91"))      // (105.30 − 96.00) + (120.25 − 113.64)
        XCTAssertEqual(b.realisedEur, d("68.18"))        // 56.00 + 12.18
        XCTAssertEqual(b.dividendsEur, d("3.40"))        // 1.50 + 1.90 at the ECB rate
        XCTAssertEqual(b.interestEur, d("0.54"))         // 0.45 + 0.09
        XCTAssertEqual(b.feesEur, d("0.46"))             // ADR 0.06 + dollar conversion fee 0.30 + euro one 0.10
        // 44.60 gross back − 200.00 spent + 50.24 held + 181.82 bought − 80.36 sold − 1.90 − 0.09 earned + 0.30 fee
        XCTAssertEqual(b.currencyEur, d("-5.39"))
        XCTAssertEqual(b.netPaidInEur, d("900.00"))
        XCTAssertEqual(b.costBasisEur, d("900.00"))
        XCTAssertEqual(b.paidInEur, 0)
        XCTAssertEqual(b.notExplainedEur, 0)
        XCTAssertEqual(b.explainedEur, d("82.18"))
        XCTAssertEqual(b.pnlEur, b.explainedEur)
        XCTAssertEqual(b.failing, [])

        XCTAssertEqual(b.wallets, ["EUR": d("706.39"), "USD": d("57.78")])
        XCTAssertEqual(b.walletsEur, ["EUR": d("706.39"), "USD": d("50.24")])
        XCTAssertTrue(b.cashCheckIncludesRateDifference)
        XCTAssertEqual(b.readingsCheckEur, 0)
        XCTAssertEqual(b.units, [R.UnitsCheck(instrumentKey: "ZZA", ledgerUnits: 3, readingUnits: 3),
                                 R.UnitsCheck(instrumentKey: "ZZB", ledgerUnits: 5, readingUnits: 5)])

        XCTAssertEqual(b.stocks.map(\.position.instrumentKey), ["ZZA", "ZZB"])
        XCTAssertEqual(b.stocks.map(\.valueEur), [d("105.30"), d("120.25")])
        XCTAssertEqual(b.stocks.map(\.unrealisedEur), [d("9.30"), d("6.61")])
        XCTAssertEqual(b.stocks.map(\.position.dividendsEur), [d("1.50"), d("1.90")])
    }

    // Before readings exist: the latest Trading 212 valuation's positions (market − cash) less the
    // open cost, with no per-stock values.
    func test_withoutAReading_theAccountLevelBreakdownAddsUpTheSame() throws {
        let b = try breakdown(reading: .some(nil), valuation: .init(asOf: at(13), marketValueEur: d("982.18"), cashValueEur: d("756.63")))
        XCTAssertEqual(b.mode, .account)
        XCTAssertEqual(lines(b), lines(try breakdown()))
        XCTAssertEqual(b.notExplainedEur, 0)
        XCTAssertNil(b.readingsCheckEur)
        XCTAssertEqual(b.units, [])
        XCTAssertEqual(b.stocks.map(\.valueEur), [nil, nil])
        XCTAssertEqual(b.failing, [])
    }

    func test_eventsAfterTheReading_dontCount() throws {
        let later = event(.interest, 14, "5.00", id: "I9")
        XCTAssertEqual(try breakdown(history() + [later]), try breakdown())
    }

    // MARK: - What each gap moves

    // A transfer leg the app doesn't have: the header's P&L counts it as profit, and P shows it.
    func test_aMissingDepositLeg_movesPaidIn_byItsAmount() throws {
        let b = try breakdown(pnl: "182.18", costBasis: "800.00")
        XCTAssertEqual(b.paidInEur, d("100.00"))
        XCTAssertEqual(b.notExplainedEur, 0)
        XCTAssertEqual(b.failing, [.paidIn])
        XCTAssertEqual(Array(lines(b).dropLast()), Array(lines(try breakdown()).dropLast()))
    }

    func test_aMissingSale_movesNotExplained_byItsProceeds_andTheCashCheckNamesIt() throws {
        let b = try breakdown(history().filter { $0.importKey != "test:v1:S1" })
        XCTAssertEqual(b.notExplainedEur, d("420.00"))
        XCTAssertEqual(b.cashCheckEur, d("420.00"))
        XCTAssertEqual(b.valueCheckEur, 0)
        XCTAssertEqual(b.pnlEur, b.explainedEur + b.notExplainedEur)
        XCTAssertEqual(b.failing, [.cash, .units])
        XCTAssertEqual(b.units.first { !$0.matches }, R.UnitsCheck(instrumentKey: "ZZA", ledgerUnits: 15, readingUnits: 3))
    }

    // The broker holds more cash than the history explains; the valuation comes from the same reading.
    func test_aCashDifference_movesNotExplained_byThatAmount() throws {
        let b = try breakdown(reading: reading(total: "982.55", cash: "757.00"), pnl: "82.55")
        XCTAssertEqual(b.notExplainedEur, d("0.37"))
        XCTAssertEqual(b.cashCheckEur, d("0.37"))
        XCTAssertEqual(b.failing, [.cash])
        XCTAssertEqual(lines(b), lines(try breakdown()))
    }

    // The latest valuation isn't the one this reading gives.
    func test_aValuationFromAnotherReading_movesNotExplained_andTheValueCheckNamesIt() throws {
        let b = try breakdown(pnl: "84.68")
        XCTAssertEqual(b.notExplainedEur, d("2.50"))
        XCTAssertEqual(b.valueCheckEur, d("2.50"))
        XCTAssertEqual(b.failing, [.value])
    }

    // The account's value comes from the positions plus cash (one reading), so a summary total
    // that disagrees is shown but moves nothing.
    func test_aSummaryTotalOffFromItsPositions_isShown_butExplainsNothing() throws {
        let b = try breakdown(reading: reading(total: "983.38"))
        XCTAssertEqual(b.readingsCheckEur, d("1.20"))
        XCTAssertEqual(b.notExplainedEur, 0)
        XCTAssertEqual(b.failing, [.readings])
    }

    func test_aStockTheReadingDoesntList_countsAtNothing_andTheUnitsCheckNamesIt() throws {
        var r = reading(total: "861.93")
        r.positions.removeAll { $0.apiTicker == "ZZB_US_EQ" }
        let b = try breakdown(reading: r, pnl: "-38.07")
        XCTAssertEqual(b.stocks.first { $0.position.instrumentKey == "ZZB" }?.valueEur, 0)
        XCTAssertEqual(b.unrealisedEur, d("9.30") - d("113.64"))
        XCTAssertEqual(b.notExplainedEur, 0)
        XCTAssertEqual(b.failing, [.units])
    }

    // MARK: - Refusals

    func test_whatItCantWorkWithout_isNamed() {
        XCTAssertThrowsError(try breakdown(rates: [:])) { error in
            XCTAssertEqual(error as? R.Problem, .missingRate("USD"))
        }
        XCTAssertThrowsError(try breakdown(reading: .some(nil))) { error in
            XCTAssertEqual(error as? R.Problem, .noValue)
        }
        XCTAssertThrowsError(try breakdown(reading: .some(nil), valuation: .init(asOf: at(13), marketValueEur: 1, cashValueEur: nil))) { error in
            XCTAssertEqual(error as? R.Problem, .noCash)
        }
        XCTAssertThrowsError(try breakdown(history() + [event(.sell, 12, key: "ZZA", units: "4", "1.00", id: "S9")])) { error in
            XCTAssertTrue(error is S.LedgerError)
        }
    }

    // A dollar wallet that ends at zero needs no rate, and the cash check is then all history.
    func test_anEmptyDollarWallet_needsNoRate() throws {
        let events = [event(.deposit, 0, "100.00", id: "D1"),
                      event(.conversion, 1, "-50.00", counter: "54.00", counterCurrency: "USD", fee: "-0.10", feeEur: "-0.09", id: "C1"),
                      event(.conversion, 2, "-54.00", "USD", eur: "-49.54", counter: "48.90", counterCurrency: "EUR", id: "C2")]
        let r = CoreLogic.T212Reading(takenAt: at(3), summary: .init(total: d("98.90"), cash: d("98.90"), invested: 0), positions: [])
        let b = try R.breakdown(events: events, reading: r, valuation: nil, pnlEur: d("-1.10"), costBasisEur: 100, rates: [:])
        XCTAssertFalse(b.cashCheckIncludesRateDifference)
        XCTAssertEqual(b.walletsEur["USD"], 0)
        XCTAssertEqual(b.feesEur, d("0.09"))
        // 48.90 back − 50.00 spent + the fee's 0.09 counted under fees.
        XCTAssertEqual(b.currencyEur, d("-1.01"))
        XCTAssertEqual(b.notExplainedEur, 0)
    }

    // MARK: - Property

    // Random histories with every kind of event, readings that may or may not match, and any
    // P&L and cost basis: what isn't explained is always exactly the value check plus the cash
    // check, the currency effect is the formula in docs/ARCHITECTURE.md, and with consistent
    // inputs everything is explained.
    func test_randomHistories_alwaysAddUp() throws {
        var rng = SplitMix64(seed: 0x5EED_2030)
        for round in 0..<300 {
            let world = randomWorld(&rng)
            let b = try R.breakdown(events: world.events, reading: world.reading, valuation: nil,
                                    pnlEur: world.pnl, costBasisEur: world.costBasis, rates: world.rates)
            XCTAssertEqual(b.notExplainedEur, b.valueCheckEur + b.cashCheckEur, "round \(round)")
            XCTAssertEqual(b.pnlEur, b.explainedEur + b.notExplainedEur, "round \(round)")
            XCTAssertEqual(b.currencyEur, world.currencyEffect(rate: world.rates["USD"]!), "round \(round)")
            for value in lines(b) + [b.notExplainedEur] {
                XCTAssertEqual(value, CoreLogic.Funds.cents(value), "round \(round): \(value) isn't in cents")
            }

            let consistent = try R.breakdown(events: world.events, reading: world.consistentReading,
                                             valuation: nil, pnlEur: world.consistentPnl, costBasisEur: world.netPaidIn,
                                             rates: world.rates)
            XCTAssertEqual(consistent.notExplainedEur, 0, "round \(round)")
            XCTAssertEqual(consistent.paidInEur, 0, "round \(round)")
            XCTAssertEqual(consistent.failing, [], "round \(round)")
        }
    }

    private struct World {
        var events: [S.Event] = []
        var reading: CoreLogic.T212Reading!
        var consistentReading: CoreLogic.T212Reading!
        var pnl: Decimal = 0
        var consistentPnl: Decimal = 0
        var costBasis: Decimal = 0
        var netPaidIn: Decimal = 0
        var rates: [String: Decimal] = [:]
        var eurWallet: Decimal = 0
        var usdWallet: Decimal = 0

        // The formula as written in docs/ARCHITECTURE.md, from the raw events.
        func currencyEffect(rate: Decimal) -> Decimal {
            var x = CoreLogic.Funds.cents(usdWallet / rate)
            for e in events {
                switch (e.kind, e.currency) {
                case (.conversion, "USD"): x += e.counterAmount! - e.fee!             // euros received, gross
                case (.conversion, _): x += e.amount - e.feeEur!                      // euros spent, plus the dollar fee
                case (.buy, "USD"): x += -e.amountEur
                case (.sell, "USD"), (.dividend, "USD"), (.interest, "USD"): x -= e.amountEur
                default: break
                }
            }
            return x
        }
    }

    private func randomWorld(_ rng: inout SplitMix64) -> World {
        var w = World()
        let currencyOf = ["ZZA": "EUR", "ZZB": "USD", "ZZC": "EUR"]
        var held: [String: Decimal] = [:]
        var n = 0
        var hour = 0
        func cents(_ range: ClosedRange<Int>) -> Decimal { Decimal(Int.random(in: range, using: &rng)) / 100 }
        func units() -> Decimal { Decimal(Int.random(in: 1...50_000_000_000, using: &rng)) / 10_000_000_000 }
        func rate() -> Decimal { Decimal(Int.random(in: 9_000...13_000, using: &rng)) / 10_000 }
        func add(_ e: S.Event) {
            w.events.append(e)
            if e.kind != .splitClose && e.kind != .splitOpen {
                if e.currency == "EUR" { w.eurWallet += e.amount } else { w.usdWallet += e.amount }
            }
            if e.kind == .conversion {
                if e.counterCurrency == "EUR" { w.eurWallet += e.counterAmount! } else { w.usdWallet += e.counterAmount! }
            }
        }
        func next(_ kind: BrokerEventKind, key: String? = nil, units: Decimal? = nil, amount: Decimal, currency: String = "EUR",
                  eur: Decimal? = nil, counter: Decimal? = nil, counterCurrency: String? = nil, fee: Decimal? = nil,
                  feeEur: Decimal? = nil) {
            n += 1
            // Several events can share an instant.
            if Bool.random(using: &rng) { hour += 1 }
            add(S.Event(kind: kind, occurredAt: at(0, hours: hour), instrumentKey: key, units: units, amount: amount,
                        currency: currency, amountEur: eur, counterAmount: counter, counterCurrency: counterCurrency,
                        fee: fee, feeCurrency: counterCurrency, feeEur: feeEur, importKey: "rnd:\(n)"))
        }
        func inEur(_ amount: Decimal, _ currency: String) -> Decimal? {
            currency == "EUR" ? nil : CoreLogic.Funds.cents(amount / rate())
        }

        for _ in 0..<Int.random(in: 10...60, using: &rng) {
            let key = ["ZZA", "ZZB", "ZZC"].randomElement(using: &rng)!
            let ccy = currencyOf[key]!
            switch Int.random(in: 0..<11, using: &rng) {
            case 0:
                next(.deposit, amount: cents(1...500_000))
            case 1:
                next(.withdrawal, amount: -cents(1...50_000))
            case 2, 3:
                let u = units()
                held[key, default: 0] += u
                let cost = -cents(1...100_000)
                next(.buy, key: key, units: u, amount: cost, currency: ccy, eur: inEur(cost, ccy))
            case 4:
                guard let h = held[key], h > 0 else { continue }
                var u = h
                if Bool.random(using: &rng) {
                    var part = h * Decimal(Int.random(in: 1...99, using: &rng)) / 100, down = Decimal()
                    NSDecimalRound(&down, &part, 10, .down)
                    u = down > 0 ? down : h
                }
                held[key] = h - u
                let proceeds = cents(0...100_000)
                next(.sell, key: key, units: u, amount: proceeds, currency: ccy, eur: inEur(proceeds, ccy))
            case 5:
                guard let h = held[key], h > 0 else { continue }
                var open = h * [2, 3, Decimal(string: "0.1")!, Decimal(string: "0.25")!].randomElement(using: &rng)!, rounded = Decimal()
                NSDecimalRound(&rounded, &open, 10, .plain)
                guard rounded > 0 else { continue }
                // A split has its instant to itself.
                hour += 1
                n += 1
                add(S.Event(kind: .splitClose, occurredAt: at(0, hours: hour), instrumentKey: key, units: h, amount: 0,
                            currency: ccy, amountEur: 0, importKey: "rnd:\(n)"))
                n += 1
                add(S.Event(kind: .splitOpen, occurredAt: at(0, hours: hour), instrumentKey: key, units: rounded, amount: 0,
                            currency: ccy, amountEur: 0, importKey: "rnd:\(n)"))
                hour += 1
                held[key] = rounded
            case 6:
                let amount = cents(1...5_000)
                next(.dividend, key: key, amount: amount, currency: ccy, eur: inEur(amount, ccy))
            case 7:
                let c = ["EUR", "USD"].randomElement(using: &rng)!
                let amount = cents(1...500)
                next(.interest, amount: amount, currency: c, eur: inEur(amount, c))
            case 8:
                next(.fee, key: key, amount: -cents(1...300))
            case 9:
                let fee = -cents(0...200), r = rate()
                next(.conversion, amount: -cents(1...100_000), counter: cents(1...110_000), counterCurrency: "USD",
                     fee: fee, feeEur: CoreLogic.Funds.cents(fee / r))
            default:
                let from = -cents(1...100_000)
                next(.conversion, amount: from, currency: "USD", eur: inEur(from, "USD"), counter: cents(1...90_000),
                     counterCurrency: "EUR", fee: -cents(0...200), feeEur: nil)
                // A euro fee's value is itself.
                w.events[w.events.count - 1].feeEur = w.events[w.events.count - 1].fee
            }
        }

        let latest = rate()
        w.rates = ["USD": latest]
        w.netPaidIn = w.events.filter { $0.kind == .deposit || $0.kind == .withdrawal }.reduce(0) { $0 + $1.amountEur }
        let heldKeys = held.filter { $0.value > 0 }.keys.sorted()
        let takenAt = at(0, hours: hour + 1)
        func position(_ key: String, quantity: Decimal, value: Decimal) -> CoreLogic.T212Reading.Position {
            .init(apiTicker: key, isin: nil, name: nil, currency: currencyOf[key]!, quantity: quantity,
                  averagePricePaid: nil, currentPrice: nil, currentValueEur: value, totalCostEur: nil)
        }

        // Matching reading: the ledger's units, any values, and the ledger's cash.
        let values = heldKeys.map { _ in cents(0...200_000) }
        let ledgerCash = w.eurWallet + CoreLogic.Funds.cents(w.usdWallet / latest)
        let positionsValue = values.reduce(0, +)
        w.consistentReading = CoreLogic.T212Reading(
            takenAt: takenAt, summary: .init(total: positionsValue + ledgerCash, cash: ledgerCash, invested: nil),
            positions: zip(heldKeys, values).map { position($0, quantity: held[$0]!, value: $1) })
        w.consistentPnl = positionsValue + ledgerCash - w.netPaidIn

        // Anything goes: units, values, cash and total off, and any P&L and cost basis.
        w.reading = CoreLogic.T212Reading(
            takenAt: takenAt, summary: .init(total: cents(0...900_000), cash: cents(-10_000...300_000), invested: nil),
            positions: heldKeys.filter { _ in Int.random(in: 0..<5, using: &rng) > 0 }.map {
                position($0, quantity: Bool.random(using: &rng) ? held[$0]! : units(),
                         value: Decimal(Int.random(in: 0...20_000_000, using: &rng)) / 1000)
            })
        w.pnl = cents(-100_000...100_000)
        w.costBasis = cents(0...900_000)
        return w
    }
}

// A small seeded generator, so a failing round can be replayed.
private struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
