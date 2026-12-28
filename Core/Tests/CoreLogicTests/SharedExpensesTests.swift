import XCTest
import SwiftData
@testable import CoreLogic
@testable import CoreModel

@MainActor
final class SharedExpensesTests: XCTestCase {
    typealias S = TransferTestSupport
    typealias SE = CoreLogic.SharedExpenses

    private func happyPathContext() throws -> (
        ctx: ModelContext,
        space: AccountSpace,
        accountA: Account,
        accountB: Account
    ) {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx)
        let a = S.makeAccount(ctx, name: "Joint", space: space)
        let b = S.makeAccount(ctx, name: "Roommate", space: space)
        return (ctx, space, a, b)
    }

    // MARK: - createGroup

    func testRenameGroupTrimsAndRejectsBlank() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let dinner = S.makeTx(ctx, account: joint, amount: 100, amountEur: 100, direction: .debit)
        let refund = S.makeTx(ctx, account: roommate, amount: 50, amountEur: 50, direction: .credit)
        try ctx.save()
        let group = try SE.createGroup(
            .init(label: "Old", primaryTxId: dinner.id, reimbursementTxIds: [refund.id]), in: ctx)
        try SE.renameGroup(group, label: "  New  ", in: ctx)
        XCTAssertEqual(group.label, "New")
        XCTAssertThrowsError(try SE.renameGroup(group, label: " ", in: ctx)) {
            XCTAssertEqual($0 as? SE.Error, .labelRequired)
        }
    }

    func testCreateGroupHappyPath() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let dinner = S.makeTx(
            ctx, account: joint, amount: 100, amountEur: 100, direction: .debit,
            bookedAt: Date(timeIntervalSince1970: 1_750_000_000),
            description: "Dinner"
        )
        let refund = S.makeTx(
            ctx, account: roommate, amount: 50, amountEur: 50, direction: .credit,
            bookedAt: Date(timeIntervalSince1970: 1_750_000_000 + 86_400),
            description: "split dinner"
        )
        try ctx.save()

        let group = try SE.createGroup(
            .init(label: "Dinner split", primaryTxId: dinner.id, reimbursementTxIds: [refund.id]),
            in: ctx
        )
        XCTAssertEqual(group.label, "Dinner split")
        XCTAssertEqual(group.primaryTx?.id, dinner.id)
        XCTAssertEqual(dinner.sharedExpenseGroup?.id, group.id, "Primary tx must also be a member")
        XCTAssertEqual(refund.sharedExpenseGroup?.id, group.id)
    }

    func testCreateGroupTrimsAndRejectsEmptyLabel() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let p = S.makeTx(ctx, account: joint, amount: 100, amountEur: 100, direction: .debit)
        let r = S.makeTx(ctx, account: roommate, amount: 50, amountEur: 50, direction: .credit)
        try ctx.save()

        XCTAssertThrowsError(
            try SE.createGroup(.init(label: "   ", primaryTxId: p.id, reimbursementTxIds: [r.id]), in: ctx)
        ) { error in
            XCTAssertEqual(error as? SE.Error, .labelRequired)
        }
    }

    func testCreateGroupRejectsEmptyReimbursements() throws {
        let (ctx, _, joint, _) = try happyPathContext()
        let p = S.makeTx(ctx, account: joint, amount: 100, amountEur: 100, direction: .debit)
        try ctx.save()
        XCTAssertThrowsError(
            try SE.createGroup(.init(label: "Dinner", primaryTxId: p.id, reimbursementTxIds: []), in: ctx)
        ) { error in
            XCTAssertEqual(error as? SE.Error, .noReimbursements)
        }
    }

    func testCreateGroupRejectsPrimaryAlsoInReimbursementList() throws {
        let (ctx, _, joint, _) = try happyPathContext()
        let p = S.makeTx(ctx, account: joint, amount: 100, amountEur: 100, direction: .debit)
        try ctx.save()
        XCTAssertThrowsError(
            try SE.createGroup(.init(label: "X", primaryTxId: p.id, reimbursementTxIds: [p.id]), in: ctx)
        ) { error in
            XCTAssertEqual(error as? SE.Error, .primaryIsAlsoReimbursement)
        }
    }

    func testCreateGroupRejectsCreditPrimary() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let p = S.makeTx(ctx, account: joint, amount: 100, amountEur: 100, direction: .credit)
        let r = S.makeTx(ctx, account: roommate, amount: 50, amountEur: 50, direction: .credit)
        try ctx.save()
        XCTAssertThrowsError(
            try SE.createGroup(.init(label: "X", primaryTxId: p.id, reimbursementTxIds: [r.id]), in: ctx)
        ) { error in
            XCTAssertEqual(error as? SE.Error, .primaryMustBeDebit)
        }
    }

    func testCreateGroupRejectsTransferPrimary() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let p = S.makeTx(
            ctx, account: joint, amount: 100, amountEur: 100, direction: .debit, isTransfer: true
        )
        let r = S.makeTx(ctx, account: roommate, amount: 50, amountEur: 50, direction: .credit)
        try ctx.save()
        XCTAssertThrowsError(
            try SE.createGroup(.init(label: "X", primaryTxId: p.id, reimbursementTxIds: [r.id]), in: ctx)
        ) { error in
            XCTAssertEqual(error as? SE.Error, .primaryIsTransfer)
        }
    }

    func testCreateGroupRejectsPrimaryAlreadyInGroup() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let existing = SharedExpenseGroup(label: "old", attributionMonth: .now)
        ctx.insert(existing)
        let p = S.makeTx(
            ctx, account: joint, amount: 100, amountEur: 100, direction: .debit,
            sharedExpenseGroup: existing
        )
        let r = S.makeTx(ctx, account: roommate, amount: 50, amountEur: 50, direction: .credit)
        try ctx.save()
        XCTAssertThrowsError(
            try SE.createGroup(.init(label: "X", primaryTxId: p.id, reimbursementTxIds: [r.id]), in: ctx)
        ) { error in
            XCTAssertEqual(error as? SE.Error, .primaryAlreadyInGroup)
        }
    }

    func testCreateGroupRejectsPrimaryWithoutEur() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let p = S.makeTx(
            ctx, account: joint, amount: 100, currency: "USD", amountEur: nil, direction: .debit
        )
        let r = S.makeTx(ctx, account: roommate, amount: 50, amountEur: 50, direction: .credit)
        try ctx.save()
        XCTAssertThrowsError(
            try SE.createGroup(.init(label: "X", primaryTxId: p.id, reimbursementTxIds: [r.id]), in: ctx)
        ) { error in
            XCTAssertEqual(error as? SE.Error, .primaryHasNoEurAmount)
        }
    }

    func testCreateGroupRejectsDebitReimbursement() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let p = S.makeTx(ctx, account: joint, amount: 100, amountEur: 100, direction: .debit)
        let r = S.makeTx(ctx, account: roommate, amount: 50, amountEur: 50, direction: .debit)
        try ctx.save()
        XCTAssertThrowsError(
            try SE.createGroup(.init(label: "X", primaryTxId: p.id, reimbursementTxIds: [r.id]), in: ctx)
        ) { error in
            XCTAssertEqual(error as? SE.Error, .reimbursementNotCredit(txId: r.id))
        }
    }

    func testCreateGroupRejectsOvercoverage() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let p = S.makeTx(ctx, account: joint, amount: 100, amountEur: 100, direction: .debit)
        let r1 = S.makeTx(ctx, account: roommate, amount: 60, amountEur: 60, direction: .credit)
        let r2 = S.makeTx(ctx, account: roommate, amount: 60, amountEur: 60, direction: .credit)
        try ctx.save()
        XCTAssertThrowsError(
            try SE.createGroup(
                .init(label: "X", primaryTxId: p.id, reimbursementTxIds: [r1.id, r2.id]),
                in: ctx
            )
        ) { error in
            guard case .overcoverage(let total, let primary) = error as? SE.Error else {
                XCTFail("Expected .overcoverage, got \(error)")
                return
            }
            XCTAssertEqual(total, 120)
            XCTAssertEqual(primary, 100)
        }
    }

    func testCreateGroupRejectsOutsideWindow() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        let p = S.makeTx(
            ctx, account: joint, amount: 100, amountEur: 100, direction: .debit, bookedAt: t0
        )
        // Reimbursement 121 days later (> 120-day window)
        let r = S.makeTx(
            ctx, account: roommate, amount: 50, amountEur: 50, direction: .credit,
            bookedAt: t0.addingTimeInterval(121 * 86_400)
        )
        try ctx.save()
        XCTAssertThrowsError(
            try SE.createGroup(.init(label: "X", primaryTxId: p.id, reimbursementTxIds: [r.id]), in: ctx)
        ) { error in
            XCTAssertEqual(
                error as? SE.Error,
                .reimbursementOutsideWindow(txId: r.id, windowDays: 120)
            )
        }
    }

    func testCreateGroupRejectsCrossSpace() throws {
        let ctx = try S.makeContext()
        let s1 = S.makeSpace(ctx, name: "Personal")
        let s2 = S.makeSpace(ctx, name: "Joint")
        let a = S.makeAccount(ctx, name: "A", space: s1)
        let b = S.makeAccount(ctx, name: "B", space: s2)
        let p = S.makeTx(ctx, account: a, amount: 100, amountEur: 100, direction: .debit)
        let r = S.makeTx(ctx, account: b, amount: 50, amountEur: 50, direction: .credit)
        try ctx.save()
        XCTAssertThrowsError(
            try SE.createGroup(.init(label: "X", primaryTxId: p.id, reimbursementTxIds: [r.id]), in: ctx)
        ) { error in
            XCTAssertEqual(error as? SE.Error, .crossSpace(txId: r.id))
        }
    }

    func testCreateGroupAttributionMonthIsPrimaryMonthStart() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        // 2026-03-15 14:30 UTC
        let mar15 = Date(timeIntervalSince1970: 1_773_323_400)
        let p = S.makeTx(ctx, account: joint, amount: 100, amountEur: 100, direction: .debit, bookedAt: mar15)
        let r = S.makeTx(ctx, account: roommate, amount: 50, amountEur: 50, direction: .credit, bookedAt: mar15)
        try ctx.save()

        let g = try SE.createGroup(
            .init(label: "X", primaryTxId: p.id, reimbursementTxIds: [r.id]), in: ctx
        )
        var cal = Calendar(identifier: .iso8601)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: g.attributionMonth)
        XCTAssertEqual(comps.day, 1)
        XCTAssertEqual(comps.hour, 0)
        XCTAssertEqual(comps.minute, 0)
        XCTAssertEqual(comps.second, 0)
    }

    // MARK: - addReimbursements

    func testAddReimbursementsHappyPath() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let p = S.makeTx(ctx, account: joint, amount: 100, amountEur: 100, direction: .debit)
        let r1 = S.makeTx(ctx, account: roommate, amount: 30, amountEur: 30, direction: .credit)
        let r2 = S.makeTx(ctx, account: roommate, amount: 40, amountEur: 40, direction: .credit)
        try ctx.save()
        let g = try SE.createGroup(
            .init(label: "X", primaryTxId: p.id, reimbursementTxIds: [r1.id]), in: ctx
        )
        try SE.addReimbursements(groupId: g.id, txIds: [r2.id], in: ctx)
        XCTAssertEqual(r2.sharedExpenseGroup?.id, g.id)
    }

    func testAddReimbursementsRejectsOvercoverageWithExistingTotal() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let p = S.makeTx(ctx, account: joint, amount: 100, amountEur: 100, direction: .debit)
        let r1 = S.makeTx(ctx, account: roommate, amount: 80, amountEur: 80, direction: .credit)
        let r2 = S.makeTx(ctx, account: roommate, amount: 50, amountEur: 50, direction: .credit)
        try ctx.save()
        let g = try SE.createGroup(
            .init(label: "X", primaryTxId: p.id, reimbursementTxIds: [r1.id]), in: ctx
        )
        XCTAssertThrowsError(
            try SE.addReimbursements(groupId: g.id, txIds: [r2.id], in: ctx)
        ) { error in
            guard case .overcoverage = error as? SE.Error else {
                XCTFail("Expected .overcoverage, got \(error)")
                return
            }
        }
    }

    // MARK: - removeReimbursement

    func testRemoveReimbursementUnlinksMember() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let p = S.makeTx(ctx, account: joint, amount: 100, amountEur: 100, direction: .debit)
        let r = S.makeTx(ctx, account: roommate, amount: 50, amountEur: 50, direction: .credit)
        try ctx.save()
        let g = try SE.createGroup(
            .init(label: "X", primaryTxId: p.id, reimbursementTxIds: [r.id]), in: ctx
        )
        try SE.removeReimbursement(groupId: g.id, txId: r.id, in: ctx)
        XCTAssertNil(r.sharedExpenseGroup)
    }

    func testRemoveReimbursementRefusesPrimary() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let p = S.makeTx(ctx, account: joint, amount: 100, amountEur: 100, direction: .debit)
        let r = S.makeTx(ctx, account: roommate, amount: 50, amountEur: 50, direction: .credit)
        try ctx.save()
        let g = try SE.createGroup(
            .init(label: "X", primaryTxId: p.id, reimbursementTxIds: [r.id]), in: ctx
        )
        XCTAssertThrowsError(
            try SE.removeReimbursement(groupId: g.id, txId: p.id, in: ctx)
        ) { error in
            XCTAssertEqual(error as? SE.Error, .cannotRemovePrimary)
        }
    }

    // MARK: - deleteGroup

    func testDeleteGroupUnlinksAllAndRemovesGroup() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let p = S.makeTx(ctx, account: joint, amount: 100, amountEur: 100, direction: .debit)
        let r = S.makeTx(ctx, account: roommate, amount: 50, amountEur: 50, direction: .credit)
        try ctx.save()
        let g = try SE.createGroup(
            .init(label: "X", primaryTxId: p.id, reimbursementTxIds: [r.id]), in: ctx
        )
        let gid = g.persistentModelID
        try SE.deleteGroup(g, in: ctx)
        let groups = try ctx.fetch(FetchDescriptor<SharedExpenseGroup>())
        XCTAssertFalse(groups.contains { $0.persistentModelID == gid })
        XCTAssertNil(p.sharedExpenseGroup)
        XCTAssertNil(r.sharedExpenseGroup)
    }

    // MARK: - net summaries

    func testNetForGroupMath() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let p = S.makeTx(ctx, account: joint, amount: 100, amountEur: 100, direction: .debit)
        let r1 = S.makeTx(ctx, account: roommate, amount: 30, amountEur: 30, direction: .credit)
        let r2 = S.makeTx(ctx, account: roommate, amount: 40, amountEur: 40, direction: .credit)
        try ctx.save()
        let g = try SE.createGroup(
            .init(label: "X", primaryTxId: p.id, reimbursementTxIds: [r1.id, r2.id]), in: ctx
        )
        let net = try SE.netForGroup(g.id, in: ctx)
        XCTAssertEqual(net.gross, 100)
        XCTAssertEqual(net.reimbursed, 70)
        XCTAssertEqual(net.net, 30)
    }

    func testNetForGroupsBuildsBucketsPerId() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let p1 = S.makeTx(ctx, account: joint, amount: 100, amountEur: 100, direction: .debit)
        let p2 = S.makeTx(ctx, account: joint, amount: 200, amountEur: 200, direction: .debit)
        let r1 = S.makeTx(ctx, account: roommate, amount: 50, amountEur: 50, direction: .credit)
        let r2 = S.makeTx(ctx, account: roommate, amount: 80, amountEur: 80, direction: .credit)
        try ctx.save()
        let g1 = try SE.createGroup(.init(label: "A", primaryTxId: p1.id, reimbursementTxIds: [r1.id]), in: ctx)
        let g2 = try SE.createGroup(.init(label: "B", primaryTxId: p2.id, reimbursementTxIds: [r2.id]), in: ctx)

        let map = try SE.netForGroups([g1.id, g2.id], in: ctx)
        XCTAssertEqual(map[g1.id]?.gross, 100)
        XCTAssertEqual(map[g1.id]?.reimbursed, 50)
        XCTAssertEqual(map[g1.id]?.net, 50)
        XCTAssertEqual(map[g2.id]?.gross, 200)
        XCTAssertEqual(map[g2.id]?.reimbursed, 80)
        XCTAssertEqual(map[g2.id]?.net, 120)
    }

    // MARK: - candidate search

    func testFindCandidateReimbursementsRespectsWindowSpaceAndAccountFlags() throws {
        let ctx = try S.makeContext()
        let space = S.makeSpace(ctx, name: "Personal")
        let other = S.makeSpace(ctx, name: "Joint")
        let acc = S.makeAccount(ctx, name: "A", space: space)
        let archived = S.makeAccount(ctx, name: "Dead", space: space, archived: true)
        let crossSpace = S.makeAccount(ctx, name: "Cross", space: other)
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        let primary = S.makeTx(ctx, account: acc, amount: 100, amountEur: 100, direction: .debit, bookedAt: t0)

        let good = S.makeTx(
            ctx, account: acc, amount: 30, amountEur: 30, direction: .credit,
            bookedAt: t0.addingTimeInterval(5 * 86_400), counterparty: "Alex refund"
        )
        let outOfWindow = S.makeTx(
            ctx, account: acc, amount: 30, amountEur: 30, direction: .credit,
            bookedAt: t0.addingTimeInterval(121 * 86_400)
        )
        let crossSpaceTx = S.makeTx(
            ctx, account: crossSpace, amount: 30, amountEur: 30, direction: .credit,
            bookedAt: t0.addingTimeInterval(1 * 86_400)
        )
        let archivedTx = S.makeTx(
            ctx, account: archived, amount: 30, amountEur: 30, direction: .credit,
            bookedAt: t0.addingTimeInterval(1 * 86_400)
        )
        let debitTx = S.makeTx(
            ctx, account: acc, amount: 30, amountEur: 30, direction: .debit,
            bookedAt: t0.addingTimeInterval(1 * 86_400)
        )
        try ctx.save()

        let results = try SE.findCandidateReimbursements(primaryTxId: primary.id, query: "", in: ctx)
        let ids = Set(results.map(\.id))
        XCTAssertTrue(ids.contains(good.id))
        XCTAssertFalse(ids.contains(outOfWindow.id))
        XCTAssertFalse(ids.contains(crossSpaceTx.id))
        XCTAssertFalse(ids.contains(archivedTx.id))
        XCTAssertFalse(ids.contains(debitTx.id))
    }

    func testFindCandidateReimbursementsTextSearch() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        let primary = S.makeTx(ctx, account: joint, amount: 100, amountEur: 100, direction: .debit, bookedAt: t0)
        let alex = S.makeTx(
            ctx, account: roommate, amount: 30, amountEur: 30, direction: .credit,
            bookedAt: t0.addingTimeInterval(86_400), counterparty: "ALEX SAMPLE"
        )
        let bob = S.makeTx(
            ctx, account: roommate, amount: 30, amountEur: 30, direction: .credit,
            bookedAt: t0.addingTimeInterval(86_400), counterparty: "Bob Smith"
        )
        try ctx.save()

        let results = try SE.findCandidateReimbursements(primaryTxId: primary.id, query: "alex", in: ctx)
        let ids = Set(results.map(\.id))
        XCTAssertTrue(ids.contains(alex.id))
        XCTAssertFalse(ids.contains(bob.id))
    }

    func testFindCandidateRefundedExpensesRequiresCreditStarter() throws {
        let (ctx, _, joint, _) = try happyPathContext()
        let debit = S.makeTx(ctx, account: joint, amount: 100, amountEur: 100, direction: .debit)
        try ctx.save()
        XCTAssertThrowsError(
            try SE.findCandidateRefundedExpenses(creditTxId: debit.id, query: "", in: ctx)
        ) { error in
            XCTAssertEqual(error as? SE.Error, .startingTxNotCredit)
        }
    }

    func testFindCandidateRefundedExpensesReportsWhatIsLeftToCover() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        let primary = S.makeTx(ctx, account: joint, amount: 200, amountEur: 200, direction: .debit, bookedAt: t0)
        let r1 = S.makeTx(
            ctx, account: roommate, amount: 50, amountEur: 50, direction: .credit,
            bookedAt: t0.addingTimeInterval(86_400)
        )
        try ctx.save()
        _ = try SE.createGroup(
            .init(label: "Existing", primaryTxId: primary.id, reimbursementTxIds: [r1.id]),
            in: ctx
        )
        // Standalone credit starter to search from.
        let starter = S.makeTx(
            ctx, account: roommate, amount: 60, amountEur: 60, direction: .credit,
            bookedAt: t0.addingTimeInterval(2 * 86_400)
        )
        try ctx.save()

        let results = try SE.findCandidateRefundedExpenses(creditTxId: starter.id, query: "", in: ctx)
        let primaryHit = results.first { $0.id == primary.id }
        XCTAssertNotNil(primaryHit, "Already-grouped primary should appear as a refundable expense")
        XCTAssertEqual(primaryHit?.sharedExpenseGroupId != nil, true)
        XCTAssertEqual(primaryHit?.leftToCover, 150)

        // The second payment joins the same match, and only what it leaves can be covered next.
        let groupId = try XCTUnwrap(primaryHit?.sharedExpenseGroupId)
        try SE.addReimbursements(groupId: groupId, txIds: [starter.id], in: ctx)
        let next = S.makeTx(
            ctx, account: roommate, amount: 91, amountEur: 91, direction: .credit,
            bookedAt: t0.addingTimeInterval(3 * 86_400)
        )
        let single = S.makeTx(ctx, account: joint, amount: 30, amountEur: -30, direction: .debit, bookedAt: t0)
        try ctx.save()
        let after = try SE.findCandidateRefundedExpenses(creditTxId: next.id, query: "", in: ctx)
        XCTAssertEqual(after.first { $0.id == primary.id }?.leftToCover, 90)
        XCTAssertEqual(after.first { $0.id == single.id }?.leftToCover, 30)
        XCTAssertThrowsError(try SE.addReimbursements(groupId: groupId, txIds: [next.id], in: ctx)) {
            XCTAssertEqual($0 as? SE.Error, .overcoverage(reimbursed: 201, primary: 200))
        }
    }

    func testCandidatesLeftOutByTheLimitAreTheFurthestAway() throws {
        let (ctx, _, joint, _) = try happyPathContext()
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        func row(_ direction: TxDirection, day: Double) -> Transaction {
            S.makeTx(ctx, account: joint, amount: 10, amountEur: 10, direction: direction,
                     bookedAt: t0.addingTimeInterval(day * 86_400))
        }
        let credit = row(.credit, day: 0)
        let debits = [-119, -2, 1, 90].map { row(.debit, day: $0) }
        try ctx.save()
        XCTAssertEqual(
            try SE.findCandidateRefundedExpenses(creditTxId: credit.id, query: "", in: ctx, limit: 2).map(\.id),
            [debits[2].id, debits[1].id])

        let credits = [-90, 3, 100].map { row(.credit, day: $0) }
        try ctx.save()
        XCTAssertEqual(
            try SE.findCandidateReimbursements(primaryTxId: debits[2].id, query: "", in: ctx, limit: 2).map(\.id),
            [credits[1].id, credit.id])
    }

    // MARK: - createGroupFromCredit (income matched to N expenses)

    func testARepaymentCoversAnExpenseFromFourMonthsBefore() throws {
        let (ctx, _, joint, _) = try happyPathContext()
        let at = Date(timeIntervalSince1970: 1_750_000_000)
        let credit = S.makeTx(ctx, account: joint, amount: 10, amountEur: 10, direction: .credit, bookedAt: at)
        let expense = S.makeTx(ctx, account: joint, amount: -10, amountEur: -10, direction: .debit,
                               bookedAt: at.addingTimeInterval(-120 * 86_400))
        try ctx.save()
        XCTAssertNoThrow(try SE.createGroupFromCredit(
            .init(label: "X", creditTxId: credit.id, expenseTxIds: [expense.id]), in: ctx))
    }


    func testCreateFromCreditBundlesSeveralExpensesAndNetsOut() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let at = Date(timeIntervalSince1970: 1_750_000_000)
        let income = S.makeTx(ctx, account: joint, amount: 50, amountEur: 50,
                              direction: .credit, bookedAt: at, description: "Bizum Alex")
        let a = S.makeTx(ctx, account: joint, amount: -30, amountEur: -30,
                         direction: .debit, bookedAt: at, description: "Restaurante X")
        let b = S.makeTx(ctx, account: roommate, amount: -25, amountEur: -25,
                         direction: .debit, bookedAt: at, description: "Bar Y")
        try ctx.save()

        let g = try SE.createGroupFromCredit(
            .init(label: "Dinner refund", creditTxId: income.id, expenseTxIds: [a.id, b.id]),
            in: ctx)

        XCTAssertEqual(income.sharedExpenseGroup?.id, g.id)
        XCTAssertEqual(a.sharedExpenseGroup?.id, g.id)
        XCTAssertEqual(b.sharedExpenseGroup?.id, g.id)
        // Anchor is the largest expense.
        XCTAssertEqual(g.primaryTx?.id, a.id)

        let net = try SE.netForGroup(g.id, in: ctx)
        XCTAssertEqual(net.gross, 55)       // both expenses
        XCTAssertEqual(net.reimbursed, 50)  // the income
        XCTAssertEqual(net.net, 5)          // still actually spent
    }

    func testCreateFromCreditRejectsExpensesThatDontCoverTheIncome() throws {
        let (ctx, _, joint, _) = try happyPathContext()
        let at = Date(timeIntervalSince1970: 1_750_000_000)
        let income = S.makeTx(ctx, account: joint, amount: 50, amountEur: 50,
                              direction: .credit, bookedAt: at)
        let small = S.makeTx(ctx, account: joint, amount: -20, amountEur: -20,
                             direction: .debit, bookedAt: at)
        try ctx.save()

        XCTAssertThrowsError(try SE.createGroupFromCredit(
            .init(label: "Refund", creditTxId: income.id, expenseTxIds: [small.id]), in: ctx)
        ) {
            XCTAssertEqual($0 as? SE.Error, .undercoverage(expenses: 20, credited: 50))
        }
        XCTAssertNil(income.sharedExpenseGroup)
        XCTAssertNil(small.sharedExpenseGroup)
    }

    func testCreateFromCreditRejectsCreditOnTheExpenseSide() throws {
        let (ctx, _, joint, _) = try happyPathContext()
        let at = Date(timeIntervalSince1970: 1_750_000_000)
        let income = S.makeTx(ctx, account: joint, amount: 50, amountEur: 50,
                              direction: .credit, bookedAt: at)
        let alsoIncome = S.makeTx(ctx, account: joint, amount: 80, amountEur: 80,
                                  direction: .credit, bookedAt: at)
        try ctx.save()

        XCTAssertThrowsError(try SE.createGroupFromCredit(
            .init(label: "Refund", creditTxId: income.id, expenseTxIds: [alsoIncome.id]), in: ctx)
        ) {
            XCTAssertEqual($0 as? SE.Error, .expenseNotDebit(txId: alsoIncome.id))
        }
    }

    func testRemovingAnchorRepointsToAnotherExpense() throws {
        let (ctx, _, joint, roommate) = try happyPathContext()
        let at = Date(timeIntervalSince1970: 1_750_000_000)
        let income = S.makeTx(ctx, account: joint, amount: 50, amountEur: 50,
                              direction: .credit, bookedAt: at)
        let big = S.makeTx(ctx, account: joint, amount: -30, amountEur: -30,
                           direction: .debit, bookedAt: at)
        let small = S.makeTx(ctx, account: roommate, amount: -25, amountEur: -25,
                             direction: .debit, bookedAt: at)
        try ctx.save()
        let g = try SE.createGroupFromCredit(
            .init(label: "Dinner", creditTxId: income.id, expenseTxIds: [big.id, small.id]),
            in: ctx)
        XCTAssertEqual(g.primaryTx?.id, big.id)

        try SE.removeReimbursement(groupId: g.id, txId: big.id, in: ctx)
        XCTAssertEqual(g.primaryTx?.id, small.id)
        XCTAssertNil(big.sharedExpenseGroup)

        // Last expense standing can't leave — nothing left to net against.
        XCTAssertThrowsError(try SE.removeReimbursement(groupId: g.id, txId: small.id, in: ctx)) {
            XCTAssertEqual($0 as? SE.Error, .cannotRemovePrimary)
        }
    }
}
