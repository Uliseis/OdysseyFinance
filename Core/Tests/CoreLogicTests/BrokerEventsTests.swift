import XCTest
@testable import CoreLogic

final class BrokerEventsTests: XCTestCase {
    private typealias B = CoreLogic.BrokerEvents
    private let account = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    private let other = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!

    func test_recordId_isStable() {
        XCTAssertEqual(B.recordId(accountId: account, importKey: "test:v1:A1"),
                       B.recordId(accountId: account, importKey: "test:v1:A1"))
    }

    // Saved ids depend on this derivation: changing it would save every event again.
    func test_recordId_isFrozen() {
        XCTAssertEqual(B.recordId(accountId: account, importKey: "test:v1:A1").uuidString,
                       "179169B1-E20D-8EC9-8FB1-92C77D4B7897")
    }

    func test_recordId_differsByAccountAndKey() {
        let ids: Set<UUID> = [
            B.recordId(accountId: account, importKey: "test:v1:A1"),
            B.recordId(accountId: account, importKey: "test:v1:A2"),
            B.recordId(accountId: other, importKey: "test:v1:A1"),
        ]
        XCTAssertEqual(ids.count, 3)
    }

    func test_recordId_isVersion8WithRFC4122Variant() {
        for key in ["test:v1:A1", "test:v1:A2", "", "test:v1:dividend:2030-01-02T10:00:00:ZZZ:1:EUR1.00#1"] {
            let u = B.recordId(accountId: account, importKey: key).uuid
            XCTAssertEqual(u.6 >> 4, 8, key)
            XCTAssertEqual(u.8 >> 6, 0b10, key)
        }
    }
}
