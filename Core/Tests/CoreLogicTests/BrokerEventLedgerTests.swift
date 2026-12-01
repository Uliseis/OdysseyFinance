import XCTest
import SwiftData
@testable import CoreLogic
@testable import CoreModel

// What the statement import saves, the ledger reads: three synthetic years in three header
// variants, with splits, a dollar wallet both ways, dividends in both wallets and ADR fees in
// both formats. Invented tickers and amounts only.
@MainActor
final class BrokerEventLedgerTests: XCTestCase {
    private typealias B = CoreLogic.BrokerEvents
    private typealias S = Trading212Statement
    private let now = Date(timeIntervalSince1970: 1_950_000_000)

    private func d(_ s: String) -> Decimal { Decimal(string: s)! }

    private var years: [String] {
        let opening: S.Row = ["Action": "Deposit", "time": "2029-12-01 09:00:00", "ID": "00000000-dddd-4000-8000-000000000004",
                              "Total": "2000.00", "Currency (Total)": "EUR"]
        func row(_ base: S.Row, _ changes: [String: String]) -> S.Row { base.merging(changes) { $1 } }
        let later: [S.Row] = [
            row(S.toUsd, ["time": "2031-02-01 10:00:00", "ID": "CD34EF5", "Notes": "300.00 EUR -> 330.00 USD",
                          "Currency conversion from amount": "300.00", "Currency conversion to amount": "330.00",
                          "Total": "-0.50", "Currency conversion fee": "-0.50"]),
            row(S.buyUsd, ["time": "2031-02-02 15:00:00", "ID": "EOF0000000010", "No. of shares": "2.0000000000",
                           "Price / share": "150.00", "Total": "300.00"]),
            // A newer-format ADR fee: the real ticker and ISIN, charged in euros.
            row(S.adrFee, ["time": "2031-03-01 12:00:00", "Ticker": "ZZB", "ISIN": S.isinB, "accountTotal": "-0.04"]),
            row(S.dividend, ["time": "2031-03-15 10:00:00", "Ticker": "ZZB", "ISIN": S.isinB, "No. of shares": "3.0000000000",
                             "Total": "0.90", "Currency (Total)": "USD", "Withholding tax": "0.16"]),
            row(S.sellEur, ["time": "2031-04-01 16:00:00", "ID": "EOF0000000011", "Ticker": "ZZB", "ISIN": S.isinB,
                            "No. of shares": "3.0000000000", "Price / share": "120.00", "Currency (Price / share)": "USD",
                            "Total": "360.00", "Currency (Total)": "USD"]),
            row(S.toEur, ["time": "2031-04-02 10:00:00", "ID": "GH56IJ7", "Notes": "390.40 USD -> 357.54 EUR",
                          "Currency conversion from amount": "390.40", "Currency conversion to amount": "357.54",
                          "Total": "-0.54", "Currency conversion fee": "-0.54"]),
            row(S.sellEur, ["time": "2031-05-01 11:00:00", "ID": "EOF0000000012", "No. of shares": "5.0000000000",
                            "Total": "30.00"]),
            row(S.withdrawal, ["time": "2031-06-01 08:00:00", "ID": "00000000-eeee-4000-8000-000000000005", "Total": "-100.00"]),
        ]
        return [S.csv(S.cashOnly, [opening]), S.csv(S.older, S.all), S.csv(S.newer, later)]
    }

    private let rates: [B.DayRate] = [
        ("2030-01-04", "1.08"), ("2030-01-05", "2"), ("2030-02-11", "1.0907"), ("2031-02-01", "1.10"),
        ("2031-02-02", "1.10"), ("2031-03-15", "1.12"), ("2031-04-01", "1.09"), ("2031-04-02", "1.09"),
    ].map { B.DayRate(day: $0.0, currency: "USD", rate: Decimal(string: $0.1)!, published: $0.0) }

    func test_importedStatements_feedTheLedgerAndTheBreakdown() throws {
        let ctx = try TransferTestSupport.makeContext()
        let group = AccountGroup(name: "Invest", kind: .investment)
        ctx.insert(group)
        let account = Account(group: group, externalId: "t212", type: .broker, institution: "Broker", name: "Stocks",
                              currency: "EUR", liveValueSource: "t212")
        ctx.insert(account)
        try ctx.save()
        let summary = try B.importStatements(csvs: years, ecbRates: rates, into: account, in: ctx, now: now)
        XCTAssertTrue(summary.negativeUnits.isEmpty && summary.splitMismatches.isEmpty && summary.unkeyedFees == 0)

        let events = try B.events(for: account, in: ctx)
        XCTAssertEqual(events.count, summary.inserted.count)
        let ledger = try CoreLogic.Stocks.ledger(events)
        XCTAssertEqual(ledger.position("ZZA")?.units, 10)
        XCTAssertEqual(ledger.position("ZZB")?.units, 0)
        XCTAssertEqual(ledger.position("ZZB")?.realisedEur.isZero, false)
        // The ledger and the import's checks see the same cash.
        for wallet in summary.wallets { XCTAssertEqual(ledger.wallets[wallet.currency] ?? 0, wallet.balance, wallet.currency) }
        XCTAssertEqual(ledger.wallets["USD"] ?? 0, 0)

        // Valued with the euro cash the history leaves and a gain on what's held, and paid in as
        // the statements say: every line adds up and nothing is unexplained.
        let cash = try XCTUnwrap(summary.wallets.first { $0.currency == "EUR" }).balance
        let held = ledger.positions.reduce(Decimal(0)) { $0 + $1.costEur }
        let value = cash + held + 25
        let breakdown = try CoreLogic.Trading212Reconciliation.breakdown(
            events: events, reading: nil, valuation: .init(asOf: now, marketValueEur: value, cashValueEur: cash),
            pnlEur: value - summary.netPaidInEur, costBasisEur: summary.netPaidInEur, rates: [:])
        XCTAssertEqual(breakdown.unrealisedEur, 25)
        XCTAssertEqual(breakdown.cashCheckEur, 0)
        XCTAssertTrue(breakdown.addsUp, "\(breakdown)")
    }
}
