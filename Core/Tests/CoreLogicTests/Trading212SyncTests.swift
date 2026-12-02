import XCTest
import SwiftData
@testable import CoreIntegrations
@testable import CoreLogic
@testable import CoreModel

// Following a Trading 212 account's history from the API after its statements (D23). Invented
// statement rows and API items only.
@MainActor
final class Trading212SyncTests: XCTestCase {
    private typealias Sync = CoreLogic.Trading212Sync
    private typealias F = FakeTrading212
    private let now = F.at("2030-02-15T12:00:00Z")

    private func makeAccount(_ ctx: ModelContext) throws -> Account {
        let group = AccountGroup(name: "Invest", kind: .investment)
        ctx.insert(group)
        let account = Account(group: group, externalId: "t212", type: .broker, institution: "Broker", name: "Stocks",
                              currency: "EUR", liveValueSource: "t212")
        ctx.insert(account)
        try ctx.save()
        return account
    }

    // The statements end with the interest of 21 January.
    private func importStatements(_ ctx: ModelContext, _ account: Account) throws {
        func add(_ kind: BrokerEventKind, _ when: String, ticker: String? = nil, isin: String? = nil, units: String? = nil,
                 amount: String, key: String) {
            ctx.insert(BrokerEvent(
                id: CoreLogic.BrokerEvents.recordId(accountId: account.id, importKey: key), account: account,
                kind: kind.rawValue, occurredAt: F.at(when), instrumentKey: ticker, ticker: ticker, isin: isin,
                units: units.map(F.d), amount: F.d(amount), currency: "EUR", amountEur: F.d(amount), source: "statement",
                importKey: key))
        }
        add(.deposit, "2030-01-02T09:00:00Z", amount: "1000.00", key: "t212:v1:00000000-aaaa-4000-8000-000000000001")
        add(.buy, "2030-01-03T14:30:15Z", ticker: "ZZA", isin: F.isinA, units: "2.5", amount: "-100.00", key: "t212:v1:EOF0000000001")
        add(.dividend, "2030-01-20T10:00:00Z", ticker: "ZZA", isin: F.isinA, units: "2.5", amount: "0.85",
            key: "t212:v1:dividend:2030-01-20T10:00:00:ZZA:2.5:EUR0.85#1")
        add(.interest, "2030-01-21T03:00:00Z", amount: "0.03", key: "t212:v1:00000000-bbbb-4000-8000-000000000002")
        try ctx.save()
    }

    private func setUp(_ fake: FakeTrading212) throws -> (ModelContext, Account) {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        try importStatements(ctx, account)
        return (ctx, account)
    }

    private func run(_ fake: FakeTrading212, _ account: Account, _ ctx: ModelContext,
                     cache: inout CoreLogic.Trading212Cache, store: MemoryTrading212Cache = MemoryTrading212Cache()) async -> Sync.Outcome {
        // Euros only here: offline, an item in another wallet would wait (Trading212ForeignWalletTests).
        await Sync.run(account: account, source: fake, ecb: FakeECB(), cache: &cache, store: store, in: ctx, now: now)
    }

    private func apiEvents(_ ctx: ModelContext) throws -> [BrokerEvent] {
        try ctx.fetch(FetchDescriptor<BrokerEvent>()).filter { $0.source == "api" }.sorted { $0.occurredAt < $1.occurredAt }
    }

    // Overlapping items matched by fingerprint and key, new ones after the statements saved.
    private func overlappingAndNew() -> FakeTrading212 {
        FakeTrading212(
            orders: ["": F.page([
                F.fill("8000000002", "2030-01-25T15:00:00.250Z", units: "1.2500000001", net: "-52.10"),
                // The statement's buy, reported a fraction of a second later.
                F.fill("8000000001", "2030-01-03T14:30:15.400Z", units: "2.5", net: "-100.00"),
            ])],
            dividends: ["": F.page([
                F.dividend("div-2", "2030-01-30T00:00:00Z", amount: "1.20"),
                // Paid on the statement row's UTC day.
                F.dividend("div-1", "2030-01-20T00:00:00Z", amount: "0.85"),
            ])],
            transactions: ["": F.page([
                F.transaction("tx-3", "2030-01-27T03:00:00Z", type: "INTEREST_ON_FREE_CASH", amount: "0.04"),
                F.transaction("tx-2", "2030-01-26T09:00:00Z", type: "DEPOSIT", amount: "200.00"),
                // The statement's own ID.
                F.transaction("00000000-bbbb-4000-8000-000000000002", "2030-01-21T03:00:00Z",
                              type: "INTEREST_ON_FREE_CASH", amount: "0.03"),
            ])])
    }

