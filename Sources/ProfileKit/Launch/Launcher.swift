import Foundation

/// Opens Claude Code or Codex for an account in a terminal, and manages `claude-<slug>` / `codex-<name>` shims (§6.6).
/// Secrets are never written to disk: scripts call `pdctl env <slug>` when they run.
public enum Launcher {
    // Keep recognizing commands written before the app was renamed to Ornetic.
    public static let shimMarker = "# profile-deck shim"

    /// Path the scripts use to reach pdctl (the app binary, or its symlink).
    public static func pdctlPath(_ env: PDEnvironment) -> String {
        let link = env.localBin.appendingPathComponent("pdctl")
        if FileOps.exists(link) { return link.path }
        return Bundle.main.executablePath ?? CommandLine.arguments[0]
    }

    public static func claudePath(_ env: PDEnvironment) -> String { env.claudePath?.path ?? "claude" }

    /// The command an account's app starts with.
    public static func command(for identity: Identity, env: PDEnvironment) -> String {
        switch identity.tool {
        case .claude: claudePath(env)
        case .codex: env.codexCommand?.path ?? "codex"
        case .antigravity: env.antigravityCommand?.path ?? "agy"
        }
    }

    /// The script body run in the terminal.
    /// `selfDeleting` adds `rm -f -- "$0"` first, for one-shot `.command` files (the shell keeps
    /// reading the open file after it's unlinked).
    public static func script(for identity: Identity, cwd: URL?, env: PDEnvironment, extraArgs: [String] = [], selfDeleting: Bool = false) -> String {
        var s = "#!/bin/zsh -l\n"
        if selfDeleting { s += "rm -f -- \"$0\"\n" }
        s += "# Opened by Ornetic for \(identity.displayName)\n"
        if let cwd { s += "cd \(cwd.path.shellQuoted) || exit 1\n" }
        s += "eval \"$(\(pdctlPath(env).shellQuoted) env \(identity.slug.shellQuoted))\" || { echo 'Ornetic: could not prepare the environment'; exit 1; }\n"
        s += "printf '\\033]0;\(identity.tool.appName) · %s\\007' \(identity.displayName.shellQuoted)\n"
        s += "exec \(command(for: identity, env: env).shellQuoted)" + extraArgs.map { " " + $0.shellQuoted }.joined() + "\n"
        return s
    }

    /// Writes a one-shot `.command` file (mode 0700) in the app's tmp folder.
    public static func writeCommandFile(_ identity: Identity, cwd: URL?, env: PDEnvironment, extraArgs: [String] = []) throws -> URL {
        try FileOps.ensureDirectory(env.tmpDir, mode: 0o700)
        let file = env.tmpDir.appendingPathComponent("launch-\(identity.slug)-\(Catalog.newID()).command")
        try FileOps.atomicWrite(Data(script(for: identity, cwd: cwd, env: env, extraArgs: extraArgs, selfDeleting: true).utf8), to: file, mode: 0o700)
        return file
    }

    /// Writes a one-shot `.command` file and opens it with the chosen terminal.
    @discardableResult
    public static func open(_ identity: Identity, cwd: URL?, env: PDEnvironment, terminalApp: String = "Terminal", extraArgs: [String] = []) throws -> URL {
        let file = try writeCommandFile(identity, cwd: cwd, env: env, extraArgs: extraArgs)
        let r = try Subprocess.run("/usr/bin/open", ["-a", terminalApp, file.path], environment: ProcessInfo.processInfo.environment, timeout: 15)
        guard r.ok else { throw PDError.cliFailed(command: "open -a \(terminalApp)", status: r.status, stderr: r.stderr) }
        return file
    }

    /// Removes leftover launch scripts older than an hour.
    public static func cleanup(_ env: PDEnvironment) {
        let files = (try? FileManager.default.contentsOfDirectory(at: env.tmpDir, includingPropertiesForKeys: nil)) ?? []
        for f in files where f.lastPathComponent.hasPrefix("launch-") && (FileOps.modificationDate(f) ?? Date()) < Date().addingTimeInterval(-3600) {
            try? FileManager.default.removeItem(at: f)
        }
    }

    // MARK: Shims

