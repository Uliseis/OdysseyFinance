import Foundation
import SwiftData
import CoreModel
import CoreLogic

// What Claude reads. Every figure comes from the same CoreLogic the app runs, over the replica.
public enum BridgeQueries {
    public struct Overview: Codable, Sendable {
        public var exportedAt: Date
        public var snapshotAgeMinutes: Int
        public var space: String
        public var spaces: [Space]
        public var netWorth: Decimal
        public var cash: Decimal
        public var liabilities: Decimal
        public var investments: Decimal
        public var groups: [Group]
        public var currentPeriod: Month?
        public var uncategorizedCount: Int
        public var accounts: [AccountLine]
        public var connections: [ConnectionLine]
    }

    public struct Space: Codable, Sendable { public var id: UUID; public var name: String; public var isDefault: Bool; public var isBusiness: Bool }
    public struct Group: Codable, Sendable { public var name: String; public var kind: String?; public var eur: Decimal; public var accounts: Int }

    public struct AccountLine: Codable, Sendable {
        public var id: UUID
        public var name: String
        public var institution: String
        public var group: String?
        public var groupKind: String?
        public var space: String?
        public var currency: String
        public var balanceEur: Decimal?
        // nil for valued accounts: their ledger sum isn't a balance.
        public var balanceNative: Decimal?
        public var costBasisEur: Decimal? = nil
        public var pnlEur: Decimal? = nil
        // valuation | anchor | opening | bank: which rule produced the balance.
        public var balanceSource: String
        public var anchorAt: Date?
        public var connected: Bool
        public var archived: Bool
        public var excluded: Bool
        public var pendingApproval: Bool
        public var feedSince: Date?
        public var lastTransactionAt: Date?
        public var uncategorized: Int
    }

    public struct ConnectionLine: Codable, Sendable {
        public var id: UUID
        public var institution: String?
        public var connector: String
        public var status: String
        public var expiresAt: Date?
        public var daysUntilExpiry: Int?
        public var lastSyncAt: Date?
        public var lastError: String?
        public var accounts: Int
    }

    public struct Month: Codable, Sendable, Equatable {
        public var start: Date
        public var end: Date
        public var income: Decimal
        public var expense: Decimal
        public var net: Decimal
    }

    public struct CategoryTotal: Codable, Sendable, Equatable {
        public var category: String
        public var total: Decimal
    }

    public struct TransactionQuery: Codable, Sendable {
        public var accountIds: [UUID]?
        public var from: Date?
        public var to: Date?
        public var category: String?
        public var uncategorized: Bool?
        // Case-insensitive, over description, counterparty, the bank's creditor/debtor and externalId.
        public var text: String?
        // On the absolute EUR amount.
        public var minAmount: Decimal?
        public var maxAmount: Decimal?
        public var direction: TxDirection?
        // nil: any; true: only transfer legs; false: no transfer legs.
        public var transfers: Bool?
        public var includeExcludedAccounts: Bool?
        public var limit: Int?
        public var offset: Int?

        public init(
            accountIds: [UUID]? = nil, from: Date? = nil, to: Date? = nil, category: String? = nil,
            uncategorized: Bool? = nil, text: String? = nil, minAmount: Decimal? = nil, maxAmount: Decimal? = nil,
            direction: TxDirection? = nil, transfers: Bool? = nil, includeExcludedAccounts: Bool? = nil,
            limit: Int? = nil, offset: Int? = nil
        ) {
            self.accountIds = accountIds; self.from = from; self.to = to; self.category = category
            self.uncategorized = uncategorized; self.text = text; self.minAmount = minAmount
            self.maxAmount = maxAmount; self.direction = direction; self.transfers = transfers
            self.includeExcludedAccounts = includeExcludedAccounts; self.limit = limit; self.offset = offset
        }
    }

    public struct TransactionPage: Codable, Sendable {
        public var total: Int
        public var rows: [TxLine]
    }

    public struct TxLine: Codable, Sendable {
        public var id: UUID
        public var externalId: String
        public var accountId: UUID?
        public var account: String?
        public var bookedAt: Date
        public var valueAt: Date?
        public var amount: Decimal
        public var currency: String
        public var amountEur: Decimal?
        public var direction: TxDirection
        public var description: String?
        public var counterparty: String?
        public var category: String?
        public var categorySource: CategorySource
        public var isTransfer: Bool
        public var transferGroupId: UUID?
        public var pairedTxId: UUID?
        public var routedFromTxId: UUID?
        public var mirrorTxIds: [UUID]?
        public var routeId: UUID?
        public var sharedGroupId: UUID?
        public var bankCode: String?
        public var creditor: String?
        public var debtor: String?
    }

    public struct RuleLine: Codable, Sendable {
        public var order: Int
        public var id: UUID
        public var pattern: String
        public var field: RuleField
        public var matchType: RuleMatch
        public var category: String?
        public var isBusiness: Bool
        public var priority: Int
    }

