import Foundation
import SwiftData
import CoreModel
import CoreIntegrations

extension CoreLogic.Trading212Sync {
    // What the DEBUG verify tool finds before the API sync is trusted (gate G2): every item the API
    // reaches, matched against the statement events. Counts and booleans only, never an amount, a
    // name, an id or a date, and nothing is saved.
    public struct VerifyReport: Codable, Equatable, Sendable {
        public struct Endpoint: Codable, Equatable, Sendable {
            public var pages = 0
            public var items = 0
            // Read to the last page.
            public var complete = false
            public var problem: String?
            // The API's own types, by count.
            public var types: [String: Int] = [:]
            // Items the sync refuses: an action it doesn't model, or one after the statements in another wallet.
            public var refused = 0
            public var matchedByKey = 0
            // Matched only through the statement ID a fill's id names, under the one form "EOF<fill id>" (kept as a
            // dictionary so earlier reports still read the same).
            public var matchedByStatementKeyForm: [String: Int] = [:]
            // Items whose order's id read as a statement ID ("EOF<order id>") names a statement row; the sync never
            // matches by it.
            public var orderIdFormRows = 0
            public var matchedByFingerprint = 0
            // Found under their own key or the statement ID their fill id names, with another kind, units or cash.
            public var changed = 0
            // Up to the statements' last row and matched by nothing, by kind.
            public var unmatched: [String: Int] = [:]
            // Of those, the ones a statement row matches but for a second or two (a day for dividends).
            public var nearMisses: [String: Int] = [:]
            // After the statements' last row: what the sync would save.
            public var newerThanStatements = 0
            // Statement rows of these kinds from the day the API reaches back to with no API item, by kind.
            public var statementRowsWithoutTwin: [String: Int] = [:]
            public var oldestItemDaysAgo: Int?
            // Whether the API reaches the first statement row of these kinds; nil without one.
            public var reachesFirstStatementRow: Bool?
            // Each item no newer than the one before it, across pages: the order the stop rule relies
            // on. nil without items.
            public var newestFirst: Bool?
            public var pageSpans: [PageSpan] = []
            // The sync's own decision over its own window (from a week before the newest saved event of these
            // kinds), on the pages it reads itself: the items there, those it finds saved, those the statements cover
            // that match nothing (by kind), those that differ from the event their key or statement ID names, and
            // what it would save. syncRefuses is nil without statement events, when the walk stopped short of the
            // window's start, or when the decision failed (then named in problem).
            public var syncWindowItems = 0
            public var syncWindowAlreadySaved = 0
            public var syncWindowUnmatched: [String: Int] = [:]
            public var syncWindowChanged = 0
            public var syncWouldSave = 0
            public var syncRefuses: Bool?

            public init() {}
        }

        // A page's size, and how long before the report its newest and oldest items happened; nil
        // for an empty page.
        public struct PageSpan: Codable, Equatable, Sendable {
            public var items: Int
            public var newestSecondsAgo: Int?
            public var oldestSecondsAgo: Int?
        }

        public var orders = Endpoint()
        public var dividends = Endpoint()
        public var transactions = Endpoint()
        // Every split leg in the API's reach is a statement leg, with STOCK_SPLIT SELL read as the
        // close and BUY as the open, and every statement leg there has its API fill; nil with none.
        public var splitsReproduced: Bool?

        public init() {}
    }

    // Trading 212 allows 20 history requests a minute.
    static let verifyPause: Duration = .milliseconds(3100)
    static let verifyRetryPause: Duration = .seconds(61)
    static let verifyRetries = 2
    static let verifyMaxPages = 400

