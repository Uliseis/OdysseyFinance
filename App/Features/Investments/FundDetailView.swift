import SwiftUI
import SwiftData
import CoreModel
import CoreLogic

// Value-based so the same link works in the Investments and the Accounts stacks.
struct FundRoute: Hashable {
    let accountId: UUID
    let isin: String
}

// One fund of an investment account, from its trades (D16) and the prices cached on this
// device (D17).
struct FundDetail {
    struct TradeRow: Identifiable {
        // Its index among the account's trades.
        let id: Int
        let trade: CoreLogic.Funds.Trade
        // What a sale realised, first in, first out.
        let realisedEur: Decimal?
    }

    let isin: String
    let name: String?
    let position: CoreLogic.Funds.Position
    let priceCurrency: String?
    let priceDay: Date?
    let hasYear: Bool
    let series: [CoreLogic.Funds.FundDay]
    let annualReturn: CoreLogic.Investments.AnnualReturn?
    // Newest first.
    let trades: [TradeRow]

    var label: String { name ?? isin }
    var isHeld: Bool { position.units > 0 }
    var firstTradeDay: Date? { trades.last?.trade.date }
    var lastTradeDay: Date? { trades.first?.trade.date }
    var totalGainEur: Decimal? { position.unrealisedGainEur.map { $0 + position.realisedGainEur } }

    // Held, or sold within the year a fetch reaches, so the year can show it.
    var wantsYear: Bool {
        guard !hasYear else { return false }
        return isHeld || lastTradeDay.map { Date.now.timeIntervalSince($0) < 365 * 86_400 } ?? false
    }

    @MainActor
    static func load(_ route: FundRoute, in ctx: ModelContext, now: Date = .now) -> FundDetail? {
        let id = route.accountId
        guard let account = try? ctx.fetch(FetchDescriptor<Account>(predicate: #Predicate { $0.id == id })).first,
              let all = try? CoreLogic.FundTrades.trades(for: account, in: ctx) else { return nil }
        let cache = FundPriceCacheFile().load() ?? CoreLogic.FundPriceCache()
        guard let position = CoreLogic.Funds.positions(all, prices: cache.eurPrices).first(where: { $0.isin == route.isin })
        else { return nil }
        let entry = cache.funds[route.isin]
        let gains = CoreLogic.Funds.saleGains(all)
        let trades = all.indices.filter { all[$0].isin == route.isin }
            .map { TradeRow(id: $0, trade: all[$0], realisedEur: gains[$0]) }
            .sorted { ($0.trade.date, $0.id) > ($1.trade.date, $1.id) }
        let prices = entry?.currency == "EUR" ? entry?.dailyPrices ?? [] : []
        return FundDetail(
            isin: route.isin, name: entry?.name, position: position, priceCurrency: entry?.currency,
            priceDay: entry?.priceDay, hasYear: entry?.yearFetchedDay != nil,
            series: CoreLogic.Funds.series(isin: route.isin, trades: all, prices: prices, through: now),
            annualReturn: CoreLogic.Funds.annualReturn(isin: route.isin, trades: all, valueEur: position.valueEur, now: now),
            trades: trades)
    }

    // A UTC day, as the trades and prices are dated. Non-breaking, so a wrapped caption never
    // splits "14 / May 2026".
    static func day(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: .gmt))
            .replacingOccurrences(of: " ", with: "\u{00A0}")
    }
}

struct FundDetailView: View {
    let route: FundRoute
    @Environment(\.modelContext) private var ctx
    @State private var fund: FundDetail?
    @State private var loaded = false
    @State private var period: CoreLogic.Investments.Period = .all
    @State private var yearFetch = YearFetch.idle
    @Environment(\.scenePhase) private var scenePhase

    private enum YearFetch: Equatable {
        case idle
        case running
        case note(String)
    }

    var body: some View {
        ScrollViewReader { proxy in
            list
                .task {
                    reload()
                    #if DEBUG
                    if let target = UITestHooks.scrollTo {
                        try? await Task.sleep(for: .milliseconds(400))
                        proxy.scrollTo(target, anchor: .top)
                    }
                    #endif
                    await fetchYearIfNeeded()
                }
        }
    }

