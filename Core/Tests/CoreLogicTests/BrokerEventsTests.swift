import XCTest
import SwiftData
@testable import CoreLogic
@testable import CoreModel

final class BrokerEventsTests: XCTestCase {
    private typealias B = CoreLogic.BrokerEvents
    private let account = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    private let other = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!

    func test_recordId_isStable() {
        XCTAssertEqual(B.recordId(accountId: account, importKey: "test:v1:A1"),
                       B.recordId(accountId: account, importKey: "test:v1:A1"))
    }

    // Saved ids depend on this derivation: changing it would save every event again.
    func test_recordId_isFrozen() {
        XCTAssertEqual(B.recordId(accountId: account, importKey: "test:v1:A1").uuidString,
                       "179169B1-E20D-8EC9-8FB1-92C77D4B7897")
    }

    func test_recordId_differsByAccountAndKey() {
        let ids: Set<UUID> = [
            B.recordId(accountId: account, importKey: "test:v1:A1"),
            B.recordId(accountId: account, importKey: "test:v1:A2"),
            B.recordId(accountId: other, importKey: "test:v1:A1"),
        ]
        XCTAssertEqual(ids.count, 3)
    }

    func test_recordId_isVersion8WithRFC4122Variant() {
        for key in ["test:v1:A1", "test:v1:A2", "", "test:v1:dividend:2030-01-02T10:00:00:ZZZ:1:EUR1.00#1"] {
            let u = B.recordId(accountId: account, importKey: key).uuid
            XCTAssertEqual(u.6 >> 4, 8, key)
            XCTAssertEqual(u.8 >> 6, 0b10, key)
        }
    }
}

// Invented tickers and amounts only: the repository is public.
@MainActor
final class BrokerEventMappingTests: XCTestCase {
    private typealias B = CoreLogic.BrokerEvents

    private func d(_ s: String) -> Decimal { Decimal(string: s)! }
    private let t0 = Date(timeIntervalSince1970: 1_900_000_000)

    private func account(_ ctx: ModelContext, _ name: String) -> Account {
        let account = Account(externalId: name, type: .broker, institution: "Example", name: name, currency: "EUR")
        ctx.insert(account)
        return account
    }

    private func save(_ ctx: ModelContext, _ account: Account, _ kind: String, _ key: String, at offset: Double,
                      amount: String, currency: String = "EUR", amountEur: String? = nil, rate: String? = nil,
                      units: String? = nil, counter: String? = nil, counterCurrency: String? = nil,
                      fee: String? = nil, feeCurrency: String? = nil) {
        ctx.insert(BrokerEvent(
            id: B.recordId(accountId: account.id, importKey: key), account: account, kind: kind,
            occurredAt: t0.addingTimeInterval(offset), instrumentKey: units == nil ? nil : "ZZA", ticker: "ZZA",
            units: units.map(d), amount: d(amount), currency: currency, amountEur: amountEur.map(d),
            fxRateUsed: rate.map(d), counterAmount: counter.map(d), counterCurrency: counterCurrency,
            fee: fee.map(d), feeCurrency: feeCurrency, source: "statement", importKey: key))
    }

    func test_events_areTheAccountsOwn_inTheOrderTheBrokerAppliedThem() throws {
        let ctx = try TransferTestSupport.makeContext()
        let broker = account(ctx, "Broker"), other = account(ctx, "Other")
        save(ctx, broker, "sell", "test:sell", at: 60, amount: "12.00", units: "1")
        save(ctx, broker, "buy", "test:buy", at: 60, amount: "-20.00", units: "2")
        save(ctx, broker, "deposit", "test:deposit", at: 0, amount: "50.00")
        save(ctx, other, "deposit", "test:elsewhere", at: 0, amount: "9.00")
        try ctx.save()

        let events = try B.events(for: broker, in: ctx)
        XCTAssertEqual(events.map(\.importKey), ["test:deposit", "test:buy", "test:sell"])
        XCTAssertEqual(events.map(\.kind), [.deposit, .buy, .sell])
        XCTAssertEqual(events[1].units, 2)
        XCTAssertEqual(events[1].ticker, "ZZA")
    }

    // A euro amount is its own EUR value whatever was stored; a dollar one keeps its stored ECB
    // value, and a dollar conversion fee is valued at the conversion's rate, in cents.
    func test_amountsInEuros_andForeignOnesAtTheirStoredRate() throws {
        let ctx = try TransferTestSupport.makeContext()
        let broker = account(ctx, "Broker")
        save(ctx, broker, "interest", "test:eur", at: 0, amount: "0.45", amountEur: "0.40")
        save(ctx, broker, "interest", "test:usd", at: 1, amount: "0.10", currency: "USD", amountEur: "0.09", rate: "1.10")
        save(ctx, broker, "conversion", "test:to-usd", at: 2, amount: "-200.00", rate: "1.08",
             counter: "215.68", counterCurrency: "USD", fee: "-0.32", feeCurrency: "USD")
        save(ctx, broker, "conversion", "test:to-eur", at: 3, amount: "-50.00", currency: "USD", amountEur: "-45.05",
             rate: "1.11", counter: "44.50", counterCurrency: "EUR", fee: "-0.10", feeCurrency: "EUR")
        save(ctx, broker, "splitOpen", "test:split", at: 4, amount: "0", currency: "USD", units: "8")
        try ctx.save()

        let events = Dictionary(uniqueKeysWithValues: try B.events(for: broker, in: ctx).map { ($0.importKey, $0) })
        XCTAssertEqual(events["test:eur"]?.amountEur, d("0.45"))
        XCTAssertEqual(events["test:usd"]?.amountEur, d("0.09"))
        XCTAssertEqual(events["test:to-usd"]?.amountEur, d("-200.00"))
        XCTAssertEqual(events["test:to-usd"]?.feeEur, d("-0.30"))
        XCTAssertEqual(events["test:to-usd"]?.counterAmount, d("215.68"))
        XCTAssertEqual(events["test:to-eur"]?.feeEur, d("-0.10"))
        XCTAssertEqual(events["test:split"]?.amountEur, 0)
    }

    func test_whatCantBeValued_orIsUnknown_isRefused() throws {
        let ctx = try TransferTestSupport.makeContext()
        let noEur = account(ctx, "A"), noFeeRate = account(ctx, "B"), unknown = account(ctx, "C")
        save(ctx, noEur, "dividend", "test:no-eur", at: 0, amount: "2.00", currency: "USD")
        save(ctx, noFeeRate, "conversion", "test:no-rate", at: 0, amount: "-100.00", counter: "107.84",
             counterCurrency: "USD", fee: "-0.16", feeCurrency: "USD")
        save(ctx, unknown, "spinOff", "test:later-kind", at: 0, amount: "0")
        try ctx.save()

        XCTAssertThrowsError(try B.events(for: noEur, in: ctx)) {
            XCTAssertEqual($0 as? B.MappingError, .missingRate(importKey: "test:no-eur"))
        }
        XCTAssertThrowsError(try B.events(for: noFeeRate, in: ctx)) {
            XCTAssertEqual($0 as? B.MappingError, .missingRate(importKey: "test:no-rate"))
        }
        XCTAssertThrowsError(try B.events(for: unknown, in: ctx)) {
            XCTAssertEqual($0 as? B.MappingError, .unknownKind("spinOff", importKey: "test:later-kind"))
            XCTAssertTrue("\($0)".contains("spinOff"))
        }
    }
}
