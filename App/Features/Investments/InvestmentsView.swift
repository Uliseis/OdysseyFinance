import SwiftUI
import SwiftData
import CoreModel
import CoreLogic

struct InvestmentsView: View {
    @Environment(\.modelContext) private var ctx
    @Query(sort: [SortDescriptor(\AccountSpace.sortOrder),
                  SortDescriptor(\AccountSpace.createdAt)])
    private var spaces: [AccountSpace]
    @AppStorage(SpaceSelection.key) private var currentSpaceId = ""
    @State private var vm: InvestmentsModel?
    @State private var path = NavigationPath()
    @State private var period: CoreLogic.Investments.Period = .all
    @State private var refreshError: String?
    @State private var refreshNotices: [String] = []

    private func reload() {
        let scope = SpaceScope.resolve(rawCurrentId: currentSpaceId, spaces: spaces)
        guard let current = scope.currentId, let def = scope.defaultId else {
            vm = .empty; return
        }
        vm = InvestmentsModel.load(spaceId: current, defaultId: def, in: ctx)
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let vm, !vm.rows.isEmpty {
                    List {
                        Section {
                            SummaryCard(title: "PORTFOLIO VALUE", vm: vm, period: period)
                                .instrumentPanelRow()
                            Picker("Period", selection: $period) {
                                ForEach(CoreLogic.Investments.Period.allCases, id: \.self) {
                                    Text($0.label).tag($0)
                                }
                            }
                            .pickerStyle(.segmented)
                            .listRowInsets(.horizontal, 0)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                        }
                        if vm.series.count > 1 {
                            Section("Value over time") {
                                ValueChart(series: vm.series(in: period).map(ValueChart.Point.init))
                            }
                        }
                        Section {
                            ForEach(vm.rows) { row in
                                NavigationLink(value: row.id) {
                                    AccountMetricRow(row: row, period: period)
                                }
                            }
                        } header: {
                            Text("Accounts")
                        } footer: {
                            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                                if let refreshError {
                                    Text(refreshError).foregroundStyle(.orange)
                                }
                                // Nothing was refused, so not in the error colour.
                                ForEach(refreshNotices, id: \.self) { notice in
                                    Label(notice, systemImage: "info.circle")
                                }
                                if refreshError == nil && refreshNotices.isEmpty {
                                    Text("Tap an account for its value over time, returns and transactions. Pull down to refresh live prices.")
                                }
                            }
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "No Investments",
                        systemImage: "chart.line.uptrend.xyaxis",
                        description: Text("Investment accounts with valuations appear here.")
                    )
                }
            }
            .scrollEdgeEffectStyle(.soft, for: .all)
            // Pull-to-refresh fetches live prices immediately. The foreground sync is throttled
            // to 15 minutes, which is right for a background refresh but wrong for someone who
            // just pulled the list down asking for today's number.
            .refreshable {
                let outcome = await CoreLogic.InvestmentRefresh.run(in: ctx)
                refreshError = outcome.failures.first
                refreshNotices = outcome.notices
                reload()
            }
            .navigationDestination(for: UUID.self) { id in
                if let account = account(for: id) {
                    InvestmentAccountView(account: account, period: period)
                }
            }
            .navigationTitle("Investments")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { SpacePicker() }
            }
        }
        .task {
            #if DEBUG
            if let raw = ProcessInfo.processInfo.environment["UITEST_INV_PERIOD"],
               let p = CoreLogic.Investments.Period(rawValue: raw) { period = p }
            #endif
            reload()
            #if DEBUG
            // The valuation sheet opens on the account's screen.
            if ["investment-account", "valuation"].contains(UITestHooks.presentSheet),
               let id = vm?.rows.first?.id, path.isEmpty {
                path.append(id)
            }
            // The first account holding funds, then its first held or sold fund.
            if let hook = UITestHooks.presentSheet, ["fund", "fund-sold"].contains(hook), path.isEmpty {
                for row in vm?.rows ?? [] {
                    guard let account = account(for: row.id),
                          let holdings = FundHoldings.load(for: account, in: ctx),
                          let fund = hook == "fund" ? holdings.held.first : holdings.sold.first else { continue }
                    path.append(row.id)
                    path.append(holdings.route(fund))
                    break
                }
            }
            // The first account valued from Trading 212 with broker events, then its first held or
            // sold stock, or the one UITEST_STOCK names.
            if let hook = UITestHooks.presentSheet, ["t212-account", "stock", "stock-sold"].contains(hook), path.isEmpty {
                for row in vm?.rows ?? [] {
                    guard let account = account(for: row.id),
                          let holdings = CoreLogic.Stocks.holdings(
                            for: account, cache: Trading212CacheFile().load(), pnlEur: nil, costBasisEur: nil, in: ctx)
                    else { continue }
                    let stocks = hook == "stock" ? holdings.held : holdings.sold
                    let stock = UITestHooks.stock.flatMap { key in (holdings.held + holdings.sold).first { $0.id == key } }
                        ?? stocks.first
                    if hook != "t212-account" && stock == nil { continue }
                    path.append(row.id)
                    if hook != "t212-account", let stock {
                        path.append(StockRoute(accountId: account.id, instrumentKey: stock.id))
                    }
                    break
                }
            }
            #endif
        }
        .onChange(of: currentSpaceId) { reload() }
        .reloadOnModelChange { reload() }
    }

    private func account(for id: UUID) -> Account? {
        try? ctx.fetch(FetchDescriptor<Account>(predicate: #Predicate { $0.id == id })).first
    }
}

private struct AccountMetricRow: View {
    let row: InvestmentsModel.Row
    let period: CoreLogic.Investments.Period

    private var gain: Decimal? { period == .all ? row.pnlEur : row.periodGains[period]?.gainEur }
    private var gainPct: Decimal? { period == .all ? row.pnlPct : row.periodGains[period]?.gainPct }
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            BankBadge(institution: row.institution, fallbackSymbol: row.symbol)
            figures.alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        }
    }

    private var figures: some View {
        AdaptiveStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name).axLineLimit(1)
                HStack(spacing: 4) {
                    if row.isLive {
                        // heroAccent is tuned for the dark panel; on a light row it washes out.
                        Image(systemName: "bolt.fill").font(.caption2)
                            .foregroundStyle(Color.brand)
                            .accessibilityLabel("Live price")
                    }
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                if let days = row.priceDays {
                    Text(FundHoldings.pricesFrom(days)).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: typeSize.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                if let v = row.valueEur {
                    MoneyText(amount: v)
                } else {
                    Text("—").font(.body.monospacedDigit()).foregroundStyle(.secondary)
                }
                if let pnl = gain {
                    Text(pnlLabel(pnl, gainPct))
                        .font(.caption.monospacedDigit())
                        .fontDesign(.rounded)
                        .foregroundStyle(Theme.amountColor(pnl))
                } else {
                    Text("No cost basis")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if period == .all, let rate = row.annualReturnRate {
                    Text("\(InvestmentsModel.yearlyRate(rate)) a year")
                        .font(.caption2.monospacedDigit())
                        .fontDesign(.rounded)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // Surfaces the two things a typed valuation can't tell you on its own: money that landed
    // after it, and that it's old enough to be worth refreshing.
    private var subtitle: String {
        if row.contributionsSinceValueEur != 0 {
            return "incl. \(Money.format(row.contributionsSinceValueEur, currency: "EUR")) paid in"
        }
        if row.isStale { return "\(row.group) · needs a refresh" }
        return row.group
    }

    private func pnlLabel(_ pnl: Decimal, _ pct: Decimal?) -> String {
        let a = Money.format(pnl, currency: "EUR")
        guard let pct else { return a }
        return "\(a) · \(pct.formatted(.percent.precision(.fractionLength(1))))"
    }
}

#if DEBUG
#Preview {
    InvestmentsView()
        .modelContainer(PreviewData.container)
}
#endif
