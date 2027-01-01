import Darwin
import Foundation
import Security

/// Checks whether a Keychain item exists by asking for attributes only.
/// Never requests secret data, so it never prompts.
public enum KeychainProbe {
    public static func itemExists(service: String, account: String? = nil) -> Bool {
        SecItemCopyMatching(query(service: service, account: account) as CFDictionary, nil) == errSecSuccess
    }

    /// What the Keychain said when asked whether an item is there.
    public enum Lookup: Sendable, Equatable {
        /// The system answered success.
        case found
        /// The system answered exactly "item not found".
        case notFound
        /// Any other answer, with the system's status. It says nothing about whether the item is there.
        case error(OSStatus)
    }

    /// The three-valued form of `itemExists`, for a caller that must tell "not there" from "couldn't ask".
    /// It sends the same attributes-only query, so it never prompts and never gets secret data back.
    public static func lookup(service: String, account: String? = nil) -> Lookup {
        lookup(status: SecItemCopyMatching(query(service: service, account: account) as CFDictionary, nil))
    }

    /// How a status reads. Only `errSecItemNotFound` means the item isn't there.
    static func lookup(status: OSStatus) -> Lookup {
        switch status {
        case errSecSuccess: return .found
        case errSecItemNotFound: return .notFound
        default: return .error(status)
        }
    }

    /// The attributes-only query. Codex keeps one item per home under one service, so its account picks the home.
    static func query(service: String, account: String?) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let account { q[kSecAttrAccount as String] = account }
        return q
    }
}

/// A running Claude Code or Codex session.
public struct ClaudeSession: Sendable, Equatable, Identifiable, Codable {
    public var pid: Int32
    /// CLAUDE_CONFIG_DIR as seen in the process environment; nil = unset (default identity).
    public var configDir: String?
    /// The app that started it (e.g. com.t3tools.t3code, com.apple.Terminal).
    public var bundleID: String?
    public var cwd: String?
    /// Spike S4: whether PD_SPIKE (set with `launchctl setenv`) reached this process. Presence only.
    public var hasSpikeVar: Bool = false
    /// When the process started (used to tell whether it predates a secret change).
    public var startedAt: Date?
    /// Which app is running.
    public var tool: Identity.Tool = .claude
    /// CODEX_HOME as seen in the process environment; nil = unset (`~/.codex`). Codex sessions only.
    public var codexHome: String?
    /// GROK_HOME as seen in the process environment; nil = unset (`~/.grok`). Grok Build sessions only.
    public var grokHome: String?
    public var id: Int32 { pid }

    enum CodingKeys: String, CodingKey { case pid, configDir, bundleID, cwd, hasSpikeVar, startedAt, tool, codexHome, grokHome }

    public init(pid: Int32, configDir: String?, bundleID: String?, cwd: String?, hasSpikeVar: Bool = false, startedAt: Date? = nil,
                tool: Identity.Tool = .claude, codexHome: String? = nil, grokHome: String? = nil) {
        self.pid = pid; self.configDir = configDir; self.bundleID = bundleID; self.cwd = cwd
        self.hasSpikeVar = hasSpikeVar; self.startedAt = startedAt; self.tool = tool; self.codexHome = codexHome
        self.grokHome = grokHome
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pid = try c.decode(Int32.self, forKey: .pid)
        configDir = try c.decodeIfPresent(String.self, forKey: .configDir)
        bundleID = try c.decodeIfPresent(String.self, forKey: .bundleID)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
        hasSpikeVar = try c.decodeIfPresent(Bool.self, forKey: .hasSpikeVar) ?? false
        startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt)
        tool = try c.decodeIfPresent(Identity.Tool.self, forKey: .tool) ?? .claude
        codexHome = try c.decodeIfPresent(String.self, forKey: .codexHome)
        grokHome = try c.decodeIfPresent(String.self, forKey: .grokHome)
    }

    public var launcherName: String {
        switch bundleID {
        case "com.t3tools.t3code": return "T3 Code"
        case "com.apple.Terminal": return "Terminal"
        case "com.googlecode.iterm2": return "iTerm"
        case "com.mitchellh.ghostty": return "Ghostty"
        case "dev.warp.Warp-Stable": return "Warp"
        case "com.microsoft.VSCode": return "VS Code"
        case "dev.local.profiledeck": return "Ornetic"
        case nil: return "unknown app"
        case let b?: return b
        }
    }

    /// Which identity this session belongs to. The tool must match: a Codex or Grok Build process is never the default Claude.
    public func matches(_ identity: Identity) -> Bool {
        guard identity.tool == tool else { return false }
        if tool == .antigravity { return identity.isDefault }
        if tool == .codex {
            // CODEX_HOME unset means ~/.codex; set, it is compared by real path (so `CODEX_HOME=~/.codex` is the default too).
            guard let home = codexHome, !home.isEmpty else { return identity.isDefault }
            let a = URL(fileURLWithPath: (home as NSString).expandingTildeInPath).standardizedFileURL
            return a.path == identity.dir.path || FileOps.realPath(a) == FileOps.realPath(identity.dir)
        }
        if tool == .grok {
            // GROK_HOME unset means ~/.grok; set, it is compared by real path.
            guard let home = grokHome, !home.isEmpty else { return identity.isDefault }
            let a = URL(fileURLWithPath: (home as NSString).expandingTildeInPath).standardizedFileURL
            return a.path == identity.dir.path || FileOps.realPath(a) == FileOps.realPath(identity.dir)
        }
        guard let dir = configDir, !dir.isEmpty else { return identity.isDefault }
        if identity.isDefault { return false }
        let a = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath).standardizedFileURL.path
        return a == identity.dir.path || FileOps.realPath(URL(fileURLWithPath: a)) == FileOps.realPath(identity.dir)
    }
}

