import XCTest
import SwiftData
@testable import CoreBridge
@testable import CoreLogic
@testable import CoreModel

@MainActor
final class BridgeQueriesTests: XCTestCase {
    private let now = BridgeFixture.now

    private func replica(_ f: BridgeFixture) throws -> BridgeReplica {
        try BridgeReplica(try BridgeExport.make(in: f.ctx, appState: BridgeFixture.appState, redact: true, now: now))
    }

    func test_overview_matchesTheDashboardAndExplainsEachBalance() throws {
        let f = try BridgeFixture()
        let o = try replica(f).overview(now: now.addingTimeInterval(3_600))

        let personal = try XCTUnwrap(f.ctx.fetch(FetchDescriptor<AccountSpace>()).first(where: \.isDefault))
        let dashboard = try XCTUnwrap(CoreLogic.Dashboard.summary(
            spaceId: personal.id, defaultSpaceId: personal.id, months: 1, now: now.addingTimeInterval(3_600),
            cycle: BridgeFixture.appState.cycle, in: f.ctx))
        XCTAssertEqual(o.netWorth, dashboard.totalNetWorth)
        XCTAssertEqual(o.space, "Personal")
        XCTAssertEqual(o.snapshotAgeMinutes, 60)

        let source = Dictionary(uniqueKeysWithValues: o.accounts.map { ($0.name, $0.balanceSource) })
        XCTAssertEqual(source["Main"], "bank")
        XCTAssertEqual(source["Savings"], "anchor")
        XCTAssertEqual(source["Card"], "opening")
        XCTAssertEqual(source["Broker"], "valuation")
        XCTAssertNotNil(o.accounts.first { $0.name == "Card" }?.feedSince)

        let connection = try XCTUnwrap(o.connections.first)
        XCTAssertEqual(connection.daysUntilExpiry, 79)
        XCTAssertEqual(connection.accounts, 1)
        // UNKNOWN CREDIT, the split leg and the USD diner; the shared-group payback doesn't count.
        XCTAssertEqual(o.uncategorizedCount, 3)
    }

    func test_businessSpace_runsOnCalendarMonthsWhateverThePayCycle() throws {
        let f = try BridgeFixture()
        let shared = try XCTUnwrap(f.usd.space)
        var state = BridgeFixture.appState
        state.cycleStartDay = 20
        func firstMonth() throws -> BridgeQueries.Month? {
            let r = try BridgeReplica(try BridgeExport.make(in: f.ctx, appState: state, redact: true, now: now))
            let o = try r.overview(spaceId: shared.id, now: now)
            XCTAssertEqual(o.spaces.first { $0.id == shared.id }?.isBusiness, shared.isBusiness == true)
            XCTAssertEqual(try r.monthlyFlow(months: 1, spaceId: shared.id, now: now).first?.start, o.currentPeriod?.start)
            return o.currentPeriod
        }
        XCTAssertNotEqual(try firstMonth()?.start, BridgeFixture.utcDay(2026, 3, 1))
        shared.isBusiness = true
        try f.ctx.save()
        XCTAssertEqual(try firstMonth()?.start, BridgeFixture.utcDay(2026, 3, 1))
        XCTAssertEqual(try firstMonth()?.end, BridgeFixture.utcDay(2026, 4, 1))
    }

