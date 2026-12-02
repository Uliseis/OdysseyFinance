import XCTest
import SwiftData
@testable import CoreIntegrations
@testable import CoreLogic
@testable import CoreModel

// The DEBUG verify report (gate G2): every API item against the statement events, counts only.
@MainActor
final class Trading212VerificationTests: XCTestCase {
    private typealias Sync = CoreLogic.Trading212Sync
    private typealias F = FakeTrading212
    private let now = F.at("2030-02-15T12:00:00Z")

    private func setUp() throws -> (ModelContext, Account) {
        let ctx = try TransferTestSupport.makeContext()
        let group = AccountGroup(name: "Invest", kind: .investment)
        ctx.insert(group)
        let account = Account(group: group, externalId: "t212", type: .broker, institution: "Broker", name: "Stocks",
                              currency: "EUR", liveValueSource: "t212")
        ctx.insert(account)
        func add(_ kind: BrokerEventKind, _ when: String, ticker: String? = nil, units: String? = nil, amount: String, key: String) {
            ctx.insert(BrokerEvent(
                id: CoreLogic.BrokerEvents.recordId(accountId: account.id, importKey: key), account: account, kind: kind.rawValue,
                occurredAt: F.at(when), instrumentKey: ticker, ticker: ticker, isin: ticker == nil ? nil : F.isinA,
                units: units.map(F.d), amount: F.d(amount), currency: "EUR", amountEur: F.d(amount), source: "statement",
                importKey: key))
        }
        add(.deposit, "2029-12-20T09:00:00Z", amount: "1000.00", key: "t212:v1:dep-0")
        add(.buy, "2030-01-03T14:30:15Z", ticker: "ZZA", units: "2.5", amount: "-100.00", key: "t212:v1:EOF8000000001")
        add(.buy, "2030-01-04T10:00:00Z", ticker: "ZZA", units: "1", amount: "-40.00", key: "t212:v1:EOF0000000777")
        add(.buy, "2030-01-05T10:00:00Z", ticker: "ZZA", units: "1", amount: "-41.00", key: "t212:v1:EOF0000000778")
        add(.splitClose, "2030-02-01T06:00:00Z", ticker: "ZZA", units: "4.5", amount: "0", key: "t212:v1:EOF0000000779")
        add(.splitOpen, "2030-02-01T06:00:00Z", ticker: "ZZA", units: "45", amount: "0", key: "t212:v1:EOF0000000780")
        add(.dividend, "2030-01-20T10:00:00Z", ticker: "ZZA", units: "2.5", amount: "0.85", key: "t212:v1:dividend:x#1")
        add(.interest, "2030-02-02T03:00:00Z", amount: "0.03", key: "t212:v1:int-ref-1")
        add(.interest, "2030-02-03T03:00:00Z", amount: "0.03", key: "t212:v1:int-ref-2")
        try ctx.save()
        return (ctx, account)
    }

