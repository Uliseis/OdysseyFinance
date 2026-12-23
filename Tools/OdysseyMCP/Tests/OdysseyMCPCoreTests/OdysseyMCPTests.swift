import XCTest
import Foundation
import SwiftData
import MCP
import CryptoKit
@testable import OdysseyMCPCore
@testable import CoreBridge
@testable import CoreLogic
@testable import CoreModel

// Synthetic data only: the repository is public.
@MainActor
final class OdysseyMCPTests: XCTestCase {
    nonisolated static let now = Date(timeIntervalSince1970: 1_773_144_000) // 2026-03-10 12:00 UTC

    private var dir: URL!
    private let key = P256.Signing.PrivateKey()

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "odyssey-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func writeSnapshot(extraRow: Bool = false, claude: BridgeAppState.Claude? = nil) throws {
        let schema = Schema(CoreModelSchema.allTypes)
        let ctx = ModelContext(try ModelContainer(for: schema, configurations: [
            ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)]))
        let space = AccountSpace(name: "Personal", isDefault: true)
        let group = AccountGroup(name: "Cash", kind: .cash)
        ctx.insert(space); ctx.insert(group)
        let account = Account(group: group, space: space, externalId: "a", type: .bank, institution: "Example",
                              name: "Checking", currency: "EUR", manualOpeningBalance: 1000)
        ctx.insert(account)
        let groceries = CoreModel.Category(name: "Groceries")
        ctx.insert(groceries)
        func row(_ amount: Decimal, _ day: Double, _ text: String, _ category: CoreModel.Category? = nil) {
            ctx.insert(Transaction(
                account: account, externalId: UUID().uuidString, bookedAt: Self.now.addingTimeInterval(day * 86_400),
                amount: amount, currency: "EUR", amountEur: amount, direction: amount < 0 ? .debit : .credit,
                description: text, category: category))
        }
        row(-50, -2, "SAMPLE MARKET", groceries)
        row(-20, -1, "UNKNOWN SHOP")
        if extraRow { row(-5, 0, "LATE ROW") }
        try ctx.save()
        let snapshot = try BridgeExport.make(in: ctx, appState: .init(claude: claude), redact: true, now: Self.now)
        try BridgeCoding.encoder().encode(snapshot).write(to: dir.appending(path: "snapshot.json"))
    }

    // An investment account with a buy, then a switch out of it, and a broker cash anchor, plus
    // one with no trades yet. Dates in 2030 and synthetic ISINs.
    private let fundA = "ZZ0000000A00", fundB = "ZZ0000000B09"

    private func writeFundSnapshot() throws -> (funds: UUID, empty: UUID) {
        let schema = Schema(CoreModelSchema.allTypes)
        let ctx = ModelContext(try ModelContainer(for: schema, configurations: [
            ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)]))
        let group = AccountGroup(name: "Investments", kind: .investment)
        ctx.insert(group)
        let account = Account(group: group, externalId: "funds", type: .broker, institution: "Example", name: "Funds",
                              currency: "EUR", brokerCashAnchorEur: 250, brokerCashAnchorAt: Self.utcDay(2030, 1, 1))
        let empty = Account(group: group, externalId: "new-funds", type: .broker, institution: "Example", name: "New Funds",
                            currency: "EUR")
        ctx.insert(account)
        ctx.insert(empty)
        let group1 = UUID()
        for (isin, day, side, units, amount, switchGroup) in [
            (fundA, Self.utcDay(2030, 1, 20), FundTradeSide.buy, Decimal(10), Decimal(100), UUID?.none),
            (fundA, Self.utcDay(2030, 3, 10), .sell, 10, 120, group1),
            (fundB, Self.utcDay(2030, 3, 12), .buy, Decimal(string: "6.125")!, 120, group1),
        ] {
            ctx.insert(FundTrade(account: account, isin: isin, tradeDate: day, side: side, units: units, amountEur: amount,
                                 switchGroupId: switchGroup))
        }
        try ctx.save()
        let snapshot = try BridgeExport.make(in: ctx, appState: .init(), redact: true, now: Self.now)
        try BridgeCoding.encoder().encode(snapshot).write(to: dir.appending(path: "snapshot.json"))
        return (account.id, empty.id)
    }

    nonisolated static func utcDay(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var cal = Calendar(identifier: .iso8601)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal.date(from: DateComponents(year: y, month: m, day: d))!
    }

    // No test reaches the ECB unless it says what the ECB answers.
    private func catalog(
        ecbRates: @escaping @Sendable () async throws -> [EcbRate] = { XCTFail("fetched ECB rates"); return [] }
    ) -> ToolCatalog {
        ToolCatalog(store: SnapshotStore(files: BridgeFiles(root: dir)), keys: EphemeralSigningKeyStore(key: key),
                    now: { OdysseyMCPTests.now }, ecbRates: ecbRates)
    }

    private func json(_ result: CallTool.Result) throws -> [String: Any] {
        XCTAssertNotEqual(result.isError, true, "\(result.content)")
        guard case .text(let text, _, _)? = result.content.first else { XCTFail("no text"); return [:] }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    private func errorText(_ result: CallTool.Result) -> String {
        XCTAssertEqual(result.isError, true)
        guard case .text(let text, _, _)? = result.content.first else { return "" }
        return text
    }

    private func uncategorizedId(_ c: ToolCatalog) async throws -> String {
        let out = try json(await c.call("query_transactions", ["uncategorized": true]))
        let rows = try XCTUnwrap((out["data"] as? [String: Any])?["rows"] as? [[String: Any]])
        return try XCTUnwrap(rows.first?["id"] as? String)
    }

    private func proposeShopping(_ c: ToolCatalog) async throws -> [String: Any] {
        let id = try await uncategorizedId(c)
        return try json(await c.call("propose_changes", [
            "summary": "File the unknown shop under Shopping",
            "ops": [["op": "createCategory", "name": "Shopping"], ["op": "categorize", "txIds": [.string(id)], "category": "Shopping"]],
        ]))
    }

    func test_onlyTheChangeToolsWrite_andNamesAreUnique() {
        XCTAssertEqual(Set(ToolCatalog.tools.map(\.name)).count, ToolCatalog.tools.count)
        let writers = Set(ToolCatalog.tools.filter { $0.annotations.readOnlyHint != true }.map(\.name))
        XCTAssertEqual(writers, ["submit_changes", "withdraw_changes", "pairing_info"])
    }

    func test_proposeShowsWhatApplyingWouldDo_andWritesNothing() async throws {
        try writeSnapshot()
        let c = catalog()
        let out = try await proposeShopping(c)
        XCTAssertNotNil(out["draftId"] as? String)
        XCTAssertEqual((out["ops"] as? [[String: Any]])?.compactMap { $0["status"] as? String }, ["applied", "applied"])
        let effects = try XCTUnwrap(out["effects"] as? [[String: Any]])
        XCTAssertEqual(effects.count, 1)
        XCTAssertNotNil(effects[0]["space"] as? String)
        XCTAssertEqual((effects[0]["before"] as? [String: Any])?["uncategorized"] as? Int, 1)
        XCTAssertEqual((effects[0]["after"] as? [String: Any])?["uncategorized"] as? Int, 0)
        XCTAssertTrue((out["onPhone"] as? String)?.contains("doesn't accept changes") ?? false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appending(path: "inbox").path))
        // The read tools still answer from the untouched snapshot.
        let overview = try json(await c.call("overview", [:]))
        XCTAssertEqual((overview["data"] as? [String: Any])?["uncategorizedCount"] as? Int, 1)
    }

    func test_submitWritesABatchSignedWithThisMacsKey() async throws {
        try writeSnapshot()
        let c = catalog()
        let proposal = try await proposeShopping(c)
        let draftId = try XCTUnwrap(proposal["draftId"] as? String)
        let submitted = try json(await c.call("submit_changes", ["draftId": .string(draftId)]))
        let batchId = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(submitted["batchId"] as? String)))

        let envelope = try BridgeCoding.decoder().decode(
            BridgeEnvelope.self, from: Data(contentsOf: dir.appending(path: "inbox/\(batchId.uuidString).json")))
        let opened = try BridgeSigning.open(envelope, trusted: [BridgeSigning.keyId(key.publicKey): key.publicKey])
        XCTAssertEqual(opened.sender, .verified(keyId: BridgeSigning.keyId(key.publicKey)))
        XCTAssertEqual(opened.batch.ops.count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appending(path: "keys/\(BridgeSigning.keyId(key.publicKey)).json").path))

        let again = await c.call("submit_changes", ["draftId": .string(draftId)])
        XCTAssertTrue(errorText(again).contains("No draft"))
    }

    func test_statusFollowsTheBatch_andOnlyPendingOnesCanBeWithdrawn() async throws {
        try writeSnapshot()
        let c = catalog()
        func submit() async throws -> String {
            let proposal = try await proposeShopping(c)
            let draftId = try XCTUnwrap(proposal["draftId"] as? String)
            let submitted = try json(await c.call("submit_changes", ["draftId": .string(draftId)]))
            return try XCTUnwrap(submitted["batchId"] as? String)
        }
        let first = try await submit()
        let pending = try json(await c.call("change_status", ["batchId": .string(first)]))
        XCTAssertTrue((pending["status"] as? String)?.hasPrefix("pending") ?? false)
        let withdrawn = try json(await c.call("withdraw_changes", ["batchId": .string(first)]))
        XCTAssertEqual(withdrawn["status"] as? String, "withdrawn")
        let gone = try json(await c.call("change_status", ["batchId": .string(first)]))
        XCTAssertEqual(gone["status"] as? String, "unknown batch")

        let second = try await submit()
        let result = BridgeResult(batchId: UUID(uuidString: second)!, summary: "Shopping", status: .applied,
                                  decidedAt: Self.now, decidedBy: .user, verified: true,
                                  outcome: BatchOutcome(ops: [], undo: nil, autoApplyKinds: nil))
        try FileManager.default.createDirectory(at: dir.appending(path: "results"), withIntermediateDirectories: true)
        try BridgeCoding.encoder().encode(result).write(to: dir.appending(path: "results/\(second).json"))
        let decided = try json(await c.call("change_status", ["batchId": .string(second)]))
        XCTAssertEqual(decided["status"] as? String, "applied")
        let list = try json(await c.call("change_status", [:]))
        XCTAssertEqual((list["recent"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual((list["pending"] as? [Any])?.count, 0)
        let late = await c.call("withdraw_changes", ["batchId": .string(second)])
        XCTAssertTrue(errorText(late).contains("already decided"))
    }

    func test_undoOpsAreRefused_andAFailingOpShowsInThePreview() async throws {
        try writeSnapshot()
        let c = catalog()
        let refused = await c.call("propose_changes", [
            "summary": "x", "ops": [["op": "deleteCategory", "id": .string(UUID().uuidString)]]])
        XCTAssertTrue(errorText(refused).contains("isn't available"))

        let id = try await uncategorizedId(c)
        let out = try json(await c.call("propose_changes", [
            "summary": "x", "ops": [["op": "categorize", "txIds": [.string(id)], "category": "Nonexistent"]]]))
        XCTAssertEqual((out["ops"] as? [[String: Any]])?.first?["status"] as? String, "failed")
        XCTAssertTrue((out["onPhone"] as? String)?.contains("doesn't accept") ?? false)
    }

    func test_aStatementFileOnTheMac_travelsInsideTheBatch() async throws {
        try writeSnapshot()
        let c = catalog()
        let overview = try json(await c.call("overview", [:]))
        let accountId = try XCTUnwrap(((overview["data"] as? [String: Any])?["accounts"] as? [[String: Any]])?.first?["id"] as? String)
        let csv = dir.appending(path: "statement.csv")
        try """
        Type,Started Date,Completed Date,Description,Amount,Fee,Balance
        CARD_PAYMENT,2026-03-02 12:00:00,2026-03-03 10:00:00,SAMPLE CAFE,-6.50,0.00,-6.50
        CARD_PAYMENT,2026-03-04 18:00:00,2026-03-05 10:00:00,SAMPLE BOOKSHOP,-20.00,0.00,-26.50
        """.write(to: csv, atomically: true, encoding: .utf8)

        let out = try json(await c.call("propose_changes", [
            "summary": "Import the March statement",
            "ops": [["op": "importStatement", "accountId": .string(accountId), "csvPath": .string(csv.path)]]]))
        let op = try XCTUnwrap((out["ops"] as? [[String: Any]])?.first)
        XCTAssertEqual(op["status"] as? String, "applied", "\(op)")
        XCTAssertEqual((op["changes"] as? [[String: Any]])?.filter { $0["after"] as? String == "new row" }.count, 2)

        let missing = await c.call("propose_changes", [
            "summary": "x", "ops": [["op": "importStatement", "accountId": .string(accountId), "csvPath": "/nonexistent.csv"]]])
        XCTAssertTrue(errorText(missing).contains("Can't read the statement"))
    }

    func test_aFileOverTwoMegabytes_isRefusedWithoutBeingEmbedded() async throws {
        try writeSnapshot()
        let c = catalog()
        let accountId = Value.string(UUID().uuidString)
        let atCap = dir.appending(path: "at-cap.csv"), overCap = dir.appending(path: "over-cap.csv")
        try Data(repeating: 0x41, count: ToolCatalog.maxFileBytes).write(to: atCap)
        try Data(repeating: 0x41, count: ToolCatalog.maxFileBytes + 1).write(to: overCap)

        let tooBig = await c.call("propose_changes", [
            "summary": "x", "ops": [["op": "importStatement", "accountId": accountId, "csvPath": .string(overCap.path)]]])
        XCTAssertEqual(errorText(tooBig), "The statement at \(overCap.path) is over 2 MB: check it's the right file, or export a shorter period")

        // Read and embedded; the preview then fails on the unknown account.
        let fits = try json(await c.call("propose_changes", [
            "summary": "x", "ops": [["op": "importStatement", "accountId": accountId, "csvPath": .string(atCap.path)]]]))
        XCTAssertEqual((fits["ops"] as? [[String: Any]])?.first?["status"] as? String, "failed")
    }

    func test_fundPositions_perFundWithSwitchesAndTheBrokerCash() async throws {
        let ids = try writeFundSnapshot()
        let out = try json(await catalog().call("fund_positions", ["accountId": .string(ids.funds.uuidString)]))
        XCTAssertNotNil(out["asOf"])
        let data = try XCTUnwrap(out["data"] as? [String: Any])
        let funds = try XCTUnwrap(data["funds"] as? [[String: Any]])
        let held = try XCTUnwrap(funds.first { $0["isin"] as? String == fundB })
        XCTAssertEqual(held["held"] as? Bool, true)
        XCTAssertEqual(held["units"] as? Double, 6.125)
        XCTAssertEqual(held["costEur"] as? Double, 120)
        XCTAssertEqual(held["averagePriceEur"] as? Double, 19.5918)
        let sold = try XCTUnwrap(funds.first { $0["isin"] as? String == fundA })
        XCTAssertEqual(sold["held"] as? Bool, false)
        XCTAssertEqual(sold["realisedGainEur"] as? Double, 20)

        let pair = try XCTUnwrap((data["switches"] as? [[String: Any]])?.first)
        XCTAssertEqual((pair["sell"] as? [String: Any])?["isin"] as? String, fundA)
        XCTAssertEqual((pair["buy"] as? [String: Any])?["isin"] as? String, fundB)

        let cash = try XCTUnwrap(data["cash"] as? [String: Any])
        XCTAssertEqual(cash["currentEur"] as? Double, 150)
        XCTAssertEqual(cash["lowestEur"] as? Double, 150)
        XCTAssertEqual(cash["lowestOn"] as? String, "2030-01-20T00:00:00Z")
        let noAnchor = try json(await catalog().call("fund_positions", ["accountId": .string(ids.empty.uuidString)]))
        XCTAssertNil((noAnchor["data"] as? [String: Any])?["cash"])

        let missing = await catalog().call("fund_positions", [:])
        XCTAssertTrue(errorText(missing).contains("accountId is required"))
    }

    // A Trading 212 account: a deposit, 5 ZZA bought for 200.00, 2 sold for 90.00 (cost 80.00), a
    // dividend, and a reading of the 3 left at 135.00 with the 391.20 cash the history leaves. With
    // dollars, 100.00 is first converted to 107.84 dollars (fee 0.16 dollars, 0.15 at 1.08), which
    // at 1.10 leave 291.20 + 98.04 cash.
    private func writeStocksSnapshot(dollars: Bool = false) throws -> UUID {
        let schema = Schema(CoreModelSchema.allTypes)
        let ctx = ModelContext(try ModelContainer(for: schema, configurations: [
            ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)]))
        let group = AccountGroup(name: "Investments", kind: .investment)
        ctx.insert(group)
        let account = Account(group: group, externalId: "stocks", type: .broker, institution: "Example", name: "Stocks",
                              currency: "EUR", costBasisOpeningEur: 500, costBasisOpeningAt: Self.utcDay(2030, 1, 1),
                              liveValueSource: "t212")
        ctx.insert(account)
        for (kind, day, units, amount, id) in [
            (BrokerEventKind.deposit, Self.utcDay(2030, 1, 2), Decimal?.none, Decimal(500), "D1"),
            (.buy, Self.utcDay(2030, 1, 3), 5, -200, "B1"),
            (.sell, Self.utcDay(2030, 2, 1), 2, 90, "S1"),
            (.dividend, Self.utcDay(2030, 2, 15), nil, Decimal(string: "1.20")!, "V1"),
        ] {
            let key: String? = kind == .deposit ? nil : "ZZA"
            ctx.insert(BrokerEvent(
                id: CoreLogic.BrokerEvents.recordId(accountId: account.id, importKey: id), account: account,
                kind: kind.rawValue, occurredAt: day, instrumentKey: key, ticker: key, isin: key.map { _ in "ZZ0000000A00" },
                units: units, amount: amount, currency: "EUR", source: "statement", importKey: id))
        }
        if dollars {
            ctx.insert(BrokerEvent(
                id: CoreLogic.BrokerEvents.recordId(accountId: account.id, importKey: "C1"), account: account,
                kind: BrokerEventKind.conversion.rawValue, occurredAt: Self.utcDay(2030, 1, 4), amount: -100, currency: "EUR",
                fxRateUsed: Decimal(string: "1.08"), counterAmount: Decimal(string: "107.84"), counterCurrency: "USD",
                fee: Decimal(string: "-0.16"), feeCurrency: "USD", source: "statement", importKey: "C1"))
        }
        let cash = Decimal(string: dollars ? "389.24" : "391.20")!, total = cash + 135
        let takenAt = Self.utcDay(2030, 3, 1).addingTimeInterval(36_000)
        ctx.insert(PortfolioValuation(account: account, asOf: takenAt, marketValueEur: total, cashValueEur: cash, notes: "auto: t212"))
        try ctx.save()
        let reading = CoreLogic.T212Reading(
            takenAt: takenAt, summary: .init(total: total, cash: cash, invested: nil),
            positions: [.init(apiTicker: "ZZA_EQ", isin: "ZZ0000000A00", name: "Example A", currency: "EUR", quantity: 3,
                              averagePricePaid: nil, currentPrice: nil, currentValueEur: 135, totalCostEur: nil)])
        let snapshot = try BridgeExport.make(in: ctx, appState: .init(trading212Reading: reading), redact: true, now: Self.now)
        try BridgeCoding.encoder().encode(snapshot).write(to: dir.appending(path: "snapshot.json"))
        return account.id
    }

    func test_trading212Positions_stocksWalletsAndAPnLBreakdownThatAddsUp() async throws {
        let id = try writeStocksSnapshot()
        let out = try json(await catalog().call("trading212_positions",
                                                ["accountId": .string(id.uuidString), "instrumentKey": "ZZA"]))
        XCTAssertNotNil(out["asOf"])
        let data = try XCTUnwrap(out["data"] as? [String: Any])
        let stock = try XCTUnwrap((data["stocks"] as? [[String: Any]])?.first)
        XCTAssertEqual(stock["instrumentKey"] as? String, "ZZA")
        XCTAssertEqual(stock["units"] as? Double, 3)
        XCTAssertEqual(stock["costEur"] as? Double, 120)
        XCTAssertEqual(stock["valueEur"] as? Double, 135)
        XCTAssertEqual(stock["unrealisedEur"] as? Double, 15)
        XCTAssertEqual(stock["realisedEur"] as? Double, 10)
        XCTAssertEqual(stock["dividendsEur"] as? Double, 1.2)

        let wallet = try XCTUnwrap((data["wallets"] as? [[String: Any]])?.first)
        XCTAssertEqual(wallet["currency"] as? String, "EUR")
        XCTAssertEqual(wallet["balance"] as? Double, 391.2)

        // 15.00 unrealised + 10.00 realised + 1.20 dividends = 526.20 − 500.00.
        let breakdown = try XCTUnwrap(data["breakdown"] as? [String: Any])
        XCTAssertEqual(breakdown["mode"] as? String, "reading")
        XCTAssertEqual(breakdown["pnlEur"] as? Double, 26.2)
        XCTAssertEqual(breakdown["notExplainedEur"] as? Double, 0)
        XCTAssertEqual(breakdown["failing"] as? [String], [])

        let events = try XCTUnwrap(data["instrumentEvents"] as? [[String: Any]])
        XCTAssertEqual(events.map { $0["kind"] as? String }, ["buy", "sell", "dividend"])
        XCTAssertEqual(events[1]["realisedEur"] as? Double, 10)

        let missing = await catalog().call("trading212_positions", [:])
        XCTAssertTrue(errorText(missing).contains("accountId is required"))
    }

    // Dollar cash is valued at the ECB rate the server fetches: the last on or before the reading.
    func test_trading212Positions_valuesDollarCashAtTheFetchedECBRate_andSaysWhenTheFetchFails() async throws {
        let id = try writeStocksSnapshot(dollars: true)
        let published = [EcbRate(date: Self.utcDay(2030, 1, 6), currency: "USD", rate: Decimal(string: "1.25")!),
                         EcbRate(date: Self.utcDay(2030, 2, 28), currency: "USD", rate: Decimal(string: "1.10")!),
                         EcbRate(date: Self.utcDay(2030, 3, 4), currency: "USD", rate: Decimal(string: "1.40")!)]
        let out = try json(await catalog(ecbRates: { published }).call("trading212_positions", ["accountId": .string(id.uuidString)]))
        let data = try XCTUnwrap(out["data"] as? [String: Any])
        let usd = try XCTUnwrap((data["wallets"] as? [[String: Any]])?.first { $0["currency"] as? String == "USD" })
        XCTAssertEqual(usd["balance"] as? Double, 107.84)
        XCTAssertEqual(usd["balanceEur"] as? Double, 98.04)
        XCTAssertEqual(usd["rate"] as? Double, 1.1)
        XCTAssertEqual(usd["rateDate"] as? String, "2030-02-28T00:00:00Z")
        // 15.00 + 10.00 + 1.20 − 0.15 fee + (98.04 − 100.00 + 0.15) currency effect = 524.24 − 500.00.
        let breakdown = try XCTUnwrap(data["breakdown"] as? [String: Any], "\(data["breakdownProblem"] ?? "")")
        XCTAssertEqual(breakdown["currencyEffectEur"] as? Double, -1.81)
        XCTAssertEqual(breakdown["notExplainedEur"] as? Double, 0)
        XCTAssertEqual(breakdown["addsUp"] as? Bool, true)
        let rate = try XCTUnwrap((breakdown["rates"] as? [[String: Any]])?.first)
        XCTAssertEqual(rate["currency"] as? String, "USD")
        XCTAssertEqual(rate["date"] as? String, "2030-02-28T00:00:00Z")

        let offline = try json(await catalog(ecbRates: { throw URLError(.notConnectedToInternet) })
            .call("trading212_positions", ["accountId": .string(id.uuidString)]))
        let unvalued = try XCTUnwrap(offline["data"] as? [String: Any])
        XCTAssertNil(unvalued["breakdown"])
        let problem = try XCTUnwrap(unvalued["breakdownProblem"] as? String)
        XCTAssertTrue(problem.contains("Couldn't fetch the ECB's reference rates"), problem)
        XCTAssertTrue(problem.contains("No ECB reference rate for USD"), problem)
    }

    func test_fundOrderExportsOnTheMac_travelInsideTheBatch() async throws {
        let ids = try writeFundSnapshot()
        let orders = dir.appending(path: "orders.csv"), movements = dir.appending(path: "movements.csv")
        try """
        Fecha de la orden;ISIN;Importe estimado;Nº de participaciones;Estado
        20/03/2030;\(fundA);125.00 EUR;12,000;Finalizada
        20/02/2030;\(fundA);205.00 EUR;20,000;Finalizada
        15/02/2030;\(fundB);50.00 EUR;5,000;Finalizada
        20/01/2030;\(fundA);100.00 EUR;10,000;Finalizada
        """.write(to: orders, atomically: true, encoding: .utf8)
        try """
        Fecha de operación;Fecha de valor;Concepto;Importe;Divisa
        21/03/2030;21/03/2030;EXAMPLE FUND;125;EUR
        21/02/2030;21/02/2030;EXAMPLE FUND;-205;EUR
        16/02/2030;16/02/2030;EXAMPLE FUND;-50;EUR
        21/01/2030;21/01/2030;EXAMPLE FUND;-100;EUR
        """.write(to: movements, atomically: true, encoding: .utf8)
        func op(_ files: [String: Value]) -> Value {
            .object(["op": "importFundOrders", "accountId": .string(ids.empty.uuidString),
                     "heldUnits": .object([fundA: 18, fundB: 5])].merging(files) { $1 })
        }

        let byPath = try json(await catalog().call("propose_changes", [
            "summary": "Import the fund orders",
            "ops": [op(["ordersCsvPath": .string(orders.path), "movementsCsvPath": .string(movements.path)])]]))
        let shown = try XCTUnwrap((byPath["ops"] as? [[String: Any]])?.first)
        XCTAssertEqual(shown["status"] as? String, "applied", "\(shown)")
        XCTAssertTrue((shown["message"] as? String)?.contains("4 new") ?? false, "\(shown)")
        XCTAssertEqual(byPath["undoable"] as? Bool, true)

        let mixed = try json(await catalog().call("propose_changes", [
            "summary": "x", "ops": [op(["ordersCsv": .string(try String(contentsOf: orders, encoding: .utf8)),
                                        "movementsCsvPath": .string(movements.path)])]]))
        XCTAssertEqual((mixed["ops"] as? [[String: Any]])?.first?["status"] as? String, "applied")

        let refused = try json(await catalog().call("propose_changes", [
            "summary": "x", "ops": [op(["ordersCsvPath": .string(orders.path), "movementsCsvPath": .string(orders.path)])]]))
        let failed = try XCTUnwrap((refused["ops"] as? [[String: Any]])?.first)
        XCTAssertEqual(failed["status"] as? String, "failed")
        XCTAssertTrue((failed["message"] as? String)?.hasPrefix("Import refused: the cash-movements export's header") ?? false, "\(failed)")

        let missing = await catalog().call("propose_changes", [
            "summary": "x", "ops": [op(["ordersCsvPath": "/nonexistent.csv", "movementsCsvPath": .string(movements.path)])]])
        XCTAssertTrue(errorText(missing).contains("Can't read the orders export at /nonexistent.csv"))
    }

    // MARK: - Trading 212

    private func writeTrading212Snapshot() throws -> UUID {
        let schema = Schema(CoreModelSchema.allTypes)
        let ctx = ModelContext(try ModelContainer(for: schema, configurations: [
            ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)]))
        let group = AccountGroup(name: "Investments", kind: .investment)
        ctx.insert(group)
        let account = Account(group: group, externalId: "t212", type: .broker, institution: "Example", name: "Stocks",
                              currency: "EUR", liveValueSource: "t212")
        ctx.insert(account)
        try ctx.save()
        let snapshot = try BridgeExport.make(in: ctx, appState: .init(), redact: true, now: Self.now)
        try BridgeCoding.encoder().encode(snapshot).write(to: dir.appending(path: "snapshot.json"))
        return account.id
    }

    private let t212Header = "Action,Time (UTC),ISIN,Ticker,Name,Notes,ID,No. of shares,Price / share,Currency (Price / share),"
        + "Exchange rate,Result,Currency (Result),Total,Currency (Total),Total (Account CCY),Currency conversion from amount,"
        + "Currency (Currency conversion from amount),Currency conversion to amount,Currency (Currency conversion to amount),"
        + "Currency conversion fee,Currency (Currency conversion fee),Record Date"
    private let t212Deposit = "Deposit,2030-01-02 09:00:00+00:00,,,,,00000000-aaaa-4000-8000-000000000001,,,,,,,500.00,EUR,,,,,,,,"
    private let t212Buy = "Market buy,2030-01-03 14:30:15+00:00,ZZ00000000A1,ZZA,Example A Corp,,EOF0000000001,2.0000000000,"
        + "50.00,EUR,1.00,,,100.00,EUR,,,,,,,,"
    // A Friday conversion and Saturday interest in the USD wallet.
    private let t212ToUsd = "Currency conversion,2030-01-04 10:00:00+00:00,,,,100.00 EUR -> 108.00 USD,AB12CD3,,,,,,,0.00,USD,,"
        + "100.00,EUR,108.00,USD,0.00,USD,"
    private let t212Interest = "Interest on cash,2030-01-05 03:00:00+00:00,,,,,00000000-bbbb-4000-8000-000000000002,,,,,,,2.16,USD,,,,,,,,"

    // The ECB's history file: newest day first, no weekends. Invented rates.
    private let ecbXml = """
        <?xml version="1.0" encoding="UTF-8"?><gesmes:Envelope xmlns:gesmes="http://www.gesmes.org/xml/2002-08-01" \
        xmlns="http://www.ecb.int/vocabulary/2002-08-01/eurofxref"><gesmes:subject>Reference rates</gesmes:subject>\
        <Cube><Cube time="2030-01-07"><Cube currency="USD" rate="1.2"/></Cube>\
        <Cube time="2030-01-04"><Cube currency="USD" rate="1.08"/><Cube currency="GBP" rate="0.85"/></Cube>\
        <Cube time="2030-01-03"><Cube currency="USD" rate="1.1"/></Cube></Cube></gesmes:Envelope>
        """

    private func writeStatements() throws -> (first: URL, second: URL) {
        let first = dir.appending(path: "t212-a.csv"), second = dir.appending(path: "t212-b.csv")
        try [t212Header, t212Deposit, t212Buy].joined(separator: "\n").write(to: first, atomically: true, encoding: .utf8)
        try [t212Header, t212Buy, t212ToUsd, t212Interest].joined(separator: "\n")
            .write(to: second, atomically: true, encoding: .utf8)
        return (first, second)
    }

    private func proposeT212(_ c: ToolCatalog, _ account: UUID, _ paths: [URL], extra: [String: Value] = [:]) async
        -> CallTool.Result {
        await c.call("propose_changes", [
            "summary": "Import the Trading 212 history",
            "ops": [.object(["op": "importTrading212Statements", "accountId": .string(account.uuidString),
                             "csvPaths": .array(paths.map { .string($0.path) })].merging(extra) { $1 })]])
    }

    func test_trading212StatementsOnTheMac_travelWithTheECBRatesTheyNeed() async throws {
        let account = try writeTrading212Snapshot()
        let files = try writeStatements()
        let ecb = dir.appending(path: "eurofxref-hist.xml")
        try ecbXml.write(to: ecb, atomically: true, encoding: .utf8)
        let c = catalog()

        let out = try json(await proposeT212(c, account, [files.first, files.second], extra: ["ecbXmlPath": .string(ecb.path)]))
        let op = try XCTUnwrap((out["ops"] as? [[String: Any]])?.first)
        XCTAssertEqual(op["status"] as? String, "applied", "\(op)")
        let message = try XCTUnwrap(op["message"] as? String)
        XCTAssertTrue(message.hasPrefix("4 statement rows: 4 new, 0 already saved"), message)
        XCTAssertTrue(message.contains("USD 110.16, never negative"), message)
        XCTAssertTrue(message.contains("ECB rates: 2 used, published 2030-01-04, for rows on 2030-01-04 to 2030-01-05"), message)
        // Saturday takes Friday's rate: 2.16 ÷ 1.08.
        let changes = try XCTUnwrap(op["changes"] as? [[String: Any]])
        XCTAssertEqual(changes.first { ($0["label"] as? String) == "2030-01-05 · interest" }?["after"] as? String, "2.16 USD = 2 EUR")
        XCTAssertEqual(out["undoable"] as? Bool, true)

        // The rates ride in the batch, so the phone values each row as the preview did.
        let draftId = try XCTUnwrap(out["draftId"] as? String)
        let submitted = try json(await c.call("submit_changes", ["draftId": .string(draftId)]))
        let batchId = try XCTUnwrap(submitted["batchId"] as? String)
        let envelope = try BridgeCoding.decoder().decode(
            BridgeEnvelope.self, from: Data(contentsOf: dir.appending(path: "inbox/\(batchId).json")))
        let batch = try BridgeSigning.open(envelope, trusted: [BridgeSigning.keyId(key.publicKey): key.publicKey]).batch
        guard case .importTrading212Statements(_, let csvs, let rates)? = batch.ops.first else { return XCTFail("\(batch.ops)") }
        XCTAssertEqual(csvs.count, 2)
        XCTAssertEqual(rates, [.init(day: "2030-01-04", currency: "USD", rate: Decimal(string: "1.08")!, published: "2030-01-04"),
                               .init(day: "2030-01-05", currency: "USD", rate: Decimal(string: "1.08")!, published: "2030-01-04")])
    }

    // A file whose newest publication is Friday can't yet say Saturday's rate is Friday's: the phone's sync would wait
    // for Monday's, so the import does too, rather than store a rate a later file could change (D26).
    func test_trading212Rows_afterTheECBFilesNewestPublication_waitForIt() async throws {
        let account = try writeTrading212Snapshot()
        let files = try writeStatements()
        let ecb = dir.appending(path: "eurofxref-hist.xml")
        try ecbXml.replacingOccurrences(of: #"<Cube time="2030-01-07"><Cube currency="USD" rate="1.2"/></Cube>"#, with: "")
            .write(to: ecb, atomically: true, encoding: .utf8)

        let out = try json(await proposeT212(catalog(), account, [files.second], extra: ["ecbXmlPath": .string(ecb.path)]))
        let op = try XCTUnwrap((out["ops"] as? [[String: Any]])?.first)
        XCTAssertEqual(op["status"] as? String, "failed", "\(op)")
        let message = try XCTUnwrap(op["message"] as? String)
        XCTAssertTrue(message.contains("no ECB rate for 2030-01-05 USD: the ECB hasn't published on or after that day yet"),
                      message)
    }

    func test_trading212Rates_areFetchedOnlyWhenAForeignWalletNeedsThem() async throws {
        let account = try writeTrading212Snapshot()
        let files = try writeStatements()
        // Euros only: nothing is fetched, though the default fetcher would fail.
        let eurOnly = try json(await proposeT212(catalog(), account, [files.first]))
        XCTAssertEqual((eurOnly["ops"] as? [[String: Any]])?.first?["status"] as? String, "applied")

        let xml = ecbXml
        let fetched = try json(await proposeT212(catalog(ecbRates: { FX.parseEcbXml(xml) }), account, [files.second]))
        let op = try XCTUnwrap((fetched["ops"] as? [[String: Any]])?.first)
        XCTAssertEqual(op["status"] as? String, "applied", "\(op)")

        let unreachable = catalog(ecbRates: { throw URLError(.notConnectedToInternet) })
        let offline = errorText(await proposeT212(unreachable, account, [files.second]))
        XCTAssertTrue(offline.contains("Couldn't fetch the ECB") && offline.contains("ecbXmlPath"), offline)
        // A page that parses to no rates (an error page, say) is no fetch either.
        let empty = errorText(await proposeT212(catalog(ecbRates: { [] }), account, [files.second]))
        XCTAssertTrue(empty.contains("Couldn't fetch the ECB") && empty.contains("ecbXmlPath"), empty)

        let byHand = errorText(await proposeT212(catalog(), account, [files.second], extra: [
            "ecbRates": [["day": "2030-01-04", "currency": "USD", "rate": 1]]]))
        XCTAssertEqual(byHand, "ecbRates are the server's to fill from the ECB; leave them out")

        let missing = errorText(await proposeT212(catalog(), account, [dir.appending(path: "nonexistent.csv")]))
        XCTAssertTrue(missing.contains("Can't read the Trading 212 statement"), missing)
    }

    func test_investmentSettingsCanBeProposed_andUndone() async throws {
        let ids = try writeFundSnapshot()
        let account = Value.string(ids.funds.uuidString)
        let out = try json(await catalog().call("propose_changes", [
            "summary": "Correct the fund account's figures",
            "ops": [["op": "setBrokerCashAnchor", "accountId": account, "amountEur": 300, "at": "2030-01-01"],
                    ["op": "setCostBasisOpening", "accountId": account, "amountEur": 1000, "at": "2029-12-31"],
                    ["op": "setLiveSource", "accountId": account, "source": "funds"]]]))
        let ops = try XCTUnwrap(out["ops"] as? [[String: Any]])
        XCTAssertEqual(ops.compactMap { $0["status"] as? String }, ["applied", "applied", "applied"], "\(ops)")
        XCTAssertTrue((ops[0]["message"] as? String)?.contains("now 200 EUR") ?? false, "\(ops[0])")
        XCTAssertEqual(ops[2]["message"] as? String, "The phone values it from fund prices (EODHD)")
        XCTAssertEqual(out["undoable"] as? Bool, true)

        let refusals = try json(await catalog().call("propose_changes", [
            "summary": "x", "ops": [["op": "setLiveSource", "accountId": account, "source": "coingecko"],
                                    ["op": "setCostBasisOpening", "accountId": account, "amountEur": 1000]]]))
        let refused = try XCTUnwrap(refusals["ops"] as? [[String: Any]])
        XCTAssertEqual(refused.compactMap { $0["status"] as? String }, ["failed", "failed"])
        XCTAssertTrue((refused[0]["message"] as? String)?.contains(#""funds" (fund prices), "t212" (Trading 212) or null"#) ?? false,
                      "\(refused[0])")
        XCTAssertEqual(refused[1]["message"] as? String, "at is required when amountEur is set")
    }

    func test_whatThePhoneWillDo_followsItsSettingsAndPairing() async throws {
        let keyId = BridgeSigning.keyId(key.publicKey)
        try writeSnapshot(claude: .init(acceptsChanges: true, trustedKeyIds: [keyId],
                                        autoApply: [.createCategory, .categorizeUncategorized]))
        let paired = try await proposeShopping(catalog())["onPhone"] as? String ?? ""
        XCTAssertTrue(paired.hasPrefix("Applies automatically"), paired)

        try writeSnapshot(claude: .init(acceptsChanges: true, trustedKeyIds: [], autoApply: [.createCategory]))
        let unpaired = try await proposeShopping(catalog())["onPhone"] as? String ?? ""
        XCTAssertTrue(unpaired.contains("isn't paired") && unpaired.contains("categorizeUncategorized"), unpaired)

        let pairing = try json(await catalog().call("pairing_info", [:]))
        XCTAssertEqual(pairing["keyId"] as? String, keyId)
        XCTAssertEqual(pairing["pairedOnPhone"] as? Bool, false)
    }

    func test_overview_answersFromTheSnapshot_withItsTimestamp() async throws {
        try writeSnapshot()
        let out = try json(await catalog().call("overview", [:]))
        XCTAssertNotNil(out["asOf"])
        let data = try XCTUnwrap(out["data"] as? [String: Any])
        XCTAssertEqual(data["netWorth"] as? Double, 930)
        XCTAssertEqual(data["uncategorizedCount"] as? Int, 1)
    }

    func test_queryTransactions_bareToDateCoversTheWholeDay() async throws {
        try writeSnapshot()
        let dayOfLastRow = ISO8601DateFormatter().string(from: Self.now.addingTimeInterval(-86_400)).prefix(10)
        let out = try json(await catalog().call("query_transactions", ["to": .string(String(dayOfLastRow))]))
        let data = try XCTUnwrap(out["data"] as? [String: Any])
        XCTAssertEqual(data["total"] as? Int, 2)
        let uncategorized = try json(await catalog().call("query_transactions", ["uncategorized": true]))
        XCTAssertEqual((uncategorized["data"] as? [String: Any])?["total"] as? Int, 1)
    }

    func test_newSnapshotOnDisk_isPickedUp() async throws {
        try writeSnapshot()
        let c = catalog()
        let before = try json(await c.call("query_transactions", [:]))
        try await Task.sleep(for: .milliseconds(1100)) // file timestamps have one-second resolution on some volumes
        try writeSnapshot(extraRow: true)
        let after = try json(await c.call("query_transactions", [:]))
        XCTAssertEqual((before["data"] as? [String: Any])?["total"] as? Int, 2)
        XCTAssertEqual((after["data"] as? [String: Any])?["total"] as? Int, 3)
    }

    func test_errorsAreReadable() async throws {
        let missing = await catalog().call("overview", [:])
        XCTAssertEqual(missing.isError, true)
        guard case .text(let text, _, _)? = missing.content.first else { return XCTFail() }
        XCTAssertTrue(text.contains("Open Odyssey Finance on the iPhone"))

        try writeSnapshot()
        let bad = await catalog().call("payback_candidates", ["txId": "not-a-uuid"])
        XCTAssertEqual(bad.isError, true)
    }

    // The real binary over stdio, the way Claude Code talks to it.
    func test_stdioServer_listsToolsAndAnswersACall() async throws {
        try writeSnapshot()
        let binary = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "OdysseyMCP")
        let process = Process()
        process.executableURL = binary
        process.environment = ["ODYSSEY_BRIDGE_DIR": dir.path, "ODYSSEY_BRIDGE_KEY": "ephemeral"]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { process.terminate() }

        let messages = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"overview","arguments":{}}}"#,
        ]
        for m in messages { input.fileHandleForWriting.write(Data((m + "\n").utf8)) }

        var buffer = Data()
        var responses: [Int: [String: Any]] = [:]
        let deadline = Date().addingTimeInterval(20)
        while responses[3] == nil, Date() < deadline {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[..<newline]
                buffer = Data(buffer[buffer.index(after: newline)...])
                if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = obj["id"] as? Int {
                    responses[id] = obj
                }
            }
        }
        let server = (responses[1]?["result"] as? [String: Any])?["serverInfo"] as? [String: Any]
        XCTAssertEqual(server?["name"] as? String, "odyssey-finance")
        let tools = ((responses[2]?["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        XCTAssertEqual(tools?.count, ToolCatalog.tools.count)
        let call = responses[3]?["result"] as? [String: Any]
        XCTAssertNotEqual(call?["isError"] as? Bool, true)
        let text = ((call?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        XCTAssertTrue(text.contains("\"netWorth\":930"), text)
    }
}