    public struct RouteLine: Codable, Sendable {
        public var id: UUID
        public var pattern: String
        public var field: RuleField
        public var matchType: RuleMatch
        public var source: String?
        public var sourceAccountId: UUID?
        public var target: String?
        public var targetAccountId: UUID?
        public var direction: TxDirection?
        public var priority: Int
        public var enabled: Bool
        // Editing or disabling the route deletes every one of these.
        public var mirrorCount: Int
    }

    public struct CategoryLine: Codable, Sendable {
        public var id: UUID
        public var name: String
        public var kind: String
        public var isBusiness: Bool
        public var parent: String?
        public var transactions: Int
    }

    public struct TransferCandidate: Codable, Sendable {
        public var debit: TxLine
        public var credit: TxLine
        public var daysApart: Int
        // What Transfers.detect would accept: at most 3 days apart.
        public var withinDetectWindow: Bool
    }

    public struct SyncStatus: Codable, Sendable {
        public var connections: [ConnectionLine]
        public var runs: [Run]
        public struct Run: Codable, Sendable {
            public var institution: String?
            public var startedAt: Date
            public var finishedAt: Date?
            public var status: String
            public var inserted: Int
            public var error: String?
        }
    }

    // An investment account's funds, rebuilt from its imported orders (D16).
    public struct FundPositions: Codable, Sendable {
        public var accountId: UUID
        public var account: String
        public var liveValueSource: String?
        public var trades: Int
        public var funds: [FundLine]
        public var switches: [SwitchLine]
        // nil until the account has a broker cash anchor.
        public var cash: BrokerCash?
    }

    public struct FundLine: Codable, Sendable {
        public var isin: String
        public var held: Bool
        public var units: Decimal
        // First-in-first-out cost of the units still held.
        public var costEur: Decimal
        public var averagePriceEur: Decimal?
        public var realisedGainEur: Decimal
    }

    // The sell and buy legs of one switch; a leg is nil when its partner is gone.
    public struct SwitchLine: Codable, Sendable {
        public var groupId: UUID
        public var sell: FundTradeLine?
        public var buy: FundTradeLine?
    }

    public struct FundTradeLine: Codable, Sendable {
        public var id: UUID
        public var isin: String
        public var date: Date
        public var units: Decimal
        public var amountEur: Decimal
    }

    public struct BrokerCash: Codable, Sendable {
        public var anchorEur: Decimal
        public var anchorAt: Date
        public var currentEur: Decimal
        // Below zero means a sale or a transfer in is missing.
        public var lowestEur: Decimal
        public var lowestOn: Date
    }

    // A Trading 212 account's stocks rebuilt first in first out from its broker events, and where
    // its P&L comes from (D22). Everything counts events up to the reading, or the latest Trading
    // 212 valuation without one.
    public struct Trading212Positions: Codable, Sendable {
        public var accountId: UUID
        public var account: String
        public var liveValueSource: String?
        public var events: Int
        // The positions reading the phone sent; nil without one.
        public var readingTakenAt: Date?
        public var stocks: [StockLine]
        public var wallets: [WalletLine]
        public var breakdown: PnlBreakdown?
        // Why there is no breakdown.
        public var breakdownProblem: String?
        // The events of the stock asked for, in the order the broker applied them.
        public var instrumentEvents: [StockEventLine]?
    }

    public struct StockLine: Codable, Sendable {
        // The statement's ticker, which survives an ISIN change.
        public var instrumentKey: String
        public var name: String?
        public var isin: String?
        public var held: Bool
        public var units: Decimal
        // First-in-first-out cost of the units still held.
        public var costEur: Decimal
        public var averagePriceEur: Decimal?
        // From the reading; nil without one.
        public var valueEur: Decimal?
        public var unrealisedEur: Decimal?
        public var realisedEur: Decimal
        // Net of withholding.
        public var dividendsEur: Decimal
    }

    public struct WalletLine: Codable, Sendable {
        public var currency: String
        public var balance: Decimal
        // At `rate`; nil without one.
        public var balanceEur: Decimal?
        // The ECB reference rate (currency per euro) the cash is valued at: the last published on
        // or before the reading, at most a week older. Only for a non-euro wallet holding cash.
        public var rate: Decimal?
        public var rateDate: Date?
    }

    public struct RateLine: Codable, Sendable {
        public var currency: String
        public var rate: Decimal
        public var date: Date
    }