    func test_itemsAfterTheStatementsAreSaved_andOverlapIsMatchedByFingerprintAndKey() async throws {
        let fake = overlappingAndNew()
        let (ctx, account) = try setUp(fake)
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        XCTAssertEqual(outcome.endpoint(.orders)?.inserted, 1)
        XCTAssertEqual(outcome.endpoint(.orders)?.alreadySaved, 1)
        XCTAssertEqual(outcome.endpoint(.dividends)?.inserted, 1)
        XCTAssertEqual(outcome.endpoint(.dividends)?.alreadySaved, 1)
        XCTAssertEqual(outcome.endpoint(.transactions)?.inserted, 2)
        XCTAssertEqual(outcome.endpoint(.transactions)?.alreadySaved, 1)
        XCTAssertTrue(outcome.endpoints.allSatisfy { $0.refused == nil && $0.unfinished == nil && $0.missingScope == nil })

        let saved = try apiEvents(ctx)
        XCTAssertEqual(saved.map(\.kind), ["buy", "deposit", "interest", "dividend"])
        let buy = saved[0]
        XCTAssertEqual(buy.importKey, "t212:v1:fill:8000000002")
        XCTAssertEqual(buy.id, CoreLogic.BrokerEvents.recordId(accountId: account.id, importKey: buy.importKey))
        XCTAssertEqual(buy.instrumentKey, "ZZA", "the API's instrument takes the statement's key through its ISIN")
        XCTAssertEqual(buy.ticker, "ZZA_US_EQ")
        XCTAssertEqual(buy.units, F.d("1.2500000001"))
        XCTAssertEqual(buy.amount, F.d("-52.10"))
        XCTAssertEqual(buy.amountEur, F.d("-52.10"))
        XCTAssertEqual(buy.occurredAt, F.at("2030-01-25T15:00:00Z"), "to the second")
        XCTAssertEqual(buy.account?.id, account.id)
        XCTAssertEqual(saved[1].importKey, "t212:v1:tx-2")
        XCTAssertEqual(saved[1].amount, 200)
        XCTAssertEqual(saved[3].importKey, "t212:v1:div:div-2")
        XCTAssertEqual(saved[3].instrumentKey, "ZZA")

        // The ledger reads them with the statement's events.
        let ledger = try CoreLogic.Stocks.ledger(try CoreLogic.BrokerEvents.events(for: account, in: ctx))
        XCTAssertEqual(ledger.position("ZZA")?.units, F.d("3.7500000001"))

        // Again: the new items are saved by key now, and 3 January is beyond the week before 25 January.
        let again = await run(fake, account, ctx, cache: &cache)
        XCTAssertEqual(again.inserted, 0)
        XCTAssertEqual(again.endpoint(.orders)?.alreadySaved, 1)
        XCTAssertNil(again.endpoint(.orders)?.refused)
        XCTAssertEqual(try apiEvents(ctx).count, 4)
    }

    // A statement trade of ZZA keyed as the import keys it: its ID is "EOF" and the API's fill id.
    private func addStatementTrade(_ ctx: ModelContext, _ account: Account, _ kind: BrokerEventKind, _ when: String,
                                   units: String, amount: String, id: String) throws {
        let key = "t212:v1:\(id)"
        ctx.insert(BrokerEvent(
            id: CoreLogic.BrokerEvents.recordId(accountId: account.id, importKey: key), account: account, kind: kind.rawValue,
            occurredAt: F.at(when), instrumentKey: "ZZA", ticker: "ZZA", isin: F.isinA, units: F.d(units), amount: F.d(amount),
            currency: "EUR", amountEur: F.d(amount), source: "statement", importKey: key))
        try ctx.save()
    }

    // A limit buy's statement row is timed when the order was placed and its API fill when it filled, minutes
    // later, inside the window: the row's ID names the fill, so the sale after the statements is still saved.
    func test_aLimitBuyFilledMinutesAfterItsStatementRow_isMatchedByTheStatementsID_andANewerSaleIsSaved() async throws {
        let fake = FakeTrading212(orders: ["": F.page([
            F.fill("8000000021", "2030-01-28T16:00:00Z", side: "SELL", units: "1", net: "45.00"),
            F.fill("8000000020", "2030-01-18T10:06:40Z", units: "1.5", net: "-60.00"),
        ])])
        let (ctx, account) = try setUp(fake)
        try addStatementTrade(ctx, account, .buy, "2030-01-18T10:00:00Z", units: "1.5", amount: "-60.00", id: "EOF8000000020")
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        let orders = try XCTUnwrap(outcome.endpoint(.orders))
        XCTAssertNil(orders.refused)
        XCTAssertEqual(orders.alreadySaved, 1)
        XCTAssertEqual(orders.inserted, 1)
        XCTAssertEqual(try apiEvents(ctx).map(\.importKey), ["t212:v1:fill:8000000021"])

        let again = await run(fake, account, ctx, cache: &cache)
        XCTAssertNil(again.endpoint(.orders)?.refused)
        XCTAssertEqual(again.inserted, 0)
    }

