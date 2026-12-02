import XCTest
import SwiftData
@testable import CoreIntegrations
@testable import CoreLogic
@testable import CoreModel

// Following a Trading 212 account's history from the API when it touches a wallet other than the euro one
// (D26): items valued at the ECB rate of their day as a statement import values them, conversions read from
// their cash movements, and matched both ways with statements. Invented rates, rows and items only; 25 January
// 2030 is a Friday.
@MainActor
final class Trading212ForeignWalletTests: XCTestCase {
    private typealias Sync = CoreLogic.Trading212Sync
    private typealias B = CoreLogic.BrokerEvents
    private typealias S = Trading212Statement
    private typealias F = FakeTrading212
    private let now = F.at("2030-02-15T12:00:00Z")

    private static let usdRates = [
        "2030-01-02": "1.0700", "2030-01-03": "1.0750", "2030-01-04": "1.0800", "2030-01-07": "1.0820",
        "2030-01-08": "1.0840", "2030-01-09": "1.0860", "2030-01-10": "1.0880", "2030-01-11": "1.0900",
        "2030-01-14": "1.0910", "2030-01-21": "1.0800", "2030-01-22": "1.0810", "2030-01-23": "1.0820",
        "2030-01-24": "1.0830", "2030-01-25": "1.0856", "2030-01-28": "1.0870", "2030-02-14": "1.0900",
        "2030-02-15": "1.0911",
    ]

    // The ECB's 90 days as published by the end of `day`.
    private func published(through day: String) -> String {
        FakeECB.usd(Self.usdRates.filter { $0.key <= day })
    }

    private func makeAccount(_ ctx: ModelContext) throws -> Account {
        let group = AccountGroup(name: "Invest", kind: .investment)
        ctx.insert(group)
        let account = Account(group: group, externalId: "t212", type: .broker, institution: "Broker", name: "Stocks",
                              currency: "EUR", liveValueSource: "t212")
        ctx.insert(account)
        try ctx.save()
        return account
    }

    // The statements end with the interest of 21 January, all in euros.
    private func setUp() throws -> (ModelContext, Account) {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        func add(_ kind: BrokerEventKind, _ when: String, ticker: String? = nil, units: String? = nil, amount: String, key: String) {
            ctx.insert(BrokerEvent(
                id: B.recordId(accountId: account.id, importKey: key), account: account, kind: kind.rawValue,
                occurredAt: F.at(when), instrumentKey: ticker, ticker: ticker, isin: ticker == nil ? nil : F.isinA,
                units: units.map(F.d), amount: F.d(amount), currency: "EUR", amountEur: F.d(amount), source: "statement",
                importKey: key))
        }
        add(.deposit, "2030-01-02T09:00:00Z", amount: "1000.00", key: "t212:v1:00000000-aaaa-4000-8000-000000000001")
        add(.buy, "2030-01-03T14:30:15Z", ticker: "ZZA", units: "2.5", amount: "-100.00", key: "t212:v1:EOF0000000001")
        add(.dividend, "2030-01-20T10:00:00Z", ticker: "ZZA", units: "2.5", amount: "0.85",
            key: "t212:v1:dividend:2030-01-20T10:00:00:ZZA:2.5:EUR0.85#1")
        add(.interest, "2030-01-21T03:00:00Z", amount: "0.03", key: "t212:v1:00000000-bbbb-4000-8000-000000000002")
        try ctx.save()
        return (ctx, account)
    }

    // The statement imported from the Mac, at the rates the Mac picks from the same ECB file.
    @discardableResult
    private func importStatement(_ rows: [S.Row], xml: String, into account: Account, _ ctx: ModelContext) throws -> B.ImportSummary {
        let csv = S.csv(S.newer, rows)
        let rates = B.dayRates(for: try B.ratesNeeded(csvs: [csv]), from: FX.parseEcbXml(xml))
        return try B.importStatements(csvs: [csv], ecbRates: rates, into: account, in: ctx, now: now)
    }

    private func run(_ fake: FakeTrading212, _ ecb: FakeECB, _ account: Account, _ ctx: ModelContext,
                     cache: inout CoreLogic.Trading212Cache, at time: Date? = nil) async -> Sync.Outcome {
        await Sync.run(account: account, source: fake, ecb: ecb, cache: &cache, store: MemoryTrading212Cache(), in: ctx,
                       now: time ?? now)
    }

    private func apiEvents(_ ctx: ModelContext) throws -> [BrokerEvent] {
        try ctx.fetch(FetchDescriptor<BrokerEvent>()).filter { $0.source == "api" }
            .sorted { ($0.occurredAt, $0.importKey) < ($1.occurredAt, $1.importKey) }
    }

    private func event(_ ctx: ModelContext, _ key: String) throws -> BrokerEvent {
        try XCTUnwrap(try ctx.fetch(FetchDescriptor<BrokerEvent>()).first { $0.importKey == key }, key)
    }

