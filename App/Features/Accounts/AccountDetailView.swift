import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import CoreModel
import CoreLogic

// One account's transactions. Tapping a row on the Accounts tab used to jump straight to
// the edit form, which meant there was no way to see what was actually in an account.
struct AccountDetailView: View {
    let account: Account
    @Query private var storedTx: [CoreModel.Transaction]
    @Environment(\.modelContext) private var ctx
    @State private var search = ""
    @State private var editing: AccountEdit?
    @State private var adding: TransactionEdit?
    @State private var visibleLimit = pageSize
    @State private var nativeBalance: Decimal?
    // Valuations are EUR, so a valued investment account's header is too.
    @State private var balanceCurrency: String?
    @State private var importing = false
    @State private var importSummary: CoreLogic.StatementImport.Summary?
    @State private var saveError: String?
    @State private var pins = AutomationSettings.pins
    @State private var pinning: CoreLogic.Recurring.Item?
    @State private var funds: FundHoldings?
    @State private var importingFunds = false
    private static let pageSize = 100

    init(account: Account) {
        self.account = account
        // Not account.id: reading a stored attribute traps once the account is deleted.
        let id = account.persistentModelID
        _storedTx = Query(
            filter: #Predicate { $0.account?.persistentModelID == id && $0.routedFromTx == nil },
            sort: [SortDescriptor(\.bookedAt, order: .reverse), SortDescriptor(\.createdAt, order: .reverse)])
    }

    private var accountIsLive: Bool { account.modelContext != nil && !account.isDeleted }
    private var isManual: Bool { accountIsLive && CoreLogic.Accounts.isManual(account) }
    private var isInvestment: Bool { accountIsLive && account.group?.kind == .investment }
    // For an account that holds fund trades, or is valued from fund prices and so starts with an
    // import. An archived account refuses imports, so it only shows what it already holds.
    private var showsFunds: Bool {
        guard isInvestment, search.isEmpty else { return false }
        return funds != nil
            || (!account.archived && account.liveValueSource == CoreLogic.InvestmentRefresh.fundsSource)
    }

    private var accountTx: [CoreModel.Transaction] {
        accountIsLive ? storedTx : []
    }

    private var rows: [CoreModel.Transaction] {
        guard !search.isEmpty else { return accountTx }
        return accountTx.filter { tx in
            (tx.transactionDescription?.localizedStandardContains(search) ?? false)
                || (tx.counterparty?.localizedStandardContains(search) ?? false)
        }
    }

    // Only manual accounts have charges nobody else records; a synced account's
    // subscriptions arrive from the bank.
    private var recurring: [CoreLogic.Recurring.Item] {
        guard isManual else { return [] }
        return CoreLogic.Recurring.detect(accountTx, pins: accountPins)
    }

    private var accountPins: [CoreLogic.Recurring.Pin] {
        let id = account.id
        return pins.filter { $0.accountId == id }
    }

