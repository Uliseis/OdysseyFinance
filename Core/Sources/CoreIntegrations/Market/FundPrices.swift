import Foundation

// One NAV for a fund identified by ISIN. `day` is the UTC start of the day the NAV is for.
public struct FundQuote: Equatable, Sendable {
    public let isin: String
    public let day: Date
    public let price: Decimal
    public let currency: String

    public init(isin: String, day: Date, price: Decimal, currency: String) {
        self.isin = isin
        self.day = day
        self.price = price
        self.currency = currency
    }
}

// What the price source calls the fund, and the currency its NAV is quoted in.
public struct FundInfo: Equatable, Sendable {
    public let isin: String
    public let name: String
    public let currency: String

    public init(isin: String, name: String, currency: String) {
        self.isin = isin
        self.name = name
        self.currency = currency
    }
}

// A stock's listing on one exchange, as EODHD names it.
public struct StockListing: Equatable, Sendable {
    public let code: String
    public let exchange: String

    public init(code: String, exchange: String) {
        self.code = code
        self.exchange = exchange
    }

    // What /eod addresses it by.
    public var symbol: String { "\(code).\(exchange)" }
}

// One day's closing price, or one day's euro exchange rate (units of the currency per euro).
// `day` is the UTC start of the day.
public struct DailyClose: Codable, Equatable, Sendable {
    public let day: Date
    public let close: Decimal

    public init(day: Date, close: Decimal) {
        self.day = day
        self.close = close
    }
}

public enum FundPriceError: Error, Equatable {
    case notFound
    case unauthorized
    case rateLimited
    case badResponse(status: Int, body: String)
    case parse(String)

    static let snippetLength = 200
}

// Callers inject fakes through this.
public protocol FundPriceSource: Sendable {
    // Oldest first and never empty: the NAVs of the last two weeks, reaching back to `since`
    // when that's earlier.
    func recent(isin: String, currency: String, since: Date?) async throws -> [FundQuote]
    func lookup(isin: String) async throws -> FundInfo
}

enum FundDates {
    static let posix = Locale(identifier: "en_US_POSIX")

    static let utc: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal
    }()

    static let isoDay: DateFormatter = {
        let f = DateFormatter()
        f.locale = posix
        f.calendar = utc
        f.timeZone = utc.timeZone
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
}

// Stock prices for charts, and the euro rates that convert them.
public protocol StockPriceSource: Sendable {
    // The listing in the currency the broker prices the stock in.
    func lookupListing(isin: String, currency: String) async throws -> StockListing
    // Oldest first and never empty: the unadjusted closes since `since`, no further back than a year.
    func closes(symbol: String, since: Date) async throws -> [DailyClose]
    // The same for the currency's rate against the euro.
    func euroRates(currency: String, since: Date) async throws -> [DailyClose]
}
