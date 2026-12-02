import Foundation
import CoreIntegrations

extension CoreLogic {
    // Fund prices kept on this device only: they can always be fetched again, so they are
    // never synced (D17). Days are UTC starts of day.
    public struct FundPriceCache: Codable, Equatable, Sendable {
        public struct Entry: Codable, Equatable, Sendable {
            public var name: String
            public var currency: String
            public var price: Decimal?
            public var priceDay: Date?
            // When the source last answered, even with a price the jump guard refused.
            public var fetchedDay: Date?
            // The price before `price`, from an earlier day: what a NAV re-published for
            // priceDay is checked against.
            public var previousPrice: Decimal?
            // A new price the jump guard refused, held until a later day's price confirms or
            // replaces it. While it's held, accounts with the fund aren't valued.
            public var pendingPrice: Decimal?
            public var pendingDay: Date?
            // Accepted daily prices, oldest first: what values the days since an account's last
            // valuation. A cache written before they were kept has none.
            public var history: [Funds.PricePoint]
            // The day a year of daily prices was fetched for the fund's page; from then on they're
            // kept for InvestmentRefresh.fundHistoryDays, not just the weeks a refresh needs.
            public var yearFetchedDay: Date?

            public init(
                name: String, currency: String, price: Decimal? = nil, priceDay: Date? = nil,
                fetchedDay: Date? = nil, previousPrice: Decimal? = nil,
                pendingPrice: Decimal? = nil, pendingDay: Date? = nil, history: [Funds.PricePoint] = [],
                yearFetchedDay: Date? = nil
            ) {
                self.name = name
                self.currency = currency
                self.price = price
                self.priceDay = priceDay
                self.fetchedDay = fetchedDay
                self.previousPrice = previousPrice
                self.pendingPrice = pendingPrice
                self.pendingDay = pendingDay
                self.history = history
                self.yearFetchedDay = yearFetchedDay
            }

            public init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                name = try c.decode(String.self, forKey: .name)
                currency = try c.decode(String.self, forKey: .currency)
                price = try c.decodeIfPresent(Decimal.self, forKey: .price)
                priceDay = try c.decodeIfPresent(Date.self, forKey: .priceDay)
                fetchedDay = try c.decodeIfPresent(Date.self, forKey: .fetchedDay)
                previousPrice = try c.decodeIfPresent(Decimal.self, forKey: .previousPrice)
                pendingPrice = try c.decodeIfPresent(Decimal.self, forKey: .pendingPrice)
                pendingDay = try c.decodeIfPresent(Date.self, forKey: .pendingDay)
                history = try c.decodeIfPresent([Funds.PricePoint].self, forKey: .history) ?? []
                yearFetchedDay = try c.decodeIfPresent(Date.self, forKey: .yearFetchedDay)
            }

            // The daily prices up to the newest accepted one, which ends them even in a cache
            // written before they were kept.
            public var dailyPrices: [Funds.PricePoint] {
                guard let price, let priceDay else { return history }
                return history.filter { $0.date < priceDay } + [Funds.PricePoint(date: priceDay, priceEur: price)]
            }
        }

        // A held stock's EODHD prices, for its chart only: its P&L always comes from Trading 212.
        public struct StockEntry: Codable, Equatable, Sendable {
            // The listing, CODE.EXCHANGE.
            public var symbol: String
            // The price currency, as the broker reports it: GBX is pence.
            public var currency: String
            // Unadjusted, oldest first.
            public var closes: [DailyClose]
            public var yearFetchedDay: Date?

            public init(symbol: String, currency: String, closes: [DailyClose] = [], yearFetchedDay: Date? = nil) {
                self.symbol = symbol
                self.currency = currency
                self.closes = closes
                self.yearFetchedDay = yearFetchedDay
            }
        }

        public struct ForexEntry: Codable, Equatable, Sendable {
            // Units of the currency per euro, oldest first.
            public var rates: [DailyClose]
            public var fetchedDay: Date

            public init(rates: [DailyClose], fetchedDay: Date) {
                self.rates = rates
                self.fetchedDay = fetchedDay
            }
        }

        // By ISIN.
        public var funds: [String: Entry] = [:]
        public var requestDay: Date?
        public var requestCount = 0
        // By ISIN: the day EODHD last said it doesn't list the fund, so it's asked at most once a day.
        public var failedLookups: [String: Date] = [:]
        // By ISIN: the day a fund's year of prices was last asked for, answered or not, so a fund
        // EODHD can't price is asked at most once a day.
        public var yearAttempts: [String: Date] = [:]
        // By ISIN.
        public var stocks: [String: StockEntry] = [:]
        // By the currency of the rate: GBP for prices in pence.
        public var forex: [String: ForexEntry] = [:]
        // By ISIN and by currency: the day a stock's year, or a currency's rates, were last asked
        // for, answered or not.
        public var stockAttempts: [String: Date] = [:]
        public var forexAttempts: [String: Date] = [:]

