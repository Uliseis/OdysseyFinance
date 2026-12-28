import XCTest
import SwiftData
@testable import CoreLogic
@testable import CoreModel

@MainActor
final class DashboardSummaryTests: XCTestCase {
    typealias S = TransferTestSupport
    private let now = Date(timeIntervalSince1970: 1_781_524_800) // 2026-06-15 12:00 UTC

    func testSummaryScopesToSpace_andSplitsCashLiabilitiesInvestments() throws {
        let ctx = try S.makeContext()
        let home = S.makeSpace(ctx)
        let other = AccountSpace(name: "Other", isDefault: false)
        ctx.insert(other)
        let cash = AccountGroup(name: "Cash", kind: .cash, sortOrder: 1)
        let cards = AccountGroup(name: "Cards", kind: .credit, sortOrder: 2)
        let invest = AccountGroup(name: "Invest", kind: .investment, sortOrder: 3)
        [cash, cards, invest].forEach(ctx.insert)

        let checking = S.makeAccount(ctx, name: "Checking", space: home)
        checking.group = cash; checking.manualOpeningBalance = 1000
        let spaceless = S.makeAccount(ctx, name: "Spaceless")
        spaceless.group = cash; spaceless.manualOpeningBalance = 50
        let card = S.makeAccount(ctx, name: "Card", space: home)
        card.group = cards; card.manualOpeningBalance = -200
        let broker = S.makeAccount(ctx, name: "Broker", space: home, excluded: true)
        broker.group = invest
        ctx.insert(PortfolioValuation(account: broker, asOf: now, marketValueEur: 700))
        let elsewhere = S.makeAccount(ctx, name: "Elsewhere", space: other)
        elsewhere.manualOpeningBalance = 9999
        let roommate = S.makeAccount(ctx, name: "Roommate", space: home, excluded: true)
        roommate.manualOpeningBalance = 300
        _ = S.makeTx(ctx, account: checking, amount: -40, direction: .debit, bookedAt: now)
        try ctx.save()

        let s = try XCTUnwrap(CoreLogic.Dashboard.summary(
            spaceId: home.id, defaultSpaceId: home.id, months: 2, now: now, cycle: .init(), in: ctx))
        XCTAssertEqual(s.cashTotal, 1010, "checking 1000 − 40 plus the space-less account; excluded and other-space accounts left out")
        XCTAssertEqual(s.liabilities, -200)
        XCTAssertEqual(s.investmentValue, 700, "investment value ignores `excluded`")
        XCTAssertEqual(s.totalNetWorth, 1510)
        XCTAssertEqual(s.groups.map(\.name), ["Cash", "Cards"])
        XCTAssertEqual(s.flow.last?.expense, 40)

        XCTAssertNil(try CoreLogic.Dashboard.summary(
            spaceId: other.id, defaultSpaceId: home.id, months: 1, now: now, cycle: .init(),
            in: try S.makeContext()), "no accounts ⇒ nil")
    }

    func testNetWorthHistory_walksBalancesBackAndEndsAtTodaysNetWorth() throws {
        let ctx = try S.makeContext()
        let home = S.makeSpace(ctx)
        let cash = AccountGroup(name: "Cash", kind: .cash, sortOrder: 1)
        let invest = AccountGroup(name: "Invest", kind: .investment, sortOrder: 2)
        [cash, invest].forEach(ctx.insert)
        let checking = S.makeAccount(ctx, name: "Checking", space: home)
        checking.group = cash; checking.manualOpeningBalance = 1100
        let hidden = S.makeAccount(ctx, name: "Hidden", space: home, excluded: true)
        let broker = S.makeAccount(ctx, name: "Broker", space: home, excluded: true)
        broker.group = invest
        func ago(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }
        ctx.insert(PortfolioValuation(account: broker, asOf: ago(30), marketValueEur: 500))
        ctx.insert(PortfolioValuation(account: broker, asOf: ago(10), marketValueEur: 600))
        _ = S.makeTx(ctx, account: checking, amount: 100, amountEur: 100, direction: .credit, bookedAt: ago(50))
        // 200 moved into the broker before its first reading, and 300 after its last: net worth
        // doesn't change either time.
        _ = S.makeTx(ctx, account: checking, amount: -200, amountEur: -200, direction: .debit, bookedAt: ago(36), isTransfer: true)
        _ = S.makeTx(ctx, account: broker, amount: 200, amountEur: 200, direction: .credit, bookedAt: ago(36), isTransfer: true)
        _ = S.makeTx(ctx, account: checking, amount: 70, amountEur: 70, direction: .credit, bookedAt: ago(20))
        _ = S.makeTx(ctx, account: checking, amount: -40, amountEur: -40, direction: .debit, bookedAt: ago(3))
        _ = S.makeTx(ctx, account: hidden, amount: -999, amountEur: -999, direction: .debit, bookedAt: ago(3))
        _ = S.makeTx(ctx, account: checking, amount: -300, amountEur: -300, direction: .debit, bookedAt: ago(5), isTransfer: true)
        _ = S.makeTx(ctx, account: broker, amount: 300, amountEur: 300, direction: .credit, bookedAt: ago(5), isTransfer: true)
        try ctx.save()

        func summary(weeks: Int) throws -> CoreLogic.Dashboard.Summary {
            try XCTUnwrap(CoreLogic.Dashboard.summary(
                spaceId: home.id, defaultSpaceId: home.id, months: 1, historyWeeks: weeks, now: now, cycle: .init(), in: ctx))
        }
        let s = try summary(weeks: 52)
        XCTAssertEqual(s.totalNetWorth, 1630)
        // Weekly from 49 days ago, since the first booking was 50 days ago.
        XCTAssertEqual(s.history.map(\.eur), [1500, 1500, 1500, 1500, 1500, 1570, 1670, 1630])
        XCTAssertEqual(s.history.last?.date, now)
        XCTAssertEqual(try summary(weeks: 2).history.map(\.eur), [1570, 1670, 1630])
        XCTAssertEqual(try summary(weeks: 0).history, [])
    }

