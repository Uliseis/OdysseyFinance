import SwiftUI
import SwiftData
import CoreModel
import CoreLogic

struct AccountsView: View {
    @Query(sort: [SortDescriptor(\AccountSpace.sortOrder),
                  SortDescriptor(\AccountSpace.createdAt)])
    private var spaces: [AccountSpace]

    @Query(sort: [SortDescriptor(\AccountGroup.sortOrder)])
    private var groups: [AccountGroup]

    @Query(sort: [SortDescriptor(\Account.name)])
    private var accounts: [Account]

    @AppStorage(SpaceSelection.key) private var currentSpaceId = ""
    @Environment(\.modelContext) private var ctx
    @State private var eurBalances: [UUID: Decimal] = [:]
    @State private var sections: [GroupSection] = []
    @State private var spaceTotal: Decimal = 0
    @State private var accountCount: Int = 0
    @State private var editingAccount: AccountEdit?
    @State private var anchoringAccount: Account?
    @State private var interestAccount: Account?
    @State private var path = NavigationPath()
    @State private var unfolded: Set<String> = []

    // Cached current-space layout: non-archived accounts grouped by AccountGroup
    // (sortOrder), nil ⇒ Other. Built in rebuild() so grouping runs only on input or
    // store changes — not on every body render.
    private struct GroupSection: Identifiable {
        let id: String
        let title: String
        let accounts: [Account]
        // Two or more at zero fold into one row; folding a single one would save nothing.
        let empty: [Account]