        public init() {}

        // By ISIN: the prices that can value a position, which needs euros. A held pending
        // price isn't one.
        public var eurPrices: [String: Decimal] {
            funds.compactMapValues { $0.currency == "EUR" ? $0.price : nil }
        }

        // A stock's closes in euros, for Stocks.series to chart the days without a positions
        // reading; never its P&L. A close in another currency is divided by the euro rate of its
        // day, the latest on or before it and no more than a week old, and left out without one;
        // pence are divided by 100 first.
        public func stockEurPrices(isin: String) -> [Funds.PricePoint] {
            guard let stock = stocks[isin] else { return [] }
            guard let rateCurrency = Self.rateCurrency(for: stock.currency) else {
                return stock.closes.map { Funds.PricePoint(date: $0.day, priceEur: $0.close) }
            }
            let rates = (forex[rateCurrency]?.rates ?? []).filter { $0.close > 0 }.sorted { $0.day < $1.day }
            let unit: Decimal = stock.currency == "GBX" ? 100 : 1
            return stock.closes.compactMap { close in
                guard let rate = rates.last(where: { $0.day <= close.day }),
                      Funds.days(from: rate.day, to: close.day) <= Funds.priceMaxAgeDays else { return nil }
                return Funds.PricePoint(date: close.day, priceEur: close.close / unit / rate.close)
            }
        }

        // The currency of the euro rates that convert a price in `currency`; nil for euros. Pence
        // take the pound's.
        static func rateCurrency(for currency: String) -> String? {
            switch currency {
            case "EUR": nil
            case "GBX": "GBP"
            default: currency
            }
        }

        // The earliest and latest of these funds' newest price days; nil when none has a price.
        public func priceDays(for isins: some Sequence<String>) -> ClosedRange<Date>? {
            let days = isins.compactMap { funds[$0]?.priceDay }
            guard let first = days.min(), let last = days.max() else { return nil }
            return first...last
        }

        // The same for the funds an account's trades still hold.
        public func priceDays(heldBy trades: [Funds.Trade]) -> ClosedRange<Date>? {
            priceDays(for: Funds.positions(trades).filter { $0.units > 0 }.map(\.isin))
        }

        // A fund, stock or rate that can't be read is dropped and fetched again; the rest stay. The
        // request count has no fallback: without it the file is unreadable as a whole.
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            funds = try c.decodeIfPresent([String: Lossy<Entry>].self, forKey: .funds)?
                .compactMapValues(\.value) ?? [:]
            requestDay = try c.decodeIfPresent(Date.self, forKey: .requestDay)
            requestCount = try c.decode(Int.self, forKey: .requestCount)
            failedLookups = try c.decodeIfPresent([String: Date].self, forKey: .failedLookups) ?? [:]
            yearAttempts = try c.decodeIfPresent([String: Date].self, forKey: .yearAttempts) ?? [:]
            stocks = try c.decodeIfPresent([String: Lossy<StockEntry>].self, forKey: .stocks)?
                .compactMapValues(\.value) ?? [:]
            forex = try c.decodeIfPresent([String: Lossy<ForexEntry>].self, forKey: .forex)?
                .compactMapValues(\.value) ?? [:]
            stockAttempts = try c.decodeIfPresent([String: Date].self, forKey: .stockAttempts) ?? [:]
            forexAttempts = try c.decodeIfPresent([String: Date].self, forKey: .forexAttempts) ?? [:]
        }

        private struct Lossy<T: Decodable>: Decodable {
            let value: T?
            init(from decoder: any Decoder) throws { value = try? T(from: decoder) }
        }
    }
}

public protocol FundPriceCacheStore {
    // nil when there is a cache that can't be read, as opposed to none at all.
    func load() -> CoreLogic.FundPriceCache?
    // When the cache was last written; nil when that's unknown.
    func modificationDate() -> Date?
    func save(_ cache: CoreLogic.FundPriceCache) throws
}

public struct FundPriceCacheFile: FundPriceCacheStore {
    public let url: URL

    public init(url: URL = .applicationSupportDirectory.appending(path: "fund-prices.json")) {
        self.url = url
    }

    public func load() -> CoreLogic.FundPriceCache? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return CoreLogic.FundPriceCache()
        } catch {
            return nil
        }
        return try? JSONDecoder().decode(CoreLogic.FundPriceCache.self, from: data)
    }

    // From the file system, not URL resource values: a URL caches those.
    public func modificationDate() -> Date? {
        try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.modificationDate] as? Date
    }

    public func save(_ cache: CoreLogic.FundPriceCache) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(cache).write(to: url, options: .atomic)
    }
}
