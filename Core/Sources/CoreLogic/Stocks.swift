import Foundation
import CoreModel

extension CoreLogic {
    // A stock broker's positions rebuilt from its history (D20): first-in-first-out lots with
    // splits, what each sale realised, net dividends per stock and the cash in each wallet.
    // Exact, with no dust allowance: a sold-out stock nets to zero units or the history is
    // incomplete.
    public enum Stocks {
        public struct Event: Equatable, Sendable {
            public var kind: BrokerEventKind
            public var occurredAt: Date
            // What positions are keyed by: the statement's ticker, which survives an ISIN change.
            public var instrumentKey: String?
            // Ticker, ISIN and name as reported on the row.
            public var ticker: String?
            public var isin: String?
            public var name: String?
            // Positive for buys, sales and both split legs.
            public var units: Decimal?
            // Signed cash into or out of the wallet in `currency`; a conversion's source leg.
            public var amount: Decimal
            public var currency: String
            // Signed, in cents: the amount itself for euros, at the ECB rate of its day otherwise.
            public var amountEur: Decimal
            // A conversion's net amount received in the target wallet (to + fee).
            public var counterAmount: Decimal?
            public var counterCurrency: String?
            // A conversion's fee (≤ 0, in the target currency), and its EUR value at its day's ECB rate.
            public var fee: Decimal?
            public var feeCurrency: String?
            public var feeEur: Decimal?
            public var withholdingTax: Decimal?
            public var withholdingCurrency: String?
            public var importKey: String

            // amountEur defaults to the amount, which is right only for euros.
            public init(
                kind: BrokerEventKind, occurredAt: Date, instrumentKey: String? = nil, ticker: String? = nil,
                isin: String? = nil, name: String? = nil, units: Decimal? = nil, amount: Decimal, currency: String,
                amountEur: Decimal? = nil, counterAmount: Decimal? = nil, counterCurrency: String? = nil,
                fee: Decimal? = nil, feeCurrency: String? = nil, feeEur: Decimal? = nil,
                withholdingTax: Decimal? = nil, withholdingCurrency: String? = nil, importKey: String
            ) {
                self.kind = kind
                self.occurredAt = occurredAt
                self.instrumentKey = instrumentKey
                self.ticker = ticker
                self.isin = isin
                self.name = name
                self.units = units
                self.amount = amount
                self.currency = currency
                self.amountEur = amountEur ?? amount
                self.counterAmount = counterAmount
                self.counterCurrency = counterCurrency
                self.fee = fee
                self.feeCurrency = feeCurrency
                self.feeEur = feeEur
                self.withholdingTax = withholdingTax
                self.withholdingCurrency = withholdingCurrency
                self.importKey = importKey
            }
        }

        public struct Lot: Equatable, Sendable {
            public let units: Decimal
            public let costEur: Decimal
            public let acquiredAt: Date
        }

        public struct Sale: Equatable, Sendable {
            public let importKey: String
            public let instrumentKey: String
            public let occurredAt: Date
            public let units: Decimal
            public let proceedsEur: Decimal
            // First-in-first-out cost of the units sold.
            public let costEur: Decimal

            public var realisedEur: Decimal { proceedsEur - costEur }
        }

        public struct Position: Equatable, Sendable {
            public let instrumentKey: String
            // The latest reported on its events.
            public let name: String?
            public let isin: String?
            // Oldest first.
            public let lots: [Lot]
            public let realisedEur: Decimal
            // Net of withholding.
            public let dividendsEur: Decimal

            public var units: Decimal { lots.reduce(0) { $0 + $1.units } }
            public var costEur: Decimal { lots.reduce(0) { $0 + $1.costEur } }
            public var averageCostEur: Decimal? { units > 0 ? costEur / units : nil }
            public var isHeld: Bool { units > 0 }
        }

        public struct Ledger: Equatable, Sendable {
            // Every stock traded, sold-out ones included, by instrument key.
            public let positions: [Position]
            // Oldest first.
            public let sales: [Sale]
            // The cash in each wallet, in its own currency.
            public let wallets: [String: Decimal]

            public func position(_ instrumentKey: String) -> Position? {
                positions.first { $0.instrumentKey == instrumentKey }
            }
        }