    // A live price times a quantity has more than two decimals; Claude should see cents. The
    // ledger sum of a valued account isn't its balance, so it's replaced by cost basis and P&L.
    func test_overview_roundsEurosToCents_andValuedAccountsShowCostBasisNotLedger() throws {
        let f = try BridgeFixture()
        f.ctx.insert(PortfolioValuation(account: f.broker, asOf: BridgeFixture.day(0),
                                        marketValueEur: Decimal(string: "1234.56789")!, cashValueEur: 0, notes: nil))
        try f.ctx.save()
        let o = try replica(f).overview(now: now.addingTimeInterval(3_600))

        func isCents(_ d: Decimal?) -> Bool {
            guard var d else { return true }
            var rounded = Decimal()
            NSDecimalRound(&rounded, &d, 2, .plain)
            return rounded == d
        }
        XCTAssertTrue(o.accounts.allSatisfy { isCents($0.balanceEur) && isCents($0.costBasisEur) && isCents($0.pnlEur) })
        XCTAssertTrue([o.netWorth, o.cash, o.liabilities, o.investments].allSatisfy(isCents))
        XCTAssertTrue(o.groups.allSatisfy { isCents($0.eur) })

        let broker = try XCTUnwrap(o.accounts.first { $0.name == "Broker" })
        XCTAssertNil(broker.balanceNative)
        XCTAssertNotNil(broker.costBasisEur)
        XCTAssertNotNil(broker.pnlEur)
        XCTAssertNotNil(o.accounts.first { $0.name == "Main" }?.balanceNative)
    }

    func test_transactions_filterByTextCategoryAmountAndCarryBankDetails() throws {
        let f = try BridgeFixture()
        let r = try replica(f)

        let market = try r.transactions(.init(text: "sample market"))
        XCTAssertEqual(market.total, 2)
        XCTAssertEqual(market.rows.first { $0.id == f.bankRow.id }?.bankCode, "CARD_PAYMENT")
        XCTAssertEqual(market.rows.first { $0.id == f.bankRow.id }?.creditor, "SAMPLE MARKET")

        XCTAssertEqual(try r.transactions(.init(category: "groceries")).total, 2)
        XCTAssertEqual(try r.transactions(.init(uncategorized: true)).total, 3)
        let big = try r.transactions(.init(minAmount: 150, transfers: false))
        XCTAssertEqual(big.rows.map(\.description), ["PAYROLL EXAMPLE LTD"])

        let paged = try r.transactions(.init(limit: 2, offset: 1))
        XCTAssertEqual(paged.rows.count, 2)
        XCTAssertGreaterThan(paged.total, 2)

        let mirrorSource = try XCTUnwrap(r.transactions(.init(text: "To Card", direction: .debit)).rows.first)
        XCTAssertEqual(mirrorSource.mirrorTxIds?.count, 1)
    }

    func test_flowAndBreakdown_usePayCycleAndDashboardRules() throws {
        let f = try BridgeFixture()
        let r = try replica(f)

        let flow = try r.monthlyFlow(months: 2, now: now)
        XCTAssertEqual(flow.count, 2)
        let cycleStart = CoreLogic.Dashboard.cycleStart(now, cycle: BridgeFixture.appState.cycle)
        XCTAssertEqual(flow.last?.start, cycleStart, "buckets follow the phone's day-20 cycle")
        XCTAssertEqual(flow.last.map { $0.income - $0.expense }, flow.last?.net)

        let breakdown = Dictionary(uniqueKeysWithValues: try r.categoryBreakdown(containing: now).map { ($0.category, $0.total) })
        XCTAssertEqual(breakdown["Restaurants"], 85, "bistro 40 + the dinner group's net 45 under its primary's category")
        XCTAssertEqual(breakdown["Groceries"], 40, "a refund in a spending category offsets it")
        XCTAssertEqual(breakdown["Uncategorized"], 25)
    }

    func test_rulesRoutesCategoriesAndSyncStatus() throws {
        let f = try BridgeFixture()
        let r = try replica(f)
        XCTAssertEqual(try r.rules().map(\.pattern), ["SAMPLE MARKET"])
        let route = try XCTUnwrap(r.routes().first)
        XCTAssertEqual(route.mirrorCount, 1)
        XCTAssertEqual(route.target, "Card")
        XCTAssertEqual(try r.categories().first { $0.name == "Restaurants" }?.parent, "Food")
        let status = try r.syncStatus(now: now)
        XCTAssertEqual(status.runs.first?.inserted, 3)
        XCTAssertEqual(status.connections.count, 1)
    }

