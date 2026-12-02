import Foundation
import SwiftData
import CoreModel
import CoreIntegrations

extension CoreLogic {
    // A Trading 212 account's history from the API, once its statements are imported (D23, D25). Each
    // endpoint (orders, dividends, cash movements) is read newest first, back to a week before the
    // newest event saved of its kinds. An item is first matched to a saved event: by key, as the
    // statement row whose ID names it, or by fingerprint against a statement row. One that matches
    // nothing is saved under its API key after the statements' last event; at or before it, nothing
    // from that endpoint is saved and the kinds are named, so nothing is ever counted twice. Each
    // endpoint saves at once at the end; one cut short keeps what it fetched in the cache and goes on
    // from there next time.
    public enum Trading212Sync {
        public struct EndpointOutcome: Equatable, Sendable {
            public let endpoint: Trading212Endpoint
            public var inserted = 0
            // Matched to a saved event, by key or fingerprint.
            public var alreadySaved = 0
            // Transfers saved as deposits or withdrawals; the account is the only one at Trading 212,
            // but one is worth checking.
            public var transfers = 0
            // Nothing from the endpoint was saved, and why.
            public var refused: String?
            public var missingScope: String?
            // Stopped before the end, and why; what was fetched waits in the cache for the next run.
            public var unfinished: String?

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
            account: Account, source: any Trading212Source, cache: inout Trading212Cache,
            store: any Trading212CacheStore, in ctx: ModelContext, now: Date = .now
        ) async -> Outcome {
            var outcome = Outcome()
            outcome.endpoints.append(await sync(
                .orders, resume: \.orders, fetch: { try await source.orders(nextPagePath: $0) }, date: \.filledAt, map: map,
                account: account, cache: &cache, store: store, in: ctx, now: now))
            outcome.endpoints.append(await sync(
                .dividends, resume: \.dividends, fetch: { try await source.dividends(nextPagePath: $0) }, date: \.paidOn,
                map: map, account: account, cache: &cache, store: store, in: ctx, now: now))
            outcome.endpoints.append(await sync(
                .transactions, resume: \.transactions, fetch: { try await source.transactions(nextPagePath: $0) },
                date: \.dateTime, map: map, account: account, cache: &cache, store: store, in: ctx, now: now))
            return outcome
        }

        @MainActor
        private static func sync<Item: Codable & Equatable & Sendable>(
            _ endpoint: Trading212Endpoint, resume: WritableKeyPath<Trading212Cache, Trading212Cache.Resume<Item>?>,
            fetch: (String?) async throws -> Trading212Page<Item>, date: (Item) -> Date, map: (Item) -> Mapped,
            account: Account, cache: inout Trading212Cache, store: any Trading212CacheStore, in ctx: ModelContext, now: Date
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
            for (c, key) in fresh {
                ctx.insert(BrokerEvent(
                    id: BrokerEvents.recordId(accountId: accountId, importKey: c.importKey), account: account,
                    kind: c.kind.rawValue, occurredAt: c.occurredAt, instrumentKey: key, ticker: c.apiTicker, isin: c.isin,
                    name: c.name, units: c.units, amount: c.amount, currency: eur, amountEur: c.amount,
                    source: BrokerEvents.apiSource, importKey: c.importKey, createdAt: now, updatedAt: now))
            }
            do {
                try ctx.saveTouchingChanges(now: now)
            } catch {
                ctx.rollbackRefetching()
                outcome.refused = "couldn't be saved (\(error))"
                return outcome
            }
            outcome.inserted = fresh.count
            outcome.transfers = fresh.filter(\.0.transfer).count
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
            _ endpoint: Trading212Endpoint, _ items: [Item], date: (Item) -> Date, map: (Item) -> Mapped, saved: Saved,
            accountId: UUID, in ctx: ModelContext
        ) throws -> Decision? {
            guard let statementEnd = saved.statementEnd, let stopBefore = saved.stopBefore(endpoint) else { return nil }
            var decision = Decision()
            var refusals = Set<Refusal>()
            var seen = Set<String>()
            var candidates: [Candidate] = []
            // The last page reaches past the window: what lies beyond it is already saved.
            for item in items where date(item) >= stopBefore {
                decision.items += 1
                switch map(item) {
                case .event(let c):
                    // Pages can shift while they're read, so an item can come twice.
                    if seen.insert(c.importKey).inserted { candidates.append(c) }
                case .refused(let r):
                    refusals.insert(r)
                }
            }
            guard refusals.isEmpty else {
                decision.refused = text(refusals)
                return decision
            }

            let ids = Set(candidates.map { BrokerEvents.recordId(accountId: accountId, importKey: $0.importKey) })
            let byId = Dictionary(try ctx.fetch(FetchDescriptor<BrokerEvent>(predicate: #Predicate { ids.contains($0.id) }))
                .map { ($0.id, $0) }) { first, _ in first }
            let match = saved.match(candidates, kinds: endpoint.kinds, accountId: accountId, byId: byId)
            decision.match = match
            guard match.unmatched.isEmpty, match.changed.isEmpty else {
                var why: [String] = []
                if !match.unmatched.isEmpty {
                    why.append("\(kindList(match.unmatchedKinds)) at or before the statements' last row "
                        + "(\(Funds.dayRange(statementEnd...statementEnd))) match no row saved from them")
                }
                if !match.changed.isEmpty {
                    why.append("\(match.changed.count) saved under the same key or statement ID differ from what the API reports")
                }
                decision.refused = why.joined(separator: "; ")
                return decision
            }
            // Saving needs euros: the phone has no ECB rates (D21).
            let foreign = Set(match.fresh.map(\.0.currency)).subtracting([eur])
            if !foreign.isEmpty { decision.refused = text(Set(foreign.map(Refusal.foreignWallet))) }
            return decision
        }

        // MARK: - Mapping

        // An API item as the event it would be saved as: units positive, cash signed by kind, in the
        // wallet it moved. Only euros can be saved; another wallet's item can still match a statement row.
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
            // The keys a statement saves this item's row under, with each form's name: a fill's row is keyed by
            // Trading 212's ID, "EOF" and the fill's id (or its order's).
            var statementKeys: [(form: String, key: String)] = []
        }

        enum Refusal: Hashable {
            case foreignWallet(String)
            case unknownType(String)
            case returnOfCapital(String)
            case noSide
        }

        enum Mapped {
            case event(Candidate)
            case refused(Refusal)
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
                importKey: "t212:v1:fill:\(f.id)",
                statementKeys: [("EOF<fill id>", "t212:v1:EOF\(f.id)")] + (f.orderId.map { [("EOF<order id>", "t212:v1:EOF\($0)")] } ?? [])))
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
            let key = t.reference.map { "t212:v1:\($0)" }
                ?? "t212:v1:tx:\(t.type):\(Trading212CSV.keyTime.string(from: t.dateTime)):\(t.currency)\(t.amount)"
            return .event(Candidate(
                kind: kind, occurredAt: second(t.dateTime), apiTicker: nil, isin: nil, name: nil, units: nil, amount: amount,
                currency: t.currency, importKey: key, transfer: t.type == "TRANSFER"))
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

