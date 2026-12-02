import XCTest
@testable import CoreLogic

final class ReloadGateTests: XCTestCase {
    private typealias Gate = CoreLogic.ReloadGate

    private let t0 = ContinuousClock.now
    private func at(_ ms: Int) -> ContinuousClock.Instant { t0 + .milliseconds(ms) }

    // Shown with the app active since t0, its own load on appear done.
    private func shown() -> Gate {
        var gate = Gate()
        _ = gate.appeared(active: true, at: at(0))
        return gate
    }

    func testASaveOnAShownScreenReloadsItAtOnce() {
        var gate = shown()
        XCTAssertTrue(gate.storeChanged(at: at(2_000)))
        XCTAssertNil(gate.deadline)
    }

    func testABurstOfSavesReloadsOnceMoreWhenItGoesQuiet() {
        var gate = shown()
        XCTAssertTrue(gate.storeChanged(at: at(2_000)), "the first save of the burst")
        XCTAssertFalse(gate.storeChanged(at: at(2_050)))
        XCTAssertFalse(gate.storeChanged(at: at(2_100)))
        XCTAssertFalse(gate.storeChanged(at: at(2_200)))
        XCTAssertEqual(gate.deadline, at(2_200) + Gate.quiet, "each save moves the deadline on")

        XCTAssertTrue(gate.deadlinePassed(at: at(2_200) + Gate.quiet))
        XCTAssertNil(gate.deadline)
        XCTAssertFalse(gate.deadlinePassed(at: at(3_000)), "one reload for the rest of the burst")
    }

    // The timer was armed for the first deadline; a later save moved it on.
    func testWakingBeforeAMovedDeadlineWaitsForIt() {
        var gate = shown()
        _ = gate.storeChanged(at: at(2_000))
        _ = gate.storeChanged(at: at(2_100))
        _ = gate.storeChanged(at: at(2_250))

        XCTAssertFalse(gate.deadlinePassed(at: at(2_100) + Gate.quiet))
        XCTAssertEqual(gate.deadline, at(2_250) + Gate.quiet)
        XCTAssertTrue(gate.deadlinePassed(at: at(2_250) + Gate.quiet))
    }

    func testSavesSpacedWiderThanTheQuietPeriodEachReload() {
        var gate = shown()
        XCTAssertTrue(gate.storeChanged(at: at(2_000)))
        XCTAssertTrue(gate.storeChanged(at: at(2_000) + Gate.quiet))
        XCTAssertNil(gate.deadline)
    }

    // A large CloudKit fetch applied in batches: the screen still moves on about once a second.
    func testAStreamOfSavesStillReloadsAboutOnceASecond() {
        var gate = shown()
        XCTAssertTrue(gate.storeChanged(at: at(2_000)))
        for ms in stride(from: 2_100, to: 3_000, by: 100) {
            XCTAssertFalse(gate.storeChanged(at: at(ms)), "at \(ms)")
        }
        XCTAssertEqual(gate.deadline, at(2_000) + Gate.maxWait, "never later than the longest wait")
        XCTAssertTrue(gate.storeChanged(at: at(3_000)), "a save once the longest wait is up reloads")
        XCTAssertNil(gate.deadline)
        XCTAssertFalse(gate.storeChanged(at: at(3_100)))
    }

    func testTheTimerReloadsAtTheLongestWaitWhileSavesKeepComing() {
        var gate = shown()
        _ = gate.storeChanged(at: at(2_000))
        for ms in stride(from: 2_100, through: 2_900, by: 100) {
            _ = gate.storeChanged(at: at(ms))
        }
        XCTAssertFalse(gate.deadlinePassed(at: at(2_999)))
        XCTAssertTrue(gate.deadlinePassed(at: at(3_000)))
    }

    // SwiftUI can call onAppear again without onDisappear, and then without the screen's load.
    func testAppearingAgainWithoutDisappearingKeepsAPendingReload() {
        var gate = shown()
        _ = gate.storeChanged(at: at(2_000))
        _ = gate.storeChanged(at: at(2_100))
        XCTAssertFalse(gate.appeared(active: true, at: at(2_200)))
        XCTAssertEqual(gate.deadline, at(2_100) + Gate.quiet)
        XCTAssertTrue(gate.deadlinePassed(at: at(2_100) + Gate.quiet))
    }

    func testAppearingAgainWithoutDisappearingKeepsAnOwedReload() {
        var gate = shown()
        _ = gate.phaseChanged(active: false, at: at(1_000))
        _ = gate.storeChanged(at: at(2_000))
        XCTAssertFalse(gate.appeared(active: false, at: at(3_000)))
        XCTAssertTrue(gate.phaseChanged(active: true, at: at(4_000)))
    }

