import Foundation
import CoreModel

extension CoreLogic {
    // Where a Trading 212 account's P&L comes from, exact to the cent (D22):
    //   P&L = U + R + D + I − F + X + P + E
    // unrealised, realised (both first in first out), dividends, interest, fees, the currency
    // effect of the non-euro wallets, the paid-in difference, and what isn't explained. E is the
    // value check plus the cash check; it is 0.00 exactly when the data is complete and consistent.
    // Every term is a sum of cents, so the identity holds by construction. docs/ARCHITECTURE.md
    // has the definitions.
    public enum Trading212Reconciliation {
        // The latest Trading 212 valuation, for an account with no positions reading yet.
        public struct Valuation: Equatable, Sendable {
            public let asOf: Date
            public let marketValueEur: Decimal
            public let cashValueEur: Decimal?

            public init(asOf: Date, marketValueEur: Decimal, cashValueEur: Decimal?) {
                self.asOf = asOf
                self.marketValueEur = marketValueEur
                self.cashValueEur = cashValueEur
            }
        }

        public enum Check: String, Codable, Sendable {
            // The latest valuation isn't the value this reading gives.
            case value
            // The summary's total disagrees with its positions plus cash. Shown, not summed: the
            // account's value comes from the positions.
            case readings
            // The broker's cash isn't what the history leaves in the wallets: history missing or wrong.
            case cash
            // Net paid in per the broker isn't the app's cost basis: a deposit in transit or a
            // transfer leg missing from the ledger.
            case paidIn
            // A stock's first-in-first-out units aren't the reading's quantity. Shown, not summed.
            case units
        }

        public struct UnitsCheck: Equatable, Sendable {
            public let instrumentKey: String
            public let ledgerUnits: Decimal
            public let readingUnits: Decimal

            public var matches: Bool { ledgerUnits == readingUnits }
        }

        public struct StockLine: Equatable, Sendable {
            public let position: Stocks.Position
            // The reading's value in cents, 0 for a stock it doesn't list; nil without a reading.
            public let valueEur: Decimal?

            public var unrealisedEur: Decimal? { valueEur.map { $0 - position.costEur } }
        }

        public struct Breakdown: Equatable, Sendable {
            public enum Mode: String, Codable, Sendable {
                // Per stock, from a positions reading.
                case reading
                // From the latest Trading 212 valuation: positions are its market value less its cash.
                case account
            }

            public let mode: Mode
            // Events up to this instant count.
            public let asOf: Date
            // The P&L the account's header shows.
            public let pnlEur: Decimal
            public let unrealisedEur: Decimal
            public let realisedEur: Decimal
            public let dividendsEur: Decimal
            public let interestEur: Decimal
            // Positive for fees paid.
            public let feesEur: Decimal
            public let currencyEur: Decimal
            // netPaidInEur − costBasisEur.
            public let paidInEur: Decimal
            public let notExplainedEur: Decimal
            public let netPaidInEur: Decimal
            public let costBasisEur: Decimal
            // These two add up to notExplainedEur.
            public let valueCheckEur: Decimal
            public let cashCheckEur: Decimal
            // A non-euro wallet holds cash, valued at the latest ECB rate, so the cash check also
            // carries the difference from Trading 212's own rate.
            public let cashCheckIncludesRateDifference: Bool
            // nil without a reading.
            public let readingsCheckEur: Decimal?
            public let units: [UnitsCheck]
            // Every stock traded or listed in the reading, by instrument key.
            public let stocks: [StockLine]
            // Each wallet in its own currency, and in euros.
            public let wallets: [String: Decimal]
            public let walletsEur: [String: Decimal]
            // The ECB rate each non-euro wallet holding cash was valued at.
            public let ratesUsed: [String: EcbRate]

            public var explainedEur: Decimal {
                unrealisedEur + realisedEur + dividendsEur + interestEur - feesEur + currencyEur + paidInEur
            }

