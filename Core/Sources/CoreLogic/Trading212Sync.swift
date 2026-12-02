import Foundation
import SwiftData
import CoreModel
import CoreIntegrations

extension CoreLogic {
    // A Trading 212 account's history from the API, once its statements are imported (D23, D25, D26). Each
    // endpoint (orders, dividends, cash movements) is read newest first, back to a week before the
    // newest event saved of its kinds. An item is first matched to a saved event: by key, as the
    // statement row whose ID names it, or by fingerprint against a statement row. One that matches
    // nothing is saved under its API key after the statements' last event; at or before it, nothing
    // from that endpoint is saved and the kinds are named, so nothing is ever counted twice. An item in
    // another wallet is saved at the ECB rate of its day, once no later publication can change it. Each
    // endpoint saves at once at the end; one cut short keeps what it fetched in the cache and goes on
    // from there next time.
    public enum Trading212Sync {
        public struct EndpointOutcome: Equatable, Sendable {
            public let endpoint: Trading212Endpoint
            public var inserted = 0
            // Matched to a saved event: by key, as the statement row whose ID names it, or by fingerprint.
            public var alreadySaved = 0
            // Transfers saved as deposits or withdrawals; the account is the only one at Trading 212,
            // but one is worth checking.
            public var transfers = 0
            // Nothing from the endpoint was saved, and why.
            public var refused: String?
            public var missingScope: String?
            // Stopped before the end, and why; what was fetched waits in the cache for the next run.
            public var unfinished: String?
            // New items not saved yet, from the first whose ECB rate isn't known yet on, and what it waits for.
            public var waiting = 0
            public var waitingFor: String?
            // Worth telling: the rates couldn't be fetched, or the item has waited longer than the ECB ever goes
            // without publishing. Waiting for a weekend or a day's publication is routine.
            public var waitingIsUnusual = false

            public init(endpoint: Trading212Endpoint) { self.endpoint = endpoint }
        }

        public struct Outcome: Equatable, Sendable {
            public var endpoints: [EndpointOutcome] = []

            public var inserted: Int { endpoints.reduce(0) { $0 + $1.inserted } }
            public var missingScopes: [String] { endpoints.compactMap(\.missingScope) }

            public func endpoint(_ endpoint: Trading212Endpoint) -> EndpointOutcome? {
                endpoints.first { $0.endpoint == endpoint }
            }
        }

        // Pages one run reads per endpoint at most, inside Trading 212's 20 requests a minute.
        static let pagesPerRun = 15
        // How far before the newest saved event of its kinds an endpoint reads back.
        static let overlapDays = 7
        // Set by the DEBUG verify tool, so the launch that checks the API against the statements saves
        // nothing from it before the check is read.
        @MainActor public static var held = false

        // Per device and off until turned on in Settings → Trading 212, so the verify tool's check
        // comes before the first sync saves anything.
        public static let followHistoryKey = "trading212.followHistory"

        public static func followsHistory(_ defaults: UserDefaults = .standard) -> Bool {
            defaults.bool(forKey: followHistoryKey)
        }