    private func conversion(_ prefix: String, _ when: String, from: (String, String), to: (String, String),
                            fee: (String, String)?) -> [Trading212Transaction] {
        [F.transaction("\(prefix)w", when, type: "WITHDRAW", amount: "-\(from.0)", currency: from.1),
         F.transaction("\(prefix)d", when, type: "DEPOSIT", amount: to.0, currency: to.1)]
            + (fee.map { [F.transaction("\(prefix)f", when, type: "FEE", amount: "-\($0.0)", currency: $0.1)] } ?? [])
    }

    // MARK: - Items in another wallet

    func test_aUSDFillInterestAndDividend_areSavedWithTheirEuroAmountAndRate() async throws {
        let (ctx, account) = try setUp()
        let fake = FakeTrading212(
            orders: ["": F.page([F.fill("8000000030", "2030-01-24T15:00:00Z", units: "1", net: "-54.30", wallet: "USD")])],
            dividends: ["": F.page([F.dividend("div-u1", "2030-01-28T00:00:00Z", amount: "0.50", currency: "USD")])],
            transactions: ["": F.page([F.transaction("int-u1", "2030-01-25T03:00:00Z", type: "INTEREST_ON_FREE_CASH",
                                                     amount: "0.37", currency: "USD")])])
        let ecb = FakeECB(ninetyDays: published(through: "2030-01-28"))
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, ecb, account, ctx, cache: &cache)