    func testFlowHistory_pagesJoinUpWithTheDashboard_andStopAtTheFirstTransaction() throws {
        typealias D = CoreLogic.Dashboard
        let ctx = try S.makeContext()
        let home = S.makeSpace(ctx)
        let other = AccountSpace(name: "Other", isDefault: false)
        ctx.insert(other)
        let account = S.makeAccount(ctx, name: "Checking", space: home)
        let elsewhere = S.makeAccount(ctx, name: "Elsewhere", space: other)
        // One expense a month for 30 months; the amount says which month it is.
        for k in 0..<30 {
            _ = S.makeTx(ctx, account: account, amount: Decimal(-(k + 1)), amountEur: Decimal(-(k + 1)), direction: .debit,
                         bookedAt: D.monthStart(now, offset: -k).addingTimeInterval(9 * 86_400))
        }
        _ = S.makeTx(ctx, account: elsewhere, amount: -500, amountEur: -500, direction: .debit, bookedAt: D.monthStart(now, offset: -50))
        try ctx.save()

        let oneOff = D.monthStart(now, offset: -12).addingTimeInterval(11 * 86_400)
        for cycle in [D.Cycle.calendarMonth, D.Cycle(startDay: 20), D.Cycle(startDay: 20, oneOffStarts: [oneOff])] {
            var paged: [D.MonthlyFlow] = []
            var pages = 0
            while true {
                let page = try D.flowHistory(spaceId: home.id, defaultSpaceId: home.id, skipping: paged.count, limit: 12,
                                             now: now, cycle: cycle, in: ctx)
                paged += page.months
                pages += 1
                if !page.hasMore || pages > 5 { break }
            }
            XCTAssertEqual(pages, 3)
            let dashboard = try XCTUnwrap(D.summary(
                spaceId: home.id, defaultSpaceId: home.id, months: paged.count, now: now, cycle: cycle, in: ctx)).flow
            XCTAssertEqual(paged, dashboard.reversed(), "same months and figures as one long Dashboard run")
            XCTAssertEqual(paged.reduce(0) { $0 + $1.expense }, 465, "every month once, none of the other space's")
            XCTAssertEqual(paged.last?.expense, 30, "ends at the first transaction")
        }
    }

    func testFlowHistory_exactlyOnePage_hasNoMore_andTransfersDontExtendIt() throws {
        typealias D = CoreLogic.Dashboard
        let ctx = try S.makeContext()
        let home = S.makeSpace(ctx)
        let account = S.makeAccount(ctx, name: "Checking", space: home)
        func page() throws -> D.FlowPage {
            try D.flowHistory(spaceId: home.id, defaultSpaceId: home.id, limit: 3, now: now, cycle: .calendarMonth, in: ctx)
        }
        XCTAssertEqual(try page(), D.FlowPage(months: [], hasMore: false), "nothing booked yet")

        _ = S.makeTx(ctx, account: account, amount: -10, amountEur: -10, direction: .debit, bookedAt: D.monthStart(now, offset: -2))
        let transfer = S.makeTx(ctx, account: account, amount: -99, amountEur: -99, direction: .debit, bookedAt: D.monthStart(now, offset: -8))
        transfer.isTransfer = true
        try ctx.save()
        XCTAssertEqual(try page().months.map(\.expense), [0, 0, 10], "quiet months in between stay listed")
        XCTAssertFalse(try page().hasMore)
    }

    func testSpacesContains_defaultSpaceTakesSpacelessAccounts() throws {
        let ctx = try S.makeContext()
        let home = S.makeSpace(ctx)
        let other = AccountSpace(name: "Other", isDefault: false)
        ctx.insert(other)
        let spaceless = S.makeAccount(ctx, name: "Spaceless")
        XCTAssertTrue(CoreLogic.Spaces.contains(spaceless, spaceId: home.id, defaultSpaceId: home.id))
        XCTAssertFalse(CoreLogic.Spaces.contains(spaceless, spaceId: other.id, defaultSpaceId: home.id))
        XCTAssertTrue(CoreLogic.Spaces.contains(S.makeAccount(ctx, name: "O", space: other), spaceId: other.id, defaultSpaceId: home.id))
    }
}
