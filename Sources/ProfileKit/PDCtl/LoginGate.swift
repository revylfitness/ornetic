import Foundation

/// `pdctl login-gate`: the last check a Terminal login makes before it starts a command-line tool.
///
/// A login script is written when Log In is pressed, and it may run much later. So just before the tool starts,
/// the script hands this check what was agreed to in the app: which account, which program file, and what
/// Ornetic could tell about the account's login. The check looks at all three again, holding the lock that
/// keeps logins one at a time. It ends with 0 and prints nothing only when all three are exactly as agreed.
/// Anything else prints one fixed line and ends with 1, and the script stops there.
///
/// It only looks. It starts no program, signals no process and writes nothing, except that an empty lock file
/// is made when there is none. It asks whether a stored login exists and never reads one.
public enum LoginGateCommand {
    public static let name = "login-gate"

    /// Whether these `pdctl` arguments ask for this check: the first one is its name.
    public static func handles(_ args: [String]) -> Bool { args.first == name }

    // MARK: What the script hands over

    /// What a login script hands the check: the account, the program file and the state that were agreed to.
    struct Request: Equatable, Sendable {
        var ref: AccountRef
        var cli: CLIIdentity
        var agreed: AccountLoginState
    }

    /// No argument is longer than this many bytes. Two folder paths and the rest fit several times over.
    static let argumentLimit = 8192

    /// The arguments the login script passes after the name: the account, then the program file, each as JSON
    /// with its keys in order and nothing spare, then the agreed state's raw value. Each one is a single line.
    ///
    /// This is the one encoder. The check takes an argument only when writing out what it read from it gives
    /// the same bytes back, so it takes nothing this did not write. The list is empty when a value can't be
    /// written, and an empty list is refused like any other wrong one.
    public static func arguments(_ ref: AccountRef, cli: CLIIdentity, agreed: AccountLoginState) -> [String] {
        guard let account = encoded(ref), let program = encoded(cli) else { return [] }
        return [account, program, agreed.rawValue]
    }

    /// One value as JSON: keys in order, no spare space, slashes as they are. Control characters are escaped,
    /// so the text never holds a line break.
    static func encoded<Value: Encodable>(_ value: Value) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Reads one value back. Nil unless the text is, byte for byte, what `encoded` writes for that value: a
    /// missing key fails the read, and a spare key, another order, a space or another spelling of a number or
    /// a letter fails the comparison.
    static func exact<Value: Codable>(_ type: Value.Type, _ text: String) -> Value? {
        guard let value = try? JSONDecoder().decode(type, from: Data(text.utf8)), let again = encoded(value),
              again.utf8.elementsEqual(text.utf8)
        else { return nil }
        return value
    }

    /// Reads the whole argument list, name first. Nil for anything `arguments` would not have written, and for
    /// what the check could not look at safely: a tool with no login of this kind, a path that does not start
    /// at the root, a NUL, which would cut a path short on its way to the system, and a hash that is not the
    /// 64 digits a hash is.
    static func parse(_ args: [String]) -> Request? {
        guard args.count == 4, args[0] == name,
              args.dropFirst().allSatisfy({ $0.utf8.count <= argumentLimit && !$0.utf8.contains(0) }),
              let ref = exact(AccountRef.self, args[1]), let cli = exact(CLIIdentity.self, args[2]),
              let agreed = AccountLoginState(rawValue: args[3]),
              ref.tool != .antigravity
        else { return nil }
        let texts = [ref.slug, ref.recordedPath, ref.realPath, cli.realPath]
        let paths = [ref.recordedPath, ref.realPath, cli.realPath]
        guard !texts.contains(where: { $0.utf8.contains(0) }),
              paths.allSatisfy({ $0.utf8.first == UInt8(ascii: "/") }),
              AccountLoginProbe.isSHA256(cli.sha256)
        else { return nil }
        return Request(ref: ref, cli: cli, agreed: agreed)
    }

    // MARK: What it answers

