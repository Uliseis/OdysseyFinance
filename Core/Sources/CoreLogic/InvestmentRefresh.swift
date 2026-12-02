import Foundation
import Security
import SwiftData
import CoreModel
import CoreIntegrations

extension CoreLogic {
    // Pulls today's market value for every investment account that has a live source and
    // records it as that day's snapshot; fund prices arrive a day or two late, so they value
    // each weekday up to their own date instead. Accounts without a source keep their typed
    // snapshot; contributions since it are added by Investments.computeAccountMetrics, so a
    // stale snapshot is only ever wrong by market movement, never by money paid in.
    public enum InvestmentRefresh {
        public struct Outcome: Equatable, Sendable {
            public var updated: [UUID] = []
            // Values that weren't saved, and why.
            public var failures: [String] = []
            // Worth knowing but nothing refused, like a value saved from a cached price.
            public var notices: [String] = []
            // Accounts with a live source; none means there was nothing to refresh.
            public var liveAccounts = 0
        }

        public static let cryptoPrefix = "crypto:"
        public static let trading212Source = "t212"
        public static let fundsSource = "funds"

        // Below the free EODHD plan's 20 a day: this count is per device, the plan's is not.
        public static let fundRequestsPerDay = 15
        // NAVs arrive a day late, a few days over a holiday close; older, the fund isn't being priced.
        static let fundPriceMaxBusinessDays = 4
        // A day's NAV move stays well inside this; past it a wrong share class or a misplaced
        // decimal is likelier than the market.
        static let fundJumpLimit = Decimal(string: "0.15")!
        // Weekdays valued in one refresh; a longer gap since the last value keeps the latest ones.
        static let fundGapDays = 60
        // Weekdays before the newest price day whose automatic values are valued again, so a
        // fund's late price corrects the days valued at its previous one.
        static let fundRevisitDays = 7
        // Daily prices older than this leave the cache, however far back a request reached.
        static let fundHistoryDays = 400
        // How far back the free EODHD plan serves prices: what a fund's page asks for once.
        static let fundYearDays = 365

        // A mistyped holding quantity produces a plausible-looking number that is wrong by
        // orders of magnitude (0,04512345 BTC read as 4512345 wrote a €257bn valuation).
        // Automatic writes are refused past this factor; typing a value by hand is not
        // guarded, because typing it IS the confirmation.
        public static let implausibleFactor: Decimal = 100

        public static func isImplausible(_ candidate: Decimal, previous: Decimal?) -> Bool {
            guard let previous, previous > 0, candidate > 0 else { return false }
            return candidate > previous * implausibleFactor
                || candidate * implausibleFactor < previous
        }

        public static func coinId(from source: String?) -> String? {
            guard let source, source.hasPrefix(cryptoPrefix) else { return nil }
            let id = String(source.dropFirst(cryptoPrefix.count))
            return id.isEmpty ? nil : id
        }

        @MainActor
        public static func liveValuedAccounts(in ctx: ModelContext) throws -> [Account] {
            try ctx.fetch(FetchDescriptor<Account>(
                predicate: #Predicate { $0.archived == false && $0.liveValueSource != nil }
            ))
        }

        @MainActor private static var current: Task<Outcome, Never>?
        // The latest year fetch, going or queued; each waits for the one before.
        @MainActor private static var yearFetch: Task<YearOutcome, Never>?

        // A call made while a run is going (the foreground sync and a pull to refresh) gets that
        // run's outcome: a second run would load the same fund price cache, fetch the same
        // prices again and lose count of the requests. The run is a task of its own, so a caller
        // that goes away (a pull to refresh whose screen closes) doesn't cut it short for the rest.
        @MainActor
        @discardableResult
        public static func run(
            in ctx: ModelContext,
            keychain: any MarketKeys = MarketKeychain(),
            crypto: any CryptoPriceSource = CryptoPriceClient(),
            fundPrices: @escaping (_ apiKey: String) -> any FundPriceSource = { EODHDClient(apiKey: $0) },
            fundPriceCache: any FundPriceCacheStore = FundPriceCacheFile(),
            trading212: @escaping (Trading212Credentials) -> any Trading212Source = { Trading212Client(credentials: $0) },
            trading212Cache: any Trading212CacheStore = Trading212CacheFile(),
            ecb: any ECBRateSource = ECBClient(),
            followTrading212History: Bool = CoreLogic.Trading212Sync.followsHistory(),
            now: Date = .now
        ) async -> Outcome {
            if let current { return await current.value }
            // A year fetch rewrites the same cache file, so the run starts after it.
            let fetching = yearFetch
            let task = Task {
                defer { current = nil }
                await wait(for: fetching)
                return await refreshAll(
                    in: ctx, keychain: keychain, crypto: crypto, fundPrices: fundPrices,
                    fundPriceCache: fundPriceCache, trading212: trading212, trading212Cache: trading212Cache, ecb: ecb,
                    followTrading212History: followTrading212History, now: now)
            }
            current = task
            return await task.value
        }

        // For a background task about to expire: the run is a task of its own, so cancelling
        // its caller leaves it going, and iOS suspends the app as soon as the task ends. Year
        // fetches go too, since a run may be waiting for one: each passes the cancel on to what
        // it waits for.
        @MainActor
        public static func cancel() {
            current?.cancel()
            yearFetch?.cancel()
        }

        // Waits for an earlier writer of the cache, cancelling it when this task is cancelled:
        // awaiting a task doesn't pass a cancel on.
        private static func wait<T: Sendable>(for task: Task<T, Never>?) async {
            await withTaskCancellationHandler {
                _ = await task?.value
            } onCancel: {
                task?.cancel()
            }
        }

        public enum YearOutcome: Equatable, Sendable {
            case fetched
            case alreadyHad
            // Nothing could be asked today, and why.
            case notToday(String)
            case failed(String)
            // Cut short by a cancel: the request it stopped isn't counted and the day's try is left
            // unused, so it can be asked again.
            case cancelled
        }

        // Whether a fund's page asks for its year: not fetched yet, and held, or sold recently
        // enough that a year of prices still reaches the days it was held.
        public static func wantsYear(isin: String, trades: [Funds.Trade], cache: FundPriceCache, now: Date) -> Bool {
            guard cache.funds[isin]?.yearFetchedDay == nil else { return false }
            let own = trades.filter { $0.isin == isin }
            guard let last = own.map(\.date).max() else { return false }
            let held = Funds.positions(own).first.map { $0.units > 0 } ?? false
            return held || now.timeIntervalSince(last) < Double(fundYearDays) * 86_400
        }

