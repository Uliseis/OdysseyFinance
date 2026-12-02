import Foundation
import CryptoKit
import SwiftData
import CoreModel

extension CoreLogic {
    // A stock broker's history saved on an investment account (D20), imported from Trading 212's
    // statements (D21).
    public enum BrokerEvents {
        public static let statementSource = "statement"
        public static let apiSource = "api"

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

        // MARK: - Statement import

        // An ECB reference rate for a UTC day ("yyyy-MM-dd"): units of `currency` per euro, and the
        // day the ECB published it (nil: that same day).
        public struct DayRate: Codable, Equatable, Sendable {
            public let day: String
            public let currency: String
            public let rate: Decimal
            public let published: String?

            public init(day: String, currency: String, rate: Decimal, published: String? = nil) {
                self.day = day
                self.currency = currency
                self.rate = rate
                self.published = published
            }

            // Within a week before its day: the ECB never goes longer without publishing, so an
            // older rate means the rates were cut short (a stale file, say).
            var isCurrent: Bool {
                guard let published else { return true }
                guard let day = FX.isoDayToDate(day), let on = FX.isoDayToDate(published) else { return false }
                return on <= day && day.timeIntervalSince(on) <= Double(maxRateAgeDays) * 86_400
            }
        }

        public static let maxRateAgeDays = 7
        // A statement and the API can place the same event a second apart, so what's that close to the
        // edge of what statements cover counts as covered: refused rather than saved twice (D23).
        static let clockSlack: TimeInterval = 2

        public struct CurrencyDay: Hashable, Comparable, Sendable {
            public let day: String
            public let currency: String

            public init(day: String, currency: String) {
                self.day = day
                self.currency = currency
            }

            public static func < (a: Self, b: Self) -> Bool { (a.day, a.currency) < (b.day, b.currency) }
        }

        public struct ImportSummary: Equatable, Sendable {
            public struct KindCount: Equatable, Sendable {
                public let kind: BrokerEventKind
                public let new: Int
                public let alreadySaved: Int
            }

            public struct Units: Equatable, Sendable {
                public let key: String
                public let before: Decimal
                public let after: Decimal
            }

            // `lowest` is the balance at the end of its lowest instant, `lowestAt`.
            public struct Wallet: Equatable, Sendable {
                public let currency: String
                public let balance: Decimal
                public let lowest: Decimal
                public let lowestAt: Date?
            }

            // Kinds present in the files, in BrokerEventKind order.
            public let counts: [KindCount]
            public let inserted: [UUID]
            // Units per instrument key from trades and splits, before and after the import.
            public let units: [Units]
            // Every wallet after the import, EUR first.
            public let wallets: [Wallet]
            // Instruments whose units go below zero at some instant: a buy is missing.
            public let negativeUnits: [String]
            // Instruments with a split close that isn't the units held then, or a leg without its pair.
            public let splitMismatches: [String]
            // Tickers reported with more than one ISIN, with their ISINs sorted.
            public let isinsByTicker: [String: [String]]
            // Deposits minus withdrawals, in EUR.
            public let netPaidInEur: Decimal
            // The ECB rates the new events were valued at, by day and currency.
            public let ratesUsed: [DayRate]
            // Fees whose ticker, ISIN or printed name matches no instrument traded on the account,
            // and the names they print: their cost can't be put on a position.
            public let unkeyedFees: Int
            public let unkeyedFeeNames: [String]

            public var rows: Int { counts.reduce(0) { $0 + $1.new + $1.alreadySaved } }
        }

        public enum ImportError: Error, Equatable {
            case notInvestmentAccount
            case archived
            // The account's live value source isn't Trading 212.
            case notTrading212
            case hasFundTrades
            // `file` counts the statements from 1.
            case unreadable(file: Int, Trading212CSV.ParseError)
            // Import keys the files report with different content.
            case conflictingRows([String])
            // Import keys whose content differs from the event saved under that key, or from the API fill the
            // row's ID names (D25).
            case changedRows([String])
            // "<new key> is <other key>": a row without an ID sharing its kind, second and currency with
            // one saved or only in another statement under a different key (a later export rewrote its
            // ticker, name or amount).
            case rekeyedRows([String])
            // Conversions between two currencies other than the euro.
            case unsupportedConversions([String])
            // "yyyy-MM-dd USD" for every rate a new event needs and the import wasn't given.
            case missingRates([String])
            // New rows of a kind the API sync saved an event of, left unmatched, where the statement covers
            // it (a dividend's UTC day, else the statement's span): one could be that event.
            case unmatchedByAPI([String])
        }