    func test_aMarketFillASecondOffItsStatementRow_isMatchedByTheStatementsID() async throws {
        let fake = FakeTrading212(orders: ["": F.page([F.fill("8000000022", "2030-01-18T10:00:01Z", units: "2", net: "-80.00")])])
        let (ctx, account) = try setUp(fake)
        try addStatementTrade(ctx, account, .buy, "2030-01-18T10:00:00Z", units: "2", amount: "-80.00", id: "EOF8000000022")
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        XCTAssertNil(outcome.endpoint(.orders)?.refused)
        XCTAssertEqual(outcome.endpoint(.orders)?.alreadySaved, 1)
        XCTAssertTrue(try apiEvents(ctx).isEmpty)
    }

    // The row the fill's ID names is that fill, so other units or cash is a change, never a new trade.
    func test_aFillWhoseStatementRowHasOtherUnitsOrCash_refusesItsEndpointAsChanged() async throws {
        func orders(units: String, net: String) async throws -> Sync.EndpointOutcome? {
            let fake = FakeTrading212(orders: ["": F.page([
                F.fill("8000000021", "2030-01-28T16:00:00Z", side: "SELL", units: "1", net: "45.00"),
                F.fill("8000000020", "2030-01-18T10:06:40Z", units: units, net: net),
            ])])
            let (ctx, account) = try setUp(fake)
            try addStatementTrade(ctx, account, .buy, "2030-01-18T10:00:00Z", units: "1.5", amount: "-60.00", id: "EOF8000000020")
            var cache = CoreLogic.Trading212Cache()
            let outcome = await run(fake, account, ctx, cache: &cache).endpoint(.orders)
            XCTAssertTrue(try apiEvents(ctx).isEmpty)
            return outcome
        }
        let message = "1 saved under the same key or statement ID differ from what the API reports"
        let units = try await orders(units: "1.6", net: "-60.00")
        XCTAssertEqual(units?.refused, message)
        XCTAssertEqual(units?.inserted, 0)
        let cash = try await orders(units: "1.5", net: "-60.01")
        XCTAssertEqual(cash?.refused, message)
        XCTAssertEqual(cash?.inserted, 0)
    }

    // The import saves a split leg with no cash, whatever market value the statement prints in Total, and the
    // API's legs carry none either: a leg is the row its ID names by kind and units. Seconds after the statements'
    // last row, the legs would otherwise be saved a second time.
    func test_aSplitsFills_matchTheImportedLegsTheirIDsName() async throws {
        typealias S = Trading212Statement
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        try CoreLogic.BrokerEvents.importStatements(
            csvs: [S.csv(S.newer, [S.deposit, S.buyEur, S.splitClose, S.splitOpen])], ecbRates: [], into: account, in: ctx,
            now: now)
        let fake = FakeTrading212(orders: ["": F.page([
            F.fill("0000000004", "2030-02-01T06:00:05Z", side: "BUY", type: "STOCK_SPLIT", units: "25", net: "0", wallet: "USD"),
            F.fill("0000000003", "2030-02-01T06:00:05Z", side: "SELL", type: "STOCK_SPLIT", units: "-2.5", net: "0", wallet: "USD"),
        ])])
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        XCTAssertNil(outcome.endpoint(.orders)?.refused)
        XCTAssertEqual(outcome.endpoint(.orders)?.alreadySaved, 2)
        XCTAssertEqual(outcome.endpoint(.orders)?.inserted, 0)
        XCTAssertTrue(try apiEvents(ctx).isEmpty)
    }

    // A leg's cash isn't compared: one saved with the market value a statement prints is still the leg its ID names.
    func test_aSplitLegFoundByItsID_isComparedByKindAndUnitsOnly() async throws {
        let fake = FakeTrading212(orders: ["": F.page([
            F.fill("8000000027", "2030-01-18T06:00:05Z", side: "BUY", type: "STOCK_SPLIT", units: "25", net: "0"),
            F.fill("8000000026", "2030-01-18T06:00:05Z", side: "SELL", type: "STOCK_SPLIT", units: "2.5", net: "0"),
        ])])
        let (ctx, account) = try setUp(fake)
        try addStatementTrade(ctx, account, .splitClose, "2030-01-18T06:00:00Z", units: "2.5", amount: "120.00", id: "EOF8000000026")
        try addStatementTrade(ctx, account, .splitOpen, "2030-01-18T06:00:00Z", units: "25", amount: "120.00", id: "EOF8000000027")
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        XCTAssertNil(outcome.endpoint(.orders)?.refused)
        XCTAssertEqual(outcome.endpoint(.orders)?.alreadySaved, 2)
        XCTAssertTrue(try apiEvents(ctx).isEmpty)
    }