        // A fund's page charts a year of its prices, but a refresh keeps only the weeks it needs.
        // The year is asked for once per fund, with at most one try a UTC day, within the same
        // daily cap; a refresh that already fetched the fund today doesn't hold it back. Like a
        // run it is a task of its own, and the two never overlap: both rewrite the cache file.
        @MainActor
        @discardableResult
        public static func loadYear(
            isin: String,
            keychain: any MarketKeys = MarketKeychain(),
            fundPrices: @escaping (_ apiKey: String) -> any FundPriceSource = { EODHDClient(apiKey: $0) },
            fundPriceCache: any FundPriceCacheStore = FundPriceCacheFile(),
            now: Date = .now
        ) async -> YearOutcome {
            await queued {
                await fetchYear(
                    isin: isin, keychain: keychain, source: fundPrices, store: fundPriceCache,
                    today: Funds.dayStart(now))
            }
        }

        // A held stock's page charts the days its positions readings don't cover from EODHD closes
        // (never its P&L, which is always Trading 212's): its listing, a year of closes and, priced in
        // another currency, a year of that currency's euro rates. Each is asked for once, under a
        // fund year's rules: the same daily cap, at most one try a UTC day, never alongside a refresh
        // or another year fetch. The rates are shared by every stock in the currency and asked for
        // again only when they end more than a week before the year of a stock that needs them.
        @MainActor
        @discardableResult
        public static func loadStockYear(
            isin: String,
            currency: String,
            held: Bool,
            keychain: any MarketKeys = MarketKeychain(),
            stockPrices: @escaping (_ apiKey: String) -> any StockPriceSource = { EODHDClient(apiKey: $0) },
            fundPriceCache: any FundPriceCacheStore = FundPriceCacheFile(),
            now: Date = .now
        ) async -> YearOutcome {
            guard held else { return .failed("only a held stock gets a year of prices") }
            return await queued {
                await fetchStockYear(
                    isin: isin, currency: currency, keychain: keychain, source: stockPrices,
                    store: fundPriceCache, today: Funds.dayStart(now))
            }
        }

        // Whether a stock's page asks for its year: held, and without its year or the euro rates its
        // newest closes need, so a fetch would ask for something.
        public static func wantsStockYear(isin: String, currency: String, held: Bool, cache: FundPriceCache, now: Date) -> Bool {
            held && (cache.stocks[isin]?.yearFetchedDay == nil
                     || stockNeedsRates(cache, isin: isin, currency: currency, today: Funds.dayStart(now)))
        }

        // Rates fetched more than a week before the stock's year leave its newest closes unconverted.
        static func stockNeedsRates(_ cache: FundPriceCache, isin: String, currency: String, today: Date) -> Bool {
            guard let rateCurrency = FundPriceCache.rateCurrency(for: currency) else { return false }
            guard let fetched = cache.forex[rateCurrency]?.fetchedDay else { return true }
            return Funds.days(from: fetched, to: cache.stocks[isin]?.yearFetchedDay ?? today) > Funds.priceMaxAgeDays
        }

        // Year fetches run one after another, each after the refresh going when it was asked for:
        // they all rewrite the cache file. Like a run, each is a task of its own.
        @MainActor
        private static func queued(_ fetch: @escaping @MainActor () async -> YearOutcome) async -> YearOutcome {
            let running = current, previous = yearFetch
            let task = Task {
                await wait(for: previous)
                await wait(for: running)
                return await fetch()
            }
            yearFetch = task
            let outcome = await task.value
            if yearFetch == task { yearFetch = nil }
            return outcome
        }

        // When the background refresh may next start: the first 6:00 local at least six hours
        // away. A fund's price changes once a day and iOS starts the task later than asked
        // anyway, so a run each morning is enough, and never one straight after another.
        public static func nextBackgroundRun(after now: Date, timeZone: TimeZone = .current) -> Date {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = timeZone
            let earliest = now.addingTimeInterval(6 * 3600)
            var run = cal.date(bySettingHour: 6, minute: 0, second: 0, of: now) ?? earliest
            while run < earliest {
                guard let next = cal.date(byAdding: .day, value: 1, to: run) else { return earliest }
                run = next
            }
            return run
        }

        // nil keeps the run already booked: booking again from a launch between midnight and
        // 6:00 would push that morning's run to the next day.
        public static func backgroundRunToBook(
            after now: Date, alreadyBooked: Bool, timeZone: TimeZone = .current
        ) -> Date? {
            alreadyBooked ? nil : nextBackgroundRun(after: now, timeZone: timeZone)
        }