    var body: some View {
        // Read once per redraw: each is worked out from the account's whole history.
        let rows = rows
        let recurring = search.isEmpty ? recurring : []
        List {
            Section {
                AccountDetailHeader(account: account, balance: nativeBalance,
                                    currency: balanceCurrency ?? account.currency)
                    .instrumentPanelRow()
            }
            if showsFunds {
                FundsSection(holdings: funds, onImport: account.archived ? nil : { importingFunds = true })
            }
            if !recurring.isEmpty {
                recurringSection(recurring)
            }
            Section("Transactions") {
                ForEach(rows.prefix(visibleLimit)) { tx in
                    NavigationLink(value: tx) { TransactionRow(tx: tx, showsAccount: false) }
                }
                if visibleLimit < rows.count {
                    HStack {
                        Spacer()
                        Text("\(visibleLimit) of \(rows.count)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .listRowSeparator(.hidden)
                    .onAppear { visibleLimit = min(visibleLimit + Self.pageSize, rows.count) }
                }
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .searchable(text: $search, prompt: "Description or counterparty")
        .navigationTitle(accountIsLive ? account.displayName : "")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: CoreModel.Transaction.self) { TransactionDetailView(tx: $0) }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { adding = TransactionEdit(accountId: account.id) } label: {
                    Label("New Transaction", systemImage: "plus")
                }
            }
            if isManual {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { importing = true } label: {
                        Label("Import Statement", systemImage: "square.and.arrow.down")
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Edit") { editing = AccountEdit(account) }
            }
        }
        .task { reloadBalance(); reloadFunds() }
        .reloadOnModelChange { reloadBalance(); reloadFunds() }
        .sheet(item: $editing, content: AccountFormView.init)
        .sheet(isPresented: $importingFunds) { FundImportView(account: account) }
        .sheet(item: $adding) { TransactionFormView(edit: $0) }
        .sheet(item: $pinning) { item in
            PinDaySheet(item: item) { day in
                AutomationSettings.pin(.init(accountId: account.id, key: item.key, merchant: item.merchant,
                                             amount: item.amount, day: day))
                pins = AutomationSettings.pins
            }
        }
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: [.commaSeparatedText, .plainText]) { result in
            importStatement(result)
        }
        .alert("Statement Imported", isPresented: Binding(
            get: { importSummary != nil }, set: { if !$0 { importSummary = nil } }),
               presenting: importSummary) { summary in
            if !summary.unmatched.isEmpty {
                Button("Delete \(summary.unmatched.count) unmatched", role: .destructive) {
                    do {
                        try CoreLogic.StatementImport.deleteUnmatched(ids: summary.unmatched.map(\.id), in: ctx)
                    } catch {
                        saveError = "The unmatched charges weren’t deleted."
                    }
                }
            }
            Button("OK") {}
        } message: { summary in
            Text(summaryText(summary))
        }
        .saveErrorAlert($saveError)
        .overlay {
            // The Funds section would sit under it.
            if rows.isEmpty, !showsFunds {
                ContentUnavailableView(
                    search.isEmpty ? "No Transactions" : "No Matches",
                    systemImage: "list.bullet.rectangle",
                    description: Text(search.isEmpty
                        ? "Nothing booked to this account yet."
                        : "Nothing matches “\(search)”."))
            }
        }
    }

    private func recurringSection(_ recurring: [CoreLogic.Recurring.Item]) -> some View {
        Section {
            ForEach(recurring) { item in
                let pinned = accountPins.contains { $0.key == item.key }
                RecurringRow(item: item, currency: account.currency, pinned: pinned) { book(item) }
                    .contextMenu {
                        Button("Pin to day…", systemImage: "pin") { pinning = item }
                        if pinned {
                            Button("Unpin", systemImage: "pin.slash") {
                                AutomationSettings.unpin(accountId: account.id, key: item.key)
                                pins = AutomationSettings.pins
                            }
                        }
                    }
            }
        } header: {
            HStack {
                Text("Recurring")
                Spacer()
                let unbooked = recurring.filter { $0.bookedAt == nil }.reduce(Decimal(0)) { $0 + $1.amount }
                if unbooked != 0 {
                    Text("\(Money.format(unbooked, currency: account.currency)) not booked yet")
                }
            }
        }
    }

    private func book(_ item: CoreLogic.Recurring.Item) {
        do {
            let tx = try CoreLogic.Transactions.createManual(
                account: account, amount: -item.amount, bookedAt: .now,
                description: item.merchant, counterparty: item.merchant, in: ctx)
            _ = try? CoreLogic.Categorize.applyRulesToTransactions(in: ctx, txIds: [tx.id])
        } catch {
            saveError = "The charge wasn’t booked."
        }
    }

    private func importStatement(_ result: Result<URL, Error>) {
        guard case let .success(url) = result else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            importSummary = try CoreLogic.StatementImport.importCSV(text, into: account, in: ctx)
        } catch CoreLogic.StatementCSV.ParseError.missingColumns(let columns) {
            saveError = columns == ["Referencia"]
                ? "Export the Amex CSV with “Incluir todos los detalles de la operación” ticked."
                : "That doesn’t look like a Revolut or Amex statement (missing \(columns.joined(separator: ", ")))."
        } catch {
            saveError = "The statement wasn’t imported."
        }
    }

