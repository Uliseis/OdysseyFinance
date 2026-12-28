import Foundation
import SwiftData
import CoreModel

extension CoreLogic {
    public enum Investments {
        public enum Period: String, CaseIterable, Sendable {
            case ytd
            case oneYear = "1y"
            case threeYears = "3y"
            case all
        }

        public struct InvestmentAccountRow {
            public let account: Account
            public let group: AccountGroup

            public init(account: Account, group: AccountGroup) {
                self.account = account
                self.group = group
            }
        }

        // A leg is either capital (money in, or capital handed back) or a distribution —
        // rent, dividends, coupons. The difference matters: a €250 payout from a property
        // doesn't reduce what you have invested in it, it IS the return. Netting the two
        // would make a yielding asset look like it was being sold off a slice at a time.
        public struct ContributionLeg: Equatable, Sendable {
            public let accountId: UUID
            public let bookedAt: Date
            public let netEur: Decimal
            public let isDistribution: Bool

            // The one definition of a payout, used by both the value and the cost-basis pass —
            // when they disagreed, an income-tagged inflow was dropped from value while still
            // counting as capital. Only money leaving can be a payout.
            public var isPayout: Bool { isDistribution && netEur < 0 }

            public init(
                accountId: UUID, bookedAt: Date, netEur: Decimal, isDistribution: Bool = false
            ) {
                self.accountId = accountId
                self.bookedAt = bookedAt
                self.netEur = netEur
                self.isDistribution = isDistribution
            }
        }

        // Both sides of an investment account are an anchor plus every leg booked after it —
        // the same shape as Account.balanceAnchor for cash. Cost basis anchors on
        // costBasisOpeningEur, market value on the newest snapshot. A deposit therefore lifts
        // value and cost by the identical amount and leaves P&L alone, which is the whole
        // point: paying money in is not a loss.
        public struct AccountMetrics: Equatable, Sendable {
            public let accountId: UUID
            public let latestAsOf: Date?
            // Snapshot (or live) figure, before contributions booked after it.
            public let anchorValueEur: Decimal?
            // anchorValueEur + contributions since. What the UI shows.
            public let valueEur: Decimal?
            public let latestCashEur: Decimal?
            public let latestPositionsEur: Decimal?
            // Paid in since the value anchor — the part the snapshot can't know about.
            public let contributionsSinceValueEur: Decimal
            public let costBasisEur: Decimal?
            public let pnlEur: Decimal?
            public let pnlPct: Decimal?
            // Gross money ever put in, before anything was handed back. The denominator for
            // return on an asset that has already repaid some capital.
            public let capitalInEur: Decimal?
            public let capitalReturnedEur: Decimal
            // Rent, dividends, coupons — realised return that never touched cost basis.
            public let distributionsEur: Decimal
            // True when the value came from a live feed rather than a typed snapshot.
            public let isLive: Bool

            // Everything the asset has produced: what it's worth, plus what it has already
            // paid out and handed back, less what went in. Correct before, during and after
            // an exit — a sold holding worth nothing still shows what it made.
            public var totalReturnEur: Decimal? {
                guard let value = valueEur, let capitalIn = capitalInEur else { return nil }
                return value + capitalReturnedEur + distributionsEur - capitalIn
            }

            public var totalReturnPct: Decimal? {
                guard let r = totalReturnEur, let capitalIn = capitalInEur,
                      capitalIn > Decimal(string: "0.000001")! else { return nil }
                return r / capitalIn
            }

            public var isStale: Bool {
                guard !isLive else { return false }
                // Never valued but funded counts as stale: the account is standing in at what
                // was paid in, which is a placeholder, not a reading.
                guard let latestAsOf else { return valueEur != nil }
                return Date.now.timeIntervalSince(latestAsOf) > 45 * 86_400
            }
        }

        public struct PortfolioSeriesPoint: Equatable, Sendable {
            public let date: Date           // UTC start-of-day
            public let marketValueEur: Decimal
            public let costBasisEur: Decimal
            public let cashEur: Decimal
            public let positionsEur: Decimal
        }