        @MainActor
        private static func refreshAll(
            in ctx: ModelContext, keychain: any MarketKeys, crypto: any CryptoPriceSource,
            fundPrices: (_ apiKey: String) -> any FundPriceSource, fundPriceCache: any FundPriceCacheStore,
            trading212 makeTrading212: (Trading212Credentials) -> any Trading212Source,
            trading212Cache: any Trading212CacheStore, ecb: any ECBRateSource, followTrading212History: Bool, now: Date
        ) async -> Outcome {
            var outcome = Outcome()
            guard let accounts = try? liveValuedAccounts(in: ctx), !accounts.isEmpty else {
                return outcome
            }
            outcome.liveAccounts = accounts.count

            // One request for every coin held, not one per account.
            let coinIds = Array(Set(accounts.compactMap { coinId(from: $0.liveValueSource) }))
            var prices: [String: Decimal] = [:]
            if !coinIds.isEmpty {
                do { prices = try await crypto.prices(for: coinIds) }
                catch { outcome.failures.append("Crypto prices: \(requestProblem(error))") }
            }

            var t212: Trading212Run?
            if accounts.contains(where: { $0.liveValueSource == trading212Source }) {
                t212 = await readTrading212(
                    keychain: keychain, source: makeTrading212, store: trading212Cache, ecb: ecb, now: now, outcome: &outcome)
            }

            let fundAccounts = accounts.filter { $0.liveValueSource == fundsSource }
            if !fundAccounts.isEmpty {
                await refreshFunds(
                    fundAccounts, in: ctx, keychain: keychain, source: fundPrices,
                    cache: fundPriceCache, now: now, outcome: &outcome)
            }

            for account in accounts where account.liveValueSource != fundsSource {
                guard let source = account.liveValueSource else { continue }
                var market: Decimal?
                var cash: Decimal?

                if source == trading212Source, let t212 {
                    market = t212.marketValueEur
                    cash = t212.cashValueEur
                } else if let coin = coinId(from: source), let price = prices[coin] {
                    guard let qty = account.assetQuantity else {
                        outcome.failures.append("\(account.displayName): no quantity set")
                        continue
                    }
                    market = qty * price
                }

                guard let market, market > 0 else { continue }

                // Compare against the newest reading that wasn't itself written today, so a
                // bad value recorded an hour ago can still be corrected by a good one.
                // UTC day, matching recordValuation's overwrite window — on a local calendar
                // the two disagree either side of midnight and the guard would compare
                // against the very row about to be replaced.
                var cal = Calendar(identifier: .iso8601)
                cal.timeZone = TimeZone(identifier: "UTC")!
                let today = cal.startOfDay(for: now)
                let previous = (try? Investments.listValuations(for: [account.id], in: ctx))?
                    .last(where: { $0.asOf < today })?
                    .marketValueEur
                if isImplausible(market, previous: previous) {
                    outcome.failures.append(
                        "\(account.displayName): \(Self.plain(market)) is far from the last "
                        + "reading (\(Self.plain(previous ?? 0))). Check the quantity; not saved.")
                    continue
                }

                do {
                    try Investments.recordValuation(
                        account: account, marketValueEur: market, cashValueEur: cash,
                        asOf: now, notes: "auto: \(source)", in: ctx, now: now)
                    outcome.updated.append(account.id)
                } catch {
                    outcome.failures.append("\(account.displayName): \(error)")
                }
            }
            // After the values: they're saved whatever the history does.
            if var t212 {
                await followTrading212(
                    followTrading212History ? accounts.filter { $0.liveValueSource == trading212Source } : [], run: &t212,
                    ecb: ecb, in: ctx, now: now, outcome: &outcome)
            }
            return outcome
        }

        // MARK: - Funds

        private struct FundAccount {
            let account: Account
            let trades: [Funds.Trade]
            let ledger: Funds.CashLedger
            let legs: [Investments.ContributionLeg]
            let valuations: [PortfolioValuation]
            let held: [String]
            // Held now, or traded since the last value or the first day a refresh may correct, so
            // held on some day still to be valued or corrected.
            let priced: Set<String>

            var lastDay: Date? { valuations.last.map { Funds.dayStart($0.asOf) } }
        }

        // Every funds account is valued, after refreshing the prices, on each weekday since its
        // last valuation up to its newest fund price, dated by the prices rather than the refresh,
        // and its automatic values of the week before are valued again.
        @MainActor
        private static func refreshFunds(
            _ accounts: [Account], in ctx: ModelContext, keychain: any MarketKeys,
            source makeSource: (String) -> any FundPriceSource, cache store: any FundPriceCacheStore,
            now: Date, outcome: inout Outcome
        ) async {
            let apiKey: String
            do {
                apiKey = try keychain.loadEODHD()
            } catch {
                let why = keyProblem(error, named: "EODHD key")
                for account in accounts { outcome.failures.append("\(account.displayName): \(why); not saved.") }
                return
            }
            let today = Funds.dayStart(now)
            // The first day a refresh may correct: fundRevisitDays weekdays before the newest price
            // day, which is refused past fundPriceMaxBusinessDays old (one weekday more from a weekend).
            let firstCorrected = weekday(fundRevisitDays + fundPriceMaxBusinessDays + 1, before: today)
            var ready: [FundAccount] = []
            for account in accounts {
                do {
                    guard let ledger = try FundTrades.cashLedger(for: account, in: ctx) else {
                        outcome.failures.append("\(account.displayName): set the cash at the broker first; not saved.")
                        continue
                    }
                    let trades = try FundTrades.trades(for: account, in: ctx)
                    let valuations = try Investments.listValuations(for: [account.id], in: ctx)
                    let lastDay = valuations.last.map { Funds.dayStart($0.asOf) }
                    let held = Funds.positions(trades).filter { $0.units > 0 }.map(\.isin)
                    let after = lastDay.map { min($0, firstCorrected) }
                    let traded = trades.filter { t in after.map { Funds.dayStart(t.date) > $0 } ?? false }.map(\.isin)
                    ready.append(FundAccount(
                        account: account, trades: trades, ledger: ledger,
                        legs: try Investments.listContributionLegs(for: [account.id], in: ctx),
                        valuations: valuations, held: held, priced: Set(held + traded)))
                } catch {
                    outcome.failures.append("\(account.displayName): \(error)")
                }
            }

            // By ISIN: a week before the oldest last value among the accounts that need its prices,
            // or before the first day they may correct.
            var since: [String: Date] = [:]
            for fund in ready {
                guard let lastDay = fund.lastDay else { continue }
                let from = min(lastDay, firstCorrected).addingTimeInterval(-7 * 86_400)
                for isin in fund.priced { since[isin] = min(since[isin] ?? from, from) }
            }
            let refresh = await refreshPrices(
                ready.reduce(into: Set<String>()) { $0.formUnion($1.priced) }.sorted(), since: since,
                store: store, source: makeSource(apiKey), today: today)
            if refresh.keyRejected { outcome.failures.append("EODHD rejected the key; check it in Settings.") }
            if let then = refresh.unreadableCache {
                outcome.notices.append("The fund price cache couldn't be read; \(then).")
            }
            if let why = refresh.saveFailure { outcome.notices.append("Fund prices weren't cached: \(why)") }

            var fundNotices: Set<String> = []
            var accountNotices: [String] = []
            for fund in ready {
                accountNotices += recordValues(
                    of: fund, refresh: refresh, today: today, in: ctx, now: now,
                    fundNotices: &fundNotices, outcome: &outcome)
            }
            outcome.notices += fundNotices.sorted() + accountNotices
        }

