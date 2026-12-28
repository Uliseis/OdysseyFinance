import Foundation
import Synchronization
import SwiftData
import CoreModel
import CoreIntegrations

// The four EB endpoints the sync touches, as a seam so the orchestration tests run
// without network. EBClient is the production conformance.
public protocol EBSyncAPI: Sendable {
    func getSession(_ sessionId: String) async throws -> SessionResponse
    func getAccountDetails(_ accountUid: String) async throws -> AccountDetails
    func getAccountBalances(_ accountUid: String) async throws -> BalancesResponse
    func getAccountTransactions(_ accountUid: String, query: EBTransactionQuery) async throws -> TransactionsResponse
}

extension EBClient: EBSyncAPI {}

extension CoreLogic {
    // Why a sync was cancelled. Whoever cancels it notes why first, and the runs it cut short
    // record that rather than a bare "cut off". A task-local, so the work started under it and
    // its child tasks see the same one. Notes keep their order: a refused extension, then the
    // time that ran out. A vaguer reason, from a canceller that can't tell why, counts only
    // when nothing more specific was noted by the time a run is recorded.
    public final class CutOff: Sendable {
        @TaskLocal public static var reason: CutOff?
        private let state = Mutex<(notes: [String], otherwise: String?)>(([], nil))

        public init() {}

        public func note(_ why: String) {
            state.withLock { if !$0.notes.contains(why) { $0.notes.append(why) } }
        }

        public func otherwise(_ why: String) {
            state.withLock { if $0.otherwise == nil { $0.otherwise = why } }
        }

        var why: String? {
            state.withLock { $0.notes.isEmpty ? $0.otherwise : $0.notes.joined(separator: ", then ") }
        }
    }

    // Ports lib/sync-enablebanking.ts: session validation, account upsert with IBAN
    // fallback + cross-connection repoint/merge guards, paginated BOOK transactions with
    // (accountId, externalId) dedupe, then the post-process pipeline. Error strings keep
    // the web's labels so SyncRun rows read the same.
    public enum EBSync {
        static let staleRunSeconds: TimeInterval = 10 * 60
        static let txPageLimit = 50
        static let txLookbackDays = 730
        static let txIncrementalOverlapDays = 7
        // The furthest back a bank that limits its history to 90 days answers, with a day to spare.
        static let txLimitedLookbackDays = 89
        // A background task that runs out of time cancels the sync; the runs it cut short say so.
        static let cutOff = "cut off: iOS stopped the sync before this bank finished"

        public struct PostProcess: Equatable, Sendable {
            public var fxBackfilled = 0
            public var fxSkipped = 0
            public var categorized = 0
            public var routedMirrors = 0
            public var transfersMatched = 0
        }

        public struct SyncResult: Sendable {
            public let connectionId: UUID
            public var accountsTouched = 0
            public var transactionsInserted = 0
            public var errors: [String] = []
            public var postProcess: PostProcess?
        }

        // One sync's clean-ups, shared by its banks. A clean-up reads the whole ledger, so a bank
        // that brought nothing skips its own once another has covered the same days cleanly.
        @MainActor
        final class CleanUps {
            private var coveredDays = 0

            func isNeeded(days: Int, broughtRows: Bool) -> Bool { broughtRows || days > coveredDays }
            func done(days: Int) { coveredDays = max(coveredDays, days) }
        }

        // MARK: - pure helpers

        static func isValidUid(_ uid: String?) -> Bool {
            guard let uid, !uid.isEmpty, uid != "undefined", uid != "null" else { return false }
            return UUID(uuidString: uid) != nil
        }

        static func isoDate(_ date: Date) -> String {
            String(isoFormatter.string(from: date).prefix(10))
        }

        static func computeDateFrom(lastSyncAt: Date?, now: Date = .now) -> String {
            let maxLookback = now.addingTimeInterval(-Double(txLookbackDays) * 86_400)
            guard let lastSyncAt else { return isoDate(maxLookback) }
            let incremental = lastSyncAt.addingTimeInterval(
                -Double(txIncrementalOverlapDays) * 86_400)
            return isoDate(max(incremental, maxLookback))
        }

