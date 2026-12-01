import Foundation
import CryptoKit
import SwiftData
import CoreModel

extension CoreLogic {
    // A stock broker's history saved on an investment account (D20).
    public enum BrokerEvents {
        // The same row gets the same id on every device, so two devices saving it converge on
        // one CloudKit record instead of a duplicate, with no uniqueness constraint (D4). A
        // version 8 UUID from the first 16 bytes of SHA-256("BrokerEvent|<account id>|<import key>").
        public static func recordId(accountId: UUID, importKey: String) -> UUID {
            let digest = SHA256.hash(data: Data("BrokerEvent|\(accountId.uuidString)|\(importKey)".utf8))
            var b = Array(digest.prefix(16))
            b[6] = (b[6] & 0x0F) | 0x80
            b[8] = (b[8] & 0x3F) | 0x80
            return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                               b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
        }

        public enum MappingError: Error, Equatable, CustomStringConvertible {
            // Saved by a newer build; counting without it would be wrong.
            case unknownKind(String, importKey: String)
            // A non-euro amount or conversion fee without its ECB value.
            case missingRate(importKey: String)

            public var description: String {
                switch self {
                case let .unknownKind(kind, key): "Broker event \(key) is a \(kind), which this version doesn't know; update the app"
                case let .missingRate(key): "Broker event \(key) has no ECB rate for its non-euro amount"
                }
            }
        }

        // The account's events for the ledger, in the order the broker applied them. A euro amount
        // is its own EUR value; a conversion's fee in another currency is valued at the
        // conversion's rate (its non-euro currency per euro), in cents.
        @MainActor
        public static func events(for account: Account, in ctx: ModelContext) throws -> [Stocks.Event] {
            let accountId = account.id
            let saved = try ctx.fetch(FetchDescriptor<BrokerEvent>(predicate: #Predicate { $0.account?.id == accountId }))
            return Stocks.chronological(try saved.map(event(from:)))
        }

        private static func event(from e: BrokerEvent) throws -> Stocks.Event {
            guard let kind = BrokerEventKind(rawValue: e.kind) else {
                throw MappingError.unknownKind(e.kind, importKey: e.importKey)
            }
            let amountEur: Decimal
            if e.currency == "EUR" || e.amount == 0 {
                amountEur = e.amount
            } else if let eur = e.amountEur {
                amountEur = eur
            } else {
                throw MappingError.missingRate(importKey: e.importKey)
            }
            var feeEur: Decimal?
            if kind == .conversion, let fee = e.fee, fee != 0 {
                if (e.feeCurrency ?? e.counterCurrency) == "EUR" {
                    feeEur = fee
                } else if let rate = e.fxRateUsed, rate != 0 {
                    feeEur = Funds.cents(fee / rate)
                } else {
                    throw MappingError.missingRate(importKey: e.importKey)
                }
            }
            return Stocks.Event(
                kind: kind, occurredAt: e.occurredAt, instrumentKey: e.instrumentKey, ticker: e.ticker, isin: e.isin,
                name: e.name, units: e.units, amount: e.amount, currency: e.currency, amountEur: amountEur,
                counterAmount: e.counterAmount, counterCurrency: e.counterCurrency, fee: e.fee,
                feeCurrency: e.feeCurrency, feeEur: feeEur, withholdingTax: e.withholdingTax,
                withholdingCurrency: e.withholdingCurrency, importKey: e.importKey)
        }
    }
}
