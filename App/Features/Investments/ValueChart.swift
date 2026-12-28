import SwiftUI
import Charts
import CoreLogic

// What something was worth over time against what went into it: the whole portfolio, one
// account, or one holding.
struct ValueChart: View {
    struct Point {
        let date: Date
        let valueEur: Decimal
        // Zero throughout draws no cost line.
        var costEur: Decimal = 0
    }

    let series: [Point]
    @State private var touched: Date?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Line: Identifiable {
        let date: Date
        let value: Double
        let kind: String
        // Stable, so a change of period moves the line instead of redrawing it.
        var id: String { "\(kind) \(date.timeIntervalSinceReferenceDate)" }
    }

    // The point nearest the finger, never an interpolated value.
    private var picked: Point? {
        guard let touched else { return nil }
        return series.min { abs($0.date.timeIntervalSince(touched)) < abs($1.date.timeIntervalSince(touched)) }
    }

    // A flat zero line where no opening figure was recorded reads as "you invested nothing",
    // which is worse than not drawing it.
    private var hasCostBasis: Bool { series.contains { $0.costEur != 0 } }

    private var lines: [Line] {
        series.flatMap { p in
            var out = [Line(date: p.date, value: p.valueEur.doubleValue, kind: "Market value")]
            if hasCostBasis {
                out.append(Line(date: p.date, value: p.costEur.doubleValue, kind: "Cost basis"))
            }
            return out
        }
    }

    // Label real data points, never interpolated ones: with only a couple of valuations
    // an automatic axis puts four ticks inside a single day and repeats the same label.
    // Also drops picks that render the same label as the one before: at month resolution
    // several deposit days collapse to one month and the axis reads as a stutter.
    private var axisDates: [Date] {
        var seen = Set<String>()
        return CoreLogic.ChartAxis.ticks(series.map(\.date), count: 4)
            .filter { seen.insert($0.formatted(axisFormat)).inserted }
    }

    // Days for a short window, months within a year, years beyond it. Within a single year
    // the month stands alone: "Jul 26" read as the 26th of July, not July 2026.
    private var axisFormat: Date.FormatStyle {
        guard let first = series.first?.date, let last = series.last?.date else {
            return .dateTime.month(.abbreviated)
        }
        let days = last.timeIntervalSince(first) / 86_400
        if days > 720 { return .dateTime.year() }
        if days > 60 {
            let sameYear = Calendar.current.isDate(first, equalTo: last, toGranularity: .year)
            return sameYear ? .dateTime.month(.abbreviated) : .dateTime.month(.abbreviated).year()
        }
        return .dateTime.day().month(.abbreviated)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            ChartReadout(point: picked, showsCost: hasCostBasis)
            chart
        }
        .padding(.vertical, 4)
        .sensoryFeedback(.selection, trigger: picked?.date) { _, new in new != nil }
        #if DEBUG
        .task { touched = UITestHooks.chartTouch.flatMap { share in
            guard let first = series.first?.date, let last = series.last?.date else { return nil }
            return first.addingTimeInterval(last.timeIntervalSince(first) * share)
        } }
        #endif
    }

    private var chart: some View {
        Chart {
            ForEach(series, id: \.date) { p in
                AreaMark(x: .value("Date", p.date),
                         y: .value("EUR", p.valueEur.doubleValue))
                    .foregroundStyle(LinearGradient(colors: [Color.accentColor.opacity(0.22), .clear],
                                                    startPoint: .top, endPoint: .bottom))
                    .interpolationMethod(.monotone)
                    .accessibilityHidden(true)
            }
            ForEach(lines) { p in
                LineMark(x: .value("Date", p.date), y: .value("EUR", p.value))
                    .foregroundStyle(by: .value("Series", p.kind))
                    .interpolationMethod(.monotone)
                    .accessibilityLabel("\(p.kind), \(p.date.formatted(date: .abbreviated, time: .omitted))")
                    .accessibilityValue(Money.format(Decimal(p.value), currency: "EUR"))
            }
            if let picked {
                RuleMark(x: .value("Date", picked.date))
                    .foregroundStyle(Color.secondary.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .accessibilityHidden(true)
                PointMark(x: .value("Date", picked.date), y: .value("EUR", picked.valueEur.doubleValue))
                    .foregroundStyle(Color.accentColor)
                    .symbolSize(70)
                    .accessibilityHidden(true)
            }
        }
        .chartXSelection(value: $touched)
        .animation(reduceMotion ? nil : .smooth, value: series.first?.date)
        .chartForegroundStyleScale(["Market value": Color.accentColor, "Cost basis": Color.secondary])
        // Without an explicit stride Swift Charts labels a multi-year series with
        // day-of-month numbers ("02 08 14 20").
        .chartXAxis {
            AxisMarks(values: axisDates) { value in
                AxisGridLine()
                if let date = value.as(Date.self) {
                    AxisValueLabel {
                        Text(date, format: axisFormat)
                    }
                }
            }
        }
        .chartLegend(hasCostBasis ? .visible : .hidden)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .frame(height: 200)
    }
}

// The figures at the finger. Until then a hint holds the same height, so the chart below
// doesn't move.
private struct ChartReadout: View {
    let point: ValueChart.Point?
    let showsCost: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            Text("Drag across the chart to see a day")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .opacity(point == nil ? 1 : 0)
                .accessibilityHidden(true)
            figures(point ?? .init(date: .distantPast, valueEur: 0))
                .opacity(point == nil ? 0 : 1)
                .accessibilityHidden(point == nil)
        }
    }

    private func figures(_ point: ValueChart.Point) -> some View {
        AdaptiveStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            Text(Money.format(point.valueEur, currency: "EUR"))
                .font(.readout(.headline))
            if showsCost {
                SignedMoney(amount: point.valueEur - point.costEur, font: .footnote.weight(.medium))
            }
            Spacer(minLength: Theme.Space.s)
            Text(point.date, format: Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: .gmt))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .accessibilityElement(children: .combine)
    }
}

extension ValueChart.Point {
    init(_ p: CoreLogic.Investments.PortfolioSeriesPoint) {
        self.init(date: p.date, valueEur: p.marketValueEur, costEur: p.costBasisEur)
    }
}
