import Foundation
import CoreIntegrations

extension CoreLogic {
    // The ECB's reference rates this device fetched (D26), kept in the Trading 212 cache on the device only,
    // never synced, like fund prices (D17). The Trading 212 sync values items in other wallets at them, and an
    // account's page values a wallet's cash at the latest one. Each fetch replaces the one before.
    public struct ECBRates: Codable, Equatable, Sendable {
        public struct Point: Codable, Equatable, Sendable {
            public let day: Date
            // Units of the currency per euro, kept as written so no decoder reads it through a binary float.
            public let rate: Decimal

            public init(day: Date, rate: Decimal) {
                self.day = day
                self.rate = rate
            }

            private enum CodingKeys: String, CodingKey { case day, rate }

            public init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                day = try c.decode(Date.self, forKey: .day)
                let text = try c.decode(String.self, forKey: .rate)
                guard let rate = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) else {
                    throw DecodingError.dataCorruptedError(forKey: .rate, in: c, debugDescription: "not a rate: \(text)")
                }
                self.rate = rate
            }

            public func encode(to encoder: any Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(day, forKey: .day)
                try c.encode("\(rate)", forKey: .rate)
            }
        }

        // Every publication of the kept currencies from `from` through `newest`, oldest first.
        public var rates: [String: [Point]]
        // The fetch holds every publication on or after `from` (UTC days); `newest` is its latest day in any
        // currency.
        public var from: Date
        public var newest: Date
        // Every currency the fetch held, kept or not.
        public var published: [String]
        public var fetchedAt: Date

        // nil for a file without rates. A publication before `cut` is dropped.
        public init?(parsed: [EcbRate], keeping currencies: Set<String>, from cut: Date? = nil, fetchedAt: Date) {
            guard let oldest = parsed.map(\.date).min(), let newest = parsed.map(\.date).max() else { return nil }
            let from = max(oldest, cut ?? oldest)
            rates = Dictionary(grouping: parsed.filter { currencies.contains($0.currency) && $0.date >= from }, by: \.currency)
                .mapValues { $0.sorted { $0.date < $1.date }.map { Point(day: $0.date, rate: $0.rate) } }
            self.from = from
            self.newest = newest
            published = Set(parsed.map(\.currency)).sorted()
            self.fetchedAt = fetchedAt
        }

        public var all: [EcbRate] {
            rates.flatMap { currency, points in points.map { EcbRate(date: $0.day, currency: currency, rate: $0.rate) } }
        }

        public enum Lookup: Equatable, Sendable {
            case rate(BrokerEvents.DayRate)
            // The ECB hasn't published on or after the day yet, so a later publication could still be its rate.
            case notYet
            // The fetch doesn't reach back far enough, or didn't keep the currency.
            case notCovered
            // No rate published in the week up to the day.
            case tooOld
            case unpublished
        }

        // The rate a statement import would value an item of that day at (D21), through the Mac's own
        // BrokerEvents.dayRates: the last publication on or before it, no more than a week before, and only once
        // the ECB has published on or after the day, so no later fetch can give it another (D26).
        public func lookup(_ need: BrokerEvents.CurrencyDay) -> Lookup {
            guard published.contains(need.currency) else { return .unpublished }
            guard let day = FX.isoDayToDate(need.day), newest >= day else { return .notYet }
            guard let points = rates[need.currency] else { return .notCovered }
            let kept = points.map { EcbRate(date: $0.day, currency: need.currency, rate: $0.rate) }
            if let rate = BrokerEvents.dayRates(for: [need], from: kept, publishedThrough: newest).first { return .rate(rate) }
            if points.contains(where: { $0.day <= day }) { return .tooOld }
            // A publication before `from` could still be within the week.
            return from <= day.addingTimeInterval(-Double(BrokerEvents.maxRateAgeDays) * 86_400) ? .tooOld : .notCovered
        }

        static let refetchAfter: TimeInterval = 3600

        // The ECB publishes around 16:00 CET on weekdays, 14:00 or 15:00 UTC: counting a weekday's rates from 16:00 UTC
        // is a margin on both. TARGET holidays aren't known here; on one, a fetch finds nothing new and the next waits an
        // hour.
        static let publicationHourUTC = 16
        // Kept however little is needed: the reach of the 90-day file and a week to spare.
        static let keptDays = 97

        // The latest day the ECB can have published by `instant`: that weekday from its publication time, else the
        // weekday before.
        static func latestPublicationDay(at instant: Date) -> Date {
            var day = Funds.dayStart(instant)
            if !isWeekday(day) || instant.timeIntervalSince(day) < Double(publicationHourUTC) * 3600 {
                repeat { day = day.addingTimeInterval(-86_400) } while !isWeekday(day)
            }
            return day
        }

        private static func isWeekday(_ day: Date) -> Bool {
            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = TimeZone(identifier: "UTC")!
            return !(utc.isDateInWeekend(day))
        }

        // Fetches the ECB's rates when the kept ones can't value every need: the last 90 days, then the whole
        // history when those don't reach back far enough. A day the ECB hasn't published yet, or a currency it
        // didn't, is asked about again at most once an hour, and only once a newer publication can be out. Each fetch
        // is merged into the kept rates. Gives the rates to use and, when a fetch failed, why it couldn't be fetched.
        static func ensure(
            _ needs: Set<BrokerEvents.CurrencyDay>, kept: ECBRates?, source: any ECBRateSource, now: Date
        ) async -> (rates: ECBRates?, problem: String?) {
            func lookups(_ rates: ECBRates?) -> [Lookup] { needs.map { rates?.lookup($0) ?? .notCovered } }
            let before = lookups(kept)
            let waiting = before.contains { $0 == .notYet || $0 == .unpublished }
            guard before.contains(.notCovered) || (waiting && worthAsking(kept, newestPossible: latestPublicationDay(at: now), now: now))
            else { return (kept, nil) }
            let currencies = Set(needs.map(\.currency)).union(kept.map { Array($0.rates.keys) } ?? [])
            guard let oldest = needs.compactMap({ FX.isoDayToDate($0.day) }).min() else { return (kept, nil) }
            let cut = oldest.addingTimeInterval(-Double(BrokerEvents.maxRateAgeDays) * 86_400)
            do {
                var rates = merged(kept, try await fetch(.ninetyDays, keeping: currencies, from: nil, source: source, now: now),
                                   keepFrom: cut)
                if lookups(rates).contains(.notCovered) {
                    rates = merged(rates, try await fetch(.all, keeping: currencies, from: cut, source: source, now: now),
                                   keepFrom: cut)
                }
                return (rates, nil)
            } catch {
                return (kept, problem(error))
            }
        }

        // The latest rate of each currency a wallet holds cash in, from the week up to the reading (D22), as an
        // account's page and its reading value that cash or position: the last 90 days are fetched when the kept
        // rates lack one, or when a rate newer than the kept ones can be out for the reading's day, at most once an
        // hour. A fetch that fails keeps the kept rates and says why.
        static func ensureLatest(
            _ currencies: Set<String>, on reading: Date, kept: ECBRates?, source: any ECBRateSource, now: Date
        ) async -> (rates: ECBRates?, problem: String?) {
            var latestForReading = Funds.dayStart(reading)
            while !isWeekday(latestForReading) { latestForReading = latestForReading.addingTimeInterval(-86_400) }
            let newestPossible = min(latestPublicationDay(at: now), latestForReading)
            if let kept, !currencies.contains(where: { kept.rates[$0] == nil && kept.published.contains($0) }) {
                let found = Trading212Reconciliation.walletRates(kept.all, for: currencies, on: reading)
                guard found.count < currencies.count || kept.newest < newestPossible,
                      worthAsking(kept, newestPossible: newestPossible, now: now) else { return (kept, nil) }
            }
            let keeping = currencies.union(kept.map { Array($0.rates.keys) } ?? [])
            do {
                let fetched = try await fetch(.ninetyDays, keeping: keeping, from: nil, source: source, now: now)
                return (merged(kept, fetched, keepFrom: fetched.newest.addingTimeInterval(-Double(maxRateAgeDays) * 86_400)), nil)
            } catch {
                return (kept, problem(error))
            }
        }

        private static let maxRateAgeDays = BrokerEvents.maxRateAgeDays

        // Asked at most once an hour, and only when the ECB can have published since the kept rates' newest day.
        private static func worthAsking(_ kept: ECBRates?, newestPossible: Date, now: Date) -> Bool {
            guard let kept else { return true }
            return now.timeIntervalSince(kept.fetchedAt) >= refetchAfter && kept.newest < newestPossible
        }

        // The kept rates and a fetch together when they meet with no day between them, the fetch's days winning, else
        // the fetch alone; kept from `keepFrom`, and at least over the last keptDays. A currency new to the fetch is
        // covered only from its start.
        static func merged(_ kept: ECBRates?, _ fetched: ECBRates, keepFrom: Date) -> ECBRates {
            var out = fetched
            if let kept, fetched.from <= kept.newest.addingTimeInterval(86_400), kept.from <= fetched.newest.addingTimeInterval(86_400) {
                for (currency, points) in kept.rates {
                    out.rates[currency] = points.filter { $0.day < fetched.from } + (fetched.rates[currency] ?? [])
                        + points.filter { $0.day > fetched.newest }
                }
                let newCurrency = !Set(fetched.rates.keys).isSubset(of: kept.rates.keys)
                out.from = newCurrency ? fetched.from : min(kept.from, fetched.from)
                out.newest = max(kept.newest, fetched.newest)
                out.published = Set(kept.published + fetched.published).sorted()
            }
            out.from = max(out.from, min(keepFrom, out.newest.addingTimeInterval(-Double(keptDays) * 86_400)))
            out.rates = out.rates.mapValues { $0.filter { $0.day >= out.from } }
            return out
        }

        private static func problem(_ error: any Error) -> String {
            switch error {
            case is NoRates: "its answer held no rates"
            case let error as ECBError: "the ECB answered \(error.status)"
            case let error as URLError: error.localizedDescription
            default: "\(error)"
            }
        }

        private static func fetch(
            _ span: ECBSpan, keeping currencies: Set<String>, from cut: Date?, source: any ECBRateSource, now: Date
        ) async throws -> ECBRates {
            let parsed = FX.parseEcbXml(try await source.referenceRates(span))
            guard let rates = ECBRates(parsed: parsed, keeping: currencies, from: cut, fetchedAt: now) else { throw NoRates() }
            return rates
        }

        private struct NoRates: Error {}
    }
}
