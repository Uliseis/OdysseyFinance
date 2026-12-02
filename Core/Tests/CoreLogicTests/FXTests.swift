import XCTest
import SwiftData
@testable import CoreLogic
@testable import CoreModel

@MainActor
final class FXTests: XCTestCase {
    private func makeContext() throws -> ModelContext {
        let schema = Schema(CoreModelSchema.allTypes)
        let config = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: true,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: schema, configurations: [config])
        return ModelContext(container)
    }

    private func loadFixture() throws -> String {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ecb-sample", withExtension: "xml", subdirectory: "Fixtures"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func day(_ iso: String) -> Date {
        FX.isoDayToDate(iso)!
    }

    func testParseEcbXmlExtractsAllRates() throws {
        let xml = try loadFixture()
        let rates = FX.parseEcbXml(xml)
        XCTAssertEqual(rates.count, 6)
        XCTAssertTrue(rates.contains(EcbRate(date: day("2026-05-15"), currency: "USD", rate: Decimal(string: "1.0856")!)))
        XCTAssertTrue(rates.contains(EcbRate(date: day("2026-05-15"), currency: "JPY", rate: Decimal(string: "167.81")!)))
        XCTAssertTrue(rates.contains(EcbRate(date: day("2026-05-13"), currency: "USD", rate: Decimal(string: "1.0790")!)))
    }

    func testParseEcbXmlIgnoresEmptyOuterCube() throws {
        let xml = try loadFixture()
        let rates = FX.parseEcbXml(xml)
        let dates = Set(rates.map { $0.date })
        XCTAssertEqual(dates.count, 3, "Only inner dated Cube elements should produce rows")
    }

    // Read from the digits, never through a binary float: 1.0856 is 10856 × 10⁻⁴ exactly.
    func testParseEcbXmlKeepsEveryDigit() {
        let xml = #"<Cube><Cube time="2030-01-25"><Cube currency="USD" rate="1.0856"/><Cube currency="JPY" rate="167.81"/>"#
            + #"<Cube currency="ZZD" rate="0.1"/></Cube></Cube>"#
        let rates = Dictionary(uniqueKeysWithValues: FX.parseEcbXml(xml).map { ($0.currency, $0.rate) })
        XCTAssertEqual(rates["USD"], Decimal(sign: .plus, exponent: -4, significand: 10856))
        XCTAssertEqual(rates["JPY"], Decimal(sign: .plus, exponent: -2, significand: 16781))
        XCTAssertEqual(rates["ZZD"], Decimal(sign: .plus, exponent: -1, significand: 1))
    }

    // A rate that isn't a plain positive decimal is left out: "1,0856" would otherwise read as 1.
    func testParseEcbXmlLeavesOutARateThatIsntAPlainPositiveNumber() {
        let bad = ["1,0856", "1.08x", "-1.08", "0", "0.0000", "1e2", " 1.08", ""]
        let cubes = bad.enumerated().map { #"<Cube currency="Z\#($0.offset)Z" rate="\#($0.element)"/>"# }.joined()
        let xml = #"<Cube><Cube time="2030-01-25">"# + cubes + #"<Cube currency="USD" rate="1.0856"/></Cube></Cube>"#
        XCTAssertEqual(FX.parseEcbXml(xml).map(\.currency), ["USD"])
    }

    // The full history (some 7,000 days of 30-odd currencies, about 8 MB) is parsed on the phone when an item is
    // older than the 90-day file reaches, so it must stay quick.
    func testParseEcbXmlReadsAFullHistorySizedFileQuickly() {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        let cubes = (0..<32).map { (n: Int) -> String in
            let code = "Z\(letters[n / 26])\(letters[n % 26])"
            return #"<Cube currency="\#(code)" rate="1.\#(1000 + n)"/>"#
        }.joined()
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyy-MM-dd"
        let start = day("2000-01-03")
        let days = (0..<7_000).map { n in
            #"<Cube time="\#(format.string(from: start.addingTimeInterval(Double(n) * 86_400)))">"# + cubes + "</Cube>"
        }
        let xml = "<Cube>" + days.reversed().joined() + "</Cube>"
        XCTAssertGreaterThan(xml.utf8.count, 7_000_000)

        let began = Date()
        let rates = FX.parseEcbXml(xml)
        let seconds = Date().timeIntervalSince(began)
        XCTAssertEqual(rates.count, 7_000 * 32)
        XCTAssertLessThan(seconds, 2.5, "a check per rate made this many times slower")
    }

    func testIngestDedupesOnDateCurrency() throws {
        let ctx = try makeContext()
        let xml = try loadFixture()
        let parsed = FX.parseEcbXml(xml)

        let firstRun = try FX.ingest(parsed, in: ctx)
        XCTAssertEqual(firstRun, 6)

        let secondRun = try FX.ingest(parsed, in: ctx)
        XCTAssertEqual(secondRun, 0, "Re-ingest must skip existing (date, currency) pairs")

        let stored = try ctx.fetch(FetchDescriptor<FxRate>())
        XCTAssertEqual(stored.count, 6)
    }

    func testGetRateEurReturnsOne() throws {
        let ctx = try makeContext()
        let rate = try FX.getRate(date: .now, currency: "EUR", in: ctx)
        XCTAssertEqual(rate, 1)
    }

    func testGetRateExactMatch() throws {
        let ctx = try makeContext()
        try FX.ingest(FX.parseEcbXml(try loadFixture()), in: ctx)
        let rate = try FX.getRate(date: day("2026-05-15"), currency: "USD", in: ctx)
        XCTAssertEqual(rate, Decimal(string: "1.0856"))
    }

    func testGetRatePriorDayFallback() throws {
        let ctx = try makeContext()
        try FX.ingest(FX.parseEcbXml(try loadFixture()), in: ctx)
        // No rate published on 2026-05-16 (weekend in our fixture); should fall back to 2026-05-15.
        let rate = try FX.getRate(date: day("2026-05-16"), currency: "USD", in: ctx)
        XCTAssertEqual(rate, Decimal(string: "1.0856"))
    }

    func testGetRateReturnsNilWhenNoData() throws {
        let ctx = try makeContext()
        try FX.ingest(FX.parseEcbXml(try loadFixture()), in: ctx)
        let rate = try FX.getRate(date: day("2025-01-01"), currency: "USD", in: ctx)
        XCTAssertNil(rate, "No rate at or before the requested date should produce nil")
    }

    func testToEurDividesByRate() throws {
        let ctx = try makeContext()
        try FX.ingest(FX.parseEcbXml(try loadFixture()), in: ctx)
        let result = try XCTUnwrap(try FX.toEur(
            amount: Decimal(string: "108.56")!,
            currency: "USD",
            date: day("2026-05-15"),
            in: ctx
        ))
        // 108.56 / 1.0856 = 100.0
        let diff = result.amountEur - Decimal(100)
        XCTAssertLessThan(abs(diff), Decimal(string: "0.0001")!)
        XCTAssertEqual(result.rate, Decimal(string: "1.0856"))
    }

    func testBackfillUpdatesMissingAmounts() throws {
        let ctx = try makeContext()
        try FX.ingest(FX.parseEcbXml(try loadFixture()), in: ctx)

        let account = Account(
            externalId: "test",
            type: .bank,
            institution: "Test",
            name: "USD account",
            currency: "USD"
        )
        ctx.insert(account)
        let tx = Transaction(
            account: account,
            externalId: "tx-1",
            bookedAt: day("2026-05-15"),
            amount: Decimal(string: "108.56")!,
            currency: "USD",
            direction: .debit
        )
        ctx.insert(tx)
        try ctx.save()

        XCTAssertNil(tx.amountEur)

        let result = try FX.backfillTransactionEurAmounts(in: ctx)
        XCTAssertEqual(result.updated, 1)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(tx.amountEur, Decimal(string: "100.00"))
        XCTAssertEqual(tx.fxRateUsed, Decimal(string: "1.0856"))
    }

    func testBackfillSkipsWhenNoRateAvailable() throws {
        let ctx = try makeContext()

        let account = Account(
            externalId: "test",
            type: .bank,
            institution: "Test",
            name: "GBP account",
            currency: "GBP"
        )
        ctx.insert(account)
        let tx = Transaction(
            account: account,
            externalId: "tx-1",
            bookedAt: day("2025-01-01"),
            amount: 50,
            currency: "GBP",
            direction: .debit
        )
        ctx.insert(tx)
        try ctx.save()

        let result = try FX.backfillTransactionEurAmounts(in: ctx)
        XCTAssertEqual(result.updated, 0)
        XCTAssertEqual(result.skipped, 1)
        XCTAssertNil(tx.amountEur)
    }

    // MARK: - Picker day ⇄ stored UTC day

    private let madrid = TimeZone(identifier: "Europe/Madrid")!
    private let losAngeles = TimeZone(identifier: "America/Los_Angeles")!

    private func components(_ date: Date, in zone: TimeZone) -> DateComponents {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        return cal.dateComponents([.year, .month, .day, .hour], from: date)
    }

    private func local(_ y: Int, _ m: Int, _ d: Int, _ hour: Int, _ minute: Int, in zone: TimeZone) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: hour, minute: minute))!
    }

    // Just after midnight in Madrid the instant is still the previous day in UTC.
    func testDayPickedJustAfterLocalMidnightIsThatUTCDay() {
        let picked = local(2030, 3, 10, 0, 30, in: madrid)
        XCTAssertEqual(FX.startOfUTCDay(picked), day("2030-03-09"), "the instant alone reads as the day before")
        XCTAssertEqual(FX.utcDay(ofLocal: picked, in: madrid), day("2030-03-10"))
        XCTAssertEqual(FX.utcDay(ofLocal: local(2030, 3, 10, 23, 45, in: madrid), in: madrid), day("2030-03-10"))
    }

    // West of UTC a stored UTC midnight is the evening before on the local clock.
    func testStoredUTCDayShowsAsTheSameLocalDayWestOfUTC() {
        let stored = day("2030-03-10")
        XCTAssertEqual(components(stored, in: losAngeles).day, 9, "shown as is, it reads as the day before")
        let shown = components(FX.localDay(ofUTC: stored, in: losAngeles), in: losAngeles)
        XCTAssertEqual([shown.year, shown.month, shown.day, shown.hour], [2030, 3, 10, 0])
    }

    func testStoredDayRoundTripsThroughThePicker() {
        let stored = day("2030-10-27")  // the day Madrid's clocks go back
        for zone in [madrid, losAngeles, TimeZone(identifier: "Pacific/Kiritimati")!] {
            let shown = FX.localDay(ofUTC: stored, in: zone)
            XCTAssertEqual(FX.utcDay(ofLocal: shown, in: zone), stored, zone.identifier)
            // A day stored at another hour, from before days were pinned, lands on its own day.
            XCTAssertEqual(
                FX.utcDay(ofLocal: FX.localDay(ofUTC: stored.addingTimeInterval(15 * 3600), in: zone), in: zone),
                stored, zone.identifier)
        }
    }
}
