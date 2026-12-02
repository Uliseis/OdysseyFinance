import XCTest
@testable import CoreIntegrations

// Serves canned responses to a URLSession so the fetch paths run without the network.
// XCTest runs these serially, so one shared handler is enough.
final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data))?

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        do {
            let (status, data) = try Self.handler!(request)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

final class FundPriceClientsTests: XCTestCase {
    private let isin = "ZZ0000000A00"
    private let key = "test-eodhd-key"

    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    private func day(_ s: String) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let p = s.split(separator: "-").map { Int($0)! }
        return cal.date(from: DateComponents(year: p[0], month: p[1], day: p[2]))!
    }

    private func query(_ req: URLRequest) -> [String: String] {
        let items = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    // MARK: EODHD

    func testEODHDRequestAddressesTheFundOnEUFUNDWithTheKeyOnlyInApiToken() {
        let req = EODHDClient(apiKey: key).makeRequest(
            isin: isin, from: day("2026-01-02"), to: day("2026-03-31"))
        XCTAssertEqual(req.url?.host, "eodhd.com")
        XCTAssertEqual(req.url?.path, "/api/eod/ZZ0000000A00.EUFUND")
        XCTAssertEqual(query(req), [
            "api_token": key, "fmt": "json", "from": "2026-01-02", "to": "2026-03-31",
        ])
        XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(req.url!.absoluteString.components(separatedBy: key).count, 2,
                       "the key appears once, in api_token")
        XCTAssertFalse((req.allHTTPHeaderFields ?? [:]).values.contains { $0.contains(key) })
    }

    func testEODHDDecodeKeepsTheFundsDigitsExact() throws {
        let json = Data("""
        [
          {"date":"2026-03-02","open":7.4321,"high":7.4321,"low":7.4321,"close":7.4321,"adjusted_close":7.4321,"volume":0},
          {"date":"2026-03-03","open":12.0305,"high":12.0305,"low":12.0305,"close":12.0305,"adjusted_close":12.0305,"volume":0},
          {"date":"2026-03-04","open":2.0468,"high":2.0468,"low":2.0468,"close": 2.0468,"adjusted_close":2.0468,"volume":0},
          {"date":"2026-03-05","open":7.4,"high":7.4,"low":7.4,"close":7.4,"adjusted_close":7.4,"volume":0},
          {"date":"2026-03-06","open":3456.7,"high":3456.7,"low":3456.7,"close":3456.7,"adjusted_close":3456.7,"volume":0},
          {"date":"2026-03-09","open":0.30000000000000004,"high":0,"low":0,"close":0.30000000000000004,"adjusted_close":0,"volume":0}
        ]
        """.utf8)
        let quotes = try EODHDClient.decodeHistory(json, isin: isin, currency: "EUR")
        XCTAssertEqual(quotes.map(\.price.description),
                       ["7.4321", "12.0305", "2.0468", "7.4", "3456.7", "0.30000000000000004"])
        XCTAssertEqual(quotes[1].price, Decimal(string: "12.0305"))
        let quoted = String(decoding: EODHDClient.quotingClose(json), as: UTF8.self)
        XCTAssertTrue(quoted.contains(#""close":"7.4321""#))
        XCTAssertTrue(quoted.contains(#""adjusted_close":7.4321"#))
        XCTAssertEqual(quotes[1], FundQuote(
            isin: isin, day: day("2026-03-03"), price: Decimal(string: "12.0305")!, currency: "EUR"))
    }

    func testEODHDDecodeSortsByDayAndSkipsRowsWithoutANav() throws {
        let json = Data("""
        [
          {"date":"2026-03-04","close":6.5},
          {"date":"2026-03-02","close":6.25},
          {"date":"2026-03-03","close":null},
          {"date":"2026-03-05","close":0}
        ]
        """.utf8)
        let quotes = try EODHDClient.decodeHistory(json, isin: isin, currency: "EUR")
        XCTAssertEqual(quotes.map(\.day), [day("2026-03-02"), day("2026-03-04")])
    }

    func testEODHDDecodeOfAnUnreadableBodyIsAParseErrorOrTheDailyLimit() {
        XCTAssertThrowsError(try EODHDClient.decodeHistory(
            Data("You exceeded your daily API requests limit.".utf8), isin: isin, currency: "EUR")
        ) { XCTAssertEqual($0 as? FundPriceError, .rateLimited) }
        XCTAssertThrowsError(try EODHDClient.decodeHistory(
            Data(#"{"unexpected":true}"#.utf8), isin: isin, currency: "EUR")
        ) {
            guard case .parse = $0 as? FundPriceError else { return XCTFail("\($0)") }
        }
    }

    func testEODHDErrorMapping() {
        XCTAssertEqual(EODHDClient.error(status: 401, body: "Unauthenticated"), .unauthorized)
        XCTAssertEqual(EODHDClient.error(status: 403, body: "Forbidden"), .unauthorized)
        XCTAssertEqual(EODHDClient.error(status: 402, body: ""), .rateLimited)
        XCTAssertEqual(EODHDClient.error(status: 429, body: ""), .rateLimited)
        XCTAssertEqual(EODHDClient.error(status: 404, body: "Ticker Not Found."), .notFound)
        let long = String(repeating: "x", count: 500)
        XCTAssertEqual(EODHDClient.error(status: 500, body: long),
                       .badResponse(status: 500, body: String(repeating: "x", count: 200)))
    }

    // Only the status decides: "limit" turns up in plenty of error bodies that aren't the daily limit.
    func testEODHDErrorMappingIgnoresALimitInTheBody() {
        let body = "Example error: rate limit details"
        XCTAssertEqual(EODHDClient.error(status: 401, body: body), .unauthorized)
        XCTAssertEqual(EODHDClient.error(status: 403, body: body), .unauthorized)
        XCTAssertEqual(EODHDClient.error(status: 404, body: body), .notFound)
        XCTAssertEqual(EODHDClient.error(status: 500, body: body), .badResponse(status: 500, body: body))
        XCTAssertEqual(EODHDClient.error(status: 503, body: body), .badResponse(status: 503, body: body))
    }

    func testEODHDRecentReturnsTheWholeTwoWeekWindowOldestFirst() async throws {
        var seen: URLRequest?
        StubURLProtocol.handler = { req in
            seen = req
            return (200, Data(#"[{"date":"2026-03-13","close":4.1093},{"date":"2026-03-12","close":4.0721}]"#.utf8))
        }
        let client = EODHDClient(apiKey: key, session: StubURLProtocol.session())
        let quotes = try await client.recent(isin: isin, currency: "EUR", since: nil, asOf: day("2026-03-16"))
        XCTAssertEqual(quotes, [
            FundQuote(isin: isin, day: day("2026-03-12"), price: Decimal(string: "4.0721")!, currency: "EUR"),
            FundQuote(isin: isin, day: day("2026-03-13"), price: Decimal(string: "4.1093")!, currency: "EUR"),
        ])
        XCTAssertEqual(query(try XCTUnwrap(seen))["from"], "2026-03-02")
        XCTAssertEqual(query(try XCTUnwrap(seen))["to"], "2026-03-16")
    }

    func testEODHDRecentReachesBackToSinceButNeverPastAYear() async throws {
        var froms: [String] = []
        StubURLProtocol.handler = { req in
            froms.append(self.query(req)["from"] ?? "")
            return (200, Data(#"[{"date":"2026-03-13","close":4.1093}]"#.utf8))
        }
        let client = EODHDClient(apiKey: key, session: StubURLProtocol.session())
        for since in ["2026-01-20", "2026-03-10", "2024-06-01"] {
            _ = try await client.recent(isin: isin, currency: "EUR", since: day(since), asOf: day("2026-03-16"))
        }
        XCTAssertEqual(froms, ["2026-01-20", "2026-03-02", "2025-03-16"],
                       "an earlier day widens the window, a later one doesn't narrow it, and the free plan stops at a year")
    }

    func testEODHDRecentOnAnEmptyWindowIsNotFound() async {
        StubURLProtocol.handler = { _ in (200, Data("[]".utf8)) }
        let client = EODHDClient(apiKey: key, session: StubURLProtocol.session())
        do {
            _ = try await client.recent(isin: isin, currency: "EUR", since: nil)
            XCTFail("expected notFound")
        } catch {
            XCTAssertEqual(error as? FundPriceError, .notFound)
        }
    }

    func testEODHDErrorsNeverCarryTheKey() async {
        StubURLProtocol.handler = { req in (500, Data("bad gateway for \(req.url!.absoluteString)".utf8)) }
        let client = EODHDClient(apiKey: key, session: StubURLProtocol.session())
        do {
            _ = try await client.recent(isin: isin, currency: "EUR", since: nil)
            XCTFail("expected badResponse")
        } catch {
            guard case .badResponse(500, let body) = error as? FundPriceError else {
                return XCTFail("\(error)")
            }
            XCTAssertFalse(body.contains(key))
        }

        StubURLProtocol.handler = { req in
            throw URLError(.notConnectedToInternet, userInfo: [NSURLErrorFailingURLErrorKey: req.url!])
        }
        do {
            _ = try await client.recent(isin: isin, currency: "EUR", since: nil)
            XCTFail("expected a transport error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
            XCTAssertFalse(String(describing: error).contains(key))
            XCTAssertFalse((error as NSError).userInfo.description.contains(key))
        }
    }

    // MARK: EODHD search

    func testEODHDSearchRequestAddressesTheISINWithTheKeyOnlyInApiToken() {
        let req = EODHDClient(apiKey: key).makeSearchRequest(isin: isin)
        XCTAssertEqual(req.url?.host, "eodhd.com")
        XCTAssertEqual(req.url?.path, "/api/search/ZZ0000000A00")
        XCTAssertEqual(query(req), ["api_token": key, "fmt": "json", "limit": "50"],
                       "the default 15 rows could leave out the listing wanted")
        XCTAssertEqual(req.url!.absoluteString.components(separatedBy: key).count, 2)
    }

    func testEODHDSearchTakesTheEUFUNDRowForTheISIN() throws {
        let json = Data("""
        [
          {"Code":"0P0000ZZZA","Exchange":"EUFUND","Name":"Example Other Fund","Type":"FUND","Country":"Unknown","Currency":"USD","ISIN":"ZZ0000000B09","previousClose":2.0468},
          {"Code":"ZZXA","Exchange":"F","Name":"Example Fund Listing","Type":"FUND","Country":"Germany","Currency":"EUR","ISIN":"ZZ0000000A00","previousClose":7.4321},
          {"Code":"0P0000ZZZB","Exchange":"EUFUND","Name":"Example World Index Fund EUR Acc","Type":"FUND","Country":"Unknown","Currency":"EUR","ISIN":"ZZ0000000A00","previousClose":7.4321},
          {"Code":"ZZXB","Exchange":"US","Name":"Example Without ISIN","Type":"Common Stock","Country":"USA","Currency":null,"ISIN":null}
        ]
        """.utf8)
        XCTAssertEqual(try EODHDClient.decodeSearch(json, isin: isin), FundInfo(
            isin: isin, name: "Example World Index Fund EUR Acc", currency: "EUR"))
    }

    func testEODHDSearchWithoutAnEUFUNDRowIsNotFound() {
        let listedElsewhere = Data(#"[{"Code":"ZZXA","Exchange":"F","Name":"Example","Type":"FUND","Currency":"EUR","ISIN":"ZZ0000000A00"}]"#.utf8)
        for body in [listedElsewhere, Data("[]".utf8)] {
            XCTAssertThrowsError(try EODHDClient.decodeSearch(body, isin: isin)) {
                XCTAssertEqual($0 as? FundPriceError, .notFound)
            }
        }
    }

    func testEODHDSearchOfAnUnreadableBodyIsAParseErrorOrTheDailyLimit() {
        XCTAssertThrowsError(try EODHDClient.decodeSearch(
            Data("You exceeded your daily API requests limit.".utf8), isin: isin)
        ) { XCTAssertEqual($0 as? FundPriceError, .rateLimited) }
        XCTAssertThrowsError(try EODHDClient.decodeSearch(Data(#"{"unexpected":true}"#.utf8), isin: isin)) {
            guard case .parse = $0 as? FundPriceError else { return XCTFail("\($0)") }
        }
    }

    func testEODHDLookupMapsStatusesAndNeverCarriesTheKey() async {
        let client = EODHDClient(apiKey: key, session: StubURLProtocol.session())
        for (status, expected) in [(401, FundPriceError.unauthorized), (429, .rateLimited), (404, .notFound)] {
            StubURLProtocol.handler = { _ in (status, Data()) }
            do {
                _ = try await client.lookup(isin: isin)
                XCTFail("expected \(expected)")
            } catch {
                XCTAssertEqual(error as? FundPriceError, expected)
            }
        }

        StubURLProtocol.handler = { req in (500, Data("bad gateway for \(req.url!.absoluteString)".utf8)) }
        do {
            _ = try await client.lookup(isin: isin)
            XCTFail("expected badResponse")
        } catch {
            guard case .badResponse(500, let body) = error as? FundPriceError else { return XCTFail("\(error)") }
            XCTAssertFalse(body.contains(key))
        }

        StubURLProtocol.handler = { req in
            throw URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: req.url!])
        }
        do {
            _ = try await client.lookup(isin: isin)
            XCTFail("expected a transport error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
            XCTAssertFalse(String(describing: error).contains(key))
            XCTAssertFalse((error as NSError).userInfo.description.contains(key))
        }
    }

    func testEODHDLookupReadsTheSearchResult() async throws {
        var seen: URLRequest?
        StubURLProtocol.handler = { req in
            seen = req
            return (200, Data(#"[{"Code":"0P0000ZZZB","Exchange":"EUFUND","Name":"Example Fund","Type":"FUND","Currency":"EUR","ISIN":"ZZ0000000A00"}]"#.utf8))
        }
        let client = EODHDClient(apiKey: key, session: StubURLProtocol.session())
        let info = try await client.lookup(isin: isin)
        XCTAssertEqual(info, FundInfo(isin: isin, name: "Example Fund", currency: "EUR"))
        XCTAssertEqual(try XCTUnwrap(seen).url?.path, "/api/search/ZZ0000000A00")
    }

    // MARK: EODHD stocks and forex

    private let stockSearch = Data("""
    [
      {"Code":"0P0000ZZZC","Exchange":"EUFUND","Name":"Example Stock Fund","Type":"FUND","Currency":"EUR","ISIN":"ZZ0000000S01"},
      {"Code":"ZZB","Exchange":"BR","Name":"Example Stock","Type":"Common Stock","Currency":"EUR","ISIN":"ZZ0000000S01"},
      {"Code":"ZZP","Exchange":"PA","Name":"Example Stock","Type":"Common Stock","Currency":"EUR","ISIN":"ZZ0000000S01"},
      {"Code":"ZZF","Exchange":"F","Name":"Example Stock","Type":"Common Stock","Currency":"EUR","ISIN":"ZZ0000000S01"},
      {"Code":"ZZA","Exchange":"US","Name":"Example Stock","Type":"Common Stock","Currency":"USD","ISIN":"ZZ0000000S01"},
      {"Code":"ZZQ","Exchange":"US","Name":"Example Other Stock","Type":"Common Stock","Currency":"USD","ISIN":"ZZ0000000S02"},
      {"Code":"ZZL","Exchange":"LSE","Name":"Example Stock","Type":"Common Stock","Currency":"GBX","ISIN":"ZZ0000000S01"},
      {"Code":"ZZM","Exchange":"MX","Name":"Example Stock","Type":"Common Stock","Currency":"MXN","ISIN":"ZZ0000000S01"},
      {"Code":null,"Exchange":"XETRA","Name":"Example Without Code","Type":"Common Stock","Currency":"EUR","ISIN":"ZZ0000000S01"},
      {"Code":"ZZN","Exchange":"US","Name":"Example Without ISIN","Type":"Common Stock","Currency":"USD","ISIN":null}
    ]
    """.utf8)

    func testEODHDListingTakesTheHomeExchangeOfTheCurrency() throws {
        let stock = "ZZ0000000S01"
        func symbol(_ currency: String) throws -> String {
            try EODHDClient.decodeListing(stockSearch, isin: stock, currency: currency).symbol
        }
        XCTAssertEqual(try symbol("USD"), "ZZA.US")
        XCTAssertEqual(try symbol("GBX"), "ZZL.LSE")
        XCTAssertEqual(try symbol("EUR"), "ZZF.F", "XETRA has no code here, and F comes before PA and BR")
        XCTAssertEqual(try symbol("MXN"), "ZZM.MX", "a currency without a preference takes its one listing")
        XCTAssertEqual(try EODHDClient.decodeListing(stockSearch, isin: stock, currency: "USD"),
                       StockListing(code: "ZZA", exchange: "US"))
    }

    func testEODHDListingFollowsTheEuroExchangeOrder() throws {
        let order = ["XETRA", "F", "PA", "AS", "MC", "MI", "BR"]
        for (i, expected) in order.enumerated() {
            let rows = (order[i...] + ["VI"]).reversed().map {
                #"{"Code":"ZZ\#($0)","Exchange":"\#($0)","Currency":"EUR","ISIN":"ZZ0000000S01"}"#
            }
            let json = Data("[\(rows.joined(separator: ","))]".utf8)
            XCTAssertEqual(try EODHDClient.decodeListing(json, isin: "ZZ0000000S01", currency: "EUR").exchange, expected)
        }
    }

    func testEODHDListingTieBreakIsByExchangeThenCode() throws {
        let json = Data("""
        [
          {"Code":"ZZY","Exchange":"VX","Currency":"CHF","ISIN":"ZZ0000000S01"},
          {"Code":"ZZX","Exchange":"SW","Currency":"CHF","ISIN":"ZZ0000000S01"},
          {"Code":"ZZW","Exchange":"SW","Currency":"CHF","ISIN":"ZZ0000000S01"},
          {"Code":"ZZB","Exchange":"US","Currency":"USD","ISIN":"ZZ0000000S01"},
          {"Code":"ZZA","Exchange":"US","Currency":"USD","ISIN":"ZZ0000000S01"}
        ]
        """.utf8)
        XCTAssertEqual(try EODHDClient.decodeListing(json, isin: "ZZ0000000S01", currency: "CHF").symbol, "ZZW.SW")
        XCTAssertEqual(try EODHDClient.decodeListing(json, isin: "ZZ0000000S01", currency: "USD").symbol, "ZZA.US")
    }

    func testEODHDListingTakesThePrimaryListingAfterTheExchangePreference() throws {
        let json = Data("""
        [
          {"Code":"ZZP","Exchange":"PA","Currency":"EUR","ISIN":"ZZ0000000S01","isPrimary":true},
          {"Code":"ZZF","Exchange":"F","Currency":"EUR","ISIN":"ZZ0000000S01","isPrimary":false},
          {"Code":"ZZX","Exchange":"SW","Currency":"CHF","ISIN":"ZZ0000000S01","isPrimary":false},
          {"Code":"ZZY","Exchange":"VX","Currency":"CHF","ISIN":"ZZ0000000S01","isPrimary":true},
          {"Code":"ZZA","Exchange":"US","Currency":"USD","ISIN":"ZZ0000000S01"},
          {"Code":"ZZB","Exchange":"US","Currency":"USD","ISIN":"ZZ0000000S01","isPrimary":true}
        ]
        """.utf8)
        func symbol(_ currency: String) throws -> String {
            try EODHDClient.decodeListing(json, isin: "ZZ0000000S01", currency: currency).symbol
        }
        XCTAssertEqual(try symbol("EUR"), "ZZF.F", "the exchange preference comes first")
        XCTAssertEqual(try symbol("CHF"), "ZZY.VX")
        XCTAssertEqual(try symbol("USD"), "ZZB.US")
    }

    // The fund lookup reads the same rows: a flag it doesn't use mustn't fail it.
    func testEODHDSearchReadsAnIsPrimaryThatIsntABooleanAsNotPrimary() throws {
        let json = Data("""
        [
          {"Code":"0P0000ZZZB","Exchange":"EUFUND","Name":"Example Fund","Currency":"EUR","ISIN":"ZZ0000000A00","isPrimary":"yes"},
          {"Code":"ZZA","Exchange":"US","Currency":"USD","ISIN":"ZZ0000000S01","isPrimary":1},
          {"Code":"ZZB","Exchange":"US","Currency":"USD","ISIN":"ZZ0000000S01","isPrimary":null}
        ]
        """.utf8)
        XCTAssertEqual(try EODHDClient.decodeSearch(json, isin: "ZZ0000000A00"),
                       FundInfo(isin: "ZZ0000000A00", name: "Example Fund", currency: "EUR"))
        XCTAssertEqual(try EODHDClient.decodeListing(json, isin: "ZZ0000000S01", currency: "USD").symbol, "ZZA.US")
    }

    func testEODHDSearchSkipsARowWhoseCodeIsntAString() throws {
        let json = Data("""
        [
          {"Code":1234,"Exchange":"HK","Currency":"HKD","ISIN":"ZZ0000000S01"},
          {"Code":"0P0000ZZZB","Exchange":"EUFUND","Name":"Example Fund","Currency":"EUR","ISIN":"ZZ0000000A00"},
          {"Code":"ZZA","Exchange":"US","Currency":"USD","ISIN":"ZZ0000000S01"}
        ]
        """.utf8)
        XCTAssertEqual(try EODHDClient.decodeSearch(json, isin: "ZZ0000000A00"),
                       FundInfo(isin: "ZZ0000000A00", name: "Example Fund", currency: "EUR"))
        XCTAssertEqual(try EODHDClient.decodeListing(json, isin: "ZZ0000000S01", currency: "USD").symbol, "ZZA.US")
    }

    func testEODHDListingIgnoresTheFundRowAndOtherCurrencies() {
        let fundOnly = Data(#"[{"Code":"0P0000ZZZC","Exchange":"EUFUND","Currency":"EUR","ISIN":"ZZ0000000S01"}]"#.utf8)
        for (body, currency) in [(fundOnly, "EUR"), (stockSearch, "CAD"), (Data("[]".utf8), "USD")] {
            XCTAssertThrowsError(try EODHDClient.decodeListing(body, isin: "ZZ0000000S01", currency: currency)) {
                XCTAssertEqual($0 as? FundPriceError, .notFound)
            }
        }
    }

    func testEODHDListingOfAnUnreadableBodyIsAParseErrorOrTheDailyLimit() {
        XCTAssertThrowsError(try EODHDClient.decodeListing(
            Data("You exceeded your daily API requests limit.".utf8), isin: "ZZ0000000S01", currency: "USD")
        ) { XCTAssertEqual($0 as? FundPriceError, .rateLimited) }
        XCTAssertThrowsError(try EODHDClient.decodeListing(
            Data(#"{"unexpected":true}"#.utf8), isin: "ZZ0000000S01", currency: "USD")
        ) {
            guard case .parse = $0 as? FundPriceError else { return XCTFail("\($0)") }
        }
    }

    func testEODHDLookupListingSearchesTheISIN() async throws {
        var seen: URLRequest?
        StubURLProtocol.handler = { req in
            seen = req
            return (200, self.stockSearch)
        }
        let client = EODHDClient(apiKey: key, session: StubURLProtocol.session())
        let listing = try await client.lookupListing(isin: "ZZ0000000S01", currency: "GBX")
        XCTAssertEqual(listing.symbol, "ZZL.LSE")
        XCTAssertEqual(try XCTUnwrap(seen).url?.path, "/api/search/ZZ0000000S01")

        StubURLProtocol.handler = { _ in (401, Data()) }
        do {
            _ = try await client.lookupListing(isin: "ZZ0000000S01", currency: "GBX")
            XCTFail("expected unauthorized")
        } catch {
            XCTAssertEqual(error as? FundPriceError, .unauthorized)
        }
    }

    func testEODHDClosesRequestAddressesTheSymbolWithTheKeyOnlyInApiToken() async throws {
        var seen: URLRequest?
        StubURLProtocol.handler = { req in
            seen = req
            return (200, Data(#"[{"date":"2026-03-13","close":141.37}]"#.utf8))
        }
        let client = EODHDClient(apiKey: key, session: StubURLProtocol.session())
        _ = try await client.closes(symbol: "ZZA.US", since: day("2025-03-17"), asOf: day("2026-03-16"))
        let req = try XCTUnwrap(seen)
        XCTAssertEqual(req.url?.path, "/api/eod/ZZA.US")
        XCTAssertEqual(query(req), ["api_token": key, "fmt": "json", "from": "2025-03-17", "to": "2026-03-16"])
        XCTAssertEqual(req.url!.absoluteString.components(separatedBy: key).count, 2)
    }

    // The unadjusted close: splits are followed through the units, so an adjusted price would count them twice.
    func testEODHDClosesAreTheUnadjustedCloseExactAndOldestFirst() async throws {
        StubURLProtocol.handler = { _ in
            (200, Data("""
            [
              {"date":"2026-03-04","open":70.12,"high":71.3,"low":69.8,"close":70.6834,"adjusted_close":35.3417,"volume":1200},
              {"date":"2026-03-02","open":140.1,"high":142,"low":139.5,"close":141.37,"adjusted_close":70.685,"volume":900},
              {"date":"2026-03-03","open":null,"high":null,"low":null,"close":null,"adjusted_close":null,"volume":0}
            ]
            """.utf8))
        }
        let client = EODHDClient(apiKey: key, session: StubURLProtocol.session())
        let closes = try await client.closes(symbol: "ZZA.US", since: day("2026-03-01"), asOf: day("2026-03-05"))
        XCTAssertEqual(closes, [
            DailyClose(day: day("2026-03-02"), close: Decimal(string: "141.37")!),
            DailyClose(day: day("2026-03-04"), close: Decimal(string: "70.6834")!),
        ])
        XCTAssertEqual(closes.map(\.close.description), ["141.37", "70.6834"])
    }

    func testEODHDClosesNeverReachPastAYearAndAnEmptyAnswerIsNotFound() async throws {
        var froms: [String] = []
        StubURLProtocol.handler = { req in
            froms.append(self.query(req)["from"] ?? "")
            return (200, Data("[]".utf8))
        }
        let client = EODHDClient(apiKey: key, session: StubURLProtocol.session())
        do {
            _ = try await client.closes(symbol: "ZZA.US", since: day("2024-06-01"), asOf: day("2026-03-16"))
            XCTFail("expected notFound")
        } catch {
            XCTAssertEqual(error as? FundPriceError, .notFound)
        }
        XCTAssertEqual(froms, ["2025-03-16"])
    }

    func testEODHDEuroRatesAreTheForexPairsCloses() async throws {
        var paths: [String] = []
        StubURLProtocol.handler = { req in
            paths.append(req.url?.path ?? "")
            return (200, Data("""
            [{"date":"2026-03-02","open":1.0812,"high":1.0851,"low":1.0799,"close":1.0834,"adjusted_close":1.0834,"volume":0}]
            """.utf8))
        }
        let client = EODHDClient(apiKey: key, session: StubURLProtocol.session())
        let usd = try await client.euroRates(currency: "USD", since: day("2026-03-01"))
        _ = try await client.euroRates(currency: "GBP", since: day("2026-03-01"))
        XCTAssertEqual(paths, ["/api/eod/EURUSD.FOREX", "/api/eod/EURGBP.FOREX"])
        XCTAssertEqual(usd, [DailyClose(day: day("2026-03-02"), close: Decimal(string: "1.0834")!)])
    }

    // MARK: Keychain

    func testEODHDKeyRoundTripsThroughTheKeychain() throws {
        let keychain = MarketKeychain(service: "com.uliseis.odysseyfinance.market.tests.\(UUID())")
        defer { keychain.removeEODHD() }
        do {
            try keychain.storeEODHD(apiKey: key)
        } catch MarketKeyError.keychain(let status) where status == errSecMissingEntitlement {
            throw XCTSkip("synced keychain items need a signed host")
        }
        XCTAssertTrue(keychain.hasEODHD)
        XCTAssertEqual(try keychain.loadEODHD(), key)
        keychain.removeEODHD()
        XCTAssertFalse(keychain.hasEODHD)
        XCTAssertThrowsError(try keychain.loadEODHD()) {
            XCTAssertEqual($0 as? MarketKeyError, .notFound)
        }
    }
}