        // Post-processing reaches back as far as the run fetched: after a gap longer than 30
        // days (an expired consent) the older rows would otherwise never be categorized,
        // routed or paired.
        static func postProcessDays(lastSyncAt: Date?, now: Date = .now) -> Int {
            guard let lastSyncAt else { return txLookbackDays }
            let gapDays = Int((now.timeIntervalSince(lastSyncAt) / 86_400).rounded(.up))
            return min(max(30, gapDays + txIncrementalOverlapDays), txLookbackDays)
        }

        nonisolated(unsafe) private static let isoFormatter = ISO8601DateFormatter()

        // MARK: - stale-run reaper

        @MainActor @discardableResult
        public static func reapStaleRuns(in ctx: ModelContext, now: Date = .now) throws -> Int {
            let threshold = now.addingTimeInterval(-staleRunSeconds)
            let stale = try ctx.fetch(FetchDescriptor<SyncRun>(
                predicate: #Predicate { $0.startedAt < threshold && $0.finishedAt == nil }
            )).filter { $0.status == .running }
            for run in stale {
                run.status = .error
                run.finishedAt = now
                run.error = "abandoned"
            }
            if !stale.isEmpty { try ctx.saveTouchingChanges() }
            return stale.count
        }

        // MARK: - sync

        @MainActor
        public static func sync(
            connection: Connection, api: any EBSyncAPI,
            in ctx: ModelContext, now: Date = .now
        ) async throws -> SyncResult {
            try await sync(connection: connection, api: api, in: ctx, now: now, cleanUps: CleanUps())
        }

        @MainActor
        private static func sync(
            connection: Connection, api: any EBSyncAPI,
            in ctx: ModelContext, now: Date, cleanUps: CleanUps
        ) async throws -> SyncResult {
            var result = SyncResult(connectionId: connection.id)
            guard connection.status != .closed else { return result }

            try reapStaleRuns(in: ctx, now: now)
            guard connection.connector == .enablebanking else {
                throw SyncError.notEnableBanking
            }
            guard let sessionId = connection.sessionId else {
                throw SyncError.noSession
            }

            let postDays = postProcessDays(lastSyncAt: connection.lastSyncAt, now: now)
            let run = SyncRun(connector: .enablebanking, connection: connection, startedAt: now)
            ctx.insert(run)
            try ctx.saveTouchingChanges()

            // A reconnect can land while this run awaits the bank (the foreground sync starts
            // as the bank's redirect opens the app). Its fresh session must not inherit the
            // verdict on the one this run started with.
            func stillCurrent() -> Bool { connection.sessionId == sessionId }

            do {
                let session = try await api.getSession(sessionId)
                guard session.status == "AUTHORIZED" else {
                    if stillCurrent() {
                        let expired = ["REVOKED", "INVALID", "CLOSED"].contains(session.status)
                        connection.status = expired ? .expired : .error
                        connection.lastError = "Session status: \(session.status)"
                        connection.updatedAt = now
                    }
                    finish(run, status: .error, error: "session \(session.status)")
                    try ctx.saveTouchingChanges()
                    result.errors.append("session \(session.status)")
                    return result
                }

                let sessionAccounts = EBHelpers.sessionAccounts(session)
                result.accountsTouched = sessionAccounts.count

                for sessionAccount in sessionAccounts {
                    do {
                        let inserted = try await syncAccount(
                            sessionAccount, connection: connection, api: api,
                            in: ctx, now: now, errors: &result.errors)
                        result.transactionsInserted += inserted.count
                    } catch where isCutOff(error) {
                        // The rest would be cut off too: the run is an error, not partial.
                        throw error
                    } catch {
                        let label = sessionAccount.uid
                            ?? EBHelpers.iban(ofSession: sessionAccount)
                            ?? sessionAccount.identificationHash
                            ?? "account"
                        result.errors.append("\(label): \(describe(error))")
                    }
                }

                let fetchFailed = !result.errors.isEmpty

                if cleanUps.isNeeded(days: postDays, broughtRows: result.transactionsInserted > 0 || fetchFailed) {
                    let errorsBefore = result.errors.count
                    result.postProcess = postProcess(days: postDays, now: now, in: ctx, errors: &result.errors)
                    if result.errors.count == errorsBefore { cleanUps.done(days: postDays) }
                }

                if let valid = session.access?.validUntil,
                   let expiresAt = EBHelpers.parseDate(valid) {
                    connection.expiresAt = expiresAt
                }
                connection.status = result.errors.isEmpty ? .active : .error
                // Holding the watermark when an account's fetch failed makes the next run
                // re-cover the missed window, so a timeout can't silently skip transactions.
                // ponytail: watermark is per-connection, so one bad account widens the window
                // for its siblings too; per-account watermarks if that ever gets expensive.
                if !fetchFailed { connection.lastSyncAt = now }
                connection.lastError = result.errors.isEmpty
                    ? nil : result.errors.joined(separator: "; ")
                connection.updatedAt = now

                run.insertedTransactions = result.transactionsInserted
                finish(run, status: result.errors.isEmpty ? .ok : .partial,
                       error: result.errors.isEmpty ? nil : result.errors.joined(separator: "; "))
                try ctx.saveTouchingChanges()
                return result
            } catch {
                if stillCurrent() {
                    let expired = (error as? EnableBankingError)
                        .map { $0.status == 401 || $0.status == 403 } ?? false
                    connection.status = expired ? .expired : .error
                    connection.lastError = describe(error)
                    connection.updatedAt = now
                }
                finish(run, status: .error, error: describe(error))
                try? ctx.saveTouchingChanges()
                throw error
            }
        }

