import Foundation
import SwiftData
import CoreModel

extension CoreLogic {
    public enum Transfers {
        public static let defaultLookbackDays = 30
        public static let pairWindowDays = 3
        public static let eurTolerance: Decimal = Decimal(string: "0.01")!

        public struct DetectResult: Equatable, Sendable {
            public let scanned: Int
            public let matched: Int
        }

        @MainActor
        public static func detect(
            in ctx: ModelContext,
            sinceDays: Int? = nil,
            txIds: [UUID]? = nil
        ) throws -> DetectResult {
            let lookback = sinceDays ?? defaultLookbackDays
            let cutoff = Date().addingTimeInterval(-Double(lookback) * 86_400)

            let raw: [Transaction]
            if let ids = txIds, !ids.isEmpty {
                let idSet = Set(ids)
                raw = try ctx.fetch(FetchDescriptor<Transaction>(
                    predicate: #Predicate {
                        idSet.contains($0.id) &&
                        $0.amountEur != nil &&
                        $0.sharedExpenseGroup == nil
                    }
                ))
            } else {
                raw = try ctx.fetch(FetchDescriptor<Transaction>(
                    predicate: #Predicate {
                        $0.bookedAt >= cutoff &&
                        $0.amountEur != nil &&
                        $0.sharedExpenseGroup == nil
                    }
                ))
            }

            let candidates: [Candidate] = raw.compactMap { tx in
                guard let amount = tx.amountEur else { return nil }
                return Candidate(tx: tx, amountAbs: abs(amount))
            }

            let debits = candidates.filter { $0.tx.direction == .debit && !$0.tx.isTransfer }
            let credits = candidates.filter { $0.tx.direction == .credit && !$0.tx.isTransfer }
            if debits.isEmpty || credits.isEmpty {
                return DetectResult(scanned: candidates.count, matched: 0)
            }

            var claimed = Set<UUID>()
            var pairs: [(Candidate, Candidate)] = []
            let windowSeconds = Double(pairWindowDays) * 86_400

            for debit in debits {
                if claimed.contains(debit.tx.id) { continue }
                if debit.tx.categorySource == .manual { continue }
                let partners = credits.filter { c in
                    if claimed.contains(c.tx.id) { return false }
                    if c.tx.account?.id == debit.tx.account?.id { return false }
                    if c.tx.account?.space?.id != debit.tx.account?.space?.id { return false }
                    if c.tx.categorySource == .manual { return false }
                    if abs(c.amountAbs - debit.amountAbs) > eurTolerance { return false }
                    let diff = abs(c.tx.bookedAt.timeIntervalSince(debit.tx.bookedAt))
                    return diff <= windowSeconds
                }
                if partners.count == 1 {
                    let partner = partners[0]
                    claimed.insert(debit.tx.id)
                    claimed.insert(partner.tx.id)
                    pairs.append((debit, partner))
                }
            }

            if pairs.isEmpty { return DetectResult(scanned: candidates.count, matched: 0) }