    // P&L = unrealised + realised + dividends + interest − fees + currency effect + paid-in
    // difference + not explained; not explained = value check + cash check.
    public struct PnlBreakdown: Codable, Sendable {
        // reading: per stock, from the phone's positions reading. account: from the latest
        // Trading 212 valuation (its market value less its cash is the positions' value).
        public var mode: String
        public var asOf: Date
        public var pnlEur: Decimal
        public var unrealisedEur: Decimal
        public var realisedEur: Decimal
        public var dividendsEur: Decimal
        public var interestEur: Decimal
        public var feesEur: Decimal
        public var currencyEffectEur: Decimal
        public var paidInDifferenceEur: Decimal
        public var notExplainedEur: Decimal
        // Deposits less withdrawals per the broker, and the app's cost basis.
        public var netPaidInEur: Decimal
        public var costBasisEur: Decimal
        public var valueCheckEur: Decimal
        public var cashCheckEur: Decimal
        // Non-euro cash is valued at the latest ECB rate, so the cash check carries Trading 212's own rate difference.
        public var cashCheckIncludesRateDifference: Bool
        // The summary's total less its positions and cash; shown, not summed.
        public var readingsCheckEur: Decimal?
        public var units: [UnitsLine]
        // The checks that aren't zero: value, readings, cash, paidIn, units.
        public var failing: [String]
        // Nothing unexplained and no paid-in difference; the readings and units checks are diagnostics.
        public var addsUp: Bool
        // The ECB rates the non-euro wallets' cash was valued at.
        public var rates: [RateLine]
    }

    public struct UnitsLine: Codable, Sendable {
        public var instrumentKey: String
        public var ledgerUnits: Decimal
        public var readingUnits: Decimal
        public var matches: Bool
    }

    public struct StockEventLine: Codable, Sendable {
        public var importKey: String
        public var kind: String
        public var occurredAt: Date
        // As reported on the row.
        public var ticker: String?
        public var isin: String?
        public var units: Decimal?
        public var amount: Decimal
        public var currency: String
        public var amountEur: Decimal
        // Sales: proceeds less first-in-first-out cost.
        public var realisedEur: Decimal?
        public var withholdingTax: Decimal?
        public var withholdingCurrency: String?
    }

    public static let detectWindowDays = 3
}

@MainActor
extension BridgeReplica {
    private var ctx: ModelContext { context }

    // The phone's selected space unless told otherwise; the default space catches the rest.
    public func resolveSpace(_ requested: UUID?) throws -> (current: AccountSpace, defaultId: UUID)? {
        let spaces = try ctx.fetch(FetchDescriptor<AccountSpace>(sortBy: [SortDescriptor(\.sortOrder)]))
        guard let def = spaces.first(where: \.isDefault) ?? spaces.first else { return nil }
        let wanted = requested ?? snapshot.appState.currentSpaceId
        return (spaces.first { $0.id == wanted } ?? def, def.id)
    }

    public func overview(spaceId: UUID? = nil, includeArchived: Bool = false, now: Date) throws -> BridgeQueries.Overview {
        let spaces = try ctx.fetch(FetchDescriptor<AccountSpace>(sortBy: [SortDescriptor(\.sortOrder)]))
        let scope = try resolveSpace(spaceId)
        let summary = try scope.flatMap {
            try CoreLogic.Dashboard.summary(
                spaceId: $0.current.id, defaultSpaceId: $0.defaultId, months: 1, now: now,
                cycle: cycle(of: $0.current), in: ctx)
        }

        let accounts = try ctx.fetch(FetchDescriptor<Account>()).filter { includeArchived || !$0.archived }
        let eur = try CoreLogic.Accounts.displayBalancesEur(accounts, in: ctx)
        let native = CoreLogic.Accounts.computeNativeBalances(accounts, in: ctx)
        let metrics = try CoreLogic.Investments.loadMetrics(
            for: accounts.filter { $0.group?.kind == .investment }, in: ctx).filter { $0.value.valueEur != nil }
        let valued = Set(metrics.keys)
        let txs = try ctx.fetch(FetchDescriptor<Transaction>())
        var lastTx: [UUID: Date] = [:]
        var uncategorized: [UUID: Int] = [:]
        for t in txs {
            guard let aid = t.account?.id else { continue }
            lastTx[aid] = max(lastTx[aid] ?? .distantPast, t.bookedAt)
            if Self.needsCategory(t) { uncategorized[aid, default: 0] += 1 }
        }

        let lines = accounts.sorted { ($0.group?.sortOrder ?? .max, $0.displayName) < ($1.group?.sortOrder ?? .max, $1.displayName) }
            .map { a in
                BridgeQueries.AccountLine(
                    id: a.id, name: a.displayName, institution: a.institution, group: a.group?.name,
                    groupKind: a.group?.kind.rawValue, space: a.space?.name, currency: a.currency,
                    balanceEur: eur[a.id].map(toCents), balanceNative: valued.contains(a.id) ? nil : native[a.id],
                    costBasisEur: metrics[a.id]?.costBasisEur.map(toCents), pnlEur: metrics[a.id]?.pnlEur.map(toCents),
                    balanceSource: valued.contains(a.id) ? "valuation"
                        : CoreLogic.Accounts.hasAnchor(a) ? "anchor"
                        : CoreLogic.Accounts.isManual(a) ? "opening" : "bank",
                    anchorAt: a.balanceAnchorAt, connected: a.connection != nil, archived: a.archived,
                    excluded: a.excluded, pendingApproval: Self.metadata(a)["pendingApproval"] != nil,
                    feedSince: CoreLogic.FeedAdoption.feedSince(of: a), lastTransactionAt: lastTx[a.id],
                    uncategorized: uncategorized[a.id] ?? 0)
            }

        return BridgeQueries.Overview(
            exportedAt: snapshot.exportedAt,
            snapshotAgeMinutes: max(0, Int(now.timeIntervalSince(snapshot.exportedAt) / 60)),
            space: scope?.current.name ?? "",
            spaces: spaces.map { .init(id: $0.id, name: $0.name, isDefault: $0.isDefault, isBusiness: $0.isBusiness == true) },
            netWorth: toCents(summary?.totalNetWorth ?? 0), cash: toCents(summary?.cashTotal ?? 0),
            liabilities: toCents(summary?.liabilities ?? 0), investments: toCents(summary?.investmentValue ?? 0),
            groups: summary?.groups.map { .init(name: $0.name, kind: $0.kind?.rawValue, eur: toCents($0.eur), accounts: $0.count) } ?? [],
            currentPeriod: summary?.flow.last.map { month($0, cycle(of: scope?.current)) },
            uncategorizedCount: txs.filter { Self.needsCategory($0) && CoreLogic.AccountStatus.isCountedInCashNetWorth($0.account) }.count,
            accounts: lines,
            connections: try connectionLines(now: now))
    }

