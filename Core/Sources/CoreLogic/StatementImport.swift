import Foundation
import SwiftData
import CoreModel

extension CoreLogic {
    // Monthly statement import for a manual card account (Revolut or Amex CSV), and the older
    // history of a bank-fed one (Abanca CSV, `importHistory`). For a card, rows the user
    // already quick-added during the month are matched by content — same amount, within
    // matchWindow — and upgraded to the statement's externalId, so the next import is a plain
    // id dedupe and the user's merchant naming and category survive. Only genuinely new
    // charges are inserted.
    public enum StatementImport {
        public struct Summary: Equatable, Sendable {
            public var parsed = 0
            public var inserted = 0
            public var matchedManual = 0
            public var skippedDuplicate = 0
            public var skippedTransfers = 0
            public var categorized = 0
            public var skippedNotCompleted = 0
            public var errors: [String] = []
            public var unmatched: [Unmatched] = []
            public init() {}
        }

        // A quick-add inside the statement's span that no statement row claimed: a pre-tip
        // amount, a released hold, a mistaken tap. Left alone it drifts the balance forever.
        public struct Unmatched: Equatable, Sendable {
            public let id: UUID
            public let bookedAt: Date
            public let amount: Decimal
            public let description: String?
        }

        public enum ImportError: Error, Equatable {
            case notManualAccount
            case archived
            case notBankAccount
            case otherAccount
            case noOverlap
        }

        public static let matchWindow: TimeInterval = 3 * 86_400
        // Auto-recurring rows are booked on the expected day; the real charge wanders ~5 days.
        public static let recurringMatchWindow: TimeInterval = 7 * 86_400
        // A card payment books at the paying bank and at the issuer a few business days apart.
        public static let paymentMatchWindow: TimeInterval = 7 * 86_400
        // Quick-add rows and screenshot-sourced rows are the only ones a statement can supersede.
        static let matchablePrefixes = ["manual-tx:", "revolutshot:", Automations.recurringPrefix]