        init(id: String, title: String, accounts: [Account], balances: [UUID: Decimal]) {
            self.id = id
            self.title = title
            let empty = accounts.filter { balances[$0.id] == 0 }
            self.empty = empty.count > 1 ? empty : []
            self.accounts = empty.count > 1 ? accounts.filter { balances[$0.id] != 0 } : accounts
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    AccountsSummaryHeader(total: spaceTotal, accountCount: accountCount)
                        .listRowInsets(EdgeInsets(top: Theme.Space.s, leading: Theme.Space.m,
                                                  bottom: Theme.Space.s, trailing: Theme.Space.m))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                ForEach(sections) { section in
                    Section(section.title) {
                        ForEach(section.accounts) { account in
                            row(for: account)
                        }
                        if !section.empty.isEmpty {
                            foldRow(section)
                            if unfolded.contains(section.id) {
                                ForEach(section.empty) { account in
                                    row(for: account)
                                }
                            }
                        }
                    }
                }
            }
            .scrollEdgeEffectStyle(.soft, for: .all)
            .refreshable { reload() }
            .navigationDestination(for: Account.self) { AccountDetailView(account: $0) }
            .navigationDestination(for: FundRoute.self) { FundDetailView(route: $0) }
            .navigationTitle("Accounts")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { SpacePicker() }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { editingAccount = AccountEdit() } label: {
                        Label("New Account", systemImage: "plus")
                    }
                }
            }
            .sheet(item: $editingAccount, content: AccountFormView.init)
            .sheet(item: $anchoringAccount, content: BalanceAnchorView.init)
            .sheet(item: $interestAccount, content: AddInterestView.init)
            .overlay {
                if sections.isEmpty {
                    ContentUnavailableView("No Accounts", systemImage: "creditcard",
                                           description: Text("Connect a bank in Settings, or add one by hand with the + button."))
                }
            }
        }
        .task {
            reload()
            #if DEBUG
            if UITestHooks.presentSheet == "account-new" { editingAccount = AccountEdit() }
            if UITestHooks.presentSheet == "account-edit",
               let first = accounts.first(where: { !$0.archived }) {
                editingAccount = AccountEdit(first)
            }
            if UITestHooks.presentSheet == "interest",
               let first = accounts.first(where: { !$0.archived }) {
                interestAccount = first
            }
            if UITestHooks.presentSheet == "anchor",
               let first = accounts.first(where: { !$0.archived }) {
                anchoringAccount = first
            }
            // The first account holding funds, then its first held fund, through this tab's stack.
            if UITestHooks.presentSheet == "fund-accounts", path.isEmpty {
                for account in accounts where !account.archived {
                    guard let holdings = FundHoldings.load(for: account, in: ctx),
                          let fund = holdings.held.first else { continue }
                    path.append(account)
                    path.append(holdings.route(fund))
                    break
                }
            }
            #endif
        }
        .onChange(of: currentSpaceId) { rebuild() }
        .reloadOnModelChange { reload() }
    }

    private func foldRow(_ section: GroupSection) -> some View {
        let open = unfolded.contains(section.id)
        return Button {
            withAnimation(.snappy) { unfolded.formSymmetricDifference([section.id]) }
        } label: {
            HStack {
                Text("\(section.empty.count) accounts at \(Money.format(0, currency: "EUR"))")
                    .font(.subheadline)
                Spacer(minLength: Theme.Space.s)
                Image(systemName: "chevron.down")
                    .font(.footnote.weight(.semibold))
                    .rotationEffect(.degrees(open ? 180 : 0))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(.secondary)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityValue(open ? "Expanded" : "Collapsed")
    }

    @ViewBuilder
    private func row(for account: Account) -> some View {
        NavigationLink(value: account) {
            AccountRow(account: account, eur: eurBalances[account.id])
        }
        .swipeActions(edge: .leading) {
            Button { anchoringAccount = account } label: {
                Label("Set Balance", systemImage: "scalemass")
            }
            .tint(.brand)
        }
        .swipeActions(edge: .trailing) {
            Button { interestAccount = account } label: {
                Label("Add Interest", systemImage: "percent")
            }
            .tint(.positiveAmount)
            Button { editingAccount = AccountEdit(account) } label: {
                Label("Edit", systemImage: "pencil")
            }
            .tint(.gray)
        }
    }

    private func reload() {
        eurBalances = (try? CoreLogic.Accounts.displayBalancesEur(accounts, in: ctx)) ?? [:]
        rebuild()
    }

    private func rebuild() {
        let scope = SpaceScope.resolve(rawCurrentId: currentSpaceId, spaces: spaces)
        let visible = accounts.filter { !$0.archived && scope.includes($0) }
        accountCount = visible.count
        spaceTotal = visible
            .filter { CoreLogic.AccountStatus.isCountedInCashNetWorth($0) }
            .reduce(Decimal(0)) { $0 + (eurBalances[$1.id] ?? 0) }

        var built: [GroupSection] = []
        for group in groups {
            let rows = visible.filter { $0.group?.id == group.id }
            if !rows.isEmpty {
                built.append(GroupSection(id: group.id.uuidString, title: group.name, accounts: rows, balances: eurBalances))
            }
        }
        let ungrouped = visible.filter { $0.group == nil }
        if !ungrouped.isEmpty {
            built.append(GroupSection(id: "ungrouped", title: "Other", accounts: ungrouped, balances: eurBalances))
        }
        sections = built
    }
}

// Sum of every visible account balance in the space, cards included. The Dashboard's
// "Cash" stat is deliberately narrower (it splits liabilities out) — hence the
// different label. Counterpart to
// the Dashboard hero (light, type-on-surface; the dark panel stays unique to
// the Dashboard).
private struct AccountsSummaryHeader: View {
    let total: Decimal
    let accountCount: Int

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text("TOTAL BALANCE")
                .font(.caption2.weight(.semibold))
                .tracking(1.4)
                .foregroundStyle(.secondary)
            Text(Money.format(total, currency: "EUR"))
                .font(.readout(.largeTitle, weight: .bold))
                .foregroundStyle(.primary)
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text("^[\(accountCount) account](inflect: true) in this space")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct AccountRow: View {
    let account: Account
    let eur: Decimal?

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            BankBadge(account: account)
            AdaptiveStack(spacing: Theme.Space.xs) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.displayName)
                        .font(.body)
                        .axLineLimit(1)
                    Text(account.institution)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .axLineLimit(1)
                }
                Spacer(minLength: Theme.Space.s)
                if let eur {
                    MoneyText(amount: eur)
                } else {
                    Text("—")
                        .font(.body.monospacedDigit())
                        .fontDesign(.rounded)
                        .foregroundStyle(.secondary)
                }
            }
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        }
        .opacity(account.excluded ? 0.55 : 1)
        .accessibilityElement(children: .combine)
    }
}

#if DEBUG
#Preview {
    AccountsView()
        .modelContainer(PreviewData.container)
}
#endif