    func test_theReportCountsHowEveryItemMatches_andSavesNothing() async throws {
        let (ctx, account) = try setUp()
        let fake = FakeTrading212(
            orders: [
                "": F.page([
                    F.fill("8000000010", "2030-02-11T15:00:00Z", units: "1", net: "-9.00", wallet: "USD"), // after, in dollars
                    F.fill("8000000009", "2030-02-10T15:00:00Z", units: "1", net: "-50"),                  // after the statements
                    F.fill("8000000005", "2030-02-01T06:00:00Z", side: "BUY", type: "STOCK_SPLIT", units: "45", net: "0"),
                    F.fill("8000000004", "2030-02-01T06:00:00Z", side: "SELL", type: "STOCK_SPLIT", units: "4.5", net: "0"),
                ], next: "/p2"),
                "/p2": F.page([
                    // A second off, and its order's id read as a statement ID names its row: the sync never uses it.
                    F.fill("8000000003", "2030-01-05T10:00:01Z", units: "1", net: "-41.00", order: "0000000778"),
                    F.fill("8000000002", "2030-01-04T10:00:00Z", units: "1", net: "-40.00"),              // by fingerprint
                    F.fill("8000000001", "2030-01-03T14:30:15Z", units: "2.5", net: "-100.00"),           // EOF<fill id>
                    F.fill("8000000000", "2030-01-02T10:00:00Z", type: "SPIN_OFF", units: "1", net: "0"),   // refused
                ]),
            ],
            dividends: ["": F.page([F.dividend("div-1", "2030-01-21T00:00:00Z", amount: "0.85"),          // a day off
                                    F.dividend("div-0", "2030-01-10T00:00:00Z", amount: "0.50")])],
            transactions: ["": F.page([
                F.transaction("int-ref-2", "2030-02-03T03:00:00Z", type: "INTEREST_ON_FREE_CASH", amount: "0.03"),
                F.transaction("other", "2030-02-02T03:00:00Z", type: "INTEREST_ON_FREE_CASH", amount: "0.03"),
            ])])
        var pauses: [Duration] = []
        let report = try await Sync.verify(account: account, source: fake, in: ctx, now: now) { pauses.append($0) }

        let orders = report.orders
        XCTAssertEqual(orders.pages, 2)
        XCTAssertEqual(orders.items, 8)
        XCTAssertTrue(orders.complete)
        XCTAssertNil(orders.problem)
        XCTAssertEqual(orders.types, ["TRADE": 5, "STOCK_SPLIT": 2, "SPIN_OFF": 1])
        XCTAssertEqual(orders.refused, 1)
        XCTAssertEqual(orders.matchedByKey, 0)
        XCTAssertEqual(orders.matchedByStatementKeyForm, ["EOF<fill id>": 1])
        XCTAssertEqual(orders.orderIdFormRows, 1)
        XCTAssertEqual(orders.matchedByFingerprint, 3, "the 4 January buy and both split legs")
        XCTAssertEqual(orders.unmatched, ["buy": 1])
        XCTAssertEqual(orders.nearMisses, ["buy": 1])
        XCTAssertEqual(orders.newerThanStatements, 2)
        XCTAssertEqual(orders.newerInOtherWallets, 1)
        XCTAssertEqual(orders.statementRowsWithoutTwin, ["buy": 1])
        XCTAssertEqual(orders.oldestItemDaysAgo, 44)
        XCTAssertEqual(orders.reachesFirstStatementRow, true)
        XCTAssertEqual(report.splitsReproduced, true)
        XCTAssertEqual(orders.newestFirst, true)
        XCTAssertEqual(orders.pageSpans.map(\.items), [4, 4])
        XCTAssertTrue(orders.pageSpans.allSatisfy { $0.newestSecondsAgo! <= $0.oldestSecondsAgo! })
        XCTAssertLessThanOrEqual(orders.pageSpans[0].oldestSecondsAgo!, orders.pageSpans[1].newestSecondsAgo!)
        XCTAssertEqual(orders.pageSpans[0].newestSecondsAgo, 3 * 86_400 + 21 * 3600, "11 February 15:00")
        // The sync reads back to 25 January, a week before the split: it would save both buys, the dollar one at the
        // ECB rate of its day.
        XCTAssertEqual(orders.syncWindowItems, 4)
        XCTAssertEqual(orders.syncWindowAlreadySaved, 2)
        XCTAssertEqual(orders.syncWindowUnmatched, [:])
        XCTAssertEqual(orders.syncWouldSave, 2)
        XCTAssertEqual(orders.syncNeedsRates, 1)
        XCTAssertEqual(orders.syncRefuses, false)
        XCTAssertEqual(orders.conversions, 0)

        XCTAssertEqual(report.dividends.unmatched, ["dividend": 2])
        XCTAssertEqual(report.dividends.nearMisses, ["dividend": 1])
        XCTAssertEqual(report.dividends.statementRowsWithoutTwin, ["dividend": 1])
        XCTAssertEqual(report.dividends.syncWindowItems, 1, "the 10 January dividend is before the sync's window")
        XCTAssertEqual(report.dividends.syncWindowUnmatched, ["dividend": 1])
        XCTAssertEqual(report.dividends.syncRefuses, true)

        XCTAssertEqual(report.transactions.matchedByKey, 1)
        XCTAssertEqual(report.transactions.matchedByFingerprint, 1)
        XCTAssertEqual(report.transactions.reachesFirstStatementRow, false, "the deposit is older than anything the API gave")
        XCTAssertEqual(report.transactions.statementRowsWithoutTwin, [:], "the deposit is out of the API's reach")
        XCTAssertEqual(report.transactions.syncWindowAlreadySaved, 2)
        XCTAssertEqual(report.transactions.syncRefuses, false)

        // Between every request, inside 20 a minute.
        XCTAssertEqual(pauses.count, 3)
        XCTAssertTrue(pauses.allSatisfy { $0 >= .seconds(3) })
        XCTAssertTrue(try ctx.fetch(FetchDescriptor<BrokerEvent>()).allSatisfy { $0.source == "statement" })

        let json = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        XCTAssertFalse(json.contains("ZZA") || json.contains("8000000"), "counts, ages and booleans only")
    }

