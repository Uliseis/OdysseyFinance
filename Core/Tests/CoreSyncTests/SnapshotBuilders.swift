import Foundation
@testable import CoreModel
@testable import CoreSync

enum Build {
    static let epoch = Date(timeIntervalSince1970: 1_700_000_000)
    static let later = Date(timeIntervalSince1970: 1_700_100_000)

    static func connection(
        id: UUID = UUID(),
        updatedAt: Date = epoch
    ) -> ConnectionSnapshot {
        ConnectionSnapshot(
            id: id, connector: .enablebanking,
            institutionId: "INST", institutionName: "Test Bank",
            sessionId: "sess",
            accessTokenEnc: "atok", refreshTokenEnc: "rtok",
            metadataJSON: Data([0x7B, 0x7D]),
            status: .active,
            expiresAt: epoch.addingTimeInterval(86_400),
            lastSyncAt: epoch,
            lastError: nil,
            createdAt: epoch, updatedAt: updatedAt
        )
    }

    static func accountGroup(
        id: UUID = UUID(),
        updatedAt: Date = epoch
    ) -> AccountGroupSnapshot {
        AccountGroupSnapshot(
            id: id, name: "Daily", color: "#1f6feb", kind: .cash,
            sortOrder: 0, createdAt: epoch, updatedAt: updatedAt
        )
    }

    static func accountSpace(
        id: UUID = UUID(),
        updatedAt: Date = epoch
    ) -> AccountSpaceSnapshot {
        AccountSpaceSnapshot(
            id: id, name: "Personal", color: nil, isDefault: true,
            sortOrder: 0, isBusiness: true, createdAt: epoch, updatedAt: updatedAt
        )
    }

    static func account(
        id: UUID = UUID(),
        clock: Date = epoch
    ) -> AccountSnapshot {
        AccountSnapshot(
            id: id,
            connectionId: nil, groupId: nil, spaceId: nil,
            externalId: "EXT_1", type: .bank,
            institution: "Bank", name: "Checking", currency: "EUR",
            iban: "ES0000",
            balance: Decimal(string: "1234.5678"),
            balanceUpdatedAt: epoch,
            metadataJSON: nil,
            archived: false, excluded: false,
            manualOpeningBalance: nil,
            balanceAnchor: nil, balanceAnchorAt: nil,
            // Non-nil so the round-trip test fails if a field is missed in encode/decode.
            costBasisOpeningEur: Decimal(string: "12345.67"),
            costBasisOpeningAt: epoch,
            liveValueSource: "crypto:bitcoin",
            assetQuantity: Decimal(string: "0.07123456"),
            brokerCashAnchorEur: Decimal(string: "250.50"),
            brokerCashAnchorAt: epoch,
            createdAt: epoch, clock: clock
        )
    }

    static func category(
        id: UUID = UUID(),
        clock: Date = epoch
    ) -> CategorySnapshot {
        CategorySnapshot(
            id: id, name: "Food", parentId: nil, kind: "expense",
            color: "#ff8800", isBusiness: true, createdAt: epoch, clock: clock
        )
    }

    static func categoryRule(
        id: UUID = UUID(),
        clock: Date = epoch
    ) -> CategoryRuleSnapshot {
        CategoryRuleSnapshot(
            id: id, pattern: "MERCADONA", field: .description, matchType: .contains,
            categoryId: UUID(), priority: 10,
            createdAt: epoch, clock: clock
        )
    }

    static func transferRoute(
        id: UUID = UUID(),
        updatedAt: Date = epoch
    ) -> TransferRouteSnapshot {
        TransferRouteSnapshot(
            id: id, pattern: "TRANSFER", field: .description, matchType: .contains,
            sourceAccountId: UUID(), targetAccountId: UUID(),
            direction: .debit, priority: 0, enabled: true,
            createdAt: epoch, updatedAt: updatedAt
        )
    }

    static func transferGroup(
        id: UUID = UUID(),
        clock: Date = epoch
    ) -> TransferGroupSnapshot {
        TransferGroupSnapshot(
            id: id, pairedAt: epoch, routeId: UUID(),
            createdAt: epoch, clock: clock
        )
    }

    static func budget(
        id: UUID = UUID(),
        updatedAt: Date = epoch
    ) -> BudgetSnapshot {
        BudgetSnapshot(
            id: id, categoryId: UUID(),
            amountEur: Decimal(string: "300.00")!,
            period: .month,
            startsOn: epoch, active: true,
            createdAt: epoch, updatedAt: updatedAt
        )
    }

