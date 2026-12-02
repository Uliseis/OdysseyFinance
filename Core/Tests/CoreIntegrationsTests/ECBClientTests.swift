import XCTest
@testable import CoreIntegrations

final class ECBClientTests: XCTestCase {
    // Public files with no key: nothing about the user goes out, only which file.
    func testRequestsAskForTheECBsOwnFilesWithNothingElse() {
        let client = ECBClient()
        let recent = client.makeRequest(.ninetyDays)
        XCTAssertEqual(recent.url?.absoluteString, "https://www.ecb.europa.eu/stats/eurofxref/eurofxref-hist-90d.xml")
        XCTAssertEqual(client.makeRequest(.all).url?.absoluteString,
                       "https://www.ecb.europa.eu/stats/eurofxref/eurofxref-hist.xml")
        XCTAssertEqual(recent.httpMethod, "GET")
        XCTAssertNil(recent.allHTTPHeaderFields?["Authorization"])
        XCTAssertNil(recent.httpBody)
        XCTAssertEqual(recent.cachePolicy, .reloadIgnoringLocalCacheData)
    }
}