    // The stop rule needs pages newest first; an empty page (orders that never filled) is still a page.
    func test_pagesOutOfOrder_areReported_andAnEmptyPageIsWalkedPast() async throws {
        let (ctx, account) = try setUp()
        let fake = FakeTrading212(orders: [
            "": F.page([F.fill("8000000002", "2030-01-04T10:00:00Z", units: "1", net: "-40.00")], next: "/p2"),
            "/p2": F.page([Trading212Fill](), next: "/p3"),
            "/p3": F.page([F.fill("8000000003", "2030-01-05T10:00:00Z", units: "1", net: "-41.00")]),
        ])
        let report = try await Sync.verify(account: account, source: fake, in: ctx, now: now) { _ in }

        XCTAssertEqual(report.orders.pages, 3)
        XCTAssertEqual(report.orders.newestFirst, false)
        XCTAssertEqual(report.orders.pageSpans.map(\.items), [1, 0, 1])
        XCTAssertNil(report.orders.pageSpans[1].newestSecondsAgo)
        XCTAssertNil(report.dividends.newestFirst, "nothing to order")
    }

    func test_aRateLimitWaitsAMinuteAndTriesAgain_andAMissingScopeIsTheProblem() async throws {
        let (ctx, account) = try setUp()
        let fake = FakeTrading212(
            orders: ["": .failure(Trading212Error(status: 429, body: "", endpoint: .orders))],
            dividends: ["": .failure(Trading212Error(status: 403, body: "", endpoint: .dividends))])
        var pauses: [Duration] = []
        let report = try await Sync.verify(account: account, source: fake, in: ctx, now: now) { pauses.append($0) }

        XCTAssertEqual(report.orders.problem, "rate limited")
        XCTAssertFalse(report.orders.complete)
        XCTAssertEqual(pauses.filter { $0 >= .seconds(60) }.count, 2, "two waits of a minute, then it gives up")
        XCTAssertEqual(report.dividends.problem, "the key lacks history:dividends")
        XCTAssertTrue(report.transactions.complete)
        XCTAssertNil(report.splitsReproduced)
        XCTAssertNil(report.orders.syncRefuses, "the walk never reached the sync's window")
        XCTAssertEqual(report.transactions.syncRefuses, false, "an empty history refuses nothing")
    }

    // A limit buy's statement row is timed when the order was placed, minutes before the API's fill, inside the
    // sync's window. The report counts what the sync itself would do there, not only how the whole history matches:
    // before the sync matched by the row's ID, this window had the buy unmatched and refused the sale.
    func test_theSyncsOwnWindow_isCounted_forALimitBuyTimedWhenPlaced() async throws {
        let (ctx, account) = try setUp()
        let key = "t212:v1:EOF8000000050"
        ctx.insert(BrokerEvent(
            id: CoreLogic.BrokerEvents.recordId(accountId: account.id, importKey: key), account: account, kind: "buy",
            occurredAt: F.at("2030-01-30T14:00:00Z"), instrumentKey: "ZZA", ticker: "ZZA", isin: F.isinA, units: 3,
            amount: F.d("-90.00"), currency: "EUR", amountEur: F.d("-90.00"), source: "statement", importKey: key))
        try ctx.save()
        let fake = FakeTrading212(orders: ["": F.page([
            F.fill("8000000051", "2030-02-10T11:00:00Z", side: "SELL", units: "1", net: "31.00"),
            F.fill("8000000050", "2030-01-30T14:07:00Z", units: "3", net: "-90.00"),
        ])])
        let report = try await Sync.verify(account: account, source: fake, in: ctx, now: now) { _ in }

        let orders = report.orders
        XCTAssertEqual(orders.matchedByStatementKeyForm, ["EOF<fill id>": 1])
        XCTAssertEqual(orders.unmatched, [:])
        XCTAssertEqual(orders.newerThanStatements, 1)
        XCTAssertEqual(orders.syncWindowItems, 2)
        XCTAssertEqual(orders.syncWindowAlreadySaved, 1)
        XCTAssertEqual(orders.syncWindowUnmatched, [:])
        XCTAssertEqual(orders.syncWindowChanged, 0)
        XCTAssertEqual(orders.syncWouldSave, 1)
        XCTAssertEqual(orders.syncRefuses, false)
    }

    // The sync stops at the first page reaching before its window (25 January), so a fill a later page lists inside
    // the window, out of order, is never read by it: the dry run reads exactly those pages too.
    func test_theDryRun_readsOnlyThePagesTheSyncReads() async throws {
        let (ctx, account) = try setUp()
        let fake = FakeTrading212(orders: [
            "": F.page([
                F.fill("8000000061", "2030-02-10T11:00:00Z", side: "SELL", units: "1", net: "31.00"),
                F.fill("8000000002", "2030-01-04T10:00:00Z", units: "1", net: "-40.00"),
            ], next: "/p2"),
            "/p2": F.page([F.fill("8000000062", "2030-01-30T10:00:00Z", units: "1", net: "-33.00")]),
        ])
        let report = try await Sync.verify(account: account, source: fake, in: ctx, now: now) { _ in }

        let orders = report.orders
        XCTAssertEqual(orders.newestFirst, false)
        XCTAssertEqual(orders.unmatched, ["buy": 1], "the whole history still counts the out-of-order fill")
        XCTAssertEqual(orders.syncWindowItems, 1)
        XCTAssertEqual(orders.syncWindowUnmatched, [:])
        XCTAssertEqual(orders.syncWouldSave, 1)
        XCTAssertEqual(orders.syncRefuses, false)
    }

