import SwiftUI
import CoreLogic

struct SummaryCard: View {
    let title: String
    let vm: InvestmentsModel
    let period: CoreLogic.Investments.Period
    @State private var explaining = false

    private var gain: Decimal? { period == .all ? vm.totalPnl : vm.periodGains[period]?.gainEur }
    private var gainPct: Decimal? { period == .all ? vm.totalPnlPct : vm.periodGains[period]?.gainPct }

    // History only reaches back to the first valuation, so a window that starts earlier is
    // measured from that reading and says so rather than pretending to cover the full span.
    private var gainCaption: String {
        guard period != .all, let pg = vm.periodGains[period] else { return "All-time profit" }
        let clamped = CoreLogic.Investments.periodStartDate(period).map { pg.from > $0 } ?? false
        let since = Self.unbroken(pg.from)
        var text = clamped
            ? "Market change since \(since)"
            : "\(period.longLabel), market change"
        if pg.netContributionsEur != 0 {
            text += " · excl. \(Money.format(pg.netContributionsEur, currency: "EUR")) paid in"
        }
        return text
    }

    // "All" and the periods measure different things, and read as contradictory without this:
    // All is lifetime profit (so it includes gains made before the app's first reading), a
    // period is only the market move inside the window.
    private var explanation: String {
        var parts: [String] = []
        if period == .all {
            let before = vm.firstReadingAt.map { ", including gains before your first reading on \(Self.unbroken($0))" } ?? ""
            parts.append("The profit is what everything is worth now less what you paid in\(before).")
            if vm.annualReturn != nil {
                parts.append("The yearly rate is money-weighted: a deposit only earns from the day it lands.")
            }
            parts.append("The other periods show only the market’s move inside them.")
        } else {
            parts.append("What the market did in this period. Money you paid in or took out isn’t counted as gain or loss.")
            parts.append("The history starts at your first reading, so a longer period is measured from there.")
            parts.append("All shows your lifetime profit on what you paid in.")
        }
        return parts.joined(separator: "\n\n")
    }

    private var explainButton: some View {
        Button { explaining = true } label: {
            Image(systemName: "info.circle")
                .foregroundStyle(Theme.heroAccent)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        // The tap area reaches past the glyph without pushing the text around.
        .padding(-12)
        .accessibilityLabel("How this is worked out")
        .popover(isPresented: $explaining) {
            ScrollView {
                Text(explanation)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(Theme.Space.m)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(idealWidth: 300, maxWidth: 340)
            .presentationCompactAdaptation(.popover)
        }
    }

    var body: some View {
        InstrumentPanel { figures }
            .animation(.snappy, value: period)
    }

    private var figures: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                HStack {
                    PanelLabel(text: title)
                    Spacer(minLength: Theme.Space.s)
                    if gain != nil { explainButton }
                }
                Text(Money.format(vm.totalValue, currency: "EUR"))
                    .font(.readout(.largeTitle, weight: .bold))
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                if let pnl = gain {
                    Label {
                        Text(pnlText)
                    } icon: {
                        Image(systemName: pnl >= 0 ? "arrow.up.right" : "arrow.down.right")
                    }
                    .font(.subheadline.weight(.semibold))
                    .fontDesign(.rounded)
                    .foregroundStyle(Theme.amountColor(pnl))
                    .contentTransition(.numericText())
                }
                if period == .all, let annual = vm.annualReturn {
                    Text("\(InvestmentsModel.yearlyRate(annual.ratePerYear)) a year since \(Self.unbroken(annual.since))")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if gain != nil {
                    Text(gainCaption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            AdaptiveStack(alignment: .top, spacing: Theme.Space.m) {
                MetricView(label: "Invested",
                           value: vm.totalCost.map { Money.format($0, currency: "EUR") } ?? "—")
                if vm.totalPositions > 0 {
                    MetricView(label: "Positions", value: Money.format(vm.totalPositions, currency: "EUR"))
                }
                if vm.totalCash > 0 {
                    MetricView(label: "Cash", value: Money.format(vm.totalCash, currency: "EUR"))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // Non-breaking, so a wrapped caption never splits "14 / May 2026".
    private static func unbroken(_ date: Date) -> String {
        date.formatted(.dateTime.day().month(.abbreviated).year())
            .replacingOccurrences(of: " ", with: "\u{00A0}")
    }

    private var pnlText: String {
        guard let pnl = gain else { return "—" }
        let amount = Money.format(pnl, currency: "EUR")
        let signed = pnl > 0 ? "+\(amount)" : amount
        guard let pct = gainPct else { return signed }
        return "\(signed)  (\(pct.formatted(.percent.precision(.fractionLength(1)))))"
    }
}