    func test_transferCandidates_findUnpairedSameAmountLegs() throws {
        let f = try BridgeFixture()
        let out = Transaction(account: f.checking, externalId: "x-out", bookedAt: BridgeFixture.day(-2), amount: -75,
                              currency: "EUR", amountEur: -75, direction: .debit, description: "Exchange")
        let into = Transaction(account: f.savings, externalId: "x-in", bookedAt: BridgeFixture.day(-1), amount: 75,
                               currency: "EUR", amountEur: 75, direction: .credit, description: "Top-up")
        f.ctx.insert(out); f.ctx.insert(into)
        try f.ctx.save()
        let r = try replica(f)

        let window = try r.transferCandidates(txId: nil, from: BridgeFixture.day(-10), to: now)
        let pair = try XCTUnwrap(window.first { $0.debit.id == out.id })
        XCTAssertEqual(pair.credit.id, into.id)
        XCTAssertTrue(pair.withinDetectWindow)
        XCTAssertFalse(window.contains { $0.debit.isTransfer || $0.credit.isTransfer })

        XCTAssertEqual(try r.transferCandidates(txId: out.id, from: nil, to: nil).map(\.credit.id), [into.id])
        XCTAssertThrowsError(try r.transferCandidates(txId: UUID(), from: nil, to: nil))
    }

    func test_paybackCandidates_listCreditsNearAnExpense() throws {
        let f = try BridgeFixture()
        let r = try replica(f)
        let bistro = try XCTUnwrap(r.transactions(.init(text: "EXAMPLE BISTRO")).rows.first)
        let candidates = try r.paybackCandidates(txId: bistro.id)
        XCTAssertTrue(candidates.contains { $0.description == "UNKNOWN CREDIT" })
        XCTAssertFalse(candidates.contains { $0.description == "PAYBACK FROM FRIEND" }, "already in a shared group")
    }

    func test_fundPositions_perFundFiguresSwitchesAndTheCashLedger() throws {
        let f = try BridgeFixture()
        let p = try replica(f).fundPositions(accountId: f.broker.id)
        XCTAssertEqual(p.account, "Broker")
        XCTAssertEqual(p.trades, 3)

        let sold = try XCTUnwrap(p.funds.first { $0.isin == BridgeFixture.fundA })
        XCTAssertFalse(sold.held)
        XCTAssertEqual(sold.units, 0)
        XCTAssertNil(sold.averagePriceEur)
        XCTAssertEqual(sold.realisedGainEur, 20)
        let held = try XCTUnwrap(p.funds.first { $0.isin == BridgeFixture.fundB })
        XCTAssertTrue(held.held)
        XCTAssertEqual(held.units, Decimal(string: "6.125"))
        XCTAssertEqual(held.costEur, 120)
        XCTAssertEqual(held.averagePriceEur, Decimal(string: "19.5918"), "120 / 6.125, to four decimals")

        let pair = try XCTUnwrap(p.switches.first)
        XCTAssertEqual(p.switches.count, 1)
        XCTAssertEqual(pair.sell?.isin, BridgeFixture.fundA)
        XCTAssertEqual(pair.buy?.isin, BridgeFixture.fundB)
        XCTAssertEqual(pair.buy?.date, BridgeFixture.utcDay(2030, 3, 12))

        // 250 at the anchor, −100 for the buy, +120 −120 for the switch.
        let cash = try XCTUnwrap(p.cash)
        XCTAssertEqual(cash.anchorEur, 250)
        XCTAssertEqual(cash.currentEur, 150)
        XCTAssertEqual(cash.lowestEur, 150)
        XCTAssertEqual(cash.lowestOn, BridgeFixture.utcDay(2030, 1, 20))

        XCTAssertNil(try replica(f).fundPositions(accountId: f.checking.id).cash)
        XCTAssertThrowsError(try replica(f).fundPositions(accountId: UUID()))
    }

