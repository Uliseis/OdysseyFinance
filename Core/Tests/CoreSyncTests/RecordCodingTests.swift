import XCTest
import Foundation
import CloudKit
@testable import CoreModel
@testable import CoreSync

final class RecordCodingTests: XCTestCase {

    func test_connection_roundTrip() throws {
        let snap = Build.connection()
        let record = RecordCoding.encode(snap)
        XCTAssertEqual(record.recordType, RecordType.connection)
        XCTAssertEqual(record.recordID.recordName, snap.id.uuidString)
        let decoded = try RecordCoding.decodeConnection(record)
        XCTAssertEqual(decoded, snap)
    }

    // Regression: every encoded record must live in the custom sync zone, not CloudKit's
    // _defaultZone. A record built in the wrong zone mismatches its pending change and is
    // pushed to the default zone (records "vanish" from the custom zone, then collide).
    func test_encode_recordsLandInSyncZone() throws {
        let records: [CKRecord] = [
            RecordCoding.encode(Build.connection()),
            RecordCoding.encode(Build.accountGroup()),
            RecordCoding.encode(Build.accountSpace()),
            RecordCoding.encode(Build.account()),
        ]
        for record in records {
            XCTAssertEqual(record.recordID.zoneID, SyncZone.id,
                           "\(record.recordType) must be encoded into the \(SyncZone.zoneName) zone")
            XCTAssertNotEqual(record.recordID.zoneID, CKRecordZone.ID(
                zoneName: CKRecordZone.ID.defaultZoneName, ownerName: CKCurrentUserDefaultName))
        }
    }

    func test_accountGroup_roundTrip() throws {
        let snap = Build.accountGroup()
        let record = RecordCoding.encode(snap)
        let decoded = try RecordCoding.decodeAccountGroup(record)
        XCTAssertEqual(decoded, snap)
    }

    func test_accountSpace_roundTrip() throws {
        let snap = Build.accountSpace()
        let record = RecordCoding.encode(snap)
        let decoded = try RecordCoding.decodeAccountSpace(record)
        XCTAssertEqual(decoded, snap)
        XCTAssertEqual(decoded.isBusiness, true)
    }

    // A space pushed before the business switch existed.
    func test_accountSpaceRecordWithoutBusiness_decodesAsNil() throws {
        let record = RecordCoding.encode(Build.accountSpace())
        record["isBusiness"] = nil
        XCTAssertNil(try RecordCoding.decodeAccountSpace(record).isBusiness)
    }

    func test_account_roundTrip() throws {
        let snap = Build.account()
        let record = RecordCoding.encode(snap)
        let decoded = try RecordCoding.decodeAccount(record)
        XCTAssertEqual(decoded, snap)
    }

    // Records written before the broker cash anchor existed carry neither key.
    func test_account_recordWithoutBrokerCashAnchor_decodesAsNil() throws {
        let snap = Build.account()
        let record = RecordCoding.encode(snap)
        record["brokerCashAnchorEur"] = nil
        record["brokerCashAnchorAt"] = nil
        let decoded = try RecordCoding.decodeAccount(record)
        XCTAssertNil(decoded.brokerCashAnchorEur)
        XCTAssertNil(decoded.brokerCashAnchorAt)
        XCTAssertEqual(decoded.costBasisOpeningEur, snap.costBasisOpeningEur)
        XCTAssertEqual(decoded.clock, snap.clock)
    }

    func test_account_decimalPreservesPrecision() throws {
        let snap = AccountSnapshot(
            id: UUID(),
            externalId: "EXT", type: .bank,
            institution: "B", name: "N", currency: "EUR",
            balance: Decimal(string: "9999999999.9999")!,
            archived: false, excluded: false,
            createdAt: Build.epoch, clock: Build.epoch
        )
        let record = RecordCoding.encode(snap)
        let decoded = try RecordCoding.decodeAccount(record)
        XCTAssertEqual(decoded.balance, snap.balance)
    }

    func test_category_roundTrip() throws {
        let snap = Build.category()
        let record = RecordCoding.encode(snap)
        let decoded = try RecordCoding.decodeCategory(record)
        XCTAssertEqual(decoded, snap)
    }

    // A category pushed before business categories existed.
    func test_categoryRecordWithoutBusiness_decodesAsNil() throws {
        let record = RecordCoding.encode(Build.category())
        record["isBusiness"] = nil
        XCTAssertNil(try RecordCoding.decodeCategory(record).isBusiness)
    }

    func test_categoryRule_roundTrip() throws {
        let snap = Build.categoryRule()
        let record = RecordCoding.encode(snap)
        let decoded = try RecordCoding.decodeCategoryRule(record)
        XCTAssertEqual(decoded, snap)
    }

    func test_transferRoute_roundTrip() throws {
        let snap = Build.transferRoute()
        let record = RecordCoding.encode(snap)
        let decoded = try RecordCoding.decodeTransferRoute(record)
        XCTAssertEqual(decoded, snap)
    }

    func test_transferGroup_roundTrip() throws {
        let snap = Build.transferGroup()
        let record = RecordCoding.encode(snap)
        let decoded = try RecordCoding.decodeTransferGroup(record)
        XCTAssertEqual(decoded, snap)
    }

    func test_budget_roundTrip() throws {
        let snap = Build.budget()
        let record = RecordCoding.encode(snap)
        let decoded = try RecordCoding.decodeBudget(record)
        XCTAssertEqual(decoded, snap)
    }