    // Every match by ID comes before any by fingerprint, and a row claimed through its ID leaves the fingerprint
    // pool. The fill with the row's fingerprint comes first, yet the row is the filled limit order its ID names (after
    // the statements, so it would otherwise be saved a second time); the other fill matches nothing, and the
    // endpoint is refused rather than that trade never being saved.
    func test_aStatementRowClaimedByItsID_isntAlsoClaimedByAnotherFillsFingerprint() async throws {
        let fake = FakeTrading212(orders: ["": F.page([
            F.fill("8000000024", "2030-01-20T12:00:00Z", units: "1", net: "-40.00"),
            F.fill("8000000023", "2030-01-22T09:00:00Z", units: "1", net: "-40.00"),
        ])])
        let (ctx, account) = try setUp(fake)
        try addStatementTrade(ctx, account, .buy, "2030-01-20T12:00:00Z", units: "1", amount: "-40.00", id: "EOF8000000023")
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        let orders = try XCTUnwrap(outcome.endpoint(.orders))
        XCTAssertEqual(orders.refused, "1 buy at or before the statements' last row (21 Jan) match no row saved from them")
        XCTAssertEqual(orders.alreadySaved, 1)
        XCTAssertTrue(try apiEvents(ctx).isEmpty)
    }

    // An order filled in parts: each fill is the row its own id names (both timed when the order was placed), and a
    // later part after the statements is saved. The order's id is never a statement's ID.
    func test_eachFillOfAnOrderFilledInParts_isTheRowItsOwnIDNames() async throws {
        let fake = FakeTrading212(orders: ["": F.page([
            F.fill("8000000073", "2030-01-22T09:00:00Z", units: "0.5", net: "-20.00", order: "8100000070"),
            F.fill("8000000072", "2030-01-18T10:02:30Z", units: "2", net: "-80.00", order: "8100000070"),
            F.fill("8000000071", "2030-01-18T10:02:00Z", units: "1", net: "-40.00", order: "8100000070"),
        ])])
        let (ctx, account) = try setUp(fake)
        try addStatementTrade(ctx, account, .buy, "2030-01-18T10:00:00Z", units: "1", amount: "-40.00", id: "EOF8000000071")
        try addStatementTrade(ctx, account, .buy, "2030-01-18T10:00:00Z", units: "2", amount: "-80.00", id: "EOF8000000072")
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        XCTAssertNil(outcome.endpoint(.orders)?.refused)
        XCTAssertEqual(outcome.endpoint(.orders)?.alreadySaved, 2)
        XCTAssertEqual(try apiEvents(ctx).map(\.importKey), ["t212:v1:fill:8000000073"])
        guard case .event(let c) = Sync.map(F.fill("8000000071", "2030-01-18T10:02:00Z", units: "1", net: "-40.00",
                                                   order: "8100000070")) else { return XCTFail("a trade") }
        XCTAssertEqual(c.statementKey, "t212:v1:EOF8000000071", "the fill's id only, never the order's")
    }

    func test_anOverlapItemThatMatchesNothing_savesNothingFromItsEndpoint_andNamesTheKinds() async throws {
        let fake = FakeTrading212(
            orders: ["": F.page([
                F.fill("8000000002", "2030-01-25T15:00:00Z", units: "1.25", net: "-52.10"),
                F.fill("8000000001", "2030-01-03T14:30:15Z", units: "2.5", net: "-100.01"),
                F.fill("8000000000", "2030-01-03T10:00:00Z", side: "SELL", units: "1", net: "40.00"),
            ])],
            transactions: ["": F.page([F.transaction("tx-2", "2030-01-26T09:00:00Z", type: "DEPOSIT", amount: "200.00")])])
        let (ctx, account) = try setUp(fake)
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        let orders = try XCTUnwrap(outcome.endpoint(.orders))
        XCTAssertEqual(orders.inserted, 0)
        XCTAssertEqual(orders.refused, "1 buy and 1 sale at or before the statements' last row (21 Jan) match no row saved from them")
        XCTAssertEqual(outcome.endpoint(.transactions)?.inserted, 1, "another endpoint still saves")
        XCTAssertEqual(try apiEvents(ctx).map(\.kind), ["deposit"])
    }

