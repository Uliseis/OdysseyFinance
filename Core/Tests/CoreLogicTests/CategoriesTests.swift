import XCTest
import SwiftData
@testable import CoreLogic
@testable import CoreModel

@MainActor
final class CategoriesTests: XCTestCase {
    typealias S = TransferTestSupport
    typealias C = CoreLogic.Categories

    func testCreateTrimsAndStoresKind() throws {
        let ctx = try S.makeContext()
        let cat = try C.create(name: "  Salary  ", kind: .income, color: "#22c55e", in: ctx)
        XCTAssertEqual(cat.name, "Salary")
        XCTAssertEqual(cat.kind, "income")
        XCTAssertEqual(cat.color, "#22c55e")
    }

    func testCreateRejectsBlankName() throws {
        let ctx = try S.makeContext()
        XCTAssertThrowsError(try C.create(name: " ", in: ctx)) {
            XCTAssertEqual($0 as? C.Error, .nameRequired)
        }
    }

    func testUpdateChangesFieldsAndParent() throws {
        let ctx = try S.makeContext()
        let parent = try C.create(name: "Food", in: ctx)
        let child = try C.create(name: "Snacks", kind: .expense, in: ctx)
        try C.update(child, name: "Groceries", kind: .expense, parent: parent, color: "#abc", in: ctx)
        XCTAssertEqual(child.name, "Groceries")
        XCTAssertEqual(child.parent?.id, parent.id)
    }

    func testUpdateRejectsSelfParent() throws {
        let ctx = try S.makeContext()
        let cat = try C.create(name: "Food", in: ctx)
        XCTAssertThrowsError(try C.update(cat, name: "Food", kind: .expense, parent: cat, color: nil, in: ctx)) {
            XCTAssertEqual($0 as? C.Error, .cannotParentToSelf)
        }
    }

    func testUpdateRejectsParentCycle() throws {
        let ctx = try S.makeContext()
        let a = try C.create(name: "A", in: ctx)
        let b = try C.create(name: "B", parent: a, in: ctx)
        let c = try C.create(name: "C", parent: b, in: ctx)
        XCTAssertThrowsError(try C.update(a, name: "A", kind: .expense, parent: c, color: nil, in: ctx)) {
            XCTAssertEqual($0 as? C.Error, .parentCycle)
        }
    }

    func testDeleteNullifiesTransactionCategoryAndDetachesChildren() throws {
        let ctx = try S.makeContext()
        let parent = try C.create(name: "Food", in: ctx)
        let child = try C.create(name: "Snacks", parent: parent, in: ctx)
        let a = S.makeAccount(ctx, name: "Cash")
        let tx = S.makeTx(ctx, account: a, amount: -10, direction: .debit)
        tx.category = parent
        try ctx.save()
        try C.delete(parent, in: ctx)
        XCTAssertNil(tx.category)
        XCTAssertNil(child.parent)
        let remaining = try ctx.fetch(FetchDescriptor<CoreModel.Category>())
        XCTAssertTrue(remaining.contains { $0.id == child.id })
        XCTAssertFalse(remaining.contains { $0.id == parent.id })
    }

    func testRecategorizeSetsManualSource() throws {
        let ctx = try S.makeContext()
        let cat = try C.create(name: "Groceries", in: ctx)
        let a = S.makeAccount(ctx, name: "Cash")
        let tx = S.makeTx(ctx, account: a, amount: -10, direction: .debit,
                          categorySource: .bank)
        try C.recategorize(tx, to: cat, in: ctx)
        XCTAssertEqual(tx.category?.id, cat.id)
        XCTAssertEqual(tx.categorySource, .manual)
    }

    func testRecategorizeToNilStillManual() throws {
        let ctx = try S.makeContext()
        let cat = try C.create(name: "Groceries", in: ctx)
        let a = S.makeAccount(ctx, name: "Cash")
        let tx = S.makeTx(ctx, account: a, amount: -10, direction: .debit)
        tx.category = cat
        try ctx.save()
        try C.recategorize(tx, to: nil, in: ctx)
        XCTAssertNil(tx.category)
        XCTAssertEqual(tx.categorySource, .manual)
    }

    func testBulkRecategorize() throws {
        let ctx = try S.makeContext()
        let cat = try C.create(name: "Groceries", in: ctx)
        let a = S.makeAccount(ctx, name: "Cash")
        let txs = (0..<3).map { _ in
            S.makeTx(ctx, account: a, amount: -10, direction: .debit, categorySource: .rule)
        }
        try C.recategorize(txs, to: cat, in: ctx)
        for tx in txs {
            XCTAssertEqual(tx.category?.id, cat.id)
            XCTAssertEqual(tx.categorySource, .manual)
        }
    }

    // MARK: - Business side

    private struct Sides {
        let ctx: ModelContext
        let personal: Account, business: Account
        let groceries: CoreModel.Category, software: CoreModel.Category
    }

    private func makeSides() throws -> Sides {
        let ctx = try S.makeContext()
        let company = AccountSpace(name: "Company", isBusiness: true)
        ctx.insert(company)
        return Sides(
            ctx: ctx,
            personal: S.makeAccount(ctx, name: "Cash", space: S.makeSpace(ctx)),
            business: S.makeAccount(ctx, name: "Company", space: company),
            groceries: try C.create(name: "Groceries", in: ctx),
            software: try C.create(name: "Software", isBusiness: true, in: ctx))
    }