            func fingerprint(of c: Candidate) -> BrokerEvents.Fingerprint? {
                // Only a euro item's amount is its euro amount.
                BrokerEvents.Fingerprint(kind: c.kind, instrumentKey: key(of: c), units: c.units, amount: c.amount,
                                         currency: c.currency, amountEur: c.currency == eur ? c.amount : nil, at: c.occurredAt)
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
                // By a statement's key form, by form.
                var byStatementKeyForm: [String: Int] = [:]
                var byFingerprint = 0
                // Covered by the statements and matched by nothing.
                var unmatched: [Candidate] = []
                var changed: [String] = []
                // Import keys of the items found saved, and of the statement rows claimed.
                var matched = Set<String>()
                var claimed = Set<String>()
                // Import keys of the statement rows of these kinds left unclaimed, by fingerprint.
                var unclaimed: [BrokerEvents.Fingerprint: [String]] = [:]

                var alreadySaved: Int { byKey + byStatementKeyForm.values.reduce(0, +) + byFingerprint }
                var unmatchedKinds: [BrokerEventKind: Int] { unmatched.reduce(into: [:]) { $0[$1.kind, default: 0] += 1 } }
            }

            // First by key, for every item: an event saved under its key or id (from an earlier run, or a statement
            // whose ID is the API's reference), else the statement row its statement key form names, unless another
            // item claimed it. A statement and the API time a fill differently (a limit order's row when it was
            // placed), so the ID decides, never the time. Found by key with another kind, units or cash, it's
            // changed. Then the rest by fingerprint against the statement rows left, whatever its time. Each
            // statement row is claimed once. What matched nothing is unmatched where the statements cover it and
            // new after them.
            func match(_ candidates: [Candidate], kinds: Set<BrokerEventKind>, accountId: UUID, byId: [UUID: BrokerEvent]) -> Match {
                var result = Match()
                var pool = statementPrints(kinds)
                func found(_ c: Candidate, as e: BrokerEvent) -> Bool {
                    if e.source == BrokerEvents.statementSource, result.claimed.insert(e.importKey).inserted,
                       let print = BrokerEvents.Fingerprint(e) {
                        pool[print]?.removeAll { $0 == e.importKey }
                        if pool[print]?.isEmpty == true { pool[print] = nil }
                    }
                    guard Self.same(e, c) else {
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
                    } else if let (form, row) = statementRow(of: c, claimed: result.claimed) {
                        if found(c, as: row) { result.byStatementKeyForm[form, default: 0] += 1 }
                    } else {
                        left.append(c)
                    }
                }
                var notMatched: [Candidate] = []
                for c in left {
                    guard let print = fingerprint(of: c), let key = pool[print]?.first else {
                        notMatched.append(c)
                        continue
                    }
                    pool[print]?.removeFirst()
                    if pool[print]?.isEmpty == true { pool[print] = nil }
                    result.claimed.insert(key)
                    result.matched.insert(c.importKey)
                    result.byFingerprint += 1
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

            // The statement row one of the item's statement key forms names, first form first, unless claimed.
            private func statementRow(of c: Candidate, claimed: Set<String>) -> (form: String, event: BrokerEvent)? {
                for (form, key) in c.statementKeys {
                    if let e = byKey[key], e.source == BrokerEvents.statementSource, !claimed.contains(key) { return (form, e) }
                }
                return nil
            }

            // A split leg moves no cash (the import saves it with none, whatever market value the statement prints
            // in Total), so only its kind and units are compared.
            static func same(_ e: BrokerEvent, _ c: Candidate) -> Bool {
                e.kind == c.kind.rawValue && e.units == c.units
                    && (c.kind == .splitClose || c.kind == .splitOpen || e.amount == c.amount)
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
            let wallets = Set(refusals.compactMap { if case .foreignWallet(let c) = $0 { c } else { nil } }).sorted()
            if !wallets.isEmpty {
                parts.append("activity in a \(wallets.joined(separator: " or ")) wallet can't be followed from the API (it doesn't "
                    + "report conversions); import a statement covering it from the Mac")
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
        case .transactions: [.deposit, .withdrawal, .interest, .fee]
        case .summary, .positions: []
        }
    }
}