    static func fxRate(
        id: UUID = UUID(),
        currency: String = "USD",
        date: Date = epoch,
        createdAt: Date = epoch,
        clock: Date = epoch
    ) -> FxRateSnapshot {
        FxRateSnapshot(
            id: id, date: date, currency: currency,
            rate: Decimal(string: "1.08123456")!,
            createdAt: createdAt, clock: clock
        )
    }

    static func transaction(
        id: UUID = UUID(),
        accountId: UUID = UUID(),
        externalId: String = "TX_EXT_1",
        categoryId: UUID? = nil,
        categorySource: CategorySource = .bank,
        createdAt: Date = epoch,
        clock: Date = epoch
    ) -> TransactionSnapshot {
        TransactionSnapshot(
            id: id, accountId: accountId,
            externalId: externalId, bookedAt: epoch, valueAt: nil,
            amount: Decimal(string: "-87.45")!, currency: "EUR",
            amountEur: Decimal(string: "-87.45"), fxRateUsed: nil,
            direction: .debit,
            transactionDescription: "MERCADONA", counterparty: "Mercadona",
            categoryId: categoryId, categorySource: categorySource,
            isTransfer: false,
            transferGroupId: nil, routedFromTxId: nil, routeId: nil,
            sharedExpenseGroupId: nil,
            rawJSON: nil,
            createdAt: createdAt, clock: clock
        )
    }

    static func sharedExpenseGroup(
        id: UUID = UUID(),
        updatedAt: Date = epoch
    ) -> SharedExpenseGroupSnapshot {
        SharedExpenseGroupSnapshot(
            id: id, label: "Groceries split",
            primaryTxId: UUID(), attributionMonth: epoch,
            createdAt: epoch, updatedAt: updatedAt
        )
    }

    static func portfolioValuation(
        id: UUID = UUID(),
        updatedAt: Date = epoch
    ) -> PortfolioValuationSnapshot {
        PortfolioValuationSnapshot(
            id: id, accountId: UUID(), asOf: epoch,
            marketValueEur: Decimal(string: "51234.56")!,
            cashValueEur: Decimal(string: "1234.56"),
            notes: nil,
            createdAt: epoch, updatedAt: updatedAt
        )
    }

    static func fundTrade(
        id: UUID = UUID(),
        accountId: UUID? = UUID(),
        updatedAt: Date = epoch
    ) -> FundTradeSnapshot {
        FundTradeSnapshot(
            id: id, accountId: accountId,
            isin: "ZZ0000000A00", tradeDate: epoch, side: .sell,
            units: Decimal(string: "12.345678")!,
            amountEur: Decimal(string: "2500.50")!,
            switchGroupId: UUID(), importKey: "ZZ0000000A00|sell|1",
            createdAt: epoch, updatedAt: updatedAt
        )
    }

    // Every field set; units carry ten decimals, as a broker's share fractions do.
    static func brokerEvent(
        id: UUID = UUID(),
        accountId: UUID? = UUID(),
        amountEur: Decimal? = Decimal(string: "-113.27"),
        updatedAt: Date = epoch
    ) -> BrokerEventSnapshot {
        BrokerEventSnapshot(
            id: id, accountId: accountId,
            kind: BrokerEventKind.buy.rawValue, occurredAt: epoch.addingTimeInterval(45),
            instrumentKey: "ZZZ", ticker: "ZZZ_US_EQ", isin: "ZZ0000000A00", name: "Example Corp",
            units: Decimal(string: "1.2345678901")!,
            amount: Decimal(string: "-123.45")!, currency: "USD",
            amountEur: amountEur, fxRateUsed: Decimal(string: "1.0899"),
            counterAmount: Decimal(string: "54.32"), counterCurrency: "USD",
            fee: Decimal(string: "-0.08"), feeCurrency: "USD",
            withholdingTax: Decimal(string: "0.15"), withholdingCurrency: "USD",
            source: "statement", importKey: "test:v1:A1",
            createdAt: epoch, updatedAt: updatedAt
        )
    }

    static func syncRun(
        id: UUID = UUID(),
        startedAt: Date = epoch
    ) -> SyncRunSnapshot {
        SyncRunSnapshot(
            id: id, connector: .enablebanking,
            connectionId: UUID(),
            startedAt: startedAt, finishedAt: startedAt.addingTimeInterval(30),
            status: .ok, insertedTransactions: 12,
            error: nil, rawJSON: nil
        )
    }
}
