import Foundation
import ProfileKit

/// A scripted relay in the place of the real one, for trying out what drives a login: it opens no socket
/// and needs no helper. It hands over the outcome it is told to, answers the second check as scripted, and
/// keeps a list of what was asked of it.
///
/// It behaves as the real relay does where that can be seen from outside: an outcome is handed over at most
/// once and never after `close`, the second check answers false once the relay is closed, and removing the
/// folder closes the relay first. Nothing on the disk is made or removed.
public final class AccountLoginRelayStandIn: @unchecked Sendable {   // every `var` is read and written only while holding `lock`
    /// What was asked of the relay, in the order it was asked.
    public enum Call: Sendable, Equatable {
        case open
        case tool(AccountLoginRelayServer.Tool)
        case confirm
        case close
        case removeFolder
    }

    /// The two paths an opened relay names.
    public let relay: AccountLoginEnvironment.Relay
    /// The folder an opened relay names.
    public let folder: URL

    private let lock = NSLock()
    private var opens: Bool
    private var confirms: [Bool]
    private var removes: Bool
    private var asked: [Call] = []
    private var current: (@Sendable () -> Bool)?
    private var result: (@Sendable (AccountLoginRelayServer.Outcome) -> Void)?
    private var handed = false
    private var closed = false

    /// - `opens`: whether opening succeeds.
    /// - `confirms`: the answers of the second check, in order. The last one stays for every later call, and
    ///   without any the answer is false.
    /// - `removes`: what removing the folder answers.
    public init(relay: AccountLoginEnvironment.Relay = AccountLoginEnvironment.Relay(browser: "/stand-in/open-link",
                                                                                     socket: "/stand-in/relay.sock"),
                folder: URL = URL(fileURLWithPath: "/stand-in", isDirectory: true),
                opens: Bool = true, confirms: [Bool] = [], removes: Bool = true) {
        self.relay = relay
        self.folder = folder
        self.opens = opens
        self.confirms = confirms
        self.removes = removes
    }

    /// What goes where the real relay's opener goes. One stand-in is one relay: opening it again starts over
    /// with nothing handed and nothing closed.
    public var opener: AccountLoginRelay.Opener {
        { current, result in
            self.lock.lock()
            self.asked.append(.open)
            let opens = self.opens
            if opens {
                self.current = current
                self.result = result
                self.handed = false
                self.closed = false
            }
            self.lock.unlock()
            guard opens else { return nil }
            return AccountLoginRelay(relay: self.relay, folder: self.folder,
                                     tool: { self.told($0) },
                                     confirm: { self.confirm() },
                                     close: { self.close() },
                                     removeFolder: { self.removeFolder() })
        }
    }

    /// Hands this outcome to whoever opened the relay, on the thread that calls. True when it was handed
    /// over; false before the relay is opened, after it is closed, and for every outcome after the first.
    @discardableResult
    public func hand(_ outcome: AccountLoginRelayServer.Outcome) -> Bool {
        lock.lock()
        guard let result, !closed, !handed else {
            lock.unlock()
            return false
        }
        handed = true
        lock.unlock()
        result(outcome)
        return true
    }

    /// Asks what the real relay asks before it accepts a link: whether the attempt is still the current one
    /// and still waiting. Nil before the relay is opened.
    public func asksCurrent() -> Bool? {
        lock.lock()
        let current = current
        lock.unlock()
        return current?()
    }

    /// Everything asked so far.
    public var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return asked
    }

    /// The tool the relay was told, or nil when it was not told one. Only the first one counts, as with the
    /// real relay.
    public var tool: AccountLoginRelayServer.Tool? {
        for call in calls {
            if case .tool(let tool) = call { return tool }
        }
        return nil
    }

    /// Whether the relay was closed, by `close` or by removing its folder.
    public var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    /// Changes the script while a trial runs.
    public func script(opens: Bool? = nil, confirms: [Bool]? = nil, removes: Bool? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let opens { self.opens = opens }
        if let confirms { self.confirms = confirms }
        if let removes { self.removes = removes }
    }

    private func told(_ tool: AccountLoginRelayServer.Tool) {
        lock.lock()
        defer { lock.unlock() }
        asked.append(.tool(tool))
    }

    private func confirm() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        asked.append(.confirm)
        let answer = confirms.first ?? false
        if confirms.count > 1 { confirms.removeFirst() }
        return answer && !closed
    }

    private func close() {
        lock.lock()
        defer { lock.unlock() }
        asked.append(.close)
        closed = true
    }

    private func removeFolder() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        asked.append(.removeFolder)
        closed = true
        return removes
    }
}
