import XCTest
@testable import CoreLogic
@testable import CoreModel

final class Trading212CSVTests: XCTestCase {
    private typealias P = CoreLogic.Trading212CSV
    private typealias S = Trading212Statement

    private func d(_ s: String) -> Decimal { Decimal(string: s)! }

    private func at(_ text: String) -> Date {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.date(from: text)!
    }

    private func parseError(_ text: String) -> P.ParseError? {
        do {
            _ = try P.parse(text)
            return nil
        } catch {
            return error as? P.ParseError
        }
    }

    private func row(_ rows: [P.Row], _ key: String) throws -> P.Row {
        try XCTUnwrap(rows.first { $0.importKey == key }, key)
    }

    // MARK: - Header variants

    func test_everyHeaderVariant_readsTheSameRows() throws {
        let older = try P.parse(S.csv(S.older, S.all))
        let newer = try P.parse(S.csv(S.newer, S.all))
        XCTAssertEqual(older.count, S.all.count)
        XCTAssertEqual(older, newer)

        let cashOnly = try P.parse(S.csv(S.cashOnly, S.cash))
        XCTAssertEqual(cashOnly, try P.parse(S.csv(S.older, S.cash)))
        XCTAssertEqual(cashOnly, try P.parse(S.csv(S.newer, S.cash)))
    }

    func test_anEmptyExport_hasNoRows_andAHeaderWithoutTheCashColumnsIsRefused() {
        XCTAssertEqual(try P.parse(""), [])
        XCTAssertEqual(parseError("Action,Time,ISIN,Ticker\nDeposit,2030-01-02 09:00:00,,"),
                       .missingColumns(["ID", "Total", "Currency (Total)"]))
        XCTAssertEqual(parseError("Date,Amount\n2030-01-02,1"), .missingColumns(["Action", "Time", "ID", "Total", "Currency (Total)"]))
    }

    // MARK: - Row kinds

    func test_tradesMoveTheirTotal_inTheWalletItWasPaidFrom() throws {
        let rows = try P.parse(S.csv(S.newer, S.all))
        let buy = try row(rows, "t212:v1:EOF0000000001")
        XCTAssertEqual(buy.kind, .buy)
        XCTAssertEqual(buy.action, "Market buy")
        XCTAssertEqual(buy.line, 3)
        XCTAssertEqual(buy.occurredAt, at("2030-01-03 14:30:15"))
        XCTAssertEqual(buy.ticker, "ZZA")
        XCTAssertEqual(buy.isin, S.isinA)
        XCTAssertEqual(buy.name, "Example A Corp")
        XCTAssertEqual(buy.units, d("2.5"))
        XCTAssertEqual(buy.amount, -100)
        XCTAssertEqual(buy.currency, "EUR")

        let usd = try row(rows, "t212:v1:EOF0000000002")
        XCTAssertEqual(usd.kind, .buy)
        XCTAssertEqual(usd.amount, -100)
        XCTAssertEqual(usd.currency, "USD")

        let sell = try row(rows, "t212:v1:EOF0000000005")
        XCTAssertEqual(sell.kind, .sell)
        XCTAssertEqual(sell.units, 10)
        XCTAssertEqual(sell.amount, 50)
    }

    func test_tenDecimalUnits_areReadExactly() throws {
        var buy = S.buyEur
        buy["No. of shares"] = "0.1234567891"
        let rows = try P.parse(S.csv(S.older, [buy]))
        XCTAssertEqual(rows.first?.units, d("0.1234567891"))
    }

    func test_aConversion_takesFromOneWalletAndPutsToPlusFeeInTheOther() throws {
        let rows = try P.parse(S.csv(S.older, S.all))
        let toUsd = try row(rows, "t212:v1:AB12CD3")
        XCTAssertEqual(toUsd.kind, .conversion)
        XCTAssertEqual(toUsd.amount, -200)
        XCTAssertEqual(toUsd.currency, "EUR")
        XCTAssertEqual(toUsd.counterAmount, d("215.68"))
        XCTAssertEqual(toUsd.counterCurrency, "USD")
        XCTAssertEqual(toUsd.fee, d("-0.32"))
        XCTAssertEqual(toUsd.feeCurrency, "USD")

        let toEur = try row(rows, "t212:v1:EF45GH6")
        XCTAssertEqual(toEur.amount, d("-115.73"))
        XCTAssertEqual(toEur.currency, "USD")
        XCTAssertEqual(toEur.counterAmount, d("105.94"))
        XCTAssertEqual(toEur.counterCurrency, "EUR")
    }