/// Where Codex's command line lives, for telling Codex sessions apart. Both nil in the demo and in tests.
public struct CodexSessionPaths: Sendable {
    /// `~/.codex/packages/standalone`: the installed builds.
    public var standaloneDir: URL?
    /// The `codex` command on PATH.
    public var command: URL?
    public init(standaloneDir: URL?, command: URL?) { self.standaloneDir = standaloneDir; self.command = command }
    public static let none = CodexSessionPaths(standaloneDir: nil, command: nil)
}

/// Where Grok Build's command line lives, for telling Grok Build sessions apart. All nil in the demo and in tests.
public struct GrokSessionPaths: Sendable {
    /// `~/.grok/bin`: the active shim symlink.
    public var binDir: URL?
    /// `~/.grok/downloads`: the installed versioned binaries (`grok-<ver>-macos-aarch64`).
    public var downloadsDir: URL?
    /// The `grok` command on PATH.
    public var command: URL?
    public init(binDir: URL?, downloadsDir: URL?, command: URL?) {
        self.binDir = binDir; self.downloadsDir = downloadsDir; self.command = command
    }
    public static let none = GrokSessionPaths(binDir: nil, downloadsDir: nil, command: nil)
}

/// Lists running `claude`, `codex`, `grok` and `agy` processes and reads their environment (own-user processes only).
public enum SessionProbe {
    static let grokNonInteractiveSubcommands: Set<String> = [
        "agent", "leader", "worker", "mcp", "plugin", "inspect", "doctor", "version", "v", "models",
        "completions", "du", "disk-usage", "usage", "export", "trace", "update", "setup", "clone",
        "worktree", "wrap", "help",
    ]

    public static func sessions(versionsDir: URL, claudePath: URL?, codex: CodexSessionPaths = .none,
                                grok: GrokSessionPaths = .none, antigravityCommand: URL? = nil) -> [ClaudeSession] {
        let pids = allPIDs()
        var candidates: [Int32: (tool: Identity.Tool, args: [String], env: [String: String])] = [:]
        var parents: [Int32: Int32] = [:]
        let versions = FileOps.realPath(versionsDir)
        let claudeReal = claudePath.map { FileOps.realPath($0) }
        let codexDir = codex.standaloneDir.map { FileOps.realPath($0) }
        let codexReal = codex.command.map { FileOps.realPath($0) }
        let grokBin = grok.binDir.map { FileOps.realPath($0) }
        let grokDownloads = grok.downloadsDir.map { FileOps.realPath($0) }
        let grokReal = grok.command.map { FileOps.realPath($0) }
        let agyReal = antigravityCommand.map { FileOps.realPath($0) }
        for pid in pids where pid > 0 {
            guard let path = executablePath(pid) else { continue }
            let isClaude = path.hasPrefix(versions + "/") || path == claudeReal
            var procArgs: (tool: Identity.Tool, args: [String], env: [String: String])?
            if isClaude {
                procArgs = processArgs(pid).map { (.claude, $0.args, $0.env) }
            } else if isCodexExecutable(path, standaloneDir: codexDir, command: codexReal) {
                // `codex app-server` is a service (the ChatGPT app's, or another app's), never a session.
                if let pa = processArgs(pid), !isAppServer(pa.args) { procArgs = (.codex, pa.args, pa.env) }
            } else if isGrokExecutable(path, binDir: grokBin, downloadsDir: grokDownloads, command: grokReal) {
                if let pa = processArgs(pid), !isGrokUtility(pa.args) { procArgs = (.grok, pa.args, pa.env) }
            } else if let agyReal, path == agyReal {
                // `agy acp` is a background ACP server (T3 Code / IDE), not an interactive CLI session.
                if let pa = processArgs(pid), !pa.args.dropFirst().contains("acp") { procArgs = (.antigravity, pa.args, pa.env) }
            } else if (path as NSString).lastPathComponent == "node" {
                if let pa = processArgs(pid), pa.args.dropFirst().first?.contains("claude-code") == true { procArgs = (.claude, pa.args, pa.env) }
            }
            guard let pa = procArgs else { continue }
            candidates[pid] = pa
            parents[pid] = parentPID(pid)
        }
        var out: [ClaudeSession] = []
        for (pid, pa) in candidates {
            // A child of another session of the same app is part of that session.
            if let pp = parents[pid], let parent = candidates[pp], parent.tool == pa.tool { continue }
            out.append(ClaudeSession(pid: pid, configDir: pa.tool == .claude ? pa.env["CLAUDE_CONFIG_DIR"] : nil,
                                     bundleID: pa.env["__CFBundleIdentifier"], cwd: pa.env["PWD"], hasSpikeVar: pa.env["PD_SPIKE"] != nil,
                                     startedAt: startTime(pid), tool: pa.tool,
                                     codexHome: pa.tool == .codex ? pa.env["CODEX_HOME"] : nil,
                                     grokHome: pa.tool == .grok ? pa.env["GROK_HOME"] : nil))
        }
        return out.sorted { $0.pid < $1.pid }
    }

