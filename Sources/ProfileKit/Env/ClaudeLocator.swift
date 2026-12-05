import Foundation

/// Finds the `claude` executable the way the user's interactive shell would.
/// GUI apps don't inherit the shell PATH, and `zsh -lc` skips `.zshrc`, so we
/// ask an interactive login shell and parse its answer between markers.
public enum ClaudeLocator {
    public struct Found: Sendable, Equatable {
        public var claude: URL
        public var path: String
    }

    public static func locate(home: URL, cached: AppSettings? = nil) -> Found? {
        let fm = FileManager.default
        if let c = cached?.cachedClaudePath, let p = cached?.cachedPATH, fm.isExecutableFile(atPath: c) {
            return Found(claude: URL(fileURLWithPath: c), path: p)
        }
        if let viaShell = askShell(home: home) { return viaShell }
        let fallbackPATH = PDEnvironment(home: home).childPATH
        for c in fallbacks(home: home) where fm.isExecutableFile(atPath: c.path) {
            return Found(claude: c, path: fallbackPATH)
        }
        return nil
    }

    public static func fallbacks(home: URL) -> [URL] {
        [
            home.appendingPathComponent(".local/bin/claude"),
            home.appendingPathComponent(".claude/local/claude"),
            URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
            URL(fileURLWithPath: "/usr/local/bin/claude"),
        ]
    }

    static let begin = "__PD_BEGIN__", sep = "__PD_SEP__", end = "__PD_END__"

    public static func askShell(home: URL, shell: String = "/bin/zsh") -> Found? {
        let script = "printf '\(begin)%s\(sep)%s\(end)' \"$(command -v claude)\" \"$PATH\""
        let env = ["HOME": home.path, "USER": NSUserName(), "LOGNAME": NSUserName(), "TERM": "dumb", "SHELL": shell,
                   "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        guard let r = try? Subprocess.run(shell, ["-ilc", script], environment: env, cwd: home.path, timeout: 8) else { return nil }
        return parse(r.stdout)
    }

    public static func parse(_ output: String) -> Found? {
        guard let b = output.range(of: begin), let s = output.range(of: sep, range: b.upperBound..<output.endIndex),
              let e = output.range(of: end, range: s.upperBound..<output.endIndex) else { return nil }
        let claude = String(output[b.upperBound..<s.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let path = String(output[s.upperBound..<e.lowerBound])
        guard claude.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: claude) else { return nil }
        return Found(claude: URL(fileURLWithPath: claude), path: path)
    }
}