        // A held fund that can't be priced refuses the account; a day one held fund has no price
        // for is left out. A total without it would read as a loss that never happened. Returns
        // the account's notices.
        @MainActor
        private static func recordValues(
            of fund: FundAccount, refresh: PriceRefresh, today: Date, in ctx: ModelContext, now: Date,
            fundNotices: inout Set<String>, outcome: inout Outcome
        ) -> [String] {
            let name = fund.account.displayName
            let cache = refresh.cache
            var problems: [String] = []
            var awaiting: [String] = []
            var newest: [Date] = []
            // A held jump stops the values at the fund's last accepted day.
            var until: Date?
            for isin in fund.held {
                let entry = cache.funds[isin]
                let label = entry?.name ?? isin
                let why = refresh.notRefreshed[isin].map { " (\($0))" } ?? ""
                if let entry, entry.currency != "EUR" {
                    problems.append("\(label): priced in \(entry.currency), not EUR")
                } else if let price = entry?.price, let priceDay = entry?.priceDay {
                    if businessDays(after: priceDay, through: today) > fundPriceMaxBusinessDays {
                        problems.append("\(label): its latest price is from \(isoDay(priceDay)), "
                            + "more than \(fundPriceMaxBusinessDays) business days ago\(why)")
                    } else if let pending = entry?.pendingPrice, let pendingDay = entry?.pendingDay {
                        let from = pendingDay == priceDay ? entry?.previousPrice : price
                        awaiting.append("\(label): new price awaiting confirmation (\(pending) for \(isoDay(pendingDay)) "
                            + "is more than \(fundJumpLimit * 100)% from \(from.map { "\($0)" } ?? "the one before"); "
                            + "a later day's price confirms or replaces it)")
                        newest.append(priceDay)
                        until = min(until ?? priceDay, priceDay)
                    } else {
                        newest.append(priceDay)
                        if !why.isEmpty {
                            fundNotices.insert("\(label): not refreshed\(why); valued at its price of \(isoDay(priceDay)).")
                        }
                    }
                } else {
                    problems.append("\(label): no price yet\(why)")
                }
            }
            guard problems.isEmpty else {
                outcome.failures.append("\(name): \(problems.joined(separator: "; ")); not saved.")
                return []
            }

            // Every weekday after the last value up to the newest price, then that day itself: an
            // automatic value already on it is replaced when it differs. Without funds held, cash
            // is known today. A last value after the newest price leaves nothing to fill.
            let through = min(newest.max() ?? today, until ?? .distantFuture)
            if !awaiting.isEmpty {
                outcome.failures.append("\(name): \(awaiting.joined(separator: "; ")); no value after \(Funds.dayRange(through...through)).")
            }
            let lastDay = fund.lastDay
            var days: [Date] = []
            if lastDay.map({ $0 <= through }) ?? true {
                days = lastDay.map { $0 == through ? [] : weekdays(after: $0, before: through) } ?? []
                days.append(through)
            }
            let capped = days.count > fundGapDays
            days = Array(days.suffix(fundGapDays))

            let prices = cache.funds.compactMapValues { $0.currency == "EUR" ? $0.dailyPrices : nil }
            // The day's value, the same for a new value and a corrected one: in cents, and dated
            // late enough to include the transfers booked that day, so Investments doesn't add a
            // timed one on top again. No market value when a fund held that day has no price.
            func valued(_ day: Date) -> (market: Decimal?, missing: [String], cash: Decimal, asOf: Date) {
                let value = Funds.value(on: day, trades: fund.trades, prices: prices, cash: fund.ledger)
                return (value.valueEur.map(Funds.cents), value.missingISINs, Funds.cents(fund.ledger.cash(on: day)),
                        fund.legs.map(\.bookedAt).filter { Funds.dayStart($0) == day }.max() ?? day)
            }
            let note = "auto: \(fundsSource)"
            // False when not saved, with the failure said.
            func record(_ market: Decimal, cash: Decimal, asOf: Date) -> Bool {
                do {
                    try Investments.recordValuation(
                        account: fund.account, marketValueEur: market, cashValueEur: cash,
                        asOf: asOf, notes: note, in: ctx, now: now)
                    return true
                } catch {
                    outcome.failures.append("\(name): \(error)")
                    return false
                }
            }

            var previous = days.first.flatMap { first in
                fund.valuations.last { Funds.dayStart($0.asOf) < first }?.marketValueEur
            }
            // Of the days filled, only the last value's can already hold any.
            let onLastDay = Array(fund.valuations.reversed().prefix { Funds.dayStart($0.asOf) == lastDay })
            var recorded: [Date] = []
            var unpriced: [Date] = []
            var missing: Set<String> = []
            var refused = false
            var kept: Date?
            for day in days {
                let value = valued(day)
                guard let market = value.market else {
                    unpriced.append(day)
                    missing.formUnion(value.missing)
                    continue
                }
                guard market > 0 else { continue }
                if day == lastDay {
                    // Typed in or sent by Claude: someone meant that figure for that day. Beside
                    // another value, saving could replace either.
                    guard onLastDay.count == 1, let existing = onLastDay.first, existing.notes?.hasPrefix(note) == true else {
                        kept = day
                        continue
                    }
                    if existing.marketValueEur == market, existing.cashValueEur == value.cash, existing.asOf == value.asOf {
                        continue
                    }
                }
                if isImplausible(market, previous: previous) {
                    outcome.failures.append(
                        "\(name): \(Self.plain(market)) is far from the last "
                        + "reading (\(Self.plain(previous ?? 0))). Check the quantity; not saved.")
                    refused = true
                    break
                }
                guard record(market, cash: value.cash, asOf: value.asOf) else {
                    refused = true
                    break
                }
                recorded.append(day)
                previous = market
            }

            // The automatic values of the last weekdays up to the newest price day are valued again,
            // so a day valued before a late fund's own price arrived, or by a build that dated values
            // by when it ran, is corrected. Weekend values from such a build too: the rule values
            // any day. Typed values, Claude's and days that can't be valued now are left as they are.
            var corrected: [Date] = []
            var leftAlone: [String] = []
            let firstRevisited = weekday(fundRevisitDays, before: through)
            let recent = Dictionary(grouping: fund.valuations) { Funds.dayStart($0.asOf) }
                .filter { $0.key >= firstRevisited && $0.key <= through && !days.contains($0.key) }
            for (day, values) in recent.sorted(by: { $0.key < $1.key }) where !refused {
                // Saving replaces whichever of the day's values it finds first.
                guard values.count == 1, let existing = values.first, existing.notes?.hasPrefix(note) == true else {
                    continue
                }
                let value = valued(day)
                guard let market = value.market, market > 0 else { continue }
                if existing.marketValueEur == market, existing.cashValueEur == value.cash, existing.asOf == value.asOf {
                    continue
                }
                // Each day against its own reading before, so one refusal doesn't hold back the rest.
                // The value it would replace stays, so that's no failure.
                if let reading = fund.valuations.last(where: { Funds.dayStart($0.asOf) < day }),
                   isImplausible(market, previous: reading.marketValueEur) {
                    let readingDay = Funds.dayStart(reading.asOf)
                    leftAlone.append("\(name): left the \(Funds.dayRange(day...day)) value as it was; the new one "
                        + "looks implausible next to the \(Funds.dayRange(readingDay...readingDay)) reading.")
                    continue
                }
                guard record(market, cash: value.cash, asOf: value.asOf) else {
                    refused = true
                    break
                }
                corrected.append(day)
            }

            var notices: [String] = []
            if !recorded.isEmpty || !corrected.isEmpty { outcome.updated.append(fund.account.id) }
            if let first = recorded.first, let last = recorded.last {
                notices.append("\(name): values recorded for \(count(recorded.count, "day")) "
                    + "(\(Funds.dayRange(first...last))).")
            }
            if let first = corrected.first, let last = corrected.last {
                notices.append("\(name): corrected \(count(corrected.count, "recent value")) "
                    + "(\(Funds.dayRange(first...last))) with newer prices.")
            }
            notices += leftAlone
            if capped, let lastDay {
                notices.append("\(name): the gap since \(Funds.dayRange(lastDay...lastDay)) is longer than "
                    + "\(fundGapDays) weekdays; only the latest \(fundGapDays) were filled.")
            }
            if let first = unpriced.first, let last = unpriced.last {
                let labels = missing.sorted().map { cache.funds[$0]?.name ?? $0 }
                outcome.failures.append("\(name): \(count(unpriced.count, "day")) not valued "
                    + "(\(Funds.dayRange(first...last))): no price in the week before for \(labels.joined(separator: ", ")).")
            }
            if let kept {
                notices.append("\(name): kept the value entered on \(Funds.dayRange(kept...kept)).")
            } else if recorded.isEmpty, corrected.isEmpty, unpriced.isEmpty, !refused, let lastDay {
                notices.append("\(name): no new prices since \(Funds.dayRange(lastDay...lastDay)).")
            }
            return notices
        }

