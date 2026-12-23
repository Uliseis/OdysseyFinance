import Foundation
import SwiftData
import CoreModel

extension CoreLogic {
    // Ports lib/accounts.ts balance computation. Three shapes per account:
    //  - anchor set        ⇒ anchor + Σ(tx since anchorAt)
    //  - manual (no conn)  ⇒ manualOpeningBalance + Σ(all tx)
    //  - connected, no anchor ⇒ the bank-reported `balance`
    // EUR variants divide native amounts by the currency's latest rate (EUR ⇒ 1).
    public enum Accounts {
        public static func isManual(_ account: Account) -> Bool {
            account.connection == nil
        }

        public static func hasAnchor(_ account: Account) -> Bool {
            account.balanceAnchor != nil && account.balanceAnchorAt != nil
        }

        @MainActor
        public static func rateFor(_ currency: String, in ctx: ModelContext) throws -> Decimal {
            (try FX.getRate(date: .now, currency: currency, in: ctx)) ?? 1
        }

        @MainActor
        public static func computeEurBalances(
            _ rows: [Account], in ctx: ModelContext
        ) throws -> [UUID: Decimal] {
            var out: [UUID: Decimal] = [:]
            for a in rows {
                let rate = try rateFor(a.currency, in: ctx)
                guard rate != 0 else { out[a.id] = 0; continue }
                if hasAnchor(a), let since = a.balanceAnchorAt {
                    let anchor = (a.balanceAnchor ?? 0) / rate
                    out[a.id] = anchor + sumEur(a, since: since, in: ctx)
                } else if isManual(a) {
                    let opening = (a.manualOpeningBalance ?? 0) / rate
                    out[a.id] = opening + sumEur(a, in: ctx)
                } else {
                    out[a.id] = (a.balance ?? 0) / rate
                }
            }
            return out
        }

        // What an account is worth on screen. An investment account is valued, not ledgered:
        // its transactions are money moved in and out, so their sum is not what it holds. Uses
        // the Investments tab's figure so the two tabs can't disagree; the ledger stands in
        // until there's a reading.
        @MainActor
        public static func displayBalancesEur(
            _ rows: [Account], in ctx: ModelContext
        ) throws -> [UUID: Decimal] {
            var out = try computeEurBalances(rows, in: ctx)
            let invested = rows.filter { $0.group?.kind == .investment }
            guard !invested.isEmpty else { return out }
            for (id, metrics) in try Investments.loadMetrics(for: invested, in: ctx) {
                if let value = metrics.valueEur { out[id] = value }
            }
            return out
        }

        // Native-currency balances. Connected-no-anchor accounts with a nil bank balance
        // are omitted (parity with the TS `else if a.balance != null`).
        @MainActor
        public static func computeNativeBalances(
            _ rows: [Account], in ctx: ModelContext
        ) -> [UUID: Decimal] {
            var out: [UUID: Decimal] = [:]
            for a in rows {
                if hasAnchor(a), let since = a.balanceAnchorAt {
                    out[a.id] = (a.balanceAnchor ?? 0) + sumNative(a, since: since, in: ctx)
                } else if isManual(a) {
                    out[a.id] = (a.manualOpeningBalance ?? 0) + sumNative(a, in: ctx)
                } else if let balance = a.balance {
                    out[a.id] = balance
                }
            }
            return out
        }

        // MARK: - Helpers

        // Asked per account that is summed, so accounts showing the bank's balance load nothing.
        @MainActor
        private static func ledger(
            _ account: Account, since: Date, in ctx: ModelContext
        ) -> [Transaction] {
            let id = account.id
            var rows = FetchDescriptor<Transaction>(
                predicate: #Predicate { $0.account?.id == id && $0.bookedAt >= since })
            rows.propertiesToFetch = [\.amount, \.amountEur]
            return (try? ctx.fetch(rows)) ?? []
        }

        @MainActor
        private static func sumEur(_ a: Account, since: Date = .distantPast, in ctx: ModelContext) -> Decimal {
            ledger(a, since: since, in: ctx).reduce(Decimal(0)) { $0 + ($1.amountEur ?? 0) }
        }

        @MainActor
        private static func sumNative(_ a: Account, since: Date = .distantPast, in ctx: ModelContext) -> Decimal {
            ledger(a, since: since, in: ctx).reduce(Decimal(0)) { $0 + $1.amount }
        }
    }
}