    func test_aConversionFeeInTheSourceCurrency_isRefused() {
        var odd = S.toUsd
        odd["Currency (Currency conversion fee)"] = "EUR"
        XCTAssertEqual(parseError(S.csv(S.older, [odd])),
                       .inconsistent(line: 2, "the conversion fee is in EUR, not in USD, the currency received"))
    }

    func test_anADRFee_isTheAccountCurrencyColumn_withNoISINAndANameAsTicker() throws {
        for header in [S.older, S.newer] {
            let rows = try P.parse(S.csv(header, S.all))
            let fee = try XCTUnwrap(rows.first { $0.kind == .fee })
            XCTAssertEqual(fee.action, "ADR Fee")
            XCTAssertEqual(fee.amount, d("-0.02"))
            XCTAssertEqual(fee.currency, "EUR")
            XCTAssertNil(fee.isin)
            XCTAssertEqual(fee.ticker, "Example B Holdings")
            XCTAssertEqual(fee.units, 1)
        }
        // Older files leave Currency (Total) empty on these rows.
        var blank = S.adrFee
        blank["Currency (Total)"] = ""
        XCTAssertEqual(try P.parse(S.csv(S.older, [blank])).first?.amount, d("-0.02"))
        // A file without an account-currency column can only charge a fee already in euros.
        XCTAssertEqual(parseError(S.csv(S.older.filter { $0 != "Total (CCY)" }, [S.adrFee])),
                       .missingColumn(line: 2, action: "ADR Fee", column: "Total (Account CCY)"))
        var euros = S.adrFee
        euros["Currency (Total)"] = "EUR"
        XCTAssertEqual(try P.parse(S.csv(S.older.filter { $0 != "Total (CCY)" }, [euros])).first?.amount, d("-0.03"))
        // A fee is a charge however it is printed.
        var positive = S.adrFee
        positive["accountTotal"] = "0.02"
        XCTAssertEqual(try P.parse(S.csv(S.newer, [positive])).first?.amount, d("-0.02"))
        euros["Total"] = "0.03"
        XCTAssertEqual(try P.parse(S.csv(S.older.filter { $0 != "Total (CCY)" }, [euros])).first?.amount, d("-0.03"))
    }

    func test_splitLegs_moveNoCash_andIgnoreTheirTotalAndResult() throws {
        let rows = try P.parse(S.csv(S.newer, S.all))
        let close = try row(rows, "t212:v1:EOF0000000003")
        let open = try row(rows, "t212:v1:EOF0000000004")
        XCTAssertEqual(close.kind, .splitClose)
        XCTAssertEqual(open.kind, .splitOpen)
        XCTAssertEqual(close.units, d("2.5"))
        XCTAssertEqual(open.units, 25)
        XCTAssertEqual(close.amount, 0)
        XCTAssertEqual(open.amount, 0)
        XCTAssertEqual(close.occurredAt, open.occurredAt)
        XCTAssertEqual(close.ticker, open.ticker)
    }

    // No cash moves, so a leg priced in dollars needs no rate: every leg is saved in euros.
    func test_splitLegs_areInEuros_whateverCurrencyTheyName() throws {
        var close = S.splitClose
        close["Currency (Total)"] = "USD"
        XCTAssertEqual(try P.parse(S.csv(S.newer, [close])).first?.currency, "EUR")
    }

    // The kind says which way units go; they are stored positive however a file prints them.
    func test_unitsArePositive_forSalesAndSplitLegs() throws {
        var sell = S.sellEur, close = S.splitClose
        sell["No. of shares"] = "-10.0000000000"
        close["No. of shares"] = "-2.5000000000"
        let rows = try P.parse(S.csv(S.newer, [close, sell]))
        XCTAssertEqual(rows.map(\.units), [d("2.5"), 10])
        XCTAssertEqual(rows.last?.amount, 50)
    }

    func test_dividendsAreNet_withTheWithholdingKept_andAnySubtypeIsADividend() throws {
        let rows = try P.parse(S.csv(S.older, S.all))
        let dividend = try XCTUnwrap(rows.first { $0.kind == .dividend })
        XCTAssertEqual(dividend.action, "Dividend (Dividend)")
        XCTAssertEqual(dividend.amount, d("0.85"))
        XCTAssertEqual(dividend.currency, "EUR")
        XCTAssertEqual(dividend.units, d("2.5"))
        XCTAssertEqual(dividend.withholdingTax, d("0.15"))
        XCTAssertEqual(dividend.withholdingCurrency, "USD")

        var ordinary = S.dividend
        ordinary["Action"] = "Dividend (Ordinary)"
        XCTAssertEqual(try P.parse(S.csv(S.older, [ordinary])).first?.kind, .dividend)
    }

