import XCTest
import SwiftData
@testable import CoreLogic
@testable import CoreModel

@MainActor
final class InvestmentsTests: XCTestCase {
    typealias S = TransferTestSupport
    typealias I = CoreLogic.Investments

    private func makeGroup(_ ctx: ModelContext, name: String, kind: AccountGroupKind) -> AccountGroup {
        let g = AccountGroup(name: name, kind: kind)
        ctx.insert(g)
        return g
    }

    private func makeValuation(
        _ ctx: ModelContext,
        account: Account,
        asOf: Date,
        marketValueEur: Decimal,
        cashValueEur: Decimal? = nil
    ) -> PortfolioValuation {
        let v = PortfolioValuation(
            account: account, asOf: asOf,
            marketValueEur: marketValueEur, cashValueEur: cashValueEur
        )
        ctx.insert(v)
        return v
    }

    private func day(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var cal = Calendar(identifier: .iso8601)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }

    // MARK: - DB readers

    func testListAccountsInSpaceFiltersToInvestmentGroupNonArchived() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx, name: "Personal")
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let cashGroup = makeGroup(ctx, name: "Cash", kind: .cash)

        let inv = Account(
            group: invGroup, space: space, externalId: "inv",
            type: .broker, institution: "T212", name: "T212", currency: "EUR"
        )
        let invArchived = Account(
            group: invGroup, space: space, externalId: "old",
            type: .broker, institution: "Old", name: "Old", currency: "EUR",
            archived: true
        )
        let cash = Account(
            group: cashGroup, space: space, externalId: "cash",
            type: .bank, institution: "BBVA", name: "Checking", currency: "EUR"
        )
        ctx.insert(inv); ctx.insert(invArchived); ctx.insert(cash)
        try ctx.save()

        let rows = try I.listAccountsInSpace(spaceId: space.id, defaultSpaceId: space.id, in: ctx)
        let names = Set(rows.map { $0.account.name })
        XCTAssertEqual(names, ["T212"], "Only non-archived investment-kind accounts in space")
    }

    func testInvestmentAccountRowKeepsItsAccountAndGroup() throws {
        let ctx = try S.makeContext()
        let group = makeGroup(ctx, name: "Brokers", kind: .investment)
        let account = Account(group: group, externalId: "broker", type: .broker, institution: "Example", name: "Broker", currency: "EUR")
        ctx.insert(account)
        let row = I.InvestmentAccountRow(account: account, group: group)
        XCTAssertEqual(row.account.id, account.id)
        XCTAssertEqual(row.group.id, group.id)
    }

    func testListAccountsInSpaceDefaultIncludesUnspaced() throws {
        let ctx = try S.makeContext()
        let defaultSpace = S.makeSpace(ctx, name: "Default")
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let inSpace = Account(
            group: invGroup, space: defaultSpace, externalId: "a",
            type: .broker, institution: "X", name: "Spaced", currency: "EUR"
        )
        let unspaced = Account(
            group: invGroup, space: nil, externalId: "b",
            type: .broker, institution: "Y", name: "Unspaced", currency: "EUR"
        )
        ctx.insert(inSpace); ctx.insert(unspaced)
        try ctx.save()

        let rows = try I.listAccountsInSpace(
            spaceId: defaultSpace.id, defaultSpaceId: defaultSpace.id, in: ctx
        )
        let names = Set(rows.map { $0.account.name })
        XCTAssertEqual(names, ["Spaced", "Unspaced"], "Default space includes accounts with no space")
    }

    func testListAccountsInSpaceNonDefaultExcludesUnspaced() throws {
        let ctx = try S.makeContext()
        let defaultSpace = S.makeSpace(ctx, name: "Default")
        let other = S.makeSpace(ctx, name: "Joint")
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let inOther = Account(
            group: invGroup, space: other, externalId: "a",
            type: .broker, institution: "X", name: "InOther", currency: "EUR"
        )
        let unspaced = Account(
            group: invGroup, space: nil, externalId: "b",
            type: .broker, institution: "Y", name: "Unspaced", currency: "EUR"
        )
        ctx.insert(inOther); ctx.insert(unspaced)
        try ctx.save()

        let rows = try I.listAccountsInSpace(
            spaceId: other.id, defaultSpaceId: defaultSpace.id, in: ctx
        )
        let names = Set(rows.map { $0.account.name })
        XCTAssertEqual(names, ["InOther"], "Non-default space excludes unspaced accounts")
    }

    func testListValuationsSortsAscending() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR"
        )
        ctx.insert(acc)
        _ = makeValuation(ctx, account: acc, asOf: day(2026, 3, 1), marketValueEur: 1000)
        _ = makeValuation(ctx, account: acc, asOf: day(2026, 1, 1), marketValueEur: 800)
        _ = makeValuation(ctx, account: acc, asOf: day(2026, 2, 1), marketValueEur: 900)
        try ctx.save()

        let vals = try I.listValuations(for: [acc.id], in: ctx)
        XCTAssertEqual(vals.map(\.marketValueEur), [800, 900, 1000])
    }

    func testListContributionLegsReturnsSignedAmountForTransferTxs() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let inv = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR"
        )
        ctx.insert(inv)
        let g = TransferGroup(pairedAt: .now); ctx.insert(g)

        let deposit = S.makeTx(
            ctx, account: inv, amount: 500, amountEur: 500, direction: .credit,
            isTransfer: true, transferGroup: g
        )
        let withdrawal = S.makeTx(
            ctx, account: inv, amount: -200, amountEur: -200, direction: .debit,
            isTransfer: true, transferGroup: g
        )
        // Non-transfer tx (a buy / dividend) — must NOT appear
        _ = S.makeTx(ctx, account: inv, amount: 50, amountEur: 50, direction: .credit)
        // Transfer-flagged but no group (dangling, ignored)
        _ = S.makeTx(
            ctx, account: inv, amount: 99, amountEur: 99, direction: .credit,
            isTransfer: true
        )
        try ctx.save()

        // An unpaired leg still moved money into the account, so it counts. Only the
        // non-transfer row (a return, not a contribution) is left out.
        let legs = try I.listContributionLegs(for: [inv.id], in: ctx)
        XCTAssertEqual(legs.count, 3)
        XCTAssertEqual(Set(legs.map(\.netEur)), [500, -200, 99])
        XCTAssertTrue(legs.allSatisfy { $0.accountId == inv.id })
        _ = deposit; _ = withdrawal
    }

    func testSumLatestValueTakesNewestPerAccount() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let a = Account(
            group: invGroup, space: space, externalId: "a",
            type: .broker, institution: "T1", name: "T1", currency: "EUR"
        )
        let b = Account(
            group: invGroup, space: space, externalId: "b",
            type: .broker, institution: "T2", name: "T2", currency: "EUR"
        )
        ctx.insert(a); ctx.insert(b)
        _ = makeValuation(ctx, account: a, asOf: day(2026, 1, 1), marketValueEur: 1000)
        _ = makeValuation(ctx, account: a, asOf: day(2026, 4, 1), marketValueEur: 1500)
        _ = makeValuation(ctx, account: b, asOf: day(2026, 3, 1), marketValueEur: 700)
        try ctx.save()

        let total = try I.sumLatestValue(for: [a, b], in: ctx)
        XCTAssertEqual(total, 1500 + 700)
    }

    func testSumLatestValueAddsContributionsBookedAfterTheSnapshot() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let a = Account(
            group: invGroup, space: space, externalId: "a",
            type: .broker, institution: "T1", name: "T1", currency: "EUR"
        )
        ctx.insert(a)
        _ = makeValuation(ctx, account: a, asOf: day(2026, 1, 1), marketValueEur: 1000)
        let g = TransferGroup(pairedAt: .now); ctx.insert(g)
        _ = S.makeTx(
            ctx, account: a, amount: 250, amountEur: 250, direction: .credit,
            bookedAt: day(2026, 5, 1), isTransfer: true, transferGroup: g
        )
        try ctx.save()

        // Net worth must not ignore money paid in since the last snapshot.
        XCTAssertEqual(try I.sumLatestValue(for: [a], in: ctx), 1250)
    }

    // MARK: - computeAccountMetrics (pure)

    func testComputeAccountMetricsEmptyAccountGetsEmptyMetrics() {
        let id = UUID()
        let result = I.computeAccountMetrics(
            bases: [.init(accountId: id)], valuations: [], legs: []
        )
        let m = result[id]
        XCTAssertNotNil(m)
        XCTAssertNil(m?.anchorValueEur)
        XCTAssertNil(m?.valueEur)
        XCTAssertNil(m?.costBasisEur)
        XCTAssertEqual(m?.contributionsSinceValueEur, 0)
    }

    // The headline behaviour: paying money in raises value and cost basis identically, so a
    // deposit never reads as a loss. This is what the old baseline-as-market-value model got
    // wrong — it moved cost basis only.
    func testDepositAfterSnapshotRaisesValueAndCostBasisEqually() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR",
            costBasisOpeningEur: 800, costBasisOpeningAt: day(2026, 1, 1)
        )
        ctx.insert(acc)
        _ = makeValuation(ctx, account: acc, asOf: day(2026, 1, 1), marketValueEur: 1000)
        let g = TransferGroup(pairedAt: .now); ctx.insert(g)
        _ = S.makeTx(
            ctx, account: acc, amount: 500, amountEur: 500, direction: .credit,
            bookedAt: day(2026, 6, 1), isTransfer: true, transferGroup: g
        )
        try ctx.save()

        let m = try XCTUnwrap(try I.loadMetrics(for: [acc], in: ctx)[acc.id])
        XCTAssertEqual(m.anchorValueEur, 1000)
        XCTAssertEqual(m.valueEur, 1500, "snapshot + money in since")
        XCTAssertEqual(m.contributionsSinceValueEur, 500)
        XCTAssertEqual(m.costBasisEur, 1300, "opening + money in since opening")
        XCTAssertEqual(m.pnlEur, 200, "unchanged by the deposit")
    }

    func testLiveValuedAccountIgnoresContributionsInValue() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR",
            costBasisOpeningEur: 800, costBasisOpeningAt: day(2026, 1, 1),
            liveValueSource: "t212"
        )
        ctx.insert(acc)
        _ = makeValuation(ctx, account: acc, asOf: day(2026, 6, 1), marketValueEur: 2000)
        let g = TransferGroup(pairedAt: .now); ctx.insert(g)
        // Booked before the live figure was taken — the feed already sees this money.
        _ = S.makeTx(
            ctx, account: acc, amount: 500, amountEur: 500, direction: .credit,
            bookedAt: day(2026, 3, 1), isTransfer: true, transferGroup: g
        )
        try ctx.save()

        let m = try XCTUnwrap(try I.loadMetrics(for: [acc], in: ctx)[acc.id])
        XCTAssertTrue(m.isLive)
        XCTAssertEqual(m.valueEur, 2000, "live value is authoritative, never adjusted")
        XCTAssertEqual(m.contributionsSinceValueEur, 0)
        XCTAssertEqual(m.costBasisEur, 1300)
    }

    // A rental-yield asset's shape: capital in, then a yield, then an exit. Rent must not read as
    // the asset being sold off in slices.
    @MainActor
    private func makeYieldingAsset(_ ctx: ModelContext) throws -> (Account, CoreModel.Category) {
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Real Estate", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "villa",
            type: .broker, institution: "Brickfund", name: "Villa", currency: "EUR",
            costBasisOpeningEur: 25_000, costBasisOpeningAt: day(2026, 1, 1))
        ctx.insert(acc)
        let income = CoreModel.Category(name: "Investment income", kind: "income")
        ctx.insert(income)
        _ = makeValuation(ctx, account: acc, asOf: day(2026, 1, 1), marketValueEur: 25_000)
        return (acc, income)
    }

    func testDistributionsAreReturnNotAWithdrawalOfCapital() throws {
        let ctx = try S.makeContext()
        let (acc, income) = try makeYieldingAsset(ctx)
        let g = TransferGroup(pairedAt: .now); ctx.insert(g)
        for month in 4...6 {
            _ = S.makeTx(
                ctx, account: acc, amount: -250, amountEur: -250, direction: .debit,
                bookedAt: day(2026, month, 1), isTransfer: true, transferGroup: g,
                category: income)
        }
        try ctx.save()

        let m = try XCTUnwrap(try I.loadMetrics(for: [acc], in: ctx)[acc.id])
        XCTAssertEqual(m.costBasisEur, 25_000, "rent doesn't reduce what's invested")
        XCTAssertEqual(m.distributionsEur, 750)
        XCTAssertEqual(m.valueEur, 25_000, "the property isn't worth less for having paid out")
        XCTAssertEqual(m.totalReturnEur, 750)
        XCTAssertEqual(m.totalReturnPct, Decimal(750) / Decimal(25_000))
    }

    func testExitReturnsCapitalAndKeepsTotalReturnHonest() throws {
        let ctx = try S.makeContext()
        let (acc, income) = try makeYieldingAsset(ctx)
        let g = TransferGroup(pairedAt: .now); ctx.insert(g)
        _ = S.makeTx(
            ctx, account: acc, amount: -3_200, amountEur: -3_200, direction: .debit,
            bookedAt: day(2026, 6, 1), isTransfer: true, transferGroup: g, category: income)
        // Sold: 28.000 back, uncategorised, so it reads as capital returned.
        _ = S.makeTx(
            ctx, account: acc, amount: -28_000, amountEur: -28_000, direction: .debit,
            bookedAt: day(2028, 6, 1), isTransfer: true, transferGroup: g)
        _ = makeValuation(ctx, account: acc, asOf: day(2028, 6, 2), marketValueEur: 0)
        try ctx.save()

        let m = try XCTUnwrap(try I.loadMetrics(for: [acc], in: ctx)[acc.id])
        XCTAssertEqual(m.valueEur, 0, "nothing left to hold")
        XCTAssertEqual(m.capitalInEur, 25_000)
        XCTAssertEqual(m.capitalReturnedEur, 28_000)
        XCTAssertEqual(m.distributionsEur, 3_200)
        XCTAssertEqual(m.totalReturnEur, 6_200, "3.000 on the sale + 3.200 of yield")
        XCTAssertEqual(m.totalReturnPct, Decimal(6_200) / Decimal(25_000))
    }

    // A fund platform's shape: one bank transfer arrives, then part of it is allocated to the
    // pension wrapper. Only the arrival has a bank row, so the split has to be recordable.
    func testInternalTransferMovesCostBasisBetweenTwoAccounts() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let funds = Account(
            group: invGroup, space: space, externalId: "funds",
            type: .broker, institution: "FundCo", name: "Funds", currency: "EUR",
            costBasisOpeningEur: 20_000, costBasisOpeningAt: day(2026, 1, 1))
        let pension = Account(
            group: invGroup, space: space, externalId: "pension",
            type: .broker, institution: "FundCo", name: "Pension", currency: "EUR",
            costBasisOpeningEur: 2_000, costBasisOpeningAt: day(2026, 1, 1))
        ctx.insert(funds); ctx.insert(pension)
        _ = makeValuation(ctx, account: funds, asOf: day(2026, 2, 1), marketValueEur: 20_500)
        _ = makeValuation(ctx, account: pension, asOf: day(2026, 2, 1), marketValueEur: 2_100)
        try ctx.save()

        try CoreLogic.Transfers.createInternalTransfer(
            from: funds, to: pension, amountEur: 1_500,
            bookedAt: day(2026, 3, 1), note: "2026 pension contribution", in: ctx)

        let metrics = try I.loadMetrics(for: [funds, pension], in: ctx)
        let f = try XCTUnwrap(metrics[funds.id])
        let p = try XCTUnwrap(metrics[pension.id])
        XCTAssertEqual(f.costBasisEur, 18_500, "20.000 − 1.500")
        XCTAssertEqual(p.costBasisEur, 3_500, "2.000 + 1.500")
        XCTAssertEqual(
            (f.costBasisEur ?? 0) + (p.costBasisEur ?? 0), 22_000,
            "nothing invented, nothing lost")
        XCTAssertEqual(f.valueEur, 19_000, "the money left the funds account")
        XCTAssertEqual(p.valueEur, 3_600)
    }

    func testLastInternalTransferOffersTheRecurringTopUp() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let funds = Account(
            group: invGroup, space: space, externalId: "funds",
            type: .broker, institution: "FundCo", name: "Funds", currency: "EUR")
        let pension = Account(
            group: invGroup, space: space, externalId: "pension",
            type: .broker, institution: "FundCo", name: "Pension", currency: "EUR")
        ctx.insert(funds); ctx.insert(pension)
        try ctx.save()

        XCTAssertNil(try CoreLogic.Transfers.lastInternalTransfer(into: pension, in: ctx))

        try CoreLogic.Transfers.createInternalTransfer(
            from: funds, to: pension, amountEur: 100, bookedAt: day(2026, 5, 20), in: ctx)
        try CoreLogic.Transfers.createInternalTransfer(
            from: funds, to: pension, amountEur: 100, bookedAt: day(2026, 6, 20), in: ctx)

        let s = try XCTUnwrap(try CoreLogic.Transfers.lastInternalTransfer(into: pension, in: ctx))
        XCTAssertEqual(s.amountEur, 100)
        XCTAssertEqual(s.sourceId, funds.id)
        XCTAssertEqual(s.lastBookedAt, day(2026, 6, 20), "the most recent one")

        // The suggestion must not fire on the account the money came FROM.
        XCTAssertNil(try CoreLogic.Transfers.lastInternalTransfer(into: funds, in: ctx))
    }

    func testInternalTransferRefusesAcrossSpaces() throws {
        let ctx = try S.makeContext()
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let a = Account(
            group: invGroup, space: S.makeSpace(ctx), externalId: "a",
            type: .broker, institution: "X", name: "A", currency: "EUR")
        let b = Account(
            group: invGroup, space: S.makeSpace(ctx), externalId: "b",
            type: .broker, institution: "X", name: "B", currency: "EUR")
        ctx.insert(a); ctx.insert(b)
        try ctx.save()

        XCTAssertThrowsError(
            try CoreLogic.Transfers.createInternalTransfer(
                from: a, to: b, amountEur: 100, in: ctx))
    }

    // MARK: - drift guards

    func testFundedButNeverValuedAccountIsWorthWhatWentIn() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "new",
            type: .broker, institution: "X", name: "New", currency: "EUR",
            costBasisOpeningEur: 0, costBasisOpeningAt: day(2026, 1, 1))
        ctx.insert(acc)
        let g = TransferGroup(pairedAt: .now); ctx.insert(g)
        _ = S.makeTx(
            ctx, account: acc, amount: 5_000, amountEur: 5_000, direction: .credit,
            bookedAt: day(2026, 3, 1), isTransfer: true, transferGroup: g)
        try ctx.save()

        // Otherwise net worth falls by 5.000 the moment the money leaves the bank account.
        let m = try XCTUnwrap(try I.loadMetrics(for: [acc], in: ctx)[acc.id])
        XCTAssertEqual(m.valueEur, 5_000)
        XCTAssertEqual(m.pnlEur, 0)
        XCTAssertNil(m.anchorValueEur, "nothing has actually been read")
        XCTAssertTrue(m.isStale, "a placeholder should ask to be replaced")
        XCTAssertEqual(try I.sumLatestValue(for: [acc], in: ctx), 5_000)
    }

    func testContributionsAfterTheReadingCountAsCashNotPositions() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR")
        ctx.insert(acc)
        _ = makeValuation(
            ctx, account: acc, asOf: day(2026, 1, 1), marketValueEur: 10_000, cashValueEur: 500)
        let g = TransferGroup(pairedAt: .now); ctx.insert(g)
        _ = S.makeTx(
            ctx, account: acc, amount: 1_000, amountEur: 1_000, direction: .credit,
            bookedAt: day(2026, 6, 1), isTransfer: true, transferGroup: g)
        try ctx.save()

        let m = try XCTUnwrap(try I.loadMetrics(for: [acc], in: ctx)[acc.id])
        XCTAssertEqual(m.valueEur, 11_000)
        XCTAssertEqual(m.latestCashEur, 1_500, "the new money hasn't been invested yet")
        XCTAssertEqual(m.latestPositionsEur, 9_500, "positions are unchanged by a deposit")
        XCTAssertEqual((m.latestCashEur ?? 0) + (m.latestPositionsEur ?? 0), m.valueEur)
    }

    // The summary card adds these up across accounts, so a nil on either side silently
    // dropped a whole account out of the breakdown while it still counted in the total.
    func testPositionsAreKnownEvenWhenCashIsNotReported() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR")
        ctx.insert(acc)
        // Crypto readings carry no cash figure at all.
        _ = makeValuation(ctx, account: acc, asOf: day(2026, 1, 1), marketValueEur: 3_447)
        try ctx.save()

        let m = try XCTUnwrap(try I.loadMetrics(for: [acc], in: ctx)[acc.id])
        XCTAssertNil(m.latestCashEur, "unknown, not zero")
        XCTAssertEqual(m.latestPositionsEur, 3_447, "all of it is positions")
        XCTAssertEqual((m.latestCashEur ?? 0) + (m.latestPositionsEur ?? 0), m.valueEur)
    }

    // Zero cash is a reading (everything invested), not a missing one: money arriving after it
    // waits as cash rather than counting as positions.
    func testZeroCashIsKnownSoLaterMoneyIsCash() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR")
        ctx.insert(acc)
        _ = try I.recordValuation(
            account: acc, marketValueEur: 2_000, cashValueEur: 0, asOf: day(2026, 1, 1), in: ctx)
        let g = TransferGroup(pairedAt: .now); ctx.insert(g)
        _ = S.makeTx(
            ctx, account: acc, amount: 300, amountEur: 300, direction: .credit,
            bookedAt: day(2026, 2, 1), isTransfer: true, transferGroup: g)
        try ctx.save()

        let m = try XCTUnwrap(try I.loadMetrics(for: [acc], in: ctx)[acc.id])
        XCTAssertEqual(m.latestCashEur, 300)
        XCTAssertEqual(m.latestPositionsEur, 2_000)
    }

    // A reading of 0 (an asset written off, an account emptied) is a reading like any other:
    // it replaces the last value rather than leaving it standing.
    func testZeroValuationIsAReading() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR",
            costBasisOpeningEur: 800, costBasisOpeningAt: day(2025, 1, 1))
        ctx.insert(acc)
        _ = makeValuation(ctx, account: acc, asOf: day(2026, 1, 1), marketValueEur: 900)
        let now = day(2026, 3, 1)
        _ = try I.recordValuation(account: acc, marketValueEur: 0, asOf: now, in: ctx)

        let m = try XCTUnwrap(try I.loadMetrics(for: [acc], in: ctx)[acc.id])
        XCTAssertEqual(m.latestAsOf, now)
        XCTAssertEqual(m.anchorValueEur, 0)
        XCTAssertEqual(m.valueEur, 0)
        XCTAssertEqual(m.pnlEur, -800)
    }

    func testOpeningDateIsPinnedToStartOfDaySoResavingCantMoveCostBasis() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR")
        ctx.insert(acc)
        _ = makeValuation(ctx, account: acc, asOf: day(2026, 1, 1), marketValueEur: 10_000)
        let g = TransferGroup(pairedAt: .now); ctx.insert(g)
        // Booked at midday on the same day the opening figure is dated.
        _ = S.makeTx(
            ctx, account: acc, amount: 400, amountEur: 400, direction: .credit,
            bookedAt: day(2026, 3, 1), isTransfer: true, transferGroup: g)
        try ctx.save()

        // Saved twice at different times of day — the picker hands back the current clock.
        try I.setCostBasisOpening(
            acc, amountEur: 9_000, at: day(2026, 3, 1).addingTimeInterval(-3 * 3600), in: ctx)
        let first = try XCTUnwrap(try I.loadMetrics(for: [acc], in: ctx)[acc.id]).costBasisEur
        try I.setCostBasisOpening(
            acc, amountEur: 9_000, at: day(2026, 3, 1).addingTimeInterval(6 * 3600), in: ctx)
        let second = try XCTUnwrap(try I.loadMetrics(for: [acc], in: ctx)[acc.id]).costBasisEur

        XCTAssertEqual(first, second, "the hour the form happened to be open must not matter")
        XCTAssertEqual(first, 9_400, "legs during that day count")
    }

    // An opening of 0 says the account held nothing before that date; it is not "no opening".
    func testZeroOpeningKeepsACostBasisOfTheTransfersAfterIt() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR")
        ctx.insert(acc)
        _ = makeValuation(ctx, account: acc, asOf: day(2026, 6, 1), marketValueEur: 1_100)
        let g = TransferGroup(pairedAt: .now); ctx.insert(g)
        _ = S.makeTx(
            ctx, account: acc, amount: 700, amountEur: 700, direction: .credit,
            bookedAt: day(2025, 12, 1), isTransfer: true, transferGroup: g)
        _ = S.makeTx(
            ctx, account: acc, amount: 400, amountEur: 400, direction: .credit,
            bookedAt: day(2026, 2, 1), isTransfer: true, transferGroup: g)
        _ = S.makeTx(
            ctx, account: acc, amount: 600, amountEur: 600, direction: .credit,
            bookedAt: day(2026, 4, 1), isTransfer: true, transferGroup: g)
        try ctx.save()

        try I.setCostBasisOpening(acc, amountEur: 0, at: day(2026, 1, 1), in: ctx)

        XCTAssertEqual(acc.costBasisOpeningEur, 0)
        let m = try XCTUnwrap(try I.loadMetrics(for: [acc], in: ctx)[acc.id])
        XCTAssertEqual(m.costBasisEur, 1_000, "the two transfers after the opening, not the one before")
        XCTAssertEqual(m.pnlEur, 100)
    }

    // The valuation screen saves the opening it loaded every time. Unless the figure or its
    // UTC day changed, that must not touch the record: no new clock to sync, and no moving a
    // cut-off that was stored at another time of that day.
    func testResavingAnUnchangedOpeningLeavesItAlone() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let storedAt = day(2026, 3, 1)
        let acc = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR",
            costBasisOpeningEur: 0, costBasisOpeningAt: storedAt)
        ctx.insert(acc)
        try ctx.save()
        let clock = Date(timeIntervalSince1970: 1_000)
        acc.updatedAt = clock
        try ctx.save()

        try I.setCostBasisOpening(acc, amountEur: 0, at: storedAt.addingTimeInterval(5 * 3600), in: ctx)

        XCTAssertEqual(acc.costBasisOpeningEur, 0)
        XCTAssertEqual(acc.costBasisOpeningAt, storedAt, "same UTC day: the stored instant stays")
        XCTAssertEqual(acc.updatedAt, clock, "nothing changed, so nothing to sync")

        try I.setCostBasisOpening(acc, amountEur: 0, at: day(2026, 3, 2), in: ctx)
        XCTAssertNotEqual(acc.costBasisOpeningAt, storedAt, "a new day is a change")
        XCTAssertNotEqual(acc.updatedAt, clock)
    }

    // What the valuation screen does with its date picker: the stored UTC day is shown as that
    // calendar day locally, and the local day picked is stored as that UTC day.
    func testOpeningDayPickedLocallyIsStoredAsThatUTCDayAndRoundTripsUnchanged() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR")
        ctx.insert(acc)
        try ctx.save()
        let madrid = TimeZone(identifier: "Europe/Madrid")!
        var madridCal = Calendar(identifier: .gregorian)
        madridCal.timeZone = madrid
        let pickedAt = madridCal.date(from: DateComponents(year: 2030, month: 3, day: 10, hour: 0, minute: 30))!

        try I.setCostBasisOpening(acc, amountEur: 0, at: FX.utcDay(ofLocal: pickedAt, in: madrid), in: ctx)
        XCTAssertEqual(acc.costBasisOpeningAt, FX.isoDayToDate("2030-03-10"), "the day picked, not the UTC day before")

        let clock = Date(timeIntervalSince1970: 1_000)
        acc.updatedAt = clock
        try ctx.save()
        for zone in [madrid, TimeZone(identifier: "America/Los_Angeles")!] {
            let shown = FX.localDay(ofUTC: try XCTUnwrap(acc.costBasisOpeningAt), in: zone)
            try I.setCostBasisOpening(acc, amountEur: 0, at: FX.utcDay(ofLocal: shown, in: zone), in: ctx)
        }
        XCTAssertEqual(acc.costBasisOpeningAt, FX.isoDayToDate("2030-03-10"))
        XCTAssertEqual(acc.updatedAt, clock, "loading and saving untouched writes nothing")
    }

    // The valuation screen sets the value source on every save; untouched, that writes nothing.
    func testResavingAnUnchangedLiveSourceLeavesTheAccountAlone() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR")
        ctx.insert(acc)
        let coin = CoreLogic.InvestmentRefresh.cryptoPrefix + "examplecoin"
        try I.setLiveSource(acc, source: coin, quantity: Decimal(string: "0.125"), in: ctx)
        let clock = Date(timeIntervalSince1970: 1_000)
        acc.updatedAt = clock
        try ctx.save()

        try I.setLiveSource(acc, source: " \(coin) ", quantity: Decimal(string: "0.125"), in: ctx)
        XCTAssertEqual(acc.updatedAt, clock, "nothing changed, so nothing to sync")

        try I.setLiveSource(acc, source: coin, quantity: Decimal(string: "0.25"), in: ctx)
        XCTAssertEqual(acc.assetQuantity, Decimal(string: "0.25"))
        XCTAssertNotEqual(acc.updatedAt, clock)

        acc.updatedAt = clock
        try ctx.save()
        try I.setLiveSource(acc, source: nil, quantity: nil, in: ctx)
        XCTAssertNil(acc.liveValueSource)
        XCTAssertNil(acc.assetQuantity)
        XCTAssertNotEqual(acc.updatedAt, clock)
        acc.updatedAt = clock
        try ctx.save()
        try I.setLiveSource(acc, source: nil, quantity: Decimal(string: "3"), in: ctx)
        XCTAssertNil(acc.assetQuantity, "no source, no quantity")
        XCTAssertEqual(acc.updatedAt, clock)
    }

    func testInflowTaggedAsIncomeIsStillCapital() throws {
        let ctx = try S.makeContext()
        let (acc, income) = try makeYieldingAsset(ctx)
        let g = TransferGroup(pairedAt: .now); ctx.insert(g)
        // A reinvested dividend arrives rather than being paid out.
        _ = S.makeTx(
            ctx, account: acc, amount: 500, amountEur: 500, direction: .credit,
            bookedAt: day(2026, 4, 1), isTransfer: true, transferGroup: g, category: income)
        try ctx.save()

        let m = try XCTUnwrap(try I.loadMetrics(for: [acc], in: ctx)[acc.id])
        XCTAssertEqual(m.distributionsEur, 0, "nothing was paid out")
        XCTAssertEqual(m.capitalInEur, 25_500)
        XCTAssertEqual(m.valueEur, 25_500)
        XCTAssertEqual(m.totalReturnEur, 0, "arriving money is not a gain")
    }

    func testMetricsDoNotDependOnValuationOrdering() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR")
        ctx.insert(acc)
        let old = makeValuation(ctx, account: acc, asOf: day(2026, 1, 1), marketValueEur: 1_000)
        let new = makeValuation(ctx, account: acc, asOf: day(2026, 6, 1), marketValueEur: 1_500)
        try ctx.save()

        let bases = [I.AccountBasis(accountId: acc.id)]
        let forwards = I.computeAccountMetrics(bases: bases, valuations: [old, new], legs: [])
        let backwards = I.computeAccountMetrics(bases: bases, valuations: [new, old], legs: [])
        XCTAssertEqual(forwards[acc.id]?.valueEur, 1_500)
        XCTAssertEqual(forwards[acc.id]?.valueEur, backwards[acc.id]?.valueEur)
    }

    // The chart and the account rows are computed by two separate functions; if they ever
    // disagree, one of them is lying to the user.
    func testChartsLastPointAgreesWithTheHeadlineFigures() throws {
        let ctx = try S.makeContext()
        let (villa, income) = try makeYieldingAsset(ctx)
        let space = try XCTUnwrap(villa.space)
        let invGroup = try XCTUnwrap(villa.group)
        let broker = Account(
            group: invGroup, space: space, externalId: "broker",
            type: .broker, institution: "T", name: "Broker", currency: "EUR",
            costBasisOpeningEur: 5_000, costBasisOpeningAt: day(2026, 1, 1))
        ctx.insert(broker)
        _ = makeValuation(ctx, account: broker, asOf: day(2026, 1, 1), marketValueEur: 5_000)
        _ = makeValuation(ctx, account: broker, asOf: day(2026, 5, 1), marketValueEur: 6_000)
        let g = TransferGroup(pairedAt: .now); ctx.insert(g)
        _ = S.makeTx(
            ctx, account: broker, amount: 800, amountEur: 800, direction: .credit,
            bookedAt: day(2026, 6, 1), isTransfer: true, transferGroup: g)
        _ = S.makeTx(
            ctx, account: villa, amount: -250, amountEur: -250, direction: .debit,
            bookedAt: day(2026, 6, 15), isTransfer: true, transferGroup: g, category: income)
        try ctx.save()

        let accounts = [villa, broker]
        let ids = accounts.map(\.id)
        let bases = accounts.map(I.basis(for:))
        let valuations = try I.listValuations(for: ids, in: ctx)
        let legs = try I.listContributionLegs(for: ids, in: ctx)
        let metrics = I.computeAccountMetrics(bases: bases, valuations: valuations, legs: legs)
        let series = I.computePortfolioSeries(bases: bases, valuations: valuations, legs: legs)

        let headlineValue = metrics.values.reduce(Decimal(0)) { $0 + ($1.valueEur ?? 0) }
        let headlineCost = metrics.values.reduce(Decimal(0)) { $0 + ($1.costBasisEur ?? 0) }
        let last = try XCTUnwrap(series.last)
        XCTAssertEqual(last.marketValueEur, headlineValue)
        XCTAssertEqual(last.costBasisEur, headlineCost)
        XCTAssertEqual(headlineValue, 31_800, "25.000 Villa + 6.000 + 800 paid in")
        XCTAssertEqual(headlineCost, 30_800, "25.000 + 5.000 + 800; the payout is not a sale")
    }

    func testCostBasisIsNilWithoutAnOpeningFigure() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR"
        )
        ctx.insert(acc)
        _ = makeValuation(ctx, account: acc, asOf: day(2026, 1, 1), marketValueEur: 1000)
        try ctx.save()

        // Better no P&L than a P&L invented from a market value pretending to be cost.
        let m = try XCTUnwrap(try I.loadMetrics(for: [acc], in: ctx)[acc.id])
        XCTAssertEqual(m.valueEur, 1000)
        XCTAssertNil(m.costBasisEur)
        XCTAssertNil(m.pnlEur)
    }

    func testComputeAccountMetricsBaselineLatestAndPnl() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR"
        )
        acc.costBasisOpeningEur = 1000
        acc.costBasisOpeningAt = day(2026, 1, 1)
        ctx.insert(acc)
        let v1 = makeValuation(ctx, account: acc, asOf: day(2026, 1, 1), marketValueEur: 1000)
        let v2 = makeValuation(ctx, account: acc, asOf: day(2026, 6, 1), marketValueEur: 1500, cashValueEur: 300)
        let g = TransferGroup(pairedAt: .now); ctx.insert(g)
        // Deposit AFTER the opening figure → added to cost basis
        let deposit = S.makeTx(
            ctx, account: acc, amount: 200, amountEur: 200, direction: .credit,
            bookedAt: day(2026, 3, 1), isTransfer: true, transferGroup: g
        )
        try ctx.save()
        _ = v1; _ = v2; _ = deposit

        let m = try XCTUnwrap(try I.loadMetrics(for: [acc], in: ctx)[acc.id])
        XCTAssertEqual(m.anchorValueEur, 1500)
        XCTAssertEqual(m.valueEur, 1500, "deposit predates the newest snapshot")
        XCTAssertEqual(m.latestCashEur, 300)
        XCTAssertEqual(m.latestPositionsEur, 1200, "value - cash")
        XCTAssertEqual(m.contributionsSinceValueEur, 0)
        XCTAssertEqual(m.costBasisEur, 1200, "opening + contributions")
        XCTAssertEqual(m.pnlEur, 300, "value - costBasis")
        XCTAssertEqual(m.pnlPct, Decimal(300) / Decimal(1200))
    }

    func testComputeAccountMetricsStrictGreaterThanAnchor() throws {
        // A leg booked at the same instant as the anchor is already inside it.
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR"
        )
        let openingAt = day(2026, 1, 1)
        acc.costBasisOpeningEur = 1000
        acc.costBasisOpeningAt = openingAt
        ctx.insert(acc)
        let latestAt = day(2026, 6, 1)
        _ = makeValuation(ctx, account: acc, asOf: openingAt, marketValueEur: 1000)
        _ = makeValuation(ctx, account: acc, asOf: latestAt, marketValueEur: 1100)
        let g = TransferGroup(pairedAt: .now); ctx.insert(g)
        _ = S.makeTx(
            ctx, account: acc, amount: 500, amountEur: 500, direction: .credit,
            bookedAt: openingAt, isTransfer: true, transferGroup: g
        )
        _ = S.makeTx(
            ctx, account: acc, amount: 300, amountEur: 300, direction: .credit,
            bookedAt: latestAt, isTransfer: true, transferGroup: g
        )
        try ctx.save()

        let m = try XCTUnwrap(try I.loadMetrics(for: [acc], in: ctx)[acc.id])
        XCTAssertEqual(m.contributionsSinceValueEur, 0, "Same-instant leg must be excluded")
        XCTAssertEqual(m.valueEur, 1100)
        XCTAssertEqual(m.costBasisEur, 1300, "opening + the June leg only")
    }

    func testComputeAccountMetricsZeroCostBasisGivesNilPct() {
        let id = UUID()
        let m = I.computeAccountMetrics(
            bases: [.init(accountId: id, costBasisOpeningEur: 0)],
            valuations: [],
            legs: []
        )
        XCTAssertNil(m[id]?.pnlPct)
    }

    // MARK: - computePortfolioSeries (pure)

    func testComputePortfolioSeriesEmptyValuationsReturnsEmpty() {
        let series = I.computePortfolioSeries(
            bases: [.init(accountId: UUID())], valuations: [], legs: []
        )
        XCTAssertEqual(series, [])
    }

    // The series is swept in one pass; this is the plain reading of the rules, day by day.
    private func seriesDayByDay(
        bases: [I.AccountBasis], valuations: [PortfolioValuation], legs: [I.ContributionLeg]
    ) -> [I.PortfolioSeriesPoint] {
        let first = valuations.map(\.asOf).min()!
        let days = Set(valuations.map { FX.startOfUTCDay($0.asOf) }
            + legs.filter { $0.bookedAt > first }.map { FX.startOfUTCDay($0.bookedAt) })
        return days.sorted().map { d in
            let end = d.addingTimeInterval(86_400)
            var market: Decimal = 0, cash: Decimal = 0, cost: Decimal = 0
            for b in bases {
                guard let v = valuations.filter({ $0.account?.id == b.accountId && $0.asOf < end })
                    .max(by: { $0.asOf < $1.asOf }) else { continue }
                let paid = legs.filter { $0.accountId == b.accountId && !$0.isPayout && $0.bookedAt < end }
                let live = b.isLiveValued && FX.startOfUTCDay(v.asOf) == d
                market += v.marketValueEur
                    + (live ? 0 : paid.filter { $0.bookedAt > v.asOf }.reduce(0) { $0 + $1.netEur })
                cash += v.cashValueEur ?? 0
                if let opening = b.costBasisOpeningEur {
                    cost += opening + paid.filter { $0.bookedAt > b.costBasisOpeningAt ?? .distantPast }
                        .reduce(0) { $0 + $1.netEur }
                }
            }
            return .init(date: d, marketValueEur: market, costBasisEur: cost, cashEur: cash,
                         positionsEur: max(0, market - cash))
        }
    }

    func testComputePortfolioSeriesMatchesTheRulesReadDayByDay() throws {
        struct Seeded: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return state ^ (state >> 33)
            }
        }
        for seed in 1...20 as ClosedRange<UInt64> {
            var rng = Seeded(state: seed)
            let ctx = try S.makeContext()
            let group = makeGroup(ctx, name: "Invest", kind: .investment)
            let space = S.makeSpace(ctx)
            // Six-hour steps, so instants tie and fall on midnight.
            func instant() -> Date { day(2026, 1, 1).addingTimeInterval(Double(Int.random(in: 0..<240, using: &rng)) * 21_600) }
            var bases: [I.AccountBasis] = [], legs: [I.ContributionLeg] = [], valuations: [PortfolioValuation] = []
            for n in 0..<4 {
                let acc = Account(group: group, space: space, externalId: "a\(n)", type: .broker,
                                  institution: "T", name: "T\(n)", currency: "EUR")
                ctx.insert(acc)
                bases.append(.init(accountId: acc.id, costBasisOpeningEur: n == 0 ? nil : 100,
                                   costBasisOpeningAt: n > 1 ? instant() : nil, isLiveValued: n % 2 == 1))
                // The last account is funded but never valued.
                for at in Set((0..<(n == 3 ? 0 : 12)).map { _ in instant() }) {
                    valuations.append(makeValuation(
                        ctx, account: acc, asOf: at, marketValueEur: Decimal(Int.random(in: 0...900, using: &rng)),
                        cashValueEur: Bool.random(using: &rng) ? 50 : nil))
                }
                for _ in 0..<15 {
                    legs.append(.init(accountId: acc.id, bookedAt: instant(),
                                      netEur: Decimal(Int.random(in: -90...90, using: &rng)),
                                      isDistribution: Bool.random(using: &rng)))
                }
            }
            XCTAssertEqual(
                I.computePortfolioSeries(bases: bases, valuations: valuations, legs: legs),
                seriesDayByDay(bases: bases, valuations: valuations, legs: legs), "seed \(seed)")
        }
    }

    func testComputePortfolioSeriesCarriesForwardLatestValuation() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let a = Account(
            group: invGroup, space: space, externalId: "a",
            type: .broker, institution: "T1", name: "T1", currency: "EUR"
        )
        let b = Account(
            group: invGroup, space: space, externalId: "b",
            type: .broker, institution: "T2", name: "T2", currency: "EUR"
        )
        ctx.insert(a); ctx.insert(b)
        _ = makeValuation(ctx, account: a, asOf: day(2026, 1, 1), marketValueEur: 1000)
        _ = makeValuation(ctx, account: a, asOf: day(2026, 3, 1), marketValueEur: 1100)
        _ = makeValuation(ctx, account: b, asOf: day(2026, 2, 1), marketValueEur: 500)
        try ctx.save()

        let valuations = try I.listValuations(for: [a.id, b.id], in: ctx)
        let series = I.computePortfolioSeries(
            bases: [.init(accountId: a.id), .init(accountId: b.id)],
            valuations: valuations,
            legs: []
        )
        XCTAssertEqual(series.count, 3, "One point per distinct date")
        // 2026-01-01: only A baseline (1000), B not yet started
        XCTAssertEqual(series[0].marketValueEur, 1000)
        // 2026-02-01: A still 1000 (carry-forward), B's first valuation 500 → 1500
        XCTAssertEqual(series[1].marketValueEur, 1500)
        // 2026-03-01: A bumped to 1100, B carried 500 → 1600
        XCTAssertEqual(series[2].marketValueEur, 1600)
    }

    func testComputePortfolioSeriesContributionsAccumulateInCostBasis() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR"
        )
        ctx.insert(acc)
        _ = makeValuation(ctx, account: acc, asOf: day(2026, 1, 1), marketValueEur: 1000)
        _ = makeValuation(ctx, account: acc, asOf: day(2026, 4, 1), marketValueEur: 1500)
        let g = TransferGroup(pairedAt: .now); ctx.insert(g)
        _ = S.makeTx(
            ctx, account: acc, amount: 200, amountEur: 200, direction: .credit,
            bookedAt: day(2026, 2, 1), isTransfer: true, transferGroup: g
        )
        try ctx.save()

        let valuations = try I.listValuations(for: [acc.id], in: ctx)
        let legs = try I.listContributionLegs(for: [acc.id], in: ctx)
        let series = I.computePortfolioSeries(
            bases: [.init(
                accountId: acc.id, costBasisOpeningEur: 1000, costBasisOpeningAt: day(2026, 1, 1)
            )],
            valuations: valuations,
            legs: legs
        )
        // Two valuation dates plus the deposit day, which now gets its own point.
        XCTAssertEqual(series.count, 3)
        XCTAssertEqual(series[0].costBasisEur, 1000, "opening, no legs yet")
        XCTAssertEqual(series[1].costBasisEur, 1200, "deposit day: 1000 + 200")
        XCTAssertEqual(series[1].marketValueEur, 1200, "value steps up with the deposit")
        XCTAssertEqual(series[2].costBasisEur, 1200)
        XCTAssertEqual(series[2].marketValueEur, 1500, "April snapshot supersedes")
    }

    func testComputePortfolioSeriesPositionsClampsToZero() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "x",
            type: .broker, institution: "T", name: "T", currency: "EUR"
        )
        ctx.insert(acc)
        // Cash exceeds market value (e.g. valuation reporting glitch) → positions clamps to 0
        _ = makeValuation(
            ctx, account: acc, asOf: day(2026, 1, 1),
            marketValueEur: 500, cashValueEur: 800
        )
        try ctx.save()

        let valuations = try I.listValuations(for: [acc.id], in: ctx)
        let series = I.computePortfolioSeries(
            bases: [.init(accountId: acc.id)],
            valuations: valuations,
            legs: []
        )
        XCTAssertEqual(series.first?.positionsEur, 0)
    }

    // MARK: - periodStartDate

    func testPeriodStartDateAllIsNil() {
        XCTAssertNil(I.periodStartDate(.all))
    }

    func testPeriodStartDateYtdIsJanFirst() {
        let now = day(2026, 7, 15)
        let start = I.periodStartDate(.ytd, now: now)
        XCTAssertEqual(start, day(2026, 1, 1).addingTimeInterval(-12 * 3600), "Jan 1 00:00 UTC")
        // The helper day() embeds hour: 12, so subtract 12h to get midnight. Simpler check:
        var cal = Calendar(identifier: .iso8601)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let comps = cal.dateComponents([.year, .month, .day, .hour], from: start!)
        XCTAssertEqual(comps.year, 2026)
        XCTAssertEqual(comps.month, 1)
        XCTAssertEqual(comps.day, 1)
        XCTAssertEqual(comps.hour, 0)
    }

    func testPeriodStartDateOneYearAndThreeYears() {
        let now = day(2026, 5, 17)
        let oneY = I.periodStartDate(.oneYear, now: now)!
        let threeY = I.periodStartDate(.threeYears, now: now)!
        var cal = Calendar(identifier: .iso8601)
        cal.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertEqual(cal.component(.year, from: oneY), 2025)
        XCTAssertEqual(cal.component(.year, from: threeY), 2023)
    }

    func testRecordValuationInsertsThenOverwritesSameDay() throws {
        let ctx = try TransferTestSupport.makeContext()
        let space = TransferTestSupport.makeSpace(ctx)
        let acct = try CoreLogic.Accounts.createManual(
            name: "Broker", institution: "Trading212", currency: "EUR", space: space, in: ctx)

        let day = Date(timeIntervalSince1970: 1_770_000_000)
        try CoreLogic.Investments.recordValuation(
            account: acct, marketValueEur: 100, cashValueEur: 10, asOf: day, in: ctx)
        var all = try ctx.fetch(FetchDescriptor<PortfolioValuation>())
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all[0].marketValueEur, 100)

        // Same UTC day ⇒ correction, not a second point on the chart.
        try CoreLogic.Investments.recordValuation(
            account: acct, marketValueEur: 250, cashValueEur: nil,
            asOf: day.addingTimeInterval(3_600), in: ctx)
        all = try ctx.fetch(FetchDescriptor<PortfolioValuation>())
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all[0].marketValueEur, 250)
        XCTAssertNil(all[0].cashValueEur)

        // A different day is a new snapshot.
        try CoreLogic.Investments.recordValuation(
            account: acct, marketValueEur: 300, asOf: day.addingTimeInterval(86_400 * 2), in: ctx)
        all = try ctx.fetch(FetchDescriptor<PortfolioValuation>())
        XCTAssertEqual(all.count, 2)
    }

    // The Accounts tab showed an investment account's cash ledger while the Investments tab
    // showed its valuation. Both now read the valuation.
    func testDisplayBalanceUsesValuationForInvestmentAccounts() throws {
        let ctx = try S.makeContext()
        let invest = makeGroup(ctx, name: "Investments", kind: .investment)
        let cashGroup = makeGroup(ctx, name: "Cash", kind: .cash)
        let broker = S.makeAccount(ctx, name: "Broker")
        broker.group = invest
        let bank = S.makeAccount(ctx, name: "Bank")
        bank.group = cashGroup
        let unvalued = S.makeAccount(ctx, name: "New broker")
        unvalued.group = invest
        _ = S.makeTx(ctx, account: broker, amount: 500, amountEur: 500, direction: .credit)
        _ = S.makeTx(ctx, account: bank, amount: 80, amountEur: 80, direction: .credit)
        _ = S.makeTx(ctx, account: unvalued, amount: 40, amountEur: 40, direction: .credit,
                     bookedAt: day(2026, 1, 1))
        _ = makeValuation(ctx, account: broker, asOf: .now, marketValueEur: 900)
        try ctx.save()

        let shown = try CoreLogic.Accounts.displayBalancesEur([broker, bank, unvalued], in: ctx)
        XCTAssertEqual(shown[broker.id], 900)
        XCTAssertEqual(shown[bank.id], 80)
        XCTAssertEqual(shown[unvalued.id], 40, "no valuation yet: fall back to the ledger")
    }

    // A failed live refresh leaves yesterday's reading; a deposit since must still count or
    // it shows as a loss of exactly the deposit.
    func testStaleLiveReadingStillAddsLaterDeposits() throws {
        let ctx = try S.makeContext()
        let acc = Account(externalId: "x", type: .broker, institution: "T", name: "T", currency: "EUR",
                          costBasisOpeningEur: 2000, costBasisOpeningAt: day(2026, 1, 1),
                          liveValueSource: "t212")
        ctx.insert(acc)
        let reading = makeValuation(ctx, account: acc, asOf: day(2026, 6, 1), marketValueEur: 2000)
        let leg = I.ContributionLeg(accountId: acc.id, bookedAt: day(2026, 6, 1).addingTimeInterval(3600), netEur: 500)
        let basis = I.basis(for: acc)

        let stale = try XCTUnwrap(I.computeAccountMetrics(
            bases: [basis], valuations: [reading], legs: [leg], now: day(2026, 6, 2))[acc.id])
        XCTAssertEqual(stale.valueEur, 2500)
        XCTAssertEqual(stale.pnlEur, 0)

        let fresh = try XCTUnwrap(I.computeAccountMetrics(
            bases: [basis], valuations: [reading], legs: [leg], now: day(2026, 6, 1).addingTimeInterval(7200))[acc.id])
        XCTAssertEqual(fresh.valueEur, 2000)
    }

    // MARK: - Period returns

    private func periodFixture(_ ctx: ModelContext) throws -> (Account, [I.ContributionLeg], [PortfolioValuation]) {
        let space = S.makeSpace(ctx)
        let invGroup = makeGroup(ctx, name: "Invest", kind: .investment)
        let acc = Account(
            group: invGroup, space: space, externalId: "p",
            type: .broker, institution: "T", name: "T", currency: "EUR")
        ctx.insert(acc)
        let vals = [
            makeValuation(ctx, account: acc, asOf: day(2025, 1, 10), marketValueEur: 900),
            makeValuation(ctx, account: acc, asOf: day(2025, 12, 15), marketValueEur: 1000),
            makeValuation(ctx, account: acc, asOf: day(2026, 6, 1), marketValueEur: 1700),
        ]
        try ctx.save()
        let legs = [I.ContributionLeg(accountId: acc.id, bookedAt: day(2026, 4, 1), netEur: 500)]
        return (acc, legs, vals)
    }

    private func periodReturn(
        _ acc: Account, _ legs: [I.ContributionLeg], _ vals: [PortfolioValuation], _ period: I.Period
    ) throws -> I.PeriodReturn {
        let now = day(2026, 6, 10)
        let basis = I.AccountBasis(accountId: acc.id)
        let metrics = I.computeAccountMetrics(bases: [basis], valuations: vals, legs: legs, now: now)
        let start = try XCTUnwrap(I.periodStartDate(period, now: now))
        return try XCTUnwrap(I.computePeriodReturns(
            bases: [basis], valuations: vals, legs: legs, metrics: metrics, periodStart: start)[acc.id])
    }

    func testYearToDateMeasuresFromTheLastReadingBeforeJanuary() throws {
        let ctx = try S.makeContext()
        let (acc, legs, vals) = try periodFixture(ctx)
        let r = try periodReturn(acc, legs, vals, .ytd)
        XCTAssertEqual(r.startValueEur, 1000)
        XCTAssertEqual(r.netContributionsEur, 500)
        XCTAssertEqual(r.gainEur, 200, "1700 now − 1000 at the start − 500 paid in")
        XCTAssertEqual(r.gainPct, Decimal(200) / Decimal(1250))
        XCTAssertEqual(r.from, I.periodStartDate(.ytd, now: day(2026, 6, 10)))
    }

    func testPeriodsDifferWhenHistoryReachesBackFarEnough() throws {
        let ctx = try S.makeContext()
        let (acc, legs, vals) = try periodFixture(ctx)
        let ytd = try periodReturn(acc, legs, vals, .ytd)
        let year = try periodReturn(acc, legs, vals, .oneYear)
        XCTAssertEqual(year.startValueEur, 900)
        XCTAssertEqual(year.gainEur, 300)
        XCTAssertNotEqual(ytd.gainEur, year.gainEur)
    }

    func testPeriodBeforeHistoryIsClampedToTheFirstReading() throws {
        let ctx = try S.makeContext()
        let (acc, legs, vals) = try periodFixture(ctx)
        let r = try periodReturn(acc, legs, vals, .threeYears)
        var cal = Calendar(identifier: .iso8601)
        cal.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertEqual(r.from, cal.startOfDay(for: day(2025, 1, 10)))
        XCTAssertEqual(r.gainEur, 300)
    }

    func testPayoutInThePeriodCountsAsGain() throws {
        let ctx = try S.makeContext()
        let (acc, legs, vals) = try periodFixture(ctx)
        let payout = I.ContributionLeg(
            accountId: acc.id, bookedAt: day(2026, 5, 1), netEur: -50, isDistribution: true)
        let r = try periodReturn(acc, legs + [payout], vals, .ytd)
        XCTAssertEqual(r.gainEur, 250)
    }

    // MARK: - Annual return

    private func investmentAccount(_ ctx: ModelContext, _ name: String) -> Account {
        let acc = Account(
            group: makeGroup(ctx, name: "Invest", kind: .investment), space: S.makeSpace(ctx),
            externalId: name, type: .broker, institution: name, name: name, currency: "EUR")
        ctx.insert(acc)
        return acc
    }

    private func annual(
        _ accounts: [Account], _ vals: [PortfolioValuation], _ legs: [I.ContributionLeg] = [], now: Date
    ) -> I.AnnualReturn? {
        annual(accounts.map { I.AccountBasis(accountId: $0.id) }, vals, legs, now: now)
    }

    private func annual(
        _ bases: [I.AccountBasis], _ vals: [PortfolioValuation], _ legs: [I.ContributionLeg] = [], now: Date
    ) -> I.AnnualReturn? {
        let metrics = I.computeAccountMetrics(bases: bases, valuations: vals, legs: legs, now: now)
        return I.annualReturn(bases: bases, valuations: vals, legs: legs, metrics: metrics, now: now)
    }

    private func rate(_ r: I.AnnualReturn?) throws -> Double {
        NSDecimalNumber(decimal: try XCTUnwrap(r).ratePerYear).doubleValue
    }

    func testAnnualReturnOfOneYearAtTenPercent() throws {
        let ctx = try S.makeContext()
        let acc = investmentAccount(ctx, "a")
        let vals = [
            makeValuation(ctx, account: acc, asOf: day(2025, 1, 1), marketValueEur: 1000),
            makeValuation(ctx, account: acc, asOf: day(2026, 1, 1), marketValueEur: 1100),
        ]
        let r = annual([acc], vals, now: day(2026, 1, 1))
        XCTAssertEqual(try rate(r), 0.10, accuracy: 1e-6)
        XCTAssertEqual(r?.since, day(2025, 1, 1))
    }

    func testADepositOnlyEarnsFromTheDayItLands() throws {
        let ctx = try S.makeContext()
        let acc = investmentAccount(ctx, "a")
        // 1000 grows 10% to 1100, 1000 more arrives, 2100 grows 10% to 2310. Profit over cost
        // reads 310 / 2000 = 15.5%, but no euro ever earned more than 10% a year.
        let vals = [
            makeValuation(ctx, account: acc, asOf: day(2025, 1, 1), marketValueEur: 1000),
            makeValuation(ctx, account: acc, asOf: day(2027, 1, 1), marketValueEur: 2310),
        ]
        let deposit = I.ContributionLeg(accountId: acc.id, bookedAt: day(2026, 1, 1), netEur: 1000)
        XCTAssertEqual(try rate(annual([acc], vals, [deposit], now: day(2027, 1, 1))), 0.10, accuracy: 1e-6)
    }

    func testPayoutsCountAsMoneyHandedBack() throws {
        let ctx = try S.makeContext()
        let acc = investmentAccount(ctx, "a")
        let vals = [
            makeValuation(ctx, account: acc, asOf: day(2025, 1, 1), marketValueEur: 1000),
            makeValuation(ctx, account: acc, asOf: day(2026, 1, 1), marketValueEur: 1000),
        ]
        let payout = I.ContributionLeg(
            accountId: acc.id, bookedAt: day(2026, 1, 1), netEur: -100, isDistribution: true)
        XCTAssertEqual(try rate(annual([acc], vals, [payout], now: day(2026, 1, 1))), 0.10, accuracy: 1e-6)
    }

    func testALossIsANegativeRate() throws {
        let ctx = try S.makeContext()
        let acc = investmentAccount(ctx, "a")
        let vals = [
            makeValuation(ctx, account: acc, asOf: day(2025, 1, 1), marketValueEur: 1000),
            makeValuation(ctx, account: acc, asOf: day(2026, 1, 1), marketValueEur: 900),
        ]
        XCTAssertEqual(try rate(annual([acc], vals, now: day(2026, 1, 1))), -0.10, accuracy: 1e-6)
    }

    func testUnderAYearOfHistoryHasNoAnnualReturn() throws {
        let ctx = try S.makeContext()
        let acc = investmentAccount(ctx, "a")
        let vals = [
            makeValuation(ctx, account: acc, asOf: day(2025, 1, 1), marketValueEur: 1000),
            makeValuation(ctx, account: acc, asOf: day(2025, 7, 1), marketValueEur: 1200),
        ]
        XCTAssertNil(annual([acc], vals, now: day(2025, 7, 1)))
    }

    func testReadingsBeforeTheCostBasisOpeningAreSkipped() throws {
        let ctx = try S.makeContext()
        let acc = investmentAccount(ctx, "a")
        // The 2024 reading predates the opening, so transfers between it and the opening may be
        // missing; measured from it, 500 → 1100 would read as a 48% year.
        let vals = [
            makeValuation(ctx, account: acc, asOf: day(2024, 1, 1), marketValueEur: 500),
            makeValuation(ctx, account: acc, asOf: day(2025, 1, 1), marketValueEur: 1000),
            makeValuation(ctx, account: acc, asOf: day(2026, 1, 1), marketValueEur: 1100),
        ]
        let basis = I.AccountBasis(accountId: acc.id, costBasisOpeningEur: 1000, costBasisOpeningAt: day(2025, 1, 1))
        let r = annual([basis], vals, now: day(2026, 1, 1))
        XCTAssertEqual(try rate(r), 0.10, accuracy: 1e-6)
        XCTAssertEqual(r?.since, day(2025, 1, 1))
    }

    func testPortfolioRateCombinesAccountsThatStartedAtDifferentTimes() throws {
        let ctx = try S.makeContext()
        let a = investmentAccount(ctx, "a")
        let b = investmentAccount(ctx, "b")
        let vals = [
            makeValuation(ctx, account: a, asOf: day(2025, 1, 1), marketValueEur: 1000),
            makeValuation(ctx, account: a, asOf: day(2027, 1, 1), marketValueEur: 1210),
            makeValuation(ctx, account: b, asOf: day(2026, 1, 1), marketValueEur: 500),
            makeValuation(ctx, account: b, asOf: day(2027, 1, 1), marketValueEur: 550),
        ]
        let r = annual([a, b], vals, now: day(2027, 1, 1))
        XCTAssertEqual(try rate(r), 0.10, accuracy: 1e-6)
        XCTAssertEqual(r?.since, day(2025, 1, 1))
    }
}

