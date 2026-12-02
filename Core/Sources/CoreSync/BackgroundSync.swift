import Foundation

#if os(iOS) || os(visionOS)
import BackgroundTasks
import SwiftData
import CoreLogic

public enum BackgroundSync {
    public static let taskIdentifier = "com.uliseis.odysseyfinance.refresh"
    // An app refresh task: about 30 seconds, but iOS runs those far more often than processing
    // tasks, which mostly wait for the phone to be charging. Investments only.
    public static let investmentsTaskIdentifier = "com.uliseis.odysseyfinance.investments"

    // App-level work that should follow a background bank sync (automations). CoreSync
    // can't see the App target, so the App installs it at launch.
    @MainActor public static var afterSync: (@MainActor (ModelContainer) async -> Void)?

    @MainActor
    public static func register(engine: CloudKitSyncEngine) {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: taskIdentifier,
            using: nil
        ) { @Sendable task in
            // Runs on BGTaskScheduler's queue; a closure inheriting register's MainActor
            // isolation trapped there on every launch. handle hops to the main actor itself.
            handle(task: task, engine: engine)
        }
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: investmentsTaskIdentifier,
            using: nil
        ) { @Sendable task in
            handleInvestments(task: task, engine: engine)
        }
    }

    // Every cold launch books both tasks, so a run already booked is kept rather than pushed
    // later; a handler's own request is no longer pending, so it books the next.
    private static func isBooked(_ identifier: String) async -> Bool {
        await BGTaskScheduler.shared.pendingTaskRequests().contains { $0.identifier == identifier }
    }

    public static func schedule(earliestBeginIn seconds: TimeInterval = 3_600) async {
        guard await !isBooked(taskIdentifier) else { return }
        let request = BGProcessingTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: seconds)
        request.requiresNetworkConnectivity = true
        try? BGTaskScheduler.shared.submit(request)
    }

    public static func scheduleInvestments() async {
        let booked = await isBooked(investmentsTaskIdentifier)
        guard let begin = CoreLogic.InvestmentRefresh.backgroundRunToBook(after: .now, alreadyBooked: booked)
        else { return }
        let request = BGAppRefreshTaskRequest(identifier: investmentsTaskIdentifier)
        request.earliestBeginDate = begin
        try? BGTaskScheduler.shared.submit(request)
    }

    // BGTask is non-Sendable but its methods are safe to call across threads; carry it
    // over the actor hop explicitly. setTaskCompleted is reported from a single MainActor
    // site (exactly once); expirationHandler captures only the Sendable work handle.
    private struct TaskBox: @unchecked Sendable { let task: BGTask }

    // A background launch may never show the scene whose task starts sync, and saves made
    // before the engine starts are never queued for CloudKit. Each handler starts it first
    // (the App only registers these when CloudKit is available, so start can't trap).
    // Once iOS ends a task it wants setTaskCompleted at once or it kills the app, so the steps
    // that don't stop on cancellation are skipped: the automations and the bridge snapshot run
    // after the next sync, and the engine keeps the pending changes for its next send.
    private static func handle(task: BGTask, engine: CloudKitSyncEngine) {
        let box = TaskBox(task: task)
        let cutOff = CoreLogic.CutOff()
        let work = CoreLogic.CutOff.$reason.withValue(cutOff) { Task { @MainActor in
            // First, so a run iOS kills or ends still has the next one booked.
            await schedule()
            try? engine.start()
            await syncEnableBanking(engine.modelContainer)
            // Before the push below, so it carries the valuations too.
            await refreshInvestments(engine.modelContainer)
            if !Task.isCancelled { await afterSync?(engine.modelContainer) }
            if !Task.isCancelled { await engine.fetchOnLaunch() }
            if !Task.isCancelled { await engine.sendPendingChanges() }
            box.task.setTaskCompleted(success: !Task.isCancelled)
        } }
        task.expirationHandler = {
            cutOff.note("iOS ended the background refresh task")
            work.cancel()
        }
    }

    private static func handleInvestments(task: BGTask, engine: CloudKitSyncEngine) {
        let box = TaskBox(task: task)
        let work = Task { @MainActor in
            // First, so a run that expires still has the next one booked.
            await scheduleInvestments()
            try? engine.start()
            await refreshInvestments(engine.modelContainer)
            if !Task.isCancelled { await engine.sendPendingChanges() }
            box.task.setTaskCompleted(success: !Task.isCancelled)
        }
        task.expirationHandler = { work.cancel() }
    }

    // The refresh runs as a task of its own that outlives its callers, so an expiring
    // background task stops it explicitly; otherwise setTaskCompleted would wait for it.
    @MainActor
    private static func refreshInvestments(_ container: ModelContainer) async {
        guard !Task.isCancelled else { return }
        await withTaskCancellationHandler {
            _ = await CoreLogic.InvestmentRefresh.run(in: container.mainContext)
        } onCancel: {
            Task { @MainActor in CoreLogic.InvestmentRefresh.cancel() }
        }
    }

    // Pull bank transactions before the CloudKit push so new ones ride out the same run.
    // Writes to mainContext → SaveObserver enqueues the inserts for push. Dedupe is on
    // (accountId, externalId) in EBSync, so replays insert nothing. Skips banks synced in the
    // last 6 hours, and quietly when the key is absent or unreadable (not yet unlocked since
    // boot): the next run that can read it syncs.
    @MainActor
    private static func syncEnableBanking(_ container: ModelContainer) async {
        _ = await CoreLogic.BankSync.runIfDue(
            in: container.mainContext, every: CoreLogic.BankSyncThrottle.backgroundInterval)
    }
}

#else

public enum BackgroundSync {
    public static let taskIdentifier = "com.uliseis.odysseyfinance.refresh"
    public static let investmentsTaskIdentifier = "com.uliseis.odysseyfinance.investments"

    @MainActor
    public static func register(engine: CloudKitSyncEngine) {}

    public static func schedule(earliestBeginIn seconds: TimeInterval = 3_600) async {}

    public static func scheduleInvestments() async {}
}

#endif
