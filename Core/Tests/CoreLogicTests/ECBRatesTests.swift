import XCTest
@testable import CoreIntegrations
@testable import CoreLogic

private struct FailingECB: ECBRateSource {
    let status: Int
    func referenceRates(_ span: ECBSpan) async throws -> String { throw ECBError(status: status) }
}

// The ECB's reference rates kept on the phone (D26). Invented rates only; 25 January 2030 is a Friday.
final class ECBRatesTests: XCTestCase {
    private typealias E = CoreLogic.ECBRates
    private typealias B = CoreLogic.BrokerEvents
    private let now = FakeTrading212.at("2030-01-25T18:00:00Z")

    private func d(_ s: String) -> Decimal { Decimal(string: s)! }
    private func usd(_ day: String) -> B.CurrencyDay { B.CurrencyDay(day: day, currency: "USD") }

    private func rates(_ xml: String, fetchedAt: Date? = nil) throws -> E {
        try XCTUnwrap(E(parsed: FX.parseEcbXml(xml), keeping: ["USD"], fetchedAt: fetchedAt ?? now))
    }

    // MARK: - Lookup

    // The rate the Mac's import would pick for each day, the weekend taking Friday's.
    func test_aDayTakesTheLastPublicationOnOrBeforeIt_asTheMacsImportDoes() throws {
        let xml = FakeECB.usd(["2030-01-24": "1.0830", "2030-01-25": "1.0856", "2030-01-28": "1.0870"])
        let kept = try rates(xml)
        for day in ["2030-01-24", "2030-01-25", "2030-01-26", "2030-01-27", "2030-01-28"] {
            XCTAssertEqual(kept.lookup(usd(day)), .rate(B.dayRates(for: [usd(day)], from: FX.parseEcbXml(xml))[0]), day)
        }
        XCTAssertEqual(kept.lookup(usd("2030-01-27")),
                       .rate(.init(day: "2030-01-27", currency: "USD", rate: d("1.0856"), published: "2030-01-25")))
    }

    // Until the ECB has published on or after a day, a later file could still hold that day's rate: the
    // weekend waits for Monday's publication, which settles that Friday's is its rate.
    func test_aDayTheECBHasntPublishedOnOrAfterYet_waits() throws {
        let kept = try rates(FakeECB.usd(["2030-01-24": "1.0830", "2030-01-25": "1.0856"]))
        XCTAssertEqual(kept.lookup(usd("2030-01-25")),
                       .rate(.init(day: "2030-01-25", currency: "USD", rate: d("1.0856"), published: "2030-01-25")))
        XCTAssertEqual(kept.lookup(usd("2030-01-26")), .notYet)
        XCTAssertEqual(kept.lookup(usd("2030-01-28")), .notYet)
        // The Mac's import picks none for those days from the same file.
        let parsed = FX.parseEcbXml(FakeECB.usd(["2030-01-24": "1.0830", "2030-01-25": "1.0856"]))
        XCTAssertEqual(B.dayRates(for: [usd("2030-01-26"), usd("2030-01-28")], from: parsed), [])
    }

    // The ECB never goes a week without publishing: an older rate isn't the day's.
    func test_aDayWithNoRateInTheWeekUpToIt_hasNone() throws {
        let gap = try rates(FakeECB.xml(["2030-01-10": ["USD": "1.0700", "ZZD": "2.0000"], "2030-01-25": ["ZZD": "2.1000"]]))
        XCTAssertEqual(gap.lookup(usd("2030-01-17")),
                       .rate(.init(day: "2030-01-17", currency: "USD", rate: d("1.0700"), published: "2030-01-10")))
        XCTAssertEqual(gap.lookup(usd("2030-01-18")), .tooOld)

        let late = try rates(FakeECB.xml(["2030-01-02": ["ZZD": "2.0000"], "2030-01-22": ["USD": "1.0800", "ZZD": "2.0000"]]))
        XCTAssertEqual(late.lookup(usd("2030-01-15")), .tooOld, "the file reaches a week before and has no USD rate there")
    }

