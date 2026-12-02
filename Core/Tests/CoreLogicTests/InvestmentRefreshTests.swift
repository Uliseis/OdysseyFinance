import XCTest
import SwiftData
import CoreModel
@testable import CoreIntegrations
@testable import CoreLogic

final class InvestmentRefreshTests: XCTestCase {
    private typealias R = CoreLogic.InvestmentRefresh
    private typealias S = TransferTestSupport

    // Regression: parseAmount reads "0,04512345" as 4512345 — its 1-2-digits rule treats that
    // comma as grouping, which is right for money and catastrophic for a BTC holding.
    func testParseQuantityKeepsEightDecimals() {
        let q = CoreLogic.Transactions.parseQuantity("0,04512345")
        XCTAssertEqual(q, Decimal(string: "0.04512345"))
        XCTAssertEqual(CoreLogic.Transactions.parseQuantity("0.04512345"), q)
        XCTAssertNotEqual(CoreLogic.Transactions.parseAmount("0,04512345"), q, "the money parser is the bug")
    }

    func testParseQuantityTreatsTheLastSeparatorAsDecimal() {
        XCTAssertEqual(CoreLogic.Transactions.parseQuantity("1.234,5"), Decimal(string: "1234.5"))
        XCTAssertEqual(CoreLogic.Transactions.parseQuantity("1,234.5"), Decimal(string: "1234.5"))
        XCTAssertEqual(CoreLogic.Transactions.parseQuantity("12"), 12)
        XCTAssertNil(CoreLogic.Transactions.parseQuantity(""))
        XCTAssertNil(CoreLogic.Transactions.parseQuantity("0"))
        XCTAssertNil(CoreLogic.Transactions.parseQuantity("abc"))
    }

    func testImplausibleGuardCatchesOrdersOfMagnitude() {
        XCTAssertTrue(R.isImplausible(257_203_665_000, previous: 4100), "the 4512345-BTC case")
        XCTAssertTrue(R.isImplausible(40, previous: 4100), "a 100x drop is equally suspect")
        XCTAssertFalse(R.isImplausible(4500, previous: 4100), "a real market move")
        XCTAssertFalse(R.isImplausible(4100, previous: nil), "nothing to compare against")
        XCTAssertFalse(R.isImplausible(4100, previous: 0))
    }

    @MainActor
    func testRefreshRefusesToWriteAnImplausibleValue() async throws {
        let ctx = try S.makeContext()
        let acc = Account(
            externalId: "x", type: .broker, institution: "R", name: "Crypto", currency: "EUR",
            liveValueSource: "crypto:bitcoin", assetQuantity: 4_512_345)
        ctx.insert(acc)
        ctx.insert(PortfolioValuation(
            account: acc, asOf: Date.now.addingTimeInterval(-86_400 * 3), marketValueEur: 4100))
        try ctx.save()

        let outcome = await R.run(in: ctx, crypto: StubPrices(["bitcoin": 57_000]))
        XCTAssertTrue(outcome.updated.isEmpty)
        XCTAssertEqual(outcome.failures.count, 1)
        XCTAssertTrue(outcome.failures[0].contains("far from the last"))
        let all = try CoreLogic.Investments.listValuations(for: [acc.id], in: ctx)
        XCTAssertEqual(all.count, 1, "the bad reading must not be stored")
    }

    @MainActor
    func testGuardComparesAgainstYesterdaySoTodayCanBeCorrected() async throws {
        let ctx = try S.makeContext()
        let acc = Account(
            externalId: "x", type: .broker, institution: "R", name: "Crypto", currency: "EUR",
            liveValueSource: "crypto:bitcoin", assetQuantity: Decimal(string: "0.07"))
        ctx.insert(acc)
        ctx.insert(PortfolioValuation(
            account: acc, asOf: Date.now.addingTimeInterval(-86_400), marketValueEur: 4000))
        // A bad value already written today, as happened on the device.
        ctx.insert(PortfolioValuation(account: acc, asOf: .now, marketValueEur: 257_203_665_000))
        try ctx.save()

        let outcome = await R.run(in: ctx, crypto: StubPrices(["bitcoin": 57_000]))
        XCTAssertEqual(outcome.updated, [acc.id])
        let all = try CoreLogic.Investments.listValuations(for: [acc.id], in: ctx)
        XCTAssertEqual(all.last?.marketValueEur, 3990, "today's bad row is overwritten")
    }

    func testCoinIdParsing() {
        XCTAssertEqual(R.coinId(from: "crypto:bitcoin"), "bitcoin")
        XCTAssertNil(R.coinId(from: "crypto:"), "empty id is not a source")
        XCTAssertNil(R.coinId(from: "t212"))
        XCTAssertNil(R.coinId(from: nil))
    }

