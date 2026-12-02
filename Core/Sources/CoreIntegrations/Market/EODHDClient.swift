import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// EODHD end-of-day prices; European funds sit on its virtual EUFUND exchange as <ISIN>.EUFUND.
// The key travels only as the api_token query item, so nothing that can reach a log or the
// UI (error bodies, URLError) is allowed to carry the request URL.
public struct EODHDClient: FundPriceSource, StockPriceSource, Sendable {
    public let baseURL: URL
    let apiKey: String
    let session: URLSession

    // Wide enough to span Easter's four-day close plus a NAV published a day or two late.
    static let latestWindowDays = 14
    // The free plan serves a year of end-of-day history.
    static let historyDays = 365

    public init(
        apiKey: String,
        baseURL: URL = URL(string: "https://eodhd.com/api")!,
        session: URLSession = .shared
    ) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.session = session
    }

    func makeRequest(isin: String, from: Date, to: Date) -> URLRequest {
        makeRequest(symbol: "\(isin).EUFUND", from: from, to: to)
    }

    func makeRequest(symbol: String, from: Date, to: Date) -> URLRequest {
        var comps = URLComponents(
            url: baseURL.appendingPathComponent("eod/\(symbol)"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [
            URLQueryItem(name: "api_token", value: apiKey),
            URLQueryItem(name: "fmt", value: "json"),
            URLQueryItem(name: "from", value: FundDates.isoDay.string(from: from)),
            URLQueryItem(name: "to", value: FundDates.isoDay.string(from: to)),
        ]
        var req = URLRequest(url: comps.url!)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        return req
    }

    func makeSearchRequest(isin: String) -> URLRequest {
        var comps = URLComponents(
            url: baseURL.appendingPathComponent("search/\(isin)"), resolvingAgainstBaseURL: false)!
        // The default 15 rows could leave out the listing wanted for a widely listed ISIN.
        comps.queryItems = [
            URLQueryItem(name: "api_token", value: apiKey),
            URLQueryItem(name: "fmt", value: "json"),
            URLQueryItem(name: "limit", value: "50"),
        ]
        var req = URLRequest(url: comps.url!)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        return req
    }

    public func lookup(isin: String) async throws -> FundInfo {
        try Self.decodeSearch(try await fetch(makeSearchRequest(isin: isin)), isin: isin)
    }

    public func recent(isin: String, currency: String, since: Date?) async throws -> [FundQuote] {
        try await recent(isin: isin, currency: currency, since: since, asOf: .now)
    }

    // /eod reports no currency, so the quotes carry the share class's currency as the caller knows it.
    func recent(isin: String, currency: String, since: Date?, asOf: Date) async throws -> [FundQuote] {
        let window = FundDates.utc.date(byAdding: .day, value: -Self.latestWindowDays, to: asOf)!
        let limit = FundDates.utc.date(byAdding: .day, value: -Self.historyDays, to: asOf)!
        let from = max(min(since ?? window, window), limit)
        let data = try await fetch(makeRequest(isin: isin, from: from, to: asOf))
        let quotes = try Self.decodeHistory(data, isin: isin, currency: currency)
        guard !quotes.isEmpty else { throw FundPriceError.notFound }
        return quotes
    }

    public func lookupListing(isin: String, currency: String) async throws -> StockListing {
        try Self.decodeListing(try await fetch(makeSearchRequest(isin: isin)), isin: isin, currency: currency)
    }

    public func closes(symbol: String, since: Date) async throws -> [DailyClose] {
        try await closes(symbol: symbol, since: since, asOf: .now)
    }

    func closes(symbol: String, since: Date, asOf: Date) async throws -> [DailyClose] {
        let limit = FundDates.utc.date(byAdding: .day, value: -Self.historyDays, to: asOf)!
        let closes = try Self.decodeCloses(try await fetch(makeRequest(symbol: symbol, from: max(since, limit), to: asOf)))
        guard !closes.isEmpty else { throw FundPriceError.notFound }
        return closes
    }

    public func euroRates(currency: String, since: Date) async throws -> [DailyClose] {
        try await closes(symbol: "EUR\(currency).FOREX", since: since)
    }

    private func fetch(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            // Its userInfo holds the failing URL, api_token included.
            throw URLError(error.code)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            var body = String(decoding: data, as: UTF8.self)
            if !apiKey.isEmpty { body = body.replacingOccurrences(of: apiKey, with: "<key>") }
            throw Self.error(status: status, body: body)
        }
        return data
    }

    // The status alone decides; only a 200 that isn't JSON is read for the daily limit.
    static func error(status: Int, body: String) -> FundPriceError {
        switch status {
        case 402, 429: return .rateLimited
        case 401, 403: return .unauthorized
        case 404: return .notFound
        default: return .badResponse(status: status, body: String(body.prefix(FundPriceError.snippetLength)))
        }
    }

    static func mentionsLimit(_ body: String) -> Bool {
        body.lowercased().contains("limit")
    }

    public static func decodeHistory(_ data: Data, isin: String, currency: String) throws -> [FundQuote] {
        try decodeCloses(data).map { FundQuote(isin: isin, day: $0.day, price: $0.close, currency: currency) }
    }

    // Oldest first. Rows without a positive close (no NAV or trading that day) are dropped.
    public static func decodeCloses(_ data: Data) throws -> [DailyClose] {
        let rows: [Row]
        do {
            rows = try JSONDecoder().decode([Row].self, from: quotingClose(data))
        } catch {
            let body = String(decoding: data, as: UTF8.self)
            if mentionsLimit(body) { throw FundPriceError.rateLimited }
            throw FundPriceError.parse("EODHD body is not a price list: \(body.prefix(80))")
        }
        var closes: [DailyClose] = []
        for row in rows {
            guard let close = row.close else { continue }
            guard let day = FundDates.isoDay.date(from: row.date),
                  let price = Decimal(string: close, locale: FundDates.posix)
            else { throw FundPriceError.parse("EODHD row \(row.date): \(close)") }
            if price > 0 { closes.append(DailyClose(day: day, close: price)) }
        }
        return closes.sorted { $0.day < $1.day }
    }

    // Search also matches the same ISIN listed on stock exchanges; only the EUFUND row is the
    // fund's NAV, the one /eod serves.
    public static func decodeSearch(_ data: Data, isin: String) throws -> FundInfo {
        guard let row = try decodeSearchRows(data).first(where: { $0.Exchange == "EUFUND" && $0.ISIN == isin }),
              let name = row.Name, let currency = row.Currency
        else { throw FundPriceError.notFound }
        return FundInfo(isin: isin, name: name, currency: currency)
    }

    // By the currency a stock is priced in, the exchanges to take it from, best first; any other
    // listing in that currency comes after them.
    static let preferredExchanges: [String: [String]] = [
        "USD": ["US"],
        "GBX": ["LSE"],
        "EUR": ["XETRA", "F", "PA", "AS", "MC", "MI", "BR"],
    ]

    // A stock is listed on several exchanges, in several currencies, and can share its ISIN with a
    // fund row; its prices are those of a listing in the currency the broker prices it in. Past the
    // exchange preference, the listing EODHD marks primary wins, then ties go by exchange and code,
    // so the same search always picks the same listing.
    public static func decodeListing(_ data: Data, isin: String, currency: String) throws -> StockListing {
        let preferred = preferredExchanges[currency] ?? []
        typealias Candidate = (listing: StockListing, primary: Bool)
        func rank(_ c: Candidate) -> (Int, Int, String, String) {
            (preferred.firstIndex(of: c.listing.exchange) ?? preferred.count, c.primary ? 0 : 1,
             c.listing.exchange, c.listing.code)
        }
        let candidates = try decodeSearchRows(data).compactMap { row -> Candidate? in
            guard row.ISIN == isin, row.Currency == currency, let code = row.Code, let exchange = row.Exchange,
                  !code.isEmpty, exchange != "EUFUND" else { return nil }
            return (StockListing(code: code, exchange: exchange), row.isPrimary == true)
        }
        guard let best = candidates.min(by: { rank($0) < rank($1) }) else { throw FundPriceError.notFound }
        return best.listing
    }

    private static func decodeSearchRows(_ data: Data) throws -> [SearchRow] {
        do {
            return try JSONDecoder().decode([SearchRow].self, from: data)
        } catch {
            let body = String(decoding: data, as: UTF8.self)
            if mentionsLimit(body) { throw FundPriceError.rateLimited }
            throw FundPriceError.parse("EODHD body is not a search result: \(body.prefix(80))")
        }
    }

    // JSONDecoder has decoded Decimal through Double on some Foundation versions
    // (5.1234 -> 5.123400000000001024); reading the close token as text keeps the NAV's digits.
    static func quotingClose(_ data: Data) -> Data {
        let text = String(decoding: data, as: UTF8.self)
        let quoted = text.replacing(#/"close"\s*:\s*(-?[0-9][0-9.eE+\-]*)/#) { match in
            "\"close\":\"\(match.1)\""
        }
        return Data(quoted.utf8)
    }

    struct Row: Decodable {
        let date: String
        let close: String?
    }

    // Optional throughout: a null in an unrelated listing mustn't fail the whole search.
    struct SearchRow: Decodable {
        let Code: String?
        let Exchange: String?
        let Name: String?
        let Currency: String?
        let ISIN: String?
        // A Code that isn't a string, or anything but a boolean for isPrimary, reads as absent:
        // the fund lookup reads these rows too, so one odd listing mustn't fail the search.
        let isPrimary: Bool?

        private enum CodingKeys: String, CodingKey { case Code, Exchange, Name, Currency, ISIN, isPrimary }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            Code = try? c.decodeIfPresent(String.self, forKey: .Code)
            Exchange = try c.decodeIfPresent(String.self, forKey: .Exchange)
            Name = try c.decodeIfPresent(String.self, forKey: .Name)
            Currency = try c.decodeIfPresent(String.self, forKey: .Currency)
            ISIN = try c.decodeIfPresent(String.self, forKey: .ISIN)
            isPrimary = try? c.decodeIfPresent(Bool.self, forKey: .isPrimary)
        }
    }
}