        // All or nothing: one error and nothing is written. The files are joined by import key,
        // so overlapping statements and a statement imported again add only rows not saved yet.
        // A saved row is never changed, and a row the API sync saved first is matched by the fill
        // its ID names (D25) or else by its fingerprint (D23). Every new row that touches a wallet
        // other than the euro one needs that day's rate in `ecbRates`, and its EUR amount is the
        // amount at that rate in cents, rounded half up.
        @MainActor @discardableResult
        public static func importStatements(
            csvs: [String], ecbRates: [DayRate], into account: Account, in ctx: ModelContext, now: Date = .now
        ) throws -> ImportSummary {
            guard account.group?.kind == .investment else { throw ImportError.notInvestmentAccount }
            guard !account.archived else { throw ImportError.archived }
            guard account.liveValueSource == InvestmentRefresh.trading212Source else { throw ImportError.notTrading212 }
            let accountId = account.id
            guard try ctx.fetchCount(FetchDescriptor<FundTrade>(predicate: #Predicate { $0.account?.id == accountId })) == 0 else {
                throw ImportError.hasFundTrades
            }
            let saved = try ctx.fetch(FetchDescriptor<BrokerEvent>(predicate: #Predicate { $0.account?.id == accountId }))

            var incoming: [String: Trading212CSV.Row] = [:]
            var order: [String] = []
            var files: [String: Set<Int>] = [:]
            var conflicting = Set<String>()
            for (i, csv) in csvs.enumerated() {
                let rows: [Trading212CSV.Row]
                do { rows = try Trading212CSV.parse(csv) } catch let e as Trading212CSV.ParseError {
                    throw ImportError.unreadable(file: i + 1, e)
                }
                for row in rows {
                    files[row.importKey, default: []].insert(i)
                    if let seen = incoming[row.importKey] {
                        if Content(seen) != Content(row) { conflicting.insert(row.importKey) }
                    } else {
                        incoming[row.importKey] = row
                        order.append(row.importKey)
                    }
                }
            }
            guard conflicting.isEmpty else { throw ImportError.conflictingRows(conflicting.sorted()) }

            // The id is derived, and SwiftData overwrites a model inserted with an id it already
            // holds, so an event is looked up by id too (one synced before its account, say).
            var existing = Dictionary(saved.map { ($0.importKey, $0) }) { first, _ in first }
            let keyById = Dictionary(order.map { (recordId(accountId: accountId, importKey: $0), $0) }) { first, _ in first }
            let ids = Set(keyById.keys)
            for event in try ctx.fetch(FetchDescriptor<BrokerEvent>(predicate: #Predicate { ids.contains($0.id) })) {
                if let key = keyById[event.id], existing[key] == nil { existing[key] = event }
            }
            // A new row whose ID is "EOF" and a fill's id is the event the API sync saved for that fill (D25),
            // whatever time either gives (a limit order's row is timed when it was placed), looked up by key and id.
            let fillKeys = Dictionary(order.compactMap { key -> (String, String)? in
                guard existing[key] == nil, let id = incoming[key]!.id, id.hasPrefix("EOF") else { return nil }
                return (key, "t212:v1:fill:\(id.dropFirst(3))")
            }) { first, _ in first }
            let fillIds = Set(fillKeys.values.map { recordId(accountId: accountId, importKey: $0) })
            let fillsById = Dictionary(try ctx.fetch(FetchDescriptor<BrokerEvent>(predicate: #Predicate { fillIds.contains($0.id) }))
                .map { ($0.id, $0) }) { first, _ in first }
            let apiFills = fillKeys.compactMapValues { fillKey in
                (existing[fillKey] ?? fillsById[recordId(accountId: accountId, importKey: fillKey)]).flatMap { $0.source == apiSource ? $0 : nil }
            }
            // An event the API saved under the same key (a cash movement whose reference is the row's ID) or for
            // the fill the row's ID names reports its instrument its own way, so only its kind, units and cash are
            // compared.
            let changed = order.filter { key in
                let row = incoming[key]!
                guard let event = existing[key] ?? apiFills[key] else { return false }
                return event.source == apiSource
                    ? !same(event, kind: row.kind, units: row.units, amount: row.amount, counterAmount: row.counterAmount, fee: row.fee)
                    : Content(event) != Content(row)
            }
            guard changed.isEmpty else { throw ImportError.changedRows(changed) }
            let fresh = order.filter { existing[$0] == nil && apiFills[$0] == nil }.map { incoming[$0]! }

            // A key without an ID holds the ticker and amount, which a later export can rewrite. A new
            // such row is the same row, refused and never saved twice, when it shares its kind, second
            // and currency with a row only another statement holds (saved already or not), or with a
            // saved event no statement here keys at all. Rows of one statement are different rows (two
            // dividends paid in the same second, say), and a row in every statement that holds the
            // other is a later addition, not a rename.
            let incomingKeys = Set(order), freshKeys = Set(fresh.map(\.importKey))
            let incomingByPrint = Dictionary(grouping: order.map { incoming[$0]! }.filter { $0.id == nil }, by: Print.init)
            let savedByPrint = Dictionary(grouping: saved.filter { !incomingKeys.contains($0.importKey) && isContentKey($0) },
                                          by: Print.init)
            var rekeyed = Set<String>()
            for row in fresh where row.id == nil {
                let print = Print(row), mine = files[row.importKey]!
                for old in savedByPrint[print] ?? [] { rekeyed.insert("\(row.importKey) is \(old.importKey)") }
                for other in incomingByPrint[print] ?? [] where other.importKey != row.importKey {
                    let theirs = files[other.importKey]!
                    // A pair of new rows is named once, from the later statement.
                    guard mine.isDisjoint(with: theirs), !freshKeys.contains(other.importKey) || theirs.min()! < mine.min()! else {
                        continue
                    }
                    rekeyed.insert("\(row.importKey) is \(other.importKey)")
                }
            }
            guard rekeyed.isEmpty else { throw ImportError.rekeyedRows(rekeyed.sorted()) }

            let unsupported = fresh.filter { $0.kind == .conversion && $0.currency != eur && $0.counterCurrency != eur }
            guard unsupported.isEmpty else { throw ImportError.unsupportedConversions(unsupported.map(\.importKey)) }
            // A row the API sync saved first is that event (D23): each event matched once, by fingerprint, in
            // whatever wallet, a conversion included (D26).
            let instruments = Instruments(saved: saved, incoming: order.map { incoming[$0]! })
            // An API event saved under a row's own key (its reference is the row's ID), or for the fill the row's
            // ID names, is that row; every such match comes before any fingerprint.
            let claimedByKey = Set(order.compactMap { existing[$0] }.filter { $0.source == apiSource }.map(\.id))
                .union(apiFills.values.map(\.id))
            var unclaimedAPI = saved.filter { $0.source == apiSource && !claimedByKey.contains($0.id) }
                .compactMap { e in Fingerprint(e).map { (print: $0, event: e) } }
            let notExact = fresh.filter { row in
                let print = Fingerprint(kind: row.kind, instrumentKey: instruments.key(for: row), units: row.units,
                                        amount: row.amount, currency: row.currency, counterAmount: row.counterAmount,
                                        counterCurrency: row.counterCurrency, fee: row.fee, at: row.occurredAt)
                guard let i = unclaimedAPI.firstIndex(where: { $0.print == print }) else { return true }
                unclaimedAPI.remove(at: i)
                return false
            }
            var nearFees = Set<String>()
            for row in notExact.filter({ $0.kind == .fee }).sorted(by: { $0.occurredAt < $1.occurredAt }) {
                let near = unclaimedAPI.indices.filter {
                    sameFee(unclaimedAPI[$0].print, amount: row.amount, currency: row.currency, at: row.occurredAt)
                }
                guard let i = near.min(by: { unclaimedAPI[$0].event.occurredAt < unclaimedAPI[$1].event.occurredAt }) else { continue }
                unclaimedAPI.remove(at: i)
                nearFees.insert(row.importKey)
            }
            let toInsert = notExact.filter { !nearFees.contains($0.importKey) }
            let insertedKeys = Set(toInsert.map(\.importKey))
            // An API event of a new row's kind left unmatched where the row's statement covers it (its UTC day
            // for a dividend, else that file's span from its first new row to its last row) could be that row
            // reported differently. A kind the API saved nothing of there refuses nothing.
            var firstNew: [Int: Date] = [:], lastRow: [Int: Date] = [:]
            for key in order {
                let at = incoming[key]!.occurredAt
                for i in files[key]! { lastRow[i] = max(lastRow[i] ?? at, at) }
            }
            for row in toInsert {
                for i in files[row.importKey]! { firstNew[i] = min(firstNew[i] ?? row.occurredAt, row.occurredAt) }
            }
            var spans: [Int: ClosedRange<Date>] = [:]
            for (i, first) in firstNew {
                spans[i] = first.addingTimeInterval(-clockSlack)...max(first, lastRow[i]!).addingTimeInterval(clockSlack)
            }
            let unmatchedByAPI = toInsert.filter { row in
                let covered = files[row.importKey]!.compactMap { spans[$0] }
                return unclaimedAPI.contains { api in
                    api.print.kind == row.kind && (row.kind == .dividend
                        ? Funds.dayStart(api.event.occurredAt) == Funds.dayStart(row.occurredAt)
                        : covered.contains { $0.contains(api.event.occurredAt) })
                }
            }
            guard unmatchedByAPI.isEmpty else { throw ImportError.unmatchedByAPI(unmatchedByAPI.map(\.importKey)) }

            let usable = ecbRates.filter { $0.rate > 0 && $0.isCurrent }
            let table = Dictionary(usable.map { (CurrencyDay(day: $0.day, currency: $0.currency), $0) }) { first, _ in first }
            let needed = Set(toInsert.compactMap(rateNeeded))
            let missing = needed.filter { table[$0] == nil }
            guard missing.isEmpty else { throw ImportError.missingRates(missing.sorted().map { "\($0.day) \($0.currency)" }) }

            let inserted = toInsert.map { row -> BrokerEvent in
                let rate = rateNeeded(row).map { table[$0]!.rate }
                let amountEur = row.currency == eur ? row.amount : Funds.cents(row.amount / rate!)
                let event = BrokerEvent(
                    id: recordId(accountId: accountId, importKey: row.importKey), account: account, kind: row.kind.rawValue,
                    occurredAt: row.occurredAt, instrumentKey: instruments.key(for: row),
                    ticker: row.ticker, isin: row.isin, name: row.name, units: row.units, amount: row.amount,
                    currency: row.currency, amountEur: amountEur, fxRateUsed: rate, counterAmount: row.counterAmount,
                    counterCurrency: row.counterCurrency, fee: row.fee, feeCurrency: row.feeCurrency,
                    withholdingTax: row.withholdingTax, withholdingCurrency: row.withholdingCurrency,
                    source: statementSource, importKey: row.importKey, createdAt: now, updatedAt: now)
                ctx.insert(event)
                return event
            }
            do {
                try ctx.saveTouchingChanges(now: now)
            } catch {
                // Otherwise the inserts stay pending and ride along with the next save.
                ctx.rollbackRefetching()
                throw error
            }

            let before = Ledger(saved.map(Entry.init))
            let after = Ledger(saved.map(Entry.init) + inserted.map(Entry.init))
            return ImportSummary(
                counts: BrokerEventKind.allCases.compactMap { kind in
                    let all = order.filter { incoming[$0]!.kind == kind }
                    let new = all.filter(insertedKeys.contains).count
                    return all.isEmpty ? nil : .init(kind: kind, new: new, alreadySaved: all.count - new)
                },
                inserted: inserted.map(\.id),
                units: Set(before.units.keys).union(after.units.keys).sorted().map {
                    .init(key: $0, before: before.units[$0] ?? 0, after: after.units[$0] ?? 0)
                },
                wallets: after.wallets,
                negativeUnits: after.negativeUnits,
                splitMismatches: after.splitMismatches,
                isinsByTicker: after.isinsByTicker,
                netPaidInEur: after.netPaidInEur,
                ratesUsed: needed.sorted().map { table[$0]! },
                unkeyedFees: after.unkeyedFees.count,
                unkeyedFeeNames: Set(after.unkeyedFees.map { $0.ticker ?? $0.key ?? "?" }).sorted())
        }

        // The (UTC day, currency) of every row in these statements that touches a wallet other
        // than the euro one: the ECB rates an import of them needs.
        public static func ratesNeeded(csvs: [String]) throws -> [CurrencyDay] {
            Set(try csvs.flatMap { try Trading212CSV.parse($0) }.compactMap(rateNeeded)).sorted()
        }

        // Each day takes the last rate published on or before it (none on weekends and ECB
        // holidays), once the rates hold a publication on or after it in any currency
        // (`publishedThrough`, else their newest day), so no later file can give it another (D26).
        // A day not published on or after yet, or with no rate published in the week up to it, is
        // left out, so the import refuses it rather than value it at a rate that isn't, or may not
        // be, its own.
        public static func dayRates(for needs: [CurrencyDay], from published: [EcbRate], publishedThrough: Date? = nil) -> [DayRate] {
            guard let newest = publishedThrough ?? published.map(\.date).max() else { return [] }
            let byCurrency = Dictionary(grouping: published, by: \.currency).mapValues { $0.sorted { $0.date < $1.date } }
            return needs.compactMap { need in
                guard let day = FX.isoDayToDate(need.day), day <= newest,
                      let rate = byCurrency[need.currency]?.last(where: { $0.date <= day }) else { return nil }
                let found = DayRate(day: need.day, currency: need.currency, rate: rate.rate, published: rateDay.string(from: rate.date))
                return found.isCurrent ? found : nil
            }
        }

        // What identifies a broker event whoever reported it, a statement or the API (D23, D26), since their
        // keys differ: a trade by its instrument, units, cash and second; a split leg by its instrument,
        // units and second; a dividend by its instrument and cash on its UTC day; a cash movement by its
        // cash and second, never its day alone (interest can repeat the same amount day after day); a
        // conversion by what left one wallet, what reached the other, its fee and its second. Cash is in
        // its own wallet's currency, so no rate is needed to match.
        struct Fingerprint: Hashable {
            let kind: BrokerEventKind
            let key: String?
            let units: Decimal?
            let amount: Decimal?
            let currency: String?
            let second: Date?
            let day: Date?
            let counterAmount: Decimal?
            let counterCurrency: String?
            let fee: Decimal?

            init(kind: BrokerEventKind, instrumentKey: String?, units: Decimal?, amount: Decimal, currency: String,
                 counterAmount: Decimal? = nil, counterCurrency: String? = nil, fee: Decimal? = nil, at: Date) {
                let second = Date(timeIntervalSinceReferenceDate: (at.timeIntervalSinceReferenceDate).rounded(.down))
                self.kind = kind
                let conversion = kind == .conversion
                (self.counterAmount, self.counterCurrency, self.fee) = conversion ? (counterAmount, counterCurrency, fee ?? 0) : (nil, nil, nil)
                switch kind {
                case .buy, .sell:
                    (key, self.units, self.amount, self.currency, self.second, day) = (instrumentKey, units, amount, currency, second, nil)
                case .splitClose, .splitOpen:
                    (key, self.units, self.amount, self.currency, self.second, day) = (instrumentKey, units, nil, nil, second, nil)
                case .dividend:
                    (key, self.units, self.amount, self.currency, self.second, day) = (instrumentKey, nil, amount, currency, nil,
                                                                                       Funds.dayStart(at))
                case .interest, .deposit, .withdrawal, .fee, .conversion:
                    (key, self.units, self.amount, self.currency, self.second, day) = (nil, nil, amount, currency, second, nil)
                }
            }

            init?(_ e: BrokerEvent) {
                guard let kind = BrokerEventKind(rawValue: e.kind) else { return nil }
                self.init(kind: kind, instrumentKey: e.instrumentKey, units: e.units, amount: e.amount, currency: e.currency,
                          counterAmount: e.counterAmount, counterCurrency: e.counterCurrency, fee: e.fee, at: e.occurredAt)
            }
        }

        // A statement keys an ADR fee to its ticker and times it seconds after the API's FEE, which has no instrument
        // (D26): a fee is the same charge as a print of the other source's with its amount and currency within a
        // minute, matched only after every exact match, each claimed once, earliest first.
        static let feeSlack: TimeInterval = 60

        static func sameFee(_ print: Fingerprint, amount: Decimal, currency: String, at: Date) -> Bool {
            print.kind == .fee && print.amount == amount && print.currency == currency
                && print.second.map { abs($0.timeIntervalSince(at)) <= feeSlack } == true
        }

        // The same event whoever reported it, once a key or a statement's ID pairs them: its kind and units, its
        // cash unless it's a split leg, which moves none (the import saves one with none, whatever Total prints),
        // and for a conversion what it received and its fee.
        static func same(_ e: BrokerEvent, kind: BrokerEventKind, units: Decimal?, amount: Decimal,
                         counterAmount: Decimal? = nil, fee: Decimal? = nil) -> Bool {
            e.kind == kind.rawValue && e.units == units && (kind == .splitClose || kind == .splitOpen || e.amount == amount)
                && (kind != .conversion || (e.counterAmount == counterAmount && (e.fee ?? 0) == (fee ?? 0)))
        }

        // MARK: - Helpers

        private static let eur = "EUR"
        // Kinds whose ticker is a position: a fee's ticker can be a company name.
        private static let positionKinds: Set<BrokerEventKind> = [.buy, .sell, .splitClose, .splitOpen, .dividend]
        private static let rateDay = StatementCSV.formatter("yyyy-MM-dd", tz: "UTC")

        private static func rateNeeded(_ row: Trading212CSV.Row) -> CurrencyDay? {
            rateNeeded(currency: row.currency, counterCurrency: row.counterCurrency, at: row.occurredAt)
        }

        // The rate an event touching a wallet other than the euro one is valued at, a statement's row or an API
        // item alike (D26). A conversion paid in euros still needs it: its fee and what it bought are in the other
        // currency.
        static func rateNeeded(currency: String, counterCurrency: String?, at: Date) -> CurrencyDay? {
            let foreign = currency != eur ? currency : counterCurrency.flatMap { $0 == eur ? nil : $0 }
            return foreign.map { CurrencyDay(day: rateDay.string(from: at), currency: $0) }
        }

        // Saved from a row without an ID: t212:v1:<kind>:…#<n>. An ID never holds a '#'.
        private static func isContentKey(_ e: BrokerEvent) -> Bool {
            e.importKey.hasPrefix("t212:v1:\(e.kind):") && e.importKey.contains("#")
        }

        // The instrument key of a row: its ticker for trades, split legs and dividends. An ADR fee
        // takes its ticker when that is an instrument's, else the one instrument with its ISIN,
        // else the one instrument whose name it prints (older files put the company name in
        // Ticker, with no ISIN), else what it prints. Known from saved events and the statements.
        // A stock the account knows only from the API (bought after its statements) keeps the API's
        // key, found by ISIN, so a later statement's rows join its position; once a statement row is
        // saved under that key, rows with its ticker take the key it was saved under.
        private struct Instruments {
            var keys = Set<String>()
            var byISIN: [String: Set<String>] = [:]
            var byName: [String: Set<String>] = [:]
            var statementKeyByTicker: [String: String] = [:]
            var statementKeys = Set<String>()
            var apiOnlyByISIN: [String: Set<String>] = [:]

            init(saved: [BrokerEvent], incoming: [Trading212CSV.Row]) {
                let positions = saved.filter { BrokerEventKind(rawValue: $0.kind).map(positionKinds.contains) ?? false }
                let statement = positions.filter { $0.source == statementSource }.sorted { $0.occurredAt < $1.occurredAt }
                for e in statement {
                    guard let ticker = e.ticker, let key = e.instrumentKey, statementKeyByTicker[ticker] == nil else { continue }
                    statementKeyByTicker[ticker] = key
                }
                statementKeys = Set(statement.compactMap(\.instrumentKey))
                for e in positions where e.source == apiSource {
                    guard let key = e.instrumentKey, !statementKeys.contains(key), let isin = e.isin else { continue }
                    apiOnlyByISIN[isin, default: []].insert(key)
                }
                let reported = saved.compactMap { e in
                    BrokerEventKind(rawValue: e.kind).flatMap { positionKinds.contains($0) ? e.instrumentKey : nil }
                        .map { (key: $0, isin: e.isin, name: e.name) }
                } + incoming.compactMap { r in
                    positionKinds.contains(r.kind) ? r.ticker.map { (key: positionKey($0, isin: r.isin), isin: r.isin, name: r.name) } : nil
                }
                for r in reported {
                    keys.insert(r.key)
                    if let isin = r.isin { byISIN[isin, default: []].insert(r.key) }
                    if let name = r.name { byName[name, default: []].insert(r.key) }
                }
            }

            private func positionKey(_ ticker: String, isin: String?) -> String {
                if let key = statementKeyByTicker[ticker] { return key }
                if statementKeys.contains(ticker) { return ticker }
                return isin.flatMap { apiOnlyByISIN[$0]?.count == 1 ? apiOnlyByISIN[$0]!.first : nil } ?? ticker
            }

            func key(for row: Trading212CSV.Row) -> String? {
                func only(_ found: Set<String>?) -> String? { found?.count == 1 ? found!.first : nil }
                if positionKinds.contains(row.kind) { return row.ticker.map { positionKey($0, isin: row.isin) } }
                guard row.kind == .fee else { return nil }
                if let ticker = row.ticker, let key = statementKeyByTicker[ticker] { return key }
                if let ticker = row.ticker, keys.contains(ticker) { return ticker }
                return row.isin.flatMap { only(byISIN[$0]) }
                    ?? [row.ticker, row.name].compactMap { $0 }.lazy.compactMap { only(byName[$0]) }.first
                    ?? row.ticker
            }
        }

        // What a statement says about a row. ISIN and name are left out: they are reported as
        // they stand when the file is exported, so the same row can carry a newer one later.
        private struct Content: Equatable {
            let kind: String, occurredAt: Date, ticker: String?, units: Decimal?, amount: Decimal, currency: String
            let counterAmount: Decimal?, counterCurrency: String?, fee: Decimal?, feeCurrency: String?
            let withholdingTax: Decimal?, withholdingCurrency: String?

            init(_ r: Trading212CSV.Row) {
                (kind, occurredAt, ticker, units, amount, currency) = (r.kind.rawValue, r.occurredAt, r.ticker, r.units, r.amount, r.currency)
                (counterAmount, counterCurrency, fee, feeCurrency) = (r.counterAmount, r.counterCurrency, r.fee, r.feeCurrency)
                (withholdingTax, withholdingCurrency) = (r.withholdingTax, r.withholdingCurrency)
            }

            init(_ e: BrokerEvent) {
                (kind, occurredAt, ticker, units, amount, currency) = (e.kind, e.occurredAt, e.ticker, e.units, e.amount, e.currency)
                (counterAmount, counterCurrency, fee, feeCurrency) = (e.counterAmount, e.counterCurrency, e.fee, e.feeCurrency)
                (withholdingTax, withholdingCurrency) = (e.withholdingTax, e.withholdingCurrency)
            }
        }

        // What a later export can't rewrite about a row without an ID: its ticker, name, units and
        // amount can all change.
        private struct Print: Hashable {
            let kind: String, occurredAt: Date, currency: String

            init(_ r: Trading212CSV.Row) {
                (kind, occurredAt, currency) = (r.kind.rawValue, r.occurredAt, r.currency)
            }

            init(_ e: BrokerEvent) {
                (kind, occurredAt, currency) = (e.kind, e.occurredAt, e.currency)
            }
        }

        private struct Entry {
            // nil for a kind this build doesn't know; such events are left out of the checks.
            let kind: BrokerEventKind?
            let occurredAt: Date
            let key: String?
            let ticker: String?
            let isin: String?
            let units: Decimal
            let amount: Decimal
            let currency: String
            let amountEur: Decimal
            let counterAmount: Decimal?
            let counterCurrency: String?

            init(_ e: BrokerEvent) {
                kind = BrokerEventKind(rawValue: e.kind)
                occurredAt = e.occurredAt
                key = e.instrumentKey
                ticker = e.ticker
                isin = e.isin
                units = e.units ?? 0
                amount = e.amount
                currency = e.currency
                amountEur = e.amountEur ?? e.amount
                counterAmount = e.counterAmount
                counterCurrency = e.counterCurrency
            }
        }

        // Units and wallets replayed instant by instant. Within an instant the order isn't known,
        // so balances are checked at its end; units go split legs first, then buys, then sells.
        private struct Ledger {
            var units: [String: Decimal] = [:]
            var wallets: [ImportSummary.Wallet] = []
            var negativeUnits: [String] = []
            var splitMismatches: [String] = []
            var isinsByTicker: [String: [String]] = [:]
            var netPaidInEur: Decimal = 0
            var unkeyedFees: [Entry] = []

            init(_ entries: [Entry]) {
                func rank(_ kind: BrokerEventKind?) -> Int {
                    switch kind {
                    case .splitClose: 0
                    case .splitOpen: 1
                    case .buy: 2
                    case .sell: 3
                    default: 4
                    }
                }
                let sorted = entries.filter { $0.kind != nil }.sorted { ($0.occurredAt, rank($0.kind)) < ($1.occurredAt, rank($1.kind)) }
                var balance: [String: Decimal] = [:]
                var lowest: [String: (amount: Decimal, at: Date)] = [:]
                var negative = Set<String>(), mismatched = Set<String>()
                var isins: [String: Set<String>] = [:]
                var start = sorted.startIndex
                while start < sorted.endIndex {
                    let instant = sorted[start].occurredAt
                    let end = sorted[start...].firstIndex { $0.occurredAt != instant } ?? sorted.endIndex
                    let group = sorted[start..<end]
                    let closes = Set(group.filter { $0.kind == .splitClose }.compactMap(\.key))
                    let opens = Set(group.filter { $0.kind == .splitOpen }.compactMap(\.key))
                    var touchedKeys = Set<String>(), touchedWallets = Set<String>()
                    for e in group {
                        if let key = e.key, positionKinds.contains(e.kind!) {
                            touchedKeys.insert(key)
                            if let isin = e.isin { isins[key, default: []].insert(isin) }
                            switch e.kind! {
                            case .splitClose:
                                if units[key, default: 0] != e.units || !opens.contains(key) { mismatched.insert(key) }
                                units[key, default: 0] -= e.units
                            case .splitOpen:
                                if !closes.contains(key) { mismatched.insert(key) }
                                units[key, default: 0] += e.units
                            case .buy: units[key, default: 0] += e.units
                            case .sell: units[key, default: 0] -= e.units
                            default: break
                            }
                        }
                        if e.amount != 0 {
                            balance[e.currency, default: 0] += e.amount
                            touchedWallets.insert(e.currency)
                        }
                        if let currency = e.counterCurrency, let received = e.counterAmount {
                            balance[currency, default: 0] += received
                            touchedWallets.insert(currency)
                        }
                        if e.kind == .deposit || e.kind == .withdrawal { netPaidInEur += e.amountEur }
                    }
                    for key in touchedKeys where units[key, default: 0] < 0 { negative.insert(key) }
                    for currency in touchedWallets where lowest[currency].map({ balance[currency]! < $0.amount }) ?? true {
                        lowest[currency] = (balance[currency]!, instant)
                    }
                    start = end
                }
                wallets = balance.keys.sorted { ($0 == eur ? 0 : 1, $0) < ($1 == eur ? 0 : 1, $1) }.map {
                    ImportSummary.Wallet(currency: $0, balance: balance[$0]!, lowest: lowest[$0]!.amount, lowestAt: lowest[$0]!.at)
                }
                negativeUnits = negative.sorted()
                splitMismatches = mismatched.sorted()
                isinsByTicker = isins.filter { $0.value.count > 1 }.mapValues { $0.sorted() }
                let instruments = Set(sorted.filter { positionKinds.contains($0.kind!) }.compactMap(\.key))
                unkeyedFees = sorted.filter { $0.kind == .fee && !instruments.contains($0.key ?? "") }
            }
        }
    }
}