        // MARK: - DB readers

        @MainActor
        public static func listAccountsInSpace(
            spaceId: UUID,
            defaultSpaceId: UUID,
            in ctx: ModelContext
        ) throws -> [InvestmentAccountRow] {
            let accounts = try fetchAccountsInSpace(
                spaceId: spaceId, defaultSpaceId: defaultSpaceId, in: ctx
            )
            return accounts.compactMap { acc in
                guard let g = acc.group, g.kind == .investment else { return nil }
                return InvestmentAccountRow(account: acc, group: g)
            }
        }

        @MainActor
        public static func listAccountIdsInSpace(
            spaceId: UUID,
            defaultSpaceId: UUID,
            in ctx: ModelContext
        ) throws -> [UUID] {
            try listAccountsInSpace(
                spaceId: spaceId, defaultSpaceId: defaultSpaceId, in: ctx
            ).map { $0.account.id }
        }

        @MainActor
        public static func listValuations(
            for accountIds: [UUID],
            in ctx: ModelContext
        ) throws -> [PortfolioValuation] {
            if accountIds.isEmpty { return [] }
            let idSet = Set(accountIds)
            let all = try ctx.fetch(FetchDescriptor<PortfolioValuation>(
                predicate: #Predicate { $0.account != nil },
                sortBy: [SortDescriptor(\.asOf, order: .forward)]
            ))
            return all.filter { v in
                guard let id = v.account?.id else { return false }
                return idSet.contains(id)
            }
        }

        @MainActor
        public static func listContributionLegs(
            for accountIds: [UUID],
            in ctx: ModelContext
        ) throws -> [ContributionLeg] {
            if accountIds.isEmpty { return [] }
            let idSet = Set(accountIds)
            // No transferGroup requirement: an unpaired leg is still money that left one
            // account and landed here. Requiring the pair silently dropped contributions.
            // isTransfer stays, so interest/dividends booked on the account read as return,
            // not as new money paid in.
            let candidates = try ctx.fetch(FetchDescriptor<Transaction>(
                predicate: #Predicate { tx in
                    tx.isTransfer && tx.amountEur != nil
                        && (tx.account.flatMap { idSet.contains($0.id) } ?? false)
                },
                sortBy: [SortDescriptor(\.bookedAt, order: .forward)]
            ))
            return candidates.compactMap { tx in
                guard let accId = tx.account?.id else { return nil }
                guard let eur = tx.amountEur else { return nil }
                return ContributionLeg(
                    accountId: accId, bookedAt: tx.bookedAt, netEur: eur,
                    isDistribution: isDistribution(tx))
            }
        }

        // Categorising the payout as income is what marks it a distribution — no new field to
        // learn, and a rule can do it automatically. Route mirrors carry no category of their
        // own, so the originating bank row is consulted too.
        static func isDistribution(_ tx: Transaction) -> Bool {
            tx.category?.kind == "income" || tx.routedFromTx?.category?.kind == "income"
        }

        public static func basis(for account: Account) -> AccountBasis {
            AccountBasis(
                accountId: account.id,
                costBasisOpeningEur: account.costBasisOpeningEur,
                costBasisOpeningAt: account.costBasisOpeningAt,
                isLiveValued: account.liveValueSource?.isEmpty == false
            )
        }

        @MainActor
        public static func loadMetrics(
            for accounts: [Account],
            in ctx: ModelContext
        ) throws -> [UUID: AccountMetrics] {
            let ids = accounts.map(\.id)
            return computeAccountMetrics(
                bases: accounts.map(basis(for:)),
                valuations: try listValuations(for: ids, in: ctx),
                legs: try listContributionLegs(for: ids, in: ctx)
            )
        }

        // Net worth's investment slice. Uses the same snapshot + contributions-since figure the
        // Investments tab shows, so the two can't disagree.
        @MainActor
        public static func sumLatestValue(
            for accounts: [Account],
            in ctx: ModelContext
        ) throws -> Decimal {
            if accounts.isEmpty { return 0 }
            return try loadMetrics(for: accounts, in: ctx)
                .values.reduce(Decimal(0)) { $0 + ($1.valueEur ?? 0) }
        }

