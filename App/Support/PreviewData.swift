#if DEBUG
import SwiftData
import CoreModel
import CoreLogic
import Foundation

@MainActor
enum PreviewData {
    static let container: ModelContainer = {
        let schema = Schema(CoreModelSchema.allTypes)
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let ctx = container.mainContext

        let individual = AccountSpace(name: "Individual", isDefault: true, sortOrder: 0)
        let shared = AccountSpace(name: "Shared", sortOrder: 1)
        ctx.insert(individual)
        ctx.insert(shared)

        func add(_ name: String, _ inst: String, _ type: AccountType,
                 _ currency: String, _ balance: Decimal?, _ space: AccountSpace,
                 excluded: Bool = false) {
            ctx.insert(Account(
                space: space, externalId: UUID().uuidString, type: type,
                institution: inst, name: name, currency: currency,
                balance: balance, excluded: excluded
            ))
        }

        add("Checking", "Abanca", .bank, "EUR", 2450.00, individual)
        add("Revolut Savings", "Revolut", .bank, "EUR", 1200.00, individual)
        add("Trading212", "Trading212", .broker, "EUR", nil, individual)
        add("Revolut X", "Revolut", .crypto, "USD", 420.00, individual, excluded: true)
        add("Joint Account", "Revolut", .bank, "EUR", 150.00, shared)

        let invGroup = AccountGroup(name: "Investment Accounts", kind: .investment)
        ctx.insert(invGroup)
        // Valued from Trading 212, with its history as broker events: invented tickers, ISINs and
        // amounts that add up to the latest valuation's P&L (no positions reading in a preview).
        let broker = Account(
            group: invGroup, space: individual, externalId: UUID().uuidString,
            type: .broker, institution: "Trading212", name: "Trading212 Brokerage",
            currency: "EUR", excluded: true,
            costBasisOpeningEur: 8000, costBasisOpeningAt: Date(timeIntervalSinceNow: -400 * 86_400),
            liveValueSource: CoreLogic.InvestmentRefresh.trading212Source
        )
        ctx.insert(broker)
        ctx.insert(PortfolioValuation(
            account: broker, asOf: Date(timeIntervalSinceNow: -120 * 86_400),
            marketValueEur: 8400, cashValueEur: 2750, notes: "auto: t212"
        ))
        ctx.insert(PortfolioValuation(
            account: broker, asOf: Date(timeIntervalSinceNow: -2 * 86_400),
            marketValueEur: 8950, cashValueEur: Decimal(string: "2774.22")!, notes: "auto: t212"
        ))
        let history: [(BrokerEventKind, Int, String?, String?, String)] = [
            (.deposit, 390, nil, nil, "8000.00"),
            (.buy, 380, "ZZA", "20", "-3000.00"),
            (.buy, 300, "ZZB", "10", "-2500.00"),
            (.buy, 250, "ZZC", "40", "-1200.00"),
            (.dividend, 150, "ZZA", nil, "18.40"),
            (.sell, 100, "ZZC", "40", "1450.00"),
            (.fee, 60, "ZZB", nil, "-0.30"),
            (.interest, 30, nil, nil, "6.12"),
        ]
        let names = ["ZZA": "Example Robotics", "ZZB": "Sample Motors", "ZZC": "Demo Foods"]
        for (n, (kind, daysAgo, ticker, units, amount)) in history.enumerated() {
            let key = "preview:v1:\(n)"
            ctx.insert(BrokerEvent(
                id: CoreLogic.BrokerEvents.recordId(accountId: broker.id, importKey: key), account: broker,
                kind: kind.rawValue, occurredAt: Date(timeIntervalSinceNow: -Double(daysAgo) * 86_400),
                instrumentKey: ticker, ticker: ticker, isin: ticker.map { "ZZ0000000\($0.suffix(1))00" },
                name: ticker.flatMap { names[$0] }, units: units.flatMap { Decimal(string: $0) },
                amount: Decimal(string: amount)!, currency: "EUR", source: CoreLogic.BrokerEvents.statementSource,
                importKey: key))
        }

        // Saved as an import saves them: UTC days, made-up ISINs.
        func utcDay(_ daysAgo: Int) -> Date {
            FX.startOfUTCDay(Date(timeIntervalSinceNow: -Double(daysAgo) * 86_400))
        }
        let funds = Account(
            group: invGroup, space: individual, externalId: UUID().uuidString,
            type: .broker, institution: "MyInvestor", name: "Index Funds", currency: "EUR",
            excluded: true, liveValueSource: CoreLogic.InvestmentRefresh.fundsSource,
            brokerCashAnchorEur: 120, brokerCashAnchorAt: utcDay(10)
        )
        ctx.insert(funds)
        for (isin, daysAgo, side, units, amount) in [
            ("ZZ0000000A00", 180, FundTradeSide.buy, Decimal(40), Decimal(400)),
            ("ZZ0000000A00", 90, .buy, 20, 230),
            ("ZZ0000000B09", 150, .buy, 30, 300),
            ("ZZ0000000B09", 30, .sell, 30, 345),
            ("ZZ0000000C08", 60, .buy, Decimal(string: "12.5")!, 250),
        ] {
            ctx.insert(FundTrade(account: funds, isin: isin, tradeDate: utcDay(daysAgo),
                                 side: side, units: units, amountEur: amount))
        }

        let connection = Connection(
            connector: .enablebanking, institutionId: "abanca",
            institutionName: "Abanca", status: .active,
            expiresAt: Date(timeIntervalSinceNow: 60 * 86_400),
            lastSyncAt: Date(timeIntervalSinceNow: -3_600)
        )
        ctx.insert(connection)
        for name in ["ALEX EXAMPLE", "SAM EXAMPLE"] {
            ctx.insert(Account(
                connection: connection, space: individual,
                externalId: UUID().uuidString, type: .bank,
                institution: "Abanca", name: name, currency: "EUR", balance: 100
            ))
        }
        ctx.insert(SyncRun(
            connector: .enablebanking, connection: connection,
            startedAt: Date(timeIntervalSinceNow: -3_650),
            finishedAt: Date(timeIntervalSinceNow: -3_600),
            status: .ok, insertedTransactions: 12
        ))

        let groceries = CoreModel.Category(name: "Groceries", color: "#22c55e")
        ctx.insert(groceries)
        ctx.insert(Budget(
            category: groceries, amountEur: 300, period: .month,
            startsOn: Calendar(identifier: .iso8601).date(
                from: DateComponents(year: 2026, month: 6, day: 1))!
        ))
        let checking = (try? ctx.fetch(FetchDescriptor<Account>(
            predicate: #Predicate { $0.name == "Checking" }
        )))?.first

        func tx(_ desc: String, _ amount: Decimal, _ dir: TxDirection,
                _ days: Int, category: CoreModel.Category? = nil, transfer: Bool = false) {
            let when = Date(timeIntervalSinceNow: -Double(days) * 86_400)
            ctx.insert(CoreModel.Transaction(
                account: checking, externalId: UUID().uuidString,
                bookedAt: when, amount: amount, currency: "EUR", amountEur: amount,
                direction: dir, description: desc, counterparty: desc,
                category: category, categorySource: category == nil ? .bank : .manual,
                isTransfer: transfer
            ))
        }

        tx("Mercadona", -38.50, .debit, 1, category: groceries)
        tx("Payroll", 2000.00, .credit, 3)
        tx("Transfer to Savings", -200.00, .debit, 5, transfer: true)
        tx("Netflix", -13.99, .debit, 8)

        try? ctx.save()
        return container
    }()

    static var sampleAccount: Account {
        let ctx = container.mainContext
        var d = FetchDescriptor<Account>()
        d.fetchLimit = 1
        return (try? ctx.fetch(d))?.first
            ?? Account(externalId: "preview", type: .bank, institution: "Bank",
                       name: "Account", currency: "EUR")
    }

    static var sampleConnection: Connection {
        let ctx = container.mainContext
        var d = FetchDescriptor<Connection>()
        d.fetchLimit = 1
        return (try? ctx.fetch(d))?.first
            ?? Connection(connector: .enablebanking, status: .active)
    }

    static var sampleTransaction: CoreModel.Transaction {
        let ctx = container.mainContext
        var d = FetchDescriptor<CoreModel.Transaction>(
            sortBy: [SortDescriptor(\.bookedAt, order: .reverse)]
        )
        d.fetchLimit = 1
        return (try? ctx.fetch(d))?.first
            ?? CoreModel.Transaction(externalId: "preview", bookedAt: .now,
                                     amount: 0, currency: "EUR", direction: .debit)
    }
}
#endif