            public var failing: [Check] {
                var out: [Check] = []
                if valueCheckEur != 0 { out.append(.value) }
                if let readings = readingsCheckEur, readings != 0 { out.append(.readings) }
                if cashCheckEur != 0 { out.append(.cash) }
                if paidInEur != 0 { out.append(.paidIn) }
                if units.contains(where: { !$0.matches }) { out.append(.units) }
                return out
            }

            // Everything explained and paid in as the app has it. The readings and units checks are
            // diagnostics: they can fail while the P&L still adds up.
            public var addsUp: Bool { notExplainedEur == 0 && paidInEur == 0 }

            // The refresh recorded the summary's total because the positions and cash missed it by
            // too much, so the value check is exactly the readings check.
            public var valueIsSummaryTotal: Bool {
                mode == .reading && valueCheckEur != 0 && readingsCheckEur == valueCheckEur
            }
        }

        public enum Problem: Error, Equatable, CustomStringConvertible {
            case noValue
            case noCash
            // A wallet holds this currency and no ECB rate is known for it.
            case missingRate(String)

            public var description: String {
                switch self {
                case .noValue: "There is no Trading 212 reading or valuation to compare with"
                case .noCash: "The latest Trading 212 valuation has no cash figure"
                case .missingRate(let currency): "No ECB reference rate for \(currency) from the week up to this reading to value that wallet's cash"
                }
            }
        }

        // Each currency's last ECB reference rate (currency per euro) published on or before `day`,
        // and no more than a week older: the rate a wallet's cash is valued at. A currency without
        // one is left out, never filled from an older rate.
        public static func walletRates(_ published: [EcbRate], for currencies: Set<String>, on day: Date) -> [String: EcbRate] {
            let last = Funds.dayStart(day)
            let first = last.addingTimeInterval(-Double(Funds.priceMaxAgeDays) * 86_400)
            var out: [String: EcbRate] = [:]
            for rate in published where currencies.contains(rate.currency) && rate.date >= first && rate.date <= last {
                if out[rate.currency].map({ $0.date < rate.date }) ?? true { out[rate.currency] = rate }
            }
            return out
        }

