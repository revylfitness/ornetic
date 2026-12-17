import Foundation

/// Shell text made only of fixed text and quoted values. Fixed text is a `StaticString`, so the compiler refuses
/// anything built while the app runs; every other value goes in through `word`, which quotes it. A name or a path
/// can therefore never add a line or a command to a script.
struct ShellText {
    private(set) var text = ""
    /// Made empty, and only empty: no starting text can be passed in.
    init() {}
    mutating func fixed(_ literal: StaticString) { text += literal.description }
    mutating func word(_ value: String) { text += value.shellQuoted }
    /// Several quoted values with one space between them.
    mutating func words(_ values: [String]) { text += values.map(\.shellQuoted).joined(separator: " ") }
}

/// Opens Claude Code, Codex or Antigravity for an account in a terminal, and manages `claude-<slug>` /
/// `codex-<name>` shims (§6.6). Secrets are never written to disk: scripts call `pdctl env <slug>` when they run.
///
/// Every script and shim here is built with `ShellText`. `scripts/test.sh` also refuses, in this file, string
/// interpolation, an account's name anywhere but in a quoted value, any change to `ShellText` itself, anything
/// added to finished shell text, and a file written from anything but that text.
public enum Launcher {
    // Keep recognizing commands written before the app was renamed to Ornetic.
    public static let shimMarker = "# profile-deck shim"

    /// The app's own program.
    public static var appProgram: String { Bundle.main.executablePath ?? CommandLine.arguments[0] }

    /// The words scripts use to run pdctl: the link in `~/.local/bin`, or the app's own program with `pdctl` as its
    /// first argument. Without that argument the program would start the app instead of answering.
    public static func pdctlCall(_ env: PDEnvironment, appProgram: String = Launcher.appProgram) -> [String] {
        let link = env.localBin.appendingPathComponent("pdctl")
        if FileOps.exists(link) { return [link.path] }
        // A program that is itself named pdctl already answers as pdctl.
        return URL(fileURLWithPath: appProgram).lastPathComponent == "pdctl" ? [appProgram] : [appProgram, "pdctl"]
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

    /// Whether a working lookup always answers with something. Claude Code and Codex always get their folder
    /// variable set or unset. Antigravity has no such variable, so its answer can be empty.
    static func alwaysAnswers(_ tool: Identity.Tool) -> Bool { tool != .antigravity }

    /// The lines that load an account's environment. The lookup's answer is captured, its exit status is checked,
    /// it must not be empty where a working lookup always answers, and only then is it evaluated. A failed lookup
    /// therefore starts nothing, where it used to start the app's default account.
    static func loadEnvironment(_ s: inout ShellText, _ identity: Identity, env: PDEnvironment, appProgram: String, refusal: StaticString) {
        s.fixed("pd_env=\"$("); s.words(pdctlCall(env, appProgram: appProgram)); s.fixed(" env "); s.word(identity.slug)
        s.fixed(")\" || "); s.fixed(refusal); s.fixed("\n")
        if alwaysAnswers(identity.tool) { s.fixed("[[ -n \"$pd_env\" ]] || "); s.fixed(refusal); s.fixed("\n") }
        s.fixed("eval \"$pd_env\" || exit 1\n")
    }

    /// The script body run in the terminal.
    /// `selfDeleting` adds `rm -f -- "$0"` first, for one-shot `.command` files (the shell keeps
    /// reading the open file after it's unlinked).
    public static func script(for identity: Identity, cwd: URL?, env: PDEnvironment, extraArgs: [String] = [],
                              selfDeleting: Bool = false, appProgram: String = Launcher.appProgram) -> String {
        var s = ShellText()
        s.fixed("#!/bin/zsh -l\n")
        if selfDeleting { s.fixed("rm -f -- \"$0\"\n") }
        if let cwd { s.fixed("cd "); s.word(cwd.path); s.fixed(" || exit 1\n") }
        loadEnvironment(&s, identity, env: env, appProgram: appProgram,
                        refusal: "{ echo 'Ornetic: could not prepare the environment'; exit 1; }")
        // The window title: a fixed format, with the app and the account's name as quoted values.
        s.fixed("printf '\\033]0;%s · %s\\007' "); s.word(identity.tool.appName); s.fixed(" "); s.word(identity.displayName); s.fixed("\n")
        s.fixed("exec "); s.words([command(for: identity, env: env)] + extraArgs); s.fixed("\n")
        return s.text
    }

    /// Writes a one-shot `.command` file (mode 0700) in the app's tmp folder.
    public static func writeCommandFile(_ identity: Identity, cwd: URL?, env: PDEnvironment, extraArgs: [String] = []) throws -> URL {
        try FileOps.ensureDirectory(env.tmpDir, mode: 0o700)
        // The slug goes into the file's name in its plain form (letters, digits, hyphens). A slug read from a
        // damaged list can then neither point the file somewhere else nor put odd characters into the name the
        // terminal is handed. The script inside still asks for the slug as it is.
        let file = env.tmpDir.appendingPathComponent("launch-" + Slug.sanitize(identity.slug) + "-" + Catalog.newID() + ".command")
        try FileOps.atomicWrite(Data(script(for: identity, cwd: cwd, env: env, extraArgs: extraArgs, selfDeleting: true).utf8), to: file, mode: 0o700)
        return file
    }

    /// Writes a one-shot `.command` file and opens it with the chosen terminal.
    @discardableResult
    public static func open(_ identity: Identity, cwd: URL?, env: PDEnvironment, terminalApp: String = "Terminal", extraArgs: [String] = []) throws -> URL {
        let file = try writeCommandFile(identity, cwd: cwd, env: env, extraArgs: extraArgs)
        let r = try Subprocess.run("/usr/bin/open", ["-a", terminalApp, file.path], environment: ProcessInfo.processInfo.environment, timeout: 15)
        guard r.ok else { throw PDError.cliFailed(command: "open -a " + terminalApp, status: r.status, stderr: r.stderr) }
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
        case .claude: return identity.isDefault ? "claude-default" : "claude-" + identity.slug
        case .codex: return identity.isDefault ? "codex-default" : (identity.slug.hasPrefix("codex-") ? identity.slug : "codex-" + identity.slug)
        case .antigravity: return identity.isDefault ? "agy-default" : "agy-" + identity.slug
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

    /// A shim's text. The account's name is not in it: the marker line is fixed text.
    public static func shimText(_ identity: Identity, env: PDEnvironment, appProgram: String = Launcher.appProgram) -> String {
        var s = ShellText()
        s.fixed("#!/bin/zsh\n")
        s.fixed("# profile-deck shim. Remove from Ornetic > Settings.\n")
        loadEnvironment(&s, identity, env: env, appProgram: appProgram,
                        refusal: "{ echo 'Ornetic: could not prepare the environment' >&2; exit 1; }")
        s.fixed("exec "); s.word(command(for: identity, env: env)); s.fixed(" \"$@\"\n")
        return s.text
    }

    public enum ShimState: Equatable, Sendable { case installed, outdated, absent, foreign }

    public static func shimState(_ identity: Identity, env: PDEnvironment) -> ShimState {
        let p = env.localBin.appendingPathComponent(shimName(identity))
        guard FileOps.entryExists(p) else { return .absent }
        guard let text = try? String(contentsOf: p, encoding: .utf8), text.contains(shimMarker) else { return .foreign }
        // A command written in an earlier format still carries the marker, so it is Ornetic's. It reads as
        // outdated, and `installShims` rewrites it in the current format.
        return text == shimText(identity, env: env) ? .installed : .outdated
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
