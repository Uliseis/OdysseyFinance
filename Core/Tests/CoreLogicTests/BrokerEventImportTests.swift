import XCTest
import SwiftData
@testable import CoreLogic
@testable import CoreModel

// Importing Trading 212 statements as broker events. Synthetic statements only (Trading212Statement).
@MainActor
final class BrokerEventImportTests: XCTestCase {
    private typealias B = CoreLogic.BrokerEvents
    private typealias S = Trading212Statement
    private let now = Date(timeIntervalSince1970: 1_900_000_000)

    private func d(_ s: String) -> Decimal { Decimal(string: s)! }

    // What the full statement needs: the days of its USD-wallet rows.
    private let rates = [B.DayRate(day: "2030-01-04", currency: "USD", rate: Decimal(string: "1.08")!),
                         B.DayRate(day: "2030-01-05", currency: "USD", rate: 2),
                         B.DayRate(day: "2030-02-11", currency: "USD", rate: Decimal(string: "1.0907")!)]

    private func makeAccount(_ ctx: ModelContext, source: String? = "t212", kind: AccountGroupKind = .investment) throws -> Account {
        let group = AccountGroup(name: "Invest", kind: kind)
        ctx.insert(group)
        let account = Account(group: group, externalId: "t212", type: .broker, institution: "Broker", name: "Stocks",
                              currency: "EUR", liveValueSource: source)
        ctx.insert(account)
        try ctx.save()
        return account
    }

    private func events(_ ctx: ModelContext) throws -> [BrokerEvent] {
        try ctx.fetch(FetchDescriptor<BrokerEvent>()).sorted { ($0.occurredAt, $0.importKey) < ($1.occurredAt, $1.importKey) }
    }

    private func event(_ ctx: ModelContext, _ key: String) throws -> BrokerEvent {
        try XCTUnwrap(try events(ctx).first { $0.importKey == key }, key)
    }

    private func importError(_ body: () throws -> Void) -> B.ImportError? {
        do {
            try body()
            return nil
        } catch {
            return error as? B.ImportError
        }
    }

    private func count(_ s: B.ImportSummary, _ kind: BrokerEventKind) -> (new: Int, saved: Int)? {
        s.counts.first { $0.kind == kind }.map { ($0.new, $0.alreadySaved) }
    }

    // MARK: - Saving

    func test_everyRowBecomesAnEvent_withItsDerivedIdAndEuroAmount() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        let summary = try B.importStatements(csvs: [S.csv(S.newer, S.all)], ecbRates: rates, into: account, in: ctx, now: now)

        let saved = try events(ctx)
        XCTAssertEqual(saved.count, S.all.count)
        XCTAssertEqual(Set(summary.inserted), Set(saved.map(\.id)))
        XCTAssertEqual(summary.rows, S.all.count)
        XCTAssertTrue(saved.allSatisfy { $0.id == B.recordId(accountId: account.id, importKey: $0.importKey) })
        XCTAssertTrue(saved.allSatisfy { $0.account?.id == account.id && $0.source == "statement" && $0.createdAt == now })

        let buy = try event(ctx, "t212:v1:EOF0000000001")
        XCTAssertEqual(buy.kind, "buy")
        XCTAssertEqual(buy.instrumentKey, "ZZA")
        XCTAssertEqual(buy.isin, S.isinA)
        XCTAssertEqual(buy.units, d("2.5"))
        XCTAssertEqual(buy.amount, -100)
        XCTAssertEqual(buy.amountEur, -100)
        XCTAssertNil(buy.fxRateUsed)

        // USD-wallet rows: cents of amount ÷ that day's ECB rate, rounded half up, with the rate kept.
        let usdBuy = try event(ctx, "t212:v1:EOF0000000002")
        XCTAssertEqual(usdBuy.currency, "USD")
        XCTAssertEqual(usdBuy.amountEur, d("-92.59"))
        XCTAssertEqual(usdBuy.fxRateUsed, d("1.08"))
        let interest = try XCTUnwrap(saved.first { $0.kind == "interest" })
        XCTAssertEqual(interest.amountEur, d("0.03"), "0.025 rounds half up")
        XCTAssertEqual(interest.fxRateUsed, 2)

        // A conversion is one event holding both legs; paid in euros it keeps them at face value.
        let toUsd = try event(ctx, "t212:v1:AB12CD3")
        XCTAssertEqual(toUsd.amountEur, -200)
        XCTAssertEqual(toUsd.fxRateUsed, d("1.08"))
        XCTAssertEqual(toUsd.counterAmount, d("215.68"))
        XCTAssertEqual(toUsd.counterCurrency, "USD")
        XCTAssertEqual(toUsd.fee, d("-0.32"))
        let toEur = try event(ctx, "t212:v1:EF45GH6")
        XCTAssertEqual(toEur.amountEur, d("-106.11"))
        XCTAssertEqual(toEur.fxRateUsed, d("1.0907"))

