import SwiftUI
import SwiftData
import CoreModel
import CoreLogic

// One stock of an account valued from Trading 212: its position from the broker's history, first
// in, first out (D20), valued as on the account's page, and its chart from the readings and, before
// them, EODHD's closes (D24).
struct StockView: View {
    let route: StockRoute
    @Environment(\.modelContext) private var ctx
    @State private var detail: CoreLogic.Stocks.Detail?
    @State private var problem: String?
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
            if let detail {
                let periods = offeredPeriods(detail)
                Section {
                    StockSummaryCard(detail: detail)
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
                chartSection(detail, period: periods.contains(period) ? period : .all)
                StockPositionSection(detail: detail).id("position")
                if !detail.trades.isEmpty {
                    Section("Trades") {
                        ForEach(detail.trades) { StockTradeRow(trade: $0) }
                    }
                    .id("trades")
                }
                if !detail.dividends.isEmpty {
                    Section("Dividends") {
                        ForEach(detail.dividends) { StockDividendRow(dividend: $0) }
                    }
                    .id("dividends")
                }
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .navigationTitle(detail?.holding.label ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if loaded, detail == nil {
                ContentUnavailableView(problem == nil ? "No Such Stock" : "Can’t Work Out This Stock",
                                       systemImage: "chart.line.uptrend.xyaxis",
                                       description: Text(problem ?? "The account no longer holds this stock."))
            }
        }
        .reloadOnModelChange { reload() }
        // A fetch a background expiry cancelled is asked for again when the app comes back.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await fetchYearIfNeeded() } }
        }
    }

