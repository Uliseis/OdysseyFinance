import XCTest
@testable import CoreIntegrations

final class AppIconClientTests: XCTestCase {
    func testLookupAsksForEveryAppAtOnce() {
        XCTAssertEqual(
            AppIconClient().makeRequest(appIds: [20, 10]).url?.absoluteString,
            "https://itunes.apple.com/lookup?id=10,20&country=es")
    }

    func testDecodeKeepsOnlyAppsWithASecureIcon() throws {
        let json = Data(#"""
        {"resultCount":4,"results":[
          {"trackId":10,"trackName":"One","artworkUrl512":"https://example.com/a.jpg"},
          {"trackId":20,"artworkUrl512":"http://example.com/b.jpg"},
          {"trackId":30},
          {"artistId":40}]}
        """#.utf8)
        XCTAssertEqual(try AppIconClient.decodeIconURLs(json), [10: URL(string: "https://example.com/a.jpg")!])
    }
}
