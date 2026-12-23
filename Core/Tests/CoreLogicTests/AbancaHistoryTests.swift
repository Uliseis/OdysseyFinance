import XCTest
import SwiftData
@testable import CoreLogic
@testable import CoreModel

@MainActor
final class AbancaHistoryTests: XCTestCase {
    typealias S = TransferTestSupport
    typealias Import = CoreLogic.StatementImport

    // Invented rows. The two fees of 3 June leave the same balance, with a refund in between.
    private func csv(iban: String = "ES00TEST", _ rows: [String]? = nil) -> String {
        (["\u{FEFF}" + iban, ";;;;;;;;", "PERIODO:;2026-01-01 - 2026-12-31;;;;;;;", ";;;;;;;;",
          "F. VALOR;F. CONTABLE;F. OPERACIÓN;TIPO OPERACIÓN;DESCRIPCIÓN;REFERENCIA;IMPORTE;SALDO;DIVISA"]
            + (rows ?? Self.rows)).joined(separator: "\r\n") + "\r\n"
    }
    private static let rows = [
        "2026-06-01;2026-06-01;2026-06-01;X;OPENING;;0,00;0,00;EUR",
        "2026-06-01;2026-06-01;2026-06-01;X;CAPITAL;;2.000,00;2.000,00;EUR",
        "2026-06-03;2026-06-03;2026-06-03;X;FEE;;-6,00;1.994,00;EUR",
        "2026-06-03;2026-06-03;2026-06-03;X;FEE REFUND;;6,00;2.000,00;EUR",
        "2026-06-03;2026-06-03;2026-06-03;X;FEE;;-6,00;1.994,00;EUR",
        "2026-06-30;2026-07-02;2026-07-01;X;SAMPLE SHOP;;-94,50;1.899,50;EUR",
        "2026-09-10;2026-09-10;2026-09-10;X;FIRST FED;;-10,00;1.889,50;EUR",
        "2026-09-11;2026-09-11;2026-09-11;X;SECOND FED;;-20,00;1.869,50;EUR",
    ]

    private func date(_ day: String) -> Date { ISO8601DateFormatter().date(from: day + "T00:00:00Z")! }

    private func fedAccount(_ ctx: ModelContext) -> Account {
        let connection = Connection(connector: .enablebanking, institutionId: "x", institutionName: "X")
        ctx.insert(connection)
        let account = S.makeAccount(ctx, name: "Bank", connection: connection)
        account.iban = "ES00TEST"
        account.metadataJSON = Data(#"{"fullSyncRequested":true,"historyRefusedAt":"2026-12-01T00:00:00Z","other":1}"#.utf8)
        _ = S.makeTx(ctx, account: account, amount: -10, direction: .debit, bookedAt: date("2026-09-10"))
        _ = S.makeTx(ctx, account: account, amount: -20, direction: .debit, bookedAt: date("2026-09-11"))
        return account
    }

    func testAddsOnlyWhatCameBeforeTheBank_andOnce() throws {
        let ctx = try S.makeContext()
        let account = fedAccount(ctx)
        let shopping = CoreModel.Category(name: "Shopping", kind: "expense")
        ctx.insert(shopping)
        _ = try CoreLogic.CategoryRules.create(pattern: "SAMPLE SHOP", category: shopping, in: ctx)

        let summary = try Import.importCSV(csv(), into: account, in: ctx)
        XCTAssertEqual([summary.parsed, summary.inserted, summary.skippedDuplicate, summary.categorized], [7, 5, 2, 1])
        let rows = try ctx.fetch(FetchDescriptor<Transaction>()).filter { $0.externalId.hasPrefix("abancacsv:") }
        XCTAssertEqual(rows.map(\.amount).sorted(), [Decimal(string: "-94.5")!, -6, -6, 6, 2000])
        XCTAssertEqual(Set(rows.map(\.externalId)).count, 5)
        let shop = try XCTUnwrap(rows.first { $0.transactionDescription == "SAMPLE SHOP" })
        XCTAssertEqual(shop.bookedAt, date("2026-07-02"))
        XCTAssertEqual(shop.valueAt, date("2026-06-30"))
        XCTAssertEqual(shop.amountEur, shop.amount)
        XCTAssertEqual(shop.direction, .debit)
        XCTAssertEqual(shop.category?.id, shopping.id)

        XCTAssertEqual(Import.historyUntil(of: account), date("2026-09-10"))
        let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: account.metadataJSON!) as? [String: Any])
        XCTAssertEqual(Set(meta.keys), ["historyUntil", "other"])

        XCTAssertEqual(try Import.importCSV(csv(), into: account, in: ctx).inserted, 0)
        XCTAssertEqual(try ctx.fetchCount(FetchDescriptor<Transaction>()), 7)
    }

    func testRefusesAFileThatCouldLeaveAHole() throws {
        let ctx = try S.makeContext()
        let account = fedAccount(ctx)
        func check(_ text: String, _ expected: some Error & Equatable, _ line: UInt = #line) {
            XCTAssertThrowsError(try Import.importCSV(text, into: account, in: ctx), line: line) {
                XCTAssertEqual(String(reflecting: $0), String(reflecting: expected), line: line)
            }
        }
        check(csv(iban: "ES99OTHER"), Import.ImportError.otherAccount)
        check(csv(Array(Self.rows.prefix(6))), Import.ImportError.noOverlap)
        var broken = Self.rows
        broken.remove(at: 5)
        check(csv(broken), CoreLogic.StatementCSV.ParseError.brokenBalance(row: 11))
        broken = Self.rows
        broken[5] = broken[5].replacingOccurrences(of: "-94,50", with: "n/a")
        check(csv(broken), CoreLogic.StatementCSV.ParseError.unreadableRow(11))
        XCTAssertEqual(try ctx.fetchCount(FetchDescriptor<Transaction>()), 2)

        let manual = try CoreLogic.Accounts.createManual(
            name: "Manual", institution: "X", currency: "EUR", space: S.makeSpace(ctx), in: ctx)
        XCTAssertThrowsError(try Import.importCSV(csv(), into: manual, in: ctx)) {
            XCTAssertEqual($0 as? Import.ImportError, .notBankAccount)
        }
    }
}
