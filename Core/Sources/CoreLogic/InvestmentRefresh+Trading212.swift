import Foundation
import SwiftData
import CoreModel
import CoreIntegrations

extension CoreLogic.InvestmentRefresh {
    // What one run read from Trading 212: the value to record, and what following the history needs.
    struct Trading212Run {
        let source: any Trading212Source
        let store: any Trading212CacheStore
        var cache: CoreLogic.Trading212Cache
        var marketValueEur: Decimal
        let cashValueEur: Decimal?
        // Scopes the key lacked for the positions.
        var missingScopes: [String] = []
    }

    // The summary, then the positions. The value is the positions' values plus the summary's cash,
    // each in cents, from that one reading, so a P&L breakdown from the same reading has no value
    // check to show (D22); the summary's total is its cross-check. Without positions, or when they
    // and the cash miss the total by more than trading212GapLimit (an incomplete answer would lower
    // the value silently), the value is the summary's total in cents. A position in another wallet
    // is read in euros at the ECB rate of the reading's day, as that wallet's cash is (D26); without
    // one, the value is the summary's total. The reading is cached on the device, one per UTC day
    // (D23).
    @MainActor
    static func readTrading212(
        keychain: any MarketKeys, source makeSource: (Trading212Credentials) -> any Trading212Source,
        store: any Trading212CacheStore, ecb: any ECBRateSource, now: Date, outcome: inout Outcome
    ) async -> Trading212Run? {
        let source: any Trading212Source
        do {
            source = makeSource(try keychain.loadTrading212())
        } catch {
            outcome.failures.append("Trading 212: \(keyProblem(error, named: "API key"))")
            return nil
        }
        let summary: Trading212Summary
        do {
            summary = try await source.accountSummary()
        } catch {
            outcome.failures.append("Trading 212: \(requestProblem(error))")
            if let scope = (error as? Trading212Error)?.missingScope, var cache = store.load() {
                cache.missingScopes = [scope]
                try? store.save(cache)
            }
            return nil
        }
        let loaded = store.load()
        if loaded == nil { outcome.notices.append("The Trading 212 cache couldn't be read; it starts again from this reading.") }
        var run = Trading212Run(
            source: source, store: store, cache: loaded ?? .init(),
            marketValueEur: CoreLogic.Funds.cents(summary.totalValueEur), cashValueEur: summary.cashEur.map(CoreLogic.Funds.cents))
        guard let cash = summary.cashEur else {
            outcome.notices.append("Trading 212's summary has no cash figure, so its value is its total.")
            return run
        }
        let positions: [Trading212Position]
        do {
            positions = try await source.positions()
        } catch {
            if let scope = (error as? Trading212Error)?.missingScope {
                run.missingScopes.append(scope)
            } else if error is Trading212IncompleteAnswer {
                outcome.notices.append("Trading 212's positions came in more pages than were read; the value is the summary's total.")
            } else {
                outcome.notices.append("Trading 212 positions: \(requestProblem(error)); the value is the summary's total.")
            }
            return run
        }
        let wallets = Set(positions.map(\.walletCurrency)).subtracting(["EUR"])
        var rates: [String: EcbRate] = [:]
        if !wallets.isEmpty {
            let got = await CoreLogic.ECBRates.ensureLatest(wallets, on: now, kept: run.cache.ecbRates, source: ecb, now: now)
            run.cache.ecbRates = got.rates
            rates = CoreLogic.Trading212Reconciliation.walletRates(got.rates?.all ?? [], for: wallets, on: now)
            let unrated = wallets.subtracting(rates.keys)
            guard unrated.isEmpty else {
                let why = got.problem.map { "the ECB's rates couldn't be fetched: \($0)" } ?? "none is published"
                outcome.notices.append("Trading 212 valued its positions in \(unrated.sorted().joined(separator: ", ")), not "
                    + "euros, and there is no ECB rate from the week up to the reading (\(why)); the value is the summary's total.")
                return run
            }
        }
        // Sorted, so a reading that says nothing new compares equal to the one before.
        let reading = CoreLogic.T212Reading(
            takenAt: now, summary: .init(total: summary.totalValueEur, cash: cash, invested: summary.investedEur),
            positions: positions.map { p in
                let rate = rates[p.walletCurrency]
                func eur(_ value: Decimal) -> Decimal { rate.map { CoreLogic.Funds.cents(value / $0.rate) } ?? value }
                return .init(apiTicker: p.instrument.ticker, isin: p.instrument.isin, name: p.instrument.name,
                             currency: p.instrument.currency ?? "", quantity: p.quantity, averagePricePaid: p.averagePricePaid,
                             currentPrice: p.currentPrice, currentValueEur: eur(p.currentValue), totalCostEur: p.totalCost.map(eur),
                             walletCurrency: rate.map { _ in p.walletCurrency }, ecbRate: rate?.rate, ecbRateDay: rate?.date)
            }.sorted { $0.apiTicker < $1.apiTicker })
        let fromPositions = reading.positions.reduce(0) { $0 + CoreLogic.Funds.cents($1.currentValueEur) }
            + CoreLogic.Funds.cents(cash)
        let total = CoreLogic.Funds.cents(summary.totalValueEur)
        if abs(total - fromPositions) > trading212GapLimit(total: total) {
            outcome.notices.append("Trading 212's positions and cash come to \(plain(fromPositions)), "
                + "\(plain(abs(total - fromPositions))) \(total > fromPositions ? "short of" : "over") its summary's "
                + "\(plain(total)); the value is the summary's.")
        } else {
            run.marketValueEur = fromPositions
        }
        run.cache.add(reading)
        do { try store.save(run.cache) } catch { outcome.notices.append("The Trading 212 reading wasn't cached: \(error)") }
        return run
    }