        @MainActor @discardableResult
        public static func importCSV(
            _ text: String, into account: Account, in ctx: ModelContext, now: Date = .now
        ) throws -> Summary {
            guard !account.archived else { throw ImportError.archived }
            let parsed = try StatementCSV.parse(text)
            if parsed.format == .abanca { return try importHistory(parsed, into: account, in: ctx, now: now) }
            guard CoreLogic.Accounts.isManual(account) else { throw ImportError.notManualAccount }

            var summary = Summary()
            summary.parsed = parsed.rows.count + parsed.skippedTransfers + parsed.skippedNotCompleted
            summary.skippedTransfers = parsed.skippedTransfers
            summary.skippedNotCompleted = parsed.skippedNotCompleted
            summary.errors = parsed.errors

            let accountId = account.id
            let existing = try ctx.fetch(FetchDescriptor<Transaction>(
                predicate: #Predicate { $0.account?.id == accountId }))
            let known = Set(existing.map(\.externalId))
            var fresh: [StatementCSV.Row] = []
            for row in parsed.rows {
                if known.contains(row.externalId) { summary.skippedDuplicate += 1 } else { fresh.append(row) }
            }
            // Revolut flags its top-ups by type. Amex rows have no type. Its direct debit is dated
            // days before the bank takes it, so with a route paying this card the row is the
            // route's to book. Any other payment is recognised by a mirror already here.
            if parsed.format == .amex {
                if try ctx.fetch(FetchDescriptor<TransferRoute>()).contains(where: {
                    $0.enabled && $0.targetAccount?.id == accountId
                }) {
                    let count = fresh.count
                    fresh.removeAll { $0.amount > 0 && $0.description == AmexCSV.directDebit }
                    summary.skippedTransfers += count - fresh.count
                }
                var mirrors = existing.filter { $0.amount > 0 && $0.externalId.hasPrefix(TransferRoutes.mirrorPrefix) }
                fresh.removeAll { row in
                    guard row.amount > 0, let m = mirrors.firstIndex(where: {
                        $0.amount == row.amount && abs($0.bookedAt.timeIntervalSince(row.startedAt)) <= paymentMatchWindow
                    }) else { return false }
                    mirrors.remove(at: m)
                    summary.skippedTransfers += 1
                    return true
                }
            }

            // Nearest-in-time pairs first, globally, so a charge two days off can't steal the
            // candidate that belongs to an identical charge two hours off.
            let candidates = existing.filter { tx in
                matchablePrefixes.contains { tx.externalId.hasPrefix($0) }
            }
            var pairs: [(distance: TimeInterval, row: Int, candidate: Int)] = []
            for (r, row) in fresh.enumerated() {
                for (c, tx) in candidates.enumerated() where tx.amount == row.amount {
                    let distance = abs(tx.bookedAt.timeIntervalSince(row.startedAt))
                    let window = tx.externalId.hasPrefix(Automations.recurringPrefix) ? recurringMatchWindow : matchWindow
                    if distance <= window { pairs.append((distance, r, c)) }
                }
            }
            pairs.sort { $0.distance < $1.distance }
            var usedRows = Set<Int>()
            var usedCandidates = Set<Int>()
            for pair in pairs where !usedRows.contains(pair.row) && !usedCandidates.contains(pair.candidate) {
                usedRows.insert(pair.row)
                usedCandidates.insert(pair.candidate)
                let tx = candidates[pair.candidate]
                let row = fresh[pair.row]
                tx.externalId = row.externalId
                // The statement date decides which side of the balance anchor the charge falls,
                // unless it is only a day: then the quick-add's tap time is the better clock.
                if !row.dateOnly { tx.bookedAt = row.startedAt }
                if let completed = row.completedAt { tx.valueAt = completed }
                tx.updatedAt = now
                summary.matchedManual += 1
            }
            // Upper bound backs off by the match window: a charge Revolut still lists as
            // PENDING at export time is skipped by the parser, so its quick-add is not a ghost yet.
            if let first = parsed.rows.map(\.startedAt).min(), let last = parsed.rows.map(\.startedAt).max(),
               first.addingTimeInterval(-86_400) <= last.addingTimeInterval(-matchWindow) {
                let span = first.addingTimeInterval(-86_400)...last.addingTimeInterval(-matchWindow)
                summary.unmatched = candidates.indices
                    .filter { !usedCandidates.contains($0) && span.contains(candidates[$0].bookedAt) }
                    .map { let tx = candidates[$0]
                        return Unmatched(id: tx.id, bookedAt: tx.bookedAt, amount: tx.amount,
                                         description: tx.transactionDescription) }
                    .sorted { $0.bookedAt < $1.bookedAt }
            }

            try insert(fresh.indices.filter { !usedRows.contains($0) }.map { fresh[$0] }, into: account, in: ctx, now: now, &summary)
            return summary
        }

        // What a bank's feed is too young to give: the statement's rows from before the first day
        // the feed covers. From that day on the bank is the authority, and never before it, so a
        // sync that reaches further back adds nothing twice.
        @MainActor
        private static func importHistory(
            _ parsed: StatementCSV.Parsed, into account: Account, in ctx: ModelContext, now: Date
        ) throws -> Summary {
            guard !CoreLogic.Accounts.isManual(account) else { throw ImportError.notBankAccount }
            guard let iban = parsed.iban, iban == account.iban else { throw ImportError.otherAccount }
            let accountId = account.id
            let existing = try ctx.fetch(FetchDescriptor<Transaction>(
                predicate: #Predicate { $0.account?.id == accountId }))
            let fed = existing.filter { !$0.externalId.hasPrefix(AbancaCSV.prefix) }
            // The first day the bank gives has to be in the file, or there could be a hole between them.
            guard let since = historyUntil(of: account) ?? fed.map(\.bookedAt).min(),
                  let joint = fed.filter({ $0.bookedAt >= since }).min(by: { $0.bookedAt < $1.bookedAt }),
                  parsed.rows.contains(where: { $0.startedAt == joint.bookedAt && $0.amount == joint.amount })
            else { throw ImportError.noOverlap }

            let known = Set(existing.map(\.externalId))
            let fresh = parsed.rows.filter { $0.startedAt < since && !known.contains($0.externalId) }
            var summary = Summary()
            summary.parsed = parsed.rows.count
            summary.skippedDuplicate = parsed.rows.count - fresh.count

            var meta = metadata(account)
            meta[historyUntilKey] = iso.string(from: since)
            meta["fullSyncRequested"] = nil
            meta["historyRefusedAt"] = nil
            account.metadataJSON = try JSONSerialization.data(withJSONObject: meta)
            try insert(fresh, into: account, in: ctx, now: now, &summary)
            return summary
        }

        private static let historyUntilKey = "historyUntil"
        nonisolated(unsafe) private static let iso = ISO8601DateFormatter()

        // The first day the bank's feed covers, once a statement gave what came before.
        static func historyUntil(of account: Account) -> Date? {
            (metadata(account)[historyUntilKey] as? String).flatMap(iso.date(from:))
        }

        private static func metadata(_ account: Account) -> [String: Any] {
            account.metadataJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        }

        @MainActor
        private static func insert(
            _ rows: [StatementCSV.Row], into account: Account, in ctx: ModelContext, now: Date, _ summary: inout Summary
        ) throws {
            let isEur = account.currency.uppercased() == "EUR"
            var insertedIds: [UUID] = []
            for row in rows {
                let tx = Transaction(
                    account: account,
                    externalId: row.externalId,
                    bookedAt: row.startedAt,
                    valueAt: row.completedAt,
                    amount: row.amount,
                    currency: account.currency,
                    amountEur: isEur ? row.amount : nil,
                    fxRateUsed: isEur ? 1 : nil,
                    direction: row.amount < 0 ? .debit : .credit,
                    description: row.description,
                    categorySource: .bank,
                    createdAt: now)
                ctx.insert(tx)
                insertedIds.append(tx.id)
            }
            summary.inserted = insertedIds.count
            try ctx.saveTouchingChanges()
            if !insertedIds.isEmpty {
                summary.categorized = try Categorize.applyRulesToTransactions(in: ctx, txIds: insertedIds).updated
            }
        }

        @MainActor
        public static func deleteUnmatched(ids: [UUID], in ctx: ModelContext) throws {
            let wanted = Set(ids)
            for tx in try ctx.fetch(FetchDescriptor<Transaction>()) where wanted.contains(tx.id) {
                try Transactions.delete(tx, in: ctx)
            }
        }
    }
}