    // Walks every page of the three endpoints, pausing before each request after the first, and
    // matches what it finds. Reads the account's events; writes nothing.
    @MainActor
    public static func verify(
        account: Account, source: any Trading212Source, in ctx: ModelContext, now: Date = .now,
        pause: (Duration) async -> Void
    ) async throws -> VerifyReport {
        let accountId = account.id
        let saved = Saved(try ctx.fetch(FetchDescriptor<BrokerEvent>(predicate: #Predicate { $0.account?.id == accountId })))
        var requests = 0

        func walk<Item: Sendable>(_ fetch: (String?) async throws -> Trading212Page<Item>) async -> Walk<Item> {
            var walk = Walk<Item>()
            var path: String?
            var retries = 0
            while walk.pages < verifyMaxPages {
                if requests > 0 { await pause(retries > 0 ? verifyRetryPause : verifyPause) }
                requests += 1
                let page: Trading212Page<Item>
                do {
                    page = try await fetch(path)
                } catch let error as Trading212Error where error.status == 429 && retries < verifyRetries {
                    retries += 1
                    continue
                } catch let error as Trading212Error {
                    walk.problem = error.status == 429 ? "rate limited"
                        : error.missingScope.map { "the key lacks \($0)" } ?? "Trading 212 answered \(error.status)"
                    return walk
                } catch {
                    walk.problem = "the request failed or its answer couldn't be read"
                    return walk
                }
                retries = 0
                walk.pages += 1
                walk.items += page.items
                walk.pageSizes.append(page.items.count)
                guard let next = page.nextPagePath, next != path else {
                    walk.complete = true
                    return walk
                }
                path = next
            }
            walk.problem = "more than \(verifyMaxPages) pages"
            return walk
        }

        var report = VerifyReport()
        // As in the sync, an event is also looked up by id (one synced before its account, say).
        let byId = Dictionary(try ctx.fetch(FetchDescriptor<BrokerEvent>()).map { ($0.id, $0) }) { first, _ in first }
        let orders = await walk { try await source.orders(nextPagePath: $0) }
        let fills = matchForVerify(
            .orders, orders, saved: saved, byId: byId, map: map, date: \.filledAt, type: \.type,
            orderIdKey: { $0.orderId.map { "t212:v1:EOF\($0)" } }, accountId: accountId, now: now)
        report.orders = fills.endpoint
        report.splitsReproduced = fills.splits
        dryRun(.orders, orders, date: \.filledAt, map: map, saved: saved, accountId: accountId, in: ctx, into: &report.orders)
        let dividends = await walk { try await source.dividends(nextPagePath: $0) }
        report.dividends = matchForVerify(
            .dividends, dividends, saved: saved, byId: byId, map: map, date: \.paidOn, type: \.type, orderIdKey: { _ in nil },
            accountId: accountId, now: now).endpoint
        dryRun(.dividends, dividends, date: \.paidOn, map: map, saved: saved, accountId: accountId, in: ctx,
               into: &report.dividends)
        let transactions = await walk { try await source.transactions(nextPagePath: $0) }
        report.transactions = matchForVerify(
            .transactions, transactions, saved: saved, byId: byId, map: map, date: \.dateTime, type: { $0.type },
            orderIdKey: { _ in nil }, accountId: accountId, now: now).endpoint
        dryRun(.transactions, transactions, date: \.dateTime, map: map, saved: saved, accountId: accountId, in: ctx,
               into: &report.transactions)
        return report
    }

    // The sync's decision on the pages it reads: newest first, up to the first whose oldest item is before the
    // window's start, or to the end of the history; nothing when the walk stopped short of both. A failure is the
    // endpoint's problem, so the rest of a walk that took minutes isn't lost.
    @MainActor
    private static func dryRun<Item>(
        _ endpoint: Trading212Endpoint, _ walk: Walk<Item>, date: (Item) -> Date, map: (Item) -> Mapped, saved: Saved,
        accountId: UUID, in ctx: ModelContext, into report: inout VerifyReport.Endpoint
    ) {
        guard let stopBefore = saved.stopBefore(endpoint) else { return }
        var read = 0, reached = walk.complete
        for size in walk.pageSizes {
            let page = walk.items[read..<read + size]
            read += size
            if page.contains(where: { date($0) < stopBefore }) {
                reached = true
                break
            }
        }
        guard reached else { return }
        let decided: Decision?
        do {
            decided = try decide(endpoint, Array(walk.items[..<read]), date: date, map: map, saved: saved, accountId: accountId,
                                 in: ctx)
        } catch {
            let why = "the sync's decision couldn't be worked out: the saved events couldn't be read"
            report.problem = report.problem.map { "\($0); \(why)" } ?? why
            return
        }
        guard let decision = decided else { return }
        report.syncWindowItems = decision.items
        report.syncWindowAlreadySaved = decision.match.alreadySaved
        report.syncWindowUnmatched = Dictionary(uniqueKeysWithValues: decision.match.unmatchedKinds.map { ($0.key.rawValue, $0.value) })
        report.syncWindowChanged = decision.match.changed.count
        report.syncWouldSave = decision.refused == nil ? decision.match.fresh.count : 0
        report.syncRefuses = decision.refused != nil
    }

    struct Walk<Item> {
        var items: [Item] = []
        var pageSizes: [Int] = []
        var pages = 0
        var complete = false
        var problem: String?
    }

    // The sync's matching (Saved.match) over every item the walk read: by key, then as the statement row whose ID
    // names a fill, then by fingerprint for the rest, each statement row claimed once. Items after the statements'
    // last row that match nothing are only counted.
    private static func matchForVerify<Item>(
        _ endpoint: Trading212Endpoint, _ walk: Walk<Item>, saved: Saved, byId: [UUID: BrokerEvent], map: (Item) -> Mapped,
        date: (Item) -> Date, type: (Item) -> String?, orderIdKey: (Item) -> String?, accountId: UUID, now: Date
    ) -> (endpoint: VerifyReport.Endpoint, splits: Bool?) {
        var report = VerifyReport.Endpoint()
        report.pages = walk.pages
        report.items = walk.items.count
        report.complete = walk.complete
        report.problem = walk.problem
        for item in walk.items { report.types[type(item) ?? "(none)", default: 0] += 1 }
        let dates = walk.items.map(date)
        if !dates.isEmpty { report.newestFirst = zip(dates, dates.dropFirst()).allSatisfy { $0 >= $1 } }
        var start = 0
        for size in walk.pageSizes {
            let page = dates[start..<start + size]
            func ago(_ d: Date?) -> Int? { d.map { Int(now.timeIntervalSince($0)) } }
            report.pageSpans.append(.init(items: size, newestSecondsAgo: ago(page.max()), oldestSecondsAgo: ago(page.min())))
            start += size
        }

        let statement = saved.events.filter {
            $0.source == CoreLogic.BrokerEvents.statementSource
                && (BrokerEventKind(rawValue: $0.kind).map(endpoint.kinds.contains) ?? false)
        }
        let oldest = walk.items.map(date).min()
        report.oldestItemDaysAgo = oldest.map { CoreLogic.Funds.days(from: $0, to: now) }
        if let first = statement.map(\.occurredAt).min() { report.reachesFirstStatementRow = oldest.map { $0 <= first } ?? false }
        let end = saved.statementEnd ?? .distantPast

        var candidates: [Candidate] = []
        var seen = Set<String>()
        for item in walk.items {
            guard case .event(let c) = map(item) else {
                report.refused += 1
                continue
            }
            guard seen.insert(c.importKey).inserted else { continue }
            candidates.append(c)
            if let key = orderIdKey(item), saved.byKey[key]?.source == CoreLogic.BrokerEvents.statementSource {
                report.orderIdFormRows += 1
            }
        }
        let match = saved.match(candidates, kinds: endpoint.kinds, accountId: accountId, byId: byId)
        report.matchedByKey = match.byKey
        if match.byStatementId > 0 { report.matchedByStatementKeyForm = ["EOF<fill id>": match.byStatementId] }
        report.matchedByFingerprint = match.byFingerprint
        report.changed = match.changed.count
        for (c, _) in match.fresh {
            // Saving one needs euros.
            if c.currency == eur { report.newerThanStatements += 1 } else { report.refused += 1 }
        }
        let left = Set(match.unclaimed.keys)
        for c in match.unmatched {
            report.unmatched[c.kind.rawValue, default: 0] += 1
            let shifts: [TimeInterval] = c.kind == .dividend ? [-86_400, 86_400] : [-2, -1, 1, 2]
            let near = shifts.contains { shift in
                CoreLogic.BrokerEvents.Fingerprint(
                    kind: c.kind, instrumentKey: saved.key(of: c), units: c.units, amount: c.amount, currency: c.currency,
                    amountEur: c.currency == eur ? c.amount : nil, at: c.occurredAt.addingTimeInterval(shift)).map(left.contains) ?? false
            }
            if near { report.nearMisses[c.kind.rawValue, default: 0] += 1 }
        }

        let reach = oldest.map(CoreLogic.Funds.dayStart)
        let inReach = statement.filter { e in reach.map { e.occurredAt >= $0 } ?? false }
        for e in inReach where !match.claimed.contains(e.importKey) {
            report.statementRowsWithoutTwin[e.kind, default: 0] += 1
        }

        let splitKinds: Set<String> = [BrokerEventKind.splitClose.rawValue, BrokerEventKind.splitOpen.rawValue]
        let statementSplits = inReach.filter { splitKinds.contains($0.kind) }
        let apiSplits = walk.items.compactMap { item -> Candidate? in
            guard case .event(let c) = map(item), splitKinds.contains(c.kind.rawValue), c.occurredAt <= end else { return nil }
            return c
        }
        let splits: Bool? = statementSplits.isEmpty && apiSplits.isEmpty ? nil
            : statementSplits.allSatisfy { match.claimed.contains($0.importKey) }
                && apiSplits.allSatisfy { match.matched.contains($0.importKey) }
        return (report, splits)
    }
}