    // A dividend is matched by its UTC day, so its paid-on time can be later than the statement row's,
    // even past the statements' last row: it's the same dividend, never saved twice.
    func test_aDividendPaidLaterTheSameDayAsTheStatementsLastRow_isMatched() async throws {
        let fake = FakeTrading212(dividends: ["": F.page([F.dividend("div-9", "2030-01-21T14:00:00Z", amount: "0.90")])])
        let (ctx, account) = try setUp(fake)
        let key = "t212:v1:dividend:2030-01-21T10:00:00:ZZA:2.5:EUR0.9#1"
        ctx.insert(BrokerEvent(
            id: CoreLogic.BrokerEvents.recordId(accountId: account.id, importKey: key), account: account, kind: "dividend",
            occurredAt: F.at("2030-01-21T10:00:00Z"), instrumentKey: "ZZA", ticker: "ZZA", isin: F.isinA, units: 2.5,
            amount: F.d("0.90"), currency: "EUR", amountEur: F.d("0.90"), source: "statement", importKey: key))
        try ctx.save()
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        XCTAssertEqual(outcome.endpoint(.dividends)?.alreadySaved, 1)
        XCTAssertEqual(outcome.endpoint(.dividends)?.inserted, 0)
        XCTAssertTrue(try apiEvents(ctx).isEmpty)
    }

    // Paid on the day the statements end, dated midnight, but after the export: not in them, so new.
    func test_aDividendDatedMidnightOfTheStatementsLastDay_thatTheyDontHold_isNew() async throws {
        let fake = FakeTrading212(dividends: ["": F.page([F.dividend("div-8", "2030-01-21T00:00:00Z", amount: "1.10")])])
        let (ctx, account) = try setUp(fake)
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        XCTAssertNil(outcome.endpoint(.dividends)?.refused)
        XCTAssertEqual(outcome.endpoint(.dividends)?.inserted, 1)
        XCTAssertEqual(try apiEvents(ctx).map(\.importKey), ["t212:v1:div:div-8"])
    }

    // The statements end with a 0.90 dividend of ZZA on 21 January.
    private func endWithADividend(_ ctx: ModelContext, _ account: Account) throws {
        let key = "t212:v1:dividend:2030-01-21T10:00:00:ZZA:2.5:EUR0.9#1"
        ctx.insert(BrokerEvent(
            id: CoreLogic.BrokerEvents.recordId(accountId: account.id, importKey: key), account: account, kind: "dividend",
            occurredAt: F.at("2030-01-21T10:00:00Z"), instrumentKey: "ZZA", ticker: "ZZA", isin: F.isinA, units: 2.5,
            amount: F.d("0.90"), currency: "EUR", amountEur: F.d("0.90"), source: "statement", importKey: key))
        try ctx.save()
    }

    // On the statements' last day the same stock's dividend is unmatched only because its amount
    // differs: it may be that row, so nothing is saved.
    func test_aDividendOnTheLastDayWhoseStockHasAnUnmatchedStatementDividend_isRefused() async throws {
        let fake = FakeTrading212(dividends: ["": F.page([F.dividend("div-9", "2030-01-21T14:00:00Z", amount: "0.95")])])
        let (ctx, account) = try setUp(fake)
        try endWithADividend(ctx, account)
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        XCTAssertEqual(outcome.endpoint(.dividends)?.refused,
                       "1 dividend at or before the statements' last row (21 Jan) match no row saved from them")
        XCTAssertTrue(try apiEvents(ctx).isEmpty)
    }

    func test_aMidnightDividendOfAnotherStockOnTheLastDay_isStillNew() async throws {
        let fake = FakeTrading212(dividends: ["": F.page([
            F.dividend("div-9", "2030-01-21T14:00:00Z", amount: "0.90"),
            F.dividend("div-7", "2030-01-21T00:00:00Z", ticker: "ZZB_US_EQ", isin: F.isinB, amount: "1.10"),
        ])])
        let (ctx, account) = try setUp(fake)
        try endWithADividend(ctx, account)
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        XCTAssertEqual(outcome.endpoint(.dividends)?.alreadySaved, 1)
        XCTAssertEqual(outcome.endpoint(.dividends)?.inserted, 1)
        XCTAssertEqual(try apiEvents(ctx).map(\.importKey), ["t212:v1:div:div-7"])
    }

    // Clocks can differ by a second: an unmatched item up to two seconds after the statements' last row
    // (21 January 03:00:00) is refused rather than saved.
    func test_anUnmatchedItemUpToTwoSecondsAfterTheStatements_isRefused() async throws {
        func outcome(at time: String) async throws -> Sync.EndpointOutcome? {
            let fake = FakeTrading212(transactions: ["": F.page([
                F.transaction("tx-7", time, type: "INTEREST_ON_FREE_CASH", amount: "0.05")])])
            let (ctx, account) = try setUp(fake)
            var cache = CoreLogic.Trading212Cache()
            return await run(fake, account, ctx, cache: &cache).endpoint(.transactions)
        }
        let close = try await outcome(at: "2030-01-21T03:00:02Z")
        XCTAssertEqual(close?.refused,
                       "1 interest payment at or before the statements' last row (21 Jan) match no row saved from them")
        let past = try await outcome(at: "2030-01-21T03:00:03Z")
        XCTAssertNil(past?.refused)
        XCTAssertEqual(past?.inserted, 1)
    }

