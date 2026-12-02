import SwiftUI
import SwiftData
import CoreModel
import CoreLogic

// One investment account as the tab shows the whole portfolio: its value against what went
// in, over time, and what it has returned.
struct InvestmentAccountView: View {
    let account: Account
    @Environment(\.modelContext) private var ctx
    @State private var period: CoreLogic.Investments.Period
    @State private var vm: InvestmentsModel?
    @State private var funds: FundHoldings?
    @State private var stocks: CoreLogic.Stocks.Holdings?
    @State private var hasStatements = false
    // Settings → Trading 212's Follow Trading 212 History switch, off by default.
    @AppStorage(CoreLogic.Trading212Sync.followHistoryKey) private var followsHistory = false
    @State private var valuing = false

    init(account: Account, period: CoreLogic.Investments.Period) {
        self.account = account
        _period = State(initialValue: period)
    }

    private var accountIsLive: Bool { account.modelContext != nil && !account.isDeleted }

    var body: some View {
        ScrollViewReader { proxy in
            list
                .task {
                    reload()
                    #if DEBUG
                    if UITestHooks.presentSheet == "valuation" { valuing = true }
                    if let target = UITestHooks.scrollTo {
                        try? await Task.sleep(for: .milliseconds(400))
                        proxy.scrollTo(target, anchor: .top)
                    }
                    #endif
                }
        }
    }

    private var list: some View {
        List {
            if let vm {
                Section {
                    SummaryCard(title: "ACCOUNT VALUE", vm: vm, period: period)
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
                        ValueChart(series: vm.series(in: period).map(ValueChart.Point.init))
                    }
                }
                if let metrics = vm.metrics[account.id] {
                    InvestmentDetailsSection(metrics: metrics)
                }
                if let funds, let pnl = vm.metrics[account.id]?.pnlEur,
                   let breakdown = CoreLogic.Funds.pnlBreakdown(pnlEur: pnl, positions: funds.positions) {
                    PnlBreakdownSection(breakdown: breakdown).id("pnl")
                }
                if let stocks {
                    StocksPnlSection(holdings: stocks).id("pnl")
                }
            }
            if let funds {
                FundsSection(holdings: funds, onImport: nil).id("funds")
            }
            if let stocks {
                StocksSection(holdings: stocks, accountId: account.id, historyNotFollowed: historyNotFollowed)
                    .id("stocks")
            }
            if accountIsLive {
                Section {
                    NavigationLink(value: account) {
                        HStack(spacing: Theme.Space.m) {
                            IconBadge(systemName: "list.bullet.rectangle")
                            Text("Transactions")
                        }
                    }
                }
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .navigationTitle(accountIsLive ? account.displayName : "")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: Account.self) { AccountDetailView(account: $0) }
        .navigationDestination(for: FundRoute.self) { FundDetailView(route: $0) }
        .navigationDestination(for: StockRoute.self) { StockView(route: $0) }
        .toolbar {
            if accountIsLive {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { valuing = true } label: {
                        Label("Record Valuation", systemImage: "square.and.pencil")
                    }
                }
            }
        }
        .sheet(isPresented: $valuing) { RecordValuationView(account: account) }
        .onChange(of: period) { reload() }
        .reloadOnModelChange { reload() }
    }

    // The account's statements are imported, so its history could follow from the API.
    private var historyNotFollowed: Bool { !followsHistory && hasStatements }

    private func reload() {
        guard accountIsLive else { vm = nil; funds = nil; stocks = nil; hasStatements = false; return }
        let vm = InvestmentsModel.load(account: account, period: period, in: ctx)
        self.vm = vm
        funds = FundHoldings.load(for: account, in: ctx)
        guard account.liveValueSource == CoreLogic.InvestmentRefresh.trading212Source else {
            stocks = nil
            hasStatements = false
            return
        }
        // The breakdown explains the P&L the header shows, so it takes the header's figures.
        let metrics = vm.metrics[account.id]
        stocks = CoreLogic.Stocks.holdings(
            for: account, cache: DeviceCaches.trading212(), pnlEur: metrics?.pnlEur,
            costBasisEur: metrics?.costBasisEur, in: ctx)
        hasStatements = (try? CoreLogic.Trading212Sync.follows(account, in: ctx)) == true
    }
}