    public func transactions(_ q: BridgeQueries.TransactionQuery) throws -> BridgeQueries.TransactionPage {
        let accountIds = q.accountIds.map(Set.init)
        let needle = q.text?.lowercased()
        let details = bankDetailsById
        let matches = try ctx.fetch(FetchDescriptor<Transaction>(sortBy: [SortDescriptor(\.bookedAt, order: .reverse)]))
            .filter { t in
                guard let account = t.account else { return false }
                if let accountIds, !accountIds.contains(account.id) { return false }
                if accountIds == nil, q.includeExcludedAccounts != true, account.archived || account.excluded { return false }
                if let from = q.from, t.bookedAt < from { return false }
                if let to = q.to, t.bookedAt > to { return false }
                if let name = q.category, t.category?.name.caseInsensitiveCompare(name) != .orderedSame { return false }
                if q.uncategorized == true, !Self.needsCategory(t) { return false }
                if let d = q.direction, t.direction != d { return false }
                if let wantTransfer = q.transfers, t.isTransfer != wantTransfer { return false }
                let size = abs(t.amountEur ?? t.amount)
                if let min = q.minAmount, size < min { return false }
                if let max = q.maxAmount, size > max { return false }
                if let needle {
                    let d = details[t.id]
                    let hay = [t.transactionDescription, t.counterparty, d?.creditor, d?.debtor, t.externalId]
                    if !hay.contains(where: { $0?.lowercased().contains(needle) ?? false }) { return false }
                }
                return true
            }
        let offset = max(q.offset ?? 0, 0)
        let limit = min(max(q.limit ?? 100, 1), 1000)
        return .init(total: matches.count, rows: matches.dropFirst(offset).prefix(limit).map { line($0, details) })
    }

    public func monthlyFlow(months: Int, spaceId: UUID? = nil, now: Date) throws -> [BridgeQueries.Month] {
        guard let scope = try resolveSpace(spaceId), let s = try CoreLogic.Dashboard.summary(
            spaceId: scope.current.id, defaultSpaceId: scope.defaultId, months: max(1, months), now: now,
            cycle: cycle(of: scope.current), in: ctx) else { return [] }
        return s.flow.map { month($0, cycle(of: scope.current)) }
    }

    // Every space's figures over the last `months` cycles, the current one included.
    func figures(months: Int, now: Date) throws -> [(id: UUID, name: String, effect: BridgeEffect, flow: [BridgeQueries.Month])] {
        guard let defaultId = try resolveSpace(nil)?.defaultId else { return [] }
        var uncategorized: [UUID: Int] = [:]
        for t in try ctx.fetch(FetchDescriptor<Transaction>())
        where Self.needsCategory(t) && CoreLogic.AccountStatus.isCountedInCashNetWorth(t.account) {
            uncategorized[t.account?.space?.id ?? defaultId, default: 0] += 1
        }
        return try ctx.fetch(FetchDescriptor<AccountSpace>(sortBy: [SortDescriptor(\.sortOrder)])).map { space in
            let cycle = cycle(of: space)
            let summary = try CoreLogic.Dashboard.summary(
                spaceId: space.id, defaultSpaceId: defaultId, months: months, now: now, cycle: cycle, in: ctx)
            let flow = summary?.flow.map { month($0, cycle) } ?? []
            return (space.id, space.name, BridgeEffect(
                netWorth: toCents(summary?.totalNetWorth ?? 0), cycleIncome: flow.last?.income ?? 0,
                cycleExpense: flow.last?.expense ?? 0, cycleNet: flow.last?.net ?? 0,
                uncategorized: uncategorized[space.id] ?? 0), flow)
        }
    }

