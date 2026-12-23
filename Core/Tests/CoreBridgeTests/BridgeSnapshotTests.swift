import XCTest
import SwiftData
@testable import CoreBridge
@testable import CoreLogic
@testable import CoreModel
@testable import CoreSync

@MainActor
final class BridgeSnapshotTests: XCTestCase {
    private func export(_ ctx: ModelContext, redact: Bool) throws -> BridgeSnapshot {
        try BridgeExport.make(in: ctx, appState: BridgeFixture.appState, redact: redact, now: BridgeFixture.now)
    }

    func test_unredactedExport_rebuildsAnIdenticalStore() throws {
        let f = try BridgeFixture()
        let original = try export(f.ctx, redact: false)
        XCTAssertEqual(original.fundTrades?.count, 3)
        XCTAssertEqual(original.fundTrades?.filter { $0.switchGroupId != nil }.count, 2)
        XCTAssertEqual(original.accounts.first { $0.id == f.broker.id }?.brokerCashAnchorEur, 250)
        XCTAssertEqual(original.brokerEvents?.count, 2)
        XCTAssertTrue(original.brokerEvents?.allSatisfy { $0.accountId == f.broker.id } ?? false)
        let replica = try BridgeReplica(original)
        XCTAssertEqual(try export(replica.context, redact: false).normalized(), original.normalized())
    }

    func test_exportOnABackgroundContext_matchesTheMainOne() async throws {
        let f = try BridgeFixture()
        try f.ctx.save()
        let expected = try export(f.ctx, redact: true).normalized()
        let container = f.ctx.container, state = BridgeFixture.appState, now = BridgeFixture.now
        let built = try await Task.detached {
            try BridgeExport.make(in: ModelContext(container), appState: state, redact: true, now: now)
        }.value
        XCTAssertEqual(built.normalized(), expected)
    }

    func test_brokerEvents_keepTenDecimalUnitsThroughJSONAndReplica() throws {
        let f = try BridgeFixture()
        let data = try BridgeCoding.encoder().encode(export(f.ctx, redact: true))
        let decoded = try BridgeCoding.decoder().decode(BridgeSnapshot.self, from: data)
        let replica = try BridgeReplica(decoded)
        let units = try replica.context.fetch(FetchDescriptor<BrokerEvent>()).compactMap(\.units)
        XCTAssertEqual(units, [Decimal(string: "0.1234567891")!])
    }

