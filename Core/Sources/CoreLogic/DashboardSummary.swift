import Foundation
import SwiftData
import CoreModel

extension CoreLogic.Spaces {
    // Ports lib/spaces.ts accountInSpaceClause: the default space also holds space-less accounts.
    public static func contains(_ account: Account, spaceId: UUID, defaultSpaceId: UUID) -> Bool {
        if spaceId == defaultSpaceId { return account.space == nil || account.space?.id == spaceId }
        return account.space?.id == spaceId
    }
}

extension CoreLogic.Dashboard {
    public struct GroupTotal: Equatable, Sendable {
        public let groupId: UUID?
        public let name: String
        public let color: String?
        public let kind: AccountGroupKind?
        public let eur: Decimal
        public let count: Int
    }

    public struct NetWorthPoint: Equatable, Sendable {
        public let date: Date
        public let eur: Decimal
    }

    public struct Summary: Equatable, Sendable {
        public let cashTotal: Decimal
        public let liabilities: Decimal
        public let investmentValue: Decimal
        public let groups: [GroupTotal]
        public let flow: [MonthlyFlow]
        public let breakdown: [CategorySpend]
        // Weekly and oldest first, ending at today's net worth. Empty unless asked for.
        public let history: [NetWorthPoint]
        // Credit-group balances are negative (money owed), so they add straight in.
        public var totalNetWorth: Decimal { cashTotal + investmentValue + liabilities }
    }

    public struct FlowPage: Equatable, Sendable {
        public let months: [MonthlyFlow]
        public let hasMore: Bool
    }

    // Income and expense month by month, newest first, back to the space's first transaction
    // that isn't a transfer.
    @MainActor
    public static func flowHistory(
        spaceId: UUID, defaultSpaceId: UUID, skipping: Int = 0, limit: Int, now: Date, cycle: Cycle, in ctx: ModelContext
    ) throws -> FlowPage {
        let accounts = try countedAccounts(spaceId: spaceId, defaultSpaceId: defaultSpaceId, in: ctx)
        let accountIds = Set(accounts.map(\.id))
        let ids = Array(accountIds)
        var oldestRow = FetchDescriptor<Transaction>(
            predicate: #Predicate { !$0.isTransfer && ($0.account.flatMap { ids.contains($0.id) } ?? false) },
            sortBy: [SortDescriptor(\.bookedAt)])
        oldestRow.fetchLimit = 1
        guard let first = try ctx.fetch(oldestRow).first?.bookedAt else { return FlowPage(months: [], hasMore: false) }

        let oldest = cycleStart(first, cycle: cycle)
        func reaches(_ offset: Int) -> Bool { cycleStart(now, cycle: cycle, offset: -offset) >= oldest }
        let count = (skipping..<skipping + limit).prefix(while: reaches).count
        guard count > 0 else { return FlowPage(months: [], hasMore: false) }
        let flow = try monthlyCashFlow(
            months: count, accountIds: accountIds, incomeAccountIds: incomeAccountIds(from: accounts),
            now: cycleStart(now, cycle: cycle, offset: -skipping), cycle: cycle, in: ctx)
        return FlowPage(months: flow.reversed(), hasMore: reaches(skipping + count))
    }

    @MainActor
    private static func countedAccounts(spaceId: UUID, defaultSpaceId: UUID, in ctx: ModelContext) throws -> [Account] {
        try ctx.fetch(FetchDescriptor<Account>()).filter {
            CoreLogic.Spaces.contains($0, spaceId: spaceId, defaultSpaceId: defaultSpaceId)
                && CoreLogic.AccountStatus.isCountedInCashNetWorth($0)
        }
    }

