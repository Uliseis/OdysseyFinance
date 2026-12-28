import SwiftUI
import SwiftData
import CoreModel
import CoreLogic

struct TransactionDetailView: View {
    let tx: CoreModel.Transaction
    @Query(sort: [SortDescriptor(\Account.name)]) private var accounts: [Account]
    @Environment(\.modelContext) private var ctx
    @State private var picking = false
    @State private var editing: TransactionEdit?
    @State private var pairing = false
    @State private var trackingShared = false
    @State private var matchingIncome = false
    @State private var creatingRule: RuleEdit?
    @State private var confirmingUnpair = false
    @State private var errorMessage = ""
    @State private var showingError = false
    @Environment(\.dismiss) private var dismiss

    private var canBeSharedPrimary: Bool {
        tx.direction == .debit && !tx.isTransfer && tx.routedFromTx == nil
            && tx.sharedExpenseGroup == nil && tx.amountEur != nil
    }

    // Same shape from the other side: an unmatched incoming payment can be offset against
    // the expenses it reimbursed.
    private var canMatchIncome: Bool {
        tx.direction == .credit && !tx.isTransfer && tx.routedFromTx == nil
            && tx.sharedExpenseGroup == nil && tx.amountEur != nil
    }

    private var navTitle: String {
        let d = tx.transactionDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let d, !d.isEmpty { return d }
        let c = tx.counterparty?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let c, !c.isEmpty { return c }
        return "Transaction"
    }

    private var isMirrorLeg: Bool { tx.routedFromTx != nil }
    private var hasTransfer: Bool {
        tx.isTransfer || tx.transferGroup != nil || !tx.mirrors.isEmpty
    }
    // createMirror requires the target in the source's space; don't offer accounts it
    // would reject.
    private var routeTargets: [Account] {
        accounts.filter {
            !$0.archived && $0.id != tx.account?.id && $0.space?.id == tx.account?.space?.id
        }
    }

