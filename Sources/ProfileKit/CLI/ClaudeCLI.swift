import Foundation

/// Which `.claude.json` a CLI call acts on.
public enum ConfigTarget: Sendable, Equatable, CustomStringConvertible {
    /// CLAUDE_CONFIG_DIR unset.
    case defaultProfile
    case dir(URL)

    public init(_ identity: Identity) {
        self = identity.isDefault ? .defaultProfile : .dir(identity.dir)
    }

    public var description: String {
        switch self {
        case .defaultProfile: return "default"
        case .dir(let u): return u.path
        }
    }
}

/// Anything that can run `claude` subcommands. Tests inject a fake.
public protocol ClaudeRunning: Sendable {
    /// Runs `claude <args>` for a target. `allowCreate` must be true to run against a
    /// folder without `.claude.json` (the CLI would create it).
    func run(_ args: [String], target: ConfigTarget, allowCreate: Bool, timeout: TimeInterval) throws -> ProcessResult
    func version() -> String?
    /// Runs one of the allowed plugin commands (plan §2.1.2) from Ornetic's plugin working folder, with the app lock
    /// on fd 3 of the child. `onSpawn` gets the child's pid as soon as it exists. Never creates `.claude.json`.
    func runPlugin(_ args: [String], target: ConfigTarget, timeout: TimeInterval, lockFD: Int32?, onSpawn: ((Int32) -> Void)?) throws -> ProcessResult
}

/// The only plugin commands Ornetic runs (plan §2.1.2).
public enum PluginCommand {
    public static let installTimeout: TimeInterval = 180
    public static let updateTimeout: TimeInterval = 180
    public static let checkTimeout: TimeInterval = 120
    public static let configureTimeout: TimeInterval = 30

    public static func install(_ id: PluginID) -> [String] { ["plugin", "install", id.description, "-s", "user", "--json"] }
    public static func update(_ id: PluginID) -> [String] { ["plugin", "update", id.description, "-s", "user", "--json"] }
    public static func check(_ marketplace: String) -> [String] { ["plugin", "marketplace", "update", marketplace, "--json"] }
    public static func configure(_ id: PluginID) -> [String] { ["plugin", "configure", id.description, "--json"] }

    /// Whether `args` is exactly one of the four shapes above, with safe names.
    public static func isAllowed(_ args: [String]) -> Bool {
        switch args.count {
        case 6:
            guard args[0] == "plugin", ["install", "update"].contains(args[1]), let id = PluginID(args[2]), id.isSafe else { return false }
            return Array(args[3...]) == ["-s", "user", "--json"]
        case 5:
            return Array(args[0...2]) == ["plugin", "marketplace", "update"] && PluginID.isSafeName(args[3]) && args[4] == "--json"
        case 4:
            guard args[0] == "plugin", args[1] == "configure", let id = PluginID(args[2]), id.isSafe else { return false }
            return args[3] == "--json"
        default:
            return false
        }
    }

    public static let unsupported = "Plugin commands aren't supported here"
    public static func cwdNotEmpty(_ path: String) -> String { "Ornetic's plugin working folder isn't empty: \(path)" }
}

public extension ClaudeRunning {
    func runPlugin(_ args: [String], target: ConfigTarget, timeout: TimeInterval, lockFD: Int32?, onSpawn: ((Int32) -> Void)?) throws -> ProcessResult {
        throw PDError.refused(PluginCommand.unsupported)
    }

    func run(_ args: [String], target: ConfigTarget, timeout: TimeInterval = 60) throws -> ProcessResult {
        try run(args, target: target, allowCreate: false, timeout: timeout)
    }

    /// Runs and throws on a non-zero exit.
    @discardableResult
    func runChecked(_ args: [String], target: ConfigTarget, allowCreate: Bool = false, timeout: TimeInterval = 60) throws -> ProcessResult {
        let r = try run(args, target: target, allowCreate: allowCreate, timeout: timeout)
        if r.timedOut { throw PDError.timeout("claude " + args.prefix(3).joined(separator: " ")) }
        guard r.status == 0 else {
            throw PDError.cliFailed(command: "claude " + args.prefix(3).joined(separator: " "), status: r.status, stderr: r.stderr.isEmpty ? r.stdout : r.stderr)
        }
        return r
    }
}