    // The Dashboard tab's figures for one space. nil when no counted account is in it.
    @MainActor
    public static func summary(
        spaceId: UUID, defaultSpaceId: UUID, months: Int, historyWeeks: Int = 0, now: Date, cycle: Cycle,
        in ctx: ModelContext
    ) throws -> Summary? {
        let inScope = try countedAccounts(spaceId: spaceId, defaultSpaceId: defaultSpaceId, in: ctx)
        if inScope.isEmpty { return nil }

        // Valuation for investment groups, so an included investment account's row agrees
        // with the hero's Invest figure and the Accounts/Investments tabs.
        let balances = try CoreLogic.Accounts.displayBalancesEur(inScope, in: ctx)
        var buckets: [UUID?: (group: AccountGroup?, eur: Decimal, count: Int)] = [:]
        for a in inScope {
            var b = buckets[a.group?.id] ?? (a.group, 0, 0)
            b.eur += balances[a.id] ?? 0
            b.count += 1
            buckets[a.group?.id] = b
        }
        let groups = buckets.values
            .sorted { ($0.group?.sortOrder ?? .max, $0.group?.name ?? "Ungrouped") < ($1.group?.sortOrder ?? .max, $1.group?.name ?? "Ungrouped") }
            .map { GroupTotal(groupId: $0.group?.id, name: $0.group?.name ?? "Ungrouped", color: $0.group?.color,
                              kind: $0.group?.kind, eur: $0.eur, count: $0.count) }

        var cashTotal: Decimal = 0
        var liabilities: Decimal = 0
        for g in groups {
            if g.kind == .credit { liabilities += g.eur }
            else if g.kind != .investment { cashTotal += g.eur }
        }
        // Investment value ignores `excluded` (investment accounts are typically off cash
        // net worth but still counted as investments), same scoping as the Investments tab.
        let invested = try CoreLogic.Investments.listAccountsInSpace(
            spaceId: spaceId, defaultSpaceId: defaultSpaceId, in: ctx).map(\.account)

        let investmentValue = try CoreLogic.Investments.sumLatestValue(for: invested, in: ctx)
        let accountIds = Set(inScope.map(\.id))
        return Summary(
            cashTotal: cashTotal,
            liabilities: liabilities,
            investmentValue: investmentValue,
            groups: groups,
            flow: try monthlyCashFlow(
                months: months, accountIds: accountIds, incomeAccountIds: incomeAccountIds(from: inScope),
                now: now, cycle: cycle, in: ctx),
            breakdown: try categoryBreakdown(accountIds: accountIds, now: now, cycle: cycle, in: ctx),
            history: historyWeeks == 0 ? [] : try netWorthHistory(
                weeks: historyWeeks, ledgerTotal: cashTotal + liabilities,
                ledgerIds: inScope.filter { $0.group?.kind != .investment }.map(\.id),
                invested: invested, investmentValue: investmentValue, now: now, in: ctx))
    }

    // Balances aren't kept day by day, so they're walked back from today's: what was there a
    // week ago is today's less everything booked since. An investment follows its readings, and
    // before the first it's walked back by its transfers the same way, so money moved between
    // accounts never reads as won or lost.
    @MainActor
    private static func netWorthHistory(
        weeks: Int, ledgerTotal: Decimal, ledgerIds: [UUID], invested: [Account], investmentValue: Decimal,
        now: Date, in ctx: ModelContext
    ) throws -> [NetWorthPoint] {
        typealias Inv = CoreLogic.Investments
        let today = FX.startOfUTCDay(now)
        let start = today.addingTimeInterval(-Double(weeks) * 7 * 86_400)
        let investedIds = invested.map(\.id)
        let valuations = try Inv.listValuations(for: investedIds, in: ctx)
        let legs = try Inv.listContributionLegs(for: investedIds, in: ctx)
        let series = Inv.computePortfolioSeries(
            bases: invested.map(Inv.basis(for:)), valuations: valuations, legs: legs)
        let paidIn = Dictionary(grouping: legs.filter { !$0.isPayout }, by: \.accountId)
        var firstReadings: [UUID: (at: Date, eur: Decimal)] = [:]
        for v in valuations {  // oldest first
            if let id = v.account?.id, firstReadings[id] == nil { firstReadings[id] = (v.asOf, v.marketValueEur) }
        }
        func beforeFirstReading(on endOfDay: Date) -> Decimal {
            firstReadings.reduce(0) { total, account in
                let (at, eur) = account.value
                guard at >= endOfDay else { return total }
                let since = (paidIn[account.key] ?? []).filter { $0.bookedAt >= endOfDay && $0.bookedAt <= at }
                return total + max(0, since.reduce(eur) { $0 - $1.netEur })
            }
        }

        var descriptor = FetchDescriptor<Transaction>(
            predicate: #Predicate {
                $0.bookedAt >= start && $0.bookedAt <= now && ($0.account.flatMap { ledgerIds.contains($0.id) } ?? false)
            },
            sortBy: [SortDescriptor(\.bookedAt, order: .reverse)])
        descriptor.propertiesToFetch = [\.bookedAt, \.amountEur]
        let booked = try ctx.fetch(descriptor).map { (at: $0.bookedAt, eur: $0.amountEur ?? 0) }
        // Nothing is known before the first booking or reading.
        let known = min(booked.last?.at ?? now, firstReadings.values.map(\.at).min() ?? now)

        var points = [NetWorthPoint(date: now, eur: ledgerTotal + investmentValue)]
        var ledger = ledgerTotal
        var next = 0
        for week in 1...weeks {
            let day = today.addingTimeInterval(-Double(week) * 7 * 86_400)
            let endOfDay = day.addingTimeInterval(86_400)
            guard endOfDay > known else { break }
            while next < booked.count, booked[next].at >= endOfDay {
                ledger -= booked[next].eur
                next += 1
            }
            let valued = series.last { $0.date <= day }?.marketValueEur ?? 0
            points.append(.init(date: day, eur: ledger + valued + beforeFirstReading(on: endOfDay)))
        }
        return points.reversed()
    }
}