        private struct PriceRefresh {
            var cache: FundPriceCache
            // By ISIN: why a fund's cached price, if it has one, wasn't refreshed.
            var notRefreshed: [String: String] = [:]
            var keyRejected = false
            var saveFailure: String?
            // What a cache that couldn't be read means for this run.
            var unreadableCache: String?
        }

        // A name and currency once per fund, a price at most once per fund per UTC day, and no
        // request past the daily cap. Saved with the count before every request, so a process
        // killed mid-request still counts it, and again after with its answer.
        @MainActor
        private static func refreshPrices(
            _ isins: [String], since: [String: Date], store: any FundPriceCacheStore,
            source: any FundPriceSource, today: Date
        ) async -> PriceRefresh {
            let (loaded, unreadable, today) = cacheForToday(store, today: today)
            var result = PriceRefresh(cache: loaded, unreadableCache: unreadable)
            func save() {
                do { try store.save(result.cache) } catch { result.saveFailure = "\(error)" }
            }
            // A rejected key fails every request the same way, so it ends the run's requests.
            func keepFetching(after error: any Error, isin: String, notFound: String) -> Bool {
                switch error as? FundPriceError {
                case .unauthorized:
                    result.keyRejected = true
                    return false
                case .rateLimited:
                    result.cache.requestCount = fundRequestsPerDay
                default:
                    break
                }
                result.notRefreshed[isin] = describe(error, notFound: notFound)
                return true
            }
            for isin in isins {
                if result.cache.funds[isin] == nil {
                    if result.cache.failedLookups[isin] == today {
                        result.notRefreshed[isin] = notListed
                        continue
                    }
                    guard result.cache.requestCount < fundRequestsPerDay else {
                        result.notRefreshed[isin] = capReached
                        continue
                    }
                    // Cancelled, even while it waited for a year fetch, the run sends nothing more.
                    guard !Task.isCancelled else { break }
                    result.cache.requestCount += 1
                    save()
                    defer { save() }
                    do {
                        let info = try await source.lookup(isin: isin)
                        result.cache.funds[isin] = FundPriceCache.Entry(name: info.name, currency: info.currency)
                    } catch {
                        if isCancellation(error) {
                            result.cache.requestCount -= 1
                            break
                        }
                        if error as? FundPriceError == .notFound { result.cache.failedLookups[isin] = today }
                        if keepFetching(after: error, isin: isin, notFound: notListed) { continue } else { break }
                    }
                }
                guard var entry = result.cache.funds[isin], entry.currency == "EUR", entry.fetchedDay != today else {
                    continue
                }
                guard result.cache.requestCount < fundRequestsPerDay else {
                    result.notRefreshed[isin] = capReached
                    continue
                }
                guard !Task.isCancelled else { break }
                result.cache.requestCount += 1
                save()
                defer { save() }
                do {
                    let quotes = try await source.recent(isin: isin, currency: entry.currency, since: since[isin])
                    entry.fetchedDay = today
                    accept(quotes, into: &entry)
                    backfill(quotes, into: &entry)
                    // A fund whose year was fetched keeps it for its page's chart.
                    let kept = entry.yearFetchedDay == nil
                        ? dailyPricesKept(since: since[isin], today: today)
                        : today.addingTimeInterval(-Double(fundHistoryDays) * 86_400)
                    entry.history.removeAll { $0.date < kept }
                    result.cache.funds[isin] = entry
                } catch {
                    if isCancellation(error) {
                        result.cache.requestCount -= 1
                        break
                    }
                    if error as? FundPriceError == .notFound {
                        entry.fetchedDay = today
                        result.cache.funds[isin] = entry
                    }
                    if !keepFetching(after: error, isin: isin, notFound: "EODHD has no recent price for it") { break }
                }
            }
            return result
        }

        private static let capReached = "no EODHD requests left today"
        private static let notListed = "EODHD doesn't list this ISIN as a fund"