    private var list: some View {
        List {
            if let fund {
                let periods = offeredPeriods(fund)
                Section {
                    FundSummaryCard(fund: fund)
                        .listRowInsets(EdgeInsets(top: Theme.Space.s, leading: Theme.Space.m,
                                                  bottom: Theme.Space.s, trailing: Theme.Space.m))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    if periods.count > 1 {
                        Picker("Period", selection: $period) {
                            ForEach(periods, id: \.self) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                }
                chartSection(fund, period: periods.contains(period) ? period : .all)
                FundPositionSection(fund: fund).id("position")
                FundTradesSection(fund: fund).id("trades")
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .navigationTitle(fund?.label ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if loaded, fund == nil {
                ContentUnavailableView("No Such Fund", systemImage: "chart.line.uptrend.xyaxis",
                                       description: Text("The account no longer holds trades in this fund."))
            }
        }
        .reloadOnModelChange { reload() }
        // A fetch a background expiry cancelled is asked for again when the app comes back.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await fetchYearIfNeeded() } }
        }
    }

    @ViewBuilder
    private func chartSection(_ fund: FundDetail, period: CoreLogic.Investments.Period) -> some View {
        let points = chartPoints(fund, in: period)
        // Prices that start after the first buy: the chart can't show the months before.
        let late: (from: Date, firstBuy: Date)? = {
            guard let from = fund.series.first?.date, let first = fund.firstTradeDay, from > first else { return nil }
            return (from, first)
        }()
        if points.count >= 2 || yearFetch != .idle {
            Section {
                if points.count >= 2 {
                    ValueChart(series: points)
                }
                if yearFetch == .running {
                    Label {
                        Text("Fetching a year of prices…")
                    } icon: {
                        ProgressView()
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            } header: {
                Text("Value over time")
            } footer: {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    if points.count >= 2 {
                        Text("Value at each day’s price against what the units held cost, first in, first out.")
                    }
                    if let late {
                        Text("Prices from \(FundDetail.day(late.from)); the first buy was on \(FundDetail.day(late.firstBuy)).")
                    }
                    if case .note(let note) = yearFetch {
                        Text(note)
                    }
                }
            }
        }
    }

    private func chartPoints(_ fund: FundDetail, in period: CoreLogic.Investments.Period) -> [ValueChart.Point] {
        let start = CoreLogic.Investments.periodStartDate(period)
        return fund.series.compactMap { day in
            guard let value = day.valueEur, start.map({ day.date >= $0 }) ?? true else { return nil }
            return ValueChart.Point(date: day.date, valueEur: value, costEur: day.costEur)
        }
    }

    // Prices reach back about a year, so 3Y would draw the same as All. A window that starts
    // within a week of the first price, or leaves too little to draw, is the same as All too.
    private func offeredPeriods(_ fund: FundDetail) -> [CoreLogic.Investments.Period] {
        guard let first = chartPoints(fund, in: .all).first?.date else { return [.all] }
        return [.ytd, .oneYear, .all].filter { p in
            guard let start = CoreLogic.Investments.periodStartDate(p) else { return true }
            return start.timeIntervalSince(first) > 7 * 86_400 && chartPoints(fund, in: p).count >= 2
        }
    }

    private func reload() {
        fund = FundDetail.load(route, in: ctx)
        loaded = true
    }

    private func fetchYearIfNeeded() async {
        guard let fund, fund.wantsYear, yearFetch == .idle else { return }
        yearFetch = .running
        switch await CoreLogic.InvestmentRefresh.loadYear(isin: fund.isin) {
        case .fetched, .alreadyHad:
            yearFetch = .idle
            reload()
        case .cancelled:
            yearFetch = .idle
        case .notToday(let why):
            yearFetch = .note("A year of prices comes another day: \(why).")
        case .failed(let why):
            yearFetch = .note("A year of prices couldn’t be fetched: \(why).")
        }
    }
}

private struct FundSummaryCard: View {
    let fund: FundDetail

    private var position: CoreLogic.Funds.Position { fund.position }

    private var gainPct: Decimal? {
        guard let gain = position.unrealisedGainEur, position.costEur > 0 else { return nil }
        return gain / position.costEur
    }

    private var priceLine: String {
        guard let price = position.priceEur, let day = fund.priceDay else { return "No price yet" }
        let text = FundHoldings.price(price, currency: fund.priceCurrency ?? "EUR")
        return "Price \(text) on \(FundDetail.day(day)), from EODHD a day behind"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text(fund.label)
                    .font(.display(.title3))
                    .fixedSize(horizontal: false, vertical: true)
                Text(fund.isin)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(fund.isHeld ? "FUND VALUE" : "REALISED GAIN")
                    .font(.caption2.weight(.semibold))
                    .tracking(1.4)
                    .foregroundStyle(.secondary)
                if fund.isHeld {
                    Text(position.valueEur.map { Money.format($0, currency: "EUR") } ?? "—")
                        .font(.readout(.largeTitle, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    if let gain = position.unrealisedGainEur {
                        Label {
                            Text(signed(gain, pct: gainPct))
                        } icon: {
                            Image(systemName: gain >= 0 ? "arrow.up.right" : "arrow.down.right")
                        }
                        .font(.subheadline.weight(.semibold))
                        .fontDesign(.rounded)
                        .foregroundStyle(Theme.amountColor(gain))
                    }
                } else {
                    Text(signed(position.realisedGainEur, pct: nil))
                        .font(.readout(.largeTitle, weight: .bold))
                        .foregroundStyle(Theme.amountColor(position.realisedGainEur))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
                if let annual = fund.annualReturn {
                    Text("\(InvestmentsModel.yearlyRate(annual.ratePerYear)) a year since \(unbroken(annual.since)), money-weighted")
                        .font(.footnote.weight(.semibold))
                        .fontDesign(.rounded)
                        .foregroundStyle(Theme.amountColor(annual.ratePerYear))
                }
                Text(fund.isHeld
                     ? "Unrealised gain on what the units held cost, first in, first out"
                     : fund.lastTradeDay.map { "Sold out on \(unbroken($0))" } ?? "Sold out")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if fund.isHeld {
                    Text(priceLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func signed(_ amount: Decimal, pct: Decimal?) -> String {
        let text = Money.format(amount, currency: "EUR")
        let base = amount > 0 ? "+\(text)" : text
        guard let pct else { return base }
        return "\(base)  (\(pct.formatted(.percent.precision(.fractionLength(1)))))"
    }

    // Non-breaking, so a wrapped caption never splits "14 / May 2026".
    private func unbroken(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(timeZone: .gmt).day().month(.abbreviated).year())
            .replacingOccurrences(of: " ", with: "\u{00A0}")
    }
}

private struct FundPositionSection: View {
    let fund: FundDetail

    private var position: CoreLogic.Funds.Position { fund.position }

    var body: some View {
        Section {
            if fund.isHeld {
                LabeledContent("Units") {
                    Text(position.units.formatted(.number.precision(.fractionLength(0...3))))
                        .font(.readout(.body, weight: .regular))
                        .foregroundStyle(.primary)
                }
                if let average = position.averagePriceEur {
                    LabeledContent("Average price") {
                        Text(FundHoldings.price(average, currency: "EUR"))
                            .font(.readout(.body, weight: .regular))
                        .foregroundStyle(.primary)
                    }
                }
                LabeledContent("Cost") { MoneyText(amount: position.costEur) }
                LabeledContent("Value") {
                    if let value = position.valueEur { MoneyText(amount: value) } else { Text("—") }
                }
                LabeledContent("Unrealised") {
                    if let gain = position.unrealisedGainEur { SignedMoney(amount: gain) } else { Text("—") }
                }
            }
            LabeledContent("Realised") { SignedMoney(amount: position.realisedGainEur) }
            LabeledContent {
                if let total = fund.totalGainEur { SignedMoney(amount: total).fontWeight(.semibold) } else { Text("—") }
            } label: {
                Text("Total gain").fontWeight(.semibold)
            }
        } header: {
            Text("Position")
        } footer: {
            Text("First in, first out.")
        }
    }
}

private struct FundTradesSection: View {
    let fund: FundDetail

    var body: some View {
        Section("Trades") {
            ForEach(fund.trades) { FundTradeRow(row: $0) }
        }
    }
}

private struct FundTradeRow: View {
    let row: FundDetail.TradeRow
    @Environment(\.dynamicTypeSize) private var typeSize

    private var units: String {
        "\(row.trade.units.formatted(.number.precision(.fractionLength(0...3)))) units"
    }

    var body: some View {
        AdaptiveStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.trade.side == .buy ? "Buy" : "Sell")
                Text("\(FundDetail.day(row.trade.date)) · \(units)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: Theme.Space.s)
            VStack(alignment: typeSize.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                MoneyText(amount: row.trade.amountEur)
                if let gain = row.realisedEur {
                    HStack(spacing: Theme.Space.xs) {
                        Text("Realised").foregroundStyle(.secondary)
                        SignedMoney(amount: gain, font: .caption)
                    }
                    .font(.caption)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}