    // MARK: - Trading 212

    private let takenAt = BridgeFixture.now.addingTimeInterval(-3_600)

    // A deposit, a conversion to dollars, a buy in each wallet, a sale, a dollar dividend and a
    // withdrawal. By hand: ZZA 10 at 300.00, 4 sold for 130.00 at a cost of 120.00, 6 left at
    // 180.00; ZZB 4 at 181.82 (200.00 dollars). Wallets EUR 530.00 and USD 17.68, which is 16.07
    // at the fixture's dollar rate. The latest Trading 212 valuation is the reading's value.
    private func addStocksAccount(_ f: BridgeFixture) throws -> Account {
        let group = try XCTUnwrap(f.ctx.fetch(FetchDescriptor<AccountGroup>()).first { $0.kind == .investment })
        let account = Account(
            group: group, externalId: "manual-stocks", type: .broker, institution: "Example", name: "Stocks",
            currency: "EUR", manualOpeningBalance: 0, costBasisOpeningEur: 900, costBasisOpeningAt: BridgeFixture.day(-40),
            liveValueSource: "t212")
        f.ctx.insert(account)
        func add(_ kind: BrokerEventKind, _ day: Int, key: String? = nil, units: Decimal? = nil, _ amount: String,
                 _ currency: String = "EUR", eur: String? = nil, rate: String? = nil, counter: String? = nil,
                 fee: String? = nil, withholding: String? = nil, id: String) {
            f.ctx.insert(BrokerEvent(
                id: CoreLogic.BrokerEvents.recordId(accountId: account.id, importKey: "test:v1:\(id)"), account: account,
                kind: kind.rawValue, occurredAt: BridgeFixture.day(day), instrumentKey: key, ticker: key,
                isin: key.map { "ZZ0000000\($0.suffix(1))00" }, units: units, amount: Decimal(string: amount)!,
                currency: currency, amountEur: eur.flatMap { Decimal(string: $0) }, fxRateUsed: rate.flatMap { Decimal(string: $0) },
                counterAmount: counter.flatMap { Decimal(string: $0) }, counterCurrency: counter == nil ? nil : "USD",
                fee: fee.flatMap { Decimal(string: $0) }, feeCurrency: fee == nil ? nil : "USD",
                withholdingTax: withholding.flatMap { Decimal(string: $0) }, withholdingCurrency: withholding == nil ? nil : "USD",
                source: "statement", importKey: "test:v1:\(id)"))
        }
        add(.deposit, -30, "1000.00", id: "D1")
        add(.conversion, -29, "-200.00", rate: "1.08", counter: "215.68", fee: "-0.32", id: "C1")
        add(.buy, -28, key: "ZZA", units: 10, "-300.00", id: "B1")
        add(.buy, -27, key: "ZZB", units: 4, "-200.00", "USD", eur: "-181.82", rate: "1.10", id: "B2")
        add(.sell, -20, key: "ZZA", units: 4, "130.00", id: "S1")
        add(.dividend, -10, key: "ZZB", "2.00", "USD", eur: "1.90", rate: "1.05", withholding: "0.35", id: "V1")
        add(.withdrawal, -5, "-100.00", id: "W1")
        f.ctx.insert(PortfolioValuation(account: account, asOf: takenAt, marketValueEur: Decimal(string: "921.07")!,
                                        cashValueEur: Decimal(string: "546.07")!, notes: "auto: t212"))
        try f.ctx.save()
        return account
    }


    private var reading: CoreLogic.T212Reading {
        CoreLogic.T212Reading(
            takenAt: takenAt, summary: .init(total: Decimal(string: "921.07")!, cash: Decimal(string: "546.07")!, invested: nil),
            positions: [
                .init(apiTicker: "ZZA_EQ", isin: "ZZ0000000A00", name: "Example A", currency: "EUR", quantity: 6,
                      averagePricePaid: nil, currentPrice: nil, currentValueEur: 190, totalCostEur: nil),
                .init(apiTicker: "ZZB_US_EQ", isin: "ZZ0000000B00", name: "Example B", currency: "USD", quantity: 4,
                      averagePricePaid: nil, currentPrice: nil, currentValueEur: 185, totalCostEur: nil),
            ])
    }