    // Spending per category in the space's cycle that contains `date`, net of refunds.
    public func categoryBreakdown(containing date: Date, spaceId: UUID? = nil) throws -> [BridgeQueries.CategoryTotal] {
        guard let scope = try resolveSpace(spaceId), let s = try CoreLogic.Dashboard.summary(
            spaceId: scope.current.id, defaultSpaceId: scope.defaultId, months: 1, now: date,
            cycle: cycle(of: scope.current), in: ctx) else { return [] }
        let names = Dictionary(uniqueKeysWithValues: try ctx.fetch(FetchDescriptor<CoreModel.Category>()).map { ($0.id, $0.name) })
        return s.breakdown.map { .init(category: $0.categoryId.flatMap { names[$0] } ?? "Uncategorized", total: $0.total) }
    }

    // In the order the engine tries them: priority descending, then oldest first.
    public func rules() throws -> [BridgeQueries.RuleLine] {
        try ctx.fetch(FetchDescriptor<CategoryRule>(sortBy: [
            SortDescriptor(\.priority, order: .reverse), SortDescriptor(\.createdAt)]))
            .enumerated().map { i, r in
                .init(order: i + 1, id: r.id, pattern: r.pattern, field: r.field, matchType: r.matchType,
                      category: r.category?.name, isBusiness: r.category?.isBusiness == true, priority: r.priority)
            }
    }

    public func routes() throws -> [BridgeQueries.RouteLine] {
        var mirrors: [UUID: Int] = [:]
        for t in try ctx.fetch(FetchDescriptor<Transaction>()) where t.routedFromTx != nil {
            if let rid = t.route?.id { mirrors[rid, default: 0] += 1 }
        }
        return try ctx.fetch(FetchDescriptor<TransferRoute>(sortBy: [
            SortDescriptor(\.priority, order: .reverse), SortDescriptor(\.createdAt)])).map { r in
            .init(id: r.id, pattern: r.pattern, field: r.field, matchType: r.matchType,
                  source: r.sourceAccount?.displayName, sourceAccountId: r.sourceAccount?.id,
                  target: r.targetAccount?.displayName, targetAccountId: r.targetAccount?.id,
                  direction: r.direction, priority: r.priority, enabled: r.enabled, mirrorCount: mirrors[r.id] ?? 0)
        }
    }

    public func categories() throws -> [BridgeQueries.CategoryLine] {
        try ctx.fetch(FetchDescriptor<CoreModel.Category>(sortBy: [SortDescriptor(\.name)])).map {
            .init(id: $0.id, name: $0.name, kind: $0.kind, isBusiness: $0.isBusiness == true, parent: $0.parent?.name, transactions: $0.transactions.count)
        }
    }

    // With a transaction: every row it could be paired with by hand. Without: unpaired
    // same-amount debit/credit pairs booked in the window, as Transfers.detect would see them.
    public func transferCandidates(
        txId: UUID?, from: Date?, to: Date?, limit: Int = 50
    ) throws -> [BridgeQueries.TransferCandidate] {
        let details = bankDetailsById
        let all = try ctx.fetch(FetchDescriptor<Transaction>()).filter { !$0.isTransfer }
        func candidate(_ a: Transaction, _ b: Transaction) -> BridgeQueries.TransferCandidate {
            let (debit, credit) = a.direction == .debit ? (a, b) : (b, a)
            let days = Int((abs(a.bookedAt.timeIntervalSince(b.bookedAt)) / 86_400).rounded(.down))
            return .init(debit: line(debit, details), credit: line(credit, details), daysApart: days,
                         withinDetectWindow: days <= BridgeQueries.detectWindowDays)
        }
        if let txId {
            guard let tx = findTransaction(txId) else { throw BridgeError.notFound("transaction \(txId)") }
            return all.filter { $0.direction != tx.direction && CoreLogic.Transfers.canPairManual(tx, $0) }
                .map { candidate(tx, $0) }
                .sorted { $0.daysApart < $1.daysApart }
                .prefix(limit).map { $0 }
        }
        let start = from ?? (to ?? .now).addingTimeInterval(-90 * 86_400)
        let end = to ?? .distantFuture
        let window = all.filter { $0.bookedAt >= start && $0.bookedAt <= end }
        // Bucket credits by cent so each debit only meets near-equal amounts.
        var credits: [Int: [Transaction]] = [:]
        for c in window where c.direction == .credit { credits[Self.cents(c), default: []].append(c) }
        var out: [BridgeQueries.TransferCandidate] = []
        for d in window where d.direction == .debit {
            let k = Self.cents(d)
            for c in (credits[k - 1] ?? []) + (credits[k] ?? []) + (credits[k + 1] ?? [])
            where abs(d.bookedAt.timeIntervalSince(c.bookedAt)) <= Double(BridgeQueries.detectWindowDays) * 86_400
                && CoreLogic.Transfers.canPairManual(d, c) {
                out.append(candidate(d, c))
            }
        }
        return out.sorted { $0.debit.bookedAt > $1.debit.bookedAt }.prefix(limit).map { $0 }
    }