        // The cache with today's request count, what one that couldn't be read means for this run,
        // and the day its requests count against.
        private static func cacheForToday(
            _ store: any FundPriceCacheStore, today: Date
        ) -> (cache: FundPriceCache, unreadable: String?, today: Date) {
            let loaded = store.load()
            var cache = loaded ?? FundPriceCache()
            var unreadable: String?
            if loaded == nil {
                // Counts are saved before each request, so a cache last written before today
                // counted none of today's: start again, and the first request writes over it.
                // Written today, or at an unknown time, it can't say how many today made: assume
                // all of them and send nothing, so a cache that can be read again keeps its prices
                // and held jumps.
                if let modified = store.modificationDate(), Funds.dayStart(modified) < today {
                    unreadable = "it starts again from the prices fetched now"
                } else {
                    cache.requestDay = today
                    cache.requestCount = fundRequestsPerDay
                    unreadable = "no fund prices are fetched today"
                }
            }
            // One that waited behind another past midnight UTC starts with the day before: the next
            // day already counted stays, so its count isn't reset. A day further ahead was left by
            // a clock set forward, and today starts again.
            if let day = cache.requestDay, Funds.days(from: today, to: day) == 1 { return (cache, unreadable, day) }
            if cache.requestDay != today {
                cache.requestDay = today
                cache.requestCount = 0
                cache.failedLookups = [:]
                cache.yearAttempts = [:]
                cache.stockAttempts = [:]
                cache.forexAttempts = [:]
            }
            return (cache, unreadable, today)
        }

        // A lookup first when the cache doesn't know the fund, then the year in one request, taken
        // in like a refresh's window so the misprint and jump guards apply. Every request is
        // counted against the daily cap and saved before it goes out, and marks the fund tried
        // for the day whatever the answer; one cut short by a cancelled task does neither, and a
        // cancel before a later request takes back the try.
        @MainActor
        private static func fetchYear(
            isin: String, keychain: any MarketKeys, source makeSource: (String) -> any FundPriceSource,
            store: any FundPriceCacheStore, today: Date
        ) async -> YearOutcome {
            let loaded = cacheForToday(store, today: today)
            let today = loaded.today
            var cache = loaded.cache
            if cache.funds[isin]?.yearFetchedDay != nil { return .alreadyHad }
            if cache.yearAttempts[isin] == today { return .notToday("a year of prices was already asked for today") }
            if cache.funds[isin] == nil, cache.failedLookups[isin] == today { return .failed(notListed) }
            let source: any FundPriceSource
            do {
                source = makeSource(try keychain.loadEODHD())
            } catch {
                return .failed(keyProblem(error, named: "EODHD key"))
            }
            let full = YearOutcome.notToday(loaded.unreadable.map { "the fund price cache couldn't be read; \($0)" } ?? capReached)
            var saveFailure: String?
            func save() {
                do { try store.save(cache); saveFailure = nil } catch { saveFailure = "\(error)" }
            }
            // False when cancelled, even while it waited: then it sends nothing, and takes back the
            // day's try an earlier request of this fetch marked (it started unmarked).
            func send() -> Bool {
                guard !Task.isCancelled else {
                    if cache.yearAttempts[isin] == today {
                        cache.yearAttempts[isin] = nil
                        save()
                    }
                    return false
                }
                cache.requestCount += 1
                cache.yearAttempts[isin] = today
                save()
                return true
            }
            func failed(_ error: any Error, notFound: String) -> YearOutcome {
                defer { save() }
                if isCancellation(error) {
                    cache.requestCount -= 1
                    cache.yearAttempts[isin] = nil
                    return .cancelled
                }
                switch error as? FundPriceError {
                case .unauthorized: return .failed("EODHD rejected the key; check it in Settings")
                case .rateLimited: cache.requestCount = fundRequestsPerDay
                case .notFound where cache.funds[isin] == nil: cache.failedLookups[isin] = today
                default: break
                }
                return .failed(describe(error, notFound: notFound))
            }

            if cache.funds[isin] == nil {
                guard cache.requestCount < fundRequestsPerDay else { return full }
                guard send() else { return .cancelled }
                do {
                    let info = try await source.lookup(isin: isin)
                    cache.funds[isin] = FundPriceCache.Entry(name: info.name, currency: info.currency)
                    save()
                } catch {
                    return failed(error, notFound: notListed)
                }
            }
            guard var entry = cache.funds[isin] else { return .failed(notListed) }
            guard entry.currency == "EUR" else { return .failed("priced in \(entry.currency), not EUR") }
            guard cache.requestCount < fundRequestsPerDay else { return full }
            guard send() else { return .cancelled }
            do {
                let since = today.addingTimeInterval(-Double(fundYearDays) * 86_400)
                let quotes = try await source.recent(isin: isin, currency: entry.currency, since: since)
                entry.fetchedDay = today
                accept(quotes, into: &entry)
                backfill(quotes, into: &entry)
                entry.yearFetchedDay = today
                cache.funds[isin] = entry
            } catch {
                // As in a refresh: EODHD has nothing for it today, so a refresh doesn't ask again.
                if error as? FundPriceError == .notFound {
                    entry.fetchedDay = today
                    cache.funds[isin] = entry
                }
                return failed(error, notFound: "EODHD has no prices for it")
            }
            save()
            if let saveFailure { return .failed("the prices couldn't be cached: \(saveFailure)") }
            return .fetched
        }