    var body: some View {
        Form {
            Section {
                TransactionDetailHeader(tx: tx)
                    .instrumentPanelRow()
            }

            Section("Amount") {
                row("Amount", Money.format(tx.amount, currency: tx.currency))
                if let eur = tx.amountEur {
                    row("EUR", Money.format(eur, currency: "EUR"))
                }
                if let fx = tx.fxRateUsed {
                    row("FX rate", fx.formatted(.number.precision(.fractionLength(0...6))))
                }
                row("Direction", tx.direction.rawValue.capitalized)
            }

            Section("When & where") {
                row("Booked", tx.bookedAt.formatted(date: .abbreviated, time: .omitted))
                if let valueAt = tx.valueAt {
                    row("Value", valueAt.formatted(date: .abbreviated, time: .omitted))
                }
                if let account = tx.account {
                    row("Account", account.displayName)
                    row("Institution", account.institution)
                }
            }

            classificationSection

            transferSection

            matchSection

            Section("Metadata") {
                row("External ID", tx.externalId)
                row("Created", tx.createdAt.formatted(date: .abbreviated, time: .shortened))
            }
        }
        .navigationTitle(navTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Edit") { editing = TransactionEdit(tx) }
            }
        }
        .sheet(item: $editing) { TransactionFormView(edit: $0) }
        // Deleting from the edit sheet leaves this view holding a dead model; pop before
        // body can re-read it.
        .onChange(of: editing == nil) { _, dismissed in
            if dismissed, tx.isDeleted || tx.modelContext == nil { dismiss() }
        }
        .sheet(isPresented: $picking) {
            CategoryPickerView(selectedId: tx.category?.id,
                               business: CoreLogic.Categories.isBusiness(tx.account)) { category in
                try? CoreLogic.Categories.recategorize(tx, to: category, in: ctx)
            }
        }
        .sheet(isPresented: $pairing) {
            TransferPartnerPickerView(tx: tx) { partner in pair(with: partner) }
        }
        .sheet(isPresented: $trackingShared) {
            SharedExpenseCreateView(primaryTx: tx)
        }
        .sheet(isPresented: $matchingIncome) {
            MatchIncomeView(incomeTx: tx)
        }
        .sheet(item: $creatingRule) { RuleEditView(edit: $0) }
        .confirmationDialog("Remove this transfer?", isPresented: $confirmingUnpair,
                            titleVisibility: .visible) {
            Button("Remove Transfer", role: .destructive, action: unpair)
        } message: {
            Text(isMirrorLeg || !tx.mirrors.isEmpty
                 ? "The mirrored transaction is deleted. Backfill the route to recreate it."
                 : "The transactions stay; only the pairing is removed.")
        }
        .alert("Couldn’t Complete", isPresented: $showingError) {} message: {
            Text(errorMessage)
        }
    }

    @ViewBuilder
    private var transferSection: some View {
        if isMirrorLeg {
            Section("Transfer") {
                row("Routed from", tx.routedFromTx?.account?.displayName ?? "—")
                Button("Remove Transfer", role: .destructive) { confirmingUnpair = true }
            }
        } else if hasTransfer {
            Section("Transfer") {
                if let paired = tx.transferGroup?.pairedAt {
                    row("Paired", paired.formatted(date: .abbreviated, time: .omitted))
                } else if tx.transferGroup != nil {
                    row("Paired", "Manually")
                }
                if let route = tx.route {
                    row("Route", route.pattern)
                }
                if !tx.mirrors.isEmpty {
                    row("Mirror legs", "\(tx.mirrors.count)")
                }
                Button("Remove Transfer", role: .destructive) { confirmingUnpair = true }
            }
        } else if tx.sharedExpenseGroup == nil {
            // A matched transaction can't also be routed or paired; without this the
            // section renders a bare header over nothing.
            Section("Transfer") {
                Menu("Route to Account") {
                    ForEach(routeTargets) { account in
                        Button(account.displayName) { route(to: account) }
                    }
                }
                Button("Pair with Transaction…") { pairing = true }
            }
        }
    }

    @ViewBuilder
    private var classificationSection: some View {
        Section("Classification") {
            Button { picking = true } label: {
                LabeledContent("Category") {
                    HStack(spacing: 8) {
                        Text(tx.category?.name ?? "Uncategorized")
                            .foregroundStyle(tx.category == nil ? .secondary : .primary)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .tint(.primary)
            row("Source", tx.categorySource.rawValue.capitalized)
            if let cp = tx.counterparty, !cp.isEmpty {
                row("Counterparty", cp)
            }
            if let d = tx.transactionDescription, !d.isEmpty {
                row("Description", d)
            }
            Button("Always Categorize Like This…") {
                creatingRule = RuleEdit(seededFrom: tx)
            }
        }
    }

    @ViewBuilder
    private var matchSection: some View {
        if let seg = tx.sharedExpenseGroup {
            Section {
                NavigationLink { SharedExpenseGroupDetailView(group: seg) } label: {
                    row("Group", seg.label)
                }
                row("Attribution", seg.attributionMonth.formatted(.dateTime.month(.wide).year()))
            } header: {
                Text("Match")
            } footer: {
                Text("Open the group to add more incoming money or undo the match.")
            }
        } else if canBeSharedPrimary {
            Section {
                Button("Match to Incoming Money…") { trackingShared = true }
            } header: {
                Text("Match")
            } footer: {
                Text("Offset this expense with the payments that reimbursed it.")
            }
        } else if canMatchIncome {
            Section {
                Button("Match to Expenses…") { matchingIncome = true }
            } header: {
                Text("Match")
            } footer: {
                Text("Mark what this money paid you back for, so it isn’t counted as income.")
            }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        LabeledContent(label, value: value)
    }

    private func unpair() {
        // Unpairing a mirror leg deletes tx itself — pop before the deleted model can
        // be re-read by this view's body.
        let popAfter = isMirrorLeg
        do {
            try CoreLogic.Transfers.unpair(tx, in: ctx)
            if popAfter { dismiss() }
        } catch {
            showError("Couldn’t remove this transfer.")
        }
    }

    private func route(to account: Account) {
        do {
            if try CoreLogic.TransferRoutes.createMirror(from: tx, to: account, in: ctx) == nil {
                showError("Couldn’t route into \(account.displayName). The target must be in the same space and not archived.")
            }
        } catch {
            showError("Couldn’t route this transfer.")
        }
    }

    private func pair(with partner: CoreModel.Transaction) {
        do {
            try CoreLogic.Transfers.pairManual(tx, partner, in: ctx)
        } catch let error as CoreLogic.Transfers.PairError {
            showError(pairErrorMessage(error))
        } catch {
            showError("Couldn’t pair these transactions.")
        }
    }

    private func showError(_ message: String) {
        errorMessage = message
        showingError = true
    }

    private func pairErrorMessage(_ error: CoreLogic.Transfers.PairError) -> String {
        switch error {
        case .sameTransaction: "Pick a different transaction."
        case .notOneDebitOneCredit: "A pair needs one debit and one credit."
        case .accountArchived: "One of the accounts is archived."
        case .differentSpace: "Both transactions must be in the same space."
        case .inSharedExpenseGroup: "One transaction is in a shared-expense group."
        case .isRoutedMirror: "One transaction is a routed mirror — un-route it first."
        case .missingEurAmount: "An EUR amount hasn’t been computed yet."
        case .amountsDiffer: "The amounts differ by more than €0.01."
        }
    }
}

// At-a-glance amount readout at the top of the detail Form.
private struct TransactionDetailHeader: View {
    let tx: CoreModel.Transaction

    private var title: String {
        let d = tx.transactionDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let d, !d.isEmpty { return d }
        let c = tx.counterparty?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let c, !c.isEmpty { return c }
        return "Transaction"
    }

    private var value: Decimal { tx.amountEur ?? tx.amount }
    private var currency: String { tx.amountEur != nil ? "EUR" : tx.currency }
    private var amountString: String {
        let base = Money.format(value, currency: currency)
        return value > 0 ? "+\(base)" : base
    }
    private var amountColor: Color {
        if value > 0 { return .positiveAmount }
        if value < 0 { return .primary }
        return .secondary
    }

    private var badgeText: String {
        if tx.isTransfer { return "Transfer" }
        return value > 0 ? "Income" : "Expense"
    }

    // On the instrument panel the sign is carried by the +/- and the label, not by the
    // light-mode amount colours, which are unreadable on the dark wash.
    private var panelAmountColor: Color {
        value > 0 ? Theme.heroAccent : .white
    }

    var body: some View {
        InstrumentPanel {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                HStack(spacing: Theme.Space.s) {
                    CategoryBadge(category: tx.category, size: 28)
                    Text(tx.category?.name ?? "Uncategorized")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.7))
                    Spacer(minLength: Theme.Space.s)
                    PanelLabel(text: badgeText)
                }
                Text(amountString)
                    .font(.readout(.largeTitle, weight: .bold))
                    .foregroundStyle(panelAmountColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(title)
                    .font(.display(.headline))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(2)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

#if DEBUG
#Preview {
    NavigationStack {
        TransactionDetailView(tx: PreviewData.sampleTransaction)
    }
}
#endif
