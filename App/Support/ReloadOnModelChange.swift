import SwiftUI
import SwiftData
import Combine
import CoreLogic

extension View {
    // Views that aggregate via a manual reload() (not @Query) don't refresh when the store
    // changes. Re-run their reload after persisted saves — local edits and sync-applied pulls
    // alike — but only while the view is shown and the app active, a burst coalesced
    // (CoreLogic.ReloadGate). Pair it with a load on appear (`.task { reload() }`) on the same
    // view: that load is what catches up a view that was hidden when the store changed.
    func reloadOnModelChange(_ action: @escaping @MainActor () -> Void) -> some View {
        modifier(ReloadOnModelChange(action: action))
    }
}

private struct ReloadOnModelChange: ViewModifier {
    let action: @MainActor () -> Void
    @Environment(\.scenePhase) private var scenePhase
    // A class nothing observes: a save updates it without redrawing the view.
    @State private var reloader = Reloader()

    func body(content: Content) -> some View {
        content
            .onReceive(Reloader.saves) { _ in reloader.storeChanged(action) }
            .onAppear { reloader.appeared(active: scenePhase == .active, action) }
            .onDisappear { reloader.disappeared() }
            .onChange(of: scenePhase) { _, phase in reloader.phaseChanged(active: phase == .active, action) }
    }
}

@MainActor
private final class Reloader {
    // One publisher for every view and redraw, so onReceive never resubscribes and drops a save
    // already queued on main. didSave is posted on the saving context's thread.
    static let saves = NotificationCenter.default.publisher(for: ModelContext.didSave)
        .receive(on: DispatchQueue.main)

    private var gate = CoreLogic.ReloadGate()
    private var timer: Task<Void, Never>?
    // The latest closure the view handed over, for the timer.
    private var action: @MainActor () -> Void = {}

    func storeChanged(_ action: @escaping @MainActor () -> Void) {
        run(gate.storeChanged(at: .now), action)
    }

    func appeared(active: Bool, _ action: @escaping @MainActor () -> Void) {
        run(gate.appeared(active: active, at: .now), action)
    }

    func phaseChanged(active: Bool, _ action: @escaping @MainActor () -> Void) {
        run(gate.phaseChanged(active: active, at: .now), action)
    }

    func disappeared() {
        gate.disappeared()
        armTimer()
    }

    private func run(_ reloadNow: Bool, _ action: @escaping @MainActor () -> Void) {
        self.action = action
        if reloadNow { action() }
        armTimer()
    }

    // One timer while the gate has a deadline. A burst moves the deadline on, and the timer
    // sleeps again instead of being replaced on every save.
    private func armTimer() {
        guard gate.deadline != nil else {
            timer?.cancel()
            timer = nil
            return
        }
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while let deadline = self?.gate.deadline {
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard !Task.isCancelled, let self else { return }
                if gate.deadlinePassed(at: .now) { action() }
            }
            self?.timer = nil
        }
    }
}