        // MARK: - Pure compute

        // The per-account inputs computeAccountMetrics needs from Account, so the maths stays
        // pure and testable without a ModelContext.
        public struct AccountBasis: Equatable, Sendable {
            public let accountId: UUID
            public let costBasisOpeningEur: Decimal?
            public let costBasisOpeningAt: Date?
            public let isLiveValued: Bool

            public init(
                accountId: UUID,
                costBasisOpeningEur: Decimal? = nil,
                costBasisOpeningAt: Date? = nil,
                isLiveValued: Bool = false
            ) {
                self.accountId = accountId
                self.costBasisOpeningEur = costBasisOpeningEur
                self.costBasisOpeningAt = costBasisOpeningAt
                self.isLiveValued = isLiveValued
            }
        }

        public static func computeAccountMetrics(
            bases: [AccountBasis],
            valuations: [PortfolioValuation],
            legs: [ContributionLeg],
            now: Date = .now
        ) -> [UUID: AccountMetrics] {
            var byAccount: [UUID: [PortfolioValuation]] = [:]
            for v in valuations {
                guard let id = v.account?.id else { continue }
                byAccount[id, default: []].append(v)
            }
            // This is pure and public: don't inherit the caller's ordering for something that
            // decides which reading is current.
            for id in byAccount.keys {
                byAccount[id]?.sort { $0.asOf < $1.asOf }
            }

            var out: [UUID: AccountMetrics] = [:]
            for basis in bases {
                let accId = basis.accountId
                let list = byAccount[accId] ?? []
                let latest = list.last

                // Cost basis: opening figure plus every capital leg after it. With no opening
                // date the account's whole ledger counts, which is right for one opened
                // inside the data. Distributions are tallied separately — they are return,
                // not a withdrawal of capital.
                // Without an opening figure there is no cost basis at all: deriving one from
                // the legs alone would silently omit whatever the account held before the
                // ledger starts, and quietly report that gap as profit.
                var capitalIn: Decimal? = basis.costBasisOpeningEur
                var capitalReturned: Decimal = 0
                var distributions: Decimal = 0
                for leg in legs where leg.accountId == accId {
                    if let since = basis.costBasisOpeningAt, leg.bookedAt <= since { continue }
                    if leg.isPayout {
                        distributions += -leg.netEur
                    } else if leg.netEur < 0 {
                        capitalReturned += -leg.netEur
                    } else if let running = capitalIn {
                        capitalIn = running + leg.netEur
                    }
                }
                let costBasis: Decimal? = capitalIn.map { $0 - capitalReturned }

                guard let latest else {
                    // Never valued, but money has gone in: worth what was paid in until told
                    // otherwise. Reporting nil here dropped the account out of net worth
                    // entirely, so transferring into a new investment made net worth fall by
                    // the amount transferred. anchorValueEur stays nil — nothing was read.
                    out[accId] = AccountMetrics(
                        accountId: accId, latestAsOf: nil,
                        anchorValueEur: nil, valueEur: costBasis,
                        latestCashEur: nil, latestPositionsEur: nil,
                        contributionsSinceValueEur: 0,
                        costBasisEur: costBasis,
                        pnlEur: costBasis == nil ? nil : 0, pnlPct: nil,
                        capitalInEur: capitalIn, capitalReturnedEur: capitalReturned,
                        distributionsEur: distributions,
                        isLive: basis.isLiveValued
                    )
                    continue
                }

                // Strict >: the snapshot already reflects same-instant moves.
                // A live-valued account read today is current — adding legs would double-count
                // money the feed already sees. If today's refresh failed the reading is stale
                // and a deposit since would show as a loss, so it's treated like a manual one.
                // Distributions are skipped: a property paying rent is not worth less afterwards.
                var sinceValue: Decimal = 0
                let readToday = FX.startOfUTCDay(latest.asOf) == FX.startOfUTCDay(now)
                if !(basis.isLiveValued && readToday) {
                    for leg in legs where leg.accountId == accId
                        && leg.bookedAt > latest.asOf && !leg.isPayout {
                        sinceValue += leg.netEur
                    }
                }

                let anchor = latest.marketValueEur
                let value = anchor + sinceValue
                // Money that arrived after the reading is sitting as cash at the broker until
                // it's invested — crediting it to positions would overstate what's at market.
                let latestCash: Decimal? = latest.cashValueEur.map { max(0, $0 + sinceValue) }
                // Always known once the value is: an unreported cash figure means no cash we
                // know of, not an unknown split. Leaving it nil dropped the whole account out
                // of the positions/cash breakdown, so the two stopped adding up to the total.
                let latestPositions: Decimal? = max(0, value - (latestCash ?? 0))
                let pnl: Decimal? = costBasis.map { value - $0 }
                let epsilon = Decimal(string: "0.000001")!
                // Against cost basis normally, but once capital has been handed back that can
                // reach zero or go negative and the ratio stops meaning anything; gross
                // capital in is the stable denominator there.
                let pnlPct: Decimal? = {
                    guard let pnl else { return nil }
                    if let costBasis, costBasis > epsilon { return pnl / costBasis }
                    if let capitalIn, capitalIn > epsilon { return pnl / capitalIn }
                    return nil
                }()

                out[accId] = AccountMetrics(
                    accountId: accId,
                    latestAsOf: latest.asOf,
                    anchorValueEur: anchor,
                    valueEur: value,
                    latestCashEur: latestCash,
                    latestPositionsEur: latestPositions,
                    contributionsSinceValueEur: sinceValue,
                    costBasisEur: costBasis,
                    pnlEur: pnl,
                    pnlPct: pnlPct,
                    capitalInEur: capitalIn,
                    capitalReturnedEur: capitalReturned,
                    distributionsEur: distributions,
                    isLive: basis.isLiveValued
                )
            }
            return out
        }

