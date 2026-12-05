import Foundation

/// Plugin sync preferences, `plugin-prefs.json` (plan §2.10): `{v: 1, autoInstall, autoUpdate, syncOff: [memberKey]}`.
/// Changed only by read-modify-write under `plugin-prefs.lock`, which is never held while acquiring the app lock.
public struct PluginPrefs: Hashable, Sendable {
    public var autoInstall = false
    public var autoUpdate = false
    /// Member keys whose "Keep plugins in sync" switch is off.
    public var syncOff: Set<String> = []

    public init(autoInstall: Bool = false, autoUpdate: Bool = false, syncOff: Set<String> = []) {
        self.autoInstall = autoInstall; self.autoUpdate = autoUpdate; self.syncOff = syncOff
    }

    public func isSyncOn(_ memberKey: String) -> Bool { !syncOff.contains(memberKey) }

    public enum Load: Hashable, Sendable {
        case ok(PluginPrefs)
        /// Present but not valid: every plugin change and network check is off until Reset.
        case unreadable

        public var prefs: PluginPrefs? { if case .ok(let p) = self { p } else { nil } }
    }

    public static let unreadableMessage = "Ornetic's plugin preferences can't be read, so plugin changes are off. Reset them to continue."
    public static let resetText = "This turns both automatic switches off and turns sync on for every folder."

    /// Missing → defaults. Anything that isn't exactly the expected shape → `unreadable`. Extra keys are ignored.
    public static func load(_ env: PDEnvironment) -> Load {
        let url = env.pluginPrefsFile
        guard FileOps.entryExists(url) else { return .ok(PluginPrefs()) }
        guard !FileOps.isSymlink(url), let data = try? Data(contentsOf: url) else { return .unreadable }
        return decode(data)
    }

    static func decode(_ data: Data) -> Load {
        guard let o = (try? JSONValue.parse(data))?.objectValue,
              case .int(1)? = o["v"],
              let ai = o["autoInstall"]?.boolValue,
              let au = o["autoUpdate"]?.boolValue,
              let list = o["syncOff"]?.arrayValue else { return .unreadable }
        var off = Set<String>()
        for e in list {
            guard let s = e.stringValue else { return .unreadable }
            off.insert(s)
        }
        return .ok(PluginPrefs(autoInstall: ai, autoUpdate: au, syncOff: off))
    }

    var json: JSONValue {
        .object([
            "v": .int(1), "autoInstall": .bool(autoInstall), "autoUpdate": .bool(autoUpdate),
            "syncOff": .array(syncOff.sorted().map { .string($0) }),
        ])
    }

    /// Read-modify-write under `plugin-prefs.lock`. Throws when the file is unreadable (Reset first).
    @discardableResult
    public static func update(_ env: PDEnvironment, _ change: (inout PluginPrefs) -> Void) throws -> PluginPrefs {
        try withPrefsLock(env) {
            guard var p = load(env).prefs else { throw PDError.io(unreadableMessage) }
            change(&p)
            try write(env, p)
            return p
        }
    }

    /// Writes the defaults, whatever is there now.
    public static func reset(_ env: PDEnvironment) throws {
        try withPrefsLock(env) { try write(env, PluginPrefs()) }
    }

    static func write(_ env: PDEnvironment, _ p: PluginPrefs) throws {
        try FileOps.atomicWrite(Data((p.json.prettyString + "\n").utf8), to: env.pluginPrefsFile)
    }

    static func withPrefsLock<T>(_ env: PDEnvironment, _ body: () throws -> T) throws -> T {
        try FileOps.ensureDirectory(env.appSupport)
        let fd = open(env.pluginPrefsLock.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PDError.io("Couldn't lock plugin preferences: \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        var r: Int32
        repeat { r = flock(fd, LOCK_EX) } while r != 0 && errno == EINTR
        guard r == 0 else { throw PDError.io("Couldn't lock plugin preferences: \(String(cString: strerror(errno)))") }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}

/// Machine-wide Claude policy (plan §2.10). Automatic work stays off while it's in place; manual actions still work.
public enum PluginPolicy {
    public static let managedPath = "/Library/Application Support/ClaudeCode/managed-settings.json"
    public static let managedMessage = "Your organization manages Claude settings on this Mac."

    public static func isManaged(orgManaged: Bool = false, path: String = managedPath) -> Bool {
        orgManaged || FileOps.entryExists(URL(fileURLWithPath: path))
    }
}

/// The oldest Claude CLI whose plugin commands Ornetic trusts (plan §2.1).
public enum PluginCLI {
    public static let minimumVersion = "2.1.332"
    public static let tooOldMessage = "Plugin sync needs Claude Code \(minimumVersion) or later."

    /// Compares the leading `x.y.z` of `version` with the minimum. Nil or unparseable → false.
    public static func isSupported(_ version: String?) -> Bool {
        guard let v = version.flatMap(components), let m = components(minimumVersion) else { return false }
        for i in 0..<3 where v[i] != m[i] { return v[i] > m[i] }
        return true
    }

    static func components(_ s: String) -> [Int]? {
        let t = s.trimmingCharacters(in: .whitespaces)
        let lead = t.prefix { $0.isNumber || $0 == "." }
        let parts = lead.split(separator: ".", omittingEmptySubsequences: false).prefix(3).map { Int($0) }
        guard parts.count == 3, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.map { $0! }
    }
}