    // The history follows only the account whose statements are imported, and only once it's turned
    // on in Settings (D23), after its value is saved; `accounts` is empty when it's off. The scopes
    // the key lacked stay in the cache for the account's page, and so do the ECB rates it values items
    // in other wallets at and, while such a wallet holds cash, that cash (D26).
    @MainActor
    static func followTrading212(
        _ accounts: [Account], run: inout Trading212Run, ecb: any ECBRateSource, in ctx: ModelContext, now: Date,
        outcome: inout Outcome
    ) async {
        var scopes = run.missingScopes
        let following = accounts.filter { (try? CoreLogic.Trading212Sync.follows($0, in: ctx)) == true }
        if following.count > 1 {
            outcome.failures.append("More than one account valued from Trading 212 holds its statements; its history isn't followed.")
        } else if !following.isEmpty, CoreLogic.Trading212Sync.held {
            outcome.notices.append("Trading 212's history isn't followed while it's being verified.")
        } else if let account = following.first {
            let name = account.displayName
            let sync = await CoreLogic.Trading212Sync.run(
                account: account, source: run.source, ecb: ecb, cache: &run.cache, store: run.store, in: ctx, now: now)
            scopes += sync.missingScopes
            if sync.inserted > 0 {
                outcome.notices.append("\(name): \(count(sync.inserted, "new Trading 212 event")) from the API.")
            }
            for endpoint in sync.endpoints {
                let label = endpoint.endpoint == .transactions ? "cash movements" : endpoint.endpoint.rawValue
                if let refused = endpoint.refused {
                    outcome.failures.append("\(name): Trading 212 \(label) not saved: \(refused).")
                }
                if let unfinished = endpoint.unfinished {
                    outcome.notices.append("\(name): Trading 212 \(label) stopped early (\(unfinished)); the next refresh goes on.")
                }
                if endpoint.waiting > 0, endpoint.waitingIsUnusual, let waitingFor = endpoint.waitingFor {
                    outcome.notices.append("\(name): \(count(endpoint.waiting, "new Trading 212 event")) in \(label) "
                        + "\(endpoint.waiting == 1 ? "waits" : "wait") for \(waitingFor); the next refresh goes on.")
                }
                if endpoint.transfers > 0 {
                    outcome.notices.append("\(name): Trading 212 reported \(count(endpoint.transfers, "transfer")), "
                        + "saved as money in or out; check it.")
                }
            }
            if let events = try? CoreLogic.BrokerEvents.events(for: account, in: ctx),
               let wallets = try? CoreLogic.Stocks.ledger(events).wallets {
                let currencies = Set(wallets.filter { $0.key != "EUR" && $0.value != 0 }.keys)
                if !currencies.isEmpty {
                    run.cache.ecbRates = await CoreLogic.ECBRates.ensureLatest(
                        currencies, on: run.cache.latest?.takenAt ?? now, kept: run.cache.ecbRates, source: ecb, now: now).rates
                }
            }
        }
        var seen = Set<String>()
        run.cache.missingScopes = scopes.filter { seen.insert($0).inserted }
        for scope in run.cache.missingScopes {
            outcome.notices.append("The Trading 212 key lacks \(scope): add it in Trading 212 → Settings → API.")
        }
        do { try run.store.save(run.cache) } catch { outcome.notices.append("The Trading 212 cache wasn't saved: \(error)") }
    }

    // The summary and the positions are a second apart, and prices move between them in market hours;
    // past €5 or 0.5% of the total, whichever is larger, the positions answer may be missing some.
    static func trading212GapLimit(total: Decimal) -> Decimal {
        max(5, CoreLogic.Funds.cents(abs(total) * Decimal(string: "0.005")!))
    }

    static func missingScopeText(_ scope: String) -> String {
        "the API key lacks \(scope); add it in Trading 212 → Settings → API"
    }
}