    func test_snapshotWithoutBrokerEvents_stillDecodes_andLoadsNone() throws {
        let f = try BridgeFixture()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(
            with: BridgeCoding.encoder().encode(export(f.ctx, redact: true))) as? [String: Any])
        XCTAssertNotNil(json["brokerEvents"])
        json["brokerEvents"] = nil
        let old = try BridgeCoding.decoder().decode(BridgeSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.brokerEvents)
        XCTAssertEqual(old.fundTrades?.count, 3)
        XCTAssertEqual(try BridgeReplica(old).context.fetchCount(FetchDescriptor<BrokerEvent>()), 0)
    }

    func test_snapshotWithoutFundTrades_stillDecodes_andLoadsNone() throws {
        let f = try BridgeFixture()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(
            with: BridgeCoding.encoder().encode(export(f.ctx, redact: true))) as? [String: Any])
        json["fundTrades"] = nil
        let old = try BridgeCoding.decoder().decode(BridgeSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.fundTrades)
        XCTAssertEqual(try BridgeReplica(old).context.fetchCount(FetchDescriptor<FundTrade>()), 0)
    }

    func test_snapshot_survivesJSON() throws {
        let f = try BridgeFixture()
        let snapshot = try export(f.ctx, redact: true)
        let data = try BridgeCoding.encoder().encode(snapshot)
        XCTAssertEqual(try BridgeCoding.decoder().decode(BridgeSnapshot.self, from: data), snapshot)
    }

    func test_redactedExport_dropsSecretsAndBankPayloads_keepsWhatLogicReads() throws {
        let f = try BridgeFixture()
        let s = try export(f.ctx, redact: true)

        let connection = try XCTUnwrap(s.connections.first)
        XCTAssertNil(connection.sessionId)
        XCTAssertNil(connection.accessTokenEnc)
        XCTAssertNil(connection.refreshTokenEnc)
        XCTAssertNotNil(connection.metadataJSON)

        let bankRow = try XCTUnwrap(s.transactions.first { $0.id == f.bankRow.id })
        XCTAssertNil(bankRow.rawJSON)
        XCTAssertEqual(s.bankDetails, [BankDetail(
            txId: f.bankRow.id, code: "CARD_PAYMENT", codeDescription: "Card payment",
            creditor: "SAMPLE MARKET", debtor: nil)])

        XCTAssertNotNil(s.transactions.first { $0.id == f.splitLeg.id }?.rawJSON, "split marker is read by Automations.splitSource")
        XCTAssertNotNil(s.accounts.first { $0.id == f.card.id }?.metadataJSON, "feedSince is read by TransferRoutes.createMirror")
        XCTAssertTrue(s.syncRuns.allSatisfy { $0.rawJSON == nil })
        XCTAssertTrue(s.redacted)
    }

    func test_replicaFromRedactedFile_keepsSplitSourceAndRelationships() throws {
        let f = try BridgeFixture()
        let replica = try BridgeReplica(try export(f.ctx, redact: true))
        let ctx = replica.context

        let leg = try XCTUnwrap(ModelSnapshots.find(transaction: f.splitLeg.id, in: ctx))
        XCTAssertEqual(try CoreLogic.Automations.splitSource(of: leg, in: ctx), "arrival-1")

        let mirror = try XCTUnwrap(ctx.fetch(FetchDescriptor<Transaction>()).first { $0.routedFromTx != nil })
        XCTAssertEqual(mirror.routedFromTx?.id, f.mirroredSource.id)
        XCTAssertEqual(mirror.account?.id, f.card.id)
        XCTAssertEqual(ModelSnapshots.find(category: f.restaurants.id, in: ctx)?.parent?.name, "Food")

        let group = try XCTUnwrap(ctx.fetch(FetchDescriptor<SharedExpenseGroup>()).first)
        XCTAssertEqual(group.primaryTx?.transactionDescription, "GROUP DINNER")
        XCTAssertEqual(group.members.count, 2)
        XCTAssertTrue(try ctx.fetch(FetchDescriptor<TransferGroup>()).allSatisfy { $0.transactions.count == 2 })
    }

    func test_replica_givesTheSameBalancesAndCashFlowAsTheStore() throws {
        let f = try BridgeFixture()
        let replica = try BridgeReplica(try export(f.ctx, redact: true))
        let cycle = BridgeFixture.appState.cycle

        func figures(_ ctx: ModelContext) throws -> ([UUID: Decimal], [CoreLogic.Dashboard.MonthlyFlow], [CoreLogic.Dashboard.CategorySpend]) {
            let accounts = try ctx.fetch(FetchDescriptor<Account>())
            let ids = Set(accounts.map(\.id))
            return (
                try CoreLogic.Accounts.displayBalancesEur(accounts, in: ctx),
                try CoreLogic.Dashboard.monthlyCashFlow(
                    months: 3, accountIds: ids, incomeAccountIds: CoreLogic.Dashboard.incomeAccountIds(from: accounts),
                    now: BridgeFixture.now, cycle: cycle, in: ctx),
                try CoreLogic.Dashboard.categoryBreakdown(accountIds: ids, now: BridgeFixture.now, cycle: cycle, in: ctx)
            )
        }
        let source = try figures(f.ctx)
        let copy = try figures(replica.context)
        XCTAssertEqual(source.0, copy.0)
        XCTAssertEqual(source.1, copy.1)
        XCTAssertEqual(source.2, copy.2)
        XCTAssertEqual(source.0[f.usd.id], 80, "110 USD opening at 1.10, less a 20 EUR row: needs the exported FX rate")
    }

    func test_replicaLoad_scalesToSeveralYearsOfRows() throws {
        let ctx = try BridgeFixture.makeContext()
        let account = Account(externalId: "a", type: .bank, institution: "Example", name: "Bulk", currency: "EUR")
        let category = CoreModel.Category(name: "Bulk")
        ctx.insert(account); ctx.insert(category)
        for i in 0..<5_000 {
            ctx.insert(Transaction(
                account: account, externalId: "bulk-\(i)", bookedAt: BridgeFixture.day(-i / 5),
                amount: -10, currency: "EUR", amountEur: -10, direction: .debit,
                description: "ROW \(i)", category: i.isMultiple(of: 3) ? category : nil))
        }
        try ctx.save()
        let snapshot = try export(ctx, redact: true)

        let start = Date()
        let replica = try BridgeReplica(snapshot)
        let elapsed = Date().timeIntervalSince(start)
        print("[bridge] replica load of 5000 rows: \(String(format: "%.2f", elapsed))s")
        XCTAssertEqual(try replica.context.fetchCount(FetchDescriptor<Transaction>()), 5_000)
        XCTAssertLessThan(elapsed, 10)
    }

    func test_appStateWithoutClaudeSettings_stillDecodes() throws {
        let old = #"{"cycleStartDay":20,"cycleStartsEarlyOnWeekends":true,"automation":{"recurringEnabled":false,"recurringMuted":[],"recurringDeclined":[],"recurringPins":[],"pensionEnabled":false,"pensionDeclinedArrivals":[]}}"#
        let state = try BridgeCoding.decoder().decode(BridgeAppState.self, from: Data(old.utf8))
        XCTAssertEqual(state.cycleStartDay, 20)
        XCTAssertNil(state.claude)
        XCTAssertNil(state.cycleOneOffStarts)
        XCTAssertNil(state.trading212Reading)
    }

    func test_appState_carriesTheTrading212ReadingWithTenDecimalUnits() throws {
        let reading = CoreLogic.T212Reading(
            takenAt: BridgeFixture.now, summary: .init(total: Decimal(string: "120.50")!, cash: 20, invested: 100),
            positions: [.init(apiTicker: "ZZA_US_EQ", isin: "ZZ0000000A00", name: "Example A", currency: "USD",
                              quantity: Decimal(string: "1.2345678901")!, averagePricePaid: Decimal(string: "80.1"),
                              currentPrice: Decimal(string: "88.25"), currentValueEur: Decimal(string: "100.50")!,
                              totalCostEur: 90)])
        let state = BridgeAppState(trading212Reading: reading)
        let decoded = try BridgeCoding.decoder().decode(BridgeAppState.self, from: BridgeCoding.encoder().encode(state))
        XCTAssertEqual(decoded.trading212Reading, reading)
    }

    func test_appStateCycle_includesOneOffStarts() throws {
        let start = Date(timeIntervalSince1970: 1_773_273_600) // 12 Mar 2026, 00:00 UTC
        let state = BridgeAppState(cycleStartDay: 20, cycleOneOffStarts: [start])
        let decoded = try BridgeCoding.decoder().decode(BridgeAppState.self, from: BridgeCoding.encoder().encode(state))
        XCTAssertEqual(CoreLogic.Dashboard.cycleStart(start.addingTimeInterval(86_400), cycle: decoded.cycle), start)
    }

    // MARK: - rewrite only on change

    private func written(_ s: BridgeSnapshot) throws -> BridgeSnapshot {
        try BridgeCoding.decoder().decode(BridgeSnapshot.self, from: BridgeCoding.encoder().encode(s))
    }

    func test_needsWrite_noFile_writes() throws {
        let f = try BridgeFixture()
        XCTAssertTrue(try export(f.ctx, redact: true).needsWrite(over: nil))
    }

    func test_needsWrite_sameDataMinutesLater_skipsEvenInAnotherOrder() throws {
        let f = try BridgeFixture()
        let old = try written(export(f.ctx, redact: true))
        var new = try BridgeExport.make(in: f.ctx, appState: BridgeFixture.appState, redact: true,
                                        now: BridgeFixture.now.addingTimeInterval(10 * 60))
        new.transactions.reverse()
        new.accounts.reverse()
        XCTAssertFalse(new.needsWrite(over: old))
    }

    func test_needsWrite_sameDataAfterAnHour_writes() throws {
        let f = try BridgeFixture()
        let old = try written(export(f.ctx, redact: true))
        let new = try BridgeExport.make(in: f.ctx, appState: BridgeFixture.appState, redact: true,
                                        now: BridgeFixture.now.addingTimeInterval(BridgeSnapshot.unchangedRewriteInterval))
        XCTAssertTrue(new.needsWrite(over: old))
    }

    func test_needsWrite_changedRowOrSetting_writes() throws {
        let f = try BridgeFixture()
        let old = try written(export(f.ctx, redact: true))

        f.bankRow.category = f.restaurants
        try f.ctx.save()
        XCTAssertTrue(try export(f.ctx, redact: true).needsWrite(over: old))

        f.bankRow.category = f.groceries
        try f.ctx.save()
        var settings = BridgeFixture.appState
        settings.cycleStartDay = 1
        let new = try BridgeExport.make(in: f.ctx, appState: settings, redact: true, now: BridgeFixture.now)
        XCTAssertTrue(new.needsWrite(over: old))
    }

    // The phone hands the snapshot the cache's published reading: a refresh that read the same
    // figures later the same day leaves the file alone, one that read new figures rewrites it.
    func test_needsWrite_aTrading212ReadingRepeatedTheSameDay_skips() throws {
        let f = try BridgeFixture()
        func reading(_ minutes: Double, value: Decimal) -> CoreLogic.T212Reading {
            CoreLogic.T212Reading(
                takenAt: BridgeFixture.now.addingTimeInterval(minutes * 60), summary: .init(total: value + 5, cash: 5, invested: value),
                positions: [.init(apiTicker: "ZZA_US_EQ", isin: "ZZ0000000A00", name: "Example A", currency: "USD",
                                  quantity: Decimal(string: "1.2345678901")!, averagePricePaid: nil, currentPrice: nil,
                                  currentValueEur: value, totalCostEur: nil)])
        }
        func snapshot(_ cache: CoreLogic.Trading212Cache, minutes: Double) throws -> BridgeSnapshot {
            var state = BridgeFixture.appState
            state.trading212Reading = cache.published
            return try BridgeExport.make(in: f.ctx, appState: state, redact: true,
                                         now: BridgeFixture.now.addingTimeInterval(minutes * 60))
        }
        var cache = CoreLogic.Trading212Cache()
        cache.add(reading(0, value: 100))
        let old = try written(snapshot(cache, minutes: 0))

        cache.add(reading(15, value: 100))
        XCTAssertFalse(try snapshot(cache, minutes: 15).needsWrite(over: old))
        cache.add(reading(30, value: 101))
        XCTAssertTrue(try snapshot(cache, minutes: 30).needsWrite(over: old))
    }
}