    @MainActor
    func testLiveValuedAccountsSkipsArchivedAndUnsourced() throws {
        let ctx = try S.makeContext()
        let live = Account(
            externalId: "a", type: .broker, institution: "T", name: "Live", currency: "EUR",
            liveValueSource: "t212")
        let manual = Account(
            externalId: "b", type: .broker, institution: "M", name: "Manual", currency: "EUR")
        let archived = Account(
            externalId: "c", type: .broker, institution: "X", name: "Old", currency: "EUR",
            archived: true, liveValueSource: "crypto:bitcoin")
        ctx.insert(live); ctx.insert(manual); ctx.insert(archived)
        try ctx.save()

        let found = try R.liveValuedAccounts(in: ctx)
        XCTAssertEqual(found.map(\.name), ["Live"])
    }

    @MainActor
    func testRefreshRecordsCryptoValueFromQuantityTimesPrice() async throws {
        let ctx = try S.makeContext()
        let acc = Account(
            externalId: "x", type: .broker, institution: "R", name: "Crypto", currency: "EUR",
            liveValueSource: "crypto:bitcoin", assetQuantity: Decimal(string: "0.05"))
        ctx.insert(acc)
        try ctx.save()

        let outcome = await R.run(in: ctx, crypto: StubPrices(["bitcoin": 60_000]))
        XCTAssertEqual(outcome.updated, [acc.id])
        let v = try XCTUnwrap(CoreLogic.Investments.listValuations(for: [acc.id], in: ctx).last)
        XCTAssertEqual(v.marketValueEur, 3000)
    }

    @MainActor
    func testRefreshReportsAccountsMissingAQuantity() async throws {
        let ctx = try S.makeContext()
        let acc = Account(
            externalId: "x", type: .broker, institution: "R", name: "Crypto", currency: "EUR",
            liveValueSource: "crypto:bitcoin")
        ctx.insert(acc)
        try ctx.save()

        let outcome = await R.run(in: ctx, crypto: StubPrices(["bitcoin": 60_000]))
        XCTAssertTrue(outcome.updated.isEmpty)
        XCTAssertEqual(outcome.failures.count, 1)
        XCTAssertTrue(outcome.failures[0].contains("no quantity"))
    }