    func test_aDayBeforeTheFileReaches_isNotCovered_andACurrencyTheECBDoesntPublish_isUnpublished() throws {
        let kept = try rates(FakeECB.usd(["2030-01-21": "1.0800", "2030-01-25": "1.0856"]))
        XCTAssertEqual(kept.lookup(usd("2030-01-20")), .notCovered, "a rate before the 21st could be the 20th's")
        XCTAssertEqual(kept.lookup(usd("2030-01-10")), .notCovered)
        XCTAssertEqual(kept.lookup(.init(day: "2030-01-25", currency: "ZZQ")), .unpublished)
        XCTAssertEqual(kept.lookup(.init(day: "2030-01-25", currency: "ZZD")), .notCovered, "published, but not kept")
        XCTAssertEqual(kept.rates.keys.sorted(), ["USD"])
        XCTAssertEqual(kept.published, ["USD", "ZZD"])
    }

    // Kept in the Trading 212 cache file with each rate as written, so no decoder reads it through a binary float.
    func test_ratesSurviveTheCacheFileExactly() throws {
        var cache = CoreLogic.Trading212Cache()
        cache.ecbRates = try rates(FakeECB.usd(["2030-01-24": "1.0830", "2030-01-25": "1.0856"]))
        let data = try JSONEncoder().encode(cache)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(#""rate":"1.0856""#))
        XCTAssertEqual(try JSONDecoder().decode(CoreLogic.Trading212Cache.self, from: data), cache)
    }

    // MARK: - Fetching

    func test_keptRatesThatValueEveryDay_arentFetchedAgain() async throws {
        let ecb = FakeECB()
        let kept = try rates(FakeECB.usd(["2030-01-24": "1.0830", "2030-01-25": "1.0856"]),
                             fetchedAt: now.addingTimeInterval(-3 * 86_400))
        let got = await E.ensure([usd("2030-01-24")], kept: kept, source: ecb, now: now)
        XCTAssertEqual(got.rates, kept)
        XCTAssertNil(got.problem)
        let asked = await ecb.asked
        XCTAssertEqual(asked, [])
    }

    func test_withoutRates_theLast90DaysAreFetched_keepingTheCurrenciesNeeded() async throws {
        let ecb = FakeECB(ninetyDays: FakeECB.usd(["2030-01-24": "1.0830", "2030-01-25": "1.0856"]))
        let got = await E.ensure([usd("2030-01-25")], kept: nil, source: ecb, now: now)
        let fetched = try XCTUnwrap(got.rates)
        XCTAssertNil(got.problem)
        XCTAssertEqual(fetched.fetchedAt, now)
        XCTAssertEqual(fetched.rates.keys.sorted(), ["USD"])
        XCTAssertEqual(fetched.lookup(usd("2030-01-25")),
                       .rate(.init(day: "2030-01-25", currency: "USD", rate: d("1.0856"), published: "2030-01-25")))
        let asked = await ecb.asked
        XCTAssertEqual(asked, [.ninetyDays])
    }

    // A day the ECB hasn't published yet is asked about again, but not more than once an hour.
    func test_aDayNotPublishedYet_isAskedAboutAgainAtMostOnceAnHour() async throws {
        let ecb = FakeECB(ninetyDays: FakeECB.usd(["2030-01-24": "1.0830", "2030-01-25": "1.0856"]))
        let recent = try rates(FakeECB.usd(["2030-01-24": "1.0830"]), fetchedAt: now.addingTimeInterval(-59 * 60))
        let waiting = await E.ensure([usd("2030-01-25")], kept: recent, source: ecb, now: now)
        XCTAssertEqual(waiting.rates, recent)
        var asked = await ecb.asked
        XCTAssertEqual(asked, [])

        let older = try rates(FakeECB.usd(["2030-01-24": "1.0830"]), fetchedAt: now.addingTimeInterval(-60 * 60))
        let fetched = await E.ensure([usd("2030-01-25")], kept: older, source: ecb, now: now)
        XCTAssertEqual(fetched.rates?.lookup(usd("2030-01-25")),
                       .rate(.init(day: "2030-01-25", currency: "USD", rate: d("1.0856"), published: "2030-01-25")))
        asked = await ecb.asked
        XCTAssertEqual(asked, [.ninetyDays])
    }

    // An item older than the 90 days needs the whole history, kept from a week before the oldest day needed.
    func test_whenThe90DaysDontReachBackFarEnough_theWholeHistoryIsFetched() async throws {
        let ecb = FakeECB(
            ninetyDays: FakeECB.usd(["2030-01-21": "1.0800", "2030-01-25": "1.0856"]),
            all: FakeECB.usd(["2029-11-01": "1.0500", "2030-01-02": "1.0600", "2030-01-04": "1.0650", "2030-01-10": "1.0700",
                              "2030-01-21": "1.0800", "2030-01-25": "1.0856"]))
        let got = await E.ensure([usd("2030-01-11"), usd("2030-01-25")], kept: nil, source: ecb, now: now)
        let fetched = try XCTUnwrap(got.rates)
        XCTAssertEqual(fetched.lookup(usd("2030-01-11")),
                       .rate(.init(day: "2030-01-11", currency: "USD", rate: d("1.0700"), published: "2030-01-10")))
        XCTAssertEqual(fetched.from, FX.isoDayToDate("2030-01-04"), "a week before the 11th")
        XCTAssertEqual(fetched.rates["USD"]?.map(\.rate), [d("1.0650"), d("1.0700"), d("1.0800"), d("1.0856")])
        let asked = await ecb.asked
        XCTAssertEqual(asked, [.ninetyDays, .all])
    }

    // The ECB publishes around 16:00 CET on weekdays: from 16:00 UTC that day counts, before it and at weekends the
    // weekday before.
    func test_theLatestDayTheECBCanHavePublished() {
        func latest(_ at: String) -> Date { E.latestPublicationDay(at: FakeTrading212.at(at)) }
        XCTAssertEqual(latest("2030-01-26T12:00:00Z"), FX.isoDayToDate("2030-01-25"), "Saturday: Friday's")
        XCTAssertEqual(latest("2030-01-28T10:00:00Z"), FX.isoDayToDate("2030-01-25"), "Monday morning: still Friday's")
        XCTAssertEqual(latest("2030-01-28T15:59:59Z"), FX.isoDayToDate("2030-01-25"))
        XCTAssertEqual(latest("2030-01-28T16:00:00Z"), FX.isoDayToDate("2030-01-28"))
        XCTAssertEqual(latest("2030-01-29T09:00:00Z"), FX.isoDayToDate("2030-01-28"))
    }

    // No fetch while nothing new can have been published: a weekend, or a weekday before its publication time.
    func test_aDayNotPublishedYet_isntAskedAboutWhileNothingNewCanBeOut() async throws {
        let ecb = FakeECB(ninetyDays: FakeECB.usd(["2030-01-25": "1.0856", "2030-01-28": "1.0870"]))
        let friday = try rates(FakeECB.usd(["2030-01-25": "1.0856"]), fetchedAt: FakeTrading212.at("2030-01-25T17:00:00Z"))
        for at in ["2030-01-26T20:00:00Z", "2030-01-27T20:00:00Z", "2030-01-28T10:00:00Z"] {
            let got = await E.ensure([usd("2030-01-26")], kept: friday, source: ecb, now: FakeTrading212.at(at))
            XCTAssertEqual(got.rates, friday, at)
        }
        var asked = await ecb.asked
        XCTAssertEqual(asked, [])
        let monday = await E.ensure([usd("2030-01-26")], kept: friday, source: ecb, now: FakeTrading212.at("2030-01-28T16:30:00Z"))
        XCTAssertEqual(monday.rates?.lookup(usd("2030-01-26")),
                       .rate(.init(day: "2030-01-26", currency: "USD", rate: d("1.0856"), published: "2030-01-25")))
        asked = await ecb.asked
        XCTAssertEqual(asked, [.ninetyDays])
    }

    // A fetch adds to the kept rates rather than replacing them, so a later 90 days don't drop the older days the
    // whole history brought (and fetch it again); the kept rates reach back to a week before the oldest day needed, and
    // always over the last 97 days.
    func test_aLaterFetchKeepsTheOlderDaysStillNeeded() async throws {
        let ecb = FakeECB(
            ninetyDays: FakeECB.usd(["2030-01-21": "1.0800", "2030-01-25": "1.0856"]),
            all: FakeECB.usd(["2029-11-01": "1.0500", "2030-01-04": "1.0650", "2030-01-10": "1.0700", "2030-01-21": "1.0800",
                              "2030-01-25": "1.0856"]))
        let first = await E.ensure([usd("2030-01-11"), usd("2030-01-28")], kept: nil, source: ecb, now: now)
        await ecb.set(ninetyDays: FakeECB.usd(["2030-01-21": "1.0800", "2030-01-25": "1.0856", "2030-01-28": "1.0870"]))
        let monday = FakeTrading212.at("2030-01-28T17:00:00Z")
        let second = await E.ensure([usd("2030-01-28")], kept: first.rates, source: ecb, now: monday)
        let merged = try XCTUnwrap(second.rates)
        XCTAssertEqual(merged.newest, FX.isoDayToDate("2030-01-28"))
        XCTAssertEqual(merged.from, FX.isoDayToDate("2030-01-04"), "the 97 days reach back past the 4th")
        let third = await E.ensure([usd("2030-01-11")], kept: merged, source: ecb, now: monday)
        XCTAssertEqual(third.rates, merged)
        let asked = await ecb.asked
        XCTAssertEqual(asked, [.ninetyDays, .all, .ninetyDays], "the whole history isn't fetched again")
    }

    // A fetch that doesn't meet the kept rates (a day between them could be missing) stands alone.
    func test_aFetchThatDoesntMeetTheKeptRates_replacesThem() throws {
        let old = try rates(FakeECB.usd(["2029-09-03": "1.0400", "2029-09-04": "1.0410"]))
        let fetched = try rates(FakeECB.usd(["2030-01-21": "1.0800", "2030-01-25": "1.0856"]))
        XCTAssertEqual(E.merged(old, fetched, keepFrom: FX.isoDayToDate("2029-01-01")!), fetched)
        let touching = try rates(FakeECB.usd(["2030-01-18": "1.0790", "2030-01-20": "1.0795"]))
        XCTAssertEqual(E.merged(touching, fetched, keepFrom: FX.isoDayToDate("2029-01-01")!).rates["USD"]?.count, 4,
                       "the 20th meets the 21st: no day between them")
    }

    // A wallet's cash takes the latest rate: a kept one from before the reading's day is replaced once a newer one can
    // be out, at most once an hour, and not at all when the day before's is the newest there can be.
    func test_aWalletsLatestRate_isFetchedAgainOnceANewerOneCanBeOut() async throws {
        let ecb = FakeECB(ninetyDays: FakeECB.usd(["2030-01-24": "1.0830", "2030-01-25": "1.0856"]))
        let thursday = try rates(FakeECB.usd(["2030-01-24": "1.0830"]), fetchedAt: FakeTrading212.at("2030-01-25T09:00:00Z"))
        let morning = FakeTrading212.at("2030-01-25T11:00:00Z")
        let early = await E.ensureLatest(["USD"], on: morning, kept: thursday, source: ecb, now: morning)
        XCTAssertEqual(early.rates, thursday, "Friday's rate isn't out before 16:00 UTC")
        let evening = FakeTrading212.at("2030-01-25T17:00:00Z")
        let late = await E.ensureLatest(["USD"], on: evening, kept: thursday, source: ecb, now: evening)
        XCTAssertEqual(late.rates?.newest, FX.isoDayToDate("2030-01-25"))
        let askedRecently = try rates(FakeECB.usd(["2030-01-24": "1.0830"]), fetchedAt: evening.addingTimeInterval(-600))
        let soon = await E.ensureLatest(["USD"], on: evening, kept: askedRecently, source: ecb, now: evening)
        XCTAssertEqual(soon.rates?.newest, FX.isoDayToDate("2030-01-24"), "asked less than an hour ago")
        let asked = await ecb.asked
        XCTAssertEqual(asked, [.ninetyDays])
    }

    func test_aFailedFetch_keepsTheKeptRates_andSaysWhy() async throws {
        let kept = try rates(FakeECB.usd(["2030-01-24": "1.0830"]), fetchedAt: now.addingTimeInterval(-2 * 3600))
        let offline = await E.ensure([usd("2030-01-25")], kept: kept, source: FakeECB(), now: now)
        XCTAssertEqual(offline.rates, kept)
        XCTAssertNotNil(offline.problem)

        let empty = await E.ensure([usd("2030-01-25")], kept: nil, source: FakeECB(ninetyDays: "<html>maintenance</html>"), now: now)
        XCTAssertNil(empty.rates)
        XCTAssertEqual(empty.problem, "its answer held no rates")
        let refused = await E.ensure([usd("2030-01-25")], kept: nil, source: FailingECB(status: 503), now: now)
        XCTAssertEqual(refused.problem, "the ECB answered 503")
    }
}