        XCTAssertTrue(outcome.endpoints.allSatisfy { $0.inserted == 1 && $0.refused == nil && $0.waiting == 0 })
        let buy = try event(ctx, "t212:v1:fill:8000000030")
        XCTAssertEqual(buy.currency, "USD")
        XCTAssertEqual(buy.amount, F.d("-54.30"))
        XCTAssertEqual(buy.amountEur, F.d("-50.14"), "54.30 ÷ 1.0830 = 50.1385…, in cents half up")
        XCTAssertEqual(buy.fxRateUsed, F.d("1.0830"))
        let interest = try event(ctx, "t212:v1:int-u1")
        XCTAssertEqual(interest.amountEur, F.d("0.34"))
        XCTAssertEqual(interest.fxRateUsed, F.d("1.0856"))
        let dividend = try event(ctx, "t212:v1:div:div-u1")
        XCTAssertEqual(dividend.currency, "USD")
        XCTAssertEqual(dividend.amountEur, F.d("0.46"))
        XCTAssertEqual(dividend.fxRateUsed, F.d("1.0870"))
        // One fetch serves every endpoint, and stays on the device.
        let asked = await ecb.asked
        XCTAssertEqual(asked, [.ninetyDays])
        XCTAssertEqual(cache.ecbRates?.newest, FX.isoDayToDate("2030-01-28"))
    }

    // An item of a day the ECB hasn't published yet waits, and so does everything after it, so the next run reads
    // it again. Saved later, it has the euros the Mac's import would give the statement row.
    func test_anItemTheECBHasntPublishedARateForYet_waitsWithWhatFollows_thenGetsTheMacsEuros() async throws {
        let (ctx, account) = try setUp()
        let fake = FakeTrading212(transactions: ["": F.page([
            F.transaction("tx-b", "2030-02-15T09:00:00Z", type: "DEPOSIT", amount: "50.00"),
            F.transaction("int-u2", "2030-02-15T03:00:00Z", type: "INTEREST_ON_FREE_CASH", amount: "0.37", currency: "USD"),
            F.transaction("tx-a", "2030-02-14T10:00:00Z", type: "DEPOSIT", amount: "200.00"),
        ])])
        let ecb = FakeECB(ninetyDays: published(through: "2030-02-14"))
        var cache = CoreLogic.Trading212Cache()
        let first = await run(fake, ecb, account, ctx, cache: &cache)

        let transactions = try XCTUnwrap(first.endpoint(.transactions))
        XCTAssertNil(transactions.refused)
        XCTAssertEqual(transactions.inserted, 1)
        XCTAssertEqual(transactions.waiting, 2)
        XCTAssertEqual(transactions.waitingFor, "the ECB's USD rate of 15 Feb")
        XCTAssertFalse(transactions.waitingIsUnusual, "waiting for the day's publication is routine")
        XCTAssertEqual(try apiEvents(ctx).map(\.importKey), ["t212:v1:tx-a"])

        // Published now, but asked again only an hour after the last fetch.
        await ecb.set(ninetyDays: published(through: "2030-02-15"))
        let soon = await run(fake, ecb, account, ctx, cache: &cache, at: now.addingTimeInterval(30 * 60))
        XCTAssertEqual(soon.endpoint(.transactions)?.waiting, 2)
        let later = await run(fake, ecb, account, ctx, cache: &cache, at: now.addingTimeInterval(6 * 3600))
        XCTAssertEqual(later.endpoint(.transactions)?.inserted, 2)
        XCTAssertEqual(later.endpoint(.transactions)?.waiting, 0)
        let asked = await ecb.asked
        XCTAssertEqual(asked, [.ninetyDays, .ninetyDays])

        let saved = try event(ctx, "t212:v1:int-u2")
        let other = try makeAccount(ctx)
        try importStatement([["Action": "Interest on cash", "time": "2030-02-15 03:00:00", "ID": "00000000-dddd-4000-8000-000000000009",
                              "Total": "0.37", "Currency (Total)": "USD"]],
                            xml: published(through: "2030-02-15"), into: other, ctx)
        let mac = try XCTUnwrap(try ctx.fetch(FetchDescriptor<BrokerEvent>()).first { $0.account?.id == other.id })
        XCTAssertEqual(saved.amountEur, F.d("0.34"))
        XCTAssertEqual(saved.amountEur, mac.amountEur)
        XCTAssertEqual(saved.fxRateUsed, mac.fxRateUsed)
    }

    // On one account: the sync waits on a dollar item, the Mac imports a statement covering it once the ECB has published
    // its day, and the next sync finds it saved, with the euros the phone would have given it.
    func test_anItemTheSyncWaitedOn_thatAStatementThenBrings_isMatchedNextTime() async throws {
        let (ctx, account) = try setUp()
        let deposit = "00000000-dddd-4000-8000-000000000001", interest = "00000000-dddd-4000-8000-000000000002"
        let fake = FakeTrading212(transactions: ["": F.page([
            F.transaction(interest, "2030-02-15T03:00:00Z", type: "INTEREST_ON_FREE_CASH", amount: "0.37", currency: "USD"),
            F.transaction(deposit, "2030-02-14T10:00:00Z", type: "DEPOSIT", amount: "200.00"),
        ])])
        let ecb = FakeECB(ninetyDays: published(through: "2030-02-14"))
        var cache = CoreLogic.Trading212Cache()
        let first = await run(fake, ecb, account, ctx, cache: &cache)
        XCTAssertEqual(first.endpoint(.transactions)?.inserted, 1)
        XCTAssertEqual(first.endpoint(.transactions)?.waiting, 1)

        let summary = try importStatement([
            ["Action": "Deposit", "time": "2030-02-14 10:00:00", "ID": deposit, "Total": "200.00", "Currency (Total)": "EUR"],
            ["Action": "Interest on cash", "time": "2030-02-15 03:00:00", "ID": interest, "Total": "0.37", "Currency (Total)": "USD"],
        ], xml: published(through: "2030-02-15"), into: account, ctx)
        XCTAssertEqual(summary.counts.map { "\($0.kind.rawValue) \($0.new)/\($0.alreadySaved)" }, ["interest 1/0", "deposit 0/1"])

        await ecb.set(ninetyDays: published(through: "2030-02-15"))
        let next = await run(fake, ecb, account, ctx, cache: &cache, at: F.at("2030-02-15T18:00:00Z"))
        XCTAssertNil(next.endpoint(.transactions)?.refused)
        XCTAssertEqual(next.endpoint(.transactions)?.inserted, 0)
        XCTAssertEqual(next.endpoint(.transactions)?.alreadySaved, 2)
        XCTAssertEqual(next.endpoint(.transactions)?.waiting, 0)
        let saved = try ctx.fetch(FetchDescriptor<BrokerEvent>()).filter { $0.kind == "interest" && $0.currency == "USD" }
        XCTAssertEqual(saved.map(\.source), ["statement"], "once")
        XCTAssertEqual(saved.first?.amountEur, F.d("0.34"), "0.37 ÷ 1.0911, as the phone values it")
        XCTAssertEqual(saved.first?.fxRateUsed, F.d("1.0911"))
    }

    // A Saturday has no rate of its own: it takes Friday's once Monday's publication shows none came between.
    func test_aWeekendItem_takesFridaysRate_onceALaterPublicationExists() async throws {
        let (ctx, account) = try setUp()
        let fake = FakeTrading212(transactions: ["": F.page([
            F.transaction("int-u3", "2030-01-26T03:00:00Z", type: "INTEREST_ON_FREE_CASH", amount: "0.37", currency: "USD"),
        ])])
        let ecb = FakeECB(ninetyDays: published(through: "2030-01-25"))
        var cache = CoreLogic.Trading212Cache()
        let friday = await run(fake, ecb, account, ctx, cache: &cache, at: F.at("2030-01-26T12:00:00Z"))
        XCTAssertEqual(friday.endpoint(.transactions)?.waitingFor, "the ECB's USD rate of 26 Jan")
        XCTAssertEqual(friday.endpoint(.transactions)?.waitingIsUnusual, false)
        XCTAssertTrue(try apiEvents(ctx).isEmpty)

        await ecb.set(ninetyDays: published(through: "2030-01-28"))
        let monday = await run(fake, ecb, account, ctx, cache: &cache, at: F.at("2030-01-28T17:00:00Z"))
        XCTAssertEqual(monday.endpoint(.transactions)?.inserted, 1)
        let saved = try event(ctx, "t212:v1:int-u3")
        XCTAssertEqual(saved.fxRateUsed, F.d("1.0856"), "Friday's")
        XCTAssertEqual(saved.amountEur, F.d("0.34"))
    }

    // Kept rates that predate the item and a fetch that fails: the item waits for the fetch, which is named, never for a
    // publication that may be out already.
    func test_aFailedFetch_isWhatTheItemWaitsFor_evenWithOlderRatesKept() async throws {
        let (ctx, account) = try setUp()
        let fake = FakeTrading212(transactions: ["": F.page([
            F.transaction("int-u2", "2030-02-15T03:00:00Z", type: "INTEREST_ON_FREE_CASH", amount: "0.37", currency: "USD"),
        ])])
        var cache = CoreLogic.Trading212Cache()
        cache.ecbRates = CoreLogic.ECBRates(parsed: FX.parseEcbXml(published(through: "2030-02-14")), keeping: ["USD"],
                                            fetchedAt: F.at("2030-02-15T09:00:00Z"))
        let outcome = await run(fake, FakeECB(), account, ctx, cache: &cache, at: F.at("2030-02-15T17:00:00Z"))

        let transactions = try XCTUnwrap(outcome.endpoint(.transactions))
        XCTAssertEqual(transactions.waiting, 1)
        XCTAssertEqual(transactions.waitingFor?.hasPrefix("the ECB's rates, which couldn't be fetched ("), true)
        XCTAssertTrue(transactions.waitingIsUnusual)
    }

    // Longer than the ECB ever goes without publishing (Easter's Friday to Tuesday), a wait is worth naming.
    func test_aWaitLongerThanTheECBsLongestGap_isUnusual() async throws {
        let (ctx, account) = try setUp()
        let fake = FakeTrading212(transactions: ["": F.page([
            F.transaction("int-u4", "2030-02-11T03:00:00Z", type: "INTEREST_ON_FREE_CASH", amount: "0.37", currency: "USD"),
        ])])
        var cache = CoreLogic.Trading212Cache()
        let ecb = FakeECB(ninetyDays: FakeECB.usd(["2030-02-07": "1.0890", "2030-02-08": "1.0895"]))
        let outcome = await run(fake, ecb, account, ctx, cache: &cache, at: F.at("2030-02-16T09:00:00Z"))

        XCTAssertEqual(outcome.endpoint(.transactions)?.waitingFor, "the ECB's USD rate of 11 Feb")
        XCTAssertEqual(outcome.endpoint(.transactions)?.waitingIsUnusual, true)
    }

    func test_aCurrencyTheECBDoesntPublish_refusesItsEndpoint() async throws {
        let (ctx, account) = try setUp()
        let fake = FakeTrading212(transactions: ["": F.page([
            F.transaction("int-q", "2030-01-25T03:00:00Z", type: "INTEREST_ON_FREE_CASH", amount: "0.37", currency: "ZZQ"),
            F.transaction("tx-a", "2030-01-24T10:00:00Z", type: "DEPOSIT", amount: "200.00"),
        ])])
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, FakeECB(ninetyDays: published(through: "2030-01-28")), account, ctx, cache: &cache)

        XCTAssertEqual(outcome.endpoint(.transactions)?.refused, "the ECB publishes no rate for ZZQ")
        XCTAssertTrue(try apiEvents(ctx).isEmpty)
    }

    // Offline, nothing is valued and nothing after it saved; the next run tries again.
    func test_ratesThatCantBeFetched_leaveTheItemWaiting() async throws {
        let (ctx, account) = try setUp()
        let fake = FakeTrading212(orders: ["": F.page([
            F.fill("8000000030", "2030-01-24T15:00:00Z", units: "1", net: "-54.30", wallet: "USD"),
            F.fill("8000000029", "2030-01-23T15:00:00Z", units: "1", net: "-40.00"),
        ])])
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, FakeECB(), account, ctx, cache: &cache)

        let orders = try XCTUnwrap(outcome.endpoint(.orders))
        XCTAssertNil(orders.refused)
        XCTAssertEqual(orders.inserted, 1)
        XCTAssertEqual(orders.waiting, 1)
        XCTAssertEqual(orders.waitingFor?.hasPrefix("the ECB's rates, which couldn't be fetched"), true)
        XCTAssertTrue(orders.waitingIsUnusual)
        XCTAssertEqual(try apiEvents(ctx).map(\.importKey), ["t212:v1:fill:8000000029"])
    }

    // MARK: - Conversions

    // Trading 212 reports a conversion as a withdrawal and a deposit in the same second, with its fee in the
    // currency received: one conversion event, as a statement saves its row, never money in and out.
    func test_aConversionsCashMovements_areOneConversion_eitherWay() async throws {
        let (ctx, account) = try setUp()
        let fake = FakeTrading212(transactions: ["": F.page(
            conversion("cv-2", "2030-01-25T11:00:00Z", from: ("16.40", "USD"), to: ("15.20", "EUR"), fee: ("0.02", "EUR"))
                + conversion("cv-1", "2030-01-24T10:15:30Z", from: ("1000.00", "EUR"), to: ("1031.77", "USD"), fee: ("1.55", "USD"))
                + [F.transaction("tx-d", "2030-01-23T09:00:00Z", type: "DEPOSIT", amount: "1000.00")])])
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, FakeECB(ninetyDays: published(through: "2030-01-28")), account, ctx, cache: &cache)

        XCTAssertNil(outcome.endpoint(.transactions)?.refused)
        XCTAssertEqual(outcome.endpoint(.transactions)?.inserted, 3)
        XCTAssertEqual(try apiEvents(ctx).map(\.kind), ["deposit", "conversion", "conversion"])

        let toUsd = try event(ctx, "t212:v1:conv:cv-1w+cv-1d")
        XCTAssertEqual(toUsd.occurredAt, F.at("2030-01-24T10:15:30Z"))
        XCTAssertEqual(toUsd.amount, F.d("-1000.00"))
        XCTAssertEqual(toUsd.currency, "EUR")
        XCTAssertEqual(toUsd.amountEur, F.d("-1000.00"))
        XCTAssertEqual(toUsd.fxRateUsed, F.d("1.0830"), "its fee and what it bought are in dollars")
        XCTAssertEqual(toUsd.counterAmount, F.d("1030.22"), "what reached the wallet: the deposit plus its fee")
        XCTAssertEqual(toUsd.counterCurrency, "USD")
        XCTAssertEqual(toUsd.fee, F.d("-1.55"))
        XCTAssertEqual(toUsd.feeCurrency, "USD")
        XCTAssertNil(toUsd.units)

        let toEur = try event(ctx, "t212:v1:conv:cv-2w+cv-2d")
        XCTAssertEqual(toEur.amount, F.d("-16.40"))
        XCTAssertEqual(toEur.currency, "USD")
        XCTAssertEqual(toEur.amountEur, F.d("-15.11"))
        XCTAssertEqual(toEur.fxRateUsed, F.d("1.0856"))
        XCTAssertEqual(toEur.counterAmount, F.d("15.18"))
        XCTAssertEqual(toEur.counterCurrency, "EUR")
        XCTAssertEqual(toEur.fee, F.d("-0.02"))

        let ledger = try CoreLogic.Stocks.ledger(try B.events(for: account, in: ctx))
        XCTAssertEqual(ledger.wallets["USD"], F.d("1013.82"))
        XCTAssertEqual(ledger.wallets["EUR"], F.d("916.06"))
    }

    func test_aConversionWithoutAFee_hasNone() async throws {
        let (ctx, account) = try setUp()
        let fake = FakeTrading212(transactions: ["": F.page(
            conversion("cv-3", "2030-01-24T10:00:00Z", from: ("100.00", "EUR"), to: ("108.30", "USD"), fee: nil))])
        var cache = CoreLogic.Trading212Cache()
        _ = await run(fake, FakeECB(ninetyDays: published(through: "2030-01-28")), account, ctx, cache: &cache)

        let saved = try event(ctx, "t212:v1:conv:cv-3w+cv-3d")
        XCTAssertEqual(saved.counterAmount, F.d("108.30"))
        XCTAssertEqual(saved.fee, 0)
        XCTAssertEqual(saved.feeCurrency, "USD")
    }

    // A conversion saved under its key is that conversion: its cash movements reporting another fee later are a
    // change, never a second conversion.
    func test_aSavedConversionWhoseCashMovementsNowDiffer_refusesItsEndpointAsChanged() async throws {
        let (ctx, account) = try setUp()
        let ecb = FakeECB(ninetyDays: published(through: "2030-01-28"))
        var cache = CoreLogic.Trading212Cache()
        func movements(fee: String) -> FakeTrading212 {
            FakeTrading212(transactions: ["": F.page(
                conversion("cv-1", "2030-01-24T10:15:30Z", from: ("1000.00", "EUR"), to: ("1031.77", "USD"), fee: (fee, "USD")))])
        }
        _ = await run(movements(fee: "1.55"), ecb, account, ctx, cache: &cache)
        let again = await run(movements(fee: "1.56"), ecb, account, ctx, cache: &cache)

        XCTAssertEqual(again.endpoint(.transactions)?.refused,
                       "1 saved under the same key or statement ID differ from what the API reports")
        XCTAssertEqual(try apiEvents(ctx).filter { $0.kind == "conversion" }.map(\.fee), [F.d("-1.55")])
    }

    // Anything that isn't exactly one withdrawal and one deposit in two currencies, one of them euros, with at most
    // one fee in the currency received, refuses the endpoint rather than guess.
    func test_cashMovementsThatDontFormOneConversion_refuseTheEndpoint() async throws {
        let at = "2030-01-24T10:00:00Z"
        let cases: [(String, [Trading212Transaction])] = [
            ("a missing leg", [F.transaction("x-d", at, type: "DEPOSIT", amount: "108.00", currency: "USD")]),
            ("two pairs", conversion("x1-", at, from: ("100.00", "EUR"), to: ("108.00", "USD"), fee: nil)
                + conversion("x2-", at, from: ("50.00", "EUR"), to: ("54.00", "USD"), fee: nil)),
            ("one currency", conversion("x-", at, from: ("10.00", "USD"), to: ("10.00", "USD"), fee: nil)),
            ("a fee in the currency paid", conversion("x-", at, from: ("100.00", "EUR"), to: ("108.00", "USD"), fee: ("0.10", "EUR"))),
            ("two fees", conversion("x-", at, from: ("100.00", "EUR"), to: ("108.00", "USD"), fee: ("0.10", "USD"))
                + [F.transaction("x-f2", at, type: "FEE", amount: "-0.05", currency: "USD")]),
            ("no euros", conversion("x-", at, from: ("100.00", "USD"), to: ("80.00", "ZZD"), fee: nil)),
        ]
        for (name, items) in cases {
            let (ctx, account) = try setUp()
            let fake = FakeTrading212(transactions: ["": F.page(
                [F.transaction("tx-d", "2030-01-25T09:00:00Z", type: "DEPOSIT", amount: "100.00")] + items)])
            var cache = CoreLogic.Trading212Cache()
            let outcome = await run(fake, FakeECB(ninetyDays: published(through: "2030-01-28")), account, ctx, cache: &cache)
            XCTAssertEqual(outcome.endpoint(.transactions)?.refused,
                           "cash movements in another currency on 24 Jan don't form one currency conversion (a withdrawal "
                               + "and a deposit in the same second, one of them in euros, with at most one fee, in the "
                               + "currency received); import a statement covering that day from the Mac", name)
            XCTAssertTrue(try apiEvents(ctx).isEmpty, name)
        }
    }

    // Two conversions in one second the statements cover aren't one conversion, but the statements say what they are:
    // their rows at that second account for every cash movement, so they're already saved, not refused.
    func test_twoConversionsInOneSecondTheStatementsHold_areMatchedTogether() async throws {
        func outcome(statementHoldsBoth: Bool) async throws -> (Sync.EndpointOutcome?, [BrokerEvent]) {
            let ctx = try TransferTestSupport.makeContext()
            let account = try makeAccount(ctx)
            var second = S.toUsd
            second["ID"] = "AB12CD4"
            second["Currency conversion from amount"] = "50.00"
            second["Currency conversion to amount"] = "54.00"
            second["Currency conversion fee"] = "-0.08"
            try importStatement([S.deposit, S.toUsd] + (statementHoldsBoth ? [second] : []) + [S.interestUsd],
                                xml: published(through: "2030-01-28"), into: account, ctx)
            let fake = FakeTrading212(transactions: ["": F.page(
                conversion("c1-", "2030-01-04T10:00:00Z", from: ("200.00", "EUR"), to: ("216.00", "USD"), fee: ("0.32", "USD"))
                    + conversion("c2-", "2030-01-04T10:00:00Z", from: ("50.00", "EUR"), to: ("54.00", "USD"), fee: ("0.08", "USD")))])
            var cache = CoreLogic.Trading212Cache()
            let result = await run(fake, FakeECB(), account, ctx, cache: &cache).endpoint(.transactions)
            return (result, try apiEvents(ctx))
        }
        let (both, saved) = try await outcome(statementHoldsBoth: true)
        XCTAssertNil(both?.refused)
        XCTAssertEqual(both?.alreadySaved, 2)
        XCTAssertTrue(saved.isEmpty)

        let (one, _) = try await outcome(statementHoldsBoth: false)
        XCTAssertEqual(one?.refused, "1 conversion at or before the statements' last row (5 Jan) match no row saved from them")
    }

    // A statement imported after the sync finds the conversion, the dollar fill and the dollar interest the API saved:
    // nothing twice, nothing refused, and no rate needed for them.
    func test_aStatementAfterTheSync_claimsTheConversionAndDollarItemsItSaved() async throws {
        let (ctx, account) = try setUp()
        let fake = FakeTrading212(
            orders: ["": F.page([F.fill("8000000031", "2030-01-24T15:00:05Z", ticker: "ZZB_US_EQ", isin: F.isinB, units: "1",
                                        net: "-100.00", wallet: "USD")])],
            transactions: ["": F.page(
                [F.transaction("int-u1", "2030-01-25T03:00:00Z", type: "INTEREST_ON_FREE_CASH", amount: "0.37", currency: "USD")]
                    + conversion("cv-1", "2030-01-24T10:15:30Z", from: ("1000.00", "EUR"), to: ("1031.77", "USD"), fee: ("1.55", "USD")))])
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, FakeECB(ninetyDays: published(through: "2030-01-28")), account, ctx, cache: &cache)
        XCTAssertEqual(outcome.inserted, 3)

        let rows: [S.Row] = [
            ["Action": "Currency conversion", "time": "2030-01-24 10:15:30", "ID": "CV00000001", "Total": "-1.55",
             "Currency (Total)": "USD", "Currency conversion from amount": "1000.00",
             "Currency (Currency conversion from amount)": "EUR", "Currency conversion to amount": "1031.77",
             "Currency (Currency conversion to amount)": "USD", "Currency conversion fee": "-1.55",
             "Currency (Currency conversion fee)": "USD"],
            ["Action": "Limit buy", "time": "2030-01-24 15:00:00", "ISIN": F.isinB, "Ticker": "ZZB", "Name": "Example B Holdings",
             "ID": "EOF8000000031", "No. of shares": "1.0000000000", "Total": "100.00", "Currency (Total)": "USD"],
            ["Action": "Interest on cash", "time": "2030-01-25 03:00:00", "ID": "00000000-dddd-4000-8000-000000000001",
             "Total": "0.37", "Currency (Total)": "USD"],
        ]
        let summary = try B.importStatements(csvs: [S.csv(S.newer, rows)], ecbRates: [], into: account, in: ctx, now: now)
        XCTAssertEqual(summary.inserted, [])
        XCTAssertEqual(summary.counts.map { "\($0.kind.rawValue) \($0.new)/\($0.alreadySaved)" },
                       ["buy 0/1", "interest 0/1", "conversion 0/1"])
        XCTAssertEqual(try ctx.fetch(FetchDescriptor<BrokerEvent>()).filter { $0.kind == "conversion" }.count, 1)
    }

    // A statement conversion the API saved differently is no new row beside it: refused, like any row the API's
    // events of its kind leave unmatched there.
    func test_aStatementConversionTheAPISavedDifferently_isRefused() async throws {
        let (ctx, account) = try setUp()
        let fake = FakeTrading212(transactions: ["": F.page(
            conversion("cv-1", "2030-01-24T10:15:30Z", from: ("1000.00", "EUR"), to: ("1031.77", "USD"), fee: ("1.55", "USD")))])
        var cache = CoreLogic.Trading212Cache()
        _ = await run(fake, FakeECB(ninetyDays: published(through: "2030-01-28")), account, ctx, cache: &cache)

        let row: S.Row = ["Action": "Currency conversion", "time": "2030-01-24 10:15:30", "ID": "CV00000001",
                          "Currency conversion from amount": "1000.00", "Currency (Currency conversion from amount)": "EUR",
                          "Currency conversion to amount": "1031.77", "Currency (Currency conversion to amount)": "USD",
                          "Currency conversion fee": "-1.56", "Currency (Currency conversion fee)": "USD",
                          "Total": "-1.56", "Currency (Total)": "USD"]
        XCTAssertThrowsError(try importStatement([row], xml: published(through: "2030-01-28"), into: account, ctx)) { error in
            XCTAssertEqual(error as? B.ImportError, .unmatchedByAPI(["t212:v1:CV00000001"]))
        }
    }

    // The other way: the statements hold the conversion, so the API's cash movements for it are already saved.
    func test_aConversionTheStatementsHold_isMatched_notSavedAgain() async throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        try importStatement([S.deposit, S.buyEur, S.toUsd, S.buyUsd, S.interestUsd], xml: published(through: "2030-01-28"),
                            into: account, ctx)
        let fake = FakeTrading212(transactions: ["": F.page(
            [F.transaction("tx-9", "2030-01-08T09:00:00Z", type: "DEPOSIT", amount: "300.00"),
             F.transaction("00000000-bbbb-4000-8000-000000000002", "2030-01-05T03:00:00Z", type: "INTEREST_ON_FREE_CASH",
                           amount: "0.05", currency: "USD")]
                + conversion("cv-0", "2030-01-04T10:00:00Z", from: ("200.00", "EUR"), to: ("216.00", "USD"), fee: ("0.32", "USD")))])
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, FakeECB(), account, ctx, cache: &cache)

        let transactions = try XCTUnwrap(outcome.endpoint(.transactions))
        XCTAssertNil(transactions.refused)
        XCTAssertEqual(transactions.alreadySaved, 2, "the interest by its key, the conversion by its fingerprint")
        XCTAssertEqual(transactions.inserted, 1)
        XCTAssertEqual(try apiEvents(ctx).map(\.importKey), ["t212:v1:tx-9"])
    }

    func test_aConversionTheStatementsHoldWithAnotherFee_refusesTheEndpoint() async throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        try importStatement([S.deposit, S.buyEur, S.toUsd, S.buyUsd, S.interestUsd], xml: published(through: "2030-01-28"),
                            into: account, ctx)
        let fake = FakeTrading212(transactions: ["": F.page(
            conversion("cv-0", "2030-01-04T10:00:00Z", from: ("200.00", "EUR"), to: ("216.00", "USD"), fee: ("0.33", "USD")))])
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, FakeECB(), account, ctx, cache: &cache)

        XCTAssertEqual(outcome.endpoint(.transactions)?.refused,
                       "1 conversion at or before the statements' last row (5 Jan) match no row saved from them")
        XCTAssertTrue(try apiEvents(ctx).isEmpty)
    }

    // MARK: - Where the P&L comes from

    // Statements up to 5 January, then the API: a conversion each way, a dollar buy, dollar interest and a dollar
    // dividend, with dollars still held. The breakdown on the phone values them at the ECB rates the sync fetched,
    // and adds up to the cent with the currency effect explained. Worked through by hand:
    // EUR 1000 − 100 − 200 − 100 + 45 + 45.93 = 690.93; USD 215.68 − 100 + 0.05 + 0.04 + 108.24 − 55 + 0.30 − 50 =
    // 119.31, worth 109.36 at 1.0910. X = 109.36 − 199.70 + 92.59 − 0.05 − 0.04 − 99.85 + 50.64 − 0.28 + 46.00 = −1.33.
    func test_anAccountWithADollarWallet_addsUp_withItsCurrencyEffectExplained() async throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        try importStatement([S.deposit, S.buyEur, S.toUsd, S.buyUsd, S.interestUsd], xml: published(through: "2030-01-14"),
                            into: account, ctx)
        let fake = FakeTrading212(
            orders: ["": F.page([
                F.fill("8000000041", "2030-01-10T11:00:00Z", side: "SELL", units: "1", net: "45.00"),
                F.fill("8000000040", "2030-01-09T15:00:00Z", ticker: "ZZB_US_EQ", isin: F.isinB, units: "0.5", net: "-55.00",
                       wallet: "USD"),
                F.fill("0000000002", "2030-01-04T15:00:00Z", ticker: "ZZB_US_EQ", isin: F.isinB, units: "1", net: "-100.00",
                       wallet: "USD"),
                F.fill("0000000001", "2030-01-03T14:30:15Z", units: "2.5", net: "-100.00"),
            ])],
            dividends: ["": F.page([F.dividend("div-u1", "2030-01-10T00:00:00Z", ticker: "ZZB_US_EQ", isin: F.isinB,
                                               amount: "0.30", currency: "USD")])],
            transactions: ["": F.page(
                conversion("c3", "2030-01-11T10:00:00Z", from: ("50.00", "USD"), to: ("46.00", "EUR"), fee: ("0.07", "EUR"))
                    + conversion("c2", "2030-01-08T10:00:00Z", from: ("100.00", "EUR"), to: ("108.40", "USD"), fee: ("0.16", "USD"))
                    + [F.transaction("int-8", "2030-01-08T03:00:00Z", type: "INTEREST_ON_FREE_CASH", amount: "0.04", currency: "USD"),
                       F.transaction("00000000-bbbb-4000-8000-000000000002", "2030-01-05T03:00:00Z", type: "INTEREST_ON_FREE_CASH",
                                     amount: "0.05", currency: "USD")]
                    + conversion("c1", "2030-01-04T10:00:00Z", from: ("200.00", "EUR"), to: ("216.00", "USD"), fee: ("0.32", "USD"))
                    + [F.transaction("00000000-aaaa-4000-8000-000000000001", "2030-01-02T09:00:00Z", type: "DEPOSIT",
                                     amount: "1000.00")])])
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, FakeECB(ninetyDays: published(through: "2030-01-14")), account, ctx, cache: &cache,
                                at: F.at("2030-01-14T18:00:00Z"))
        XCTAssertTrue(outcome.endpoints.allSatisfy { $0.refused == nil && $0.waiting == 0 })
        XCTAssertEqual(outcome.inserted, 6)

        cache.add(CoreLogic.T212Reading(
            takenAt: F.at("2030-01-14T12:00:00Z"), summary: .init(total: F.d("1020.29"), cash: F.d("800.29"), invested: nil),
            positions: [
                .init(apiTicker: "ZZA_US_EQ", isin: F.isinA, name: "Example A", currency: "USD", quantity: F.d("1.5"),
                      averagePricePaid: nil, currentPrice: nil, currentValueEur: F.d("70.00"), totalCostEur: nil),
                .init(apiTicker: "ZZB_US_EQ", isin: F.isinB, name: "Example B", currency: "USD", quantity: F.d("1.5"),
                      averagePricePaid: nil, currentPrice: nil, currentValueEur: F.d("150.00"), totalCostEur: nil),
            ]))
        let holdings = try XCTUnwrap(CoreLogic.Stocks.holdings(for: account, cache: cache, pnlEur: F.d("20.29"),
                                                               costBasisEur: F.d("1000.00"), in: ctx))
        let b = try XCTUnwrap(holdings.breakdown, holdings.problem ?? "")
        XCTAssertEqual(b.wallets, ["EUR": F.d("690.93"), "USD": F.d("119.31")])
        XCTAssertEqual(b.walletsEur["USD"], F.d("109.36"))
        XCTAssertEqual(b.ratesUsed["USD"]?.rate, F.d("1.0910"))
        XCTAssertEqual(b.unrealisedEur, F.d("16.77"))
        XCTAssertEqual(b.realisedEur, F.d("5.00"))
        XCTAssertEqual(b.dividendsEur, F.d("0.28"))
        XCTAssertEqual(b.interestEur, F.d("0.09"))
        XCTAssertEqual(b.feesEur, F.d("0.52"), "the conversion fees: 0.30 + 0.15 + 0.07")
        XCTAssertEqual(b.currencyEur, F.d("-1.33"))
        XCTAssertEqual(b.netPaidInEur, F.d("1000.00"), "conversions are no money in or out")
        XCTAssertEqual(b.paidInEur, 0)
        XCTAssertEqual(b.cashCheckEur, 0)
        XCTAssertEqual(b.notExplainedEur, 0)
        XCTAssertEqual(b.failing, [])
        XCTAssertTrue(b.addsUp)
    }
}