    private func replica(_ f: BridgeFixture, reading: CoreLogic.T212Reading?) throws -> BridgeReplica {
        var state = BridgeFixture.appState
        state.trading212Reading = reading
        return try BridgeReplica(try BridgeExport.make(in: f.ctx, appState: state, redact: true, now: now))
    }

    // ECB reference rates as the server fetches them: the day before the reading's is the latest.
    private let ecb = [
        EcbRate(date: BridgeFixture.utcDay(2026, 2, 20), currency: "USD", rate: Decimal(string: "1.30")!),
        EcbRate(date: BridgeFixture.utcDay(2026, 3, 9), currency: "USD", rate: Decimal(string: "1.10")!),
        EcbRate(date: BridgeFixture.utcDay(2026, 3, 9), currency: "GBP", rate: Decimal(string: "0.85")!),
    ]

    func test_trading212Positions_perStockWalletsAndAPnLThatAddsUp() throws {
        let f = try BridgeFixture()
        let account = try addStocksAccount(f)
        let r = try replica(f, reading: reading)
        XCTAssertEqual(try r.trading212CurrenciesNeedingRates(accountId: account.id), ["USD"])
        let p = try r.trading212Positions(accountId: account.id, instrumentKey: "ZZA", ecbRates: ecb, now: now)
        XCTAssertEqual(p.account, "Stocks")
        XCTAssertEqual(p.events, 7)
        XCTAssertEqual(p.readingTakenAt, takenAt)

        let zza = try XCTUnwrap(p.stocks.first { $0.instrumentKey == "ZZA" })
        XCTAssertTrue(zza.held)
        XCTAssertEqual(zza.units, 6)
        XCTAssertEqual(zza.costEur, 180)
        XCTAssertEqual(zza.averagePriceEur, 30)
        XCTAssertEqual(zza.valueEur, 190)
        XCTAssertEqual(zza.unrealisedEur, 10)
        XCTAssertEqual(zza.realisedEur, 10)
        let zzb = try XCTUnwrap(p.stocks.first { $0.instrumentKey == "ZZB" })
        XCTAssertEqual(zzb.costEur, Decimal(string: "181.82"))
        XCTAssertEqual(zzb.dividendsEur, Decimal(string: "1.90"))

        XCTAssertEqual(p.wallets.map(\.currency), ["EUR", "USD"])
        XCTAssertEqual(p.wallets.map(\.balance), [530, Decimal(string: "17.68")!])
        XCTAssertEqual(p.wallets.map(\.balanceEur), [530, Decimal(string: "16.07")!])
        XCTAssertEqual(p.wallets.map(\.rate), [nil, Decimal(string: "1.10")!])
        XCTAssertEqual(p.wallets.map(\.rateDate), [nil, BridgeFixture.utcDay(2026, 3, 9)])

        let b = try XCTUnwrap(p.breakdown, p.breakdownProblem ?? "")
        XCTAssertEqual(b.mode, "reading")
        XCTAssertEqual(b.pnlEur, Decimal(string: "21.07"))
        XCTAssertEqual(b.unrealisedEur, Decimal(string: "13.18"))
        XCTAssertEqual(b.realisedEur, 10)
        XCTAssertEqual(b.dividendsEur, Decimal(string: "1.90"))
        XCTAssertEqual(b.feesEur, Decimal(string: "0.30"))
        XCTAssertEqual(b.currencyEffectEur, Decimal(string: "-3.71"))
        XCTAssertEqual(b.paidInDifferenceEur, 0)
        XCTAssertEqual(b.notExplainedEur, 0)
        XCTAssertEqual(b.failing, [])
        XCTAssertTrue(b.addsUp)
        XCTAssertEqual(b.rates.map(\.currency), ["USD"])
        XCTAssertEqual(b.rates.map(\.rate), [Decimal(string: "1.10")!])
        XCTAssertEqual(b.rates.map(\.date), [BridgeFixture.utcDay(2026, 3, 9)])
        XCTAssertEqual(b.units.map(\.matches), [true, true])

        let trades = try XCTUnwrap(p.instrumentEvents)
        XCTAssertEqual(trades.map(\.kind), ["buy", "sell"])
        XCTAssertEqual(trades.map(\.realisedEur), [nil, 10])
    }

