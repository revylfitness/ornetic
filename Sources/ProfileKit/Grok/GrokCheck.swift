import Darwin
import Foundation

/// Asks Grok Build itself whether it can read a server table before Ornetic writes it.
public protocol GrokChecking: Sendable {
    func check(name: String, serverText: Data) -> CodexCheckResult
}

/// For reading only (the scan): never starts Grok Build.
public struct NoGrokCheck: GrokChecking {
    public init() {}
    public func check(name: String, serverText: Data) -> CodexCheckResult { .notChecked }
}

/// The real pre-check: runs `grok mcp disable -- <name>` against a throwaway `GROK_HOME` holding only
/// the candidate server table. Uses `Subprocess.runStatusOnly` so output is completely discarded.
public struct GrokCheck: GrokChecking {
    public var command: URL?
    public var tmpDir: URL
    public var timeout: TimeInterval

    public init(command: URL?, tmpDir: URL, timeout: TimeInterval = 30) {
        self.command = command
        self.tmpDir = tmpDir
        self.timeout = timeout
    }

    public init(env: PDEnvironment) {
        self.init(command: env.grokCommand, tmpDir: env.tmpDir)
    }

    static let folderPrefix = "grok-check-"

    public func check(name: String, serverText: Data) -> CodexCheckResult {
        guard let command else { return .notChecked }
        guard GrokServer.validName(name) else { return .failed }
        let dir = tmpDir.appendingPathComponent(Self.folderPrefix + UUID().uuidString.lowercased())
        do {
            try FileOps.ensureDirectory(tmpDir, mode: 0o700)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch { return .notChecked }
        defer { try? FileManager.default.removeItem(at: dir) }

        let home = URL(fileURLWithPath: FileOps.realPath(dir))
        let xdg = home.appendingPathComponent("xdg")
        var config = Data("[mcp_servers]\n\n".utf8)
        config.append(serverText)
        if config.last != UInt8(ascii: "\n") { config.append(Data("\n".utf8)) }
        do {
            try FileOps.ensureDirectory(xdg, mode: 0o700)
            try Self.writeSecure(config, to: home.appendingPathComponent("config.toml"))
        } catch { return .notChecked }

        let environment = [
            "HOME": home.path,
            "GROK_HOME": home.path,
            "XDG_CONFIG_HOME": xdg.path,
            "PATH": "/usr/bin:/bin",
            "NO_COLOR": "1",
            "DISABLE_AUTOUPDATER": "1",
            "DO_NOT_TRACK": "1",
        ]
        let r = Subprocess.runStatusOnly(command.path, ["mcp", "disable", "--", name],
                                         environment: environment, cwd: home.path, timeout: timeout)
        switch r.end {
        case .exited(0): return .passed
        case .exited(126), .exited(127), .signaled, .timedOut, .couldNotStart: return .notChecked
        case .exited: return .failed
        }
    }

    /// Removes leftover check folders older than `age` (default 10 minutes).
    public static func cleanLeftovers(_ env: PDEnvironment, olderThan age: TimeInterval = 600) {
        let items = (try? FileManager.default.contentsOfDirectory(at: env.tmpDir, includingPropertiesForKeys: nil)) ?? []
        let cutoff = Date().addingTimeInterval(-age)
        for u in items where u.lastPathComponent.hasPrefix(folderPrefix) && (FileOps.modificationDate(u) ?? .distantPast) < cutoff {
            try? FileManager.default.removeItem(at: u)
        }
    }

    static func writeSecure(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PDError.io("Couldn't create a check file") }
        defer { close(fd) }
        let ok = data.withUnsafeBytes { buf -> Bool in
            guard let base = buf.baseAddress else { return true }
            var off = 0
            while off < buf.count {
                let n = write(fd, base.advanced(by: off), buf.count - off)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                off += n
            }
            return true
        }
        guard ok else { throw PDError.io("Couldn't write a check file") }
    }
}

/// Stand-in for the demo and tests. Never spawns a process; records every check call.
public final class RecordingGrokCheck: GrokChecking, @unchecked Sendable {
    public struct Call: Sendable, Equatable {
        public var name: String
        public var serverText: Data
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

    public func check(name: String, serverText: Data) -> CodexCheckResult {
        lock.withLock {
            _calls.append(Call(name: name, serverText: serverText))
            let text = String(decoding: serverText, as: UTF8.self)
            if _failWhenContaining.contains(where: { text.contains($0) }) { return .failed }
            return _result
        }
    }
}