        let dividend = try XCTUnwrap(saved.first { $0.kind == "dividend" })
        XCTAssertEqual(dividend.amountEur, d("0.85"))
        XCTAssertEqual(dividend.withholdingTax, d("0.15"))
        XCTAssertEqual(dividend.withholdingCurrency, "USD")
        XCTAssertEqual(dividend.instrumentKey, "ZZA")
        // A fee's ticker can be a company name: kept as reported, keyed to the instrument of that name.
        let fee = try XCTUnwrap(saved.first { $0.kind == "fee" })
        XCTAssertEqual(fee.ticker, "Example B Holdings")
        XCTAssertEqual(fee.instrumentKey, "ZZB")
        XCTAssertEqual(fee.currency, "EUR")
        XCTAssertEqual(fee.amountEur, d("-0.02"))
        XCTAssertNil(fee.fxRateUsed)
        let split = try event(ctx, "t212:v1:EOF0000000004")
        XCTAssertEqual(split.kind, "splitOpen")
        XCTAssertEqual(split.instrumentKey, "ZZA")
        XCTAssertEqual(split.units, 25)
        XCTAssertEqual(split.currency, "EUR")
        XCTAssertEqual(try event(ctx, "t212:v1:EOF0000000005").units, 10)
        // Every event in a foreign wallet carries its EUR amount and rate; euro ones their amount.
        XCTAssertTrue(saved.filter { $0.currency != "EUR" }.allSatisfy { $0.amountEur != nil && $0.fxRateUsed != nil })
        XCTAssertTrue(saved.filter { $0.currency == "EUR" }.allSatisfy { $0.amountEur == $0.amount })
        XCTAssertEqual(split.amount, 0)
        XCTAssertEqual(split.amountEur, 0)
    }

    func test_theSummaryCountsEachKind_andChecksUnitsWalletsAndSplits() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        let s = try B.importStatements(csvs: [S.csv(S.older, S.all)], ecbRates: rates, into: account, in: ctx, now: now)

        XCTAssertEqual(count(s, .buy)?.new, 2)
        XCTAssertEqual(count(s, .conversion)?.new, 2)
        XCTAssertEqual(count(s, .splitClose)?.new, 1)
        XCTAssertEqual(count(s, .sell)?.new, 1)
        XCTAssertEqual(s.units, [.init(key: "ZZA", before: 0, after: 15), .init(key: "ZZB", before: 0, after: 1)])
        XCTAssertEqual(s.wallets.map(\.currency), ["EUR", "USD"])
        XCTAssertEqual(s.wallets.first?.balance, d("806.77"))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(s.wallets.first?.lowest), 0)
        XCTAssertEqual(s.wallets.last?.balance, 0)
        XCTAssertEqual(s.wallets.last?.lowest, 0)
        XCTAssertTrue(s.negativeUnits.isEmpty)
        XCTAssertTrue(s.splitMismatches.isEmpty)
        XCTAssertTrue(s.isinsByTicker.isEmpty)
        XCTAssertEqual(s.netPaidInEur, 950)
        XCTAssertEqual(s.unkeyedFees, 0)
        XCTAssertEqual(s.unkeyedFeeNames, [])
        XCTAssertEqual(s.ratesUsed.map(\.day), ["2030-01-04", "2030-01-05", "2030-02-11"])
    }

    func test_theChecksNameWhatDoesNotAddUp() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        // No deposit, a sale before any buy, a split closing more than is held, and a later ISIN for ZZA.
        var laterIsin = S.buyEur
        laterIsin["ID"] = "EOF0000000099"
        laterIsin["time"] = "2030-03-01 10:00:00"
        laterIsin["ISIN"] = "ZZ00000000C3"
        var close = S.splitClose
        close["No. of shares"] = "3.0000000000"
        var sellB = S.sellEur
        sellB["Ticker"] = "ZZB"
        sellB["ISIN"] = S.isinB
        sellB["ID"] = "EOF0000000098"
        sellB["time"] = "2030-01-02 10:00:00"
        let s = try B.importStatements(
            csvs: [S.csv(S.older, [sellB, S.buyEur, close, S.splitOpen, laterIsin, S.toUsd, S.buyUsd, S.buyUsd.merging(
                ["ID": "EOF0000000097", "time": "2030-01-06 10:00:00", "Total": "200.00"]) { $1 }])],
            ecbRates: rates + [.init(day: "2030-01-06", currency: "USD", rate: d("1.08"))], into: account, in: ctx, now: now)
        XCTAssertEqual(s.negativeUnits, ["ZZB"])
        XCTAssertEqual(s.splitMismatches, ["ZZA"])
        XCTAssertEqual(s.isinsByTicker, ["ZZA": [S.isinA, "ZZ00000000C3"]])
        let eur = try XCTUnwrap(s.wallets.first { $0.currency == "EUR" })
        XCTAssertLessThan(eur.lowest, 0)
        let usd = try XCTUnwrap(s.wallets.first { $0.currency == "USD" })
        XCTAssertEqual(usd.lowest, d("115.68") - 200)
        XCTAssertEqual(usd.lowestAt, CoreLogic.Trading212CSV.parseTime("2030-01-06 10:00:00"))
    }

    // Newer files print the ticker and ISIN on an ADR fee; older ones only the company name.
    func test_anADRFee_isKeyedByItsTicker_elseItsISIN_elseItsInstrumentsName_elseAsPrinted() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        func fee(_ id: String, ticker: String, isin: String = "") -> Trading212Statement.Row {
            S.adrFee.merging(["time": "2030-01-2\(id) 12:00:00", "Ticker": ticker, "ISIN": isin]) { $1 }
        }
        var renamed = S.buyEur
        renamed["ID"] = "EOF0000000077"
        renamed["Ticker"] = "ZZC"
        renamed["ISIN"] = "ZZ00000000C3"
        renamed["Name"] = "Example B Holdings"
        // ZZB is the only instrument named Example B Holdings until ZZC takes the name too.
        try B.importStatements(csvs: [S.csv(S.newer, [S.buyUsd, fee("1", ticker: "Example B Holdings")])],
                               ecbRates: rates, into: account, in: ctx, now: now)
        let s = try B.importStatements(
            csvs: [S.csv(S.newer, [fee("2", ticker: "ZZB", isin: S.isinB), fee("3", ticker: "Other name", isin: S.isinB),
                                   fee("4", ticker: "Example B Holdings"), renamed, fee("5", ticker: "Example B Holdings"),
                                   fee("6", ticker: "Unknown Co")])],
            ecbRates: rates, into: account, in: ctx, now: now)
        let keys = try events(ctx).filter { $0.kind == "fee" }.map { $0.instrumentKey ?? "nil" }
        XCTAssertEqual(keys, ["ZZB", "ZZB", "ZZB", "Example B Holdings", "Example B Holdings", "Unknown Co"],
                       "a name two instruments share, or none has, keys the fee by the name as printed")
        // Those can't be told apart from the instruments' own fees, so the summary names them.
        XCTAssertEqual(s.unkeyedFees, 3)
        XCTAssertEqual(s.unkeyedFeeNames, ["Example B Holdings", "Unknown Co"])
    }

    // MARK: - Idempotency

    func test_importingTheSameStatementAgain_addsNothing() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        let csv = S.csv(S.newer, S.all)
        try B.importStatements(csvs: [csv], ecbRates: rates, into: account, in: ctx, now: now)
        let again = try B.importStatements(csvs: [csv], ecbRates: [], into: account, in: ctx, now: now)
        XCTAssertEqual(again.inserted, [])
        XCTAssertEqual(again.counts.map(\.new).reduce(0, +), 0)
        XCTAssertEqual(again.counts.map(\.alreadySaved).reduce(0, +), S.all.count)
        XCTAssertEqual(try events(ctx).count, S.all.count)
        XCTAssertEqual(again.units.map(\.after), again.units.map(\.before))
    }

    func test_overlappingFiles_countTheSharedRowOnce() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        var interest = S.interestUsd
        interest["Currency (Total)"] = "EUR"
        // The cash-only year has the deposit; both have the same interest row (same ID).
        let a = S.csv(S.cashOnly, [S.deposit, interest])
        let b = S.csv(S.older, [interest, S.buyEur, S.dividend])
        let s = try B.importStatements(csvs: [a, b], ecbRates: [], into: account, in: ctx, now: now)
        XCTAssertEqual(s.inserted.count, 4)
        XCTAssertEqual(count(s, .interest)?.new, 1)
        XCTAssertEqual(count(s, .deposit)?.new, 1)
        XCTAssertEqual(try events(ctx).count, 4)

        let later = try B.importStatements(csvs: [b], ecbRates: [], into: account, in: ctx, now: now)
        XCTAssertEqual(later.inserted, [])
        XCTAssertEqual(count(later, .dividend)?.saved, 1)
    }

    // A row without an ID is keyed by its content, ticker included: an export after the ticker
    // or name changed would save the same dividend or fee again under a new key.
    func test_aRowWithoutAnIdUnderANewTicker_isRefused_whetherSavedOrInAnotherStatement() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        var renamed = S.dividend
        renamed["Ticker"] = "ZZA2"
        renamed["Name"] = "Example A Renamed"
        let oldKey = "t212:v1:dividend:2030-01-20T10:00:00:ZZA:2.5:EUR0.85#1"
        let newKey = "t212:v1:dividend:2030-01-20T10:00:00:ZZA2:2.5:EUR0.85#1"

        let together = importError {
            try B.importStatements(csvs: [S.csv(S.older, [S.dividend]), S.csv(S.newer, [renamed])],
                                   ecbRates: [], into: account, in: ctx, now: now)
        }
        XCTAssertEqual(together, .rekeyedRows(["\(newKey) is \(oldKey)"]))
        XCTAssertTrue(try events(ctx).isEmpty)

        try B.importStatements(csvs: [S.csv(S.older, [S.dividend])], ecbRates: [], into: account, in: ctx, now: now)
        let later = importError {
            try B.importStatements(csvs: [S.csv(S.newer, [renamed, S.sellEur])], ecbRates: [], into: account, in: ctx, now: now)
        }
        XCTAssertEqual(later, .rekeyedRows(["\(newKey) is \(oldKey)"]))
        XCTAssertEqual(try events(ctx).map(\.importKey), [oldKey])
    }

    // Rows alike but for their ticker in one statement are different rows, and an identical row
    // a later export adds is new.
    func test_rowsAlikeButForTheirTickerInOneStatement_andAnAddedIdenticalRow_areSaved() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        var other = S.dividend
        other["Ticker"] = "ZZB"
        try B.importStatements(csvs: [S.csv(S.older, [S.dividend, other])], ecbRates: [], into: account, in: ctx, now: now)
        let s = try B.importStatements(csvs: [S.csv(S.newer, [S.dividend, other, S.dividend])],
                                       ecbRates: [], into: account, in: ctx, now: now)
        XCTAssertEqual(s.inserted.count, 1)
        XCTAssertEqual(try events(ctx).count, 3)
    }

    // The old statement is saved and passed again beside the export that renamed the row (every
    // statement, as the tool asks): the old key is matched by key, and the new one must still be
    // seen as the same row, whichever file comes first.
    func test_aRenamedRow_isRefused_whenTheStatementThatSavedItIsPassedAgainBesideTheNewOne() throws {
        for oldFirst in [true, false] {
            let ctx = try TransferTestSupport.makeContext()
            let account = try makeAccount(ctx)
            var renamed = S.dividend
            renamed["Ticker"] = "ZZA2"
            let old = S.csv(S.older, [S.dividend]), new = S.csv(S.newer, [renamed, S.sellEur])
            try B.importStatements(csvs: [old], ecbRates: [], into: account, in: ctx, now: now)
            let error = importError {
                try B.importStatements(csvs: oldFirst ? [old, new] : [new, old], ecbRates: [], into: account, in: ctx, now: now)
            }
            XCTAssertEqual(error, .rekeyedRows([
                "t212:v1:dividend:2030-01-20T10:00:00:ZZA2:2.5:EUR0.85#1 is t212:v1:dividend:2030-01-20T10:00:00:ZZA:2.5:EUR0.85#1",
            ]), "old first: \(oldFirst)")
            XCTAssertEqual(try events(ctx).filter { $0.kind == "dividend" }.count, 1)
        }
    }

    // A later export that restates a row without an ID changes its key too.
    func test_aRestatedRowWithoutAnId_isRefused() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        var restated = S.dividend
        restated["Total"] = "0.86"
        let old = S.csv(S.older, [S.dividend]), new = S.csv(S.newer, [restated])
        try B.importStatements(csvs: [old], ecbRates: [], into: account, in: ctx, now: now)
        for csvs in [[new], [old, new]] {
            let error = importError { try B.importStatements(csvs: csvs, ecbRates: [], into: account, in: ctx, now: now) }
            XCTAssertEqual(error, .rekeyedRows([
                "t212:v1:dividend:2030-01-20T10:00:00:ZZA:2.5:EUR0.86#1 is t212:v1:dividend:2030-01-20T10:00:00:ZZA:2.5:EUR0.85#1",
            ]))
        }
        XCTAssertEqual(try events(ctx).count, 1)
    }

    // Rows paid in the same second for different instruments and amounts, in one statement, are
    // different rows; so is the same statement passed again beside an identical later export.
    func test_differentRowsInTheSameSecond_inOneStatementOrIdenticalExports_areSaved() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        var other = S.dividend
        other["Ticker"] = "ZZB"
        other["Total"] = "1.70"
        other["No. of shares"] = "5.0000000000"
        let first = S.csv(S.older, [S.dividend, other])
        XCTAssertEqual(try B.importStatements(csvs: [first], ecbRates: [], into: account, in: ctx, now: now).inserted.count, 2)
        let again = try B.importStatements(csvs: [first, S.csv(S.newer, [S.dividend, other, S.sellEur])],
                                           ecbRates: [], into: account, in: ctx, now: now)
        XCTAssertEqual(again.inserted.count, 1)
        XCTAssertEqual(try events(ctx).count, 3)
    }

    // The id is derived from the key, so inserting it again would silently overwrite: an event
    // deleted since comes back once, with the same id.
    func test_aDeletedEvent_comesBackOnceWithTheSameId() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        let csv = S.csv(S.newer, S.all)
        try B.importStatements(csvs: [csv], ecbRates: rates, into: account, in: ctx, now: now)
        let gone = try event(ctx, "t212:v1:EOF0000000002")
        let id = gone.id
        ctx.delete(gone)
        try ctx.save()

        let again = try B.importStatements(csvs: [csv], ecbRates: rates, into: account, in: ctx, now: now)
        XCTAssertEqual(again.inserted, [id])
        XCTAssertEqual(try events(ctx).filter { $0.importKey == "t212:v1:EOF0000000002" }.map(\.id), [id])
        XCTAssertEqual(try events(ctx).count, S.all.count)
    }

    // MARK: - Refusals

    func test_aUSDRowWithoutARate_isRefusedNamingTheDays_andNothingIsWritten() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        let error = importError {
            try B.importStatements(csvs: [S.csv(S.newer, S.all)], ecbRates: [rates[0]], into: account, in: ctx, now: now)
        }
        XCTAssertEqual(error, .missingRates(["2030-01-05 USD", "2030-02-11 USD"]))
        XCTAssertTrue(try events(ctx).isEmpty)
    }

    // A rate published more than a week before its day is no rate for it (a stale ECB file, say):
    // saved, it would value the row for good.
    func test_aRatePublishedMoreThanAWeekBeforeItsDay_countsAsMissing() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        var stale = rates
        stale[2] = .init(day: "2030-02-11", currency: "USD", rate: d("1.0907"), published: "2030-02-03")
        let error = importError {
            try B.importStatements(csvs: [S.csv(S.newer, S.all)], ecbRates: stale, into: account, in: ctx, now: now)
        }
        XCTAssertEqual(error, .missingRates(["2030-02-11 USD"]))

        stale[2] = .init(day: "2030-02-11", currency: "USD", rate: d("1.0907"), published: "2030-02-04")
        let s = try B.importStatements(csvs: [S.csv(S.newer, S.all)], ecbRates: stale, into: account, in: ctx, now: now)
        XCTAssertEqual(s.ratesUsed.map { $0.published ?? $0.day }, ["2030-01-04", "2030-01-05", "2030-02-04"])
    }

    func test_aRowThatDiffersFromTheSavedOne_isRefused() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        try B.importStatements(csvs: [S.csv(S.newer, [S.deposit, S.buyEur])], ecbRates: [], into: account, in: ctx, now: now)
        var restated = S.buyEur
        restated["Total"] = "101.00"
        let error = importError {
            try B.importStatements(csvs: [S.csv(S.newer, [restated, S.sellEur])], ecbRates: [], into: account, in: ctx, now: now)
        }
        XCTAssertEqual(error, .changedRows(["t212:v1:EOF0000000001"]))
        XCTAssertEqual(try events(ctx).count, 2)
        XCTAssertEqual(try event(ctx, "t212:v1:EOF0000000001").amount, -100)
    }

    // An event with the derived id, saved without its account (synced before it, say), counts as saved.
    func test_anEventFoundByItsIdOutsideTheAccount_isNeverOverwritten() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        let key = "t212:v1:EOF0000000001"
        ctx.insert(BrokerEvent(id: B.recordId(accountId: account.id, importKey: key), kind: "buy", occurredAt: now,
                               ticker: "ZZA", units: d("2.5"), amount: -99, currency: "EUR", source: "statement", importKey: key))
        try ctx.save()
        let error = importError {
            try B.importStatements(csvs: [S.csv(S.newer, [S.buyEur])], ecbRates: [], into: account, in: ctx, now: now)
        }
        XCTAssertEqual(error, .changedRows([key]))
        XCTAssertEqual(try events(ctx).map(\.amount), [-99])
    }

    func test_filesThatDisagreeOnARow_areRefused() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        var restated = S.deposit
        restated["Total"] = "999.00"
        let error = importError {
            try B.importStatements(csvs: [S.csv(S.cashOnly, [S.deposit]), S.csv(S.older, [restated])],
                                   ecbRates: [], into: account, in: ctx, now: now)
        }
        XCTAssertEqual(error, .conflictingRows(["t212:v1:00000000-aaaa-4000-8000-000000000001"]))
        XCTAssertTrue(try events(ctx).isEmpty)
    }

    func test_anUnreadableFile_isNamedByItsPlace() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        var odd = S.deposit
        odd["Action"] = "Spin-off"
        let error = importError {
            try B.importStatements(csvs: [S.csv(S.cashOnly, [S.deposit]), S.csv(S.older, [odd])],
                                   ecbRates: [], into: account, in: ctx, now: now)
        }
        XCTAssertEqual(error, .unreadable(file: 2, .unknownAction(line: 2, "Spin-off")))
    }

    func test_aConversionBetweenTwoForeignCurrencies_isRefused() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        var odd = S.toUsd
        odd["Currency (Currency conversion from amount)"] = "GBP"
        let error = importError {
            try B.importStatements(csvs: [S.csv(S.older, [odd])], ecbRates: [], into: account, in: ctx, now: now)
        }
        XCTAssertEqual(error, .unsupportedConversions(["t212:v1:AB12CD3"]))
    }

    func test_onlyALiveTrading212InvestmentAccountWithoutFundTrades_takesStatements() throws {
        let csv = S.csv(S.cashOnly, [S.deposit])
        func refusal(_ setUp: (ModelContext) throws -> Account) throws -> B.ImportError? {
            let ctx = try TransferTestSupport.makeContext()
            let account = try setUp(ctx)
            let error = importError { try B.importStatements(csvs: [csv], ecbRates: [], into: account, in: ctx, now: now) }
            XCTAssertFalse(try events(ctx).contains { $0.source == "statement" })
            return error
        }
        XCTAssertEqual(try refusal { try makeAccount($0, kind: .cash) }, .notInvestmentAccount)
        XCTAssertEqual(try refusal { ctx in
            let account = try makeAccount(ctx)
            account.archived = true
            return account
        }, .archived)
        XCTAssertEqual(try refusal { try makeAccount($0, source: "funds") }, .notTrading212)
        XCTAssertEqual(try refusal { try makeAccount($0, source: nil) }, .notTrading212)
        XCTAssertEqual(try refusal { ctx in
            let account = try makeAccount(ctx)
            ctx.insert(FundTrade(account: account, isin: "ZZ0000000A00", tradeDate: now, side: .buy, units: 1, amountEur: 10))
            try ctx.save()
            return account
        }, .hasFundTrades)
    }

    // MARK: - Events from the API

    private func apiEvent(_ ctx: ModelContext, _ account: Account, _ kind: BrokerEventKind, _ time: String, key: String? = nil,
                          ticker: String? = nil, isin: String? = nil, units: String? = nil, amount: String,
                          importKey: String) {
        let at = Trading212CSV.parseTime(time)!
        ctx.insert(BrokerEvent(
            id: B.recordId(accountId: account.id, importKey: importKey), account: account, kind: kind.rawValue, occurredAt: at,
            instrumentKey: key, ticker: ticker, isin: isin, units: units.map(d), amount: d(amount), currency: "EUR",
            amountEur: d(amount), source: "api", importKey: importKey))
    }

    private typealias Trading212CSV = CoreLogic.Trading212CSV

    // The API sync saved these first (D23); the statement's rows for them are the same events.
    func test_rowsTheAPIAlreadySaved_areMatchedByFingerprint_andCountedAsSaved() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        apiEvent(ctx, account, .deposit, "2030-01-02 09:00:00", amount: "1000.00", importKey: "t212:v1:dep-ref")
        apiEvent(ctx, account, .buy, "2030-01-03 14:30:15", key: "ZZA", ticker: "ZZA_US_EQ", isin: S.isinA, units: "2.5",
                 amount: "-100.00", importKey: "t212:v1:fill:8000000001")
        apiEvent(ctx, account, .dividend, "2030-01-20 00:00:00", key: "ZZA", ticker: "ZZA_US_EQ", isin: S.isinA, units: "2.5",
                 amount: "0.85", importKey: "t212:v1:div:div-ref")
        try ctx.save()

        let s = try B.importStatements(csvs: [S.csv(S.older, [S.deposit, S.buyEur, S.dividend, S.adrFee])], ecbRates: [],
                                       into: account, in: ctx, now: now)
        XCTAssertEqual(count(s, .deposit)?.saved, 1)
        XCTAssertEqual(count(s, .buy)?.saved, 1)
        XCTAssertEqual(count(s, .dividend)?.saved, 1)
        XCTAssertEqual(count(s, .fee)?.new, 1)
        XCTAssertEqual(try events(ctx).filter { $0.source == "statement" }.map(\.kind), ["fee"])
        XCTAssertEqual(s.netPaidInEur, 1000, "the deposit counts once")
    }

    // Where the API sync already saved the account's history, a statement row matching none of its
    // events could be one of them reported differently: refused, never saved beside it.
    func test_aRowInsideTheAPIsSpanThatMatchesNoneOfItsEvents_isRefused() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        apiEvent(ctx, account, .buy, "2030-01-03 14:30:16", key: "ZZA", ticker: "ZZA_US_EQ", isin: S.isinA, units: "2.5",
                 amount: "-100.00", importKey: "t212:v1:fill:8000000001")
        apiEvent(ctx, account, .dividend, "2030-01-20 00:00:00", key: "ZZB", ticker: "ZZB_US_EQ", isin: S.isinB, units: "1",
                 amount: "0.40", importKey: "t212:v1:div:div-ref")
        try ctx.save()

        let error = importError {
            try B.importStatements(csvs: [S.csv(S.older, [S.deposit, S.buyEur, S.dividend])], ecbRates: [], into: account,
                                   in: ctx, now: now)
        }
        // The deposit is a cash movement, and the API saved none.
        XCTAssertEqual(error, .unmatchedByAPI(["t212:v1:EOF0000000001", "t212:v1:dividend:2030-01-20T10:00:00:ZZA:2.5:EUR0.85#1"]))
        XCTAssertFalse(try events(ctx).contains { $0.source == "statement" })

        // More than two seconds from the unmatched API buy, a row is new.
        var later = S.buyEur
        later["ID"] = "EOF0000000098"
        later["time"] = "2030-01-03 14:30:19"
        let s = try B.importStatements(csvs: [S.csv(S.older, [later])], ecbRates: [], into: account, in: ctx, now: now)
        XCTAssertEqual(count(s, .buy)?.new, 1)
    }

    // Clocks can differ by a second: an unmatched API event up to two seconds outside a statement's
    // span still counts as covered by it.
    func test_aSpanReachesTwoSecondsEitherSide() throws {
        func refused(apiAt time: String) throws -> Bool {
            let ctx = try TransferTestSupport.makeContext()
            let account = try makeAccount(ctx)
            apiEvent(ctx, account, .buy, time, key: "ZZA", ticker: "ZZA_US_EQ", isin: S.isinA, units: "2.5",
                     amount: "-100.00", importKey: "t212:v1:fill:8000000001")
            try ctx.save()
            return importError {
                try B.importStatements(csvs: [S.csv(S.older, [S.buyEur])], ecbRates: [], into: account, in: ctx, now: now)
            } != nil
        }
        XCTAssertTrue(try refused(apiAt: "2030-01-03 14:30:17"), "two seconds after the only row")
        XCTAssertTrue(try refused(apiAt: "2030-01-03 14:30:13"), "two seconds before it")
        XCTAssertFalse(try refused(apiAt: "2030-01-03 14:30:18"))
        XCTAssertFalse(try refused(apiAt: "2030-01-03 14:30:12"))
    }

    // The API may never list ADR fees: a kind it saved nothing of in the statement's span refuses nothing.
    func test_aFeeTheAPIDoesntReport_isSavedInsideItsSpan() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        apiEvent(ctx, account, .buy, "2030-01-03 14:30:15", key: "ZZA", ticker: "ZZA_US_EQ", isin: S.isinA, units: "2.5",
                 amount: "-100.00", importKey: "t212:v1:fill:8000000001")
        apiEvent(ctx, account, .interest, "2030-01-25 03:00:00", amount: "0.04", importKey: "t212:v1:int-ref")
        try ctx.save()
        let s = try B.importStatements(csvs: [S.csv(S.older, [S.buyEur, S.adrFee])], ecbRates: [], into: account, in: ctx, now: now)
        XCTAssertEqual(count(s, .buy)?.saved, 1)
        XCTAssertEqual(count(s, .fee)?.new, 1)
    }

    // An ADR fee row as a statement prints it: keyed to its ticker, its charge the account-currency total.
    private func adrFee(_ time: String, charge: String = "-0.10") -> S.Row {
        ["Action": "ADR Fee", "time": time, "ISIN": S.isinB, "Ticker": "ZZB", "Name": "Example B Holdings",
         "No. of shares": "1.0000000000", "Price / share": "0.12", "Currency (Price / share)": "USD", "Total": "-0.12",
         "Currency (Total)": "USD", "accountTotal": charge]
    }

    // The API reports an ADR fee seconds before the statement row, with no instrument (D26): the row is that fee, so
    // a statement after the sync is neither refused nor saves it twice.
    func test_anADRFeeRow_isTheFeeTheAPISavedSecondsBefore() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        apiEvent(ctx, account, .fee, "2030-01-21 12:00:03", amount: "-0.10", importKey: "t212:v1:fee-ref-1")
        try ctx.save()
        let s = try B.importStatements(csvs: [S.csv(S.newer, [S.deposit, adrFee("2030-01-21 12:00:15"), S.withdrawal])],
                                       ecbRates: [], into: account, in: ctx, now: now)
        XCTAssertEqual(count(s, .fee)?.saved, 1)
        XCTAssertEqual(count(s, .fee)?.new, 0)
        XCTAssertEqual(try events(ctx).filter { $0.kind == "fee" }.map(\.importKey), ["t212:v1:fee-ref-1"])
    }

    func test_equalADRFeesCloseTogether_eachClaimOneAPIFee() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        apiEvent(ctx, account, .fee, "2030-01-21 12:00:03", amount: "-0.10", importKey: "t212:v1:fee-ref-1")
        apiEvent(ctx, account, .fee, "2030-01-21 12:00:30", amount: "-0.10", importKey: "t212:v1:fee-ref-2")
        try ctx.save()
        let rows = [S.deposit, adrFee("2030-01-21 12:00:15"), adrFee("2030-01-21 12:00:45"), S.withdrawal]
        let s = try B.importStatements(csvs: [S.csv(S.newer, rows)], ecbRates: [], into: account, in: ctx, now: now)
        XCTAssertEqual(count(s, .fee)?.saved, 2)
        XCTAssertEqual(try events(ctx).filter { $0.kind == "fee" }.count, 2)
    }

    // A row that matches an API fee exactly takes it before any row only near it in time does.
    func test_anExactFeeMatch_comesBeforeOneWithinAMinute() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        apiEvent(ctx, account, .fee, "2030-01-21 12:00:30", amount: "-0.10", importKey: "t212:v1:fee-ref-1")
        try ctx.save()
        let rows = [S.deposit, adrFee("2030-01-21 12:00:00"), adrFee("2030-01-21 12:00:30"), S.withdrawal]
        let s = try B.importStatements(csvs: [S.csv(S.newer, rows)], ecbRates: [], into: account, in: ctx, now: now)
        XCTAssertEqual(count(s, .fee)?.saved, 1)
        XCTAssertEqual(try events(ctx).filter { $0.kind == "fee" && $0.source == "statement" }.map(\.occurredAt),
                       [Trading212CSV.parseTime("2030-01-21 12:00:00")!], "the 12:00:30 row is the API's fee")
    }

    // A limit row is timed when the order was placed and the API's fill when it filled (D25): the row whose ID is
    // "EOF" and the fill's id is the event the sync saved, whether the statement ends before the fill or covers it.
    func test_aRowWhoseIDNamesAFillTheAPISaved_isThatFill_whereverTheStatementEnds() throws {
        var limit = S.buyEur
        limit["Action"] = "Limit buy"
        limit["ID"] = "EOF7000000001"
        limit["time"] = "2030-01-09 22:00:00"
        limit["No. of shares"] = "1.0000000000"
        limit["Total"] = "30.00"
        for rows in [[S.deposit, limit], [S.deposit, limit, S.withdrawal]] {
            let ctx = try TransferTestSupport.makeContext()
            let account = try makeAccount(ctx)
            apiEvent(ctx, account, .buy, "2030-01-10 09:00:00", key: "ZZA", ticker: "ZZA_US_EQ", isin: S.isinA, units: "1",
                     amount: "-30.00", importKey: "t212:v1:fill:7000000001")
            try ctx.save()
            let s = try B.importStatements(csvs: [S.csv(S.newer, rows)], ecbRates: [], into: account, in: ctx, now: now)
            XCTAssertEqual(count(s, .buy)?.saved, 1)
            XCTAssertEqual(try events(ctx).filter { $0.kind == "buy" }.map(\.importKey), ["t212:v1:fill:7000000001"])
        }
    }

    // A market fill a second off its row, inside the statement's span.
    func test_aRowASecondOffTheAPIFillItsIDNames_isThatFill() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        apiEvent(ctx, account, .buy, "2030-01-03 14:30:16", key: "ZZA", ticker: "ZZA_US_EQ", isin: S.isinA, units: "2.5",
                 amount: "-100.00", importKey: "t212:v1:fill:0000000001")
        try ctx.save()
        let s = try B.importStatements(csvs: [S.csv(S.newer, [S.deposit, S.buyEur, S.withdrawal])], ecbRates: [],
                                       into: account, in: ctx, now: now)
        XCTAssertEqual(count(s, .buy)?.saved, 1)
        XCTAssertEqual(count(s, .withdrawal)?.new, 1)
    }

    func test_aRowWhoseIDNamesAnAPIFillWithOtherUnitsOrCash_isRefusedAsChanged() throws {
        for (units, amount) in [("2.4", "-100.00"), ("2.5", "-100.01")] {
            let ctx = try TransferTestSupport.makeContext()
            let account = try makeAccount(ctx)
            apiEvent(ctx, account, .buy, "2030-01-03 14:30:15", key: "ZZA", ticker: "ZZA_US_EQ", isin: S.isinA, units: units,
                     amount: amount, importKey: "t212:v1:fill:0000000001")
            try ctx.save()
            let error = importError {
                try B.importStatements(csvs: [S.csv(S.newer, [S.deposit, S.buyEur])], ecbRates: [], into: account, in: ctx, now: now)
            }
            XCTAssertEqual(error, .changedRows(["t212:v1:EOF0000000001"]))
            XCTAssertFalse(try events(ctx).contains { $0.source == "statement" })
        }
    }

    // A leg's cash isn't compared: the API saves none, and the import none either, whatever Total prints.
    func test_splitLegsWhoseIDsNameTheAPIsLegs_areThem() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        apiEvent(ctx, account, .splitClose, "2030-02-01 06:00:05", key: "ZZA", ticker: "ZZA_US_EQ", isin: S.isinA, units: "2.5",
                 amount: "0", importKey: "t212:v1:fill:0000000003")
        apiEvent(ctx, account, .splitOpen, "2030-02-01 06:00:05", key: "ZZA", ticker: "ZZA_US_EQ", isin: S.isinA, units: "25",
                 amount: "0", importKey: "t212:v1:fill:0000000004")
        try ctx.save()
        let s = try B.importStatements(csvs: [S.csv(S.newer, [S.deposit, S.buyEur, S.splitClose, S.splitOpen])], ecbRates: [],
                                       into: account, in: ctx, now: now)
        XCTAssertEqual(count(s, .splitClose)?.saved, 1)
        XCTAssertEqual(count(s, .splitOpen)?.saved, 1)
        XCTAssertEqual(s.units.first { $0.key == "ZZA" }?.after, 25)
    }

    // An API fill saved without its account (synced before it, say) is found by its id.
    func test_anAPIFillFoundByItsIdOutsideTheAccount_isTheRowItsIDNames() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        let key = "t212:v1:fill:0000000001"
        ctx.insert(BrokerEvent(
            id: B.recordId(accountId: account.id, importKey: key), kind: "buy",
            occurredAt: Trading212CSV.parseTime("2030-01-03 14:30:16")!, instrumentKey: "ZZA", ticker: "ZZA_US_EQ",
            isin: S.isinA, units: d("2.5"), amount: -100, currency: "EUR", amountEur: -100, source: "api", importKey: key))
        try ctx.save()
        let s = try B.importStatements(csvs: [S.csv(S.newer, [S.buyEur])], ecbRates: [], into: account, in: ctx, now: now)
        XCTAssertEqual(count(s, .buy)?.saved, 1)
        XCTAssertFalse(try events(ctx).contains { $0.source == "statement" })
    }

    private func deposit(_ id: String, _ time: String, total: String = "100.00") -> S.Row {
        var row = S.deposit
        row["ID"] = id
        row["time"] = time
        row["Total"] = total
        return row
    }

    // If the API's reference is the statement's ID, its event is that row, saved under the same key:
    // matched, so new rows of its kind around it go in.
    func test_anAPIEventSavedUnderTheRowsOwnKey_isMatched_andNewRowsAroundItGoIn() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        apiEvent(ctx, account, .deposit, "2030-01-02 09:00:00", amount: "1000.00",
                 importKey: "t212:v1:00000000-aaaa-4000-8000-000000000001")
        try ctx.save()
        let rows = [deposit("00000000-aaaa-4000-8000-000000000010", "2030-01-01 08:00:00"), S.deposit,
                    deposit("00000000-aaaa-4000-8000-000000000011", "2030-01-05 08:00:00")]
        let s = try B.importStatements(csvs: [S.csv(S.cashOnly, rows)], ecbRates: [], into: account, in: ctx, now: now)
        XCTAssertEqual(count(s, .deposit)?.new, 2)
        XCTAssertEqual(count(s, .deposit)?.saved, 1)
    }

    // Each statement covers its own dates: two imported together don't cover the months between them.
    func test_twoStatementsEitherSideOfAPIEvents_eachTakeTheirOwnSpan() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        apiEvent(ctx, account, .deposit, "2030-02-10 09:00:00", amount: "500.00", importKey: "t212:v1:dep-ref")
        try ctx.save()
        let october = S.csv(S.cashOnly, [deposit("00000000-aaaa-4000-8000-000000000020", "2030-01-02 09:00:00")])
        let december = S.csv(S.cashOnly, [deposit("00000000-aaaa-4000-8000-000000000021", "2030-03-01 09:00:00")])
        let s = try B.importStatements(csvs: [october, december], ecbRates: [], into: account, in: ctx, now: now)
        XCTAssertEqual(count(s, .deposit)?.new, 2)
    }

    // A statement older than anything the API saved fills a gap: the API covered none of its span.
    func test_anOlderStatementFillingAGapBeforeTheAPI_isSaved() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        apiEvent(ctx, account, .buy, "2030-02-10 15:00:00", key: "ZZA", ticker: "ZZA_US_EQ", isin: S.isinA, units: "1",
                 amount: "-50.00", importKey: "t212:v1:fill:8000000009")
        apiEvent(ctx, account, .deposit, "2030-02-11 09:00:00", amount: "500.00", importKey: "t212:v1:dep-ref")
        try ctx.save()
        let s = try B.importStatements(csvs: [S.csv(S.older, [S.deposit, S.buyEur])], ecbRates: [], into: account, in: ctx, now: now)
        XCTAssertEqual(count(s, .deposit)?.new, 1)
        XCTAssertEqual(count(s, .buy)?.new, 1)
    }

    // A stock first bought after the statements was keyed by its API ticker; a later statement's rows
    // for it join that position instead of opening a second one under the statement's ticker.
    func test_aStockKnownOnlyFromTheAPI_keepsItsKeyWhenAStatementCoversIt() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        apiEvent(ctx, account, .buy, "2030-01-03 14:30:15", key: "ZZA_US_EQ", ticker: "ZZA_US_EQ", isin: S.isinA, units: "2.5",
                 amount: "-100.00", importKey: "t212:v1:fill:8000000001")
        try ctx.save()
        var sale = S.buyEur
        sale["Action"] = "Market sell"
        sale["ID"] = "EOF0000000099"
        sale["time"] = "2030-01-10 10:00:00"
        sale["No. of shares"] = "1.0000000000"
        sale["Total"] = "45.00"
        let s = try B.importStatements(csvs: [S.csv(S.older, [S.buyEur, sale])], ecbRates: [], into: account, in: ctx, now: now)
        XCTAssertEqual(count(s, .buy)?.saved, 1)
        XCTAssertEqual(try event(ctx, "t212:v1:EOF0000000099").instrumentKey, "ZZA_US_EQ")
        XCTAssertEqual(s.units.map { "\($0.key) \($0.after)" }, ["ZZA_US_EQ 1.5"])
    }

    private func sale(_ id: String, _ time: String, units: String, total: String) -> S.Row {
        var sale = S.buyEur
        sale["Action"] = "Market sell"
        sale["ID"] = id
        sale["time"] = time
        sale["No. of shares"] = units
        sale["Total"] = total
        return sale
    }

    // The second statement covering such a stock finds its rows saved under the API's key, and keeps it.
    func test_aStockKnownOnlyFromTheAPI_staysOnePosition_whenALaterStatementCoversItAgain() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        apiEvent(ctx, account, .buy, "2030-01-03 14:30:15", key: "ZZA_US_EQ", ticker: "ZZA_US_EQ", isin: S.isinA, units: "2.5",
                 amount: "-100.00", importKey: "t212:v1:fill:8000000001")
        try ctx.save()
        let first = sale("EOF0000000099", "2030-01-10 10:00:00", units: "1.0000000000", total: "45.00")
        let second = sale("EOF0000000100", "2030-01-12 10:00:00", units: "0.5000000000", total: "23.00")
        try B.importStatements(csvs: [S.csv(S.older, [S.buyEur, first])], ecbRates: [], into: account, in: ctx, now: now)

        let s = try B.importStatements(csvs: [S.csv(S.older, [S.buyEur, first, second])], ecbRates: [], into: account,
                                       in: ctx, now: now)
        XCTAssertEqual(count(s, .buy)?.saved, 1, "the API's buy, matched again")
        XCTAssertEqual(count(s, .sell)?.new, 1)
        XCTAssertEqual(try event(ctx, "t212:v1:EOF0000000100").instrumentKey, "ZZA_US_EQ")
        XCTAssertEqual(s.units.map { "\($0.key) \($0.after)" }, ["ZZA_US_EQ 1"])
        let ledger = try CoreLogic.Stocks.ledger(try B.events(for: account, in: ctx))
        XCTAssertEqual(ledger.positions.map(\.instrumentKey), ["ZZA_US_EQ"])
    }

    // MARK: - ECB rates

    func test_ratesNeeded_areTheDaysOfRowsTouchingAForeignWallet() throws {
        XCTAssertEqual(try B.ratesNeeded(csvs: [S.csv(S.newer, S.all), S.csv(S.cashOnly, S.cash)]).map { "\($0.day) \($0.currency)" },
                       ["2030-01-04 USD", "2030-01-05 USD", "2030-02-11 USD"])
        XCTAssertEqual(try B.ratesNeeded(csvs: [S.csv(S.older, [S.deposit, S.buyEur, S.dividend, S.adrFee])]), [])
    }

    func test_eachDayTakesTheLastRatePublishedOnOrBeforeIt() {
        func day(_ s: String) -> Date { FX.isoDayToDate(s)! }
        let published = [EcbRate(date: day("2030-01-03"), currency: "USD", rate: d("1.10")),
                         EcbRate(date: day("2030-01-02"), currency: "USD", rate: d("1.09")),
                         EcbRate(date: day("2030-01-03"), currency: "GBP", rate: d("0.85")),
                         EcbRate(date: day("2030-01-14"), currency: "GBP", rate: d("0.86"))]
        let needs = [B.CurrencyDay(day: "2030-01-01", currency: "USD"), B.CurrencyDay(day: "2030-01-02", currency: "USD"),
                     B.CurrencyDay(day: "2030-01-05", currency: "USD"), B.CurrencyDay(day: "2030-01-05", currency: "JPY"),
                     B.CurrencyDay(day: "2030-01-10", currency: "USD"), B.CurrencyDay(day: "2030-01-11", currency: "USD")]
        // A week is the longest the ECB goes without publishing; a day further out has no rate.
        XCTAssertEqual(B.dayRates(for: needs, from: published), [
            .init(day: "2030-01-02", currency: "USD", rate: d("1.09"), published: "2030-01-02"),
            .init(day: "2030-01-05", currency: "USD", rate: d("1.10"), published: "2030-01-03"),
            .init(day: "2030-01-10", currency: "USD", rate: d("1.10"), published: "2030-01-03"),
        ])
    }

    // Until the file holds a publication on or after a day, in any currency, a later one could still be that day's
    // rate: the day is left out, as the phone's sync waits for it (D26).
    func test_aDayAfterTheFilesNewestPublication_hasNoRateYet() {
        func day(_ s: String) -> Date { FX.isoDayToDate(s)! }
        let published = [EcbRate(date: day("2030-01-03"), currency: "USD", rate: d("1.10")),
                         EcbRate(date: day("2030-01-04"), currency: "GBP", rate: d("0.85"))]
        let needs = ["2030-01-03", "2030-01-04", "2030-01-05"].map { B.CurrencyDay(day: $0, currency: "USD") }
        XCTAssertEqual(B.dayRates(for: needs, from: published).map(\.day), ["2030-01-03", "2030-01-04"],
                       "the 4th's publication settles that the 3rd's USD rate is its own; nothing yet settles the 5th")
    }

    // A statement imported before the ECB publishes the day of its last row waits for it: refused for that day.
    func test_aStatementRowOfADayTheFileHasntPublishedOnOrAfter_refusesTheImport() throws {
        let ctx = try TransferTestSupport.makeContext()
        let account = try makeAccount(ctx)
        let csv = S.csv(S.newer, [S.deposit, S.toUsd, S.buyUsd, S.interestUsd])
        let published = [EcbRate(date: FX.isoDayToDate("2030-01-04")!, currency: "USD", rate: d("1.08"))]
        let error = importError {
            try B.importStatements(csvs: [csv], ecbRates: B.dayRates(for: try B.ratesNeeded(csvs: [csv]), from: published),
                                   into: account, in: ctx, now: now)
        }
        XCTAssertEqual(error, .missingRates(["2030-01-05 USD"]), "the Saturday's rate is Friday's only once Monday's is out")
        XCTAssertTrue(try events(ctx).isEmpty)
    }
}
