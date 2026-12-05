import Foundation
import os

/// Reads the open sessions (other processes' arguments and environment) only while a Ornetic window or the
/// menu is showing. In the background a rescan keeps the last answer, or none, and looks at no other process.
public final class SessionGate: Sendable {
    private struct State: Sendable {
        var open: Bool
        var last: [ClaudeSession]?
        var reads = 0
    }
    private let state: OSAllocatedUnfairLock<State>

    public init(open: Bool = false) { state = OSAllocatedUnfairLock(initialState: State(open: open)) }

    /// Whether something is showing that may count sessions.
    public var isOpen: Bool {
        get { state.withLock { $0.open } }
        set { state.withLock { $0.open = newValue } }
    }

    /// How many times the sessions were really read (tests).
    public var reads: Int { state.withLock { $0.reads } }

    /// `probes`, with its session count going through this gate.
    public func wrap(_ probes: Probes) -> Probes {
        let inner = probes.sessions
        return Probes(keychainItemExists: probes.keychainItemExists, sessions: { [self] in
            guard isOpen else { return state.withLock { $0.last } ?? [] }
            let s = inner()
            state.withLock { $0.last = s; $0.reads += 1 }
            return s
        })
    }
}
