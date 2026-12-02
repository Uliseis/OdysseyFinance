import Foundation
import SwiftData
import CoreModel

extension CoreLogic.Stocks {
    // One stock as a Trading 212 account's page shows it: its first-in-first-out position up to the
    // latest positions reading, valued from that reading in the cents the P&L breakdown sums (D22),
    // so every row, total and screen agrees to the cent.
    public struct Holding: Equatable, Sendable, Identifiable {
        public struct Change: Equatable, Sendable {
            // When the earlier reading was taken.
            public let since: Date
            public let amountEur: Decimal
        }

        public let line: CoreLogic.Trading212Reconciliation.StockLine
        // As the reading lists the stock; nil when it doesn't.
        public let priceCurrency: String?
        public let readingIsin: String?
        // Since the reading of an earlier UTC day, only when the reading's units didn't move.
        public let change: Change?

        public var id: String { position.instrumentKey }
        public var position: Position { line.position }
        public var valueEur: Decimal? { line.valueEur }
        public var unrealisedEur: Decimal? { line.unrealisedEur }
        public var label: String { position.name ?? position.instrumentKey }
        // Unrealised (nothing for a sold stock) plus realised plus dividends; nil while a held stock has no value.
        public var totalReturnEur: Decimal? {
            (unrealisedEur ?? (position.isHeld ? nil : 0)).map { $0 + position.realisedEur + position.dividendsEur }
        }
    }

    public struct Holdings: Equatable, Sendable {
        // Events up to here count: the reading's time, else the latest Trading 212 valuation's.
        public let asOf: Date?
        public let readingAt: Date?
        // Held, or valued in the reading, so their unrealised adds up to the breakdown's; by name.
        public let held: [Holding]
        public let sold: [Holding]
        public let breakdown: CoreLogic.Trading212Reconciliation.Breakdown?
        // Why there are no stocks, or no breakdown.
        public let problem: String?
        // The broker's cash in cents, from the reading, else the valuation.
        public let cashEur: Decimal?
        public let missingScopes: [String]

        public var realisedEur: Decimal { (held + sold).reduce(0) { $0 + $1.position.realisedEur } }
    }

    public static func holdings(
        events: [Event], readings: [CoreLogic.T212Reading], valuation: CoreLogic.Trading212Reconciliation.Valuation?,
        pnlEur: Decimal?, costBasisEur: Decimal?, rates: [String: EcbRate] = [:], missingScopes: [String] = []
    ) -> Holdings {
        let reading = readings.max { $0.takenAt < $1.takenAt }
        let asOf = reading?.takenAt ?? valuation?.asOf
        let cash = reading.map { CoreLogic.Funds.cents($0.summary.cash) } ?? valuation?.cashValueEur.map(CoreLogic.Funds.cents)
        let rows: [Holding]
        do {
            rows = try holdingRows(events: events, readings: readings, valuationAsOf: valuation?.asOf)
        } catch {
            return Holdings(asOf: asOf, readingAt: reading?.takenAt, held: [], sold: [], breakdown: nil,
                            problem: "\(error)", cashEur: cash, missingScopes: missingScopes)
        }
        var breakdown: CoreLogic.Trading212Reconciliation.Breakdown?
        var problem: String?
        if let pnlEur, let costBasisEur {
            do {
                breakdown = try CoreLogic.Trading212Reconciliation.breakdown(
                    events: events, reading: reading, valuation: valuation, pnlEur: pnlEur,
                    costBasisEur: costBasisEur, rates: rates)
            } catch {
                problem = "\(error)"
            }
        } else {
            problem = "Without a cost-basis opening the account has no P&L to explain"
        }
        let held = rows.filter { $0.position.isHeld || ($0.valueEur ?? 0) != 0 }
        return Holdings(
            asOf: asOf, readingAt: reading?.takenAt, held: held.sorted { $0.label < $1.label },
            sold: rows.filter { !held.contains($0) }.sorted { $0.label < $1.label },
            breakdown: breakdown, problem: problem, cashEur: cash, missingScopes: missingScopes)
    }

    // The account valued from Trading 212 (the reading is only that account's) with broker events;
    // nil for any other. Its valuation is the latest Trading 212 recorded, and a wallet's cash in
    // another currency is valued at the latest ECB rate the device keeps from the week up to it (D26).
    @MainActor
    public static func holdings(
        for account: Account, cache: CoreLogic.Trading212Cache?, pnlEur: Decimal?, costBasisEur: Decimal?,
        in ctx: ModelContext
    ) -> Holdings? {
        guard let inputs = AccountInputs(account, cache: cache, in: ctx) else { return nil }
        switch inputs.events {
        case .failure(let error):
            return Holdings(asOf: nil, readingAt: nil, held: [], sold: [], breakdown: nil, problem: "\(error)",
                            cashEur: nil, missingScopes: inputs.missingScopes)
        case .success(let events):
            var rates: [String: EcbRate] = [:]
            if let asOf = inputs.readings.map(\.takenAt).max() ?? inputs.valuation?.asOf, let ecb = cache?.ecbRates {
                rates = CoreLogic.Trading212Reconciliation.walletRates(ecb.all, for: Set(ecb.rates.keys), on: asOf)
            }
            return holdings(events: events, readings: inputs.readings, valuation: inputs.valuation, pnlEur: pnlEur,
                            costBasisEur: costBasisEur, rates: rates, missingScopes: inputs.missingScopes)
        }
    }

