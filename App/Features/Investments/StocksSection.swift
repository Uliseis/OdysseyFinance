import SwiftUI
import SwiftData
import CoreModel
import CoreLogic

// Value-based so the link works in any stack that registers it.
struct StockRoute: Hashable {
    let accountId: UUID
    let instrumentKey: String
}

// An account valued from Trading 212: its stocks from the broker's history, first in, first out
// (D20), valued from the latest positions reading kept on this device (D23).
struct StocksSection: View {
    let holdings: CoreLogic.Stocks.Holdings
    let accountId: UUID
    var historyNotFollowed = false
    @State private var soldExpanded = false

    private func route(_ holding: CoreLogic.Stocks.Holding) -> StockRoute {
        StockRoute(accountId: accountId, instrumentKey: holding.id)
    }

    private var hasStocks: Bool { !holdings.held.isEmpty || !holdings.sold.isEmpty }

    var body: some View {
        Section {
            ForEach(holdings.held) { holding in
                NavigationLink(value: route(holding)) { HeldStockRow(holding: holding) }
            }
            if !holdings.sold.isEmpty {
                DisclosureGroup("Sold (\(holdings.sold.count))", isExpanded: $soldExpanded) {
                    ForEach(holdings.sold) { holding in
                        NavigationLink(value: route(holding)) { SoldStockRow(holding: holding) }
                    }
                }
                .id("sold")
                #if DEBUG
                .task { if UITestHooks.scrollTo == "sold" { soldExpanded = true } }
                #endif
            }
            if hasStocks {
                LabeledContent("Realised gains") { SignedMoney(amount: holdings.realisedEur) }
            } else if let problem = holdings.problem {
                Text(problem).font(.footnote).foregroundStyle(.secondary)
            }
            if let cash = holdings.cashEur {
                LabeledContent("Cash at Trading 212") { MoneyText(amount: cash) }
            }
            if historyNotFollowed {
                Label {
                    Text("New trades, dividends and cash from Trading 212 aren’t saved until Follow Trading 212 History is on in Settings → Trading 212.")
                } icon: {
                    Image(systemName: "clock.arrow.circlepath")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            ForEach(holdings.missingScopes, id: \.self) { scope in
                Label {
                    Text("The Trading 212 key lacks \(scope): add it in Trading 212 → Settings → API.")
                } icon: {
                    Image(systemName: "key").foregroundStyle(.orange)
                }
                .font(.footnote)
            }
        } header: {
            Text("Stocks")
        } footer: {
            Text(footer)
        }
    }

    private var footer: String {
        var text = "Units and cost from Trading 212’s history, first in, first out."
        if let at = holdings.readingAt {
            text += " Values from its positions reading \(StockFormat.time(at))."
        } else {
            text += " Values come with Trading 212’s first positions reading."
        }
        return text + " Tap a stock for its value over time and trades."
    }
}

private struct HeldStockRow: View {
    let holding: CoreLogic.Stocks.Holding
    @Environment(\.dynamicTypeSize) private var typeSize

    private var position: CoreLogic.Stocks.Position { holding.position }

    private var details: String {
        var parts = [StockFormat.units(position.units)]
        if let average = position.averageCostEur { parts.append("avg \(StockFormat.price(average))") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        AdaptiveStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
            VStack(alignment: .leading, spacing: 2) {
                Text(holding.label).axLineLimit(2)
                Text(details).font(.caption).foregroundStyle(.secondary)
                if let change = holding.change {
                    HStack(spacing: Theme.Space.xs) {
                        SignedMoney(amount: change.amountEur, font: .caption)
                        Text("since \(StockFormat.day(change.since))").foregroundStyle(.secondary)
                    }
                    .font(.caption)
                }
            }
            Spacer(minLength: Theme.Space.s)
            VStack(alignment: typeSize.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                if let value = holding.valueEur {
                    MoneyText(amount: value)
                } else {
                    Text("—").font(.body.monospacedDigit()).foregroundStyle(.secondary)
                }
                if let gain = holding.unrealisedEur {
                    SignedMoney(amount: gain, font: .caption)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// Realised plus dividends: all a sold stock returned.
private struct SoldStockRow: View {
    let holding: CoreLogic.Stocks.Holding

    var body: some View {
        let position = holding.position
        LineWithNotes(
            title: holding.label, amount: holding.totalReturnEur ?? 0,
            notes: position.dividendsEur == 0 ? [] : [
                "Realised \(StockFormat.signed(position.realisedEur)), dividends \(Money.format(position.dividendsEur, currency: "EUR"))"
            ])
    }
}

// A signed amount whose label carries a line or two of explanation, kept beside the amount
// rather than pushing it under the text.
private struct LineWithNotes: View {
    let title: String
    let amount: Decimal
    let notes: [String]

    var body: some View {
        AdaptiveStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).axLineLimit(2)
                ForEach(notes, id: \.self) { note in
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: Theme.Space.s)
            SignedMoney(amount: amount)
        }
        .accessibilityElement(children: .combine)
    }
}

// The account's all-time P&L split exactly, to the cent (D22). The checkmark is Breakdown.addsUp:
// everything explained and paid in as the account has it.
struct StocksPnlSection: View {
    let holdings: CoreLogic.Stocks.Holdings

    var body: some View {
        Section {
            if let b = holdings.breakdown {
                LabeledContent("Stocks, unrealised") { SignedMoney(amount: b.unrealisedEur) }
                LabeledContent("Stocks, realised") { SignedMoney(amount: b.realisedEur) }
                LabeledContent("Dividends") { SignedMoney(amount: b.dividendsEur) }
                LabeledContent("Interest") { SignedMoney(amount: b.interestEur) }
                LabeledContent("Fees") { SignedMoney(amount: -b.feesEur) }
                LabeledContent("Currency effect") { SignedMoney(amount: b.currencyEur) }
                if b.paidInEur != 0 {
                    LineWithNotes(title: "Paid-in difference", amount: b.paidInEur, notes: [
                        "Trading 212 has \(Money.format(b.netPaidInEur, currency: "EUR")) paid in and the account’s cost basis is \(Money.format(b.costBasisEur, currency: "EUR")): a deposit on its way, or a transfer missing from the account."
                    ])
                }
                if b.notExplainedEur != 0 {
                    LineWithNotes(title: "Not explained", amount: b.notExplainedEur, notes: Self.unexplained(b))
                }
                LabeledContent {
                    HStack(spacing: Theme.Space.xs) {
                        if b.addsUp {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color.brand)
                                .accessibilityLabel("Adds up")
                        }
                        SignedMoney(amount: b.pnlEur).fontWeight(.semibold)
                    }
                } label: {
                    Text("All-time P&L").fontWeight(.semibold)
                }
            } else if let problem = holdings.problem {
                Text(problem).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Where the P&L comes from")
        } footer: {
            if let b = holdings.breakdown {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    ForEach(Self.notes(b), id: \.self) { Text($0) }
                }
            }
        }
    }

    // What E is made of: the value check and the cash check (docs/ARCHITECTURE.md).
    private static func unexplained(_ b: CoreLogic.Trading212Reconciliation.Breakdown) -> [String] {
        var out: [String] = []
        if b.valueIsSummaryTotal {
            out.append("The account’s value is Trading 212’s summary total, which is \(StockFormat.signed(b.valueCheckEur)) from this reading’s positions plus cash: its positions may be missing some, or prices moved between the two answers.")
        } else if b.valueCheckEur != 0 {
            let source = b.mode == .reading ? "this reading’s positions plus cash" : "Trading 212’s latest valuation"
            out.append("The account’s value is \(StockFormat.signed(b.valueCheckEur)) from \(source).")
        }
        if b.cashCheckEur != 0 {
            let rate = b.cashCheckIncludesRateDifference ? ", or Trading 212’s own exchange rate" : ""
            out.append("Trading 212’s cash is \(StockFormat.signed(b.cashCheckEur)) from what the history leaves in the wallets: history missing or wrong\(rate).")
        }
        return out
    }

    private static func notes(_ b: CoreLogic.Trading212Reconciliation.Breakdown) -> [String] {
        var out = [b.mode == .reading
            ? "Stock gains are first in, first out, counting the history up to Trading 212’s reading \(StockFormat.time(b.asOf))."
            : "Stock gains are first in, first out, counting the history up to Trading 212’s valuation \(StockFormat.time(b.asOf)), before any positions reading."]
        if b.wallets.keys.contains(where: { $0 != "EUR" }) {
            out.append("Amounts in other currencies are at the ECB rate of their day.")
        }
        if b.addsUp {
            out.append("The checkmark: every cent is explained, and the money paid in is the account’s.")
        }
        // Shown, not summed: the account's value comes from the positions.
        if let readings = b.readingsCheckEur, readings != 0, !b.valueIsSummaryTotal {
            out.append("Trading 212’s summary total is \(StockFormat.signed(readings)) from its positions plus cash.")
        }
        for check in b.units where !check.matches {
            out.append("\(check.instrumentKey): \(StockFormat.units(check.ledgerUnits)) by the history, \(StockFormat.units(check.readingUnits)) in the reading.")
        }
        return out
    }
}

enum StockFormat {
    // Trading 212 reports up to ten decimals, and the units check compares them exactly.
    static func units(_ value: Decimal) -> String {
        let text = value.formatted(.number.precision(.fractionLength(0...10)))
        return value == 1 ? "1 unit" : "\(text) units"
    }

    // A unit's price, to four decimals.
    static func price(_ value: Decimal) -> String {
        value.formatted(.currency(code: "EUR").precision(.fractionLength(4)))
    }

    static func signed(_ amount: Decimal) -> String {
        let text = Money.format(amount, currency: "EUR")
        return amount > 0 ? "+\(text)" : text
    }

    // "1 Dec", non-breaking so a wrapped caption never splits it.
    static func day(_ date: Date) -> String {
        date.formatted(.dateTime.day().month(.abbreviated)).replacingOccurrences(of: " ", with: "\u{00A0}")
    }

    // "at 14:32 today", or "at 21:00 on 1 Dec".
    static func time(_ date: Date) -> String {
        let clock = date.formatted(date: .omitted, time: .shortened)
        return Calendar.current.isDateInToday(date) ? "at \(clock) today" : "at \(clock) on \(day(date))"
    }
}

#if DEBUG
#Preview {
    let ctx = PreviewData.container.mainContext
    let account = try? ctx.fetch(FetchDescriptor<Account>(predicate: #Predicate { $0.liveValueSource == "t212" })).first
    let holdings = account.flatMap { account in
        let metrics = InvestmentsModel.load(account: account, period: .all, in: ctx).metrics[account.id]
        return CoreLogic.Stocks.holdings(for: account, cache: nil, pnlEur: metrics?.pnlEur,
                                         costBasisEur: metrics?.costBasisEur, in: ctx)
    }
    NavigationStack {
        List {
            if let holdings, let account {
                StocksPnlSection(holdings: holdings)
                StocksSection(holdings: holdings, accountId: account.id)
            }
        }
    }
}
#endif
