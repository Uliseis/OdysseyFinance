import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Each request, and the key scope Trading 212 checks for it: a key is made with its scopes ticked one by one.
public enum Trading212Endpoint: String, Codable, CaseIterable, Sendable {
    case summary, positions, orders, dividends, transactions

    public var scope: String {
        switch self {
        case .summary: "account"
        case .positions: "portfolio"
        case .orders: "history:orders"
        case .dividends: "history:dividends"
        case .transactions: "history:transactions"
        }
    }

    var path: String {
        switch self {
        case .summary: "equity/account/summary"
        case .positions: "equity/positions"
        case .orders: "equity/history/orders"
        case .dividends: "equity/history/dividends"
        case .transactions: "equity/history/transactions"
        }
    }
}

public struct Trading212Error: Error, Equatable {
    public let status: Int
    public let body: String
    public var endpoint: Trading212Endpoint? = nil

    // A 403 means the key lacks the request's scope. Its body names it ("Scope( portfolio ) missing
    // for API key"); without that, it's the scope the endpoint is documented to need.
    public var missingScope: String? {
        guard status == 403 else { return nil }
        if let match = body.firstMatch(of: /Scope\(\s*([^)\s]+)\s*\)/) { return String(match.1) }
        return endpoint?.scope
    }
}

// An answer that pointed to more pages than were read: a total from it would be short.
public struct Trading212IncompleteAnswer: Error, Equatable {
    public let endpoint: Trading212Endpoint
}

public struct Trading212Credentials: Equatable, Sendable {
    public let key: String
    public let secret: String
    public init(key: String, secret: String) {
        self.key = key
        self.secret = secret
    }

    // HTTP Basic: base64(key:secret).
    public var basicAuthHeader: String {
        "Basic " + Data("\(key):\(secret)".utf8).base64EncodedString()
    }
}

// What /equity/account/summary gives us. Trading 212 reports its own cost basis, so the
// account's P&L can be cross-checked against the ledger-derived one rather than trusted blind.
public struct Trading212Summary: Equatable, Sendable {
    public let totalValueEur: Decimal
    public let currency: String
    public let investedEur: Decimal?
    public let costBasisEur: Decimal?
    public let unrealizedPnlEur: Decimal?
    public let realizedPnlEur: Decimal?
    public let cashEur: Decimal?
}

public struct Trading212Instrument: Codable, Equatable, Sendable {
    // Like ZZA_US_EQ.
    public let ticker: String
    public let isin: String?
    public let name: String?
    // The price currency.
    public let currency: String?
}

// One open position. The wallet figures are in the account's currency; the average price is Trading
// 212's own average cost, kept as reported and never shown as P&L.
public struct Trading212Position: Equatable, Sendable {
    public let instrument: Trading212Instrument
    public let quantity: Decimal
    public let averagePricePaid: Decimal?
    public let currentPrice: Decimal?
    public let walletCurrency: String
    public let currentValue: Decimal
    public let totalCost: Decimal?
}

// One fill of an order; an order that never filled moved nothing and isn't one.
public struct Trading212Fill: Codable, Equatable, Sendable {
    public let id: String
    public let orderId: String?
    public let filledAt: Date
    // TRADE, STOCK_SPLIT or another corporate action.
    public let type: String?
    // The order's BUY or SELL.
    public let side: String?
    public let instrument: Trading212Instrument
    public let quantity: Decimal
    public let price: Decimal?
    // The cash the fill moved in the wallet, fees and taxes included.
    public let walletCurrency: String
    public let netValue: Decimal
}

public struct Trading212Dividend: Codable, Equatable, Sendable {
    public let reference: String?
    public let paidOn: Date
    public let type: String?
    public let instrument: Trading212Instrument
    public let quantity: Decimal?
    // Net, in the account's currency, which `currency` names.
    public let amount: Decimal
    public let currency: String?
}

public struct Trading212Transaction: Codable, Equatable, Sendable {
    public let reference: String?
    // DEPOSIT, WITHDRAW, TRANSFER, FEE, INTEREST_ON_FREE_CASH or LENDING_INTEREST.
    public let type: String
    public let amount: Decimal
    public let currency: String
    public let dateTime: Date
}

// Newest first, as Trading 212 pages its history.
public struct Trading212Page<Item: Sendable>: Sendable {
    public let items: [Item]
    public let nextPagePath: String?
}