            var matched = 0
            for (a, b) in pairs {
                let group: TransferGroup
                if let g = a.tx.transferGroup ?? b.tx.transferGroup {
                    group = g
                } else {
                    group = TransferGroup(pairedAt: .now)
                    ctx.insert(group)
                }
                for tx in [a.tx, b.tx] {
                    tx.isTransfer = true
                    tx.transferGroup = group
                }
                matched += 2
            }
            try ctx.saveTouchingChanges()
            return DetectResult(scanned: candidates.count, matched: matched)
        }

        public struct RepairResult: Equatable, Sendable {
            public var groupsBroken: Int
            public var txsUnflagged: Int
            public var mirrorsDeleted: Int
            public var orphansFixed: Int
        }

        @MainActor
        public static func repairGroups(
            in ctx: ModelContext,
            accountId: UUID? = nil
        ) throws -> RepairResult {
            let plan = try repairPlan(in: ctx, accountId: accountId)
            var result = RepairResult(
                groupsBroken: plan.broken.count, txsUnflagged: 0,
                mirrorsDeleted: 0, orphansFixed: plan.orphans.count
            )
            for t in (plan.broken + plan.orphans).joined() {
                t.isTransfer = false
                t.transferGroup = nil
                result.txsUnflagged += 1
            }
            for (mirror, _) in plan.mirrors {
                ctx.delete(mirror)
                result.mirrorsDeleted += 1
            }
            for (_, source) in plan.mirrors {
                source.isTransfer = false
                source.transferGroup = nil
            }

            try ctx.saveTouchingChanges()
            return result
        }

        // What repairGroups would change, found without changing anything. `archiving` reads
        // that account as archived already, so the archive warning previews exactly what
        // setArchived breaks.
        struct RepairPlan {
            var broken: [[Transaction]] = []
            var orphans: [[Transaction]] = []
            var mirrors: [(mirror: Transaction, source: Transaction)] = []
        }

        @MainActor
        static func repairPlan(
            in ctx: ModelContext,
            accountId: UUID?,
            archiving: UUID? = nil
        ) throws -> RepairPlan {
            var plan = RepairPlan()
            func isArchived(_ account: Account?) -> Bool {
                guard let account else { return false }
                return account.archived || account.id == archiving
            }

            let seedTxs: [Transaction]
            if let accID = accountId {
                seedTxs = try ctx.fetch(FetchDescriptor<Transaction>(
                    predicate: #Predicate {
                        $0.account?.id == accID && $0.transferGroup != nil
                    }
                ))
            } else {
                seedTxs = try ctx.fetch(FetchDescriptor<Transaction>(
                    predicate: #Predicate { $0.transferGroup != nil }
                ))
            }
            let groupIds = Set(seedTxs.compactMap { $0.transferGroup?.id })

            let allMembers: [Transaction]
            if groupIds.isEmpty {
                allMembers = []
            } else if accountId == nil {
                allMembers = seedTxs
            } else {
                let everyWithGroup = try ctx.fetch(FetchDescriptor<Transaction>(
                    predicate: #Predicate { $0.transferGroup != nil }
                ))
                allMembers = everyWithGroup.filter {
                    guard let g = $0.transferGroup else { return false }
                    return groupIds.contains(g.id)
                }
            }

            var byGroup: [UUID: [Transaction]] = [:]
            for m in allMembers {
                if let g = m.transferGroup { byGroup[g.id, default: []].append(m) }
            }

            for (_, group) in byGroup {
                let spaces = Set(group.map { $0.account?.space?.id })
                let anyArchived = group.contains { isArchived($0.account) }
                let hasMirror = group.contains { $0.routedFromTx != nil }
                if spaces.count > 1 || anyArchived {
                    plan.broken.append(group)
                    continue
                }
                if group.count < 2 && !hasMirror {
                    plan.orphans.append(group)
                }
            }

            let mirrorCandidates: [Transaction]
            if let accID = accountId {
                let allMirrors = try ctx.fetch(FetchDescriptor<Transaction>(
                    predicate: #Predicate { $0.routedFromTx != nil }
                ))
                mirrorCandidates = allMirrors.filter {
                    $0.account?.id == accID || $0.routedFromTx?.account?.id == accID
                }
            } else {
                mirrorCandidates = try ctx.fetch(FetchDescriptor<Transaction>(
                    predicate: #Predicate { $0.routedFromTx != nil }
                ))
            }

            for m in mirrorCandidates {
                guard let s = m.routedFromTx else { continue }
                let mirrorSpace = m.account?.space?.id
                let sourceSpace = s.account?.space?.id
                let crossSpace = mirrorSpace != sourceSpace
                let mirrorOK = CoreLogic.AccountStatus.isUsableForTransfers(m.account) && !isArchived(m.account)
                let sourceOK = CoreLogic.AccountStatus.isUsableForTransfers(s.account) && !isArchived(s.account)
                if crossSpace || !mirrorOK || !sourceOK {
                    plan.mirrors.append((m, s))
                }
            }
            return plan
        }

        private struct Candidate {
            let tx: Transaction
            let amountAbs: Decimal
        }

        // MARK: - Manual pair / unpair (ports pair-transfer + the tx PATCH isTransfer paths)

        public enum PairError: Swift.Error, Equatable {
            case sameTransaction
            case notOneDebitOneCredit
            case accountArchived
            case differentSpace
            case inSharedExpenseGroup
            case isRoutedMirror
            case missingEurAmount
            case amountsDiffer
        }

        // Manually pair exactly one debit + one credit into a transfer group. The group's
        // Both legs of a move between two accounts the bank can't see, created and paired in
        // one step. Needed wherever a single external transfer is split internally afterwards:
        // money arrives at a broker's cash account and is then allocated between, say, a fund
        // account and a pension wrapper, and only the arrival has a bank row.
        //
        // Booking it as a transfer means the debit lowers the source's cost basis by exactly
        // what it raises the target's, so nothing is invented or lost. Set `isDistribution` to
        // book it as income (rent, dividends) instead of a capital move.
        @MainActor @discardableResult
        public static func createInternalTransfer(
            from source: Account,
            to target: Account,
            amountEur: Decimal,
            bookedAt: Date = .now,
            note: String? = nil,
            category: CoreModel.Category? = nil,
            in ctx: ModelContext,
            now: Date = .now
        ) throws -> TransferGroup {
            guard source.id != target.id else { throw PairError.sameTransaction }
            guard amountEur > 0 else { throw Transactions.MutationError.amountMustBePositive }
            guard !source.archived, !target.archived else { throw PairError.accountArchived }
            guard source.space?.id == target.space?.id else { throw PairError.differentSpace }
            try Categories.requireSide(category, business: Categories.isBusiness(source))

            let group = TransferGroup()
            ctx.insert(group)
            let label = note?.trimmingCharacters(in: .whitespacesAndNewlines)
            let description = (label?.isEmpty == false)
                ? label! : "\(source.displayName) → \(target.displayName)"
            let shared = UUID().uuidString

            for (account, signed, direction) in [
                (source, -amountEur, TxDirection.debit),
                (target, amountEur, TxDirection.credit),
            ] {
                let tx = Transaction(
                    account: account,
                    externalId: "internal-transfer:\(shared):\(direction.rawValue)",
                    bookedAt: bookedAt,
                    amount: signed,
                    currency: "EUR",
                    amountEur: signed,
                    fxRateUsed: 1,
                    direction: direction,
                    description: description,
                    counterparty: account.id == source.id
                        ? target.displayName : source.displayName,
                    category: category,
                    categorySource: category == nil ? .bank : .manual,
                    isTransfer: true,
                    transferGroup: group,
                    createdAt: now)
                ctx.insert(tx)
            }
            try ctx.saveTouchingChanges()
            return group
        }

        public static let internalPrefix = "internal-transfer:"

        public struct RepeatSuggestion: Equatable, Sendable {
            public let sourceId: UUID
            public let sourceName: String
            public let amountEur: Decimal
            public let lastBookedAt: Date
        }

        // The last move made into this account, offered so a recurring one is a single tap.
        // Read from history rather than stored on the account: a persisted "funded from" link
        // is one more thing to keep in step with archives, deletions and sync, and it would
        // say nothing this doesn't already know.
        @MainActor
        public static func lastInternalTransfer(
            into account: Account, in ctx: ModelContext
        ) throws -> RepeatSuggestion? {
            let accountId = account.id
            let credits = try ctx.fetch(FetchDescriptor<Transaction>(
                predicate: #Predicate {
                    $0.account?.id == accountId && $0.transferGroup != nil
                },
                sortBy: [SortDescriptor(\.bookedAt, order: .reverse)]
            ))
            for credit in credits where credit.direction == .credit
                && credit.externalId.hasPrefix(internalPrefix) {
                guard let peers = credit.transferGroup?.transactions else { continue }
                guard let debit = peers.first(where: {
                    $0.id != credit.id && $0.direction == .debit
                }), let source = debit.account, !source.archived else { continue }
                return RepeatSuggestion(
                    sourceId: source.id, sourceName: source.displayName,
                    amountEur: abs(credit.amountEur ?? 0), lastBookedAt: credit.bookedAt)
            }
            return nil
        }

        // pairedAt stays nil (nil = manually grouped; auto-paired groups carry a timestamp).
        @MainActor @discardableResult
        public static func pairManual(
            _ first: Transaction, _ second: Transaction, in ctx: ModelContext
        ) throws -> TransferGroup {
            let (debit, credit) = try validateManualPair(first, second)

            let group: TransferGroup
            if let existing = first.transferGroup ?? second.transferGroup {
                group = existing
            } else {
                group = TransferGroup()
                ctx.insert(group)
            }
            for tx in [debit, credit] {
                tx.isTransfer = true
                tx.transferGroup = group
            }
            try ctx.saveTouchingChanges()
            return group
        }

        // Would pairManual accept this pair? Lets a picker offer only valid partners.
        public static func canPairManual(_ first: Transaction, _ second: Transaction) -> Bool {
            (try? validateManualPair(first, second)) != nil
        }

        private static func validateManualPair(
            _ first: Transaction, _ second: Transaction
        ) throws -> (debit: Transaction, credit: Transaction) {
            guard first.id != second.id else { throw PairError.sameTransaction }
            let pair = [first, second]
            guard let debit = pair.first(where: { $0.direction == .debit }),
                  let credit = pair.first(where: { $0.direction == .credit }) else {
                throw PairError.notOneDebitOneCredit
            }
            guard !(debit.account?.archived ?? false), !(credit.account?.archived ?? false) else {
                throw PairError.accountArchived
            }
            guard debit.account?.space?.id == credit.account?.space?.id else {
                throw PairError.differentSpace
            }
            guard debit.sharedExpenseGroup == nil, credit.sharedExpenseGroup == nil else {
                throw PairError.inSharedExpenseGroup
            }
            guard debit.routedFromTx == nil, credit.routedFromTx == nil else {
                throw PairError.isRoutedMirror
            }
            guard let debitEur = debit.amountEur, let creditEur = credit.amountEur else {
                throw PairError.missingEurAmount
            }
            guard abs(abs(debitEur) - abs(creditEur)) <= eurTolerance else {
                throw PairError.amountsDiffer
            }
            return (debit, credit)
        }

        // Undo a transfer: delete routed mirrors from the source side; otherwise clear the
        // whole group (or just this row if it stands alone).
        @MainActor
        public static func unpair(_ tx: Transaction, in ctx: ModelContext) throws {
            if !tx.mirrors.isEmpty {
                _ = try TransferRoutes.removeMirror(forSource: tx.id, in: ctx)
                return
            }
            if let source = tx.routedFromTx {
                _ = try TransferRoutes.removeMirror(forSource: source.id, in: ctx)
                return
            }
            if let group = tx.transferGroup {
                let gid = group.id
                let members = try ctx.fetch(FetchDescriptor<Transaction>(
                    predicate: #Predicate { $0.transferGroup?.id == gid }
                ))
                for m in members {
                    m.isTransfer = false
                    m.transferGroup = nil
                }
                // Unlike the web (bare UUID column), the group is a real synced record —
                // leaving it orphaned would accumulate CloudKit rows forever.
                ctx.delete(group)
                try ctx.saveTouchingChanges()
                return
            }
            tx.isTransfer = false
            tx.transferGroup = nil
            try ctx.saveTouchingChanges()
        }

        // Read model for the Transfers screen (iOS-only surface; the web shows transfers
        // inline in the transactions list). Legs are debit-first so "from → to" reads off
        // the leg order; listings sort by most recent leg.
        public struct GroupListing: Identifiable {
            public let group: TransferGroup
            public let legs: [Transaction]
            public let latestAt: Date
            public var id: UUID { group.id }
        }

        @MainActor
        public static func listGroups(in ctx: ModelContext) throws -> [GroupListing] {
            let groups = try ctx.fetch(FetchDescriptor<TransferGroup>())
            return groups.map { group in
                let legs = group.transactions.sorted { lhs, rhs in
                    if lhs.direction != rhs.direction { return lhs.direction == .debit }
                    return lhs.bookedAt < rhs.bookedAt
                }
                let latest = legs.map(\.bookedAt).max() ?? group.createdAt
                return GroupListing(group: group, legs: legs, latestAt: latest)
            }
            .sorted { $0.latestAt > $1.latestAt }
        }
    }
}