        public static func computePortfolioSeries(
            bases: [AccountBasis],
            valuations: [PortfolioValuation],
            legs: [ContributionLeg]
        ) -> [PortfolioSeriesPoint] {
            if valuations.isEmpty { return [] }

            // Read once: a stored property of a model is too slow to read on every day of the chart.
            var readings: [UUID: [(asOf: Date, value: Decimal, cash: Decimal)]] = [:]
            var days: Set<Date> = []
            var firstSnapshot = Date.distantFuture
            for v in valuations {
                let asOf = v.asOf
                days.insert(FX.startOfUTCDay(asOf))
                firstSnapshot = min(firstSnapshot, asOf)
                guard let id = v.account?.id else { continue }
                readings[id, default: []].append((asOf, v.marketValueEur, v.cashValueEur ?? 0))
            }
            // Deposit days are plotted too, so paying money in visibly steps the line rather
            // than staying flat until the next snapshot.
            for leg in legs where leg.bookedAt > firstSnapshot {
                days.insert(FX.startOfUTCDay(leg.bookedAt))
            }
            let dates = days.sorted()
            // Same payout rule as computeAccountMetrics, or the chart's cost line drifts away
            // from the figure on the account row.
            let paidLegs = Dictionary(grouping: legs.filter { !$0.isPayout }, by: \.accountId)

            var market = [Decimal](repeating: 0, count: dates.count)
            var cost = market
            var cash = market
            // One sweep through the days per account, its readings and legs moving along with it.
            for basis in bases {
                guard let list = readings[basis.accountId]?.sorted(by: { $0.asOf < $1.asOf }) else { continue }
                let paid = (paidLegs[basis.accountId] ?? []).sorted { $0.bookedAt < $1.bookedAt }
                var nextReading = 0, nextLeg = 0, nextAnchorLeg = 0
                var paidSoFar: Decimal = 0, paidByAnchor: Decimal = 0, contributed: Decimal = 0
                for (i, day) in dates.enumerated() {
                    let endOfDay = day.addingTimeInterval(86_400)
                    while nextReading < list.count, list[nextReading].asOf < endOfDay { nextReading += 1 }
                    guard nextReading > 0 else { continue }
                    let anchor = list[nextReading - 1]
                    while nextLeg < paid.count, paid[nextLeg].bookedAt < endOfDay {
                        let leg = paid[nextLeg]
                        paidSoFar += leg.netEur
                        if basis.costBasisOpeningAt.map({ leg.bookedAt > $0 }) ?? true { contributed += leg.netEur }
                        nextLeg += 1
                    }
                    while nextAnchorLeg < paid.count, paid[nextAnchorLeg].bookedAt <= anchor.asOf {
                        paidByAnchor += paid[nextAnchorLeg].netEur
                        nextAnchorLeg += 1
                    }
                    // A live reading already includes its day's transfers.
                    let readToday = basis.isLiveValued && FX.startOfUTCDay(anchor.asOf) == day
                    market[i] += anchor.value + (readToday ? 0 : paidSoFar - paidByAnchor)
                    cash[i] += anchor.cash
                    if let opening = basis.costBasisOpeningEur { cost[i] += opening + contributed }
                }
            }
            return dates.indices.map { i in
                PortfolioSeriesPoint(
                    date: dates[i], marketValueEur: market[i], costBasisEur: cost[i],
                    cashEur: cash[i], positionsEur: max(0, market[i] - cash[i]))
            }
        }

