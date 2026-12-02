import Foundation

extension CoreLogic {
    // When a screen that recomputes from the store reloads after a save: only while it's shown
    // and the app is active. A background bank sync saves dozens of times, and recomputing every
    // screen still alive in a tab on each save ran the app out of its background CPU allowance.
    // A save owed while the app wasn't active reloads once when it is again. A burst reloads at
    // its first save and once more when it goes quiet, or at least once a second while it lasts.
    // A hidden screen ignores saves: it loads itself whenever it appears, and that load counts as
    // its latest reload.
    public struct ReloadGate: Sendable {
        public typealias Instant = ContinuousClock.Instant

        // Takes in one operation's back-to-back saves, and short enough that the reload after
        // them still reads as part of the edit that caused them.
        public static let quiet: Duration = .milliseconds(300)
        // A stream of saves closer together than that (a large CloudKit fetch applied in batches)
        // still moves the screen on.
        public static let maxWait: Duration = .seconds(1)

        // When the rest of a burst reloads; the caller wakes then and asks.
        public private(set) var deadline: Instant?
        private var visible = false
        private var active = false
        private var owed = false
        private var lastReload: Instant?

        public init() {}

        // Each of these answers whether to reload now.

        // SwiftUI can call onAppear again without onDisappear, and then the screen's load may not
        // run, so a reload pending or owed is kept: run twice is harmless, lost isn't.
        public mutating func appeared(active: Bool, at now: Instant) -> Bool {
            visible = true
            lastReload = now
            return phaseChanged(active: active, at: now)
        }

        public mutating func disappeared() {
            visible = false
            owed = false
            deadline = nil
        }

        public mutating func phaseChanged(active: Bool, at now: Instant) -> Bool {
            self.active = active
            guard active else {
                if deadline != nil { owed = true }
                deadline = nil
                return false
            }
            return visible && owed ? reload(at: now) : false
        }

        public mutating func storeChanged(at now: Instant) -> Bool {
            guard visible else { return false }
            guard active else {
                owed = true
                return false
            }
            guard let lastReload, now - lastReload < (deadline == nil ? Self.quiet : Self.maxWait) else {
                return reload(at: now)
            }
            deadline = min(now + Self.quiet, lastReload + Self.maxWait)
            return false
        }

        public mutating func deadlinePassed(at now: Instant) -> Bool {
            guard let deadline, now >= deadline else { return false }
            return reload(at: now)
        }

        private mutating func reload(at now: Instant) -> Bool {
            owed = false
            deadline = nil
            lastReload = now
            return true
        }
    }
}