    private func summaryText(_ s: CoreLogic.StatementImport.Summary) -> String {
        var lines = [
            "\(s.inserted) new charges added.",
            "\(s.matchedManual) already logged by hand, now linked to the statement.",
        ]
        if s.skippedDuplicate > 0 { lines.append("\(s.skippedDuplicate) already imported.") }
        if s.skippedTransfers > 0 { lines.append("\(s.skippedTransfers) top-ups or card payments skipped (they come in as transfers).") }
        if s.skippedNotCompleted > 0 { lines.append("\(s.skippedNotCompleted) pending/reverted rows ignored.") }
        if !s.errors.isEmpty { lines.append("\(s.errors.count) rows couldn’t be read.") }
        if !s.unmatched.isEmpty {
            lines.append("\(s.unmatched.count) logged charges aren’t on the statement:")
            for u in s.unmatched.prefix(8) {
                let label = [u.bookedAt.formatted(date: .abbreviated, time: .omitted),
                             Money.format(u.amount, currency: account.currency), u.description]
                lines.append(label.compactMap { $0 }.joined(separator: " · "))
            }
            if s.unmatched.count > 8 { lines.append("…") }
        }
        return lines.joined(separator: "\n")
    }

    private func reloadBalance() {
        guard accountIsLive else { return }
        if account.group?.kind == .investment,
           let valued = (try? CoreLogic.Accounts.displayBalancesEur([account], in: ctx))?[account.id] {
            nativeBalance = valued
            balanceCurrency = "EUR"
        } else {
            nativeBalance = CoreLogic.Accounts.computeNativeBalances([account], in: ctx)[account.id]
            balanceCurrency = nil
        }
    }

    private func reloadFunds() {
        funds = isInvestment ? FundHoldings.load(for: account, in: ctx) : nil
    }
}

private struct RecurringRow: View {
    let item: CoreLogic.Recurring.Item
    let currency: String
    let pinned: Bool
    let onBook: () -> Void

    private var isOverdue: Bool {
        item.bookedAt == nil && Calendar.current.component(.day, from: .now) > item.expectedDay + 3
    }

    private var status: String {
        if let booked = item.bookedAt {
            return "Booked \(booked.formatted(.dateTime.day().month()))"
        }
        if pinned { return (isOverdue ? "Overdue · " : "") + "day \(item.expectedDay)" }
        return (isOverdue ? "Overdue · " : "") + "Expected around day \(item.expectedDay)"
    }

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.merchant).lineLimit(1)
                (pinned ? Text("\(Image(systemName: "pin.fill")) \(status)") : Text(status))
                    .font(.caption)
                    .foregroundStyle(isOverdue ? Color.orange : Color.secondary)
            }
            Spacer()
            Text(Money.format(item.amount, currency: currency))
                .font(.readout(.body))
            if item.bookedAt == nil {
                Button("Book", action: onBook)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }
}

private struct PinDaySheet: View {
    let item: CoreLogic.Recurring.Item
    let onSave: (Int) -> Void
    @State private var day: Int
    @Environment(\.dismiss) private var dismiss

    init(item: CoreLogic.Recurring.Item, onSave: @escaping (Int) -> Void) {
        self.item = item
        self.onSave = onSave
        _day = State(initialValue: item.expectedDay)
    }

    var body: some View {
        NavigationStack {
            Form {
                Stepper("Day \(day)", value: $day, in: 1...31)
            }
            .navigationTitle(item.merchant)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { onSave(day); dismiss() }
                }
            }
        }
        .presentationDetents([.height(200)])
    }
}

private struct AccountDetailHeader: View {
    let account: Account
    // Computed by CoreLogic (anchor + Σ since anchor, or opening + Σ all). Reading
    // `account.balance` here showed 0,00 on every manual/anchored account, because that
    // column only holds a bank-reported figure.
    let balance: Decimal?
    let currency: String

    // One string, so it wraps between words at large sizes rather than per-fragment.
    private var meta: String {
        var parts = [account.type.label]
        if account.alias != nil { parts.append(account.name) }
        if account.excluded { parts.append("hidden from balance") }
        if account.archived { parts.append("archived") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        InstrumentPanel {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                HStack(spacing: Theme.Space.s) {
                    BankBadge(account: account, size: 28)
                    PanelLabel(text: account.institution)
                }
                Text(balance.map { Money.format($0, currency: currency) } ?? "—")
                    .font(.readout(.largeTitle, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(meta)
                    .axLineLimit(1)
                    .font(.caption)
                .foregroundStyle(.white.opacity(0.6))
            }
        }
        .accessibilityElement(children: .combine)
    }
}

#if DEBUG
#Preview {
    NavigationStack {
        AccountDetailView(account: PreviewData.sampleAccount)
    }
    .modelContainer(PreviewData.container)
}
#endif