    func test_trading212Positions_withoutAReading_explainsTheAccountFromItsValuation() throws {
        let f = try BridgeFixture()
        let account = try addStocksAccount(f)
        let p = try replica(f, reading: nil).trading212Positions(accountId: account.id, ecbRates: ecb, now: now)
        let b = try XCTUnwrap(p.breakdown, p.breakdownProblem ?? "")
        XCTAssertEqual(b.mode, "account")
        XCTAssertEqual(b.unrealisedEur, Decimal(string: "13.18"))
        XCTAssertEqual(b.notExplainedEur, 0)
        XCTAssertNil(b.readingsCheckEur)
        XCTAssertNil(p.readingTakenAt)
        XCTAssertEqual(p.stocks.map(\.valueEur), [nil, nil])
        XCTAssertNil(p.instrumentEvents)
    }

    // The reading belongs to the account valued from Trading 212; a missing opening leaves no P&L,
    // and an incomplete history says which stock.
    // The fixture's synced rate table has a dollar rate; it is never used, and a rate more than a
    // week older than the reading is no rate.
    func test_trading212Positions_valuesDollarCashOnlyAtAFetchedRecentRate() throws {
        let f = try BridgeFixture()
        let account = try addStocksAccount(f)
        let r = try replica(f, reading: reading)
        for rates in [[], [EcbRate(date: BridgeFixture.utcDay(2026, 3, 2), currency: "USD", rate: Decimal(string: "1.10")!)]] {
            let p = try r.trading212Positions(accountId: account.id, ecbRates: rates, now: now)
            XCTAssertNil(p.breakdown)
            XCTAssertTrue(p.breakdownProblem?.contains("No ECB reference rate for USD") == true, p.breakdownProblem ?? "")
            let usd = try XCTUnwrap(p.wallets.first { $0.currency == "USD" })
            XCTAssertNil(usd.balanceEur)
            XCTAssertNil(usd.rate)
            XCTAssertEqual(p.stocks.count, 2, "the stocks still show")
        }
        let week = try r.trading212Positions(
            accountId: account.id,
            ecbRates: [EcbRate(date: BridgeFixture.utcDay(2026, 3, 3), currency: "USD", rate: Decimal(string: "1.10")!)], now: now)
        XCTAssertEqual(week.breakdown?.notExplainedEur, 0, "a week old is still a rate")
    }

    func test_trading212Positions_saysWhyWhenItCant() throws {
        let f = try BridgeFixture()
        let r = try replica(f, reading: reading)
        let noOpening = try r.trading212Positions(accountId: f.checking.id, now: now)
        XCTAssertNil(noOpening.readingTakenAt)
        XCTAssertNil(noOpening.breakdown)
        XCTAssertTrue(noOpening.breakdownProblem?.contains("no cost-basis opening") == true, noOpening.breakdownProblem ?? "")
        // The fixture's broker holds a split leg with no instrument.
        XCTAssertThrowsError(try r.trading212Positions(accountId: f.broker.id, now: now)) {
            XCTAssertTrue("\($0)".contains("fixture:split"), "\($0)")
        }
        XCTAssertThrowsError(try r.trading212Positions(accountId: UUID(), now: now))
    }
}