    private func assertOtherSide(_ body: () throws -> Void, line: UInt = #line) {
        XCTAssertThrowsError(try body(), line: line) {
            XCTAssertEqual($0 as? C.Error, .categoryBelongsToOtherSide, line: line)
        }
    }

    func testRecategorizeRefusesTheOtherSideAndLeavesEveryRowAlone() throws {
        let s = try makeSides()
        let mine = S.makeTx(s.ctx, account: s.personal, amount: -10, direction: .debit, categorySource: .bank)
        let theirs = S.makeTx(s.ctx, account: s.business, amount: -10, direction: .debit, categorySource: .bank)
        assertOtherSide { try C.recategorize(mine, to: s.software, in: s.ctx) }
        assertOtherSide { try C.recategorize(theirs, to: s.groceries, in: s.ctx) }
        assertOtherSide { try C.recategorize([mine, theirs], to: s.groceries, in: s.ctx) }
        XCTAssertNil(mine.category)
        XCTAssertNil(theirs.category)

        try C.recategorize(theirs, to: s.software, in: s.ctx)
        try C.recategorize(mine, to: s.groceries, in: s.ctx)
        XCTAssertEqual(theirs.category?.id, s.software.id)
        XCTAssertEqual(mine.category?.id, s.groceries.id)
    }

    // A space-less account belongs to the default space, which can't be business.
    func testAccountWithoutASpaceIsPersonal() throws {
        let s = try makeSides()
        let tx = S.makeTx(s.ctx, account: S.makeAccount(s.ctx, name: "Loose"), amount: -10, direction: .debit)
        assertOtherSide { try C.recategorize(tx, to: s.software, in: s.ctx) }
        try C.recategorize(tx, to: s.groceries, in: s.ctx)
    }

    func testParentMustBeOnTheSameSide() throws {
        let s = try makeSides()
        assertOtherSide { _ = try C.create(name: "Child", parent: s.groceries, isBusiness: true, in: s.ctx) }
        assertOtherSide { try C.update(s.groceries, name: "Groceries", kind: .expense, parent: s.software, color: nil, in: s.ctx) }
        XCTAssertNil(s.groceries.parent)
        let child = try C.create(name: "Cloud", parent: s.software, isBusiness: true, in: s.ctx)
        try C.update(child, name: "Hosting", kind: .expense, parent: s.software, color: nil, in: s.ctx)
        XCTAssertEqual(child.isBusiness, true)
    }

    func testANameIsUsedOnOneSideOnly() throws {
        let s = try makeSides()
        XCTAssertThrowsError(try C.create(name: " groceries ", isBusiness: true, in: s.ctx)) {
            XCTAssertEqual($0 as? C.Error, .nameUsedOnOtherSide)
        }
        XCTAssertThrowsError(try C.update(s.software, name: "Groceries", kind: .expense, parent: nil, color: nil, in: s.ctx)) {
            XCTAssertEqual($0 as? C.Error, .nameUsedOnOtherSide)
        }
        XCTAssertEqual(s.software.name, "Software")
        try C.update(s.software, name: "software", kind: .expense, parent: nil, color: nil, in: s.ctx)
        XCTAssertEqual(s.software.name, "software")
    }

    func testManualRowsTransfersAndBudgetsKeepToTheirSide() throws {
        let s = try makeSides()
        assertOtherSide {
            _ = try CoreLogic.Transactions.createManual(
                account: s.business, amount: 5, bookedAt: .now, category: s.groceries, in: s.ctx)
        }
        let savings = S.makeAccount(s.ctx, name: "Savings", space: s.business.space)
        assertOtherSide {
            _ = try CoreLogic.Transfers.createInternalTransfer(
                from: s.business, to: savings, amountEur: 5, category: s.groceries, in: s.ctx)
        }
        assertOtherSide {
            _ = try CoreLogic.Budgets.create(category: s.software, amountEur: 5, startsOn: .now, in: s.ctx)
        }
        XCTAssertEqual(try s.ctx.fetchCount(FetchDescriptor<Transaction>()), 0)
        XCTAssertEqual(try s.ctx.fetchCount(FetchDescriptor<Budget>()), 0)
    }

    // A row filed before the split can still be edited without touching its category.
    func testEditingARowKeepsACategoryFromTheOtherSideUntilItChanges() throws {
        let s = try makeSides()
        let tx = S.makeTx(s.ctx, account: s.business, amount: -10, direction: .debit)
        tx.category = s.groceries
        func edit(_ amount: Decimal, _ category: CoreModel.Category?) throws {
            try CoreLogic.Transactions.update(
                tx, amount: amount, direction: .debit, bookedAt: tx.bookedAt, description: nil,
                counterparty: nil, category: category, in: s.ctx)
        }
        try edit(12, s.groceries)
        XCTAssertEqual(tx.amount, -12)
        let other = try C.create(name: "Travel", in: s.ctx)
        assertOtherSide { try edit(20, other) }
        XCTAssertEqual(tx.amount, -12)
        try edit(12, s.software)
        XCTAssertEqual(tx.category?.id, s.software.id)
    }
}