    /// `claude-default` / `claude-<slug>`, `codex-default` / `codex-<name>`, or `agy-default` / `agy-<name>`.
    public static func shimName(_ identity: Identity) -> String {
        switch identity.tool {
        case .claude: return identity.isDefault ? "claude-default" : "claude-\(identity.slug)"
        case .codex: return identity.isDefault ? "codex-default" : (identity.slug.hasPrefix("codex-") ? identity.slug : "codex-\(identity.slug)")
        case .antigravity: return identity.isDefault ? "agy-default" : "agy-\(identity.slug)"
        }
    }

    /// The file-name start of one app's commands.
    static func shimPrefix(_ tool: Identity.Tool) -> String {
        switch tool {
        case .claude: "claude-"
        case .codex: "codex-"
        case .antigravity: "agy-"
        }
    }

    public static func shimText(_ identity: Identity, env: PDEnvironment) -> String {
        """
        #!/bin/zsh
        \(shimMarker) for \(identity.displayName). Remove from Ornetic > Settings.
        eval "$(\(pdctlPath(env).shellQuoted) env \(identity.slug.shellQuoted))" || exit 1
        exec \(command(for: identity, env: env).shellQuoted) "$@"

        """
    }

    public enum ShimState: Equatable, Sendable { case installed, outdated, absent, foreign }

    public static func shimState(_ identity: Identity, env: PDEnvironment) -> ShimState {
        let p = env.localBin.appendingPathComponent(shimName(identity))
        guard FileOps.entryExists(p) else { return .absent }
        guard let text = try? String(contentsOf: p, encoding: .utf8), text.contains(shimMarker) else { return .foreign }
        let current = shimText(identity, env: env)
        // A branding-only change to the comment must not turn off the commands switch in Settings.
        let legacy = current.replacingOccurrences(
            of: "\(shimMarker) for \(identity.displayName). Remove from Ornetic > Settings.",
            with: "\(shimMarker) for \(identity.displayName). Remove from Profile Deck > Settings.")
        return text == current || text == legacy ? .installed : .outdated
    }

    /// Installs or refreshes one app's shims (each app has its own Settings switch). Never overwrites a file
    /// Ornetic didn't write, so a name already taken (such as `codex-code-mode-host`) is skipped.
    public static func installShims(_ identities: [Identity], env: PDEnvironment, tool: Identity.Tool = .claude) throws -> [String] {
        try FileOps.ensureDirectory(env.localBin)
        var done: [String] = []
        for i in identities where i.tool == tool {
            let p = env.localBin.appendingPathComponent(shimName(i))
            switch shimState(i, env: env) {
            case .foreign: continue
            case .installed: done.append(p.path)
            case .absent, .outdated:
                try Data(shimText(i, env: env).utf8).write(to: p, options: .atomic)
                chmod(p.path, 0o755)
                done.append(p.path)
            }
        }
        return done
    }

    /// Removes one account's command, if Ornetic wrote it (used when the account is removed).
    @discardableResult
    public static func removeShim(_ identity: Identity, env: PDEnvironment) -> Bool {
        let p = env.localBin.appendingPathComponent(shimName(identity))
        guard !FileOps.isSymlink(p), let t = try? String(contentsOf: p, encoding: .utf8), t.contains(shimMarker) else { return false }
        return (try? FileManager.default.removeItem(at: p)) != nil
    }

    /// Removes one app's Ornetic shims (both apps' when `tool` is nil), including ones for accounts that no
    /// longer exist. Only files carrying the marker are removed.
    public static func removeShims(env: PDEnvironment, tool: Identity.Tool? = .claude) -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(at: env.localBin, includingPropertiesForKeys: nil)) ?? []
        let prefixes = tool.map { [shimPrefix($0)] } ?? Identity.Tool.allCases.map(shimPrefix)
        var removed: [String] = []
        for f in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where prefixes.contains(where: { f.lastPathComponent.hasPrefix($0) }) {
            guard let t = try? String(contentsOf: f, encoding: .utf8), t.contains(shimMarker) else { continue }
            if (try? FileManager.default.removeItem(at: f)) != nil { removed.append(f.path) }
        }
        return removed
    }
}
