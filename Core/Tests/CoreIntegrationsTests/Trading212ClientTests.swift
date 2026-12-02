import XCTest
@testable import CoreIntegrations

// Trading 212's positions and history endpoints, from invented answers only: tickers, ISINs, ids and
// amounts are made up, and no request leaves the machine (StubURLProtocol).
final class Trading212ClientTests: XCTestCase {
    private let creds = Trading212Credentials(key: "k", secret: "s")

    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    private func d(_ s: String) -> Decimal { Decimal(string: s)! }

    private func client() -> Trading212Client {
        Trading212Client(credentials: creds, session: StubURLProtocol.session())
    }

    // MARK: - Exact numbers

    func testNumbersOutsideStringsAreQuotedAndStringsAreLeftAlone() {
        let json = #"{"a": 1.2345678901, "b": -0.1, "c": [3, 4e2], "t": "ZZ1_US_EQ", "q": "say \"9\" 7", "n": null, "x": true}"#
        let quoted = String(decoding: T212JSON.quotingNumbers(Data(json.utf8)), as: UTF8.self)
        XCTAssertEqual(quoted, #"{"a": "1.2345678901", "b": "-0.1", "c": ["3", "4e2"], "t": "ZZ1_US_EQ", "q": "say \"9\" 7", "n": null, "x": true}"#)
    }

    func testTenDecimalQuantitiesAndOneTenthDecodeExactly() throws {
        let json = Data("""
        [{"instrument": {"ticker": "ZZA_US_EQ", "isin": "ZZ00000000A1", "name": "Example A", "currency": "USD"},
          "quantity": 1.2345678901, "quantityAvailableForTrading": 1.2345678901, "averagePricePaid": 0.1,
          "currentPrice": 101.37, "createdAt": "2030-01-03T14:30:15.000Z",
          "walletImpact": {"currency": "EUR", "currentValue": 115.29, "totalCost": 0.1, "unrealizedProfitLoss": 115.19,
                           "fxImpact": null}}]
        """.utf8)
        let positions = try Trading212Client.decodePositions(json)
        XCTAssertEqual(positions.count, 1)
        let p = positions[0]
        XCTAssertEqual(p.quantity, d("1.2345678901"))
        XCTAssertEqual(p.averagePricePaid, d("0.1"))
        XCTAssertEqual(p.instrument, Trading212Instrument(ticker: "ZZA_US_EQ", isin: "ZZ00000000A1", name: "Example A", currency: "USD"))
        XCTAssertEqual(p.walletCurrency, "EUR")
        XCTAssertEqual(p.currentValue, d("115.29"))
        XCTAssertEqual(p.totalCost, d("0.1"))
        XCTAssertEqual(p.currentPrice, d("101.37"))
    }

    func testPositionsAlsoReadFromAnItemsObject() throws {
        let json = Data(#"{"items": [{"instrument": {"ticker": "ZZB_EQ"}, "quantity": 2, "walletImpact": {"currency": "EUR", "currentValue": 10}}]}"#.utf8)
        let positions = try Trading212Client.decodePositions(json)
        XCTAssertEqual(positions.map(\.instrument.ticker), ["ZZB_EQ"])
        XCTAssertNil(positions[0].averagePricePaid)
    }

    // Documented as one list, but an object answer that points to more pages is followed to the end.
    func testPagedPositionsAreFollowedToTheEnd() async throws {
        var asked: [String] = []
        StubURLProtocol.handler = { req in
            asked.append(req.url!.absoluteString)
            let first = asked.count == 1
            let next = first ? #""/api/v0/equity/positions?cursor=2""# : "null"
            let ticker = first ? "ZZA_US_EQ" : "ZZB_US_EQ"
            return (200, Data(#"{"items": [{"instrument": {"ticker": "\#(ticker)"}, "quantity": 1, "walletImpact": {"currency": "EUR", "currentValue": 10}}], "nextPagePath": \#(next)}"#.utf8))
        }
        var c = client()
        c.positionsPagePause = .zero
        let positions = try await c.positions()
        XCTAssertEqual(positions.map(\.instrument.ticker), ["ZZA_US_EQ", "ZZB_US_EQ"])
        XCTAssertEqual(asked, ["https://live.trading212.com/api/v0/equity/positions",
                               "https://live.trading212.com/api/v0/equity/positions?cursor=2"])
    }

    func testPositionsWithMorePagesThanReadAreIncomplete() async {
        StubURLProtocol.handler = { _ in
            (200, Data(#"{"items": [], "nextPagePath": "/api/v0/equity/positions?cursor=again"}"#.utf8))
        }
        var c = client()
        c.positionsPagePause = .zero
        c.positionsMaxPages = 3
        do {
            _ = try await c.positions()
            XCTFail("expected an incomplete answer")
        } catch {
            XCTAssertEqual(error as? Trading212IncompleteAnswer, Trading212IncompleteAnswer(endpoint: .positions))
        }
    }

    func testSummaryFiguresStayCents() throws {
        let json = Data(#"{"currency": "EUR", "totalValue": 1234.56, "cash": {"availableToTrade": 0.1, "inPies": 0.2, "reservedForOrders": 0}, "investments": {"currentValue": 1234.26, "totalCost": 1000.01}}"#.utf8)
        let s = try Trading212Client.decodeSummary(json)
        XCTAssertEqual(s.totalValueEur, d("1234.56"))
        XCTAssertEqual(s.cashEur, d("0.3"))
        XCTAssertEqual(s.investedEur, d("1234.26"))
        XCTAssertEqual(s.costBasisEur, d("1000.01"))
    }

    // MARK: - History pages

    func testAnOrdersPageReadsFillsAndSkipsOrdersThatNeverFilled() throws {
        let json = Data("""
        {"items": [
          {"order": {"id": 9000000001, "side": "BUY", "ticker": "ZZA_US_EQ", "status": "FILLED",
                     "instrument": {"ticker": "ZZA_US_EQ", "isin": "ZZ00000000A1", "name": "Example A", "currency": "USD"}},
           "fill": {"id": 8000000001, "filledAt": "2030-01-03T14:30:15.123Z", "price": 40.1, "quantity": 2.5000000001,
                    "type": "TRADE", "tradingMethod": "TOTV",
                    "walletImpact": {"currency": "EUR", "fxRate": 1.08, "netValue": -100.27, "realisedProfitLoss": 0,
                                     "taxes": [{"name": "CURRENCY_CONVERSION_FEE", "quantity": -0.15, "currency": "EUR",
                                                "chargedAt": "2030-01-03T14:30:15Z"}]}}},
          {"order": {"id": 9000000002, "side": "SELL", "ticker": "ZZA_US_EQ", "status": "CANCELLED"}, "fill": null}
        ],
        "nextPagePath": "/api/v0/equity/history/orders?limit=50&cursor=8000000001"}
        """.utf8)
        let page = try Trading212Client.decodeOrders(json)
        XCTAssertEqual(page.nextPagePath, "/api/v0/equity/history/orders?limit=50&cursor=8000000001")
        XCTAssertEqual(page.items.count, 1)
        let f = page.items[0]
        XCTAssertEqual(f.id, "8000000001")
        XCTAssertEqual(f.orderId, "9000000001")
        XCTAssertEqual(f.side, "BUY")
        XCTAssertEqual(f.type, "TRADE")
        XCTAssertEqual(f.quantity, d("2.5000000001"))
        XCTAssertEqual(f.netValue, d("-100.27"))
        XCTAssertEqual(f.walletCurrency, "EUR")
        XCTAssertEqual(f.instrument.isin, "ZZ00000000A1")
        XCTAssertEqual(f.filledAt.timeIntervalSince1970, 1_893_681_015.123, accuracy: 0.001)
    }

    func testADividendsPageReadsTheAmountInTheAccountCurrency() throws {
        let json = Data("""
        {"items": [{"reference": "div-ref-1", "paidOn": "2030-01-20T10:00:00.000+00:00", "type": "ORDINARY",
                    "ticker": "ZZA_US_EQ", "instrument": {"ticker": "ZZA_US_EQ", "isin": "ZZ00000000A1", "name": "Example A"},
                    "quantity": 2.5, "amount": 0.85, "amountInEuro": 0.85, "currency": "EUR", "tickerCurrency": "USD",
                    "grossAmountPerShare": 0.4}],
         "nextPagePath": null}
        """.utf8)
        let page = try Trading212Client.decodeDividends(json)
        XCTAssertNil(page.nextPagePath)
        XCTAssertEqual(page.items, [Trading212Dividend(
            reference: "div-ref-1", paidOn: Date(timeIntervalSince1970: 1_895_133_600), type: "ORDINARY",
            instrument: Trading212Instrument(ticker: "ZZA_US_EQ", isin: "ZZ00000000A1", name: "Example A", currency: nil),
            quantity: d("2.5"), amount: d("0.85"), currency: "EUR")])
    }

    func testATransactionsPageReadsReferenceTypeAndAmount() throws {
        let json = Data(#"{"items": [{"reference": "00000000-aaaa-4000-8000-000000000001", "type": "DEPOSIT", "amount": 1000.0, "currency": "EUR", "dateTime": "2030-01-02T09:00:00Z"}]}"#.utf8)
        let page = try Trading212Client.decodeTransactions(json)
        XCTAssertNil(page.nextPagePath)
        XCTAssertEqual(page.items, [Trading212Transaction(
            reference: "00000000-aaaa-4000-8000-000000000001", type: "DEPOSIT", amount: 1000, currency: "EUR",
            dateTime: Date(timeIntervalSince1970: 1_893_574_800))])
    }

    // MARK: - Requests

    func testTheFirstPageAsksForFiftyAndLaterOnesFollowNextPagePathOnTheSameHost() async throws {
        var asked: [String] = []
        StubURLProtocol.handler = { req in
            asked.append(req.url!.absoluteString)
            XCTAssertTrue(req.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true)
            let next = asked.count == 1 ? #""/api/v0/equity/history/transactions?limit=50&cursor=abc""# : "null"
            return (200, Data(#"{"items": [], "nextPagePath": \#(next)}"#.utf8))
        }
        let first = try await client().transactions(nextPagePath: nil)
        _ = try await client().transactions(nextPagePath: first.nextPagePath)
        XCTAssertEqual(asked, [
            "https://live.trading212.com/api/v0/equity/history/transactions?limit=50",
            "https://live.trading212.com/api/v0/equity/history/transactions?limit=50&cursor=abc",
        ])
    }

    func testANextPagePathOnAnotherHostIsRefusedWithoutARequest() async {
        StubURLProtocol.handler = { _ in
            XCTFail("no request may carry the key elsewhere")
            return (200, Data())
        }
        do {
            _ = try await client().orders(nextPagePath: "https://example.invalid/api/v0/equity/history/orders?cursor=1")
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .badURL)
        }
    }

    func testAMissingScopeIsNamedFromTheBodyOrTheEndpoint() async {
        StubURLProtocol.handler = { _ in (403, Data("Scope( portfolio ) missing for API key".utf8)) }
        do {
            _ = try await client().positions()
            XCTFail("expected a 403")
        } catch {
            let e = error as? Trading212Error
            XCTAssertEqual(e?.status, 403)
            XCTAssertEqual(e?.endpoint, .positions)
            XCTAssertEqual(e?.missingScope, "portfolio")
        }
        XCTAssertEqual(Trading212Error(status: 403, body: "Scope(history:orders) missing for API key").missingScope, "history:orders")
        XCTAssertEqual(Trading212Error(status: 403, body: "Forbidden", endpoint: .dividends).missingScope, "history:dividends")
        XCTAssertNil(Trading212Error(status: 401, body: "Bad API key", endpoint: .dividends).missingScope)
    }

    func testARateLimitIsA429ForItsEndpoint() async {
        StubURLProtocol.handler = { _ in (429, Data("Limited: 20 / 1m0s".utf8)) }
        do {
            _ = try await client().dividends(nextPagePath: nil)
            XCTFail("expected a 429")
        } catch {
            XCTAssertEqual(error as? Trading212Error, Trading212Error(status: 429, body: "Limited: 20 / 1m0s", endpoint: .dividends))
        }
    }
}
