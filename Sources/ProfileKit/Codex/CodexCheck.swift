import Foundation

/// What Codex said about a server table before it's written.
public enum CodexCheckResult: Sendable, Equatable {
    case passed
    case failed
    /// No Codex build could be asked (none found, or each exited 126/127, was killed or timed out).
    case notChecked
}

/// Another place Codex reads servers from that also defines the server being written. Codex merges it
/// with `config.toml`, and refuses to start when the two can't be merged (a different kind of server).
public struct CodexOtherLayer: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// A trusted project's `.codex/config.toml`, or `/etc/codex/config.toml`.
        case project
        /// A `<name>.config.toml` profile, used with `codex --profile <name>`.
        case profile
    }
    public var kind: Kind
    /// That place's table for this server, as written there.
    public var table: Data
    public init(kind: Kind, table: Data) { self.kind = kind; self.table = table }
}

/// Asks Codex itself whether it can read a server table.
public protocol CodexChecking: Sendable {
    /// `serverText` is the server's table exactly as it will be written (header, keys and sub-tables).
    func check(serverText: Data, layer: CodexOtherLayer?) -> CodexCheckResult
}

/// For reading only (the scan): never starts Codex.
public struct NoCodexCheck: CodexChecking {
    public init() {}
    public func check(serverText: Data, layer: CodexOtherLayer?) -> CodexCheckResult { .notChecked }
}

/// The real check: each Codex build reads a throwaway home holding only the new table and a turned-off probe,
/// with a clean environment. Its output is never read.
public struct CodexCheck: CodexChecking {
    public var builds: [URL]
    public var tmpDir: URL
    public var timeout: TimeInterval

    public init(builds: [URL], tmpDir: URL, timeout: TimeInterval = 30) {
        self.builds = builds; self.tmpDir = tmpDir; self.timeout = timeout
    }

    public init(env: PDEnvironment) {
        self.init(builds: [env.codexCommand, env.codexService].compactMap { $0 }, tmpDir: env.tmpDir)
    }

    static let folderPrefix = "codex-check-"

    public func check(serverText: Data, layer: CodexOtherLayer?) -> CodexCheckResult {
        guard !builds.isEmpty else { return .notChecked }
        let dir = tmpDir.appendingPathComponent(Self.folderPrefix + UUID().uuidString.lowercased())
        do {
            try FileOps.ensureDirectory(tmpDir, mode: 0o700)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch { return .notChecked }
        defer { try? FileManager.default.removeItem(at: dir) }
        // The real path, so the trusted project path matches the folder Codex starts in.
        let home = URL(fileURLWithPath: FileOps.realPath(dir))

        let probe = Self.probeName()
        var config = Data("[mcp_servers]\n\n".utf8)
        config.append(serverText)
        if config.last != UInt8(ascii: "\n") { config.append(Data("\n".utf8)) }
        config.append(Data("\n[mcp_servers.\(probe)]\ncommand = \"/usr/bin/true\"\nenabled = false\n".utf8))

        var args = ["-c", "project_root_markers=[]"]
        var cwd = home
        do {
            switch layer?.kind {
            case .project?:
                let project = home.appendingPathComponent("project")
                try FileOps.ensureDirectory(project.appendingPathComponent(".codex"), mode: 0o700)
                try Self.writeSecure(layer!.table, to: project.appendingPathComponent(".codex/config.toml"))
                config.append(Data("\n[projects.\(Self.quoted(project.path))]\ntrust_level = \"trusted\"\n".utf8))
                cwd = project
            case .profile?:
                try Self.writeSecure(layer!.table, to: home.appendingPathComponent("pd-layer.config.toml"))
                args = ["--profile", "pd-layer"] + args
            case nil:
                break
            }
            try Self.writeSecure(config, to: home.appendingPathComponent("config.toml"))
        } catch { return .notChecked }

        let environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "CODEX_HOME": home.path]
        var asked = false
        for build in builds {
            let r = Subprocess.runStatusOnly(build.path, args + ["mcp", "get", "--", probe],
                                             environment: environment, cwd: cwd.path, timeout: timeout)
            switch r.end {
            case .exited(0): asked = true
            case .exited(126), .exited(127), .signaled, .timedOut, .couldNotStart: continue
            case .exited: return .failed
            }
        }
        return asked ? .passed : .notChecked
    }

    /// Removes check folders left by a crash. Run when the app starts. Folders under ten minutes old are kept,
    /// since `pdctl` may be in the middle of a check.
    public static func cleanLeftovers(_ env: PDEnvironment, olderThan age: TimeInterval = 600) {
        let items = (try? FileManager.default.contentsOfDirectory(at: env.tmpDir, includingPropertiesForKeys: nil)) ?? []
        let cutoff = Date().addingTimeInterval(-age)
        for u in items where u.lastPathComponent.hasPrefix(folderPrefix) && (FileOps.modificationDate(u) ?? .distantPast) < cutoff {
            try? FileManager.default.removeItem(at: u)
        }
    }

    static func probeName() -> String {
        "pd-probe-" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12)
    }

    static func quoted(_ s: String) -> String {
        var out = "\""
        for ch in s.unicodeScalars {
            switch ch {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            default:
                if ch.value < 0x20 || ch.value == 0x7f { out += String(format: "\\u%04X", ch.value) } else { out.unicodeScalars.append(ch) }
            }
        }
        return out + "\""
    }

    static func writeSecure(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw PDError.io("Couldn't create a check file") }
        defer { close(fd) }
        let ok = data.withUnsafeBytes { buf -> Bool in
            var off = 0
            while off < buf.count {
                let n = write(fd, buf.baseAddress!.advanced(by: off), buf.count - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
        guard ok else { throw PDError.io("Couldn't write a check file") }
    }
}

/// A stand-in for the demo and tests. It never runs anything; it records what it was asked and answers
/// `result`, or `.failed` for a table that contains one of `failWhenContaining`.
public final class RecordingCodexCheck: CodexChecking, @unchecked Sendable {
    public struct Call: Sendable, Equatable {
        public var serverText: Data
        public var layer: CodexOtherLayer?
    }
    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _result: CodexCheckResult
    private var _failWhenContaining: [String] = []

    public init(result: CodexCheckResult = .passed) { self._result = result }

    public var result: CodexCheckResult {
        get { lock.withLock { _result } }
        set { lock.withLock { _result = newValue } }
    }
    public var failWhenContaining: [String] {
        get { lock.withLock { _failWhenContaining } }
        set { lock.withLock { _failWhenContaining = newValue } }
    }
    public var calls: [Call] { lock.withLock { _calls } }

    public func check(serverText: Data, layer: CodexOtherLayer?) -> CodexCheckResult {
        lock.withLock {
            _calls.append(Call(serverText: serverText, layer: layer))
            let text = String(decoding: serverText, as: UTF8.self) + String(decoding: layer?.table ?? Data(), as: UTF8.self)
            if _failWhenContaining.contains(where: { text.contains($0) }) { return .failed }
            return _result
        }
    }
}