        // Like fetchYear: the listing when the cache doesn't know the stock, its year, then its
        // currency's rates when it needs them, each counted, marked tried and saved before it goes
        // out. A request for the rates also marks the currency tried, whichever stock sent it.
        @MainActor
        private static func fetchStockYear(
            isin: String, currency: String, keychain: any MarketKeys,
            source makeSource: (String) -> any StockPriceSource, store: any FundPriceCacheStore, today: Date
        ) async -> YearOutcome {
            let loaded = cacheForToday(store, today: today)
            let today = loaded.today
            var cache = loaded.cache
            let rateCurrency = FundPriceCache.rateCurrency(for: currency)
            func needsRates() -> Bool { stockNeedsRates(cache, isin: isin, currency: currency, today: today) }
            if cache.stocks[isin]?.yearFetchedDay != nil, !needsRates() { return .alreadyHad }
            if cache.stockAttempts[isin] == today { return .notToday("a year of prices was already asked for today") }
            let source: any StockPriceSource
            do {
                source = makeSource(try keychain.loadEODHD())
            } catch {
                return .failed(keyProblem(error, named: "EODHD key"))
            }
            let full = YearOutcome.notToday(loaded.unreadable.map { "the fund price cache couldn't be read; \($0)" } ?? capReached)
            let since = today.addingTimeInterval(-Double(fundYearDays) * 86_400)
            let oldest = today.addingTimeInterval(-Double(fundHistoryDays) * 86_400)
            var saveFailure: String?
            func save() {
                do { try store.save(cache); saveFailure = nil } catch { saveFailure = "\(error)" }
            }
            // False when cancelled, even while it waited: then it sends nothing, and takes back the
            // stock's try an earlier request of this fetch marked (it started unmarked). A refused
            // request is never the rates, the last, so the currency's try is another stock's.
            func send(rates: Bool = false) -> Bool {
                guard !Task.isCancelled else {
                    if cache.stockAttempts[isin] == today {
                        cache.stockAttempts[isin] = nil
                        save()
                    }
                    return false
                }
                cache.requestCount += 1
                cache.stockAttempts[isin] = today
                if rates, let rateCurrency { cache.forexAttempts[rateCurrency] = today }
                save()
                return true
            }
            func failed(_ error: any Error, notFound: String, rates: Bool = false) -> YearOutcome {
                defer { save() }
                if isCancellation(error) {
                    cache.requestCount -= 1
                    cache.stockAttempts[isin] = nil
                    if rates, let rateCurrency { cache.forexAttempts[rateCurrency] = nil }
                    return .cancelled
                }
                switch error as? FundPriceError {
                case .unauthorized: return .failed("EODHD rejected the key; check it in Settings")
                case .rateLimited: cache.requestCount = fundRequestsPerDay
                default: break
                }
                return .failed(describe(error, notFound: notFound))
            }

            if cache.stocks[isin] == nil {
                guard cache.requestCount < fundRequestsPerDay else { return full }
                guard send() else { return .cancelled }
                do {
                    let listing = try await source.lookupListing(isin: isin, currency: currency)
                    cache.stocks[isin] = FundPriceCache.StockEntry(symbol: listing.symbol, currency: currency)
                    save()
                } catch {
                    return failed(error, notFound: "EODHD doesn't list it in \(currency)")
                }
            }
            if var entry = cache.stocks[isin], entry.yearFetchedDay == nil {
                guard cache.requestCount < fundRequestsPerDay else { return full }
                guard send() else { return .cancelled }
                do {
                    entry.closes = try await source.closes(symbol: entry.symbol, since: since).filter { $0.day >= oldest }
                    entry.yearFetchedDay = today
                    cache.stocks[isin] = entry
                    save()
                } catch {
                    return failed(error, notFound: "EODHD has no prices for it")
                }
            }
            if let rateCurrency, needsRates() {
                if cache.forexAttempts[rateCurrency] == today {
                    return .notToday("the euro rates for \(rateCurrency) were already asked for today")
                }
                guard cache.requestCount < fundRequestsPerDay else { return full }
                guard send(rates: true) else { return .cancelled }
                do {
                    let rates = try await source.euroRates(currency: rateCurrency, since: since)
                    let days = Set(rates.map(\.day))
                    let merged = ((cache.forex[rateCurrency]?.rates ?? []).filter { !days.contains($0.day) } + rates)
                        .sorted { $0.day < $1.day }
                    // Closes are never fetched again, so the rates reach back to the one the oldest close
                    // in this currency is converted at, even past 400 days.
                    let firstClose = cache.stocks.values
                        .filter { FundPriceCache.rateCurrency(for: $0.currency) == rateCurrency }
                        .flatMap { $0.closes.map(\.day) }.min()
                    let keptFrom = firstClose.map { first in min(oldest, merged.last { $0.day <= first }?.day ?? first) } ?? oldest
                    cache.forex[rateCurrency] = FundPriceCache.ForexEntry(
                        rates: merged.filter { $0.day >= keptFrom }, fetchedDay: today)
                    save()
                } catch {
                    return failed(error, notFound: "EODHD has no euro rates for \(rateCurrency)", rates: true)
                }
            }
            if let saveFailure { return .failed("the prices couldn't be cached: \(saveFailure)") }
            return .fetched
        }

        // Takes a fetched series into the entry. The days after the newest accepted price are
        // accepted in order up to the first that jumps from the one before; the newest day then
        // goes through the pending check against the last accepted price, held when it jumps.
        // A series no newer than the cached or pending price is ignored, and days already
        // accepted aren't checked again. A jump is measured against a price of an earlier day,
        // so a NAV re-published for the cached day is checked against the day before it.
        private static func accept(_ series: [FundQuote], into entry: inout FundPriceCache.Entry) {
            guard let newest = series.last else { return }
            if let latest = [entry.priceDay, entry.pendingDay].compactMap({ $0 }).max(), newest.day < latest { return }
            var last = entry.priceDay.flatMap { day in entry.price.map { Funds.PricePoint(date: day, priceEur: $0) } }
            var previous = entry.previousPrice
            var accepted: [Funds.PricePoint] = []
            var held: [Funds.PricePoint] = []
            for quote in series.dropLast() where entry.priceDay.map({ quote.day > $0 }) ?? true {
                let point = Funds.PricePoint(date: quote.day, priceEur: quote.price)
                let reference = usable(last, on: point.date)
                if held.isEmpty, reference.map({ !isJump(point.priceEur, from: $0) }) ?? true {
                    previous = reference
                    last = point
                    accepted.append(point)
                } else {
                    held.append(point)
                }
            }
            var reference = newest.day == entry.priceDay ? entry.previousPrice : usable(last, on: newest.day)
            if let jumpedFrom = reference, isJump(newest.price, from: jumpedFrom) {
                // Two different days agreeing on the new level is a real move, not a bad print.
                guard let pending = entry.pendingPrice, let pendingDay = entry.pendingDay,
                      newest.day > pendingDay, !isJump(newest.price, from: pending) else {
                    take(accepted, previous: previous, into: &entry)
                    entry.pendingPrice = newest.price
                    entry.pendingDay = newest.day
                    return
                }
                // So are the days leading up to it that agree with each other.
                var leading = held
                if pendingDay > (last?.date ?? .distantPast), !held.contains(where: { $0.date == pendingDay }) {
                    leading.append(Funds.PricePoint(date: pendingDay, priceEur: pending))
                    leading.sort { $0.date < $1.date }
                }
                var confirmed: [Funds.PricePoint] = []
                for point in leading.reversed() {
                    guard !isJump(confirmed.first?.priceEur ?? newest.price, from: point.priceEur) else { break }
                    confirmed.insert(point, at: 0)
                }
                accepted += confirmed
                reference = confirmed.last?.priceEur ?? pending
            }
            take(accepted + [Funds.PricePoint(date: newest.day, priceEur: newest.price)], previous: reference, into: &entry)
            entry.pendingPrice = nil
            entry.pendingDay = nil
        }