        // Only once the account's statements are imported: the API never starts a history of its own.
        @MainActor
        public static func follows(_ account: Account, in ctx: ModelContext) throws -> Bool {
            let accountId = account.id, statement = BrokerEvents.statementSource
            return try ctx.fetchCount(FetchDescriptor<BrokerEvent>(
                predicate: #Predicate { $0.account?.id == accountId && $0.source == statement })) > 0
        }

        @MainActor
        public static func run(
            account: Account, source: any Trading212Source, ecb: any ECBRateSource, cache: inout Trading212Cache,
            store: any Trading212CacheStore, in ctx: ModelContext, now: Date = .now
        ) async -> Outcome {
            var outcome = Outcome()
            outcome.endpoints.append(await sync(
                .orders, resume: \.orders, fetch: { try await source.orders(nextPagePath: $0) }, date: \.filledAt,
                map: { $0.map(map) }, account: account, ecb: ecb, cache: &cache, store: store, in: ctx, now: now))
            outcome.endpoints.append(await sync(
                .dividends, resume: \.dividends, fetch: { try await source.dividends(nextPagePath: $0) }, date: \.paidOn,
                map: { $0.map(map) }, account: account, ecb: ecb, cache: &cache, store: store, in: ctx, now: now))
            outcome.endpoints.append(await sync(
                .transactions, resume: \.transactions, fetch: { try await source.transactions(nextPagePath: $0) },
                date: \.dateTime, map: map, account: account, ecb: ecb, cache: &cache, store: store, in: ctx, now: now))
            return outcome
        }

        @MainActor
        private static func sync<Item: Codable & Equatable & Sendable>(
            _ endpoint: Trading212Endpoint, resume: WritableKeyPath<Trading212Cache, Trading212Cache.Resume<Item>?>,
            fetch: (String?) async throws -> Trading212Page<Item>, date: (Item) -> Date, map: ([Item]) -> [Mapped],
            account: Account, ecb: any ECBRateSource, cache: inout Trading212Cache, store: any Trading212CacheStore,
            in ctx: ModelContext, now: Date
        ) async -> EndpointOutcome {
            var outcome = EndpointOutcome(endpoint: endpoint)
            let accountId = account.id
            let saved: Saved
            do {
                saved = Saved(try ctx.fetch(FetchDescriptor<BrokerEvent>(predicate: #Predicate { $0.account?.id == accountId })))
            } catch {
                outcome.unfinished = "the saved events couldn't be read (\(error))"
                return outcome
            }
            guard let stopBefore = saved.stopBefore(endpoint) else { return outcome }

            // Pages are read on from where a run cut short left off; the first page has no path.
            var items = cache[keyPath: resume]?.items ?? []
            var path = cache[keyPath: resume]?.nextPagePath
            let resumed = path != nil
            func keep() {
                cache[keyPath: resume] = path.map { Trading212Cache.Resume(items: items, nextPagePath: $0) }
            }
            var pages = 0
            while true {
                guard !Task.isCancelled else {
                    outcome.unfinished = "cut off"
                    keep()
                    return outcome
                }
                guard pages < pagesPerRun else {
                    outcome.unfinished = "more history than one refresh reads"
                    keep()
                    return outcome
                }
                let page: Trading212Page<Item>
                do {
                    page = try await fetch(path)
                } catch let error as Trading212Error where error.status == 429 {
                    outcome.unfinished = "Trading 212 rate limited it"
                    keep()
                    return outcome
                } catch let error as Trading212Error where error.missingScope != nil {
                    outcome.missingScope = error.missingScope
                    cache[keyPath: resume] = nil
                    return outcome
                } catch let error as Trading212Error {
                    outcome.unfinished = error.status == 401 ? "the API key was rejected" : "Trading 212 answered \(error.status)"
                    // A page it no longer serves (an expired cursor, say) starts again from the top next time.
                    if resumed, error.status == 400 || error.status == 404 { cache[keyPath: resume] = nil } else { keep() }
                    return outcome
                } catch {
                    outcome.unfinished = error is CancellationError || (error as? URLError)?.code == .cancelled
                        ? "cut off" : ((error as? URLError)?.localizedDescription ?? "its answer couldn't be read")
                    keep()
                    return outcome
                }
                pages += 1
                items += page.items
                // A page of orders that never filled reads empty and can still point to more.
                guard let next = page.nextPagePath, next != path, page.items.map(date).min().map({ $0 >= stopBefore }) ?? true else {
                    break
                }
                path = next
                keep()
                try? store.save(cache)
            }
            // Fetched in full: whatever happens next, the next run reads from the top again.
            cache[keyPath: resume] = nil

            let decision: Decision
            do {
                // The statements' last event was there before the reading.
                guard let decided = try decide(endpoint, items, date: date, map: map, saved: saved, accountId: accountId, in: ctx)
                else { return outcome }
                decision = decided
            } catch {
                outcome.unfinished = "the saved events couldn't be read (\(error))"
                return outcome
            }
            outcome.alreadySaved = decision.match.alreadySaved
            if let refused = decision.refused {
                outcome.refused = refused
                return outcome
            }
            let fresh = decision.match.fresh
            guard !fresh.isEmpty else { return outcome }
            // Saving needs euros: an item in another wallet takes the ECB rate of its day (D26).
            let needs = Set(fresh.compactMap { c, _ in
                BrokerEvents.rateNeeded(currency: c.currency, counterCurrency: c.counterCurrency, at: c.occurredAt)
            })
            var fetchProblem: String?
            if !needs.isEmpty {
                let got = await ECBRates.ensure(needs, kept: cache.ecbRates, source: ecb, now: now)
                cache.ecbRates = got.rates
                fetchProblem = got.problem
            }
            let valuation = value(fresh, rates: cache.ecbRates, fetchProblem: fetchProblem, now: now)
            if let refused = valuation.refused {
                outcome.refused = refused
                return outcome
            }
            outcome.waiting = valuation.waiting
            outcome.waitingFor = valuation.waitingFor
            outcome.waitingIsUnusual = valuation.waitingIsUnusual
            guard !valuation.save.isEmpty else { return outcome }
            for v in valuation.save {
                let c = v.candidate
                ctx.insert(BrokerEvent(
                    id: BrokerEvents.recordId(accountId: accountId, importKey: c.importKey), account: account,
                    kind: c.kind.rawValue, occurredAt: c.occurredAt, instrumentKey: v.instrumentKey, ticker: c.apiTicker,
                    isin: c.isin, name: c.name, units: c.units, amount: c.amount, currency: c.currency, amountEur: v.amountEur,
                    fxRateUsed: v.rate, counterAmount: c.counterAmount, counterCurrency: c.counterCurrency, fee: c.fee,
                    feeCurrency: c.feeCurrency, source: BrokerEvents.apiSource, importKey: c.importKey, createdAt: now,
                    updatedAt: now))
            }
            do {
                try ctx.saveTouchingChanges(now: now)
            } catch {
                ctx.rollbackRefetching()
                outcome.refused = "couldn't be saved (\(error))"
                return outcome
            }
            outcome.inserted = valuation.save.count
            outcome.transfers = valuation.save.filter(\.candidate.transfer).count
            return outcome
        }

        // What a run makes of an endpoint's items once they're read, before saving anything. The verify tool's
        // dry run is this same call.
        struct Decision {
            // Items in the window.
            var items = 0
            var match = Saved.Match()
            // Nothing from the endpoint is saved, and why.
            var refused: String?
        }

        // nil without statement events: the account isn't followed.
        @MainActor
        static func decide<Item>(
            _ endpoint: Trading212Endpoint, _ items: [Item], date: (Item) -> Date, map: ([Item]) -> [Mapped], saved: Saved,
            accountId: UUID, in ctx: ModelContext
        ) throws -> Decision? {
            guard let statementEnd = saved.statementEnd, let stopBefore = saved.stopBefore(endpoint) else { return nil }
            var decision = Decision()
            var refusals = Set<Refusal>()
            var seen = Set<String>()
            var candidates: [Candidate] = []
            // The last page reaches past the window: what lies beyond it is already saved.
            let window = items.filter { date($0) >= stopBefore }
            decision.items = window.count
            var unpaired: [Unpaired] = []
            for mapped in map(window) {
                switch mapped {
                case .event(let c):
                    // Pages can shift while they're read, so an item can come twice.
                    if seen.insert(c.importKey).inserted { candidates.append(c) }
                case .refused(let r):
                    refusals.insert(r)
                case .unpaired(let u):
                    // After the statements nothing says what it is; a statement covering it does.
                    if saved.covers(u) { unpaired.append(u) } else { refusals.insert(.unpairedConversion(Funds.dayStart(u.at))) }
                }
            }
            guard refusals.isEmpty else {
                decision.refused = text(refusals)
                return decision
            }

            let ids = Set(candidates.map { BrokerEvents.recordId(accountId: accountId, importKey: $0.importKey) })
            let byId = Dictionary(try ctx.fetch(FetchDescriptor<BrokerEvent>(predicate: #Predicate { ids.contains($0.id) }))
                .map { ($0.id, $0) }) { first, _ in first }
            let match = saved.match(candidates, unpaired: unpaired, kinds: endpoint.kinds, accountId: accountId, byId: byId)
            decision.match = match
            var why: [String] = []
            if !match.unmatched.isEmpty {
                why.append("\(kindList(match.unmatchedKinds)) at or before the statements' last row "
                    + "(\(Funds.dayRange(statementEnd...statementEnd))) match no row saved from them")
            }
            if !match.changed.isEmpty {
                why.append("\(match.changed.count) saved under the same key or statement ID differ from what the API reports")
            }
            if !why.isEmpty { decision.refused = why.joined(separator: "; ") }
            return decision
        }

        // MARK: - Valuing

        struct Valued {
            let candidate: Candidate
            let instrumentKey: String?
            let amountEur: Decimal
            let rate: Decimal?
        }

        struct Valuation {
            var save: [Valued] = []
            // New items not saved, and what the first of them waits for.
            var waiting = 0
            var waitingFor: String?
            var waitingIsUnusual = false
            var refused: String?
        }

        // Longer than the ECB's longest regular gap, Easter's: from Thursday's rates to Tuesday's afternoon.
        static let usualWait: TimeInterval = 5 * 86_400

        // A euro item at its amount; any other at the ECB rate of its UTC day in cents, half up, as a statement
        // import values its row (D21), and only once the ECB has published on or after that day, so no later fetch
        // can give it another rate (D26). Nothing from the first item that can't be valued yet on is saved: the next
        // run reads back to a week before the newest saved event of the endpoint's kinds, so it reads it again.
        static func value(_ fresh: [(Candidate, String?)], rates: ECBRates?, fetchProblem: String?, now: Date) -> Valuation {
            var valuation = Valuation()
            var refusals = Set<Refusal>()
            var valued: [Valued] = []
            var firstWaiting: Date?
            for (c, key) in fresh.sorted(by: { $0.0.occurredAt < $1.0.occurredAt }) {
                guard let need = BrokerEvents.rateNeeded(currency: c.currency, counterCurrency: c.counterCurrency, at: c.occurredAt)
                else {
                    valued.append(Valued(candidate: c, instrumentKey: key, amountEur: c.amount, rate: nil))
                    continue
                }
                let day = Funds.dayStart(c.occurredAt)
                let lookup = rates?.lookup(need) ?? .notCovered
                switch lookup {
                case .rate(let found):
                    let amountEur = c.currency == eur ? c.amount : Funds.cents(c.amount / found.rate)
                    valued.append(Valued(candidate: c, instrumentKey: key, amountEur: amountEur, rate: found.rate))
                case .notYet, .notCovered:
                    guard firstWaiting == nil else { continue }
                    firstWaiting = c.occurredAt
                    // A failed fetch is what it waits for, not a publication that may be out already.
                    if let fetchProblem {
                        valuation.waitingFor = "the ECB's rates, which couldn't be fetched (\(fetchProblem))"
                    } else {
                        valuation.waitingFor = "the ECB's \(need.currency) rate of \(Funds.dayRange(day...day))"
                    }
                    valuation.waitingIsUnusual = fetchProblem != nil || now.timeIntervalSince(c.occurredAt) > usualWait
                case .tooOld:
                    refusals.insert(.noRate(need.currency, day))
                case .unpublished:
                    refusals.insert(.unpublishedCurrency(need.currency))
                }
            }
            guard refusals.isEmpty else {
                valuation.refused = text(refusals)
                return valuation
            }
            valuation.save = firstWaiting.map { first in valued.filter { $0.candidate.occurredAt < first } } ?? valued
            valuation.waiting = fresh.count - valuation.save.count
            return valuation
        }

        // MARK: - Mapping

        // An API item as the event it would be saved as: units positive, cash signed by kind, in the
        // wallet it moved.
        struct Candidate {
            let kind: BrokerEventKind
            let occurredAt: Date
            let apiTicker: String?
            let isin: String?
            let name: String?
            let units: Decimal?
            let amount: Decimal
            var currency = eur
            let importKey: String
            var transfer = false
            // The key a statement saves a fill's row under: Trading 212's ID is "EOF" and the fill's id (D25).
            var statementKey: String?
            // A conversion's net amount received (to + fee), its fee (≤ 0) and both currencies, as a statement saves it.
            var counterAmount: Decimal?
            var counterCurrency: String?
            var fee: Decimal?
            var feeCurrency: String?
        }

        enum Refusal: Hashable {
            case unknownType(String)
            case returnOfCapital(String)
            case noSide
            // Cash movements in another currency on this UTC day that aren't one conversion.
            case unpairedConversion(Date)
            case unpublishedCurrency(String)
            // No ECB rate in the week up to this UTC day.
            case noRate(String, Date)
        }

        enum Mapped {
            case event(Candidate)
            case refused(Refusal)
            // Cash movements in one second, touching another wallet, that aren't one conversion.
            case unpaired(Unpaired)
        }

        struct Unpaired {
            struct Leg: Hashable {
                let type: String
                let currency: String
                let amount: Decimal
            }

            let at: Date
            let legs: [Leg]

            // What a statement's conversion rows at a second moved, as cash movements: what left one wallet, what
            // reached the other before the fee, and the fee.
            static func legs(of print: BrokerEvents.Fingerprint) -> [Leg] {
                guard let amount = print.amount, let currency = print.currency, let received = print.counterAmount,
                      let to = print.counterCurrency else { return [] }
                let fee = print.fee ?? 0
                return [Leg(type: "WITHDRAW", currency: currency, amount: abs(amount)),
                        Leg(type: "DEPOSIT", currency: to, amount: received - fee)]
                    + (fee == 0 ? [] : [Leg(type: "FEE", currency: to, amount: abs(fee))])
            }
        }

        // A trade moves its net value; a split leg (SELL closes, BUY opens) moves no cash and is saved
        // in euros, like a statement's. Any other corporate action isn't modelled.
        static func map(_ f: Trading212Fill) -> Mapped {
            let kind: BrokerEventKind
            switch (f.type, f.side) {
            case ("TRADE", "BUY"): kind = .buy
            case ("TRADE", "SELL"): kind = .sell
            case ("STOCK_SPLIT", "SELL"): kind = .splitClose
            case ("STOCK_SPLIT", "BUY"): kind = .splitOpen
            case ("TRADE", _), ("STOCK_SPLIT", _): return .refused(.noSide)
            default: return .refused(.unknownType(f.type ?? "a fill without a type"))
            }
            let trade = kind == .buy || kind == .sell
            let amount = kind == .buy ? -abs(f.netValue) : kind == .sell ? abs(f.netValue) : 0
            return .event(Candidate(
                kind: kind, occurredAt: second(f.filledAt), apiTicker: f.instrument.ticker, isin: f.instrument.isin,
                name: f.instrument.name, units: abs(f.quantity), amount: amount, currency: trade ? f.walletCurrency : eur,
                importKey: "t212:v1:fill:\(f.id)", statementKey: "t212:v1:EOF\(f.id)"))
        }

        static func map(_ d: Trading212Dividend) -> Mapped {
            let type = d.type ?? ""
            if type.contains("RETURN_OF_CAPITAL") { return .refused(.returnOfCapital(type)) }
            let key = d.reference.map { "t212:v1:div:\($0)" }
                ?? "t212:v1:div:\(d.instrument.ticker):\(Trading212CSV.keyTime.string(from: d.paidOn)):\(d.amount)"
            return .event(Candidate(
                kind: .dividend, occurredAt: second(d.paidOn), apiTicker: d.instrument.ticker, isin: d.instrument.isin,
                name: d.instrument.name, units: d.quantity.map(abs), amount: d.amount, currency: d.currency ?? eur, importKey: key))
        }

        // Cash movements as events. Trading 212 reports a conversion as a withdrawal and a deposit in the same second
        // in two currencies, with its fee, if any, in the currency received and the deposit before it: one conversion
        // event, as a statement saves its row, keyed t212:v1:conv:<withdrawal's reference>+<deposit's reference>
        // (D26). A second whose deposits or withdrawals touch another wallet is read only as exactly that; anything
        // else there is unpaired, matched against the statements' conversion rows where they cover it.
        static func map(_ items: [Trading212Transaction]) -> [Mapped] {
            let legTypes: Set<String> = ["WITHDRAW", "DEPOSIT", "FEE"]
            // Pages can shift while they're read, so an item can come twice.
            var seen = Set<String>()
            let unique = items.filter { seen.insert(reference($0)).inserted }
            let legs = Dictionary(grouping: unique.filter { legTypes.contains($0.type) }) { second($0.dateTime) }
            let conversions = Set(legs.filter { $0.value.contains { $0.type != "FEE" && $0.currency != eur } }.keys)
            return unique.filter { !legTypes.contains($0.type) || !conversions.contains(second($0.dateTime)) }.map(map)
                + conversions.sorted().map { conversion(legs[$0]!, at: $0) }
        }

        static func conversion(_ legs: [Trading212Transaction], at time: Date) -> Mapped {
            let from = legs.filter { $0.type == "WITHDRAW" }, to = legs.filter { $0.type == "DEPOSIT" }
            let fees = legs.filter { $0.type == "FEE" }
            guard from.count == 1, to.count == 1, fees.count <= 1, from[0].currency != to[0].currency,
                  from[0].currency == eur || to[0].currency == eur, fees.allSatisfy({ $0.currency == to[0].currency })
            else { return .unpaired(Unpaired(at: time, legs: legs.map { .init(type: $0.type, currency: $0.currency, amount: abs($0.amount)) })) }
            let fee = fees.first.map { -abs($0.amount) } ?? 0
            return .event(Candidate(
                kind: .conversion, occurredAt: time, apiTicker: nil, isin: nil, name: nil, units: nil, amount: -abs(from[0].amount),
                currency: from[0].currency, importKey: "t212:v1:conv:\(reference(from[0]))+\(reference(to[0]))",
                counterAmount: abs(to[0].amount) + fee, counterCurrency: to[0].currency, fee: fee, feeCurrency: to[0].currency))
        }

        // Its reference, or what it says when it has none.
        static func reference(_ t: Trading212Transaction) -> String {
            t.reference ?? "tx:\(t.type):\(Trading212CSV.keyTime.string(from: t.dateTime)):\(t.currency)\(t.amount)"
        }

        // Signed by type. A transfer is money in or out like a deposit or withdrawal.
        static func map(_ t: Trading212Transaction) -> Mapped {
            let kind: BrokerEventKind, amount: Decimal
            switch t.type {
            case "DEPOSIT": (kind, amount) = (.deposit, abs(t.amount))
            case "WITHDRAW": (kind, amount) = (.withdrawal, -abs(t.amount))
            case "TRANSFER": (kind, amount) = (t.amount < 0 ? .withdrawal : .deposit, t.amount)
            case "INTEREST_ON_FREE_CASH", "LENDING_INTEREST": (kind, amount) = (.interest, abs(t.amount))
            case "FEE": (kind, amount) = (.fee, -abs(t.amount))
            default: return .refused(.unknownType(t.type))
            }
            return .event(Candidate(
                kind: kind, occurredAt: second(t.dateTime), apiTicker: nil, isin: nil, name: nil, units: nil, amount: amount,
                currency: t.currency, importKey: "t212:v1:\(reference(t))", transfer: t.type == "TRANSFER"))
        }

        // MARK: - Matching

        // The account's saved events, for matching API items against.
        struct Saved {
            let events: [BrokerEvent]
            let byKey: [String: BrokerEvent]
            let resolver: Stocks.KeyResolver
            // The statements' last event: anything up to it is already in them.
            let statementEnd: Date?

            init(_ events: [BrokerEvent]) {
                self.events = events
                byKey = Dictionary(events.map { ($0.importKey, $0) }) { first, _ in first }
                resolver = Stocks.KeyResolver(events.compactMap { e in
                    BrokerEventKind(rawValue: e.kind).map {
                        Stocks.Event(kind: $0, occurredAt: e.occurredAt, instrumentKey: e.instrumentKey, ticker: e.ticker,
                                     isin: e.isin, amount: e.amount, currency: e.currency, importKey: e.importKey)
                    }
                })
                statementEnd = events.filter { $0.source == BrokerEvents.statementSource }.map(\.occurredAt).max()
            }

            // How far back a run reads an endpoint: a week before the newest saved event of its kinds. nil before
            // any statement.
            func stopBefore(_ endpoint: Trading212Endpoint) -> Date? {
                guard let statementEnd else { return nil }
                let newest = events.filter { BrokerEventKind(rawValue: $0.kind).map(endpoint.kinds.contains) ?? false }
                    .map(\.occurredAt).max() ?? statementEnd
                return newest.addingTimeInterval(-Double(overlapDays) * 86_400)
            }

            func key(of c: Candidate) -> String? {
                c.apiTicker.map { resolver.key(apiTicker: $0, isin: c.isin) }
            }

            // Up to the statements' last row and the clock slack after it.
            func covers(_ u: Unpaired) -> Bool {
                statementEnd.map { u.at <= $0.addingTimeInterval(BrokerEvents.clockSlack) } ?? false
            }

            func fingerprint(of c: Candidate, at time: Date? = nil) -> BrokerEvents.Fingerprint {
                BrokerEvents.Fingerprint(kind: c.kind, instrumentKey: key(of: c), units: c.units, amount: c.amount,
                                         currency: c.currency, counterAmount: c.counterAmount, counterCurrency: c.counterCurrency,
                                         fee: c.fee, at: time ?? c.occurredAt)
            }

            // Import keys of the statement events of these kinds by fingerprint, each to be claimed once.
            func statementPrints(_ kinds: Set<BrokerEventKind>) -> [BrokerEvents.Fingerprint: [String]] {
                events.filter { $0.source == BrokerEvents.statementSource }
                    .compactMap { e in BrokerEvents.Fingerprint(e).map { ($0, e.importKey) } }
                    .filter { kinds.contains($0.0.kind) }
                    .reduce(into: [:]) { $0[$1.0, default: []].append($1.1) }
            }

            struct Match {
                var fresh: [(Candidate, String?)] = []
                var byKey = 0
                // As the statement row whose ID names the fill.
                var byStatementId = 0
                var byFingerprint = 0
                // Fees within a minute of a statement row with their amount (D26).
                var byNearTime = 0
                // Covered by the statements and matched by nothing.
                var unmatched: [Candidate] = []
                var changed: [String] = []
                // Import keys of the items found saved, and of the statement rows claimed.
                var matched = Set<String>()
                var claimed = Set<String>()
                // Import keys of the statement rows of these kinds left unclaimed, by fingerprint.
                var unclaimed: [BrokerEvents.Fingerprint: [String]] = [:]

                var alreadySaved: Int { byKey + byStatementId + byFingerprint + byNearTime }
                var unmatchedKinds: [BrokerEventKind: Int] { unmatched.reduce(into: [:]) { $0[$1.kind, default: 0] += 1 } }
            }

            // First by key, for every item: an event saved under its key or id (from an earlier run, or a statement
            // whose ID is the API's reference), else, for a fill, the statement row whose ID names it, unless another
            // item claimed it. A statement and the API time a fill differently (a limit order's row when it was
            // placed), so the ID decides, never the time. Found by key with another kind, units or cash, it's
            // changed. Then the rest by fingerprint against the statement rows left, whatever its time, and only then a
            // fee within a minute of a fee row with its amount. Cash movements in a covered second that aren't one
            // conversion are the statement's conversion rows at that second when those account for every one of them,
            // and unmatched otherwise. Each statement row is claimed once. What matched nothing is unmatched where the
            // statements cover it and new after them.
            func match(_ candidates: [Candidate], unpaired: [Unpaired] = [], kinds: Set<BrokerEventKind>, accountId: UUID,
                       byId: [UUID: BrokerEvent]) -> Match {
                var result = Match()
                var pool = statementPrints(kinds)
                func found(_ c: Candidate, as e: BrokerEvent) -> Bool {
                    if e.source == BrokerEvents.statementSource, result.claimed.insert(e.importKey).inserted,
                       let print = BrokerEvents.Fingerprint(e) {
                        pool[print]?.removeAll { $0 == e.importKey }
                        if pool[print]?.isEmpty == true { pool[print] = nil }
                    }
                    guard BrokerEvents.same(e, kind: c.kind, units: c.units, amount: c.amount, counterAmount: c.counterAmount,
                                            fee: c.fee) else {
                        result.changed.append(c.importKey)
                        return false
                    }
                    result.matched.insert(c.importKey)
                    return true
                }
                var left: [Candidate] = []
                for c in candidates {
                    if let e = byKey[c.importKey] ?? byId[BrokerEvents.recordId(accountId: accountId, importKey: c.importKey)] {
                        if found(c, as: e) { result.byKey += 1 }
                    } else if let key = c.statementKey, let row = byKey[key], row.source == BrokerEvents.statementSource,
                              !result.claimed.contains(key) {
                        if found(c, as: row) { result.byStatementId += 1 }
                    } else {
                        left.append(c)
                    }
                }
                func claim(_ print: BrokerEvents.Fingerprint, for c: Candidate) {
                    let key = pool[print]!.removeFirst()
                    if pool[print]?.isEmpty == true { pool[print] = nil }
                    result.claimed.insert(key)
                    result.matched.insert(c.importKey)
                }
                var notExact: [Candidate] = []
                for c in left {
                    let print = fingerprint(of: c)
                    guard pool[print] != nil else {
                        notExact.append(c)
                        continue
                    }
                    claim(print, for: c)
                    result.byFingerprint += 1
                }
                // An ADR fee the API times seconds before its row, once every exact match is made (D26).
                var notMatched: [Candidate] = []
                for c in notExact.sorted(by: { $0.occurredAt < $1.occurredAt }) {
                    let near = pool.keys.filter { BrokerEvents.sameFee($0, amount: c.amount, currency: c.currency, at: c.occurredAt) }
                    guard c.kind == .fee, let print = near.min(by: { $0.second! < $1.second! }) else {
                        notMatched.append(c)
                        continue
                    }
                    claim(print, for: c)
                    result.byNearTime += 1
                }
                for u in unpaired {
                    let rows = pool.filter { $0.key.kind == .conversion && $0.key.second == u.at }
                    let legs = rows.flatMap { print, keys in keys.flatMap { _ in Unpaired.legs(of: print) } }
                    guard !rows.isEmpty, Dictionary(legs.map { ($0, 1) }, uniquingKeysWith: +)
                        == Dictionary(u.legs.map { ($0, 1) }, uniquingKeysWith: +) else {
                        result.unmatched.append(Candidate(kind: .conversion, occurredAt: u.at, apiTicker: nil, isin: nil, name: nil,
                                                          units: nil, amount: 0, importKey: "t212:v1:unpaired:\(u.at)"))
                        continue
                    }
                    for (print, keys) in rows {
                        pool[print] = nil
                        result.claimed.formUnion(keys)
                        result.byFingerprint += keys.count
                    }
                }
                result.unclaimed = pool
                let end = statementEnd ?? .distantPast
                let unmatchedDividends = Set(pool.keys.filter { $0.kind == .dividend }.map { DividendDay($0.key, $0.day) })
                for c in notMatched {
                    if covered(c, end: end, unmatchedDividends: unmatchedDividends) {
                        result.unmatched.append(c)
                    } else {
                        result.fresh.append((c, key(of: c)))
                    }
                }
                return result
            }

            struct DividendDay: Hashable {
                let key: String?
                let day: Date?
                init(_ key: String?, _ day: Date?) { self.key = key; self.day = day }
            }

            // Whether the statements cover an item that matched nothing, so it can't be new: up to their
            // last row and the clock slack after it. A dividend is matched by its UTC day and may be dated midnight, so one paid on an
            // earlier day; on their last day, one whose stock still has a statement dividend that day
            // left unmatched, since it may be that row with another amount.
            func covered(_ c: Candidate, end: Date, unmatchedDividends: Set<DividendDay>) -> Bool {
                guard c.kind == .dividend else { return c.occurredAt <= end.addingTimeInterval(BrokerEvents.clockSlack) }
                let day = Funds.dayStart(c.occurredAt), last = Funds.dayStart(end)
                return day < last || (day == last && unmatchedDividends.contains(DividendDay(key(of: c), day)))
            }
        }

        // MARK: - Helpers

        static let eur = "EUR"

        static func second(_ date: Date) -> Date {
            Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.rounded(.down))
        }

        static func text(_ refusals: Set<Refusal>) -> String {
            var parts: [String] = []
            let days = refusals.compactMap { if case .unpairedConversion(let d) = $0 { d } else { nil } }.sorted()
            if !days.isEmpty {
                parts.append("cash movements in another currency on \(days.map { Funds.dayRange($0...$0) }.joined(separator: ", ")) "
                    + "don't form one currency conversion (a withdrawal and a deposit in the same second, one of them in "
                    + "euros, with at most one fee, in the currency received); import a statement covering "
                    + "\(days.count == 1 ? "that day" : "those days") from the Mac")
            }
            let unpublished = refusals.compactMap { if case .unpublishedCurrency(let c) = $0 { c } else { nil } }.sorted()
            if !unpublished.isEmpty { parts.append("the ECB publishes no rate for \(unpublished.joined(separator: " or "))") }
            let missing = refusals.compactMap { if case .noRate(let c, let d) = $0 { (d, c) } else { nil } }.sorted { $0 < $1 }
            for (day, currency) in missing {
                parts.append("the ECB published no \(currency) rate in the week up to \(Funds.dayRange(day...day))")
            }
            let types = refusals.compactMap { if case .unknownType(let t) = $0 { t } else { nil } }.sorted()
            if !types.isEmpty { parts.append("Trading 212 reports \(types.joined(separator: ", ")), which the app doesn't model") }
            let returns = refusals.compactMap { if case .returnOfCapital(let t) = $0 { t } else { nil } }.sorted()
            if !returns.isEmpty { parts.append("returns of capital (\(returns.joined(separator: ", "))) aren't modelled") }
            if refusals.contains(.noSide) { parts.append("a fill came without its side") }
            return parts.joined(separator: "; ")
        }

        // "2 buys and 1 dividend".
        static func kindList(_ counts: [BrokerEventKind: Int]) -> String {
            let parts = BrokerEventKind.allCases.compactMap { kind in
                counts[kind].map { "\($0) \(noun(kind))\($0 == 1 ? "" : "s")" }
            }
            return parts.count > 1 ? parts.dropLast().joined(separator: ", ") + " and " + parts.last! : parts.first ?? ""
        }

        private static func noun(_ kind: BrokerEventKind) -> String {
            switch kind {
            case .buy: "buy"
            case .sell: "sale"
            case .splitClose: "split close"
            case .splitOpen: "split open"
            case .dividend: "dividend"
            case .interest: "interest payment"
            case .fee: "fee"
            case .deposit: "deposit"
            case .withdrawal: "withdrawal"
            case .conversion: "conversion"
            }
        }
    }
}

extension Trading212Endpoint {
    // The broker event kinds an endpoint reports.
    var kinds: Set<BrokerEventKind> {
        switch self {
        case .orders: [.buy, .sell, .splitClose, .splitOpen]
        case .dividends: [.dividend]
        case .transactions: [.deposit, .withdrawal, .interest, .fee, .conversion]
        case .summary, .positions: []
        }
    }
}