    @MainActor
    func testRefreshTwiceInADayOverwritesRatherThanStacking() async throws {
        let ctx = try S.makeContext()
        let acc = Account(
            externalId: "x", type: .broker, institution: "R", name: "Crypto", currency: "EUR",
            liveValueSource: "crypto:bitcoin", assetQuantity: 1)
        ctx.insert(acc)
        try ctx.save()

        _ = await R.run(in: ctx, crypto: StubPrices(["bitcoin": 50_000]))
        _ = await R.run(in: ctx, crypto: StubPrices(["bitcoin": 51_000]))
        let all = try CoreLogic.Investments.listValuations(for: [acc.id], in: ctx)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all[0].marketValueEur, 51_000)
    }

    @MainActor
    func testOutcomeCountsTheLiveAccountsItLookedAt() async throws {
        let ctx = try S.makeContext()
        let none = await R.run(in: ctx, crypto: StubPrices([:]))
        XCTAssertEqual(none.liveAccounts, 0, "nothing to refresh")

        ctx.insert(Account(
            externalId: "x", type: .broker, institution: "R", name: "Crypto", currency: "EUR",
            liveValueSource: "crypto:bitcoin", assetQuantity: 1))
        try ctx.save()
        let one = await R.run(in: ctx, crypto: StubPrices(["bitcoin": 50_000]))
        XCTAssertEqual(one.liveAccounts, 1)
    }

    @MainActor
    func testAMissingTrading212KeyIsSaidInPlainWords() async throws {
        let ctx = try S.makeContext()
        try insertTrading212Account(ctx)

        let outcome = await R.run(in: ctx, keychain: StubKeys(t212: .notFound))
        XCTAssertEqual(outcome.failures, ["Trading 212: add the API key in Settings"])
    }

    // The keys can be read only while the phone is unlocked, which in the background it often isn't.
    @MainActor
    func testALockedKeychainIsSaidInPlainWords() async throws {
        let ctx = try S.makeContext()
        try insertTrading212Account(ctx)

        let outcome = await R.run(in: ctx, keychain: StubKeys(t212: .keychain(errSecInteractionNotAllowed)))
        XCTAssertEqual(outcome.failures, ["Trading 212: the API key can't be read until the iPhone is unlocked after a restart"])
    }

    @MainActor
    func testACryptoRateLimitIsSaidInPlainWords() async throws {
        let ctx = try S.makeContext()
        ctx.insert(Account(
            externalId: "x", type: .broker, institution: "R", name: "Crypto", currency: "EUR",
            liveValueSource: "crypto:bitcoin", assetQuantity: 1))
        try ctx.save()

        let outcome = await R.run(in: ctx, crypto: FailingPrices(error: CryptoPriceError(status: 429, body: "{}")))
        XCTAssertEqual(outcome.failures, ["Crypto prices: rate limited, try again later"])
    }

    @MainActor
    private func insertTrading212Account(_ ctx: ModelContext) throws {
        ctx.insert(Account(
            externalId: "t", type: .broker, institution: "T", name: "Broker", currency: "EUR",
            liveValueSource: R.trading212Source))
        try ctx.save()
    }

    // MARK: - Trading 212 positions and history

    private typealias F = FakeTrading212
    private let t212Now = F.at("2030-02-15T12:00:00Z")

    @MainActor
    private func t212Account(_ ctx: ModelContext, statements: Bool) throws -> Account {
        let group = AccountGroup(name: "Invest", kind: .investment)
        ctx.insert(group)
        let account = Account(group: group, externalId: "t", type: .broker, institution: "T", name: "Broker",
                              currency: "EUR", liveValueSource: R.trading212Source)
        ctx.insert(account)
        if statements {
            let key = "t212:v1:00000000-aaaa-4000-8000-000000000001"
            ctx.insert(BrokerEvent(
                id: CoreLogic.BrokerEvents.recordId(accountId: account.id, importKey: key), account: account, kind: "deposit",
                occurredAt: F.at("2030-01-02T09:00:00Z"), amount: 1000, currency: "EUR", amountEur: 1000,
                source: "statement", importKey: key))
        }
        try ctx.save()
        return account
    }

    private func positions() -> Result<[Trading212Position], any Error> {
        .success([F.position("ZZB_US_EQ", isin: F.isinB, quantity: "3", value: "60.005"),
                  F.position("ZZA_US_EQ", isin: F.isinA, quantity: "1.2345678901", value: "40.004")])
    }

    private let keys = StubKeys(t212: nil)

    @MainActor
    func testTheValueIsThePositionsPlusTheSummarysCashFromOneReading_andTheReadingIsCached() async throws {
        let ctx = try S.makeContext()
        let account = try t212Account(ctx, statements: false)
        let fake = FakeTrading212(summary: .success(F.summary(total: "105.03", cash: "5.004")), positions: positions())
        let store = MemoryTrading212Cache()

        let outcome = await R.run(in: ctx, keychain: keys, trading212: { _ in fake }, trading212Cache: store, ecb: FakeECB(), now: t212Now)
        XCTAssertEqual(outcome.updated, [account.id])
        XCTAssertEqual(outcome.failures, [])
        let v = try XCTUnwrap(CoreLogic.Investments.listValuations(for: [account.id], in: ctx).last)
        // 60.01 + 40.00 + 5.00, each in cents; the summary's own total is only a cross-check.
        XCTAssertEqual(v.marketValueEur, F.d("105.01"))
        XCTAssertEqual(v.cashValueEur, F.d("5.00"))

        let reading = try XCTUnwrap(store.stored?.latest)
        XCTAssertEqual(reading.takenAt, t212Now)
        XCTAssertEqual(reading.summary, .init(total: F.d("105.03"), cash: F.d("5.004"), invested: nil))
        XCTAssertEqual(reading.positions.map(\.apiTicker), ["ZZA_US_EQ", "ZZB_US_EQ"])
        XCTAssertEqual(reading.positions[0].quantity, F.d("1.2345678901"))
        XCTAssertEqual(reading.positions[0].currentValueEur, F.d("40.004"))
        XCTAssertEqual(store.stored?.published, reading)
        let asked = await fake.asked
        XCTAssertEqual(asked, ["summary", "positions"], "no statement events: the API never starts a history")
    }

    @MainActor
    func testWithStatementEvents_theHistoryIsFollowed() async throws {
        let ctx = try S.makeContext()
        let account = try t212Account(ctx, statements: true)
        let fake = FakeTrading212(
            positions: positions(),
            transactions: ["": F.page([F.transaction("tx-2", "2030-02-10T09:00:00Z", type: "DEPOSIT", amount: "200.00")])])
        let store = MemoryTrading212Cache()

        let outcome = await R.run(in: ctx, keychain: keys, trading212: { _ in fake }, trading212Cache: store, ecb: FakeECB(),
                                  followTrading212History: true, now: t212Now)
        XCTAssertEqual(outcome.updated, [account.id])
        XCTAssertEqual(outcome.failures, [])
        XCTAssertEqual(outcome.notices, ["Broker: 1 new Trading 212 event from the API."])
        let saved = try ctx.fetch(FetchDescriptor<BrokerEvent>()).filter { $0.source == "api" }
        XCTAssertEqual(saved.map(\.importKey), ["t212:v1:tx-2"])
        let asked = await fake.asked
        XCTAssertEqual(asked, ["summary", "positions", "orders ", "dividends ", "transactions "])
        XCTAssertEqual(store.stored?.missingScopes, [])
    }

    // A positions answer that falls short of the summary past the tolerance would lower the value
    // silently: the summary's total is recorded instead, and the gap named.
    @MainActor
    func testAGapPastTheToleranceBetweenPositionsAndSummary_recordsTheSummarysTotal() async throws {
        let ctx = try S.makeContext()
        let account = try t212Account(ctx, statements: false)
        let fake = FakeTrading212(summary: .success(F.summary(total: "205.37", cash: "5.00")),
                                  positions: .success([F.position("ZZA_US_EQ", isin: F.isinA, quantity: "1", value: "100.004")]))
        let store = MemoryTrading212Cache()

        let outcome = await R.run(in: ctx, keychain: keys, trading212: { _ in fake }, trading212Cache: store, ecb: FakeECB(), now: t212Now)
        XCTAssertEqual(outcome.notices, [
            "Trading 212's positions and cash come to 105 EUR, 100.37 EUR short of its summary's 205.37 EUR; "
                + "the value is the summary's.",
        ])
        let v = try XCTUnwrap(CoreLogic.Investments.listValuations(for: [account.id], in: ctx).last)
        XCTAssertEqual(v.marketValueEur, F.d("205.37"))
        XCTAssertEqual(store.stored?.readings.count, 1, "the reading is still kept")
    }

    // The summary and the positions are a second apart, so prices can move between them: a gap up to
    // €5 or 0.5% of the total, whichever is larger, is the market, and the positions' value stands.
    @MainActor
    func testTheGapAllowedIsFiveEurosOrHalfAPercentOfTheTotal() async throws {
        func value(total: String, positions: String) async throws -> Decimal {
            let ctx = try S.makeContext()
            let account = try t212Account(ctx, statements: false)
            let fake = FakeTrading212(summary: .success(F.summary(total: total, cash: "5.00")),
                                      positions: .success([F.position("ZZA_US_EQ", isin: F.isinA, quantity: "1", value: positions)]))
            _ = await R.run(in: ctx, keychain: keys, trading212: { _ in fake }, trading212Cache: MemoryTrading212Cache(), ecb: FakeECB(),
                            now: t212Now)
            return try XCTUnwrap(CoreLogic.Investments.listValuations(for: [account.id], in: ctx).last).marketValueEur
        }
        // 0.5% of 205.37 is 1.03, under the €5 floor.
        let floorAt = try await value(total: "205.37", positions: "195.37")
        XCTAssertEqual(floorAt, F.d("200.37"), "€5.00 off: the positions")
        let floorPast = try await value(total: "205.37", positions: "195.36")
        XCTAssertEqual(floorPast, F.d("205.37"), "€5.01 off: the summary")
        // 0.5% of 2000.00 is 10.00.
        let shareAt = try await value(total: "2000.00", positions: "1985.00")
        XCTAssertEqual(shareAt, F.d("1990.00"), "€10.00 off: the positions")
        let sharePast = try await value(total: "2000.00", positions: "1984.99")
        XCTAssertEqual(sharePast, F.d("2000.00"), "€10.01 off: the summary")
    }

    @MainActor
    func testAPositionsAnswerWithMorePagesThanRead_recordsTheSummarysTotal() async throws {
        let ctx = try S.makeContext()
        let account = try t212Account(ctx, statements: false)
        let fake = FakeTrading212(summary: .success(F.summary(total: "105.034", cash: "5.00")),
                                  positions: .failure(Trading212IncompleteAnswer(endpoint: .positions)))

        let outcome = await R.run(in: ctx, keychain: keys, trading212: { _ in fake }, trading212Cache: MemoryTrading212Cache(), ecb: FakeECB(),
                                  now: t212Now)
        XCTAssertEqual(outcome.notices, ["Trading 212's positions came in more pages than were read; the value is the summary's total."])
        let v = try XCTUnwrap(CoreLogic.Investments.listValuations(for: [account.id], in: ctx).last)
        XCTAssertEqual(v.marketValueEur, F.d("105.03"))
    }

    // Off until turned on in Settings, so the verify tool's check comes before anything is saved.
    @MainActor
    func testTheHistoryIsFollowedOnlyOnceTurnedOn() async throws {
        let ctx = try S.makeContext()
        let account = try t212Account(ctx, statements: true)
        let fake = FakeTrading212(
            positions: positions(),
            transactions: ["": F.page([F.transaction("tx-2", "2030-02-10T09:00:00Z", type: "DEPOSIT", amount: "200.00")])])

        let outcome = await R.run(in: ctx, keychain: keys, trading212: { _ in fake }, trading212Cache: MemoryTrading212Cache(), ecb: FakeECB(),
                                  followTrading212History: false, now: t212Now)
        XCTAssertEqual(outcome.updated, [account.id], "the value is still saved")
        XCTAssertEqual(outcome.notices, [])
        let asked = await fake.asked
        XCTAssertEqual(asked, ["summary", "positions"])
    }

    func testTheHistorySettingIsPerDeviceAndOffByDefault() throws {
        let suite = "t212-follow-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(CoreLogic.Trading212Sync.followsHistory(defaults))
        defaults.set(true, forKey: CoreLogic.Trading212Sync.followHistoryKey)
        XCTAssertTrue(CoreLogic.Trading212Sync.followsHistory(defaults))
    }

    @MainActor
    func testWhileTheVerifyToolHoldsIt_theHistoryIsntFollowed() async throws {
        let ctx = try S.makeContext()
        _ = try t212Account(ctx, statements: true)
        let fake = FakeTrading212(positions: positions())
        CoreLogic.Trading212Sync.held = true
        defer { CoreLogic.Trading212Sync.held = false }

        let outcome = await R.run(in: ctx, keychain: keys, trading212: { _ in fake }, trading212Cache: MemoryTrading212Cache(), ecb: FakeECB(),
                                  followTrading212History: true, now: t212Now)
        XCTAssertEqual(outcome.notices, ["Trading 212's history isn't followed while it's being verified."])
        let asked = await fake.asked
        XCTAssertEqual(asked, ["summary", "positions"])
    }

    @MainActor
    func testMissingScopes_stillSaveTheValue_andAreNamed() async throws {
        let ctx = try S.makeContext()
        let account = try t212Account(ctx, statements: true)
        let fake = FakeTrading212(
            summary: .success(F.summary(total: "105.034", cash: "5.00")),
            positions: .failure(Trading212Error(status: 403, body: "Scope( portfolio ) missing for API key", endpoint: .positions)),
            dividends: ["": .failure(Trading212Error(status: 403, body: "", endpoint: .dividends))])
        let store = MemoryTrading212Cache()

        let outcome = await R.run(in: ctx, keychain: keys, trading212: { _ in fake }, trading212Cache: store, ecb: FakeECB(),
                                  followTrading212History: true, now: t212Now)
        XCTAssertEqual(outcome.updated, [account.id])
        XCTAssertEqual(outcome.failures, [])
        XCTAssertEqual(outcome.notices, [
            "The Trading 212 key lacks portfolio: add it in Trading 212 → Settings → API.",
            "The Trading 212 key lacks history:dividends: add it in Trading 212 → Settings → API.",
        ])
        let v = try XCTUnwrap(CoreLogic.Investments.listValuations(for: [account.id], in: ctx).last)
        XCTAssertEqual(v.marketValueEur, F.d("105.03"), "without positions, the summary's total in cents")
        XCTAssertNil(store.stored?.latest)
        XCTAssertEqual(store.stored?.missingScopes, ["portfolio", "history:dividends"])
    }

    @MainActor
    func testARefusedEndpointIsAFailure_andTheValueIsStillSaved() async throws {
        let ctx = try S.makeContext()
        let account = try t212Account(ctx, statements: true)
        let fake = FakeTrading212(positions: positions(), orders: ["": F.page([
            F.fill("8000000001", "2030-02-10T15:00:00Z", type: "SPIN_OFF", units: "1", net: "0"),
        ])])

        let outcome = await R.run(in: ctx, keychain: keys, trading212: { _ in fake }, trading212Cache: MemoryTrading212Cache(), ecb: FakeECB(),
                                  followTrading212History: true, now: t212Now)
        XCTAssertEqual(outcome.updated, [account.id])
        XCTAssertEqual(outcome.failures, ["Broker: Trading 212 orders not saved: Trading 212 reports SPIN_OFF, which the app doesn't model."])
    }

    // A stock bought from the dollar wallet is valued in dollars: the reading takes it in euros at the ECB rate of the
    // reading's day (the last published on or before it, at most a week older), in cents, with the rate (D26).
    @MainActor
    func testAPositionInADollarWallet_isReadInEurosAtTheECBRate() async throws {
        let ctx = try S.makeContext()
        let account = try t212Account(ctx, statements: false)
        let fake = FakeTrading212(
            summary: .success(F.summary(total: "105.00", cash: "5.00")),
            positions: .success([F.position("ZZA_US_EQ", isin: F.isinA, quantity: "1", value: "40.004"),
                                 F.position("ZZB_US_EQ", isin: F.isinB, quantity: "2", value: "65.40", wallet: "USD")]))
        let ecb = FakeECB(ninetyDays: FakeECB.usd(["2030-02-13": "1.0880", "2030-02-14": "1.0900"]))
        let store = MemoryTrading212Cache()

        let outcome = await R.run(in: ctx, keychain: keys, trading212: { _ in fake }, trading212Cache: store, ecb: ecb, now: t212Now)
        XCTAssertEqual(outcome.notices, [])
        let reading = try XCTUnwrap(store.stored?.latest)
        let usd = try XCTUnwrap(reading.positions.first { $0.apiTicker == "ZZB_US_EQ" })
        XCTAssertEqual(usd.currentValueEur, F.d("60.00"), "65.40 ÷ 1.0900, the 14th's rate: the 15th's isn't out at noon")
        XCTAssertEqual(usd.totalCostEur, F.d("8.26"), "9 ÷ 1.0900 in cents")
        XCTAssertEqual(usd.walletCurrency, "USD")
        XCTAssertEqual(usd.ecbRate, F.d("1.0900"))
        XCTAssertEqual(usd.ecbRateDay, FX.isoDayToDate("2030-02-14"))
        let eur = try XCTUnwrap(reading.positions.first { $0.apiTicker == "ZZA_US_EQ" })
        XCTAssertNil(eur.walletCurrency, "a euro position reads as before")
        XCTAssertEqual(eur.currentValueEur, F.d("40.004"))
        let v = try XCTUnwrap(CoreLogic.Investments.listValuations(for: [account.id], in: ctx).last)
        XCTAssertEqual(v.marketValueEur, F.d("105.00"), "40.00 + 60.00 + 5.00")
    }

    // Without a rate from the week up to the reading, nothing is guessed: the summary's total, as before.
    @MainActor
    func testAPositionInADollarWalletWithoutARate_leavesTheValueAtTheSummarysTotal() async throws {
        let ctx = try S.makeContext()
        let account = try t212Account(ctx, statements: false)
        let fake = FakeTrading212(
            summary: .success(F.summary(total: "105.034", cash: "5.00")),
            positions: .success([F.position("ZZB_US_EQ", isin: F.isinB, quantity: "2", value: "65.40", wallet: "USD")]))
        let store = MemoryTrading212Cache()

        let outcome = await R.run(in: ctx, keychain: keys, trading212: { _ in fake }, trading212Cache: store, ecb: FakeECB(),
                                  now: t212Now)
        XCTAssertEqual(outcome.notices.count, 1)
        XCTAssertTrue(outcome.notices[0].hasPrefix("Trading 212 valued its positions in USD, not euros, and there is no ECB rate "
            + "from the week up to the reading ("), outcome.notices[0])
        XCTAssertTrue(outcome.notices[0].hasSuffix("); the value is the summary's total."), outcome.notices[0])
        XCTAssertNil(store.stored?.latest)
        XCTAssertEqual(try CoreLogic.Investments.listValuations(for: [account.id], in: ctx).last?.marketValueEur, F.d("105.03"))
    }

    // A stock bought from the dollar wallet after a conversion the API reported: the reading values it at the ECB rate,
    // the history at each day's, and the breakdown adds up with the currency effect explained. By hand: EUR 1000 − 200 =
    // 800.00; USD 215.68 − 100 = 115.68, worth 106.13 at 1.0900; the stock cost 100 ÷ 1.0820 = 92.42 and is worth
    // 109 ÷ 1.0900 = 100.00; U 7.58, fees 0.30 (0.32 USD at 1.0800), X 106.13 − 199.70 + 92.42 = −1.15; 7.58 − 0.30 − 1.15 = 6.13.
    @MainActor
    func testADollarWalletHolding_addsUpInTheBreakdown() async throws {
        let ctx = try S.makeContext()
        let account = try t212Account(ctx, statements: true)
        let fake = FakeTrading212(
            summary: .success(F.summary(total: "1006.13", cash: "906.13")),
            positions: .success([F.position("ZZB_US_EQ", isin: F.isinB, quantity: "1", value: "109.00", wallet: "USD")]),
            orders: ["": F.page([F.fill("8000000050", "2030-02-11T15:00:00Z", ticker: "ZZB_US_EQ", isin: F.isinB, units: "1",
                                        net: "-100.00", wallet: "USD")])],
            transactions: ["": F.page([
                F.transaction("cv-1f", "2030-02-10T10:00:00Z", type: "FEE", amount: "-0.32", currency: "USD"),
                F.transaction("cv-1d", "2030-02-10T10:00:00Z", type: "DEPOSIT", amount: "216.00", currency: "USD"),
                F.transaction("cv-1w", "2030-02-10T10:00:00Z", type: "WITHDRAW", amount: "-200.00"),
            ])])
        let ecb = FakeECB(ninetyDays: FakeECB.usd(["2030-02-10": "1.0800", "2030-02-11": "1.0820", "2030-02-14": "1.0900"]))
        let store = MemoryTrading212Cache()

        let outcome = await R.run(in: ctx, keychain: keys, trading212: { _ in fake }, trading212Cache: store, ecb: ecb,
                                  followTrading212History: true, now: t212Now)
        XCTAssertEqual(outcome.failures, [])
        XCTAssertEqual(try CoreLogic.Investments.listValuations(for: [account.id], in: ctx).last?.marketValueEur, F.d("1006.13"))
        let asked = await ecb.asked
        XCTAssertEqual(asked, [.ninetyDays], "one fetch values the reading, the history and the cash")

        let holdings = try XCTUnwrap(CoreLogic.Stocks.holdings(for: account, cache: store.stored, pnlEur: F.d("6.13"),
                                                               costBasisEur: F.d("1000.00"), in: ctx))
        let b = try XCTUnwrap(holdings.breakdown, holdings.problem ?? "")
        XCTAssertEqual(b.unrealisedEur, F.d("7.58"))
        XCTAssertEqual(b.feesEur, F.d("0.30"))
        XCTAssertEqual(b.currencyEur, F.d("-1.15"))
        XCTAssertEqual(b.walletsEur["USD"], F.d("106.13"))
        XCTAssertEqual(b.units, [.init(instrumentKey: "ZZB_US_EQ", ledgerUnits: 1, readingUnits: 1)])
        XCTAssertEqual(b.failing, [])
        XCTAssertTrue(b.addsUp)
    }

    // A dollar item whose day the ECB hasn't published yet waits quietly, since that's routine (a weekend, the hours
    // before the day's publication); a fetch that fails is named, as a notice, not a failure (D26).
    @MainActor
    func testADollarItemWaitingForItsRate_isQuiet_butAFailedFetchIsNamed() async throws {
        let items = ["": F.page([
            F.transaction("int-u1", "2030-02-15T03:00:00Z", type: "INTEREST_ON_FREE_CASH", amount: "0.37", currency: "USD"),
            F.transaction("int-u0", "2030-02-14T03:00:00Z", type: "INTEREST_ON_FREE_CASH", amount: "0.37", currency: "USD"),
        ])]
        let ctx = try S.makeContext()
        _ = try t212Account(ctx, statements: true)
        let ecb = FakeECB(ninetyDays: FakeECB.usd(["2030-02-13": "1.0890", "2030-02-14": "1.0900"]))
        let store = MemoryTrading212Cache()
        let quiet = await R.run(in: ctx, keychain: keys, trading212: { _ in FakeTrading212(positions: self.positions(), transactions: items) },
                                trading212Cache: store, ecb: ecb, followTrading212History: true, now: t212Now)
        XCTAssertEqual(quiet.failures, [])
        XCTAssertEqual(quiet.notices, ["Broker: 1 new Trading 212 event from the API."])
        XCTAssertEqual(store.stored?.ecbRates?.rates.keys.sorted(), ["USD"], "kept on the device")
        let asked = await ecb.asked
        XCTAssertEqual(asked, [.ninetyDays], "the dollars now held have a rate from that same fetch")

        let offline = try S.makeContext()
        _ = try t212Account(offline, statements: true)
        let failed = await R.run(in: offline, keychain: keys,
                                 trading212: { _ in FakeTrading212(positions: self.positions(), transactions: items) },
                                 trading212Cache: MemoryTrading212Cache(), ecb: FakeECB(), followTrading212History: true,
                                 now: t212Now)
        XCTAssertEqual(failed.failures, [])
        XCTAssertEqual(failed.notices.count, 1)
        XCTAssertTrue(failed.notices[0].hasPrefix(
            "Broker: 2 new Trading 212 events in cash movements wait for the ECB's rates, which couldn't be fetched ("),
            failed.notices[0])
    }

    // Dollars held and nothing new to save: the refresh still keeps a recent ECB rate for them, which the account's
    // page values them at.
    @MainActor
    func testDollarsHeld_keepARecentRateOnTheDevice() async throws {
        let ctx = try S.makeContext()
        let account = try t212Account(ctx, statements: true)
        let key = "t212:v1:CV00000009"
        ctx.insert(BrokerEvent(
            id: CoreLogic.BrokerEvents.recordId(accountId: account.id, importKey: key), account: account, kind: "conversion",
            occurredAt: F.at("2030-01-03T10:00:00Z"), amount: -100, currency: "EUR", amountEur: -100, fxRateUsed: F.d("1.08"),
            counterAmount: F.d("107.84"), counterCurrency: "USD", fee: F.d("-0.16"), feeCurrency: "USD", source: "statement",
            importKey: key))
        try ctx.save()
        let ecb = FakeECB(ninetyDays: FakeECB.usd(["2030-02-14": "1.0900"]))
        let store = MemoryTrading212Cache()
        let fake = FakeTrading212(positions: positions())

        _ = await R.run(in: ctx, keychain: keys, trading212: { _ in fake }, trading212Cache: store, ecb: ecb,
                        followTrading212History: true, now: t212Now)
        XCTAssertEqual(store.stored?.ecbRates?.rates["USD"]?.map(\.rate), [F.d("1.0900")])
        _ = await R.run(in: ctx, keychain: keys, trading212: { _ in fake }, trading212Cache: store, ecb: ecb,
                        followTrading212History: true, now: t212Now.addingTimeInterval(600))
        let asked = await ecb.asked
        XCTAssertEqual(asked, [.ninetyDays], "a rate from the week up to the reading is kept")
    }

    @MainActor
    func testAnUnreadableCacheIsANotice_andTheReadingStartsItAgain() async throws {
        let ctx = try S.makeContext()
        _ = try t212Account(ctx, statements: false)
        let fake = FakeTrading212(positions: positions())
        let store = MemoryTrading212Cache(nil)

        let outcome = await R.run(in: ctx, keychain: keys, trading212: { _ in fake }, trading212Cache: store, ecb: FakeECB(), now: t212Now)
        XCTAssertEqual(outcome.notices, ["The Trading 212 cache couldn't be read; it starts again from this reading."])
        XCTAssertEqual(store.stored?.readings.count, 1)
    }

    @MainActor
    func testAFundsAccountIsUntouchedByTrading212() async throws {
        let ctx = try S.makeContext()
        ctx.insert(Account(externalId: "f", type: .broker, institution: "F", name: "Funds", currency: "EUR",
                           liveValueSource: R.fundsSource))
        try ctx.save()
        let fake = FakeTrading212(positions: positions())
        let store = MemoryTrading212Cache()

        let outcome = await R.run(in: ctx, keychain: keys, trading212: { _ in fake }, trading212Cache: store, ecb: FakeECB(), now: t212Now)
        XCTAssertEqual(outcome.failures, ["Funds: add the EODHD key in Settings; not saved."])
        let asked = await fake.asked
        XCTAssertEqual(asked, [])
        XCTAssertEqual(store.saves, 0)
    }

    // MARK: - Background schedule

    private let madrid = TimeZone(identifier: "Europe/Madrid")!

    private func local(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = madrid
        return cal.date(from: DateComponents(year: 2030, month: month, day: day, hour: hour, minute: minute))!
    }

    func testTheNextBackgroundRunIsTheFirstSixInTheMorningAtLeastSixHoursAway() {
        XCTAssertEqual(R.nextBackgroundRun(after: local(3, 12, 22), timeZone: madrid), local(3, 13, 6),
                       "an evening run books the next morning")
        XCTAssertEqual(R.nextBackgroundRun(after: local(3, 12, 0), timeZone: madrid), local(3, 12, 6),
                       "exactly six hours away still counts")
        XCTAssertEqual(R.nextBackgroundRun(after: local(3, 12, 7, 30), timeZone: madrid), local(3, 13, 6),
                       "a morning run books tomorrow's")
        XCTAssertEqual(R.nextBackgroundRun(after: local(3, 12, 3), timeZone: madrid), local(3, 13, 6),
                       "not straight after a run in the small hours")
    }

    func testALaunchAfterMidnightKeepsTheMorningRunAlreadyBooked() {
        // Booked the evening before for 6:00; booking again at 1:00 would skip to the day after.
        XCTAssertNil(R.backgroundRunToBook(after: local(3, 13, 1), alreadyBooked: true, timeZone: madrid))
        XCTAssertEqual(R.backgroundRunToBook(after: local(3, 13, 1), alreadyBooked: false, timeZone: madrid),
                       local(3, 14, 6), "with nothing booked, the next run follows the usual rule")
    }

    func testTheNextBackgroundRunStaysAtSixAcrossAClockChange() {
        // Summer time starts on the night of 30 to 31 March 2030, and ends on that of 26 to 27 October.
        XCTAssertEqual(R.nextBackgroundRun(after: local(3, 30, 20), timeZone: madrid), local(3, 31, 6))
        XCTAssertEqual(R.nextBackgroundRun(after: local(10, 26, 22), timeZone: madrid), local(10, 27, 6))
    }
}

private struct FailingPrices: CryptoPriceSource {
    let error: any Error
    func prices(for coinIds: [String]) async throws -> [String: Decimal] { throw error }
}

private struct StubKeys: MarketKeys {
    // nil reads a key.
    let t212: MarketKeyError?
    func loadTrading212() throws -> Trading212Credentials {
        if let t212 { throw t212 }
        return Trading212Credentials(key: "k", secret: "s")
    }
    func loadEODHD() throws -> String { throw MarketKeyError.notFound }
}

// Serves canned prices instead of hitting CoinGecko.
private struct StubPrices: CryptoPriceSource {
    let stub: [String: Decimal]
    init(_ stub: [String: Decimal]) { self.stub = stub }
    func prices(for coinIds: [String]) async throws -> [String: Decimal] {
        stub.filter { coinIds.contains($0.key) }
    }
}