        public struct PeriodReturn: Equatable, Sendable {
            // The day the change is measured from: the period start, or the first reading when
            // history begins inside the period.
            public let from: Date
            public let startValueEur: Decimal
            public let endValueEur: Decimal
            public let netContributionsEur: Decimal
            public let gainEur: Decimal
            public let gainPct: Decimal?
        }

        // Market change over a window: value now, less value at the window's start, less the
        // money paid in during it. Payouts are return, so they count toward the gain. The
        // percentage is a simple Dietz return, weighting mid-window deposits by half.
        public static func computePeriodReturns(
            bases: [AccountBasis],
            valuations: [PortfolioValuation],
            legs: [ContributionLeg],
            metrics: [UUID: AccountMetrics],
            periodStart: Date
        ) -> [UUID: PeriodReturn] {
            let valuationsByAccount = Dictionary(grouping: valuations) { $0.account?.id }
            let legsByAccount = Dictionary(grouping: legs, by: \.accountId)
            var out: [UUID: PeriodReturn] = [:]
            for basis in bases {
                let accId = basis.accountId
                guard let endValue = metrics[accId]?.valueEur else { continue }
                let accValuations = valuationsByAccount[accId] ?? []
                let accLegs = legsByAccount[accId] ?? []
                let series = computePortfolioSeries(
                    bases: [basis], valuations: accValuations, legs: accLegs)
                guard let first = series.first else { continue }
                let baseline = series.last { $0.date < periodStart } ?? first
                let clamped = baseline.date >= periodStart
                let windowStart = dayStart(baseline.date).addingTimeInterval(86_400)

                var contributions: Decimal = 0
                var payouts: Decimal = 0
                for leg in accLegs where leg.bookedAt >= windowStart {
                    if leg.isPayout { payouts += -leg.netEur } else { contributions += leg.netEur }
                }
                let startValue = baseline.marketValueEur
                let gain = endValue - startValue - contributions + payouts
                out[accId] = PeriodReturn(
                    from: clamped ? baseline.date : periodStart,
                    startValueEur: startValue,
                    endValueEur: endValue,
                    netContributionsEur: contributions,
                    gainEur: gain,
                    gainPct: dietz(gain: gain, start: startValue, contributions: contributions)
                )
            }
            return out
        }

        public static func dietz(gain: Decimal, start: Decimal, contributions: Decimal) -> Decimal? {
            let denominator = start + contributions / 2
            return denominator > Decimal(string: "0.000001")! ? gain / denominator : nil
        }

        public struct AnnualReturn: Equatable, Sendable {
            // The earliest starting reading it's measured from.
            public let since: Date
            public let ratePerYear: Decimal
        }