    // A USD row the statements already hold matches without a rate.
    func test_aUSDWalletItemUpToTheStatementsEnd_matchesItsStatementRow() async throws {
        let fake = FakeTrading212(transactions: ["": F.page([
            F.transaction("tx-2", "2030-01-26T09:00:00Z", type: "DEPOSIT", amount: "200.00"),
            F.transaction("tx-usd", "2030-01-19T03:00:00Z", type: "INTEREST_ON_FREE_CASH", amount: "0.05", currency: "USD"),
        ])])
        let (ctx, account) = try setUp(fake)
        let key = "t212:v1:00000000-cccc-4000-8000-000000000003"
        ctx.insert(BrokerEvent(
            id: CoreLogic.BrokerEvents.recordId(accountId: account.id, importKey: key), account: account, kind: "interest",
            occurredAt: F.at("2030-01-19T03:00:00Z"), amount: F.d("0.05"), currency: "USD", amountEur: F.d("0.05"),
            fxRateUsed: 1, source: "statement", importKey: key))
        try ctx.save()
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        XCTAssertNil(outcome.endpoint(.transactions)?.refused)
        XCTAssertEqual(outcome.endpoint(.transactions)?.alreadySaved, 1)
        XCTAssertEqual(try apiEvents(ctx).map(\.importKey), ["t212:v1:tx-2"])
    }

    // A statement keys an ADR fee to its ticker and times it seconds after the API's FEE, which has no instrument
    // (D26): the same charge within a minute, each row claimed once.
    private func addStatementFee(_ ctx: ModelContext, _ account: Account, _ when: String, amount: String = "-0.10") throws {
        let key = "t212:v1:fee:\(when.dropLast()):ZZB:1:EUR\(amount)#1"
        ctx.insert(BrokerEvent(
            id: CoreLogic.BrokerEvents.recordId(accountId: account.id, importKey: key), account: account, kind: "fee",
            occurredAt: F.at(when), instrumentKey: "ZZB", ticker: "ZZB", isin: F.isinB, units: 1, amount: F.d(amount),
            currency: "EUR", amountEur: F.d(amount), source: "statement", importKey: key))
        try ctx.save()
    }

    func test_anADRFeeTheAPIReportsSecondsBeforeItsStatementRow_isThatRow() async throws {
        let fake = FakeTrading212(transactions: ["": F.page([
            F.transaction("fee-1", "2030-01-20T12:00:03Z", type: "FEE", amount: "-0.10")])])
        let (ctx, account) = try setUp(fake)
        try addStatementFee(ctx, account, "2030-01-20T12:00:15Z")
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        XCTAssertNil(outcome.endpoint(.transactions)?.refused)
        XCTAssertEqual(outcome.endpoint(.transactions)?.alreadySaved, 1)
        XCTAssertTrue(try apiEvents(ctx).isEmpty)
    }

    // Two equal fees close together are two rows, each claimed once; a third fee the statements don't hold is unmatched.
    func test_equalADRFeesCloseTogether_eachClaimOneRow() async throws {
        func transactions(_ times: [String]) async throws -> Sync.EndpointOutcome? {
            let fake = FakeTrading212(transactions: ["": F.page(times.enumerated().map { i, when in
                F.transaction("fee-\(i)", when, type: "FEE", amount: "-0.10")
            })])
            let (ctx, account) = try setUp(fake)
            try addStatementFee(ctx, account, "2030-01-20T12:00:15Z")
            try addStatementFee(ctx, account, "2030-01-20T12:00:45Z")
            var cache = CoreLogic.Trading212Cache()
            return await run(fake, account, ctx, cache: &cache).endpoint(.transactions)
        }
        let two = try await transactions(["2030-01-20T12:00:30Z", "2030-01-20T12:00:03Z"])
        XCTAssertNil(two?.refused)
        XCTAssertEqual(two?.alreadySaved, 2)
        let three = try await transactions(["2030-01-20T12:00:50Z", "2030-01-20T12:00:30Z", "2030-01-20T12:00:03Z"])
        XCTAssertEqual(three?.refused, "1 fee at or before the statements' last row (21 Jan) match no row saved from them")
    }

    // More than a minute apart, or another amount, it's another charge.
    func test_aFeeMoreThanAMinuteFromTheRowOrOfAnotherAmount_isntIt() async throws {
        for (when, amount) in [("2030-01-20T11:59:14Z", "-0.10"), ("2030-01-20T12:00:03Z", "-0.11")] {
            let fake = FakeTrading212(transactions: ["": F.page([F.transaction("fee-1", when, type: "FEE", amount: amount)])])
            let (ctx, account) = try setUp(fake)
            try addStatementFee(ctx, account, "2030-01-20T12:00:15Z")
            var cache = CoreLogic.Trading212Cache()
            let outcome = await run(fake, account, ctx, cache: &cache)
            XCTAssertEqual(outcome.endpoint(.transactions)?.refused,
                           "1 fee at or before the statements' last row (21 Jan) match no row saved from them", when)
        }
    }