    // Conversions read from cash movements, counted as found, matched to the statements' conversion rows, or a second
    // off one; and how many cash movements carry a statement conversion's ID as their reference (D26).
    func test_conversionsAreCounted_foundMatchedAndNearlyMatched() async throws {
        let (ctx, account) = try setUp()
        for (key, when, from, to) in [("t212:v1:CV00000001", "2030-02-01T09:00:00Z", "-200.00", "215.68"),
                                      ("t212:v1:CV00000002", "2030-01-31T08:00:00Z", "-50.00", "53.90")] {
            ctx.insert(BrokerEvent(
                id: CoreLogic.BrokerEvents.recordId(accountId: account.id, importKey: key), account: account, kind: "conversion",
                occurredAt: F.at(when), amount: F.d(from), currency: "EUR", amountEur: F.d(from), fxRateUsed: F.d("1.08"),
                counterAmount: F.d(to), counterCurrency: "USD", fee: key.hasSuffix("1") ? F.d("-0.32") : 0, feeCurrency: "USD",
                source: "statement", importKey: key))
        }
        let feeKey = "t212:v1:fee:2030-02-01T12:00:15:ZZA:1:EUR-0.10#1"
        ctx.insert(BrokerEvent(
            id: CoreLogic.BrokerEvents.recordId(accountId: account.id, importKey: feeKey), account: account, kind: "fee",
            occurredAt: F.at("2030-02-01T12:00:15Z"), instrumentKey: "ZZA", ticker: "ZZA", amount: F.d("-0.10"),
            currency: "EUR", amountEur: F.d("-0.10"), source: "statement", importKey: feeKey))
        try ctx.save()
        let fake = FakeTrading212(transactions: ["": F.page([
            F.transaction("fee-1", "2030-02-01T12:00:03Z", type: "FEE", amount: "-0.10"),
            F.transaction("cv-1f", "2030-02-01T09:00:00Z", type: "FEE", amount: "-0.32", currency: "USD"),
            F.transaction("CV00000001", "2030-02-01T09:00:00Z", type: "DEPOSIT", amount: "216.00", currency: "USD"),
            F.transaction("cv-1w", "2030-02-01T09:00:00Z", type: "WITHDRAW", amount: "-200.00"),
            F.transaction("cv-2d", "2030-01-31T08:00:01Z", type: "DEPOSIT", amount: "53.90", currency: "USD"),
            F.transaction("cv-2w", "2030-01-31T08:00:01Z", type: "WITHDRAW", amount: "-50.00"),
        ])])
        let report = try await Sync.verify(account: account, source: fake, in: ctx, now: now) { _ in }

        let transactions = report.transactions
        XCTAssertEqual(transactions.conversions, 2)
        XCTAssertEqual(transactions.conversionsMatched, 1)
        XCTAssertEqual(transactions.unmatched, ["conversion": 1])
        XCTAssertEqual(transactions.nearMisses, ["conversion": 1])
        XCTAssertEqual(transactions.referencesNamingStatementConversions, 1)
        XCTAssertEqual(transactions.refused, 0)
        XCTAssertEqual(transactions.matchedFeesWithinAMinute, 1, "an ADR fee the API times seconds before its row")
        let json = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        XCTAssertFalse(json.contains("CV0") || json.contains("cv-"), "counts only")
    }

    // A row the fill's ID names with other units is a change, in the whole history as in the sync's window.
    func test_aFillWhoseStatementRowDiffers_isCountedAsChanged() async throws {
        let (ctx, account) = try setUp()
        let fake = FakeTrading212(orders: ["": F.page([
            F.fill("8000000004", "2030-02-01T06:00:00Z", side: "BUY", type: "STOCK_SPLIT", units: "45", net: "0"),
            F.fill("8000000003", "2030-02-01T06:00:00Z", side: "SELL", type: "STOCK_SPLIT", units: "4.5", net: "0"),
            F.fill("0000000778", "2030-01-29T10:00:00Z", units: "1.5", net: "-41.00"),
        ])])
        let report = try await Sync.verify(account: account, source: fake, in: ctx, now: now) { _ in }

        XCTAssertEqual(report.orders.changed, 1)
        XCTAssertEqual(report.orders.matchedByStatementKeyForm, [:])
        XCTAssertEqual(report.orders.syncWindowChanged, 1)
        XCTAssertEqual(report.orders.syncRefuses, true)
    }
}
