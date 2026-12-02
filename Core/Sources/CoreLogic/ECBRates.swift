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

        // Fetches the ECB's rates when the kept ones can't value every need: the last 90 days, then the whole
        // history when those don't reach back far enough, kept from a week before the oldest day needed. A day
        // the ECB hasn't published yet, or a currency it didn't, is asked about again at most once an hour.
        // Gives the rates to use and, when a fetch failed, why it couldn't be fetched.
        static func ensure(
            _ needs: Set<BrokerEvents.CurrencyDay>, kept: ECBRates?, source: any ECBRateSource, now: Date
        ) async -> (rates: ECBRates?, problem: String?) {
            func lookups(_ rates: ECBRates?) -> [Lookup] { needs.map { rates?.lookup($0) ?? .notCovered } }
            let before = lookups(kept)
            let stale = kept.map { now.timeIntervalSince($0.fetchedAt) >= refetchAfter } ?? true
            guard before.contains(.notCovered) || (stale && before.contains { $0 == .notYet || $0 == .unpublished }) else {
                return (kept, nil)
            }
            let currencies = Set(needs.map(\.currency)).union(kept.map { Array($0.rates.keys) } ?? [])
            do {
                let recent = try await fetch(.ninetyDays, keeping: currencies, from: nil, source: source, now: now)
                guard lookups(recent).contains(.notCovered), let oldest = needs.compactMap({ FX.isoDayToDate($0.day) }).min()
                else { return (recent, nil) }
                let cut = oldest.addingTimeInterval(-Double(BrokerEvents.maxRateAgeDays) * 86_400)
                return (try await fetch(.all, keeping: currencies, from: cut, source: source, now: now), nil)
            } catch {
                let why = switch error {
                case is NoRates: "its answer held no rates"
                case let error as ECBError: "the ECB answered \(error.status)"
                case let error as URLError: error.localizedDescription
                default: "\(error)"
                }
                return (kept, why)
            }
        }

        // The latest rate of each currency a wallet holds cash in, from the week up to `day`, as an account's page
        // values that cash (D22): the last 90 days are fetched when the kept rates lack one, at most once an hour.
        // A fetch that fails keeps the kept rates.
        static func ensureLatest(
            _ currencies: Set<String>, on day: Date, kept: ECBRates?, source: any ECBRateSource, now: Date
        ) async -> ECBRates? {
            let found = Trading212Reconciliation.walletRates(kept?.all ?? [], for: currencies, on: day)
            guard found.count < currencies.count, kept.map({ now.timeIntervalSince($0.fetchedAt) >= refetchAfter }) ?? true else {
                return kept
            }
            let keeping = currencies.union(kept.map { Array($0.rates.keys) } ?? [])
            return (try? await fetch(.ninetyDays, keeping: keeping, from: nil, source: source, now: now)) ?? kept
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