/// The real `claude` binary, run with a clean, explicit environment.
public struct ClaudeCLI: ClaudeRunning {
    public let env: PDEnvironment

    public init(env: PDEnvironment) { self.env = env }

    public func childEnvironment(for target: ConfigTarget) -> [String: String] {
        let pi = ProcessInfo.processInfo.environment
        var e: [String: String] = [
            "HOME": env.home.path,
            "USER": pi["USER"] ?? NSUserName(),
            "LOGNAME": pi["LOGNAME"] ?? NSUserName(),
            "PATH": env.childPATH,
            "LANG": pi["LANG"] ?? "en_US.UTF-8",
            "TMPDIR": pi["TMPDIR"] ?? NSTemporaryDirectory(),
            "SHELL": pi["SHELL"] ?? "/bin/zsh",
            "TERM": "dumb",
            "NO_COLOR": "1",
            "DISABLE_AUTOUPDATER": "1",
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
        ]
        if case .dir(let u) = target { e["CLAUDE_CONFIG_DIR"] = u.path }
        return e
    }

    public func checkPreconditions(_ target: ConfigTarget, allowCreate: Bool) throws {
        switch target {
        case .defaultProfile:
            guard allowCreate || FileOps.exists(env.defaultConfigFile) else {
                throw PDError.precondition("~/.claude.json doesn't exist; refusing to let claude create it")
            }
        case .dir(let u):
            guard allowCreate || FileOps.isDirectory(u) else {
                throw PDError.precondition("\(u.path) doesn't exist; refusing (claude would recreate it)")
            }
            guard allowCreate || FileOps.exists(u.appendingPathComponent(".claude.json")) else {
                throw PDError.precondition("\(u.path) has no .claude.json; refusing (claude would create one)")
            }
        }
    }

    public func run(_ args: [String], target: ConfigTarget, allowCreate: Bool, timeout: TimeInterval) throws -> ProcessResult {
        guard let exe = env.claudePath else { throw PDError.claudeNotFound }
        try checkPreconditions(target, allowCreate: allowCreate)
        return try Subprocess.run(exe.path, args, environment: childEnvironment(for: target), cwd: env.home.path, timeout: timeout)
    }

    public func runPlugin(_ args: [String], target: ConfigTarget, timeout: TimeInterval, lockFD: Int32?, onSpawn: ((Int32) -> Void)?) throws -> ProcessResult {
        guard PluginCommand.isAllowed(args) else { throw PDError.refused(PluginCommand.unsupported) }
        guard let exe = env.claudePath else { throw PDError.claudeNotFound }
        try checkPreconditions(target, allowCreate: false)
        let cwd = try Self.preparePluginCwd(env)
        return try Subprocess.run(exe.path, args, environment: childEnvironment(for: target), cwd: cwd, timeout: timeout,
                                  inheritFD: lockFD, onSpawn: onSpawn, groupGrace: 10)
    }

    /// Creates `plugin-cwd/` (0700) if needed and refuses when anything is in it. Nothing ever empties it.
    public static func preparePluginCwd(_ env: PDEnvironment) throws -> String {
        let dir = env.pluginCwd
        if !FileOps.entryExists(dir) {
            try FileOps.ensureDirectory(env.appSupport)
            if mkdir(dir.path, 0o700) != 0 && errno != EEXIST {
                throw PDError.io("Couldn't create \(dir.path): \(String(cString: strerror(errno)))")
            }
        }
        guard !FileOps.isSymlink(dir), FileOps.isDirectory(dir) else { throw PDError.refused(PluginCommand.cwdNotEmpty(dir.path)) }
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? ["?"]
        guard contents.isEmpty else { throw PDError.refused(PluginCommand.cwdNotEmpty(dir.path)) }
        return dir.path
    }

    public func version() -> String? {
        guard let exe = env.claudePath else { return nil }
        // Resolve the versioned binary name first (cheap, no process).
        let real = FileOps.realPath(exe)
        let base = (real as NSString).lastPathComponent
        if base.first?.isNumber == true, base.contains(".") { return base }
        guard let r = try? Subprocess.run(exe.path, ["--version"], environment: childEnvironment(for: .defaultProfile), timeout: 15), r.ok else { return nil }
        return r.stdout.split(separator: " ").first.map(String.init)
    }
}