    /// A Codex build: under `~/.codex/packages/standalone/`, or the real path of the `codex` command.
    static func isCodexExecutable(_ path: String, standaloneDir: String?, command: String?) -> Bool {
        if let d = standaloneDir, path.hasPrefix(d + "/") { return true }
        return command != nil && path == command
    }

    /// A Grok Build binary: under `~/.grok/downloads/grok-*`, under `~/.grok/bin/`, or the real path of `grok`.
    static func isGrokExecutable(_ path: String, binDir: String?, downloadsDir: String?, command: String?) -> Bool {
        if let c = command, path == c { return true }
        if let d = downloadsDir, path.hasPrefix(d + "/"), (path as NSString).lastPathComponent.hasPrefix("grok-") { return true }
        if let b = binDir, path.hasPrefix(b + "/"), (path as NSString).lastPathComponent == "grok" { return true }
        return false
    }

    /// Non-interactive Grok Build subcommands that aren't user sessions.
    static func isGrokUtility(_ args: [String]) -> Bool {
        guard let first = args.dropFirst().first(where: { !$0.hasPrefix("-") }) else { return false }
        return grokNonInteractiveSubcommands.contains(first)
    }

    /// `codex app-server …` (any position, so `codex --flag app-server` counts too).
    static func isAppServer(_ args: [String]) -> Bool { args.dropFirst().contains("app-server") }

    static func allPIDs() -> [Int32] {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        var buf = [Int32](repeating: 0, count: Int(n) + 64)
        let got = buf.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        return Array(buf.prefix(Int(max(got, 0))))
    }

    static func executablePath(_ pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return nil }
        return String(decoding: buf.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func parentPID(_ pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(info.pbi_ppid)
    }

    static func startTime(_ pid: Int32) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000)
    }

    /// Reads argv and environment through sysctl KERN_PROCARGS2.
    public static func processArgs(_ pid: Int32) -> (args: [String], env: [String: String])? {
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var argmax: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctl(&mib, 2, &argmax, &size, nil, 0) == 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: Int(argmax))
        mib = [CTL_KERN, KERN_PROCARGS2, pid]
        size = buf.count
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        return parseProcArgs(Array(buf.prefix(size)))
    }

    /// Layout: int32 argc, exec path\0, padding \0s, argv[0..argc)\0, env...\0, \0
    public static func parseProcArgs(_ bytes: [UInt8]) -> (args: [String], env: [String: String])? {
        guard bytes.count > 4 else { return nil }
        let argc = Int(bytes[0]) | Int(bytes[1]) << 8 | Int(bytes[2]) << 16 | Int(bytes[3]) << 24
        var i = 4
        while i < bytes.count && bytes[i] != 0 { i += 1 } // exec path
        while i < bytes.count && bytes[i] == 0 { i += 1 } // padding
        func next() -> String? {
            guard i < bytes.count else { return nil }
            let start = i
            while i < bytes.count && bytes[i] != 0 { i += 1 }
            let s = String(decoding: bytes[start..<i], as: UTF8.self)
            i += 1
            return s
        }
        var args: [String] = []
        for _ in 0..<argc { guard let a = next() else { break }; args.append(a) }
        var env: [String: String] = [:]
        while let e = next(), !e.isEmpty {
            if let eq = e.firstIndex(of: "=") { env[String(e[..<eq])] = String(e[e.index(after: eq)...]) }
        }
        return (args, env)
    }
}
