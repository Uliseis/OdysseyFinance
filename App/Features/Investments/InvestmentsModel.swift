import Foundation
import SwiftData
import CoreModel
import CoreLogic

struct InvestmentsModel {
    var totalValue: Decimal
    var totalCost: Decimal?
    var totalPnl: Decimal?
    var totalPnlPct: Decimal?
    var totalCash: Decimal
    var totalPositions: Decimal
    var lastUpdated: Date?
    var rows: [Row]
    var series: [CoreLogic.Investments.PortfolioSeriesPoint]
    // Every window but "All", so switching between them reads nothing.
    var periodGains: [CoreLogic.Investments.Period: PeriodGain]
    // Money-weighted, for the accounts counted in totalPnl (all of them when none has a cost
    // basis, since it doesn't need one).
    var annualReturn: CoreLogic.Investments.AnnualReturn?
    // Where the recorded history begins; lifetime profit includes whatever was made before it.
    var firstReadingAt: Date?
    var metrics: [UUID: CoreLogic.Investments.AccountMetrics]

    struct PeriodGain {
        let from: Date
        let gainEur: Decimal
        let gainPct: Decimal?
        let netContributionsEur: Decimal
    }

    struct Row: Identifiable {
        let id: UUID
        let name: String
        let institution: String
        let symbol: String
        let group: String
        let valueEur: Decimal?
        let pnlEur: Decimal?
        let pnlPct: Decimal?
        let contributionsSinceValueEur: Decimal
        let isLive: Bool
        let isStale: Bool
        let hasCostBasis: Bool
        let periodGains: [CoreLogic.Investments.Period: CoreLogic.Investments.PeriodReturn]
        let annualReturnRate: Decimal?
        // For an account valued from fund prices: the span of its held funds' newest prices.
        let priceDays: ClosedRange<Date>?
    }

    static let empty = InvestmentsModel(
        totalValue: 0, totalCost: nil, totalPnl: nil, totalPnlPct: nil,
        totalCash: 0, totalPositions: 0, lastUpdated: nil, rows: [], series: [], periodGains: [:],
        annualReturn: nil, firstReadingAt: nil, metrics: [:]
    )

    @MainActor
    static func load(
        spaceId: UUID, defaultId: UUID, in ctx: ModelContext
    ) -> InvestmentsModel {
        guard let invRows = try? CoreLogic.Investments.listAccountsInSpace(
            spaceId: spaceId, defaultSpaceId: defaultId, in: ctx
        ), !invRows.isEmpty else { return empty }
        return load(invRows, in: ctx)
    }

    // Only this account's valuations and transfers, so every figure is its own.
    @MainActor
    static func load(account: Account, in ctx: ModelContext) -> InvestmentsModel {
        guard let group = account.group else { return empty }
        return load([.init(account: account, group: group)], in: ctx)
    }

