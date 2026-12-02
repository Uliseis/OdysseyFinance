import XCTest
@testable import CoreLogic

// Anchors can be zero: an investment account that held nothing before its opening date, or a
// broker with everything invested. parseAmount reads "0" as a blank, which turned a saved
// opening of 0 into no opening at all, and with it no cost basis.
final class ParseNonNegativeAmountTests: XCTestCase {
    private func p(_ s: String) -> Decimal? { CoreLogic.Transactions.parseNonNegativeAmount(s) }

    func testZeroIsAFigure() {
        XCTAssertEqual(p("0"), 0)
        XCTAssertEqual(p("0,00"), 0)
        XCTAssertEqual(p("0.00"), 0)
        XCTAssertEqual(p(" 0 € "), 0)
    }

    func testPositiveAmountsUseTheMoneySeparatorRules() {
        XCTAssertEqual(p("250,50"), Decimal(string: "250.5"))
        XCTAssertEqual(p("250.50"), Decimal(string: "250.5"))
        XCTAssertEqual(p("1.234,56"), Decimal(string: "1234.56"))
        XCTAssertEqual(p("1,234.56"), Decimal(string: "1234.56"))
        XCTAssertEqual(p("+12,5"), Decimal(string: "12.5"))
    }

    func testRejectsNegatives() {
        XCTAssertNil(p("-5"))
        XCTAssertNil(p("−0,01"))
        XCTAssertNil(p("- 42,50 €"))
    }

    func testRejectsGarbage() {
        XCTAssertNil(p("abc"))
        XCTAssertNil(p("-"))
        XCTAssertNil(p("--5"))
        XCTAssertNil(p("12,512,5"))
    }

    func testEmptyIsNoFigure() {
        XCTAssertNil(p(""))
        XCTAssertNil(p("   "))
    }
}