    // MARK: - One stock

    public struct Detail: Equatable, Sendable {
        public enum Kind: Equatable, Sendable { case buy, sell, split }

        public struct Trade: Equatable, Sendable, Identifiable {
            public let id: String
            public let kind: Kind
            public let occurredAt: Date
            // A split's units after it; `unitsBefore` holds those before.
            public let units: Decimal
            public let unitsBefore: Decimal?
            // Signed, in the wallet that paid; 0 for a split.
            public let amount: Decimal
            public let currency: String
            public let amountEur: Decimal
            // A sale's, first in, first out.
            public let realisedEur: Decimal?
            // After the reading, so not in the position's figures yet.
            public let afterAsOf: Bool
        }

        public struct Dividend: Equatable, Sendable, Identifiable {
            public let id: String
            public let occurredAt: Date
            // Net of withholding, in the wallet it reached.
            public let amount: Decimal
            public let currency: String
            public let amountEur: Decimal
            public let withholdingTax: Decimal?
            public let withholdingCurrency: String?
            public let afterAsOf: Bool
        }

        // The same as the account page's row.
        public let holding: Holding
        public let readingAt: Date?
        // Newest first.
        public let trades: [Trade]
        public let dividends: [Dividend]
        // Tax withheld from the dividends counted, by currency.
        public let withheld: [String: Decimal]
        public let series: [CoreLogic.Funds.FundDay]
        // Why there's no chart: it runs to now, so an incomplete history after the reading, which
        // the figures don't count yet, stops it.
        public let seriesProblem: String?
        public let annualReturn: CoreLogic.Investments.AnnualReturn?
        // A held stock listed in the reading, without its year of prices or the rates they need.
        public let wantsYear: Bool

        public var totalReturnEur: Decimal? { holding.totalReturnEur }
    }

    // nil for a stock the account never traded and the reading doesn't list. Its chart takes the
    // reading's ISIN's prices from the cache, before the readings start.
    public static func detail(
        instrumentKey key: String, events: [Event], readings: [CoreLogic.T212Reading],
        valuation: CoreLogic.Trading212Reconciliation.Valuation?, prices: CoreLogic.FundPriceCache, now: Date
    ) throws -> Detail? {
        guard let holding = try holdingRows(events: events, readings: readings, valuationAsOf: valuation?.asOf)
            .first(where: { $0.id == key }) else {
            return nil
        }
        let asOf = readings.map(\.takenAt).max() ?? valuation?.asOf
        func after(_ e: Event) -> Bool { asOf.map { e.occurredAt > $0 } ?? false }
        let own = chronological(events.filter { $0.instrumentKey == key })
        let counted = own.filter { !after($0) }
        // A sale realises the same whatever follows it, so later sales get theirs too.
        let sales = try (try? ledger(own)) ?? ledger(counted)
        let realised = Dictionary(sales.sales.map { ($0.importKey, $0.realisedEur) }, uniquingKeysWith: +)

        var trades: [Detail.Trade] = []
        var dividends: [Detail.Dividend] = []
        var withheld: [String: Decimal] = [:]
        for e in own {
            switch e.kind {
            case .buy, .sell:
                trades.append(.init(id: e.importKey, kind: e.kind == .buy ? .buy : .sell, occurredAt: e.occurredAt,
                                    units: e.units ?? 0, unitsBefore: nil, amount: e.amount, currency: e.currency,
                                    amountEur: e.amountEur, realisedEur: realised[e.importKey], afterAsOf: after(e)))
            case .splitOpen:
                let close = own.first { $0.kind == .splitClose && $0.occurredAt == e.occurredAt }
                trades.append(.init(id: e.importKey, kind: .split, occurredAt: e.occurredAt, units: e.units ?? 0,
                                    unitsBefore: close?.units, amount: 0, currency: e.currency, amountEur: 0,
                                    realisedEur: nil, afterAsOf: after(e)))
            case .dividend:
                dividends.append(.init(id: e.importKey, occurredAt: e.occurredAt, amount: e.amount, currency: e.currency,
                                       amountEur: e.amountEur, withholdingTax: e.withholdingTax,
                                       withholdingCurrency: e.withholdingCurrency, afterAsOf: after(e)))
                if !after(e), let tax = e.withholdingTax, tax != 0 {
                    withheld[e.withholdingCurrency ?? e.currency, default: 0] += abs(tax)
                }
            default:
                break
            }
        }

        let isin = holding.readingIsin ?? holding.position.isin
        let wantsYear = holding.readingIsin.flatMap { readingIsin in
            holding.priceCurrency.map { currency in
                CoreLogic.InvestmentRefresh.wantsStockYear(
                    isin: readingIsin, currency: currency, held: holding.position.isHeld, cache: prices, now: now)
            }
        } ?? false
        var chart: [CoreLogic.Funds.FundDay] = [], chartProblem: String?
        do {
            chart = try series(instrumentKey: key, events: events, readings: readings,
                               prices: isin.map { prices.stockEurPrices(isin: $0) } ?? [], through: now)
        } catch {
            chartProblem = "\(error)"
        }
        return Detail(
            holding: holding, readingAt: readings.map(\.takenAt).max(),
            trades: trades.reversed(), dividends: dividends.reversed(), withheld: withheld,
            series: chart, seriesProblem: chartProblem,
            annualReturn: try annualReturn(instrumentKey: key, events: counted, valueEur: holding.valueEur, now: asOf ?? now),
            wantsYear: wantsYear)
    }