    @MainActor
    private static func load(
        _ invRows: [CoreLogic.Investments.InvestmentAccountRow], in ctx: ModelContext
    ) -> InvestmentsModel {
        let accounts = invRows.map(\.account)
        let ids = accounts.map(\.id)
        let bases = accounts.map(CoreLogic.Investments.basis(for:))
        let valuations = (try? CoreLogic.Investments.listValuations(for: ids, in: ctx)) ?? []
        let legs = (try? CoreLogic.Investments.listContributionLegs(for: ids, in: ctx)) ?? []
        let metrics = CoreLogic.Investments.computeAccountMetrics(
            bases: bases, valuations: valuations, legs: legs
        )
        let series = CoreLogic.Investments.computePortfolioSeries(
            bases: bases, valuations: valuations, legs: legs
        )
        // "All" stays lifetime profit against cost basis; the other periods are the market
        // change inside the window, which is what makes them differ from each other.
        var returns: [CoreLogic.Investments.Period: [UUID: CoreLogic.Investments.PeriodReturn]] = [:]
        for period in CoreLogic.Investments.Period.allCases {
            guard let start = CoreLogic.Investments.periodStartDate(period) else { continue }
            returns[period] = CoreLogic.Investments.computePeriodReturns(
                bases: bases, valuations: valuations, legs: legs, metrics: metrics, periodStart: start)
        }

        var totalValue: Decimal = 0
        var totalCost: Decimal = 0
        var totalCash: Decimal = 0
        var totalPositions: Decimal = 0
        var countedForCost = 0
        var lastUpdated: Date?
        var rows: [Row] = []
        let fundsSource = CoreLogic.InvestmentRefresh.fundsSource
        // Read once for every row, and only with an account valued from fund prices.
        let fundPrices = accounts.contains { $0.liveValueSource == fundsSource } ? FundPriceCacheFile().load() : nil
        // Value counted against cost, not the portfolio total: an account with no cost basis
        // (an asset whose entry price was never recorded) would otherwise have its entire
        // value reported as profit.
        var valueOfCostedAccounts: Decimal = 0
        var costedIds: Set<UUID> = []
        let now = Date.now
        func annualReturn(_ ids: Set<UUID>) -> CoreLogic.Investments.AnnualReturn? {
            CoreLogic.Investments.annualReturn(
                bases: bases.filter { ids.contains($0.accountId) },
                valuations: valuations, legs: legs, metrics: metrics, now: now)
        }
        for r in invRows {
            let m = metrics[r.account.id]
            if let v = m?.valueEur { totalValue += v }
            if let c = m?.costBasisEur {
                totalCost += c
                countedForCost += 1
                valueOfCostedAccounts += m?.valueEur ?? 0
                costedIds.insert(r.account.id)
            }
            totalCash += m?.latestCashEur ?? 0
            totalPositions += m?.latestPositionsEur ?? 0
            if let la = m?.latestAsOf, lastUpdated == nil || la > lastUpdated! {
                lastUpdated = la
            }
            let fundTrades = r.account.liveValueSource == fundsSource
                ? try? CoreLogic.FundTrades.trades(for: r.account, in: ctx) : nil
            rows.append(Row(
                id: r.account.id, name: r.account.displayName, institution: r.account.institution,
                symbol: r.account.type.icon, group: r.group.name,
                valueEur: m?.valueEur, pnlEur: m?.pnlEur, pnlPct: m?.pnlPct,
                contributionsSinceValueEur: m?.contributionsSinceValueEur ?? 0,
                isLive: m?.isLive ?? false, isStale: m?.isStale ?? false,
                hasCostBasis: m?.costBasisEur != nil,
                periodGains: returns.compactMapValues { $0[r.account.id] },
                annualReturnRate: annualReturn([r.account.id])?.ratePerYear,
                priceDays: fundTrades.flatMap { fundPrices?.priceDays(heldBy: $0) }
            ))
        }
        rows.sort { $0.name < $1.name }

        let totalPnl: Decimal? = countedForCost > 0 ? valueOfCostedAccounts - totalCost : nil
        let epsilon = Decimal(string: "0.000001")!
        let totalPnlPct: Decimal? =
            (totalPnl != nil && abs(totalCost) > epsilon) ? totalPnl! / totalCost : nil

        let periodGains = returns.compactMapValues { byId -> PeriodGain? in
            let all = Array(byId.values)
            guard let from = all.map(\.from).min() else { return nil }
            let gain = all.reduce(Decimal(0)) { $0 + $1.gainEur }
            let start = all.reduce(Decimal(0)) { $0 + $1.startValueEur }
            let contributions = all.reduce(Decimal(0)) { $0 + $1.netContributionsEur }
            return PeriodGain(
                from: from, gainEur: gain,
                gainPct: CoreLogic.Investments.dietz(gain: gain, start: start, contributions: contributions),
                netContributionsEur: contributions)
        }

        return InvestmentsModel(
            totalValue: totalValue,
            totalCost: countedForCost > 0 ? totalCost : nil,
            totalPnl: totalPnl,
            totalPnlPct: totalPnlPct,
            totalCash: totalCash,
            totalPositions: totalPositions,
            lastUpdated: lastUpdated,
            rows: rows,
            series: series,
            periodGains: periodGains,
            annualReturn: annualReturn(costedIds.isEmpty ? Set(ids) : costedIds),
            firstReadingAt: valuations.map(\.asOf).min(),
            metrics: metrics
        )
    }

    func series(in period: CoreLogic.Investments.Period) -> [CoreLogic.Investments.PortfolioSeriesPoint] {
        guard let start = CoreLogic.Investments.periodStartDate(period) else { return series }
        return series.filter { $0.date >= start }
    }
}

extension InvestmentsModel {
    static func yearlyRate(_ rate: Decimal) -> String {
        let pct = rate.formatted(.percent.precision(.fractionLength(1)))
        return rate > 0 ? "+\(pct)" : pct
    }
}

extension CoreLogic.Investments.Period {
    var label: String {
        switch self {
        case .ytd: "YTD"
        case .oneYear: "1Y"
        case .threeYears: "3Y"
        case .all: "All"
        }
    }

    var longLabel: String {
        switch self {
        case .ytd: "Year to date"
        case .oneYear: "Past year"
        case .threeYears: "Past 3 years"
        case .all: "All-time"
        }
    }
}
