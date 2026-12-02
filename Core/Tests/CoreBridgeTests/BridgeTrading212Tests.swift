import XCTest
import SwiftData
import CryptoKit
@testable import CoreBridge
@testable import CoreLogic
@testable import CoreModel

// Trading 212 statement imports through the bridge. Invented tickers, ids and amounts only.
@MainActor
final class BridgeTrading212Tests: XCTestCase {
    private typealias B = CoreLogic.BrokerEvents
    private let now = BridgeFixture.utcDay(2030, 4, 1)

    private func d(_ s: String) -> Decimal { Decimal(string: s)! }

    private let header = "Action,Time (UTC),ISIN,Ticker,Name,Notes,ID,No. of shares,Price / share,Currency (Price / share),"
        + "Exchange rate,Result,Currency (Result),Total,Currency (Total),Total (Account CCY),Currency conversion from amount,"
        + "Currency (Currency conversion from amount),Currency conversion to amount,Currency (Currency conversion to amount),"
        + "Currency conversion fee,Currency (Currency conversion fee),Record Date"
    private let deposit = "Deposit,2030-01-02 09:00:00+00:00,,,,Bank Transfer,00000000-aaaa-4000-8000-000000000001,,,,,,,500.00,EUR,,,,,,,,"
    private let buy = "Market buy,2030-01-03 14:30:15+00:00,ZZ00000000A1,ZZA,Example A Corp,,EOF0000000001,2.0000000000,"
        + "50.00,EUR,1.00,,,100.00,EUR,,,,,,,,"
    private let toUsd = "Currency conversion,2030-01-04 10:00:00+00:00,,,,100.00 EUR -> 108.00 USD,AB12CD3,,,,,,,-0.16,USD,,"
        + "100.00,EUR,108.00,USD,-0.16,USD,"
    private let buyUsd = "Market buy,2030-01-04 15:00:00+00:00,ZZ00000000B2,ZZB,Example B Inc,,EOF0000000002,1.0000000000,"
        + "107.84,USD,1.0,,,107.84,USD,,,,,,,,"
    private let rates = [B.DayRate(day: "2030-01-04", currency: "USD", rate: Decimal(string: "1.08")!)]

    private var first: String { [header, deposit, buy].joined(separator: "\n") }
    private var full: String { [header, deposit, buy, toUsd, buyUsd].joined(separator: "\n") }

    private struct Store {
        let ctx: ModelContext
        let stocks: Account
        let funds: Account
    }

    private func store() throws -> Store {
        let ctx = try BridgeFixture.makeContext()
        let invest = AccountGroup(name: "Investments", kind: .investment)
        let space = AccountSpace(name: "Personal", isDefault: true)
        ctx.insert(invest)
        ctx.insert(space)
        let stocks = Account(group: invest, space: space, externalId: "t212", type: .broker, institution: "Example",
                             name: "Stocks", currency: "EUR", costBasisOpeningEur: 500,
                             costBasisOpeningAt: BridgeFixture.utcDay(2030, 1, 1), liveValueSource: "t212")
        let funds = Account(group: invest, space: space, externalId: "funds", type: .broker, institution: "Example",
                            name: "Funds", currency: "EUR")
        ctx.insert(stocks)
        ctx.insert(funds)
        try ctx.save()
        return Store(ctx: ctx, stocks: stocks, funds: funds)
    }

    private func importOp(_ csvs: [String], _ rates: [B.DayRate], into account: Account) -> BridgeOp {
        .importTrading212Statements(accountId: account.id, csvs: csvs, ecbRates: rates)
    }

    private func run(_ ops: [BridgeOp], _ s: Store) -> BatchOutcome {
        BridgeExecutor.run(BridgeBatch(summary: "test", ops: ops), in: s.ctx, now: now)
    }

    private func replica(_ s: Store) throws -> BridgeReplica {
        try BridgeReplica(BridgeExport.make(in: s.ctx, appState: .init(), redact: true, now: now))
    }

    private func events(_ s: Store) throws -> [BrokerEvent] {
        try s.ctx.fetch(FetchDescriptor<BrokerEvent>()).sorted { $0.importKey < $1.importKey }
    }

    // MARK: - Coding