        // Data-driven, not insertedIds-driven: a run suspended after saving rows but
        // before post-processing would otherwise leave them unmirrored forever.
        @MainActor
        private static func postProcess(
            days: Int, now: Date, in ctx: ModelContext, errors: inout [String]
        ) -> PostProcess {
            var post = PostProcess()
            do {
                let fx = try FX.backfillTransactionEurAmounts(in: ctx)
                post.fxBackfilled = fx.updated
                post.fxSkipped = fx.skipped
            } catch { errors.append("fx: \(describe(error))") }
            do {
                let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
                let uncategorized = try ctx.fetch(FetchDescriptor<Transaction>(
                    predicate: #Predicate { $0.category == nil && $0.bookedAt >= cutoff }
                )).filter { $0.categorySource == .bank }.map(\.id)
                if !uncategorized.isEmpty {
                    post.categorized = try Categorize
                        .applyRulesToTransactions(in: ctx, txIds: uncategorized).updated
                }
            } catch { errors.append("categorize: \(describe(error))") }
            do {
                post.routedMirrors = try TransferRoutes
                    .apply(in: ctx, sinceDays: days).mirroredCreated
            } catch { errors.append("routes: \(describe(error))") }
            do {
                post.transfersMatched = try Transfers
                    .detect(in: ctx, sinceDays: days).matched
            } catch { errors.append("transfers: \(describe(error))") }
            do {
                _ = try Transfers.repairGroups(in: ctx)
            } catch { errors.append("repair: \(describe(error))") }
            do {
                let violations = try TransferInvariants.assertAll(in: ctx)
                if !violations.isEmpty {
                    errors.append(
                        "invariants: \(TransferInvariants.format(violations))")
                }
            } catch { errors.append("invariants-check: \(describe(error))") }
            return post
        }

        // A bank can take a minute to answer, so the banks are waited on at once: only the network
        // waits overlap, every step on the context stays on the main actor. A bank's own
        // connections still run in turn, since one can take over another's account and revoke it,
        // and a revoked connection must not then sync. A personal and a business login never take
        // over each other's accounts (D27), so those count as two banks. Results come in the order
        // the connections were made. `banksDone` hears the number of banks first, then each one as
        // it finishes.
        @MainActor
        public static func syncAll(
            api: any EBSyncAPI, in ctx: ModelContext, now: Date = .now,
            banksDone: (@MainActor (_ done: Int, _ of: Int) -> Void)? = nil
        ) async -> [SyncResult] {
            // The children run on the main actor as well, so the context and its models never leave it.
            nonisolated(unsafe) let ctx = ctx
            nonisolated(unsafe) let all = ((try? ctx.fetch(FetchDescriptor<Connection>(sortBy: [SortDescriptor(\.createdAt)]))) ?? [])
                .filter { $0.connector == .enablebanking }
            let banks = Dictionary(grouping: all.indices) {
                [all[$0].institutionId ?? all[$0].institutionName ?? all[$0].id.uuidString,
                 EBConnect.storedPsuType(of: all[$0]).rawValue]
            }.values
            let cleanUps = CleanUps()
            banksDone?(0, banks.count)
            return await withTaskGroup(of: [(Int, SyncResult)].self) { group in
                for indices in banks {
                    group.addTask { @MainActor in
                        var out: [(Int, SyncResult)] = []
                        for i in indices {
                            let connection = all[i]
                            if [.revoked, .expired, .closed].contains(connection.status) { continue }
                            do {
                                out.append((i, try await sync(
                                    connection: connection, api: api, in: ctx, now: now, cleanUps: cleanUps)))
                            } catch {
                                var failed = SyncResult(connectionId: connection.id)
                                failed.errors.append(describe(error))
                                out.append((i, failed))
                            }
                        }
                        return out
                    }
                }
                var results: [(Int, SyncResult)] = []
                var done = 0
                for await bank in group {
                    results += bank
                    done += 1
                    banksDone?(done, banks.count)
                }
                return results.sorted { $0.0 < $1.0 }.map(\.1)
            }
        }