// Callers inject fakes through this.
public protocol Trading212Source: Sendable {
    func accountSummary() async throws -> Trading212Summary
    func positions() async throws -> [Trading212Position]
    // nil asks for the first page; otherwise the page an earlier answer pointed to.
    func orders(nextPagePath: String?) async throws -> Trading212Page<Trading212Fill>
    func dividends(nextPagePath: String?) async throws -> Trading212Page<Trading212Dividend>
    func transactions(nextPagePath: String?) async throws -> Trading212Page<Trading212Transaction>
}

public struct Trading212Client: Trading212Source, Sendable {
    public let baseURL: URL
    let credentials: Trading212Credentials
    let session: URLSession

    // The most a history page holds.
    static let pageLimit = 50
    // Positions come as one list; an answer paged anyway is followed within their 1 request a second.
    var positionsPagePause: Duration = .milliseconds(1100)
    var positionsMaxPages = 10

    public init(
        credentials: Trading212Credentials,
        baseURL: URL = URL(string: "https://live.trading212.com/api/v0")!,
        session: URLSession = .shared
    ) {
        self.credentials = credentials
        self.baseURL = baseURL
        self.session = session
    }

    func makeRequest(path: String) -> URLRequest {
        makeRequest(url: baseURL.appendingPathComponent(path))
    }

    func makeRequest(url: URL) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(credentials.basicAuthHeader, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        return req
    }

    public func accountSummary() async throws -> Trading212Summary {
        try Self.decodeSummary(try await get(.summary, url: baseURL.appendingPathComponent(Trading212Endpoint.summary.path)))
    }

    public func positions() async throws -> [Trading212Position] {
        var url = baseURL.appendingPathComponent(Trading212Endpoint.positions.path)
        var positions: [Trading212Position] = []
        for page in 0..<positionsMaxPages {
            if page > 0 { try await Task.sleep(for: positionsPagePause) }
            let answer = try Self.decodePositionsPage(try await get(.positions, url: url))
            positions += answer.items
            guard let next = answer.nextPagePath else { return positions }
            url = try resolve(next)
        }
        throw Trading212IncompleteAnswer(endpoint: .positions)
    }

    public func orders(nextPagePath: String?) async throws -> Trading212Page<Trading212Fill> {
        try Self.decodeOrders(try await get(.orders, url: pageURL(.orders, nextPagePath: nextPagePath)))
    }

    public func dividends(nextPagePath: String?) async throws -> Trading212Page<Trading212Dividend> {
        try Self.decodeDividends(try await get(.dividends, url: pageURL(.dividends, nextPagePath: nextPagePath)))
    }

    public func transactions(nextPagePath: String?) async throws -> Trading212Page<Trading212Transaction> {
        try Self.decodeTransactions(try await get(.transactions, url: pageURL(.transactions, nextPagePath: nextPagePath)))
    }