    /// Why nothing was started.
    public enum Refusal: Hashable, Sendable, CaseIterable {
        /// A login holds the lock, or the record of one is still there.
        case busy
        /// What can be told about the account's login is no longer what was agreed to.
        case stateChanged
        /// The account is no longer the one that was agreed to, or it may not be used for a login.
        case accountChanged
        /// The check could not be made: the arguments, the lock, the list of accounts or the program file.
        case notChecked
    }

    /// The one line a refusal prints. These four are fixed: nothing from the machine is ever put into one.
    public static func line(_ refusal: Refusal) -> String {
        switch refusal {
        case .busy: "Ornetic: another login is running. Nothing was started."
        case .stateChanged: "Ornetic: this account's login changed. Nothing was started. Press Log In again in Ornetic."
        case .accountChanged: "Ornetic: this account changed. Nothing was started."
        case .notChecked: "Ornetic: this login could not be checked. Nothing was started. Press Log In again in Ornetic."
        }
    }

    // MARK: What it reads through

    /// Everything the check reaches the machine through, so tests can stand in for all of it.
    public struct Dependencies: Sendable {
        /// Reads the list of accounts, the account folder, the program file and the stores.
        public var probe: AccountLoginProbe.Dependencies
        /// Takes the lock that keeps logins one at a time.
        public var lock: AccountLoginLock.Dependencies
        /// Takes the one line of a refusal.
        public var out: @Sendable (String) -> Void

        public init(probe: AccountLoginProbe.Dependencies, lock: AccountLoginLock.Dependencies,
                    out: @escaping @Sendable (String) -> Void) {
            self.probe = probe
            self.lock = lock
            self.out = out
        }

        /// The real machine, as `env` describes it. Where a line goes is handed in.
        public static func live(_ env: PDEnvironment, out: @escaping @Sendable (String) -> Void) -> Dependencies {
            Dependencies(probe: .live(env), lock: .live(env), out: out)
        }
    }

    // MARK: Running

    /// Runs the check. `args` start with the name. 0, with nothing printed, only when everything is as agreed;
    /// otherwise 1, after the one line that says why.
    public static func run(_ args: [String], _ deps: Dependencies) -> Int32 {
        guard let refusal = verdict(args, deps) else { return 0 }
        deps.out(line(refusal))
        return 1
    }

    /// The real check, as `pdctl login-gate` runs it. A refusal's line goes to standard output.
    public static func runLive(_ args: [String]) -> Int32 {
        run(args, .live(liveEnvironment(), out: { print($0) }))
    }

    /// Where the real check looks: your home folder and the paths that follow from it, and nothing more. No
    /// login shell is started, no settings are read or saved, no scan is made and no tool is looked for.
    static func liveEnvironment() -> PDEnvironment {
        PDEnvironment(home: URL(fileURLWithPath: NSHomeDirectory()))
    }

    /// Nil when everything is as agreed, else why not. The lock is free again by the time this returns.
    ///
    /// The arguments are read before anything is touched. Then every look happens with the lock held, in this
    /// order: the account, the program file, the state. Any answer that is not exactly the wanted one refuses.
    static func verdict(_ args: [String], _ deps: Dependencies) -> Refusal? {
        guard let request = parse(args) else { return .notChecked }

        let held: AccountLoginLock.Held
        switch AccountLoginLock.takeForGate(deps.lock) {
        case .taken(let taken): held = taken
        case .busy: return .busy
        case .failed: return .notChecked
        }
        defer { held.release() }

        // The account is resolved again, every field is compared, and the target check is run.
        switch AccountLoginProbe.check(request.ref, deps.probe) {
        case .same: break
        // A list of accounts that can't be read says nothing about this account, so it is never "unchanged".
        case .unusable(.registryUnreadable): return .notChecked
        case .changed, .unusable: return .accountChanged
        }

        // The program is still the same file. Nothing is hashed and the program is not run.
        guard AccountLoginProbe.cliUnchanged(request.cli, at: URL(fileURLWithPath: request.cli.realPath)) else {
            return .notChecked
        }

        // Only whether a login exists is asked, and the answer must be the agreed one exactly.
        guard AccountLoginProbe.evidence(request.ref, deps.probe).state == request.agreed else {
            return .stateChanged
        }
        return nil
    }
}