        // A sync of every connection in a few words: how many synced cleanly, what came in, and
        // each bank that needs the user, reconnections first. syncAll skips expired connections,
        // so they're found by their status, not in the results. A bank the user closed isn't news.
        public struct Report: Equatable, Sendable {
            public var synced = 0
            public var newTransactions = 0
            public var problems: [String] = []
        }

        @MainActor
        public static func report(_ results: [SyncResult], in ctx: ModelContext) -> Report {
            let byConnection = Dictionary(results.map { ($0.connectionId, $0) }) { first, _ in first }
            let connections = ((try? ctx.fetch(FetchDescriptor<Connection>())) ?? [])
                .filter { $0.connector == .enablebanking }
                .sorted { ($0.institutionName ?? "") < ($1.institutionName ?? "") }
            var report = Report()
            var failed: [String] = []
            for connection in connections where connection.status != .closed {
                let name = connection.institutionName ?? "A bank"
                let result = byConnection[connection.id]
                report.newTransactions += result?.transactionsInserted ?? 0
                if connection.status == .expired || connection.status == .revoked {
                    report.problems.append("\(name) needs reconnecting in Settings")
                } else if connection.sessionId == nil {
                    continue  // a connection never finished has nothing to sync
                } else if let result, !result.errors.isEmpty {
                    failed.append("\(name) didn't sync; its connection in Settings shows why")
                } else if result != nil {
                    report.synced += 1
                }
            }
            report.problems += failed
            return report
        }

        // Closing keeps the connection and its accounts, so their history stays; reopening
        // lets the next sync find out whether the bank still answers.
        @MainActor
        public static func setClosed(
            _ connection: Connection, _ closed: Bool, in ctx: ModelContext, now: Date = .now
        ) throws {
            connection.status = closed ? .closed : .active
            if closed { connection.lastError = nil }
            connection.updatedAt = now
            try ctx.saveTouchingChanges()
        }

        public enum SyncError: Swift.Error, Equatable {
            case notEnableBanking
            case noSession
        }

        // MARK: - per-account