    private func get(_ endpoint: Trading212Endpoint, url: URL) async throws -> Data {
        let (data, response) = try await session.data(for: makeRequest(url: url))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw Trading212Error(status: status, body: String(decoding: data, as: UTF8.self), endpoint: endpoint)
        }
        return data
    }

    // The first page asks for the most a page holds; a later one is the path the answer gave, which
    // must stay on the API's own host: the request carries the key.
    func pageURL(_ endpoint: Trading212Endpoint, nextPagePath: String?) throws -> URL {
        guard let nextPagePath else {
            var comps = URLComponents(url: baseURL.appendingPathComponent(endpoint.path), resolvingAgainstBaseURL: false)!
            comps.queryItems = [URLQueryItem(name: "limit", value: "\(Self.pageLimit)")]
            return comps.url!
        }
        return try resolve(nextPagePath)
    }

    private func resolve(_ nextPagePath: String) throws -> URL {
        let url = nextPagePath.hasPrefix("/") || nextPagePath.contains("://")
            ? URL(string: nextPagePath, relativeTo: baseURL)?.absoluteURL
            : URL(string: baseURL.absoluteString + "/" + nextPagePath)
        guard let url, url.scheme == baseURL.scheme, url.host() == baseURL.host() else { throw URLError(.badURL) }
        return url
    }

    // MARK: - Decoding

    // Split out so the shapes are testable without a live key.
    public static func decodeSummary(_ data: Data) throws -> Trading212Summary {
        let raw = try T212JSON.decode(RawSummary.self, from: data)
        let cash = raw.cash
        let cashTotal: Decimal? = cash.map {
            ($0.availableToTrade?.value ?? 0) + ($0.inPies?.value ?? 0) + ($0.reservedForOrders?.value ?? 0)
        }
        return Trading212Summary(
            totalValueEur: raw.totalValue?.value ?? 0,
            currency: raw.currency ?? "EUR",
            investedEur: raw.investments?.currentValue?.value,
            costBasisEur: raw.investments?.totalCost?.value,
            unrealizedPnlEur: raw.investments?.unrealizedProfitLoss?.value,
            realizedPnlEur: raw.investments?.realizedProfitLoss?.value,
            cashEur: cashTotal
        )
    }

    // One page's positions; positions() reads every page.
    public static func decodePositions(_ data: Data) throws -> [Trading212Position] {
        try decodePositionsPage(data).items
    }

    // A list, or an object holding one as items, maybe with the path to more.
    public static func decodePositionsPage(_ data: Data) throws -> Trading212Page<Trading212Position> {
        let isList = data.first { !$0.isWhitespaceByte } == UInt8(ascii: "[")
        let page = isList
            ? RawPage(items: try T212JSON.decode([RawPosition].self, from: data), nextPagePath: nil)
            : try T212JSON.decode(RawPage<RawPosition>.self, from: data)
        let items = try page.items.map { p in
            Trading212Position(
                instrument: try p.instrument.instrument(), quantity: p.quantity.value,
                averagePricePaid: p.averagePricePaid?.value, currentPrice: p.currentPrice?.value,
                walletCurrency: p.walletImpact.currency, currentValue: p.walletImpact.currentValue.value,
                totalCost: p.walletImpact.totalCost?.value)
        }
        return Trading212Page(items: items, nextPagePath: page.nextPagePath)
    }

    public static func decodeOrders(_ data: Data) throws -> Trading212Page<Trading212Fill> {
        let raw = try T212JSON.decode(RawPage<RawOrderItem>.self, from: data)
        let fills = try raw.items.compactMap { item -> Trading212Fill? in
            guard let fill = item.fill else { return nil }
            let instrument = try item.order.instrument?.instrument()
                ?? Trading212Instrument(ticker: try required(item.order.ticker, "order.ticker"), isin: nil, name: nil, currency: nil)
            return Trading212Fill(
                id: fill.id, orderId: item.order.id, filledAt: try T212JSON.date(fill.filledAt), type: fill.type,
                side: item.order.side, instrument: instrument, quantity: fill.quantity.value, price: fill.price?.value,
                walletCurrency: fill.walletImpact.currency, netValue: fill.walletImpact.netValue.value)
        }
        return Trading212Page(items: fills, nextPagePath: raw.nextPagePath)
    }

    public static func decodeDividends(_ data: Data) throws -> Trading212Page<Trading212Dividend> {
        let raw = try T212JSON.decode(RawPage<RawDividend>.self, from: data)
        let items = try raw.items.map { d in
            let instrument = try d.instrument?.instrument()
                ?? Trading212Instrument(ticker: try required(d.ticker, "ticker"), isin: nil, name: nil, currency: nil)
            return Trading212Dividend(
                reference: d.reference, paidOn: try T212JSON.date(d.paidOn), type: d.type, instrument: instrument,
                quantity: d.quantity?.value, amount: d.amount.value, currency: d.currency)
        }
        return Trading212Page(items: items, nextPagePath: raw.nextPagePath)
    }

    public static func decodeTransactions(_ data: Data) throws -> Trading212Page<Trading212Transaction> {
        let raw = try T212JSON.decode(RawPage<RawTransaction>.self, from: data)
        let items = try raw.items.map { t in
            Trading212Transaction(
                reference: t.reference, type: t.type, amount: t.amount.value, currency: t.currency,
                dateTime: try T212JSON.date(t.dateTime))
        }
        return Trading212Page(items: items, nextPagePath: raw.nextPagePath)
    }

    private static func required(_ value: String?, _ field: String) throws -> String {
        guard let value else { throw T212JSON.Problem.missing(field) }
        return value
    }

    struct RawSummary: Decodable {
        let totalValue: T212Number?
        let currency: String?
        let cash: RawCash?
        let investments: RawInvestments?
    }
    struct RawCash: Decodable {
        let availableToTrade: T212Number?
        let inPies: T212Number?
        let reservedForOrders: T212Number?
    }
    struct RawInvestments: Decodable {
        let currentValue: T212Number?
        let totalCost: T212Number?
        let unrealizedProfitLoss: T212Number?
        let realizedProfitLoss: T212Number?
    }

    struct RawPage<Item: Decodable>: Decodable {
        let items: [Item]
        let nextPagePath: String?
    }
    struct RawInstrument: Decodable {
        let ticker: String?
        let isin: String?
        let name: String?
        let currency: String?

        func instrument() throws -> Trading212Instrument {
            Trading212Instrument(ticker: try required(ticker, "instrument.ticker"), isin: isin, name: name, currency: currency)
        }
    }
    struct RawPosition: Decodable {
        let instrument: RawInstrument
        let quantity: T212Number
        let averagePricePaid: T212Number?
        let currentPrice: T212Number?
        let walletImpact: RawPositionWallet
    }
    struct RawPositionWallet: Decodable {
        let currency: String
        let currentValue: T212Number
        let totalCost: T212Number?
    }
    // Ids are JSON integers, read as text by T212JSON.
    struct RawOrderItem: Decodable {
        let order: RawOrder
        let fill: RawFill?
    }
    struct RawOrder: Decodable {
        let id: String?
        let side: String?
        let ticker: String?
        let instrument: RawInstrument?
    }
    struct RawFill: Decodable {
        let id: String
        let filledAt: String
        let price: T212Number?
        let quantity: T212Number
        let type: String?
        let walletImpact: RawFillWallet
    }
    struct RawFillWallet: Decodable {
        let currency: String
        let netValue: T212Number
    }
    struct RawDividend: Decodable {
        let reference: String?
        let paidOn: String
        let type: String?
        let ticker: String?
        let instrument: RawInstrument?
        let quantity: T212Number?
        let amount: T212Number
        let currency: String?
    }
    struct RawTransaction: Decodable {
        let reference: String?
        let type: String
        let amount: T212Number
        let currency: String
        let dateTime: String
    }
}