    // The screen's load on appear has just read the store.
    func testASaveRightAfterAppearingWaitsRatherThanLoadingTwice() {
        var gate = shown()
        XCTAssertFalse(gate.storeChanged(at: at(100)))
        XCTAssertEqual(gate.deadline, at(100) + Gate.quiet)
    }

    // The background bank sync: dozens of saves, none of them recomputing the screen.
    func testSavesWhileTheAppIsInTheBackgroundReloadOnceOnReturn() {
        var gate = shown()
        XCTAssertFalse(gate.phaseChanged(active: false, at: at(1_000)))
        for i in 0..<40 {
            XCTAssertFalse(gate.storeChanged(at: at(2_000 + i * 50)))
        }
        XCTAssertNil(gate.deadline)

        XCTAssertTrue(gate.phaseChanged(active: true, at: at(60_000)))
        XCTAssertNil(gate.deadline)
        XCTAssertFalse(gate.phaseChanged(active: false, at: at(61_000)))
        XCTAssertFalse(gate.phaseChanged(active: true, at: at(62_000)), "nothing changed since")
    }

    func testReturningToActiveWithNothingChangedDoesNotReload() {
        var gate = shown()
        XCTAssertFalse(gate.phaseChanged(active: false, at: at(1_000)))
        XCTAssertFalse(gate.phaseChanged(active: true, at: at(5_000)))
    }

    func testAReloadPendingWhenTheAppGoesInactiveRunsOnReturn() {
        var gate = shown()
        _ = gate.storeChanged(at: at(2_000))
        _ = gate.storeChanged(at: at(2_100))
        XCTAssertNotNil(gate.deadline)

        XCTAssertFalse(gate.phaseChanged(active: false, at: at(2_200)))
        XCTAssertNil(gate.deadline, "no timer runs while the app isn't active")
        XCTAssertFalse(gate.deadlinePassed(at: at(3_000)))

        XCTAssertTrue(gate.phaseChanged(active: true, at: at(9_000)))
    }

    // Another tab, or a screen pushed over it. It loads itself when it appears again.
    func testAHiddenScreenLeavesSavesToItsLoadOnAppear() {
        var gate = shown()
        gate.disappeared()
        for i in 0..<10 {
            XCTAssertFalse(gate.storeChanged(at: at(2_000 + i * 500)))
        }
        XCTAssertNil(gate.deadline)

        XCTAssertFalse(gate.appeared(active: true, at: at(10_000)))
        XCTAssertNil(gate.deadline)
        XCTAssertFalse(gate.phaseChanged(active: false, at: at(11_000)))
        XCTAssertFalse(gate.phaseChanged(active: true, at: at(12_000)), "its load on appear read every save")
    }

    func testDisappearingDropsAPendingReload() {
        var gate = shown()
        _ = gate.storeChanged(at: at(2_000))
        _ = gate.storeChanged(at: at(2_100))
        gate.disappeared()

        XCTAssertNil(gate.deadline)
        XCTAssertFalse(gate.deadlinePassed(at: at(3_000)))
    }

    func testASaveOwedWhileInactiveIsDroppedWhenTheScreenGoesAway() {
        var gate = shown()
        _ = gate.phaseChanged(active: false, at: at(1_000))
        _ = gate.storeChanged(at: at(2_000))
        gate.disappeared()
        XCTAssertFalse(gate.appeared(active: false, at: at(3_000)))

        XCTAssertFalse(gate.phaseChanged(active: true, at: at(4_000)))
    }

    // A launch in the background that still builds the screens.
    func testAScreenShownWhileTheAppIsInTheBackgroundWaitsUntilItIsActive() {
        var gate = Gate()
        XCTAssertFalse(gate.appeared(active: false, at: at(0)))
        XCTAssertFalse(gate.storeChanged(at: at(2_000)))
        XCTAssertFalse(gate.storeChanged(at: at(2_100)))
        XCTAssertNil(gate.deadline)

        XCTAssertTrue(gate.phaseChanged(active: true, at: at(30_000)))
    }

    func testANewScreenIgnoresSavesUntilItAppears() {
        var gate = Gate()
        XCTAssertFalse(gate.storeChanged(at: at(1_000)))
        XCTAssertFalse(gate.phaseChanged(active: true, at: at(2_000)))
        XCTAssertNil(gate.deadline)
    }
}