// The account's all-time P&L as its funds' gains and the rest, adding up to the cent.
private struct PnlBreakdownSection: View {
    let breakdown: CoreLogic.Funds.PnlBreakdown

    var body: some View {
        Section {
            LabeledContent("Funds, unrealised") { SignedMoney(amount: breakdown.fundsUnrealisedEur) }
            LabeledContent("Funds, realised") { SignedMoney(amount: breakdown.fundsRealisedEur) }
            LabeledContent("Cash, interest, fees and timing") { SignedMoney(amount: breakdown.otherEur) }
            LabeledContent {
                SignedMoney(amount: breakdown.totalEur).fontWeight(.semibold)
            } label: {
                Text("All-time P&L").fontWeight(.semibold)
            }
        } header: {
            Text("Where the P&L comes from")
        } footer: {
            Text("Fund gains are first in, first out. The rest is what the cash at the broker earned or paid "
                 + "in interest and fees, and any gap between the latest valuation and today’s fund prices.")
        }
    }
}

private struct InvestmentDetailsSection: View {
    let metrics: CoreLogic.Investments.AccountMetrics

    private var lastValued: String {
        metrics.latestAsOf?.formatted(.dateTime.day().month(.abbreviated).year()) ?? "Not valued yet"
    }

    var body: some View {
        Section("Details") {
            LabeledContent {
                Text(lastValued)
            } label: {
                Text("Last valuation")
                if metrics.isLive {
                    // heroAccent is tuned for the dark panel; on a light row it washes out.
                    Text("\(Text(Image(systemName: "bolt.fill")).foregroundStyle(Color.brand)) Live price")
                        .accessibilityLabel("Live price")
                } else if metrics.isStale {
                    Text("Needs a refresh")
                }
            }
            if metrics.contributionsSinceValueEur != 0 {
                LabeledContent("Paid in since then") { MoneyText(amount: metrics.contributionsSinceValueEur) }
            }
            LabeledContent("Capital in") {
                if let capitalIn = metrics.capitalInEur {
                    MoneyText(amount: capitalIn)
                } else {
                    Text("—")
                }
            }
            if metrics.distributionsEur != 0 {
                LabeledContent("Income received") { MoneyText(amount: metrics.distributionsEur) }
            }
            if metrics.capitalReturnedEur != 0 {
                LabeledContent("Capital returned") { MoneyText(amount: metrics.capitalReturnedEur) }
            }
            // Only meaningful once something has come back out, as on Record Valuation.
            if metrics.distributionsEur != 0 || metrics.capitalReturnedEur != 0,
               let total = metrics.totalReturnEur {
                LabeledContent("Total return") {
                    Text(signed(total, pct: metrics.totalReturnPct))
                        .font(.readout(.body))
                        .foregroundStyle(Theme.amountColor(total))
                }
            }
        }
    }

    private func signed(_ amount: Decimal, pct: Decimal?) -> String {
        let text = Money.format(amount, currency: "EUR")
        let base = amount > 0 ? "+\(text)" : text
        guard let pct else { return base }
        return "\(base)  (\(pct.formatted(.percent.precision(.fractionLength(1)))))"
    }
}

#if DEBUG
#Preview {
    let ctx = PreviewData.container.mainContext
    let account = (try? ctx.fetch(FetchDescriptor<Account>()))?.first { $0.group?.kind == .investment }
    NavigationStack {
        if let account { InvestmentAccountView(account: account, period: .all) }
    }
    .modelContainer(PreviewData.container)
}
#endif