    @ViewBuilder
    private func chartSection(_ detail: CoreLogic.Stocks.Detail, period: CoreLogic.Investments.Period) -> some View {
        let points = chartPoints(detail, in: period)
        // Values that start after the first buy: the chart can't show the months before.
        let late: (from: Date, firstBuy: Date)? = {
            guard let from = detail.series.first?.date,
                  let first = detail.trades.last(where: { $0.kind == .buy })?.occurredAt,
                  from > FX.startOfUTCDay(first) else { return nil }
            return (from, first)
        }()
        if points.count >= 2 || yearFetch != .idle || detail.seriesProblem != nil {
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
                        Text("Value at each day’s Trading 212 reading, or EODHD’s close before the readings, against what the units held cost, first in, first out.")
                    }
                    if let late {
                        Text("Values from \(FundDetail.day(late.from)); the first buy was on \(FundDetail.day(late.firstBuy)).")
                    }
                    if case .note(let note) = yearFetch {
                        Text(note)
                    }
                    if let problem = detail.seriesProblem {
                        Text("No chart: \(problem).")
                    }
                }
            }
        }
    }

    private func chartPoints(_ detail: CoreLogic.Stocks.Detail, in period: CoreLogic.Investments.Period) -> [ValueChart.Point] {
        let start = CoreLogic.Investments.periodStartDate(period)
        return detail.series.compactMap { day in
            guard let value = day.valueEur, start.map({ day.date >= $0 }) ?? true else { return nil }
            return ValueChart.Point(date: day.date, valueEur: value, costEur: day.costEur)
        }
    }

    // As on a fund's page: a window that starts within a week of the first value, or leaves too
    // little to draw, is the same as All.
    private func offeredPeriods(_ detail: CoreLogic.Stocks.Detail) -> [CoreLogic.Investments.Period] {
        guard let first = chartPoints(detail, in: .all).first?.date else { return [.all] }
        return [.ytd, .oneYear, .all].filter { p in
            guard let start = CoreLogic.Investments.periodStartDate(p) else { return true }
            return start.timeIntervalSince(first) > 7 * 86_400 && chartPoints(detail, in: p).count >= 2
        }
    }

    private func reload() {
        let id = route.accountId
        defer { loaded = true }
        guard let account = try? ctx.fetch(FetchDescriptor<Account>(predicate: #Predicate { $0.id == id })).first else {
            detail = nil
            return
        }
        do {
            detail = try CoreLogic.Stocks.detail(
                for: account, instrumentKey: route.instrumentKey, cache: Trading212CacheFile().load(),
                prices: FundPriceCacheFile().load() ?? CoreLogic.FundPriceCache(), in: ctx)
            problem = nil
        } catch {
            detail = nil
            problem = "\(error)"
        }
    }

    private func fetchYearIfNeeded() async {
        guard let detail, detail.wantsYear, yearFetch == .idle,
              let isin = detail.holding.readingIsin, let currency = detail.holding.priceCurrency else { return }
        yearFetch = .running
        switch await CoreLogic.InvestmentRefresh.loadStockYear(isin: isin, currency: currency, held: detail.holding.position.isHeld) {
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

private struct StockSummaryCard: View {
    let detail: CoreLogic.Stocks.Detail

    private var holding: CoreLogic.Stocks.Holding { detail.holding }
    private var position: CoreLogic.Stocks.Position { holding.position }

    private var gainPct: Decimal? {
        guard let gain = holding.unrealisedEur, position.costEur > 0 else { return nil }
        return gain / position.costEur
    }

    private var identity: String {
        [position.instrumentKey, holding.readingIsin ?? position.isin].compactMap { $0 }.joined(separator: " · ")
    }

    private var soldOn: Date? { detail.trades.first { $0.kind == .sell }?.occurredAt }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text(holding.label)
                    .font(.display(.title3))
                    .fixedSize(horizontal: false, vertical: true)
                Text(identity)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(position.isHeld ? "STOCK VALUE" : "TOTAL RETURN")
                    .font(.caption2.weight(.semibold))
                    .tracking(1.4)
                    .foregroundStyle(.secondary)
                if position.isHeld {
                    Text(holding.valueEur.map { Money.format($0, currency: "EUR") } ?? "—")
                        .font(.readout(.largeTitle, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    if let gain = holding.unrealisedEur {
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
                    let total = holding.totalReturnEur ?? 0
                    Text(signed(total, pct: nil))
                        .font(.readout(.largeTitle, weight: .bold))
                        .foregroundStyle(Theme.amountColor(total))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
                if let annual = detail.annualReturn {
                    Text("\(InvestmentsModel.yearlyRate(annual.ratePerYear)) a year since \(unbroken(annual.since)), money-weighted")
                        .font(.footnote.weight(.semibold))
                        .fontDesign(.rounded)
                        .foregroundStyle(Theme.amountColor(annual.ratePerYear))
                }
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var caption: String {
        guard position.isHeld else {
            let sold = soldOn.map { " · sold out on \(unbroken($0))" } ?? " · sold out"
            return "Realised plus dividends, first in, first out\(sold)"
        }
        guard holding.valueEur != nil, let at = detail.readingAt else {
            return "Its value comes with Trading 212’s first positions reading"
        }
        return "Unrealised gain on what the units held cost, first in, first out. Value from Trading 212 \(StockFormat.time(at))"
    }

    private func signed(_ amount: Decimal, pct: Decimal?) -> String {
        let base = StockFormat.signed(amount)
        guard let pct else { return base }
        return "\(base)  (\(pct.formatted(.percent.precision(.fractionLength(1)))))"
    }

    // Non-breaking, so a wrapped caption never splits "14 / May 2026".
    private func unbroken(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(timeZone: .gmt).day().month(.abbreviated).year())
            .replacingOccurrences(of: " ", with: "\u{00A0}")
    }
}

private struct StockPositionSection: View {
    let detail: CoreLogic.Stocks.Detail

    private var holding: CoreLogic.Stocks.Holding { detail.holding }
    private var position: CoreLogic.Stocks.Position { holding.position }
    private var laterEvents: Bool { detail.trades.contains(where: \.afterAsOf) || detail.dividends.contains(where: \.afterAsOf) }

    var body: some View {
        Section {
            if position.isHeld {
                LabeledContent("Units") {
                    Text(position.units.formatted(.number.precision(.fractionLength(0...10))))
                        .font(.readout(.body, weight: .regular))
                        .foregroundStyle(.primary)
                }
                if let average = position.averageCostEur {
                    LabeledContent("Average price") {
                        Text(StockFormat.price(average))
                            .font(.readout(.body, weight: .regular))
                            .foregroundStyle(.primary)
                    }
                }
                LabeledContent("Cost") { MoneyText(amount: position.costEur) }
                LabeledContent("Value") {
                    if let value = holding.valueEur { MoneyText(amount: value) } else { Text("—") }
                }
                LabeledContent("Unrealised") {
                    if let gain = holding.unrealisedEur { SignedMoney(amount: gain) } else { Text("—") }
                }
            }
            LabeledContent("Realised") { SignedMoney(amount: position.realisedEur) }
            LabeledContent {
                SignedMoney(amount: position.dividendsEur)
            } label: {
                Text("Dividends")
                if !detail.withheld.isEmpty {
                    Text(withheld)
                }
            }
            LabeledContent {
                if let total = holding.totalReturnEur { SignedMoney(amount: total).fontWeight(.semibold) } else { Text("—") }
            } label: {
                Text("Total return").fontWeight(.semibold)
            }
        } header: {
            Text("Position")
        } footer: {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text("First in, first out. Dividends are net of the tax withheld.")
                if laterEvents, let at = detail.readingAt {
                    Text("Trades after Trading 212’s reading \(StockFormat.time(at)) count from its next one.")
                }
            }
        }
    }

    private var withheld: String {
        let amounts = detail.withheld.sorted { $0.key < $1.key }.map { $0.value.formatted(.currency(code: $0.key)) }
        return "Net of \(amounts.joined(separator: " and ")) withheld"
    }
}

private struct StockTradeRow: View {
    let trade: CoreLogic.Stocks.Detail.Trade
    @Environment(\.dynamicTypeSize) private var typeSize

    private var title: String {
        switch trade.kind {
        case .buy: "Buy"
        case .sell: "Sell"
        case .split: "Split"
        }
    }

    private var units: String {
        guard let before = trade.unitsBefore else { return StockFormat.units(trade.units) }
        return "\(before.formatted(.number.precision(.fractionLength(0...10)))) → \(StockFormat.units(trade.units))"
    }

    var body: some View {
        AdaptiveStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text("\(FundDetail.day(trade.occurredAt)) · \(units)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if trade.afterAsOf {
                    Text("After the reading").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: Theme.Space.s)
            if trade.kind != .split {
                VStack(alignment: typeSize.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                    MoneyText(amount: abs(trade.amountEur))
                    if trade.currency != "EUR" {
                        Text(abs(trade.amount).formatted(.currency(code: trade.currency)))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if let gain = trade.realisedEur {
                        HStack(spacing: Theme.Space.xs) {
                            Text("Realised").foregroundStyle(.secondary)
                            SignedMoney(amount: gain, font: .caption)
                        }
                        .font(.caption)
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct StockDividendRow: View {
    let dividend: CoreLogic.Stocks.Detail.Dividend
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        AdaptiveStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Dividend")
                Text(FundDetail.day(dividend.occurredAt))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if dividend.afterAsOf {
                    Text("After the reading").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: Theme.Space.s)
            VStack(alignment: typeSize.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                MoneyText(amount: dividend.amountEur)
                if dividend.currency != "EUR" {
                    Text(dividend.amount.formatted(.currency(code: dividend.currency)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let tax = dividend.withholdingTax, tax != 0 {
                    Text("\(abs(tax).formatted(.currency(code: dividend.withholdingCurrency ?? dividend.currency))) withheld")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}