        // Annualising a few months turns an ordinary swing into an extreme yearly figure.
        public static let annualReturnMinDays: TimeInterval = 365

        // Money-weighted yearly return over the recorded history of these accounts together: each
        // account's starting reading counts as money paid in on its day, every transfer after it as
        // money in or out (payouts included), and today's values as money taken out. A deposit
        // only earns from the day it lands, which a profit-over-cost percentage can't show.
        // The starting reading is the last one on or before the cost-basis opening, since
        // transfers before the opening may be missing from the ledger; otherwise the first.
        public static func annualReturn(
            bases: [AccountBasis],
            valuations: [PortfolioValuation],
            legs: [ContributionLeg],
            metrics: [UUID: AccountMetrics],
            now: Date
        ) -> AnnualReturn? {
            var flows: [(at: Date, eur: Decimal)] = []
            var endValue: Decimal = 0
            for basis in bases {
                let id = basis.accountId
                let list = valuations.filter { $0.account?.id == id }.sorted { $0.asOf < $1.asOf }
                let opening = basis.costBasisOpeningAt.flatMap { at in list.last { $0.asOf <= at } }
                guard let first = opening ?? list.first, let value = metrics[id]?.valueEur else { continue }
                flows.append((first.asOf, first.marketValueEur))
                // Strict >: the starting reading already includes a transfer booked at its instant.
                for leg in legs where leg.accountId == id && leg.bookedAt > first.asOf && leg.bookedAt <= now {
                    flows.append((leg.bookedAt, leg.netEur))
                }
                endValue += value
            }
            guard let since = flows.map(\.at).min(),
                  now.timeIntervalSince(since) >= annualReturnMinDays * 86_400,
                  let rate = moneyWeightedRate(flows: flows, endValue: endValue, end: now) else { return nil }
            return AnnualReturn(since: since, ratePerYear: rate)
        }

        // The yearly rate at which every flow, grown to `end`, adds up to `endValue` (XIRR, 365-day
        // years). Decimal has no fractional powers, so only the growth factor is a Double; the money
        // stays Decimal. nil when no rate between −99% and +1000% a year fits.
        static func moneyWeightedRate(flows: [(at: Date, eur: Decimal)], endValue: Decimal, end: Date) -> Decimal? {
            func surplus(_ rate: Double) -> Decimal {
                flows.reduce(-endValue) { sum, flow in
                    let years = end.timeIntervalSince(flow.at) / (365 * 86_400)
                    return sum + flow.eur * Decimal(pow(1 + rate, years))
                }
            }
            var low = -0.99, high = 10.0
            let lowIsNegative = surplus(low) < 0
            guard lowIsNegative != (surplus(high) < 0) else { return nil }
            for _ in 0..<60 {
                let mid = (low + high) / 2
                if (surplus(mid) < 0) == lowIsNegative { low = mid } else { high = mid }
            }
            return Decimal((low + high) / 2)
        }

        // MARK: - Helpers


        // Records "what this account is worth today". Snapshots are the only investment
        // data the app keeps (Instrument/Holding/Price were deliberately not ported), so
        // without a way to add one the displayed value silently ages — contributions after
        // the last snapshot never show up.
        // Same-day re-entry overwrites rather than stacking, so correcting a typo doesn't
        // leave two snapshots fighting over the same point on the chart.
        @MainActor
        @discardableResult
        public static func recordValuation(
            account: Account,
            marketValueEur: Decimal,
            cashValueEur: Decimal? = nil,
            asOf: Date = .now,
            notes: String? = nil,
            in ctx: ModelContext,
            now: Date = .now
        ) throws -> PortfolioValuation {
            let accountId = account.id
            let day = dayStart(asOf)
            let nextDay = day.addingTimeInterval(86_400)
            let existing = try ctx.fetch(FetchDescriptor<PortfolioValuation>(
                predicate: #Predicate {
                    $0.account?.id == accountId && $0.asOf >= day && $0.asOf < nextDay
                }
            )).first