    // Credits that could repay an expense, or expenses a credit could be repaying.
    public func paybackCandidates(txId: UUID, query: String = "", limit: Int = 50) throws -> [BridgeQueries.TxLine] {
        guard let tx = findTransaction(txId) else { throw BridgeError.notFound("transaction \(txId)") }
        let ids: [UUID] = tx.direction == .debit
            ? try CoreLogic.SharedExpenses.findCandidateReimbursements(primaryTxId: txId, query: query, in: ctx, limit: limit).map(\.id)
            : try CoreLogic.SharedExpenses.findCandidateRefundedExpenses(creditTxId: txId, query: query, in: ctx, limit: limit).map(\.id)
        let details = bankDetailsById
        return ids.compactMap(findTransaction).map { line($0, details) }
    }

    public func fundPositions(accountId: UUID) throws -> BridgeQueries.FundPositions {
        guard let account = try ctx.fetch(FetchDescriptor<Account>(predicate: #Predicate { $0.id == accountId })).first else {
            throw BridgeError.notFound("account \(accountId)")
        }
        let trades = try ctx.fetch(FetchDescriptor<FundTrade>(predicate: #Predicate { $0.account?.id == accountId }))
        func leg(_ t: FundTrade?) -> BridgeQueries.FundTradeLine? {
            t.map { .init(id: $0.id, isin: $0.isin, date: $0.tradeDate, units: $0.units, amountEur: $0.amountEur) }
        }
        func day(_ s: BridgeQueries.SwitchLine) -> (Date, String) { ((s.sell ?? s.buy)?.date ?? .distantPast, s.groupId.uuidString) }
        let switches = Dictionary(trades.compactMap { t in t.switchGroupId.map { ($0, [t]) } }, uniquingKeysWith: +)
            .map { id, legs in
                BridgeQueries.SwitchLine(groupId: id, sell: leg(legs.first { $0.side == .sell }), buy: leg(legs.first { $0.side == .buy }))
            }
            .sorted { day($0) < day($1) }
        var cash: BridgeQueries.BrokerCash?
        if let ledger = try CoreLogic.FundTrades.cashLedger(for: account, in: ctx),
           let anchor = account.brokerCashAnchorEur, let anchorAt = account.brokerCashAnchorAt {
            cash = .init(anchorEur: anchor, anchorAt: anchorAt, currentEur: toCents(ledger.currentEur),
                         lowestEur: toCents(ledger.lowest.cashEur), lowestOn: ledger.lowest.date)
        }
        return .init(
            accountId: accountId, account: account.displayName, liveValueSource: account.liveValueSource, trades: trades.count,
            funds: CoreLogic.Funds.positions(try CoreLogic.FundTrades.trades(for: account, in: ctx)).map { p in
                // A unit price needs more than cents.
                .init(isin: p.isin, held: p.units > 0, units: p.units, costEur: toCents(p.costEur),
                      averagePriceEur: p.averagePriceEur.map { rounded($0, places: 4) }, realisedGainEur: toCents(p.realisedGainEur))
            },
            switches: switches, cash: cash)
    }

    // The non-euro wallets holding cash at the reading: the server fetches ECB rates only for these.
    public func trading212CurrenciesNeedingRates(accountId: UUID) throws -> Set<String> {
        let inputs = try trading212Inputs(accountId)
        let ledger = try CoreLogic.Stocks.ledger(inputs.events, through: inputs.asOf)
        return Set(ledger.wallets.filter { $0.key != "EUR" && $0.value != 0 }.keys)
    }

    // The reading counts only for the account valued from Trading 212. Non-euro cash is valued at
    // `ecbRates` (fetched by the caller), never at the synced rate table, which can be months old.
    public func trading212Positions(
        accountId: UUID, instrumentKey: String? = nil, ecbRates: [EcbRate] = [], now: Date
    ) throws -> BridgeQueries.Trading212Positions {
        typealias Reconciliation = CoreLogic.Trading212Reconciliation
        let inputs = try trading212Inputs(accountId)
        let (account, events, reading, valuations, latest, asOf) =
            (inputs.account, inputs.events, inputs.reading, inputs.valuations, inputs.latest, inputs.asOf)
        let ledger = try CoreLogic.Stocks.ledger(events, through: asOf)
        let rates = Reconciliation.walletRates(
            ecbRates, for: Set(ledger.wallets.filter { $0.key != "EUR" && $0.value != 0 }.keys), on: asOf ?? now)

        let metrics = CoreLogic.Investments.computeAccountMetrics(
            bases: [CoreLogic.Investments.basis(for: account)], valuations: valuations,
            legs: try CoreLogic.Investments.listContributionLegs(for: [accountId], in: ctx), now: now)[accountId]
        var breakdown: Reconciliation.Breakdown?
        var problem: String?
        if let pnl = metrics?.pnlEur, let costBasis = metrics?.costBasisEur {
            do {
                breakdown = try Reconciliation.breakdown(
                    events: events, reading: reading,
                    valuation: latest.map { .init(asOf: $0.asOf, marketValueEur: $0.marketValueEur, cashValueEur: $0.cashValueEur) },
                    pnlEur: pnl, costBasisEur: costBasis, rates: rates)
            } catch {
                problem = "\(error)"
            }
        } else {
            problem = "\(account.displayName) has no cost-basis opening, so it has no P&L to explain"
        }

        let stocks: [(position: CoreLogic.Stocks.Position, valueEur: Decimal?)] =
            breakdown?.stocks.map { ($0.position, $0.valueEur) } ?? ledger.positions.map { ($0, nil) }
        let realised = Dictionary(ledger.sales.map { ($0.importKey, $0.realisedEur) }, uniquingKeysWith: +)
        return .init(
            accountId: accountId, account: account.displayName, liveValueSource: account.liveValueSource,
            events: events.count, readingTakenAt: reading?.takenAt,
            stocks: stocks.map { p, value in
                // A unit price needs more than cents.
                .init(instrumentKey: p.instrumentKey, name: p.name, isin: p.isin, held: p.isHeld, units: p.units,
                      costEur: p.costEur, averagePriceEur: p.averageCostEur.map { rounded($0, places: 4) },
                      valueEur: value, unrealisedEur: value.map { $0 - p.costEur }, realisedEur: p.realisedEur,
                      dividendsEur: p.dividendsEur)
            },
            wallets: ledger.wallets.sorted { $0.key < $1.key }.map { currency, balance in
                let rate = rates[currency]
                return .init(currency: currency, balance: balance,
                             balanceEur: currency == "EUR" || balance == 0 ? balance : rate.map { toCents(balance / $0.rate) },
                             rate: rate?.rate, rateDate: rate?.date)
            },
            breakdown: breakdown.map { b in
                .init(mode: b.mode.rawValue, asOf: b.asOf, pnlEur: b.pnlEur, unrealisedEur: b.unrealisedEur,
                      realisedEur: b.realisedEur, dividendsEur: b.dividendsEur, interestEur: b.interestEur,
                      feesEur: b.feesEur, currencyEffectEur: b.currencyEur, paidInDifferenceEur: b.paidInEur,
                      notExplainedEur: b.notExplainedEur, netPaidInEur: b.netPaidInEur, costBasisEur: b.costBasisEur,
                      valueCheckEur: b.valueCheckEur, cashCheckEur: b.cashCheckEur,
                      cashCheckIncludesRateDifference: b.cashCheckIncludesRateDifference,
                      readingsCheckEur: b.readingsCheckEur,
                      units: b.units.map { .init(instrumentKey: $0.instrumentKey, ledgerUnits: $0.ledgerUnits,
                                                 readingUnits: $0.readingUnits, matches: $0.matches) },
                      failing: b.failing.map(\.rawValue), addsUp: b.addsUp,
                      rates: b.ratesUsed.sorted { $0.key < $1.key }.map { .init(currency: $0.key, rate: $0.value.rate, date: $0.value.date) })
            },
            breakdownProblem: problem,
            instrumentEvents: instrumentKey.map { key in
                events.filter { e in e.instrumentKey == key && asOf.map { e.occurredAt <= $0 } != false }.map { e in
                    .init(importKey: e.importKey, kind: e.kind.rawValue, occurredAt: e.occurredAt, ticker: e.ticker,
                          isin: e.isin, units: e.units, amount: e.amount, currency: e.currency, amountEur: e.amountEur,
                          realisedEur: realised[e.importKey], withholdingTax: e.withholdingTax,
                          withholdingCurrency: e.withholdingCurrency)
                }
            })
    }

    private struct Trading212Inputs {
        let account: Account
        let events: [CoreLogic.Stocks.Event]
        let reading: CoreLogic.T212Reading?
        let valuations: [PortfolioValuation]
        // The latest valuation from Trading 212.
        let latest: PortfolioValuation?
        // Events up to here count.
        var asOf: Date? { reading?.takenAt ?? latest?.asOf }
    }

    private func trading212Inputs(_ accountId: UUID) throws -> Trading212Inputs {
        guard let account = try ctx.fetch(FetchDescriptor<Account>(predicate: #Predicate { $0.id == accountId })).first else {
            throw BridgeError.notFound("account \(accountId)")
        }
        let source = CoreLogic.InvestmentRefresh.trading212Source
        let valuations = try CoreLogic.Investments.listValuations(for: [accountId], in: ctx)
        return Trading212Inputs(
            account: account, events: try CoreLogic.BrokerEvents.events(for: account, in: ctx),
            reading: account.liveValueSource == source ? snapshot.appState.trading212Reading : nil,
            valuations: valuations, latest: valuations.last { $0.notes?.hasPrefix("auto: \(source)") == true })
    }

    public func syncStatus(now: Date) throws -> BridgeQueries.SyncStatus {
        var runs = FetchDescriptor<SyncRun>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)])
        runs.fetchLimit = 20
        return .init(connections: try connectionLines(now: now), runs: try ctx.fetch(runs).map {
            .init(institution: $0.connection?.institutionName, startedAt: $0.startedAt, finishedAt: $0.finishedAt,
                  status: $0.status.rawValue, inserted: $0.insertedTransactions, error: $0.error)
        })
    }

    // MARK: - helpers

    func findTransaction(_ id: UUID) -> Transaction? {
        (try? ctx.fetch(FetchDescriptor<Transaction>(predicate: #Predicate { $0.id == id })))?.first
    }

    // A row someone still has to categorize. Transfer legs and shared-group members are
    // skipped by the Dashboard, so their category changes nothing.
    static func needsCategory(_ t: Transaction) -> Bool {
        !t.isTransfer && t.sharedExpenseGroup == nil && t.category == nil
    }

    private static func cents(_ t: Transaction) -> Int {
        NSDecimalNumber(decimal: abs(t.amountEur ?? 0) * 100).rounding(accordingToBehavior: nil).intValue
    }

    private static func metadata(_ a: Account) -> [String: Any] {
        a.metadataJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    private var bankDetailsById: [UUID: BankDetail] {
        Dictionary(snapshot.bankDetails.map { ($0.txId, $0) }, uniquingKeysWith: { a, _ in a })
    }

    private func cycle(of space: AccountSpace?) -> CoreLogic.Dashboard.Cycle {
        CoreLogic.Spaces.cycle(for: space, usual: snapshot.appState.cycle)
    }

    private func month(_ f: CoreLogic.Dashboard.MonthlyFlow, _ cycle: CoreLogic.Dashboard.Cycle) -> BridgeQueries.Month {
        .init(start: f.monthStart, end: CoreLogic.Dashboard.cycleStart(f.monthStart, cycle: cycle, offset: 1),
              income: f.income, expense: f.expense, net: f.income - f.expense)
    }

    private func connectionLines(now: Date) throws -> [BridgeQueries.ConnectionLine] {
        try ctx.fetch(FetchDescriptor<Connection>()).map { c in
            .init(id: c.id, institution: c.institutionName, connector: c.connector.rawValue, status: c.status.rawValue,
                  expiresAt: c.expiresAt,
                  daysUntilExpiry: c.expiresAt.map { Int(($0.timeIntervalSince(now) / 86_400).rounded(.down)) },
                  lastSyncAt: c.lastSyncAt, lastError: c.lastError,
                  accounts: c.accounts.filter { !$0.archived }.count)
        }
    }

    func line(_ t: Transaction, _ details: [UUID: BankDetail]) -> BridgeQueries.TxLine {
        let d = details[t.id]
        return .init(
            id: t.id, externalId: t.externalId, accountId: t.account?.id, account: t.account?.displayName,
            bookedAt: t.bookedAt, valueAt: t.valueAt, amount: t.amount, currency: t.currency, amountEur: t.amountEur,
            direction: t.direction, description: t.transactionDescription, counterparty: t.counterparty,
            category: t.category?.name, categorySource: t.categorySource, isTransfer: t.isTransfer,
            transferGroupId: t.transferGroup?.id,
            pairedTxId: t.transferGroup?.transactions.first { $0.id != t.id }?.id,
            routedFromTxId: t.routedFromTx?.id,
            mirrorTxIds: t.mirrors.isEmpty ? nil : t.mirrors.map(\.id),
            routeId: t.route?.id, sharedGroupId: t.sharedExpenseGroup?.id,
            bankCode: d?.code, creditor: d?.creditor, debtor: d?.debtor)
    }
}

public enum BridgeError: Error, CustomStringConvertible {
    case notFound(String)
    public var description: String {
        switch self { case .notFound(let what): "Not found: \(what)" }
    }
}


// Valuations and FX conversions carry more than two decimals; answers are in cents.
func toCents(_ value: Decimal) -> Decimal { rounded(value, places: 2) }

func rounded(_ value: Decimal, places: Int) -> Decimal {
    var input = value
    var output = Decimal()
    NSDecimalRound(&output, &input, places, .plain)
    return output
}
