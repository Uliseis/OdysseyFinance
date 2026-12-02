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
    @State private var gate = CoreLogic.ReloadGate()
    @State private var timer: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            // didSave is posted on the saving context's thread.
            .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave)
                .receive(on: DispatchQueue.main)) { _ in
                run(gate.storeChanged(at: .now))
            }
            .onAppear {
                gate.appeared(active: scenePhase == .active, at: .now)
                armTimer()
            }
            .onDisappear {
                gate.disappeared()
                armTimer()
            }
            .onChange(of: scenePhase) { _, phase in
                run(gate.phaseChanged(active: phase == .active, at: .now))
            }
    }

    private func run(_ reloadNow: Bool) {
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
        timer = Task {
            while let deadline = gate.deadline {
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard !Task.isCancelled else { return }
                if gate.deadlinePassed(at: .now) { action() }
            }
            timer = nil
        }
    }
}