// JSONDecoder has read numbers through Double on some Foundation versions (5.1234 became
// 5.123400000000001024), and a ten-decimal quantity must keep its digits for the units check (D22).
// Every number outside a string is turned into a string first, then read back as a Decimal.
enum T212JSON {
    enum Problem: Error, Equatable {
        case missing(String)
        case badDate(String)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: quotingNumbers(data))
    }

    static func quotingNumbers(_ data: Data) -> Data {
        let bytes = [UInt8](data)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count + bytes.count / 4)
        var inString = false, escaped = false
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if inString {
                if escaped { escaped = false } else if b == backslash { escaped = true } else if b == quote { inString = false }
                out.append(b)
                i += 1
            } else if b == quote {
                inString = true
                out.append(b)
                i += 1
            } else if b == minus || isDigit(b) {
                var end = i
                while end < bytes.count, isDigit(bytes[end]) || numberMarks.contains(bytes[end]) { end += 1 }
                out.append(quote)
                out.append(contentsOf: bytes[i..<end])
                out.append(quote)
                i = end
            } else {
                out.append(b)
                i += 1
            }
        }
        return Data(out)
    }

    // ISO 8601, with or without fractions of a second, in UTC or with an offset.
    static func date(_ text: String) throws -> Date {
        if let date = try? fractional.parse(text) { return date }
        if let date = try? plain.parse(text) { return date }
        throw Problem.badDate(text)
    }

    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let plain = Date.ISO8601FormatStyle()
    private static let quote = UInt8(ascii: "\""), backslash = UInt8(ascii: "\\"), minus = UInt8(ascii: "-")
    private static let numberMarks: Set<UInt8> = [UInt8(ascii: "."), UInt8(ascii: "e"), UInt8(ascii: "E"),
                                                 UInt8(ascii: "+"), UInt8(ascii: "-")]
    private static func isDigit(_ b: UInt8) -> Bool { b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") }
}

// A number Trading 212 sent, read from the text T212JSON made of it.
struct T212Number: Decodable, Sendable {
    let value: Decimal

    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        let text = try c.decode(String.self)
        guard let value = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "not a number: \(text)")
        }
        self.value = value
    }
}

private extension UInt8 {
    var isWhitespaceByte: Bool { self == 0x20 || self == 0x09 || self == 0x0A || self == 0x0D }
}