    @MainActor
    public static func detail(
        for account: Account, instrumentKey: String, cache: CoreLogic.Trading212Cache?,
        prices: CoreLogic.FundPriceCache, in ctx: ModelContext, now: Date = .now
    ) throws -> Detail? {
        guard let inputs = AccountInputs(account, cache: cache, in: ctx) else { return nil }
        return try detail(instrumentKey: instrumentKey, events: inputs.events.get(), readings: inputs.readings,
                          valuation: inputs.valuation, prices: prices, now: now)
    }

    // MARK: - Helpers

    // Each stock's positions in a reading, by instrument key: their units, their values in cents
    // summed, and the first of them, for its name, ISIN and currency.
    static func listed(
        _ reading: CoreLogic.T212Reading, resolver: KeyResolver
    ) -> [String: (quantity: Decimal, valueEur: Decimal, position: CoreLogic.T212Reading.Position)] {
        var out: [String: (quantity: Decimal, valueEur: Decimal, position: CoreLogic.T212Reading.Position)] = [:]
        for p in reading.positions {
            let key = resolver.key(apiTicker: p.apiTicker, isin: p.isin)
            let before = out[key]
            out[key] = ((before?.quantity ?? 0) + p.quantity,
                        (before?.valueEur ?? 0) + CoreLogic.Funds.cents(p.currentValueEur), before?.position ?? p)
        }
        return out
    }

    // Every stock up to the latest reading (the valuation without one, as the breakdown counts),
    // as the breakdown's lines, with the change since the reading of an earlier UTC day.
    private static func holdingRows(
        events: [Event], readings: [CoreLogic.T212Reading], valuationAsOf: Date?
    ) throws -> [Holding] {
        let sorted = readings.sorted { $0.takenAt < $1.takenAt }
        guard let reading = sorted.last else {
            return try ledger(events, through: valuationAsOf).positions.map {
                Holding(line: .init(position: $0, valueEur: nil), priceCurrency: nil, readingIsin: nil, change: nil)
            }
        }
        let ledger = try ledger(events, through: reading.takenAt)
        let resolver = KeyResolver(events)
        let now = listed(reading, resolver: resolver)
        let day = CoreLogic.Funds.dayStart(reading.takenAt)
        let previous = sorted.last { CoreLogic.Funds.dayStart($0.takenAt) < day }
        let before = previous.map { listed($0, resolver: resolver) } ?? [:]
        return CoreLogic.Trading212Reconciliation.stockLines(events: events, ledger: ledger, reading: reading).stocks.map { line in
            let key = line.position.instrumentKey
            var change: Holding.Change?
            if let previous, let n = now[key], let b = before[key], n.quantity == b.quantity {
                change = .init(since: previous.takenAt, amountEur: n.valueEur - b.valueEur)
            }
            return Holding(line: line, priceCurrency: now[key]?.position.currency, readingIsin: now[key]?.position.isin,
                           change: change)
        }
    }

    private struct AccountInputs {
        let events: Result<[Event], any Error>
        let readings: [CoreLogic.T212Reading]
        let valuation: CoreLogic.Trading212Reconciliation.Valuation?
        let missingScopes: [String]

        @MainActor
        init?(_ account: Account, cache: CoreLogic.Trading212Cache?, in ctx: ModelContext) {
            let source = CoreLogic.InvestmentRefresh.trading212Source
            guard account.liveValueSource == source else { return nil }
            let accountId = account.id
            var any = FetchDescriptor<BrokerEvent>(predicate: #Predicate { $0.account?.id == accountId })
            any.fetchLimit = 1
            guard (try? ctx.fetchCount(any)) ?? 0 > 0 else { return nil }
            events = Result { try CoreLogic.BrokerEvents.events(for: account, in: ctx) }
            readings = cache?.readings ?? []
            missingScopes = cache?.missingScopes ?? []
            let latest = (try? CoreLogic.Investments.listValuations(for: [accountId], in: ctx))?
                .last { $0.notes?.hasPrefix("auto: \(source)") == true }
            valuation = latest.map { .init(asOf: $0.asOf, marketValueEur: $0.marketValueEur, cashValueEur: $0.cashValueEur) }
        }
    }
}