        public enum LedgerError: Error, Equatable, CustomStringConvertible {
            case oversold(instrumentKey: String, at: Date, units: Decimal, held: Decimal)
            case unpairedSplit(instrumentKey: String, at: Date)
            case splitDoesNotMatchHolding(instrumentKey: String, at: Date, closeUnits: Decimal, held: Decimal)
            // A trade or split leg without an instrument or positive units, or a conversion
            // without the leg it received.
            case incompleteEvent(importKey: String)

            public var description: String {
                switch self {
                case let .oversold(key, at, units, held):
                    return "History incomplete for \(key): selling \(units) on \(Self.text(at)) with \(held) held"
                case let .unpairedSplit(key, at):
                    return "History incomplete for \(key): a split on \(Self.text(at)) is missing its other leg"
                case let .splitDoesNotMatchHolding(key, at, close, held):
                    return "History incomplete for \(key): the split on \(Self.text(at)) closes \(close) units with \(held) held"
                case let .incompleteEvent(importKey):
                    return "Broker event \(importKey) is missing its instrument, units or received leg"
                }
            }

            private static func text(_ date: Date) -> String {
                date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            }
        }

        // Events up to and including `through`, in the order the broker applied them.
        public static func ledger(_ events: [Event], through: Date? = nil) throws -> Ledger {
            let counted = chronological(through.map { end in events.filter { $0.occurredAt <= end } } ?? events)
            let splits = try splitPairs(counted)

            var lots: [String: [Lot]] = [:]
            var realised: [String: Decimal] = [:]
            var dividends: [String: Decimal] = [:]
            var names: [String: String] = [:]
            var isins: [String: String] = [:]
            var order: [String] = []
            var sales: [Sale] = []
            var wallets: [String: Decimal] = [:]

            func track(_ key: String, _ e: Event) {
                if lots[key] == nil { lots[key] = []; order.append(key) }
                if let name = e.name { names[key] = name }
                if let isin = e.isin { isins[key] = isin }
            }

            for e in counted {
                switch e.kind {
                case .buy, .sell, .splitClose, .splitOpen:
                    guard let key = e.instrumentKey, let units = e.units, units > 0 else {
                        throw LedgerError.incompleteEvent(importKey: e.importKey)
                    }
                    track(key, e)
                    switch e.kind {
                    case .buy:
                        lots[key]!.append(Lot(units: units, costEur: -e.amountEur, acquiredAt: e.occurredAt))
                    case .sell:
                        let cost = try sell(units, from: &lots[key]!, key: key, at: e.occurredAt)
                        realised[key, default: 0] += e.amountEur - cost
                        sales.append(Sale(importKey: e.importKey, instrumentKey: key, occurredAt: e.occurredAt,
                                          units: units, proceedsEur: e.amountEur, costEur: cost))
                    case .splitClose:
                        let open = splits[SplitKey(key, e.occurredAt)]!
                        try split(&lots[key]!, close: units, open: open, key: key, at: e.occurredAt)
                    default:
                        break
                    }
                case .dividend:
                    if let key = e.instrumentKey {
                        track(key, e)
                        dividends[key, default: 0] += e.amountEur
                    }
                case .conversion:
                    guard let received = e.counterAmount, let target = e.counterCurrency else {
                        throw LedgerError.incompleteEvent(importKey: e.importKey)
                    }
                    wallets[target, default: 0] += received
                case .interest, .fee, .deposit, .withdrawal:
                    break
                }
                if e.kind != .splitClose && e.kind != .splitOpen {
                    wallets[e.currency, default: 0] += e.amount
                }
            }

            return Ledger(
                positions: order.sorted().map { key in
                    Position(instrumentKey: key, name: names[key], isin: isins[key], lots: lots[key]!,
                             realisedEur: realised[key] ?? 0, dividendsEur: dividends[key] ?? 0)
                },
                sales: sales, wallets: wallets)
        }

        // Which position an API instrument belongs to: the key of an event with the same raw
        // ticker, else of the stock whose latest ISIN it carries, else its own ticker.
        public static func instrumentKey(apiTicker: String, isin: String?, in events: [Event]) -> String {
            KeyResolver(events).key(apiTicker: apiTicker, isin: isin)
        }