            if let existing {
                existing.marketValueEur = marketValueEur
                existing.cashValueEur = cashValueEur
                existing.notes = notes
                existing.asOf = asOf
                existing.updatedAt = now
                try ctx.saveTouchingChanges()
                return existing
            }

            let valuation = PortfolioValuation(
                account: account,
                asOf: asOf,
                marketValueEur: marketValueEur,
                cashValueEur: cashValueEur,
                notes: notes,
                createdAt: now
            )
            ctx.insert(valuation)
            try ctx.saveTouchingChanges()
            return valuation
        }


        // The money-in anchor. Everything transferred in after `at` is added automatically,
        // so this is only ever set once, for whatever was already in the account before the
        // ledger starts.
        @MainActor
        public static func setCostBasisOpening(
            _ account: Account, amountEur: Decimal?, at date: Date?, in ctx: ModelContext
        ) throws {
            // Normalised to the UTC start of day. A date picker hands back whatever
            // time-of-day it was opened at, and that time is the cut-off deciding which legs
            // count — so re-saving the same figure at a different hour would silently move
            // cost basis. Same boundary the valuation anchors use.
            let day = (amountEur == nil ? nil : date).map(dayStart)
            // The valuation screen saves the opening it loaded every time; the same figure on
            // the same UTC day is left exactly as stored.
            if account.costBasisOpeningEur == amountEur, account.costBasisOpeningAt.map(dayStart) == day {
                return
            }
            account.costBasisOpeningEur = amountEur
            account.costBasisOpeningAt = day
            try ctx.saveTouchingChanges()
        }

        @MainActor
        public static func setLiveSource(
            _ account: Account, source: String?, quantity: Decimal?, in ctx: ModelContext
        ) throws {
            let clean = source?.trimmingCharacters(in: .whitespacesAndNewlines)
            let newSource = (clean?.isEmpty ?? true) ? nil : clean
            let newQuantity = newSource == nil ? nil : quantity
            // Saved by the valuation screen every time, like the opening.
            if account.liveValueSource == newSource, account.assetQuantity == newQuantity { return }
            account.liveValueSource = newSource
            account.assetQuantity = newQuantity
            try ctx.saveTouchingChanges()
        }

        // Safe now that cost basis lives on the account: deleting a snapshot only drops a
        // market-value reading, it can't destroy the P&L baseline the way it used to.
        @MainActor
        public static func deleteValuation(_ valuation: PortfolioValuation, in ctx: ModelContext) throws {
            ctx.delete(valuation)
            try ctx.saveTouchingChanges()
        }

        private static func dayStart(_ date: Date) -> Date {
            var cal = Calendar(identifier: .iso8601)
            cal.timeZone = TimeZone(identifier: "UTC")!
            return cal.startOfDay(for: date)
        }

        public static func periodStartDate(_ period: Period, now: Date = .now) -> Date? {
            var cal = Calendar(identifier: .iso8601)
            cal.timeZone = TimeZone(identifier: "UTC")!
            switch period {
            case .all:
                return nil
            case .ytd:
                let year = cal.component(.year, from: now)
                return cal.date(from: DateComponents(year: year, month: 1, day: 1))
            case .oneYear:
                return cal.date(byAdding: .year, value: -1, to: now)
            case .threeYears:
                return cal.date(byAdding: .year, value: -3, to: now)
            }
        }

        // The default space catches all accounts with no space assignment.
        // Match TS `accountInSpaceClause` semantics.
        @MainActor
        private static func fetchAccountsInSpace(
            spaceId: UUID,
            defaultSpaceId: UUID,
            in ctx: ModelContext
        ) throws -> [Account] {
            if spaceId == defaultSpaceId {
                return try ctx.fetch(FetchDescriptor<Account>(
                    predicate: #Predicate {
                        $0.archived == false && ($0.space == nil || $0.space?.id == spaceId)
                    }
                ))
            }
            return try ctx.fetch(FetchDescriptor<Account>(
                predicate: #Predicate { $0.archived == false && $0.space?.id == spaceId }
            ))
        }
    }
}
