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
    @State private var valuing: Account?
    @State private var period: CoreLogic.Investments.Period = .all
    @State private var refreshError: String?
    @State private var refreshNotices: [String] = []

    private func reload() {
        let scope = SpaceScope.resolve(rawCurrentId: currentSpaceId, spaces: spaces)
        guard let current = scope.currentId, let def = scope.defaultId else {
            vm = .empty; return
        }
        vm = InvestmentsModel.load(spaceId: current, defaultId: def, period: period, in: ctx)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let vm, !vm.rows.isEmpty {
                    List {
                        Section {
                            SummaryCard(title: "PORTFOLIO VALUE", vm: vm, period: period)
                                .listRowInsets(EdgeInsets(top: Theme.Space.s, leading: Theme.Space.m,
                                                          bottom: Theme.Space.s, trailing: Theme.Space.m))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                            Picker("Period", selection: $period) {
                                ForEach(CoreLogic.Investments.Period.allCases, id: \.self) {
                                    Text($0.label).tag($0)
                                }
                            }
                            .pickerStyle(.segmented)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                        }
                        if vm.series.count > 1 {
                            Section("Value over time") {
                                ValueChart(series: filteredSeries(vm).map(ValueChart.Point.init))
                            }
                        }
                        Section {
                            ForEach(vm.rows) { row in
                                Button {
                                    valuing = account(for: row.id)
                                } label: {
                                    AccountMetricRow(row: row, period: period)
                                }
                                .tint(.primary)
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
                                    Text("Tap an account to set what it's worth and what you've paid in. Pull down to refresh live prices.")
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
            .navigationTitle("Investments")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { SpacePicker() }
            }
        }
        .sheet(item: $valuing) { RecordValuationView(account: $0) }
        .task {
            #if DEBUG
            if let raw = ProcessInfo.processInfo.environment["UITEST_INV_PERIOD"],
               let p = CoreLogic.Investments.Period(rawValue: raw) { period = p }
            #endif
            reload()
            #if DEBUG
            if UITestHooks.presentSheet == "valuation", let id = vm?.rows.first?.id {
                valuing = account(for: id)
            }
            #endif
        }
        .onChange(of: currentSpaceId) { reload() }
        .onChange(of: period) { reload() }
        .reloadOnModelChange { reload() }
    }

    private func account(for id: UUID) -> Account? {
        try? ctx.fetch(FetchDescriptor<Account>(predicate: #Predicate { $0.id == id })).first
    }

    private func filteredSeries(_ vm: InvestmentsModel) -> [CoreLogic.Investments.PortfolioSeriesPoint] {
        guard let start = CoreLogic.Investments.periodStartDate(period) else { return vm.series }
        return vm.series.filter { $0.date >= start }
    }
}

private struct AccountMetricRow: View {
    let row: InvestmentsModel.Row
    let period: CoreLogic.Investments.Period

    private var gain: Decimal? { period == .all ? row.pnlEur : row.periodGainEur }
    private var gainPct: Decimal? { period == .all ? row.pnlPct : row.periodGainPct }
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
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
