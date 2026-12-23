import Foundation
import SwiftData
import CoreModel

extension CoreLogic {
    // Ports the categories routes + the manual side of the tx recategorize. `kind` is stored
    // as the CategoryKind rawValue. Deleting a category cascades its rules/budgets and
    // nullifies tx.category + child.parent via the model's @Relationship rules.
    public enum Categories {
        public enum Error: Swift.Error, Equatable {
            case nameRequired
            case cannotParentToSelf
            case parentCycle
            case categoryBelongsToOtherSide
            case nameUsedOnOtherSide
        }

        // Business categories go on accounts in a business space, the rest on every other account.
        public static func isBusiness(_ account: Account?) -> Bool { account?.space?.isBusiness == true }

        static func requireSide(_ category: CoreModel.Category?, business: Bool) throws {
            guard let category, (category.isBusiness == true) != business else { return }
            throw Error.categoryBelongsToOtherSide
        }

        // The Claude bridge names categories, so a name shared by both sides would be ambiguous there.
        @MainActor
        private static func requireFreeName(_ name: String, business: Bool, in ctx: ModelContext) throws {
            let wanted = name.lowercased()
            if try ctx.fetch(FetchDescriptor<CoreModel.Category>()).contains(where: {
                ($0.isBusiness == true) != business && $0.name.lowercased() == wanted
            }) { throw Error.nameUsedOnOtherSide }
        }

        @MainActor @discardableResult
        public static func create(
            name: String, kind: CategoryKind = .expense, parent: CoreModel.Category? = nil,
            color: String? = nil, isBusiness: Bool = false, in ctx: ModelContext, now: Date = .now
        ) throws -> CoreModel.Category {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw Error.nameRequired }
            try requireSide(parent, business: isBusiness)
            try requireFreeName(trimmed, business: isBusiness, in: ctx)
            let category = CoreModel.Category(
                name: trimmed, parent: parent, kind: kind.rawValue,
                color: color, isBusiness: isBusiness, createdAt: now
            )
            ctx.insert(category)
            try ctx.saveTouchingChanges()
            return category
        }

        // The side is fixed at creation: changing it would strand the category's rows, rules and budgets.
        @MainActor
        public static func update(
            _ category: CoreModel.Category, name: String, kind: CategoryKind, parent: CoreModel.Category?,
            color: String?, in ctx: ModelContext
        ) throws {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw Error.nameRequired }
            if let parent, parent.id == category.id { throw Error.cannotParentToSelf }
            try requireSide(parent, business: category.isBusiness == true)
            // Stricter than the web (which has no guard): a parent cycle would hang the
            // planned ancestor-walking rollups.
            var ancestor = parent?.parent
            while let current = ancestor {
                if current.id == category.id { throw Error.parentCycle }
                ancestor = current.parent
            }
            try requireFreeName(trimmed, business: category.isBusiness == true, in: ctx)
            category.name = trimmed
            category.kind = kind.rawValue
            category.parent = parent
            category.color = color
            try ctx.saveTouchingChanges()
        }

        @MainActor
        public static func delete(_ category: CoreModel.Category, in ctx: ModelContext) throws {
            ctx.delete(category)
            try ctx.saveTouchingChanges()
        }

        // Manual categorization always sets categorySource = .manual — the side that wins
        // LWW conflict resolution per the locked policy, regardless of clock.
        @MainActor
        public static func recategorize(
            _ tx: Transaction, to category: CoreModel.Category?, in ctx: ModelContext
        ) throws {
            try requireSide(category, business: isBusiness(tx.account))
            tx.category = category
            tx.categorySource = .manual
            try ctx.saveTouchingChanges()
        }

        @MainActor
        public static func recategorize(
            _ txs: [Transaction], to category: CoreModel.Category?, in ctx: ModelContext
        ) throws {
            for tx in txs { try requireSide(category, business: isBusiness(tx.account)) }
            for tx in txs {
                tx.category = category
                tx.categorySource = .manual
            }
            try ctx.saveTouchingChanges()
        }
    }
}