    func test_cashRows_areSignedByWhatTheyDo() throws {
        let rows = try P.parse(S.csv(S.cashOnly, S.cash))
        XCTAssertEqual(rows.map(\.kind), [.deposit, .interest, .withdrawal])
        XCTAssertEqual(rows.map(\.amount), [1000, d("0.05"), -50])
        XCTAssertEqual(rows.map(\.currency), ["EUR", "USD", "EUR"])
        XCTAssertEqual(rows[1].occurredAt, at("2030-01-05 03:00:00"))
        XCTAssertNil(rows[0].ticker)
        XCTAssertNil(rows[0].units)
    }

    // MARK: - Refusals

    func test_anUnknownAction_isRefusedByName() {
        var odd = S.deposit
        odd["Action"] = "Stock distribution"
        XCTAssertEqual(parseError(S.csv(S.newer, [S.deposit, odd])), .unknownAction(line: 3, "Stock distribution"))
    }

    func test_aReturnOfCapital_isRefused() {
        var odd = S.dividend
        odd["Action"] = "Dividend (Return of capital)"
        XCTAssertEqual(parseError(S.csv(S.older, [odd])), .unsupportedAction(line: 2, "Dividend (Return of capital)"))
    }

    func test_aRowWhoseColumnsTheFileLacks_namesTheColumn() {
        XCTAssertEqual(parseError(S.csv(S.cashOnly, [S.deposit, S.toUsd])),
                       .missingColumn(line: 3, action: "Currency conversion", column: "Currency conversion from amount"))
        XCTAssertEqual(parseError(S.csv(S.cashOnly, [S.buyEur])),
                       .missingColumn(line: 2, action: "Market buy", column: "Ticker"))
        var noUnits = S.buyEur
        noUnits["No. of shares"] = ""
        XCTAssertEqual(parseError(S.csv(S.older, [noUnits])), .missingValue(line: 2, column: "No. of shares"))
    }

    func test_badNumbersAndTimes_areRefusedWithTheirLine() {
        var grouped = S.deposit
        grouped["Total"] = "1,000.00"
        XCTAssertEqual(parseError(S.csv(S.cashOnly, [S.deposit, grouped])),
                       .invalidNumber(line: 3, column: "Total", "1,000.00"))
        var units = S.buyEur
        units["No. of shares"] = "2.5x"
        XCTAssertEqual(parseError(S.csv(S.older, [units])), .invalidNumber(line: 2, column: "No. of shares", "2.5x"))
        var time = S.deposit
        time["time"] = "02/01/2030 09:00"
        XCTAssertEqual(parseError(S.csv(S.older, [time])), .invalidTime(line: 2, "02/01/2030 09:00"))
    }

    func test_anIdTwiceInOneFile_isRefused() {
        XCTAssertEqual(parseError(S.csv(S.newer, [S.buyEur, S.buyEur])), .duplicateId(line: 3, "EOF0000000001"))
    }

    // MARK: - Import keys

    func test_rowsWithAnIdAreKeyedByIt_andRowsWithoutByTheirContent() throws {
        let rows = try P.parse(S.csv(S.older, S.all))
        XCTAssertEqual(rows.first { $0.kind == .deposit }?.importKey, "t212:v1:00000000-aaaa-4000-8000-000000000001")
        XCTAssertEqual(rows.first { $0.kind == .dividend }?.importKey, "t212:v1:dividend:2030-01-20T10:00:00:ZZA:2.5:EUR0.85#1")
        XCTAssertEqual(rows.first { $0.kind == .fee }?.importKey,
                       "t212:v1:fee:2030-01-21T12:00:00:Example B Holdings:1:EUR-0.02#1")
    }

    func test_identicalRowsWithoutAnId_areNumberedInFileOrder_andTheSameRowInTwoFilesHasOneKey() throws {
        let one = try P.parse(S.csv(S.older, [S.dividend, S.adrFee, S.dividend]))
        XCTAssertEqual(one.map(\.importKey), [
            "t212:v1:dividend:2030-01-20T10:00:00:ZZA:2.5:EUR0.85#1",
            "t212:v1:fee:2030-01-21T12:00:00:Example B Holdings:1:EUR-0.02#1",
            "t212:v1:dividend:2030-01-20T10:00:00:ZZA:2.5:EUR0.85#2",
        ])
        let other = try P.parse(S.csv(S.newer, [S.deposit, S.dividend]))
        XCTAssertEqual(other.last?.importKey, one.first?.importKey)
    }
}