    func test_theOpsDecodeFromTheJSONTheServerWrites_andRoundTrip() throws {
        let id = "6F9619FF-8B86-D011-B42D-00CF4FC964FF"
        let json = #"""
        [{"op":"importTrading212Statements","accountId":"\#(id)","csvs":["a","b"],
          "ecbRates":[{"day":"2030-01-04","currency":"USD","rate":1.0907}]},
         {"op":"importTrading212Statements","accountId":"\#(id)","csvs":["a"]}]
        """#
        let ops = try JSONDecoder().decode([BridgeOp].self, from: Data(json.utf8))
        let account = try XCTUnwrap(UUID(uuidString: id))
        XCTAssertEqual(ops, [
            .importTrading212Statements(accountId: account, csvs: ["a", "b"],
                                        ecbRates: [.init(day: "2030-01-04", currency: "USD", rate: d("1.0907"))]),
            .importTrading212Statements(accountId: account, csvs: ["a"], ecbRates: []),
        ])
        XCTAssertThrowsError(try JSONDecoder().decode([BridgeOp].self, from: Data(
            #"[{"op":"importTrading212Statements","accountId":"\#(id)","csvPaths":["/tmp/a.csv"]}]"#.utf8)),
            "paths are the server's to read; the phone only takes the text")

        let import212 = try XCTUnwrap(ops.first)
        XCTAssertTrue(import212.isUndoable)
        XCTAssertFalse(import212.isUndoOnly)
        XCTAssertNil(import212.autoApplyKind, "always reviewed with Face ID")
        let undo = BridgeOp.deleteBrokerEvents(ids: [UUID()])
        XCTAssertTrue(undo.isUndoOnly)
        let batch = BridgeBatch(summary: "all", ops: ops + [undo])
        XCTAssertEqual(try BridgeCoding.decoder().decode(BridgeBatch.self, from: BridgeCoding.encoder().encode(batch)), batch)
    }

    func test_theUndoOp_neverComesThroughTheInbox_signedOrNot() throws {
        let key = P256.Signing.PrivateKey()
        let trusted = [BridgeSigning.keyId(key.publicKey): key.publicKey]
        let batch = BridgeBatch(summary: "", ops: [.deleteBrokerEvents(ids: [UUID()])])
        for signer: P256.Signing.PrivateKey? in [key, nil] {
            XCTAssertThrowsError(try BridgeSigning.open(BridgeSigning.seal(batch, with: signer), trusted: trusted)) {
                XCTAssertEqual($0 as? BridgeEnvelopeError, .undoOnlyOp("deleteBrokerEvents"))
            }
        }
    }

    // MARK: - Import

    func test_thePreviewOnTheReplica_isWhatApplyingDoes_aReplayChangesNothing_andUndoRemovesOnlyWhatItAdded() throws {
        let s = try store()
        XCTAssertEqual(run([importOp([first], [], into: s.stocks)], s).ops.map(\.status), [.applied])
        let savedBefore = try events(s).map(\.id)
        let op = importOp([first, full], rates, into: s.stocks)

        let preview = try replica(s).preview(BridgeBatch(summary: "", ops: [op]), now: now)
        let shown = try XCTUnwrap(preview.outcome.ops.first)
        XCTAssertEqual(shown.status, .applied, shown.message)
        XCTAssertTrue(shown.message.hasPrefix("4 statement rows: 2 new, 2 already saved"), shown.message)
        XCTAssertTrue(shown.message.contains("EUR 300, never negative"), shown.message)
        XCTAssertTrue(shown.message.contains("USD 0, never negative"), shown.message)
        XCTAssertTrue(shown.message.contains("units never negative"), shown.message)
        XCTAssertTrue(shown.message.contains("statement net paid in 500 EUR; the app's cost basis 500 EUR"), shown.message)
        XCTAssertTrue(shown.message.contains("ECB rates: 1 used, published 2030-01-04, for rows on 2030-01-04"), shown.message)
        XCTAssertEqual(shown.changes.first { $0.label == "2030-01-04 · buy ZZB · 1 units" }?.after, "-107.84 USD = -99.85 EUR")
        XCTAssertEqual(shown.changes.first { $0.label == "2030-01-04 · conversion" }?.after, "-100 EUR → 107.84 USD")
        XCTAssertEqual(shown.changes.first { $0.label == "ZZB units" }?.after, "1")
        let held = try XCTUnwrap(shown.changes.first { $0.label == "ZZA units" }, "every held position is listed")
        XCTAssertNil(held.before, "only moved units show what they were")
        XCTAssertEqual(held.after, "2")
        XCTAssertNil(preview.outcome.autoApplyKinds)
        XCTAssertEqual(try events(s).map(\.id), savedBefore, "a preview must not touch the real store")

        // Ids derive from the account and the row, so the replica's match the store's.
        let applied = run([op], s)
        XCTAssertEqual(applied.ops.first?.status, .applied)
        XCTAssertEqual(applied.ops.first?.changes, shown.changes)
        XCTAssertEqual(applied.ops.first?.message, shown.message)
        XCTAssertEqual(try events(s).count, 4)
        let replay = run([op], s)
        XCTAssertEqual(replay.ops.first?.status, .skipped)
        XCTAssertTrue(replay.ops.first?.message.hasPrefix("4 statement rows: 0 new, 4 already saved") ?? false)

        let undo = try BridgeCoding.decoder().decode([BridgeOp].self, from: BridgeCoding.encoder().encode(XCTUnwrap(applied.undo)))
        let reverted = run(undo, s)
        XCTAssertEqual(reverted.ops.map(\.status), [.applied], "\(reverted.ops)")
        XCTAssertEqual(reverted.ops.first?.changes.count, 2)
        XCTAssertEqual(try events(s).map(\.id), savedBefore)

        // Imported again, the removed rows come back once, with the same ids.
        let again = run([op], s)
        XCTAssertEqual(again.ops.first?.changes, shown.changes)
        XCTAssertEqual(Set(try events(s).map(\.id)).count, 4)
    }

    func test_refusalsSayWhy_andWriteNothing() throws {
        let s = try store()
        func refusal(_ op: BridgeOp) throws -> String {
            let outcome = run([op], s)
            XCTAssertEqual(outcome.ops.first?.status, .failed)
            XCTAssertTrue(try events(s).isEmpty)
            return try XCTUnwrap(outcome.ops.first?.message)
        }
        XCTAssertEqual(try refusal(importOp([full], [], into: s.stocks)),
                       "Import refused: no ECB rate for 2030-01-04 USD: the ECB hasn't published on or after that day yet, or "
                           + "published none in the week up to it; propose the import again once it has, so the server embeds "
                           + "the rate, with a current ECB file if one was named")
        XCTAssertEqual(try refusal(importOp([full], rates, into: s.funds)),
                       "Import refused: Funds isn't valued from Trading 212: set its live source to t212 first")
        XCTAssertEqual(try refusal(importOp([header + "\nSpin-off,2030-01-02 09:00:00+00:00,,,,,X1,,,,,,,1.00,EUR,,,,,,,,"], [],
                                            into: s.stocks)),
                       "Import refused: statement 1, line 2: Spin-off isn't an action this app knows")

        // And a fund-order import says why it won't go on the Trading 212 account.
        let funds = run([.importFundOrders(accountId: s.stocks.id, ordersCsv: "", movementsCsv: "", heldUnits: [:])], s)
        XCTAssertTrue(funds.ops.first?.message.contains("Stocks is valued from Trading 212") ?? false, "\(funds.ops)")
    }

    func test_thePreviewNamesFeesKeyedToNoKnownInstrument() throws {
        let s = try store()
        let fee = "ADR Fee,2030-01-21 12:00:00+00:00,,Unknown Co,,,,1.0000000000,0.03,USD,0.92,,,-0.03,USD,-0.02,,,,,,,"
        let known = run([importOp([full], rates, into: s.stocks)], s)
        XCTAssertTrue(known.ops.first?.message.contains("every fee keyed to a known instrument") ?? false, "\(known.ops)")
        let outcome = run([importOp([[header, fee].joined(separator: "\n")], [], into: s.stocks)], s)
        XCTAssertTrue(outcome.ops.first?.message.contains("fees keyed to no known instrument: 1 (Unknown Co)") ?? false,
                      "\(outcome.ops)")
    }

    func test_deleteBrokerEvents_refusesIdsThatAreGone() throws {
        let s = try store()
        let outcome = run([.deleteBrokerEvents(ids: [UUID(uuidString: "00000000-0000-4000-8000-000000000009")!])], s)
        XCTAssertEqual(outcome.ops.first?.status, .failed)
        XCTAssertEqual(outcome.ops.first?.message, "Not found: broker events 00000000-0000-4000-8000-000000000009")
    }
}
