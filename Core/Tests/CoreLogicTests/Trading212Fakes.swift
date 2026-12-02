import Foundation
@testable import CoreIntegrations
@testable import CoreLogic

// Stands in for Trading 212's API with invented answers: tickers like ZZA_US_EQ, ISINs starting ZZ,
// made-up ids and amounts. Pages are keyed by the path asked for, "" being the first.
actor FakeTrading212: Trading212Source {
    typealias Pages<Item: Sendable> = [String: Result<Trading212Page<Item>, any Error>]

    var summary: Result<Trading212Summary, any Error>
    var positionsAnswer: Result<[Trading212Position], any Error>
    var orderPages: Pages<Trading212Fill>
    var dividendPages: Pages<Trading212Dividend>
    var transactionPages: Pages<Trading212Transaction>
    private(set) var asked: [String] = []

    init(
        summary: Result<Trading212Summary, any Error> = .success(FakeTrading212.summary(total: "105.00", cash: "5.00")),
        positions: Result<[Trading212Position], any Error> = .success([]),
        orders: Pages<Trading212Fill> = [:], dividends: Pages<Trading212Dividend> = [:],
        transactions: Pages<Trading212Transaction> = [:]
    ) {
        self.summary = summary
        self.positionsAnswer = positions
        self.orderPages = orders
        self.dividendPages = dividends
        self.transactionPages = transactions
    }

    func setOrders(_ pages: Pages<Trading212Fill>) { orderPages = pages }

    func accountSummary() async throws -> Trading212Summary {
        asked.append("summary")
        return try summary.get()
    }

    func positions() async throws -> [Trading212Position] {
        asked.append("positions")
        return try positionsAnswer.get()
    }

    func orders(nextPagePath: String?) async throws -> Trading212Page<Trading212Fill> {
        asked.append("orders \(nextPagePath ?? "")")
        return try (orderPages[nextPagePath ?? ""] ?? .success(Trading212Page(items: [], nextPagePath: nil))).get()
    }

    func dividends(nextPagePath: String?) async throws -> Trading212Page<Trading212Dividend> {
        asked.append("dividends \(nextPagePath ?? "")")
        return try (dividendPages[nextPagePath ?? ""] ?? .success(Trading212Page(items: [], nextPagePath: nil))).get()
    }

    func transactions(nextPagePath: String?) async throws -> Trading212Page<Trading212Transaction> {
        asked.append("transactions \(nextPagePath ?? "")")
        return try (transactionPages[nextPagePath ?? ""] ?? .success(Trading212Page(items: [], nextPagePath: nil))).get()
    }

    // MARK: - Invented items

    static let isinA = "ZZ00000000A1", isinB = "ZZ00000000B2"

    static func at(_ iso: String) -> Date { try! T212JSON.date(iso) }
    static func d(_ s: String) -> Decimal { Decimal(string: s)! }

    static func summary(total: String, cash: String?) -> Trading212Summary {
        Trading212Summary(totalValueEur: d(total), currency: "EUR", investedEur: nil, costBasisEur: nil,
                          unrealizedPnlEur: nil, realizedPnlEur: nil, cashEur: cash.map(d))
    }

    static func position(_ ticker: String, isin: String?, quantity: String, value: String, wallet: String = "EUR") -> Trading212Position {
        Trading212Position(
            instrument: Trading212Instrument(ticker: ticker, isin: isin, name: "Example \(ticker)", currency: "USD"),
            quantity: d(quantity), averagePricePaid: d("10"), currentPrice: d("11"), walletCurrency: wallet,
            currentValue: d(value), totalCost: d("9"))
    }

    static func fill(
        _ id: String, _ when: String, side: String = "BUY", type: String? = "TRADE", ticker: String = "ZZA_US_EQ",
        isin: String? = isinA, units: String, net: String, wallet: String = "EUR", order: String? = nil
    ) -> Trading212Fill {
        Trading212Fill(
            id: id, orderId: order ?? "9\(id)", filledAt: at(when), type: type, side: side,
            instrument: Trading212Instrument(ticker: ticker, isin: isin, name: "Example \(ticker)", currency: "USD"),
            quantity: d(units), price: nil, walletCurrency: wallet, netValue: d(net))
    }

    static func dividend(
        _ reference: String, _ when: String, ticker: String = "ZZA_US_EQ", isin: String? = isinA, amount: String,
        type: String = "ORDINARY", currency: String = "EUR"
    ) -> Trading212Dividend {
        Trading212Dividend(
            reference: reference, paidOn: at(when), type: type,
            instrument: Trading212Instrument(ticker: ticker, isin: isin, name: "Example \(ticker)", currency: "USD"),
            quantity: d("2.5"), amount: d(amount), currency: currency)
    }

    static func transaction(_ reference: String, _ when: String, type: String, amount: String, currency: String = "EUR") -> Trading212Transaction {
        Trading212Transaction(reference: reference, type: type, amount: d(amount), currency: currency, dateTime: at(when))
    }

    static func page<Item: Sendable>(_ items: [Item], next: String? = nil) -> Result<Trading212Page<Item>, any Error> {
        .success(Trading212Page(items: items, nextPagePath: next))
    }
}

// The cache in memory, counting saves.
final class MemoryTrading212Cache: Trading212CacheStore {
    var stored: CoreLogic.Trading212Cache?
    var saves = 0
    var failSaves = false

    init(_ stored: CoreLogic.Trading212Cache? = CoreLogic.Trading212Cache()) { self.stored = stored }

    func load() -> CoreLogic.Trading212Cache? { stored }

    func save(_ cache: CoreLogic.Trading212Cache) throws {
        if failSaves { throw CocoaError(.fileWriteNoPermission) }
        saves += 1
        stored = cache
    }
}