    func test_anUnknownFillTypeOrAReturnOfCapital_isRefusedByName() async throws {
        let fake = FakeTrading212(
            orders: ["": F.page([F.fill("8000000003", "2030-01-25T15:00:00Z", type: "SPIN_OFF", units: "1", net: "0"),
                                 F.fill("8000000002", "2030-01-24T15:00:00Z", units: "1", net: "-50")])],
            dividends: ["": F.page([F.dividend("div-9", "2030-01-30T00:00:00Z", amount: "1", type: "RETURN_OF_CAPITAL_NON_US")])])
        let (ctx, account) = try setUp(fake)
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        XCTAssertEqual(outcome.endpoint(.orders)?.refused, "Trading 212 reports SPIN_OFF, which the app doesn't model")
        XCTAssertEqual(outcome.endpoint(.dividends)?.refused, "returns of capital (RETURN_OF_CAPITAL_NON_US) aren't modelled")
        XCTAssertTrue(try apiEvents(ctx).isEmpty)
    }

    func test_aStockSplitsTwoFills_becomeItsTwoLegs() async throws {
        let fake = FakeTrading212(orders: ["": F.page([
            F.fill("8000000006", "2030-02-01T06:00:00Z", side: "BUY", type: "STOCK_SPLIT", units: "25", net: "0", wallet: "USD"),
            F.fill("8000000005", "2030-02-01T06:00:00Z", side: "SELL", type: "STOCK_SPLIT", units: "-2.5", net: "0", wallet: "USD"),
        ])])
        let (ctx, account) = try setUp(fake)
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        XCTAssertEqual(outcome.endpoint(.orders)?.inserted, 2)
        let legs = try apiEvents(ctx)
        XCTAssertEqual(Set(legs.map(\.kind)), ["splitClose", "splitOpen"])
        XCTAssertTrue(legs.allSatisfy { $0.amount == 0 && $0.currency == "EUR" && $0.instrumentKey == "ZZA" })
        XCTAssertEqual(legs.first { $0.kind == "splitClose" }?.units, F.d("2.5"))
        let ledger = try CoreLogic.Stocks.ledger(try CoreLogic.BrokerEvents.events(for: account, in: ctx))
        XCTAssertEqual(ledger.position("ZZA")?.units, 25)
        XCTAssertEqual(ledger.position("ZZA")?.costEur, 100, "a split keeps the cost")
    }

    func test_aTransferIsADepositOrWithdrawal_andCounted() async throws {
        let fake = FakeTrading212(transactions: ["": F.page([
            F.transaction("tx-5", "2030-01-29T09:00:00Z", type: "TRANSFER", amount: "-30.00"),
            F.transaction("tx-4", "2030-01-28T09:00:00Z", type: "WITHDRAW", amount: "-20.00"),
            F.transaction("tx-6", "2030-01-30T09:00:00Z", type: "FEE", amount: "0.50"),
        ])])
        let (ctx, account) = try setUp(fake)
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        XCTAssertEqual(outcome.endpoint(.transactions)?.transfers, 1)
        XCTAssertEqual(try apiEvents(ctx).map { "\($0.kind) \($0.amount)" }, ["withdrawal -20", "withdrawal -30", "fee -0.5"])
    }

    func test_pagesStopAWeekBeforeTheNewestSavedEventOfTheirKinds() async throws {
        let fake = FakeTrading212(orders: [
            "": F.page([F.fill("8000000003", "2030-02-10T15:00:00Z", units: "1", net: "-50")], next: "/p2"),
            "/p2": F.page([F.fill("8000000002", "2030-02-05T15:00:00Z", units: "1", net: "-50")], next: "/p3"),
            "/p3": F.page([F.fill("8000000001", "2030-01-03T14:30:15Z", units: "2.5", net: "-100.00")], next: "/p4"),
        ])
        let (ctx, account) = try setUp(fake)
        var cache = CoreLogic.Trading212Cache()
        _ = await run(fake, account, ctx, cache: &cache)
        // The newest saved buy is from 3 January, so every page whose oldest item is from 27 December on
        // is followed by the next.
        let ordersAsked = await fake.asked.filter { $0.hasPrefix("orders") }
        XCTAssertEqual(ordersAsked, ["orders ", "orders /p2", "orders /p3", "orders /p4"])

        // Now the newest is from 10 February: reading stops at the first page reaching before 3 February.
        let second = FakeTrading212(orders: [
            "": F.page([F.fill("8000000004", "2030-02-12T15:00:00Z", units: "1", net: "-50")], next: "/q2"),
            "/q2": F.page([F.fill("8000000009", "2030-02-01T15:00:00Z", units: "1", net: "-50")], next: "/q3"),
        ])
        _ = await run(second, account, ctx, cache: &cache)
        let secondAsked = await second.asked.filter { $0.hasPrefix("orders") }
        XCTAssertEqual(secondAsked, ["orders ", "orders /q2"], "2 February is more than a week before 10 February")
    }

