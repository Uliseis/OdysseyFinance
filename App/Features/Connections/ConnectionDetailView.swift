import SwiftUI
import SwiftData
import CoreModel
import CoreLogic
import CoreIntegrations

struct ConnectionDetailView: View {
    let connection: Connection
    @Environment(\.modelContext) private var ctx
    @State private var reconnecting = false
    @State private var syncing = false
    @State private var resultMessage = ""
    @State private var showingResult = false
    @State private var confirmingClose = false

    private var accounts: [Account] {
        connection.accounts.sorted { $0.name < $1.name }
    }

    private var isClosed: Bool { connection.status == .closed }

    private var canReconnect: Bool {
        connection.connector == .enablebanking && connection.institutionId != nil
            && EBKeychain().isConfigured && !isClosed
    }

    private var recentRuns: [SyncRun] {
        connection.syncRuns.sorted { $0.startedAt > $1.startedAt }.prefix(8).map { $0 }
    }

    var body: some View {
        Form {
            Section("Status") {
                LabeledContent("Status") { StatusBadge(status: connection.status) }
                LabeledContent("Connector", value: connection.connector.displayName)
                if !isClosed, let expires = connection.expiresAt {
                    LabeledContent("Expires",
                                   value: expires.formatted(date: .abbreviated, time: .omitted))
                }
                LabeledContent("Last sync", value: connection.lastSyncAt
                    .map { $0.formatted(.relative(presentation: .named)) } ?? "Never")
                if let err = connection.lastError, !err.isEmpty {
                    LabeledContent("Last error", value: err)
                        .foregroundStyle(Color.negativeAmount)
                }
                if canReconnect {
                    Button(action: syncNow) {
                        HStack {
                            Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                            if syncing {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(syncing || reconnecting || connection.sessionId == nil)
                    Button(action: reconnect) {
                        HStack {
                            Label("Reconnect", systemImage: "arrow.clockwise")
                            if reconnecting {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(reconnecting || syncing)
                }
            }

            Section("Accounts (\(accounts.count))") {
                if accounts.isEmpty {
                    Text("No accounts").foregroundStyle(.secondary)
                } else {
                    ForEach(accounts) { account in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(account.displayName).lineLimit(1)
                                Text([account.type.rawValue.capitalized, account.iban,
                                      account.archived ? "Not synced" : nil]
                                    .compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            // Accounts the sync discovers are parked archived; this is the
                            // only place they're listed, so it's where they get approved.
                            if account.archived {
                                Spacer()
                                Button("Approve") { approve(account) }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }
                    }
                }
            }

            if connection.connector == .enablebanking {
                Section {
                    if isClosed {
                        Button("Reopen", systemImage: "arrow.uturn.backward") { setClosed(false) }
                    } else {
                        Button("Mark as Closed", systemImage: "archivebox") { confirmingClose = true }
                    }
                } footer: {
                    Text(isClosed
                         ? "You closed this bank, so the app no longer syncs it. Its accounts and their history stay. Reopen it to sync again."
                         : "For a bank you've left: the app stops syncing it and reporting its errors, and its accounts keep their history.")
                }
            }

            if !recentRuns.isEmpty {
                Section("Recent syncs") {
                    ForEach(recentRuns) { run in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(run.startedAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.callout)
                                Text(run.status.rawValue.capitalized)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if run.insertedTransactions > 0 {
                                Text("+\(run.insertedTransactions)")
                                    .font(.callout.monospacedDigit())
                                    .foregroundStyle(Color.positiveAmount)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(connection.institutionName ?? "Connection")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Connection", isPresented: $showingResult) {} message: {
            Text(resultMessage)
        }
        .confirmationDialog("Mark \(connection.institutionName ?? "this bank") as closed?",
                            isPresented: $confirmingClose, titleVisibility: .visible) {
            Button("Mark as Closed") { setClosed(true) }
        } message: {
            Text("The app stops syncing it. Its accounts and their transactions stay, and you can reopen it later.")
        }
    }

    private func setClosed(_ closed: Bool) {
        do {
            try CoreLogic.EBSync.setClosed(connection, closed, in: ctx)
        } catch {
            resultMessage = "Couldn’t save that.\n\n\(error)"
            showingResult = true
        }
    }

    private func approve(_ account: Account) {
        do {
            _ = try CoreLogic.Accounts.setArchived(account, false, in: ctx)
            try ctx.saveTouchingChanges()
            resultMessage = "\(account.displayName) approved. Its history downloads on the next sync."
        } catch {
            resultMessage = "Couldn’t approve the account.\n\n\(error)"
        }
        showingResult = true
    }

    private func syncNow() {
        syncing = true
        Task {
            defer { syncing = false }
            do {
                let signer = try EBKeychain().loadSigner()
                let result = try await withBackgroundTask("EBSync") {
                    try await CoreLogic.BankSync.runNow {
                        try await CoreLogic.EBSync.sync(
                            connection: connection, api: EBClient(tokenProvider: signer), in: ctx)
                    }
                }
                if let result {
                    resultMessage = result.errors.isEmpty
                        ? "Synced. \(pluralized(result.transactionsInserted, "new transaction")) across \(pluralized(result.accountsTouched, "account"))."
                        : "Synced with issues: \(result.errors.joined(separator: "; "))"
                } else {
                    resultMessage = "The banks are already syncing."
                }
            } catch {
                resultMessage = "Sync failed: \(connection.lastError ?? "unknown error")"
            }
            showingResult = true
        }
    }

    private func reconnect() {
        guard let aspspName = connection.institutionId else { return }
        let country = CoreLogic.EBConnect.storedCountry(of: connection) ?? "ES"
        reconnecting = true
        Task {
            defer { reconnecting = false }
            do {
                let outcome = try await BankLink.link(
                    aspspName: aspspName, country: country,
                    psuType: CoreLogic.EBConnect.storedPsuType(of: connection),
                    existing: connection, in: ctx)
                resultMessage = outcome.authorized
                    ? "Reconnected. \(pluralized(outcome.accountCount, "account")) authorized."
                    : "Authorization is still pending at the bank."
                showingResult = true
            } catch let error where error.isAuthCancellation {
                // User closed the bank's page.
            } catch CoreLogic.EBConnect.CallbackError.bankReported(let reason) {
                resultMessage = "The bank declined the connection (\(reason))."
                showingResult = true
            } catch {
                // Verbatim, and persisted: re-auth happens every 90 days and the alert
                // truncates, so the full text needs to outlive the sheet.
                connection.lastError = String(describing: error)
                try? ctx.saveTouchingChanges()
                resultMessage = "Couldn’t reconnect.\n\n\(error)"
                showingResult = true
            }
        }
    }
}

#if DEBUG
#Preview {
    NavigationStack {
        ConnectionDetailView(connection: PreviewData.sampleConnection)
    }
}
#endif