        // The points become the entry's newest daily prices, the last of them its price.
        private static func take(_ points: [Funds.PricePoint], previous: Decimal?, into entry: inout FundPriceCache.Entry) {
            guard let top = points.last else { return }
            let days = Set(points.map(\.date))
            entry.history = entry.dailyPrices.filter { !days.contains($0.date) } + points
            entry.price = top.priceEur
            entry.priceDay = top.date
            entry.previousPrice = previous
        }

        // Days before the newest accepted price that the cache doesn't have yet, brought by a
        // request reaching back for an older gap, join the daily prices; the price itself stays.
        // A day that moves more than the limit from every day beside it is a misprint and is
        // left out.
        private static func backfill(_ series: [FundQuote], into entry: inout FundPriceCache.Entry) {
            guard let priceDay = entry.priceDay else { return }
            let known = entry.dailyPrices
            let knownDays = Set(known.map(\.date))
            let older = series.filter { $0.day < priceDay && !knownDays.contains($0.day) }
            guard !older.isEmpty else { return }
            let all = (known + older.map { Funds.PricePoint(date: $0.day, priceEur: $0.price) }).sorted { $0.date < $1.date }
            entry.history = all.indices.filter { i in
                guard !knownDays.contains(all[i].date) else { return true }
                let beside = [i - 1, i + 1].filter(all.indices.contains).map { all[$0].priceEur }
                return !beside.allSatisfy { isJump(all[i].priceEur, from: $0) }
            }.map { all[$0] }
        }

        // A price too old to value with says nothing about how far the market has moved since,
        // so it's no reference.
        private static func usable(_ point: Funds.PricePoint?, on day: Date) -> Decimal? {
            guard let point, businessDays(after: point.date, through: day) <= fundPriceMaxBusinessDays else { return nil }
            return point.priceEur
        }

        private static func isJump(_ price: Decimal, from reference: Decimal) -> Bool {
            reference > 0 && abs(price - reference) / reference > fundJumpLimit
        }

        // From two weeks back, the price source's own window, or from where the request reached
        // when that's earlier, but never more than fundHistoryDays.
        static func dailyPricesKept(since: Date?, today: Date) -> Date {
            let window = today.addingTimeInterval(-14 * 86_400)
            return max(min(since ?? window, window), today.addingTimeInterval(-Double(fundHistoryDays) * 86_400))
        }

        // A request cut short by a cancelled task isn't counted against the day's cap.
        private static func isCancellation(_ error: any Error) -> Bool {
            error is CancellationError || (error as? URLError)?.code == .cancelled
        }

        // Monday to Friday, UTC, after `day` up to and including `end`'s day.
        static func businessDays(after day: Date, through end: Date) -> Int {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "UTC")!
            let last = cal.startOfDay(for: end)
            var current = cal.startOfDay(for: day)
            var count = 0
            while current < last {
                current = cal.date(byAdding: .day, value: 1, to: current)!
                if isWeekday(current, in: cal) { count += 1 }
            }
            return count
        }

        // By number rather than isDateInWeekend, whose weekend follows the locale.
        private static func isWeekday(_ day: Date, in cal: Calendar) -> Bool {
            // Gregorian weekdays: 1 is Sunday, 7 Saturday.
            let weekday = cal.component(.weekday, from: day)
            return weekday != 1 && weekday != 7
        }

        // The nth Monday to Friday, UTC, before `day`'s day.
        private static func weekday(_ n: Int, before day: Date) -> Date {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "UTC")!
            var current = cal.startOfDay(for: day)
            var count = 0
            while count < n {
                current = cal.date(byAdding: .day, value: -1, to: current)!
                if isWeekday(current, in: cal) { count += 1 }
            }
            return current
        }

        // Monday to Friday, UTC, after `day` and before `end`'s day.
        private static func weekdays(after day: Date, before end: Date) -> [Date] {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "UTC")!
            let last = cal.startOfDay(for: end)
            var current = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: day))!
            var days: [Date] = []
            while current < last {
                if isWeekday(current, in: cal) { days.append(current) }
                current = cal.date(byAdding: .day, value: 1, to: current)!
            }
            return days
        }

        static func count(_ n: Int, _ noun: String) -> String {
            "\(n) \(noun)\(n == 1 ? "" : "s")"
        }

        // The keys can't be read until the phone is unlocked once after boot, which a background
        // run may hit: asking for the key again wouldn't help then.
        static func keyProblem(_ error: any Error, named key: String) -> String {
            switch error as? MarketKeyError {
            case .notFound: "add the \(key) in Settings"
            case .keychain(errSecInteractionNotAllowed): "the \(key) can't be read until the iPhone is unlocked after a restart"
            default: "the \(key) couldn't be read (\(error))"
            }
        }

        // Trading 212's and CoinGecko's errors in a few words, without the answer's body.
        static func requestProblem(_ error: any Error) -> String {
            if let scope = (error as? Trading212Error)?.missingScope { return missingScopeText(scope) }
            if let t212 = error as? Trading212Error, t212.status == 401 || t212.status == 403 {
                return "the API key was rejected; check it in Settings"
            }
            switch (error as? Trading212Error)?.status ?? (error as? CryptoPriceError)?.status {
            case .some(429): return "rate limited, try again later"
            case .some(let status): return "the server answered \(status)"
            case nil: return (error as? URLError)?.localizedDescription ?? "\(error)"
            }
        }

        // The client's errors without the request: its URL carries the key.
        private static func describe(_ error: Error, notFound: String) -> String {
            switch error as? FundPriceError {
            case .notFound: notFound
            case .unauthorized: "EODHD rejected the key"
            case .rateLimited: "EODHD's daily limit is reached"
            case .badResponse(let status, _): "EODHD answered \(status)"
            case .parse: "EODHD's answer couldn't be read"
            case nil: error.localizedDescription
            }
        }

        private static func isoDay(_ day: Date) -> String {
            day.formatted(.iso8601.year().month().day())
        }

        // No currency formatter in Core; the message only needs to be readable.
        static func plain(_ value: Decimal) -> String {
            var rounded = Decimal()
            var input = value
            NSDecimalRound(&rounded, &input, 2, .plain)
            return "\(rounded) EUR"
        }
    }
}