        struct KeyResolver {
            private var byTicker: [String: String] = [:]
            private var byLatestISIN: [String: String] = [:]

            init(_ events: [Event]) {
                var latest: [String: String] = [:]
                for e in chronological(events) {
                    guard let key = e.instrumentKey else { continue }
                    if let ticker = e.ticker, byTicker[ticker] == nil { byTicker[ticker] = key }
                    if let isin = e.isin { latest[key] = isin }
                }
                // Keys in order, so two stocks claiming one ISIN resolve the same way every time.
                for (key, isin) in latest.sorted(by: { $0.key < $1.key }) where byLatestISIN[isin] == nil {
                    byLatestISIN[isin] = key
                }
            }

            func key(apiTicker: String, isin: String?) -> String {
                byTicker[apiTicker] ?? isin.flatMap { byLatestISIN[$0] } ?? apiTicker
            }
        }

        // MARK: - Series and yearly return

        // One stock's units, cost and value on every reading, price or trade day from the later of
        // its first trade and its first value through `end`, leaving out days it held nothing.
        // A day's value is its reading's (exact) when the reading holds the day's units, else the
        // units at the latest EUR price on or before it no more than a week old (a close divided
        // by that day's rate).
        public static func series(
            instrumentKey key: String, events: [Event], readings: [T212Reading],
            prices: [Funds.PricePoint] = [], through end: Date
        ) throws -> [Funds.FundDay] {
            let own = events.filter { $0.instrumentKey == key }
            guard let firstTrade = own.filter({ movesUnits($0.kind) }).map(\.occurredAt).min() else { return [] }
            let resolver = KeyResolver(events)
            var read: [Date: (quantity: Decimal, valueEur: Decimal)] = [:]
            for reading in readings.sorted(by: { $0.takenAt < $1.takenAt }) {
                let held = reading.positions.filter { resolver.key(apiTicker: $0.apiTicker, isin: $0.isin) == key }
                guard !held.isEmpty else { continue }
                read[Funds.dayStart(reading.takenAt)] = (held.reduce(0) { $0 + $1.quantity },
                                                         held.reduce(0) { $0 + Funds.cents($1.currentValueEur) })
            }
            let points = prices.map { Funds.PricePoint(date: Funds.dayStart($0.date), priceEur: $0.priceEur) }
                .sorted { $0.date < $1.date }
            guard let firstValue = (Array(read.keys) + points.prefix(1).map(\.date)).min() else { return [] }
            let first = max(Funds.dayStart(firstTrade), firstValue), last = Funds.dayStart(end)
            let days = Set(Array(read.keys) + points.map(\.date) + own.map { Funds.dayStart($0.occurredAt) })
                .filter { $0 >= first && $0 <= last }.sorted()

            var series: [Funds.FundDay] = []
            for day in days {
                let next = day.addingTimeInterval(86_400)
                guard let position = try ledger(own.filter { $0.occurredAt < next }).position(key),
                      position.isHeld else { continue }
                let oldest = day.addingTimeInterval(-Double(Funds.priceMaxAgeDays) * 86_400)
                let price = points.last { $0.date <= day && $0.date >= oldest }?.priceEur
                let value = read[day].flatMap { $0.quantity == position.units ? $0.valueEur : nil }
                    ?? price.map { position.units * $0 }
                series.append(Funds.FundDay(date: day, units: position.units, costEur: position.costEur, valueEur: value))
            }
            return series
        }

        // One stock's money-weighted yearly return: each buy is money paid in on its day, each sale
        // and dividend money taken out, and its value at `now` taken out last. A sold-out stock
        // ends at its last sale or dividend.
        public static func annualReturn(
            instrumentKey key: String, events: [Event], valueEur: Decimal?, now: Date
        ) throws -> Investments.AnnualReturn? {
            let own = events.filter { $0.instrumentKey == key }
            let flows = own.filter { [.buy, .sell, .dividend].contains($0.kind) }.map { (at: $0.occurredAt, eur: -$0.amountEur) }
            guard let since = flows.map(\.at).min() else { return nil }
            let end: Date, endValue: Decimal
            if try ledger(own).position(key)?.isHeld == false {
                (end, endValue) = (flows.map(\.at).max()!, 0)
            } else {
                guard let valueEur else { return nil }
                (end, endValue) = (now, valueEur)
            }
            guard end.timeIntervalSince(since) >= Investments.annualReturnMinDays * 86_400,
                  let rate = Investments.moneyWeightedRate(flows: flows, endValue: endValue, end: end) else { return nil }
            return Investments.AnnualReturn(since: since, ratePerYear: rate)
        }