    func test_fxRate_roundTrip() throws {
        let snap = Build.fxRate()
        let record = RecordCoding.encode(snap)
        let decoded = try RecordCoding.decodeFxRate(record)
        XCTAssertEqual(decoded, snap)
    }

    func test_transaction_roundTrip() throws {
        let snap = Build.transaction(
            categoryId: UUID(), categorySource: .manual
        )
        let record = RecordCoding.encode(snap)
        let decoded = try RecordCoding.decodeTransaction(record)
        XCTAssertEqual(decoded, snap)
    }

    func test_sharedExpenseGroup_roundTrip() throws {
        let snap = Build.sharedExpenseGroup()
        let record = RecordCoding.encode(snap)
        let decoded = try RecordCoding.decodeSharedExpenseGroup(record)
        XCTAssertEqual(decoded, snap)
    }

    func test_portfolioValuation_roundTrip() throws {
        let snap = Build.portfolioValuation()
        let record = RecordCoding.encode(snap)
        let decoded = try RecordCoding.decodePortfolioValuation(record)
        XCTAssertEqual(decoded, snap)
    }

    func test_fundTrade_roundTrip() throws {
        let snap = Build.fundTrade()
        let record = RecordCoding.encode(snap)
        XCTAssertEqual(record.recordType, RecordType.fundTrade)
        XCTAssertEqual(record.recordID.zoneID, SyncZone.id)
        let decoded = try RecordCoding.decodeFundTrade(record)
        XCTAssertEqual(decoded, snap)
    }

    func test_fundTrade_withoutOptionals_roundTrip() throws {
        let snap = FundTradeSnapshot(
            id: UUID(), accountId: nil,
            isin: "ZZ0000000A00", tradeDate: Build.epoch, side: .buy,
            units: Decimal(string: "0.000001")!, amountEur: Decimal(string: "0.01")!,
            createdAt: Build.epoch, updatedAt: Build.later
        )
        let decoded = try RecordCoding.decodeFundTrade(RecordCoding.encode(snap))
        XCTAssertEqual(decoded, snap)
    }

    func test_brokerEvent_roundTrip_keepsTenDecimalUnits() throws {
        let snap = Build.brokerEvent()
        let record = RecordCoding.encode(snap)
        XCTAssertEqual(record.recordType, RecordType.brokerEvent)
        XCTAssertEqual(record.recordID.zoneID, SyncZone.id)
        XCTAssertEqual(record["units"] as? String, "1.2345678901")
        let decoded = try RecordCoding.decodeBrokerEvent(record)
        XCTAssertEqual(decoded, snap)
        XCTAssertEqual(decoded.units, Decimal(string: "1.2345678901"))
    }

    func test_brokerEvent_withoutOptionals_roundTrip() throws {
        let snap = BrokerEventSnapshot(
            id: UUID(), accountId: nil,
            kind: BrokerEventKind.splitOpen.rawValue, occurredAt: Build.epoch,
            amount: 0, currency: "EUR",
            source: "api", importKey: "test:v1:A2",
            createdAt: Build.epoch, updatedAt: Build.later
        )
        let decoded = try RecordCoding.decodeBrokerEvent(RecordCoding.encode(snap))
        XCTAssertEqual(decoded, snap)
        XCTAssertNil(decoded.units)
        XCTAssertNil(decoded.amountEur)
    }

    // A kind added by a later build must still decode here, not drop the record.
    func test_brokerEvent_unknownKind_decodesAsItsRawValue() throws {
        let record = RecordCoding.encode(Build.brokerEvent())
        record["kind"] = "spinOff" as CKRecordValue
        XCTAssertEqual(try RecordCoding.decodeBrokerEvent(record).kind, "spinOff")
    }

    func test_syncRun_roundTrip() throws {
        let snap = Build.syncRun()
        let record = RecordCoding.encode(snap)
        let decoded = try RecordCoding.decodeSyncRun(record)
        XCTAssertEqual(decoded, snap)
    }

    func test_decode_wrongRecordType_throws() {
        let record = CKRecord(
            recordType: "WrongType",
            recordID: CKRecord.ID(recordName: UUID().uuidString)
        )
        XCTAssertThrowsError(try RecordCoding.decodeConnection(record)) { err in
            guard case RecordCodingError.wrongRecordType(let f, let e) = err else {
                return XCTFail("expected wrongRecordType, got \(err)")
            }
            XCTAssertEqual(f, "WrongType")
            XCTAssertEqual(e, RecordType.connection)
        }
    }

    func test_decode_nonUUIDRecordName_throws() {
        let record = CKRecord(
            recordType: RecordType.connection,
            recordID: CKRecord.ID(recordName: "not-a-uuid")
        )
        record["connector"] = "manual"
        record["status"] = "pending"
        record["createdAt"] = Build.epoch
        record["updatedAt"] = Build.epoch
        XCTAssertThrowsError(try RecordCoding.decodeConnection(record)) { err in
            guard case RecordCodingError.recordNameNotUUID = err else {
                return XCTFail("expected recordNameNotUUID, got \(err)")
            }
        }
    }

    func test_decode_missingRequiredField_throws() {
        let record = CKRecord(
            recordType: RecordType.connection,
            recordID: CKRecord.ID(recordName: UUID().uuidString)
        )
        // Missing connector + status + dates.
        XCTAssertThrowsError(try RecordCoding.decodeConnection(record)) { err in
            guard case RecordCodingError.missingField = err else {
                return XCTFail("expected missingField, got \(err)")
            }
        }
    }
}