        // A reading wins over the valuation. `rates` (from walletRates) are needed only for
        // non-euro wallets that hold cash.
        public static func breakdown(
            events: [Stocks.Event], reading: T212Reading?, valuation: Valuation?,
            pnlEur: Decimal, costBasisEur: Decimal, rates: [String: EcbRate]
        ) throws -> Breakdown {
            let asOf: Date
            if let reading { asOf = reading.takenAt } else if let valuation { asOf = valuation.asOf } else { throw Problem.noValue }
            let counted = events.filter { $0.occurredAt <= asOf }
            let ledger = try Stocks.ledger(counted)

            var walletsEur: [String: Decimal] = [:]
            var ratesUsed: [String: EcbRate] = [:]
            for (currency, balance) in ledger.wallets {
                if currency == "EUR" || balance == 0 { walletsEur[currency] = balance; continue }
                guard let rate = rates[currency], rate.rate != 0 else { throw Problem.missingRate(currency) }
                walletsEur[currency] = Funds.cents(balance / rate.rate)
                ratesUsed[currency] = rate
            }

            var dividends: Decimal = 0, interest: Decimal = 0, fees: Decimal = 0, netPaidIn: Decimal = 0
            // What the non-euro wallets returned in euros, less the euro value of what they were used
            // for or earned at each day's ECB rate: their cash now, every euro leg of a conversion,
            // the conversion fees (counted under fees), less each non-euro event's EUR amount.
            var currency = walletsEur.filter { $0.key != "EUR" }.values.reduce(0, +)
            for e in counted {
                switch e.kind {
                case .dividend: dividends += e.amountEur
                case .interest: interest += e.amountEur
                case .fee: fees -= e.amountEur
                case .deposit, .withdrawal: netPaidIn += e.amountEur
                case .conversion:
                    let fee = e.feeEur ?? 0
                    fees -= fee
                    currency += (e.currency == "EUR" ? e.amount : 0)
                        + (e.counterCurrency == "EUR" ? e.counterAmount ?? 0 : 0) - fee
                    continue
                case .buy, .sell, .splitClose, .splitOpen: break
                }
                if e.currency != "EUR" { currency -= e.amountEur }
            }
            let realised = ledger.sales.reduce(0) { $0 + $1.realisedEur }
            let openCost = ledger.positions.reduce(0) { $0 + $1.costEur }

            let readingValue: Decimal, brokerCash: Decimal, unrealised: Decimal
            let stocks: [StockLine], units: [UnitsCheck], readingsCheck: Decimal?
            if let reading {
                let lines = stockLines(events: events, ledger: ledger, reading: reading)
                stocks = lines.stocks
                units = lines.units
                let positionsValue = stocks.reduce(0) { $0 + ($1.valueEur ?? 0) }
                brokerCash = Funds.cents(reading.summary.cash)
                readingValue = positionsValue + brokerCash
                unrealised = positionsValue - openCost
                readingsCheck = Funds.cents(reading.summary.total) - readingValue
            } else {
                guard let cash = valuation!.cashValueEur else { throw Problem.noCash }
                brokerCash = Funds.cents(cash)
                readingValue = Funds.cents(valuation!.marketValueEur)
                unrealised = readingValue - brokerCash - openCost
                stocks = ledger.positions.map { StockLine(position: $0, valueEur: nil) }
                units = []
                readingsCheck = nil
            }

            let pnl = Funds.cents(pnlEur), costBasis = Funds.cents(costBasisEur)
            let paidIn = netPaidIn - costBasis
            let explained = unrealised + realised + dividends + interest - fees + currency + paidIn
            return Breakdown(
                mode: reading == nil ? .account : .reading, asOf: asOf, pnlEur: pnl,
                unrealisedEur: unrealised, realisedEur: realised, dividendsEur: dividends, interestEur: interest,
                feesEur: fees, currencyEur: currency, paidInEur: paidIn, notExplainedEur: pnl - explained,
                netPaidInEur: netPaidIn, costBasisEur: costBasis,
                valueCheckEur: pnl + costBasis - readingValue,
                cashCheckEur: brokerCash - walletsEur.values.reduce(0, +),
                cashCheckIncludesRateDifference: ledger.wallets.contains { $0.key != "EUR" && $0.value != 0 },
                readingsCheckEur: readingsCheck, units: units, stocks: stocks,
                wallets: ledger.wallets, walletsEur: walletsEur, ratesUsed: ratesUsed)
        }

        // Every stock traded or listed in the reading, by instrument key, valued at the sum of its
        // positions' values in cents (0 for one the reading doesn't list), and the units check of
        // each held or listed one. The rows on an account's page are these lines, so they add up
        // to U exactly.
        static func stockLines(
            events: [Stocks.Event], ledger: Stocks.Ledger, reading: T212Reading
        ) -> (stocks: [StockLine], units: [UnitsCheck]) {
            let listed = Stocks.listed(reading, resolver: Stocks.KeyResolver(events))
            let traded = Dictionary(uniqueKeysWithValues: ledger.positions.map { ($0.instrumentKey, $0) })
            let stocks = Set(traded.keys).union(listed.keys).sorted().map { key in
                StockLine(
                    position: traded[key] ?? Stocks.Position(
                        instrumentKey: key, name: listed[key]?.position.name, isin: listed[key]?.position.isin, lots: [],
                        realisedEur: 0, dividendsEur: 0),
                    valueEur: listed[key]?.valueEur ?? 0)
            }
            let units = stocks.filter { $0.position.isHeld || listed[$0.position.instrumentKey] != nil }.map {
                UnitsCheck(instrumentKey: $0.position.instrumentKey, ledgerUnits: $0.position.units,
                           readingUnits: listed[$0.position.instrumentKey]?.quantity ?? 0)
            }
            return (stocks, units)
        }
    }
}
