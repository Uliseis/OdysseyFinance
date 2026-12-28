import SwiftUI
import CoreLogic

struct SummaryCard: View {
    let title: String
    let vm: InvestmentsModel
    let period: CoreLogic.Investments.Period

    private var gain: Decimal? { period == .all ? vm.totalPnl : vm.periodGains[period]?.gainEur }
    private var gainPct: Decimal? { period == .all ? vm.totalPnlPct : vm.periodGains[period]?.gainPct }

    // History only reaches back to the first valuation, so a window that starts earlier is
    // measured from that reading and says so rather than pretending to cover the full span.
    // "All" and the periods measure different things, and read as contradictory without it:
    // All is lifetime profit (so it includes gains made before the app's first reading), a
    // period is only the market move inside the window.
    private var gainCaption: String {
        guard period != .all, let pg = vm.periodGains[period] else {
            guard let first = vm.firstReadingAt else { return "All-time profit on what you paid in" }
            let since = Self.unbroken(first)
            return "All-time profit on what you paid in, including gains before \(since)"
        }
        let clamped = CoreLogic.Investments.periodStartDate(period).map { pg.from > $0 } ?? false
        let since = Self.unbroken(pg.from)
        var text = clamped
            ? "Market change since your first reading, \(since)"
            : "\(period.longLabel), market change"
        if pg.netContributionsEur != 0 {
            text += " · excl. \(Money.format(pg.netContributionsEur, currency: "EUR")) paid in"
        }
        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .tracking(1.4)
                    .foregroundStyle(.secondary)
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
                    Text("\(InvestmentsModel.yearlyRate(annual.ratePerYear)) a year since \(Self.unbroken(annual.since)), money-weighted")
                        .font(.footnote.weight(.semibold))
                        .fontDesign(.rounded)
                        .foregroundStyle(Theme.amountColor(annual.ratePerYear))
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
        .accessibilityElement(children: .combine)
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
