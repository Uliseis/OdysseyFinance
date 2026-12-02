#if DEBUG
import Foundation
import SwiftData
import CoreModel
import CoreIntegrations
import CoreLogic

// One-shot (gate G2 before the API sync is trusted): OFT212_VERIFY=1 with OFT212_ACCOUNT_ID=<account uuid>
// walks every page of Trading 212's order, dividend and cash history within its 20 requests a minute,
// matches each item against that account's statement events, and writes counts and booleans to
// Documents/t212-verify.json. It saves nothing to the store, so running it again only rewrites that file.
// Needs the phone unlocked (the key is in the Keychain) and the app in the foreground for a few minutes.
enum T212Verify {
    @MainActor
    static func runIfRequested(_ container: ModelContainer) {
        let env = ProcessInfo.processInfo.environment
        guard env["OFT212_VERIFY"] == "1" else { return }
        guard let raw = env["OFT212_ACCOUNT_ID"], let id = UUID(uuidString: raw) else {
            print("[T212Verify] set OFT212_ACCOUNT_ID to the Trading 212 account's id")
            return
        }
        // This launch's refreshes save nothing from the API's history.
        CoreLogic.Trading212Sync.held = true
        Task { await run(container.mainContext, accountId: id) }
    }

    @MainActor
    private static func run(_ ctx: ModelContext, accountId: UUID) async {
        guard let account = try? ctx.fetch(FetchDescriptor<Account>(predicate: #Predicate { $0.id == accountId })).first else {
            print("[T212Verify] no account with that id")
            return
        }
        do {
            let source = Trading212Client(credentials: try MarketKeychain().loadTrading212())
            print("[T212Verify] walking the API history; this takes a few minutes")
            let report = try await CoreLogic.Trading212Sync.verify(account: account, source: source, in: ctx) {
                try? await Task.sleep(for: $0)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let url = URL.documentsDirectory.appending(path: "t212-verify.json")
            try encoder.encode(report).write(to: url, options: .atomic)
            print("[T212Verify] wrote \(url.path)")
        } catch {
            print("[T212Verify] failed: \(error)")
        }
    }
}
#endif