        // MARK: - Helpers

        // The split pair first, then buys, then sales, then the rest; ties by import key.
        static func chronological(_ events: [Event]) -> [Event] {
            func rank(_ kind: BrokerEventKind) -> Int {
                switch kind {
                case .splitClose: 0
                case .splitOpen: 1
                case .buy: 2
                case .sell: 3
                default: 4
                }
            }
            return events.sorted {
                ($0.occurredAt, rank($0.kind), $0.importKey) < ($1.occurredAt, rank($1.kind), $1.importKey)
            }
        }

        private static func movesUnits(_ kind: BrokerEventKind) -> Bool {
            [.buy, .sell, .splitClose, .splitOpen].contains(kind)
        }

        private struct SplitKey: Hashable {
            let key: String
            let at: Date
            init(_ key: String, _ at: Date) { self.key = key; self.at = at }
        }

        // Each split's open units by its close leg's instrument and instant; both legs must be there, once.
        private static func splitPairs(_ events: [Event]) throws -> [SplitKey: Decimal] {
            var closes: [SplitKey: Int] = [:]
            var opens: [SplitKey: [Decimal]] = [:]
            for e in events where e.kind == .splitClose || e.kind == .splitOpen {
                guard let key = e.instrumentKey, let units = e.units, units > 0 else {
                    throw LedgerError.incompleteEvent(importKey: e.importKey)
                }
                let at = SplitKey(key, e.occurredAt)
                if e.kind == .splitClose { closes[at, default: 0] += 1 } else { opens[at, default: []].append(units) }
            }
            for at in Set(closes.keys).union(opens.keys).sorted(by: { ($0.at, $0.key) < ($1.at, $1.key) })
            where closes[at] != 1 || opens[at]?.count != 1 {
                throw LedgerError.unpairedSplit(instrumentKey: at.key, at: at.at)
            }
            return opens.mapValues { $0[0] }
        }

        // Takes units from the oldest lots; a partial lot gives up its cost in cents, so the part
        // left behind stays in cents too. Returns the cost sold.
        private static func sell(_ units: Decimal, from lots: inout [Lot], key: String, at: Date) throws -> Decimal {
            let held = lots.reduce(0) { $0 + $1.units }
            guard units <= held else { throw LedgerError.oversold(instrumentKey: key, at: at, units: units, held: held) }
            var toSell = units
            var cost: Decimal = 0
            while toSell > 0 {
                let lot = lots[0]
                let take = min(toSell, lot.units)
                let part = take == lot.units ? lot.costEur : Funds.cents(lot.costEur * take / lot.units)
                cost += part
                toSell -= take
                if take == lot.units {
                    lots.removeFirst()
                } else {
                    lots[0] = Lot(units: lot.units - take, costEur: lot.costEur - part, acquiredAt: lot.acquiredAt)
                }
            }
            return cost
        }

        // Every lot's units scale by open / close at the same cost and date, to ten decimals; the
        // last lot takes the rest, so the total is the open leg's units exactly.
        private static func split(_ lots: inout [Lot], close: Decimal, open: Decimal, key: String, at: Date) throws {
            let held = lots.reduce(0) { $0 + $1.units }
            guard close == held else {
                throw LedgerError.splitDoesNotMatchHolding(instrumentKey: key, at: at, closeUnits: close, held: held)
            }
            var assigned: Decimal = 0
            for i in lots.indices {
                let units = i == lots.count - 1 ? open - assigned : tenDecimals(lots[i].units * open / close)
                assigned += units
                lots[i] = Lot(units: units, costEur: lots[i].costEur, acquiredAt: lots[i].acquiredAt)
            }
        }

        private static func tenDecimals(_ value: Decimal) -> Decimal {
            var input = value, rounded = Decimal()
            NSDecimalRound(&rounded, &input, 10, .plain)
            return rounded
        }
    }
}