        @MainActor
        private static func syncAccount(
            _ sessionAccount: SessionAccount, connection: Connection, api: any EBSyncAPI,
            in ctx: ModelContext, now: Date, errors: inout [String]
        ) async throws -> [UUID] {
            guard isValidUid(sessionAccount.uid), let uid = sessionAccount.uid else {
                mergeMetadata([
                    "lastBadAccount": jsonObject(sessionAccount) ?? [:],
                    "lastBadAccountAt": isoFormatter.string(from: now),
                ], into: connection)
                try ctx.saveTouchingChanges()
                errors.append("bad-uid: Enable Banking returned an account with an invalid uid (\(sessionAccount.uid ?? "nil")). Re-authorize the connection.")
                return []
            }

            let details = try await api.getAccountDetails(uid)
            let balances = try await api.getAccountBalances(uid)
            let interim = EBHelpers.preferredBalance(balances.balances)
            let iban = EBHelpers.iban(ofDetails: details) ?? EBHelpers.iban(ofSession: sessionAccount)
            let currency = EBHelpers.normalizeCurrency(details.currency)
                ?? EBHelpers.normalizeCurrency(sessionAccount.currency)
                ?? EBHelpers.normalizeCurrency(interim?.balanceAmount.currency)
                ?? "EUR"
            let name = [details.name, sessionAccount.name, details.product, sessionAccount.product, iban]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? "Account"
            let institution = connection.institutionName ?? connection.institutionId ?? "Unknown"
            let balance = interim.flatMap { EBHelpers.decimal($0.balanceAmount.amount) }
            let discoveredMeta: [String: Any] = [
                "session": jsonObject(sessionAccount) ?? [:],
                "details": jsonObject(details) ?? [:],
            ]

            let connectionId = connection.id
            let existingByExternal = try ctx.fetch(FetchDescriptor<Account>(
                predicate: #Predicate { $0.connection?.id == connectionId && $0.externalId == uid }
            )).first

            var resolved = existingByExternal
            if resolved == nil, let iban {
                let byIban = try ctx.fetch(FetchDescriptor<Account>(
                    predicate: #Predicate { $0.iban == iban }
                )).filter { $0.connection?.connector == .enablebanking }
                // One login can show both the person's accounts and the company's. An account stays
                // with the kind of login that brought it in, or the first link would be revoked.
                let kind = EBConnect.storedPsuType(of: connection)
                if byIban.contains(where: { $0.connection.map(EBConnect.storedPsuType) != kind }) { return [] }
                if byIban.count > 1 {
                    errors.append("iban-ambiguous: \(iban) matches \(byIban.count) accounts across connections; refusing to re-point automatically. Resolve manually before continuing.")
                    return []
                }
                resolved = byIban.first
            }

            if let account = resolved,
               account.connection?.id != connectionId || account.externalId != uid {
                if account.connection?.id != connectionId, existingByExternal != nil {
                    errors.append("merge-conflict: \(iban ?? uid) already exists on this connection under a different account row; skipping cross-connection merge.")
                    return []
                }
                let previousConnection = account.connection
                account.connection = connection
                account.externalId = uid
                if let old = previousConnection, old.id != connectionId {
                    old.status = .revoked
                    mergeMetadata([
                        "replacedBy": connectionId.uuidString,
                        "replacedAt": isoFormatter.string(from: now),
                    ], into: old)
                    old.updatedAt = now
                }
            }

            if let account = resolved, account.archived {
                mergeMetadata(["lastDiscoveredAt": isoFormatter.string(from: now)], into: account)
                try ctx.saveTouchingChanges()
                return []
            }

            guard let account = resolved else {
                // Never-seen account: parked archived + pendingApproval, no transactions
                // until the user unarchives it (web parity).
                let space = try Spaces.forDiscovered(
                    business: EBConnect.storedPsuType(of: connection) == .business, in: ctx, now: now)
                let discovered = Account(
                    connection: connection, space: space, externalId: uid,
                    type: .bank, institution: institution, name: name,
                    currency: currency, iban: iban)
                discovered.archived = true
                var meta = discoveredMeta
                meta["discoveredAt"] = isoFormatter.string(from: now)
                meta["pendingApproval"] = true
                discovered.metadataJSON = try? JSONSerialization.data(withJSONObject: meta)
                ctx.insert(discovered)
                try ctx.saveTouchingChanges()
                return []
            }

            let prevMeta = metadata(of: account.metadataJSON)
            let accountId = account.id
            // Many banks give their full history only for a while after signing in, so one that
            // refused it is asked again after the next sign-in, not on every sync.
            let refusedThisSession = (prevMeta["historyRefusedAt"] as? String).flatMap(isoFormatter.date(from:))
                .map { $0 >= EBConnect.sessionStartedAt(of: connection) ?? .distantPast } ?? false
            let wantsHistory = try prevMeta["fullSyncRequested"] as? Bool == true
                || ctx.fetchCount(FetchDescriptor<Transaction>(predicate: #Predicate { $0.account?.id == accountId })) == 0
            let fullSync = wantsHistory && !refusedThisSession
            let currencyOverridden = prevMeta["currencyOverride"] as? Bool == true
            account.name = name
            if !currencyOverridden { account.currency = currency }
            account.iban = iban
            if let balance { account.balance = balance }
            account.balanceUpdatedAt = now
            mergeMetadata(discoveredMeta, into: account)
            try ctx.saveTouchingChanges()

            var dateFrom = fullSync
                ? isoDate(now.addingTimeInterval(-Double(txLookbackDays) * 86_400))
                : computeDateFrom(lastSyncAt: connection.lastSyncAt, now: now)

            var insertedIds: [UUID] = []
            var continuationKey: String?
            var pages = 0
            var historyRefused = false
            let limit = isoDate(now.addingTimeInterval(-Double(txLimitedLookbackDays) * 86_400))
            repeat {
                let resp: TransactionsResponse
                do {
                    resp = try await api.getAccountTransactions(uid, query: EBTransactionQuery(
                        dateFrom: dateFrom, transactionStatus: "BOOK",
                        continuationKey: continuationKey, strategy: "longest"))
                } catch let error as EnableBankingError
                    where error.status == 422 && error.body.contains("WRONG_REQUEST_PARAMETERS")
                    && pages == 0 && dateFrom < limit {
                    dateFrom = limit
                    historyRefused = true
                    continue
                }
                for (index, t) in resp.transactions.enumerated() {
                    guard let amount = EBHelpers.signedAmount(t), amount != 0 else { continue }
                    let fallbackId = "\(uid):\(t.bookingDate ?? t.valueDate ?? ""):\(t.transactionAmount.amount):\(t.creditDebitIndicator):\(t.entryReference ?? "p\(pages)-i\(index)")"
                    let externalId = EBHelpers.externalId(t, fallback: fallbackId)
                    let exists = try ctx.fetchCount(FetchDescriptor<Transaction>(
                        predicate: #Predicate {
                            $0.account?.id == accountId && $0.externalId == externalId
                        }
                    )) > 0
                    if exists { continue }
                    let description = EBHelpers.description(t)
                    let tx = Transaction(
                        account: account,
                        externalId: externalId,
                        bookedAt: EBHelpers.bookingDate(t) ?? now,
                        valueAt: EBHelpers.valueDate(t),
                        amount: amount,
                        currency: t.transactionAmount.currency,
                        direction: EBHelpers.direction(t.creditDebitIndicator),
                        description: description.isEmpty ? nil : description,
                        counterparty: EBHelpers.counterparty(t),
                        categorySource: .bank,
                        rawJSON: try? EBJSON.encoder.encode(t),
                        createdAt: now)
                    ctx.insert(tx)
                    insertedIds.append(tx.id)
                }
                continuationKey = resp.continuationKey
                pages += 1
            } while (historyRefused && pages == 0) || (continuationKey != nil && pages < txPageLimit)
            // Only once the rows are in, so a failed fetch asks for the history again.
            if fullSync {
                var meta = metadata(of: account.metadataJSON)
                meta["fullSyncRequested"] = historyRefused ? true : nil
                meta["historyRefusedAt"] = historyRefused ? isoFormatter.string(from: now) : nil
                account.metadataJSON = try? JSONSerialization.data(withJSONObject: meta)
            }
            try ctx.saveTouchingChanges()
            return insertedIds
        }

        // MARK: - small utilities

        // finishedAt is wall-clock, not the injected `now`: every run recorded a 0s duration
        // otherwise, which is the one number you want when diagnosing a timeout.
        private static func finish(_ run: SyncRun, status: SyncRunStatus, error: String?) {
            run.status = status
            run.finishedAt = .now
            run.error = error
        }

        private static func describe(_ error: Error) -> String {
            if isCutOff(error) { return CutOff.reason?.why.map { "cut off: \($0)" } ?? cutOff }
            if let eb = error as? EnableBankingError { return "\(eb.status) \(eb.body)" }
            if let url = error as? URLError { return "\(url.localizedDescription) (\(url.code.rawValue))" }
            return String(describing: error)
        }

        // URLSession answers a cancelled request with its own error. Only the sync's own task being
        // cancelled cuts it off; a request cancelled by itself stays that account's error.
        private static func isCutOff(_ error: Error) -> Bool {
            Task.isCancelled && (error is CancellationError || (error as? URLError)?.code == .cancelled)
        }

        private static func jsonObject<T: Encodable>(_ value: T) -> Any? {
            (try? EBJSON.encoder.encode(value))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) }
        }

        private static func metadata(of data: Data?) -> [String: Any] {
            guard let data,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return [:] }
            return object
        }

        private static func mergeMetadata(_ updates: [String: Any], into connection: Connection) {
            var meta = metadata(of: connection.metadataJSON)
            for (key, value) in updates { meta[key] = value }
            connection.metadataJSON = try? JSONSerialization.data(withJSONObject: meta)
        }

        private static func mergeMetadata(_ updates: [String: Any], into account: Account) {
            var meta = metadata(of: account.metadataJSON)
            for (key, value) in updates { meta[key] = value }
            account.metadataJSON = try? JSONSerialization.data(withJSONObject: meta)
        }
    }
}