    // The last page reaches past the window; what lies beyond it is the statements' and isn't read.
    func test_itemsOlderThanTheWindowOnTheLastPage_areLeftAlone() async throws {
        let fake = FakeTrading212(orders: ["": F.page([
            F.fill("8000000002", "2030-01-25T15:00:00Z", units: "1", net: "-50"),
            F.fill("7000000001", "2029-11-01T10:00:00Z", type: "SPIN_OFF", units: "1", net: "0"),
            F.fill("7000000000", "2029-10-01T10:00:00Z", units: "3", net: "-30"),
        ], next: "/p2")])
        let (ctx, account) = try setUp(fake)
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        XCTAssertNil(outcome.endpoint(.orders)?.refused)
        XCTAssertEqual(outcome.endpoint(.orders)?.inserted, 1)
        let ordersAsked = await fake.asked.filter { $0.hasPrefix("orders") }
        XCTAssertEqual(ordersAsked, ["orders "])
    }

    // Unfilled orders aren't fills, so a page can read empty and still point to more.
    func test_anEmptyPageWithANextPath_doesntEndTheReading() async throws {
        let fake = FakeTrading212(orders: [
            "": F.page([Trading212Fill](), next: "/p2"),
            "/p2": F.page([F.fill("8000000002", "2030-01-25T15:00:00Z", units: "1", net: "-50")]),
        ])
        let (ctx, account) = try setUp(fake)
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        XCTAssertEqual(outcome.endpoint(.orders)?.inserted, 1)
        let ordersAsked = await fake.asked.filter { $0.hasPrefix("orders") }
        XCTAssertEqual(ordersAsked, ["orders ", "orders /p2"])
    }

    func test_aRunCutShortByARateLimit_resumesFromWhereItStopped() async throws {
        let fake = FakeTrading212(orders: [
            "": F.page([F.fill("8000000003", "2030-01-28T15:00:00Z", units: "1", net: "-50")], next: "/p2"),
            "/p2": .failure(Trading212Error(status: 429, body: "Limited", endpoint: .orders)),
        ])
        let (ctx, account) = try setUp(fake)
        var cache = CoreLogic.Trading212Cache()
        let store = MemoryTrading212Cache()
        let first = await run(fake, account, ctx, cache: &cache, store: store)

        XCTAssertEqual(first.endpoint(.orders)?.unfinished, "Trading 212 rate limited it")
        XCTAssertEqual(first.endpoint(.orders)?.inserted, 0, "nothing is saved until the endpoint is read")
        XCTAssertTrue(try apiEvents(ctx).isEmpty)
        XCTAssertEqual(cache.orders?.nextPagePath, "/p2")
        XCTAssertEqual(cache.orders?.items.map(\.id), ["8000000003"])
        XCTAssertEqual(store.stored?.orders, cache.orders, "kept on disk after every page")

        await fake.setOrders([
            "": .failure(Trading212Error(status: 500, body: "", endpoint: .orders)),
            "/p2": F.page([F.fill("8000000002", "2030-01-26T15:00:00Z", units: "1", net: "-50")]),
        ])
        let second = await run(fake, account, ctx, cache: &cache, store: store)
        XCTAssertEqual(second.endpoint(.orders)?.inserted, 2)
        XCTAssertNil(cache.orders)
        let ordersAsked = await fake.asked.filter { $0.hasPrefix("orders") }
        XCTAssertEqual(ordersAsked, ["orders ", "orders /p2", "orders /p2"], "the first page isn't read again")
    }

    func test_aMissingScope_isNamedAndTheOthersStillRun() async throws {
        let fake = FakeTrading212(
            orders: ["": .failure(Trading212Error(status: 403, body: "Scope(history:orders) missing for API key", endpoint: .orders))],
            transactions: ["": F.page([F.transaction("tx-2", "2030-01-26T09:00:00Z", type: "DEPOSIT", amount: "200.00")])])
        let (ctx, account) = try setUp(fake)
        var cache = CoreLogic.Trading212Cache()
        let outcome = await run(fake, account, ctx, cache: &cache)

        XCTAssertEqual(outcome.missingScopes, ["history:orders"])
        XCTAssertEqual(outcome.endpoint(.transactions)?.inserted, 1)
    }

    func test_anAccountWithoutStatementEventsIsNotFollowed() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        XCTAssertFalse(try Sync.follows(account, in: ctx))
        try importStatements(ctx, account)
        XCTAssertTrue(try Sync.follows(account, in: ctx))
    }
}
