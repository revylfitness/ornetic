import Foundation
import Testing
@testable import ProfileKit

/// M5: launch scripts and shims, run for real against stand-ins: a `pdctl` that answers the way `EnvHelper` does
/// (or fails, or answers nothing) and a CLI that writes down how it was started.
@Suite struct LaunchTests {
    struct Rig {
        let home: TestHome
        let env: PDEnvironment
        let marker: URL
        let pdctlArgs: URL
        /// A stand-in for the app's own program, for scripts written when the `pdctl` link is missing.
        let program: URL
        /// Written if the program stand-in is ever called without `pdctl` first: the real program would start the app.
        let appStarted: URL
        /// The stand-in CLI's working folder and arguments, byte for byte (the marker is one value per line).
        let rawFolder: URL
        let rawArgs: URL
        /// Must never appear: `Hostile` text creates it if any of it reaches a shell outside a quoted value.
        let canary: URL
    }

    /// What the stand-in does when a script asks it for an account's environment.
    enum Lookup: Sendable { case answers, fails, failsAfterAnswering, answersNothing }

    /// Text that runs `touch $PD_CANARY` if any of it reaches a shell outside a quoted value.
    enum Hostile: String, CaseIterable, Sendable {
        case lineBreak, quote, doubleQuote, substitution, backtick

        var text: String {
            switch self {
            case .lineBreak: "two\ntouch $PD_CANARY\n#"
            case .quote: "two'; touch $PD_CANARY; echo '"
            case .doubleQuote: "two\"; touch $PD_CANARY; echo \""
            case .substitution: "two $(touch $PD_CANARY)"
            case .backtick: "two `touch $PD_CANARY`"
            }
        }
    }

    /// A stand-in `pdctl` in ~/.local/bin (left out with `link: false`), a stand-in for the app's own program, and a
    /// stand-in CLI for the account's app that records its environment, working folder and arguments.
    /// With `inside`, all three sit under a folder of that name, so that name is part of every path a script holds.
    func rig(for identity: Identity, home h: TestHome, extraExports: [(String, String)] = [],
             lookup: Lookup = .answers, link: Bool = true, inside: String? = nil) throws -> Rig {
        let base = inside.map { h.root.appendingPathComponent($0) } ?? h.root
        var env = h.env
        if inside != nil { env.home = base }
        let marker = h.root.appendingPathComponent("marker.txt")
        let pdctlArgs = h.root.appendingPathComponent("pdctl-args.txt")
        let appStarted = h.root.appendingPathComponent("app-started.txt")
        let rawFolder = h.root.appendingPathComponent("raw-folder.txt")
        let rawArgs = h.root.appendingPathComponent("raw-args.bin")
        var result = EnvHelper.environment(for: identity, catalog: nil, store: MemorySecretStore())
        result.exports += extraExports
        let exports = EnvHelper.shellText(result, identity: identity)
        let record = "printf '%s\\n' \"$*\" > \(pdctlArgs.path.shellQuoted)\n"
        let answer: String
        switch lookup {
        case .answers: answer = "cat <<'PDEOF'\n\(exports)PDEOF\n"
        case .fails: answer = "exit 1\n"
        case .failsAfterAnswering: answer = "cat <<'PDEOF'\n\(exports)PDEOF\nexit 1\n"
        case .answersNothing: answer = "exit 0\n"
        }
        if link {
            try FileOps.ensureDirectory(env.localBin)
            try executable("#!/bin/sh\n" + record + answer, at: env.localBin.appendingPathComponent("pdctl"))
        }
        // The path has a space in it, as the app's own path can.
        let program = base.appendingPathComponent("Stand In.app/Contents/MacOS/ProfileDeck")
        try FileOps.ensureDirectory(program.deletingLastPathComponent())
        try executable("#!/bin/sh\n" + record + "[ \"$1\" = pdctl ] || { : > \(appStarted.path.shellQuoted); exit 0; }\n" + answer, at: program)
        let cli = base.appendingPathComponent("fake-claude")
        try executable("""
        #!/bin/sh
        pwd -P > \(rawFolder.path.shellQuoted)
        printf '%s\\0' "$@" > \(rawArgs.path.shellQuoted)
        { echo "dir=${CLAUDE_CONFIG_DIR-<unset>}"; echo "codex=${CODEX_HOME-<unset>}"; echo "grok=${GROK_HOME-<unset>}"; echo "pwd=$(pwd -P)"; echo "args=$*"; echo "x=${PD_X-}"; } > \(marker.path.shellQuoted)

        """, at: cli)
        env.claudePath = cli
        env.codexCommand = cli
        env.grokCommand = cli
        env.antigravityCommand = cli
        return Rig(home: h, env: env, marker: marker, pdctlArgs: pdctlArgs, program: program, appStarted: appStarted,
                   rawFolder: rawFolder, rawArgs: rawArgs, canary: h.root.appendingPathComponent("canary"))
    }

    func executable(_ text: String, at url: URL) throws {
        try Data(text.utf8).write(to: url)
        chmod(url.path, 0o755)
    }

    /// Writes a script's text where it can be run.
    func file(_ text: String, _ name: String, in h: TestHome) throws -> URL {
        let url = h.root.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        chmod(url.path, 0o700)
        return url
    }

    /// An account of one app that is not the app's default.
    func account(_ tool: Identity.Tool, in h: TestHome, name: String = "work") -> Identity {
        Identity(slug: "work", dir: h.root.appendingPathComponent("work"), isDefault: false, displayName: name, tool: tool)
    }

    struct Outcome { let status: Int32; let output: String }

    /// Runs a script under `/bin/zsh -f` (no startup files of the user's) in `folder`, and returns its exit status
    /// with everything it printed, standard output and standard error together.
    func outcome(_ path: String, _ args: [String] = [], in folder: URL? = nil, canary: URL? = nil) throws -> Outcome {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-f", path] + args // -f: don't read the user's zsh startup files
        var environment = ["PATH": "/usr/bin:/bin", "HOME": NSTemporaryDirectory(), "CLAUDE_CONFIG_DIR": "/should/be/replaced"]
        if let canary { environment["PD_CANARY"] = canary.path }
        p.environment = environment
        p.currentDirectoryURL = folder ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return Outcome(status: p.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }

    func run(_ path: String, _ args: [String] = []) throws -> Int32 { try outcome(path, args).status }

    /// A script with every quoted value replaced by `Q`: what is left is the text a shell reads as commands.
    func skeleton(_ script: String) throws -> String {
        let quoted = try NSRegularExpression(pattern: #"'[^']*'(\\''[^']*')*"#)
        return quoted.stringByReplacingMatches(in: script, range: NSRange(script.startIndex..., in: script), withTemplate: "Q")
    }

    func waitForMarker(_ url: URL, seconds: Double) -> [String: String]? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let t = try? String(contentsOf: url, encoding: .utf8), t.contains("x=") {
                var out: [String: String] = [:]
                for line in t.split(separator: "\n") {
                    if let eq = line.firstIndex(of: "=") { out[String(line[..<eq])] = String(line[line.index(after: eq)...]) }
                }
                return out
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return nil
    }

    @Test func commandFileLaunchesWithProfileEnvAndDeletesItself() throws {
        let h = try TestHome()
        let two = try h.makeProfile("two")
        let r = try rig(for: two, home: h, extraExports: [("PD_X", "it's $ok")])
        let cwd = h.root.appendingPathComponent("my project")
        try FileOps.ensureDirectory(cwd)
        let file = try Launcher.writeCommandFile(two, cwd: cwd, env: r.env, extraArgs: ["--resume", "a b"])
        #expect(((try FileManager.default.attributesOfItem(atPath: file.path))[.posixPermissions] as? Int) == 0o700)
        #expect(try run(file.path) == 0)
        let m = try #require(waitForMarker(r.marker, seconds: 10))
        #expect(m["dir"] == two.dir.path)
        #expect(m["pwd"] == FileOps.realPath(cwd))
        #expect(m["args"] == "--resume a b")
        #expect(m["x"] == "it's $ok")
        #expect(!FileOps.exists(file)) // removed itself before exec
        #expect((try? String(contentsOf: r.pdctlArgs, encoding: .utf8)) == "env two\n")
    }

    @Test func defaultProfileUnsetsConfigDir() throws {
        let h = try TestHome()
        let r = try rig(for: h.defaultIdentity, home: h)
        let file = try Launcher.writeCommandFile(h.defaultIdentity, cwd: nil, env: r.env)
        #expect(try run(file.path) == 0)
        let m = try #require(waitForMarker(r.marker, seconds: 10))
        #expect(m["dir"] == "<unset>")
    }

    @Test func shimPassesSyntaxCheckAndProducesSameMarker() throws {
        let h = try TestHome()
        let two = try h.makeProfile("two")
        let r = try rig(for: two, home: h)
        _ = try Launcher.installShims([two], env: r.env)
        let shim = r.env.localBin.appendingPathComponent("claude-two")
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/bin/zsh")
        check.arguments = ["-n", shim.path]
        try check.run(); check.waitUntilExit()
        #expect(check.terminationStatus == 0)
        #expect(try run(shim.path, ["-p", "hello world"]) == 0)
        let m = try #require(waitForMarker(r.marker, seconds: 10))
        #expect(m["dir"] == two.dir.path)
        #expect(m["args"] == "-p hello world")
    }

    // MARK: A failed lookup

    static let failures: [Lookup] = [.fails, .failsAfterAnswering]

    @Test(arguments: Identity.Tool.allCases, LaunchTests.failures)
    func aFailedLookupStartsNothing(_ tool: Identity.Tool, _ lookup: Lookup) throws {
        let h = try TestHome()
        let work = account(tool, in: h)
        let r = try rig(for: work, home: h, lookup: lookup)
        let forms = [("script", Launcher.script(for: work, cwd: nil, env: r.env)), ("shim", Launcher.shimText(work, env: r.env))]
        for (name, text) in forms {
            try? FileManager.default.removeItem(at: r.pdctlArgs)
            let o = try outcome(file(text, name, in: h).path)
            #expect(o.status == 1, "\(name)")
            #expect(o.output.contains("Ornetic: could not prepare the environment"), "\(name): \(o.output)")
            #expect((try? String(contentsOf: r.pdctlArgs, encoding: .utf8)) == "env work\n", "\(name): the lookup was asked")
            #expect(!FileOps.entryExists(r.marker), "\(name): the app's command must not start")
        }
    }

    /// The same refusal when there is no `pdctl` link and the lookup is the app's own program asked as `pdctl`.
    @Test(arguments: Identity.Tool.allCases, LaunchTests.failures)
    func aFailedLookupStartsNothingWithoutTheLink(_ tool: Identity.Tool, _ lookup: Lookup) throws {
        let h = try TestHome()
        let work = account(tool, in: h)
        let r = try rig(for: work, home: h, lookup: lookup, link: false)
        let forms = [("script", Launcher.script(for: work, cwd: nil, env: r.env, appProgram: r.program.path)),
                     ("shim", Launcher.shimText(work, env: r.env, appProgram: r.program.path))]
        for (name, text) in forms {
            try? FileManager.default.removeItem(at: r.pdctlArgs)
            let o = try outcome(file(text, name, in: h).path)
            #expect(o.status == 1, "\(name)")
            #expect(o.output.contains("Ornetic: could not prepare the environment"), "\(name): \(o.output)")
            #expect((try? String(contentsOf: r.pdctlArgs, encoding: .utf8)) == "pdctl env work\n", "\(name): the lookup was asked")
            #expect(!FileOps.entryExists(r.appStarted), "\(name): the program was called without pdctl first")
            #expect(!FileOps.entryExists(r.marker), "\(name): the app's command must not start")
        }
    }

    // MARK: An empty answer

    /// The empty-answer check, again without the `pdctl` link.
    @Test(arguments: [Identity.Tool.claude, .codex])
    func anEmptyAnswerStartsNothingWithoutTheLink(_ tool: Identity.Tool) throws {
        let h = try TestHome()
        let work = account(tool, in: h)
        let r = try rig(for: work, home: h, lookup: .answersNothing, link: false)
        let forms = [("script", Launcher.script(for: work, cwd: nil, env: r.env, appProgram: r.program.path)),
                     ("shim", Launcher.shimText(work, env: r.env, appProgram: r.program.path))]
        for (name, text) in forms {
            try? FileManager.default.removeItem(at: r.pdctlArgs)
            let o = try outcome(file(text, name, in: h).path)
            #expect(o.status == 1, "\(name)")
            #expect(o.output.contains("Ornetic: could not prepare the environment"), "\(name): \(o.output)")
            #expect((try? String(contentsOf: r.pdctlArgs, encoding: .utf8)) == "pdctl env work\n", "\(name): the lookup was asked")
            #expect(!FileOps.entryExists(r.appStarted), "\(name): the program was called without pdctl first")
            #expect(!FileOps.entryExists(r.marker), "\(name): the app's command must not start")
        }
    }

    /// A working lookup for Claude Code or Codex always sets or unsets the app's folder variable, so an empty
    /// answer there means the lookup did not work. Antigravity has no such variable.
    @Test(arguments: Identity.Tool.allCases)
    func anEmptyAnswerStartsNothingExceptForAntigravity(_ tool: Identity.Tool) throws {
        let h = try TestHome()
        let work = account(tool, in: h)
        let r = try rig(for: work, home: h, lookup: .answersNothing)
        let forms = [("script", Launcher.script(for: work, cwd: nil, env: r.env)), ("shim", Launcher.shimText(work, env: r.env))]
        for (name, text) in forms {
            try? FileManager.default.removeItem(at: r.marker)
            let o = try outcome(file(text, name, in: h).path)
            if tool == .antigravity {
                #expect(o.status == 0, "\(name): \(o.output)")
                #expect(FileOps.exists(r.marker), "\(name): an empty answer is a valid one for Antigravity")
            } else {
                #expect(o.status == 1, "\(name)")
                #expect(o.output.contains("Ornetic: could not prepare the environment"), "\(name): \(o.output)")
                #expect(!FileOps.entryExists(r.marker), "\(name): the app's command must not start")
            }
        }
    }

    /// The reason the empty-answer check is safe: the real answer is never empty for Claude Code or Codex, for a
    /// default account or any other. If this stops holding, the check would refuse every launch.
    @Test(arguments: [Identity.Tool.claude, .codex], [true, false])
    func aWorkingLookupAlwaysAnswersForClaudeCodeAndCodex(_ tool: Identity.Tool, _ isDefault: Bool) throws {
        let h = try TestHome()
        let i = Identity(slug: isDefault ? "default" : "work", dir: h.root.appendingPathComponent("work"),
                         isDefault: isDefault, displayName: "Work", tool: tool)
        let answer = EnvHelper.shellText(EnvHelper.environment(for: i, catalog: nil, store: MemorySecretStore()), identity: i)
        #expect(!answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(Launcher.script(for: i, cwd: nil, env: h.env).contains("[[ -n \"$pd_env\" ]] || "))
        #expect(Launcher.shimText(i, env: h.env).contains("[[ -n \"$pd_env\" ]] || "))
    }

    @Test func antigravityIsNotAskedForANonEmptyAnswer() throws {
        let h = try TestHome()
        let i = account(.antigravity, in: h)
        let answer = EnvHelper.shellText(EnvHelper.environment(for: i, catalog: nil, store: MemorySecretStore()), identity: i)
        #expect(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "the valid answer this exception exists for")
        #expect(!Launcher.script(for: i, cwd: nil, env: h.env).contains("-n \"$pd_env\""))
        #expect(!Launcher.shimText(i, env: h.env).contains("-n \"$pd_env\""))
    }

    // MARK: A name, a folder or an argument that tries to add shell lines

    @Test(arguments: Hostile.allCases)
    func aNameAFolderOrAnArgumentRunsNothingExtra(_ hostile: Hostile) throws {
        let h = try TestHome()
        let plain = try h.makeProfile("two")
        var two = plain
        two.displayName = hostile.text
        two.slug = hostile.text
        let r = try rig(for: two, home: h)
        let folder = h.root.appendingPathComponent(hostile.text)
        try FileOps.ensureDirectory(folder)

        let text = Launcher.script(for: two, cwd: folder, env: r.env, extraArgs: ["--resume", hostile.text])
        let o = try outcome(file(text, "script", in: h).path, in: h.root, canary: r.canary)
        #expect(o.status == 0, "\(o.output)")
        #expect(!FileOps.entryExists(r.canary), "something in the script ran as a command")
        let m = try #require(waitForMarker(r.marker, seconds: 10))
        #expect(m["dir"] == two.dir.path)
        #expect(try String(contentsOf: r.rawFolder, encoding: .utf8) == FileOps.realPath(folder) + "\n")
        #expect(try String(contentsOf: r.rawArgs, encoding: .utf8) == "--resume\0" + hostile.text + "\0")
        #expect(try String(contentsOf: r.pdctlArgs, encoding: .utf8) == "env " + hostile.text + "\n")
        // The window title carries the name as plain text.
        #expect(o.output.contains("\u{1B}]0;Claude · " + hostile.text + "\u{07}"))

        // Outside its quoted values, the script is the same text as one written for an ordinary account.
        let ordinary = Launcher.script(for: plain, cwd: h.root, env: r.env, extraArgs: ["--resume", "x"])
        #expect(try skeleton(text) == skeleton(ordinary))
        #expect(try !skeleton(text).contains("PD_CANARY"))
        #expect(try skeleton(text).split(separator: "\n").count == 7)
    }

    @Test(arguments: Hostile.allCases)
    func aShimHoldsNoNameAndPassesArgumentsAsTheyAre(_ hostile: Hostile) throws {
        let h = try TestHome()
        let plain = try h.makeProfile("two")
        var two = plain
        two.displayName = hostile.text
        let r = try rig(for: two, home: h)
        let text = Launcher.shimText(two, env: r.env)
        #expect(text == Launcher.shimText(plain, env: r.env), "the name is not part of a shim")
        #expect(!text.contains("PD_CANARY"))

        // A hostile slug stays one quoted value.
        var odd = two
        odd.slug = hostile.text
        let oddText = Launcher.shimText(odd, env: r.env)
        #expect(try skeleton(oddText) == skeleton(text))
        let o = try outcome(file(oddText, "shim", in: h).path, ["-p", hostile.text], in: h.root, canary: r.canary)
        #expect(o.status == 0, "\(o.output)")
        #expect(!FileOps.entryExists(r.canary), "something in the shim ran as a command")
        #expect(try String(contentsOf: r.rawArgs, encoding: .utf8) == "-p\0" + hostile.text + "\0")
        #expect(try String(contentsOf: r.pdctlArgs, encoding: .utf8) == "env " + hostile.text + "\n")
    }

    // MARK: A path to a program that tries to add shell lines

    /// The paths a script holds are values too: the `pdctl` link or the app's own program, and the account's app.
    /// Here each of them runs through a folder with a hostile name.
    @Test(arguments: Hostile.allCases, [true, false])
    func aPathToAProgramRunsNothingExtra(_ hostile: Hostile, _ link: Bool) throws {
        let h = try TestHome()
        let two = try h.makeProfile("two")
        let r = try rig(for: two, home: h, link: link, inside: hostile.text)
        let plain = try rig(for: two, home: try TestHome(), link: link)
        #expect(Launcher.pdctlCall(r.env, appProgram: r.program.path).allSatisfy { $0 == "pdctl" || $0.contains(hostile.text) })
        #expect(Launcher.command(for: two, env: r.env).contains(hostile.text))
        let forms = [("script", Launcher.script(for: two, cwd: nil, env: r.env, appProgram: r.program.path),
                      Launcher.script(for: two, cwd: nil, env: plain.env, appProgram: plain.program.path)),
                     ("shim", Launcher.shimText(two, env: r.env, appProgram: r.program.path),
                      Launcher.shimText(two, env: plain.env, appProgram: plain.program.path))]
        for (name, text, ordinary) in forms {
            try? FileManager.default.removeItem(at: r.marker)
            try? FileManager.default.removeItem(at: r.pdctlArgs)
            let o = try outcome(file(text, name, in: h).path, in: h.root, canary: r.canary)
            #expect(o.status == 0, "\(name): \(o.output)")
            #expect(!FileOps.entryExists(r.canary), "\(name): something in a path ran as a command")
            #expect((try? String(contentsOf: r.pdctlArgs, encoding: .utf8)) == (link ? "env two\n" : "pdctl env two\n"), "\(name)")
            #expect(!FileOps.entryExists(r.appStarted), "\(name): the program was called without pdctl first")
            let m = try #require(waitForMarker(r.marker, seconds: 10), "\(name)")
            #expect(m["dir"] == two.dir.path, "\(name)")
            // Outside its quoted values, the text is the same as one written with ordinary paths.
            #expect(try skeleton(text) == skeleton(ordinary), "\(name)")
            #expect(try !skeleton(text).contains("PD_CANARY"), "\(name)")
        }
    }

    // MARK: The command file's own name

    static let oddSlugs: [String] = Hostile.allCases.map(\.text) + ["../../outside", "a/b", ""]

    /// A slug read from a damaged list goes into the file's name only in its plain form. It can neither move the
    /// file out of the app's tmp folder nor put odd characters into the name the terminal is handed.
    @Test(arguments: LaunchTests.oddSlugs)
    func aSlugCannotMoveOrRenameTheCommandFile(_ slug: String) throws {
        let h = try TestHome()
        var two = try h.makeProfile("two")
        two.slug = slug
        let r = try rig(for: two, home: h)
        let file = try Launcher.writeCommandFile(two, cwd: nil, env: r.env)
        let name = file.lastPathComponent
        #expect(try FileManager.default.contentsOfDirectory(atPath: r.env.tmpDir.path) == [name], "the one new file sits in the tmp folder itself")
        #expect(name.hasPrefix("launch-") && name.hasSuffix(".command"))
        let plainCharacters = Set("abcdefghijklmnopqrstuvwxyz0123456789-.")
        #expect(name.allSatisfy(plainCharacters.contains), "\(name)")
        let o = try outcome(file.path, in: h.root, canary: r.canary)
        #expect(o.status == 0, "\(o.output)")
        #expect(!FileOps.entryExists(r.canary), "something in the script ran as a command")
        _ = try #require(waitForMarker(r.marker, seconds: 10))
        // The script inside still asks for the slug as it is.
        #expect(try String(contentsOf: r.pdctlArgs, encoding: .utf8) == "env " + slug + "\n")
        #expect(!FileOps.entryExists(file), "removed itself")
    }

    // MARK: Without the pdctl link

    @Test func pdctlIsTheLinkOrTheProgramAskedAsPdctl() throws {
        let h = try TestHome()
        let program = "/Applications/Ornetic.app/Contents/MacOS/ProfileDeck"
        #expect(Launcher.pdctlCall(h.env, appProgram: program) == [program, "pdctl"])
        #expect(Launcher.pdctlCall(h.env, appProgram: "/somewhere/pdctl") == ["/somewhere/pdctl"], "already answers as pdctl")
        try FileOps.ensureDirectory(h.env.localBin)
        let link = h.env.localBin.appendingPathComponent("pdctl")
        try Data().write(to: link)
        #expect(Launcher.pdctlCall(h.env, appProgram: program) == [link.path])
    }

    /// The program on its own would start the app. Scripts written without the link ask it as `pdctl`.
    @Test(arguments: Identity.Tool.allCases)
    func withoutTheLinkTheProgramIsAskedAsPdctl(_ tool: Identity.Tool) throws {
        let h = try TestHome()
        let work = account(tool, in: h)
        let r = try rig(for: work, home: h, link: false)
        let forms = [("script", Launcher.script(for: work, cwd: nil, env: r.env, appProgram: r.program.path)),
                     ("shim", Launcher.shimText(work, env: r.env, appProgram: r.program.path))]
        for (name, text) in forms {
            try? FileManager.default.removeItem(at: r.marker)
            try? FileManager.default.removeItem(at: r.pdctlArgs)
            let o = try outcome(file(text, name, in: h).path)
            #expect(o.status == 0, "\(name): \(o.output)")
            #expect((try? String(contentsOf: r.pdctlArgs, encoding: .utf8)) == "pdctl env work\n", "\(name)")
            #expect(!FileOps.entryExists(r.appStarted), "\(name): the program was called without pdctl first")
            let m = try #require(waitForMarker(r.marker, seconds: 10), "\(name)")
            if tool == .codex { #expect(m["codex"] == work.dir.path, "\(name)") }
        }
    }

    // MARK: A command written by an earlier version

    @Test func aCommandInTheOldFormIsRewrittenAndThenRefusesAFailedLookup() throws {
        let h = try TestHome()
        let two = try h.makeProfile("two")
        let r = try rig(for: two, home: h, lookup: .fails)
        let shim = r.env.localBin.appendingPathComponent("claude-two")
        let pdctl = r.env.localBin.appendingPathComponent("pdctl").path
        let old = "#!/bin/zsh\n# profile-deck shim for two. Remove from Ornetic > Settings.\n"
            + "eval \"$(" + pdctl.shellQuoted + " env 'two')\" || exit 1\nexec " + Launcher.claudePath(r.env).shellQuoted + " \"$@\"\n"
        try executable(old, at: shim)
        #expect(Launcher.shimState(two, env: r.env) == .outdated, "still Ornetic's, never someone else's file")
        #expect(try Launcher.installShims([two], env: r.env) == [shim.path])
        #expect(try String(contentsOf: shim, encoding: .utf8) == Launcher.shimText(two, env: r.env))
        #expect(((try FileManager.default.attributesOfItem(atPath: shim.path))[.posixPermissions] as? Int) == 0o755)
        let o = try outcome(shim.path)
        #expect(o.status == 1)
        #expect(!FileOps.entryExists(r.marker))
    }

    // MARK: A login in Terminal

    /// Everything a login script can reach for, as stand-ins that write down how they were started: the app's own
    /// program (the last check), the agreed tool, the `pdctl` link, and the tool the general script would start.
    struct LoginRig {
        let home: TestHome
        let env: PDEnvironment
        var launch: Launcher.LoginLaunch
        /// What the account's folder variable must hold when the tool starts. Nil for a default account, whose
        /// variable must not be there at all.
        let folder: String?
        let program: URL
        let gateStarts: URL
        let toolStarts: URL
        /// Written if the `pdctl` link in ~/.local/bin is ever run.
        let linkUsed: URL
        /// Written if the tool the settings name is run in place of the agreed one.
        let otherToolUsed: URL
        /// Must never appear: `Hostile` text creates it if any of it reaches a shell outside a quoted value.
        let canary: URL
        /// Where the shell looks for your startup files, so a test can write one and yours are never read.
        let startup: URL
    }

    /// One start of a stand-in, as it wrote it down: the path it was started by, its arguments, and the three
    /// folder variables as it saw them, nil when a variable was not there at all.
    struct Start: Equatable {
        var program: String
        var words: [String]
        var claudeFolder: String?
        var codexFolder: String?
        var grokFolder: String?

        func folder(_ tool: Identity.Tool) -> String? {
            switch tool {
            case .codex: codexFolder
            case .grok: grokFolder
            case .claude, .antigravity: claudeFolder
            }
        }
    }

    static let accountChanged = "Ornetic: this account changed. Nothing was started.\n"

    /// The variable's name is spelled out here, so a wrong name in the script cannot agree with itself.
    func variable(_ tool: Identity.Tool) -> String {
        switch tool {
        case .codex: "CODEX_HOME"
        case .grok: "GROK_HOME"
        case .claude, .antigravity: "CLAUDE_CONFIG_DIR"
        }
    }

    func title(_ tool: Identity.Tool, _ name: String = "Work") -> String { "\u{1B}]0;" + tool.appName + " · " + name + "\u{07}" }

    func mode(_ url: URL) throws -> Int? { (try FileManager.default.attributesOfItem(atPath: url.path))[.posixPermissions] as? Int }

    /// A stand-in that adds one record to `record` each time it runs: every value ends with a zero byte, and the
    /// number of arguments comes before them, so no argument can pass for two.
    func recorder(_ record: URL, then rest: String = "") -> String {
        "#!/bin/sh\nprintf '%s\\0' \"$0\" \"$#\" \"$@\" \"${CLAUDE_CONFIG_DIR+set}\" \"${CLAUDE_CONFIG_DIR-}\" \"${CODEX_HOME+set}\" \"${CODEX_HOME-}\" \"${GROK_HOME+set}\" \"${GROK_HOME-}\" >> "
            + record.path.shellQuoted + "\n" + rest
    }

    func starts(_ record: URL) throws -> [Start] {
        guard let data = FileManager.default.contents(atPath: record.path) else { return [] }
        var fields = data.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        try #require(fields.popLast() == "", "the record ends with the end of its last value")
        var out: [Start] = []
        var at = 0
        while at < fields.count {
            try #require(at + 1 < fields.count)
            let count = try #require(Int(fields[at + 1]))
            let end = at + 2 + count
            try #require(end + 6 <= fields.count)
            func folder(_ i: Int) -> String? { fields[i] == "set" ? fields[i + 1] : nil }
            out.append(Start(program: fields[at], words: Array(fields[(at + 2)..<end]), claudeFolder: folder(end),
                             codexFolder: folder(end + 2), grokFolder: folder(end + 4)))
            at = end + 6
        }
        return out
    }

    /// The one start a record holds.
    func only(_ record: URL, sourceLocation: SourceLocation = #_sourceLocation) throws -> Start {
        let all = try starts(record)
        try #require(all.count == 1, "started \(all.count) times", sourceLocation: sourceLocation)
        return all[0]
    }

    /// Neither the last check nor the tool was started, nor anything else a script could reach for.
    func expectNothingStarted(_ r: LoginRig, _ note: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(try starts(r.gateStarts).isEmpty, "\(note): the last check was asked", sourceLocation: sourceLocation)
        #expect(try starts(r.toolStarts).isEmpty, "\(note): the tool was started", sourceLocation: sourceLocation)
        #expect(!FileOps.entryExists(r.linkUsed), "\(note): the pdctl link was used", sourceLocation: sourceLocation)
        #expect(!FileOps.entryExists(r.otherToolUsed), "\(note): another program was started", sourceLocation: sourceLocation)
    }

    /// An account, the stand-ins, and what a login for that account is started with.
    ///
    /// The account's folder is written in three ways that all differ: the recorded path runs through a link and
    /// holds `/./` and a last slash, the path Ornetic starts Claude Code with is that without the `/./` and the
    /// slash, and the real path has the link resolved. The tool's path holds `/./` too. So a script that names
    /// the wrong one of them, or tidies a path, starts something a test can tell apart.
    /// With `inside`, the home folder, the account and every program sit under a folder of that name.
    func loginRig(_ tool: Identity.Tool, isDefault: Bool = false, home h: TestHome, inside: String? = nil,
                  slug: String = "work", name: String = "Work", folderName: String = "work",
                  agreed: AccountLoginState = .noLogin, argument: String? = nil, gateStatus: Int32 = 0) throws -> LoginRig {
        let base = inside.map { h.root.appendingPathComponent($0) } ?? h.root
        try FileOps.ensureDirectory(base)
        var env = h.env
        if inside != nil { env.home = base }
        let gateStarts = h.root.appendingPathComponent("gate-starts.bin")
        let toolStarts = h.root.appendingPathComponent("tool-starts.bin")
        let linkUsed = h.root.appendingPathComponent("link-used")
        let otherToolUsed = h.root.appendingPathComponent("other-tool-used")
        let startup = h.root.appendingPathComponent("startup")
        try FileOps.ensureDirectory(startup)

        let ref: AccountRef
        let folder: String?
        if isDefault {
            let defName = tool == .codex ? ".codex" : (tool == .grok ? ".grok" : ".claude")
            let dir = base.appendingPathComponent(defName)
            try FileOps.ensureDirectory(dir)
            ref = AccountRef(slug: slug, tool: tool, isDefault: true, recordedPath: dir.path, realPath: FileOps.realPath(dir),
                             folder: DirIdentity(device: 1, inode: 2))
            folder = nil
        } else {
            let dir = base.appendingPathComponent("accounts").appendingPathComponent(folderName)
            try FileOps.ensureDirectory(dir)
            try FileManager.default.createSymbolicLink(at: base.appendingPathComponent("link"), withDestinationURL: base.appendingPathComponent("accounts"))
            ref = AccountRef(slug: slug, tool: tool, isDefault: false, recordedPath: base.path + "/link/./" + folderName + "/",
                             realPath: FileOps.realPath(dir), folder: DirIdentity(device: 1, inode: 2))
            folder = (tool == .codex || tool == .grok) ? ref.realPath : base.path + "/link/" + folderName
        }

        // The path has a space in it, as the app's own path can.
        let program = base.appendingPathComponent("Stand In.app/Contents/MacOS/ProfileDeck")
        try FileOps.ensureDirectory(program.deletingLastPathComponent())
        try executable(recorder(gateStarts, then: gateStatus == 0 ? "" : "echo 'the last check says no'\nexit " + String(gateStatus) + "\n"), at: program)
        let tools = base.appendingPathComponent("tools")
        try FileOps.ensureDirectory(tools)
        try executable(recorder(toolStarts), at: tools.appendingPathComponent("fake tool"))
        let cli = CLIIdentity(realPath: base.path + "/tools/./fake tool", device: 3, inode: 4, size: 5, modifiedSeconds: 6,
                              modifiedNanoseconds: 7, sha256: String(repeating: "a", count: 64))
        try FileOps.ensureDirectory(env.localBin)
        try executable("#!/bin/sh\n: > " + linkUsed.path.shellQuoted + "\n", at: env.localBin.appendingPathComponent("pdctl"))
        let other = base.appendingPathComponent("other-tool")
        try executable("#!/bin/sh\n: > " + otherToolUsed.path.shellQuoted + "\n", at: other)
        env.claudePath = other
        env.codexCommand = other
        env.grokCommand = other

        let launch = Launcher.LoginLaunch(ref: ref, name: name, cli: cli, agreed: agreed,
                                          argument: argument ?? ((tool == .codex || tool == .grok) ? "login" : "/login"))
        return LoginRig(home: h, env: env, launch: launch, folder: folder, program: program, gateStarts: gateStarts,
                        toolStarts: toolStarts, linkUsed: linkUsed, otherToolUsed: otherToolUsed,
                        canary: h.root.appendingPathComponent("canary"), startup: startup)
    }

    func loginText(_ r: LoginRig) throws -> String {
        try #require(Launcher.loginScript(r.launch, env: r.env, appProgram: r.program.path))
    }

    /// A login's script, written where it can be run. A script deletes itself, so every run gets a new one.
    func loginFile(_ r: LoginRig) throws -> URL { try file(loginText(r), "login.command", in: r.home) }

    /// Runs a login's file the way a terminal does: the file itself, so its first line decides the shell, and that
    /// shell is a login shell. The shell reads its startup file from the rig's folder, never from yours. `startup`
    /// is what that file holds, `exported` what the shell was handed besides, and `home` the home folder it was
    /// handed when that is not the rig's.
    func loginOutcome(_ script: URL, _ r: LoginRig, home: String? = nil, exported: [String: String] = [:],
                      startup: String? = nil, path: String = "/usr/bin:/bin", canary: Bool = false) throws -> Outcome {
        let startupFile = r.startup.appendingPathComponent(".zprofile")
        try? FileManager.default.removeItem(at: startupFile)
        if let startup { try Data(startup.utf8).write(to: startupFile) }
        let p = Process()
        p.executableURL = script
        var environment = ["PATH": path, "HOME": home ?? r.env.home.path, "ZDOTDIR": r.startup.path]
        environment.merge(exported) { _, handed in handed }
        if canary { environment["PD_CANARY"] = r.canary.path }
        p.environment = environment
        p.currentDirectoryURL = r.home.root
        p.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return Outcome(status: p.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }

    @Test(arguments: [Identity.Tool.claude, .codex])
    func aLoginStartsTheAgreedProgramWithTheAccountsFolder(_ tool: Identity.Tool) throws {
        let h = try TestHome()
        let r = try loginRig(tool, home: h)
        let ref = r.launch.ref
        let folder = try #require(r.folder)
        // The three ways to write the folder differ, so the test can tell which one the script took.
        if tool == .claude {
            #expect(folder == AccountLoginProbe.startPath(ref.recordedPath))
            #expect(folder != ref.recordedPath && folder != ref.realPath)
        } else {
            #expect(folder == ref.realPath)
            #expect(folder != ref.recordedPath && folder != AccountLoginProbe.startPath(ref.recordedPath))
        }
        #expect(r.launch.cli.realPath != URL(fileURLWithPath: r.launch.cli.realPath).standardizedFileURL.path)

        let script = try loginFile(r)
        let o = try loginOutcome(script, r, exported: ["CLAUDE_CONFIG_DIR": "/exported/by/the/shell", "CODEX_HOME": "/exported/by/the/shell"])
        #expect(o.status == 0, "\(o.output)")
        #expect(o.output == title(tool), "the window's title and nothing more")
        let started = try only(r.toolStarts)
        #expect(started.program == r.launch.cli.realPath, "the agreed file, by the very path that was agreed to")
        #expect(started.words == [r.launch.argument])
        #expect(started.words == [tool == .codex ? "login" : "/login"])
        #expect(started.folder(tool) == folder)
        let asked = try only(r.gateStarts)
        #expect(asked.program == r.program.path)
        #expect(asked.words == ["pdctl", "login-gate"] + LoginGateCommand.arguments(ref, cli: r.launch.cli, agreed: r.launch.agreed))
        #expect(asked.folder(tool) == folder, "the last check sees the folder the tool will be handed")
        #expect(!FileOps.entryExists(r.linkUsed))
        #expect(!FileOps.entryExists(r.otherToolUsed))
        #expect(!FileOps.entryExists(script), "removed itself")
    }

    static let handedByTheShell: [String?] = [nil, "", "/exported/by/the/shell"]

    /// A default account is found by its variable being absent, so the tool and the last check must both run
    /// without it, whatever the shell had exported.
    @Test(arguments: [Identity.Tool.claude, .codex], LaunchTests.handedByTheShell)
    func aDefaultAccountsLoginRunsWithItsFolderVariableGone(_ tool: Identity.Tool, _ handed: String?) throws {
        let h = try TestHome()
        let r = try loginRig(tool, isDefault: true, home: h)
        #expect(r.folder == nil)
        let script = try loginFile(r)
        let o = try loginOutcome(script, r, exported: handed.map { [variable(tool): $0] } ?? [:])
        #expect(o.status == 0, "\(o.output)")
        #expect(o.output == title(tool))
        let started = try only(r.toolStarts)
        #expect(started.program == r.launch.cli.realPath)
        #expect(started.words == [r.launch.argument])
        #expect(started.folder(tool) == nil, "the tool was handed the variable")
        let asked = try only(r.gateStarts)
        #expect(asked.words == ["pdctl", "login-gate"] + LoginGateCommand.arguments(r.launch.ref, cli: r.launch.cli, agreed: r.launch.agreed))
        #expect(asked.folder(tool) == nil, "the last check was handed the variable")
        #expect(!FileOps.entryExists(r.linkUsed))
        #expect(!FileOps.entryExists(script), "removed itself")
    }

    /// The last check takes only the words `LoginGateCommand.arguments` writes, in their order, and reads the
    /// same account, program file and state back from them.
    @Test(arguments: [Identity.Tool.claude, .codex], AccountLoginState.allCases)
    func theLastCheckIsHandedExactlyTheAgreedWordsOnce(_ tool: Identity.Tool, _ agreed: AccountLoginState) throws {
        for isDefault in [false, true] {
            let h = try TestHome()
            let r = try loginRig(tool, isDefault: isDefault, home: h, agreed: agreed)
            let o = try loginOutcome(loginFile(r), r)
            #expect(o.status == 0, "\(o.output)")
            let words = LoginGateCommand.arguments(r.launch.ref, cli: r.launch.cli, agreed: agreed)
            #expect(words.count == 3 && words.last == agreed.rawValue)
            let asked = try only(r.gateStarts)
            #expect(asked.program == r.program.path, "the app's own program")
            #expect(asked.words == ["pdctl", "login-gate"] + words)
            #expect(LoginGateCommand.parse(Array(asked.words.dropFirst()))
                == LoginGateCommand.Request(ref: r.launch.ref, cli: r.launch.cli, agreed: agreed))
            #expect(asked.folder(tool) == r.folder, "the folder variable is in place before the check runs")
            #expect(try only(r.toolStarts).folder(tool) == r.folder)
        }
    }

    @Test(arguments: [Identity.Tool.claude, .codex], [false, true])
    func aChangedHomeFolderStartsNothing(_ tool: Identity.Tool, _ isDefault: Bool) throws {
        let h = try TestHome()
        let r = try loginRig(tool, isDefault: isDefault, home: h)
        let home = r.env.home.path
        // The name, the home folder the shell is handed, and what its startup file holds.
        let changes: [(String, String?, String?)] = [
            ("another folder", h.root.appendingPathComponent("someone else").path, nil),
            ("one slash more", home + "/", nil),
            ("the folder above", r.env.home.deletingLastPathComponent().path, nil),
            ("changed by a startup file", nil, "export HOME=" + (home + "-other").shellQuoted + "\n"),
        ]
        for (name, handed, startup) in changes {
            let script = try loginFile(r)
            let o = try loginOutcome(script, r, home: handed, startup: startup)
            #expect(o.status == 1, "\(name)")
            #expect(o.output == LaunchTests.accountChanged, "\(name): \(o.output)")
            try expectNothingStarted(r, name)
            #expect(!FileOps.entryExists(script), "\(name): removed itself")
        }
    }

    /// What a startup file can do to an account's folder variable before a login script's own lines run.
    enum FolderTrick: CaseIterable, Sendable {
        /// The variable turns what it is given into capitals.
        case capitals
        /// The variable keeps only the first four characters.
        case cutShort
        /// `export` does nothing, and the shell had exported another folder.
        case exportDoesNothing
        /// `export` does nothing, and the variable was never there.
        case exportDoesNothingAndNoneWasThere
        /// The variable holds another folder and cannot be changed.
        case readOnly
        /// The variable takes whole numbers only.
        case wholeNumber

        func startup(_ variable: String) -> String {
            switch self {
            case .capitals: "typeset -u " + variable + "\n"
            case .cutShort: "typeset -L 4 " + variable + "\n"
            case .exportDoesNothing, .exportDoesNothingAndNoneWasThere: "alias export=':'\n"
            case .readOnly: "readonly " + variable + "=/another/folder\n"
            case .wholeNumber: "typeset -i " + variable + "\n"
            }
        }

        var exported: String? { self == .exportDoesNothing ? "/another/folder" : nil }

        /// Whether the script runs on to its own check, which is then what refuses. With the others zsh itself
        /// stops the script at the line that gives the variable its value.
        var reachesTheCheck: Bool { self != .readOnly && self != .wholeNumber }
    }

    @Test(arguments: [Identity.Tool.claude, .codex], FolderTrick.allCases)
    func aFolderVariableThatDoesNotHoldItsValueStartsNothing(_ tool: Identity.Tool, _ trick: FolderTrick) throws {
        let h = try TestHome()
        let r = try loginRig(tool, home: h)
        let folder = try #require(r.folder)
        #expect(folder != folder.uppercased() && folder.count > 4, "the tricks change this folder's text")
        let script = try loginFile(r)
        let o = try loginOutcome(script, r, exported: trick.exported.map { [variable(tool): $0] } ?? [:],
                                 startup: trick.startup(variable(tool)))
        if trick.reachesTheCheck {
            #expect(o.status == 1)
            #expect(o.output == LaunchTests.accountChanged, "\(o.output)")
        } else {
            #expect(o.status != 0, "\(o.output)")
        }
        try expectNothingStarted(r, "\(trick)")
    }

    /// What a startup file can do so that a default account's folder variable stays where it is.
    enum StayingTrick: CaseIterable, Sendable {
        /// `unset` does nothing, and the shell had exported a folder.
        case unsetDoesNothing
        /// The same, with a function in place of `unset`.
        case unsetIsAFunction
        /// `unset` does nothing, and the variable is there with nothing in it. It is still there.
        case thereButEmpty
        /// The variable holds a folder and cannot be removed.
        case readOnly
        /// The variable holds nothing and cannot be removed.
        case readOnlyAndEmpty

        func startup(_ variable: String) -> String {
            switch self {
            case .unsetDoesNothing, .thereButEmpty: "alias unset=':'\n"
            case .unsetIsAFunction: "unset() { : }\n"
            case .readOnly: "readonly " + variable + "=/another/folder\n"
            case .readOnlyAndEmpty: "readonly " + variable + "=\n"
            }
        }

        var exported: String? {
            switch self {
            case .unsetDoesNothing, .unsetIsAFunction: "/another/folder"
            case .thereButEmpty: ""
            case .readOnly, .readOnlyAndEmpty: nil
            }
        }

        var reachesTheCheck: Bool { self != .readOnly && self != .readOnlyAndEmpty }
    }

    @Test(arguments: [Identity.Tool.claude, .codex], StayingTrick.allCases)
    func aDefaultAccountsFolderVariableThatStaysStartsNothing(_ tool: Identity.Tool, _ trick: StayingTrick) throws {
        let h = try TestHome()
        let r = try loginRig(tool, isDefault: true, home: h)
        let script = try loginFile(r)
        let o = try loginOutcome(script, r, exported: trick.exported.map { [variable(tool): $0] } ?? [:],
                                 startup: trick.startup(variable(tool)))
        if trick.reachesTheCheck {
            #expect(o.status == 1)
            #expect(o.output == LaunchTests.accountChanged, "\(o.output)")
        } else {
            #expect(o.status != 0, "\(o.output)")
        }
        try expectNothingStarted(r, "\(trick)")
    }

    @Test(arguments: [Identity.Tool.claude, .codex], [Int32(1), 2, 77])
    func aRefusalByTheLastCheckStartsNothing(_ tool: Identity.Tool, _ status: Int32) throws {
        for isDefault in [false, true] {
            let h = try TestHome()
            let r = try loginRig(tool, isDefault: isDefault, home: h, gateStatus: status)
            let script = try loginFile(r)
            let o = try loginOutcome(script, r)
            #expect(o.status == 1)
            // The check says why in its own line. The script adds nothing to it.
            #expect(o.output == title(tool) + "the last check says no\n", "\(o.output)")
            #expect(try starts(r.gateStarts).count == 1)
            #expect(try starts(r.toolStarts).isEmpty, "the tool was started after a refusal")
            #expect(!FileOps.entryExists(r.linkUsed))
            #expect(!FileOps.entryExists(r.otherToolUsed))
            #expect(!FileOps.entryExists(script), "removed itself")
        }
    }

    enum Unusable: CaseIterable, Sendable { case missing, notAProgram, aFolder }

    /// A last check that cannot be asked has not been passed.
    @Test(arguments: [Identity.Tool.claude, .codex], Unusable.allCases)
    func anAppProgramThatCannotBeRunStartsNothing(_ tool: Identity.Tool, _ how: Unusable) throws {
        for isDefault in [false, true] {
            let h = try TestHome()
            let r = try loginRig(tool, isDefault: isDefault, home: h)
            let script = try loginFile(r)
            switch how {
            case .missing: try FileManager.default.removeItem(at: r.program)
            case .notAProgram: chmod(r.program.path, 0o644)
            case .aFolder:
                try FileManager.default.removeItem(at: r.program)
                try FileOps.ensureDirectory(r.program)
            }
            let o = try loginOutcome(script, r)
            #expect(o.status == 1, "\(o.output)")
            #expect(o.output.hasPrefix(title(tool)), "the two checks before it passed: \(o.output)")
            try expectNothingStarted(r, "\(how)")
        }
    }

    /// Every other script uses the `pdctl` link when it is there. The link can point at an older copy of the app,
    /// so a login asks the app's own program, also when the link's folder comes first where the shell looks.
    @Test(arguments: [Identity.Tool.claude, .codex], [false, true])
    func thePdctlLinkIsNeverUsedEvenWhenItIsThere(_ tool: Identity.Tool, _ isDefault: Bool) throws {
        let h = try TestHome()
        let r = try loginRig(tool, isDefault: isDefault, home: h)
        let link = r.env.localBin.appendingPathComponent("pdctl")
        #expect(Launcher.pdctlCall(r.env, appProgram: r.program.path) == [link.path], "any other script would use the link here")
        let text = try loginText(r)
        #expect(!text.contains(".local/bin"))
        let o = try loginOutcome(file(text, "login.command", in: h), r, path: r.env.localBin.path + ":/usr/bin:/bin")
        #expect(o.status == 0, "\(o.output)")
        #expect(!FileOps.entryExists(r.linkUsed), "the link was run")
        #expect(try only(r.gateStarts).program == r.program.path)
        #expect(try starts(r.toolStarts).count == 1)
    }

    /// The saved environment could put another folder into the account's variable after the script has checked
    /// it. The app's program writes down every call it gets: there is the one for the last check and no other.
    @Test(arguments: [Identity.Tool.claude, .codex], [false, true])
    func aLoginNeverAsksForTheSavedEnvironment(_ tool: Identity.Tool, _ isDefault: Bool) throws {
        let h = try TestHome()
        let r = try loginRig(tool, isDefault: isDefault, home: h)
        let text = try loginText(r)
        #expect(!text.contains("eval") && !text.contains("pd_env") && !text.contains(" env "))
        let o = try loginOutcome(file(text, "login.command", in: h), r)
        #expect(o.status == 0, "\(o.output)")
        let calls = try starts(r.gateStarts)
        #expect(calls.map { Array($0.words.prefix(2)) } == [["pdctl", "login-gate"]])
        #expect(try starts(r.toolStarts).count == 1)
    }

    /// The name, the slug, the folder, the home folder, both program paths and the tool's argument are all values
    /// here, and each of them tries to add a line of its own.
    @Test(arguments: Hostile.allCases, [Identity.Tool.claude, .codex])
    func aHostileValueRunsNothingExtraInALogin(_ hostile: Hostile, _ tool: Identity.Tool) throws {
        for isDefault in [false, true] {
            let h = try TestHome()
            let r = try loginRig(tool, isDefault: isDefault, home: h, inside: hostile.text, slug: hostile.text,
                                 name: hostile.text, folderName: hostile.text, argument: hostile.text)
            #expect(r.env.home.path.contains(hostile.text) && r.program.path.contains(hostile.text))
            #expect(r.launch.cli.realPath.contains(hostile.text) && r.launch.ref.recordedPath.contains(hostile.text))
            if !isDefault {
                let folder = try #require(r.folder)
                #expect(folder.hasSuffix("/" + hostile.text))
                if tool == .claude { #expect(folder == AccountLoginProbe.startPath(r.launch.ref.recordedPath)) }
            }
            let text = try loginText(r)
            let o = try loginOutcome(file(text, "login.command", in: h), r, canary: true)
            #expect(o.status == 0, "\(o.output)")
            #expect(!FileOps.entryExists(r.canary), "something in the script ran as a command")
            // The window title carries the name as plain text, without its line breaks: a control character
            // never reaches a title.
            #expect(o.output == title(tool, hostile.text.replacingOccurrences(of: "\n", with: "")))
            let started = try only(r.toolStarts)
            #expect(started.program == r.launch.cli.realPath)
            #expect(started.words == [hostile.text])
            #expect(started.folder(tool) == r.folder)
            let asked = try only(r.gateStarts)
            #expect(asked.program == r.program.path)
            #expect(asked.words == ["pdctl", "login-gate"] + LoginGateCommand.arguments(r.launch.ref, cli: r.launch.cli, agreed: r.launch.agreed))
            #expect(LoginGateCommand.parse(Array(asked.words.dropFirst()))?.ref == r.launch.ref)
            #expect(asked.folder(tool) == r.folder)
            #expect(!FileOps.entryExists(r.linkUsed))

            // Outside its quoted values, the script is the same text as one written for an ordinary account.
            let plain = try loginRig(tool, isDefault: isDefault, home: try TestHome())
            #expect(try skeleton(text) == skeleton(loginText(plain)))
            #expect(try !skeleton(text).contains("PD_CANARY"))
            #expect(try skeleton(text).split(separator: "\n").count == 8)
        }
    }

    static let patterns = ["h*me", "h?me", "h[ao]me"]

    /// Each of these names would match `home` if a comparison read it as a pattern, and the last would then not
    /// even match itself.
    @Test(arguments: LaunchTests.patterns, [Identity.Tool.claude, .codex])
    func aPathWithPatternCharactersIsComparedAsPlainText(_ pattern: String, _ tool: Identity.Tool) throws {
        let h = try TestHome()
        let r = try loginRig(tool, home: h, inside: pattern, folderName: pattern)
        let home = r.env.home.path
        let folder = try #require(r.folder)
        #expect(home.hasSuffix("/" + pattern) && folder.hasSuffix("/" + pattern))
        let lookAlikeHome = String(home.dropLast(pattern.count)) + "home"
        let lookAlikeFolder = String(folder.dropLast(pattern.count)) + "home"
        // `export` does nothing here, so the variable holds what the shell exported and the comparison decides.
        let exportDoesNothing = "alias export=':'\n"

        var o = try loginOutcome(loginFile(r), r, home: lookAlikeHome)
        #expect(o.status == 1)
        #expect(o.output == LaunchTests.accountChanged, "\(o.output)")
        try expectNothingStarted(r, "a home folder the pattern would match")

        o = try loginOutcome(loginFile(r), r, exported: [variable(tool): lookAlikeFolder], startup: exportDoesNothing)
        #expect(o.status == 1)
        #expect(o.output == LaunchTests.accountChanged, "\(o.output)")
        try expectNothingStarted(r, "an account folder the pattern would match")

        o = try loginOutcome(loginFile(r), r, exported: [variable(tool): folder], startup: exportDoesNothing)
        #expect(o.status == 0, "the same text is the same folder: \(o.output)")
        #expect(try only(r.toolStarts).folder(tool) == folder)
        #expect(try only(r.gateStarts).folder(tool) == folder)
    }

    @Test func noLoginScriptIsWrittenWhenItCouldNotBeASafeOne() throws {
        typealias Change = (inout Launcher.LoginLaunch, inout PDEnvironment, inout String) -> Void
        let h = try TestHome()
        let r = try loginRig(.claude, home: h)
        let relativeHome = try #require(URL(string: "relative/home"))
        #expect(relativeHome.path == "relative/home")

        // What is changed in each refused case is the only thing wrong with it: these are all written.
        let written: [(String, Change)] = [
            ("as it is", { _, _, _ in }),
            ("Codex", { l, _, _ in l.ref.tool = .codex }),
            ("Grok Build", { l, _, _ in l.ref.tool = .grok }),
            ("a default account", { l, _, _ in l.ref.isDefault = true }),
            ("a default account of Codex", { l, _, _ in l.ref.tool = .codex; l.ref.isDefault = true }),
            ("a default account of Grok Build", { l, _, _ in l.ref.tool = .grok; l.ref.isDefault = true }),
        ]
        for (name, change) in written {
            var launch = r.launch, env = r.env, program = r.program.path
            change(&launch, &env, &program)
            #expect(Launcher.loginScript(launch, env: env, appProgram: program) != nil, "\(name)")
        }

        let refused: [(String, Change)] = [
            ("Antigravity", { l, _, _ in l.ref.tool = .antigravity }),
            ("a default account of Antigravity", { l, _, _ in l.ref.tool = .antigravity; l.ref.isDefault = true }),
            ("the tool as a bare name", { l, _, _ in l.cli.realPath = "claude" }),
            ("the tool by a path that starts where you are", { l, _, _ in l.cli.realPath = "bin/claude" }),
            ("no tool", { l, _, _ in l.cli.realPath = "" }),
            ("the app's program as a bare name", { _, _, p in p = "ProfileDeck" }),
            ("the app's program by a path that starts where you are", { _, _, p in p = "Ornetic.app/Contents/MacOS/ProfileDeck" }),
            ("no app program", { _, _, p in p = "" }),
            ("an app program that answers as pdctl", { _, _, p in p = "/somewhere/pdctl" }),
            ("a home folder that does not start at the root", { _, e, _ in e.home = relativeHome }),
            ("a home folder that does not start at the root, default account", { l, e, _ in l.ref.isDefault = true; e.home = relativeHome }),
            ("a Claude Code folder that does not start at the root", { l, _, _ in l.ref.recordedPath = "relative/work" }),
            ("a Codex folder that does not start at the root", { l, _, _ in l.ref.tool = .codex; l.ref.realPath = "relative/work" }),
            ("a Grok Build folder that does not start at the root", { l, _, _ in l.ref.tool = .grok; l.ref.realPath = "relative/work" }),
            ("a default account whose folder does not start at the root", { l, _, _ in l.ref.isDefault = true; l.ref.recordedPath = "relative/.claude" }),
            ("no argument for the tool", { l, _, _ in l.argument = "" }),
            ("an argument with a zero byte", { l, _, _ in l.argument = "/log\0in" }),
            ("a name with a zero byte", { l, _, _ in l.name = "Wo\0rk" }),
            ("a tool path with a zero byte", { l, _, _ in l.cli.realPath = "/tools/fake\0tool" }),
            ("a hash the last check would not take", { l, _, _ in l.cli.sha256 = "abc" }),
            ("an account too long for one argument", { l, _, _ in l.ref.slug = String(repeating: "s", count: 9000) }),
        ]
        for (name, change) in refused {
            var launch = r.launch, env = r.env, program = r.program.path
            change(&launch, &env, &program)
            #expect(Launcher.loginScript(launch, env: env, appProgram: program) == nil, "\(name)")
            #expect(throws: Launcher.loginNotPrepared, "\(name)") {
                _ = try Launcher.writeLoginCommandFile(launch, env: env, appProgram: program)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: r.env.tmpDir.path).isEmpty, "\(name): a file was left behind")
        }
        // With no folder for such files yet, a refused one does not make it either.
        try FileManager.default.removeItem(at: r.env.tmpDir)
        var launch = r.launch
        launch.ref.tool = .antigravity
        #expect(throws: Launcher.loginNotPrepared) { _ = try Launcher.writeLoginCommandFile(launch, env: r.env, appProgram: r.program.path) }
        #expect(!FileOps.entryExists(r.env.tmpDir))
    }

    @Test(arguments: [Identity.Tool.claude, .codex], [false, true])
    func aLoginsCommandFileIsYoursAloneSitsInTheTmpFolderAndDeletesItself(_ tool: Identity.Tool, _ isDefault: Bool) throws {
        let h = try TestHome()
        let r = try loginRig(tool, isDefault: isDefault, home: h)
        // The folder is made when it is missing, for you alone.
        try FileManager.default.removeItem(at: r.env.tmpDir)
        let file = try Launcher.writeLoginCommandFile(r.launch, env: r.env, appProgram: r.program.path)
        #expect(try mode(r.env.tmpDir) == 0o700)
        #expect(file.deletingLastPathComponent().path == r.env.tmpDir.path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: r.env.tmpDir.path) == [file.lastPathComponent], "the one new file sits in the tmp folder itself")
        #expect(file.lastPathComponent.range(of: #"^launch-work-[0-9a-f]{8}\.command$"#, options: .regularExpression) != nil, "\(file.lastPathComponent)")
        #expect(try mode(file) == 0o700)
        #expect(try String(contentsOf: file, encoding: .utf8) == loginText(r))

        let o = try loginOutcome(file, r)
        #expect(o.status == 0, "\(o.output)")
        #expect(try only(r.toolStarts).program == r.launch.cli.realPath)
        #expect(!FileOps.entryExists(file), "removed itself")
        #expect(try FileManager.default.contentsOfDirectory(atPath: r.env.tmpDir.path).isEmpty)

        // A login that is refused leaves no file either: the file goes before anything is checked.
        let again = try Launcher.writeLoginCommandFile(r.launch, env: r.env, appProgram: r.program.path)
        #expect(again.lastPathComponent != file.lastPathComponent)
        let refused = try loginOutcome(again, r, home: h.root.appendingPathComponent("someone else").path)
        #expect(refused.status == 1)
        #expect(!FileOps.entryExists(again), "removed itself")
        #expect(try starts(r.toolStarts).count == 1, "the refused one started nothing")
    }

    @Test(arguments: LaunchTests.oddSlugs)
    func aSlugCannotMoveOrRenameALoginsCommandFile(_ slug: String) throws {
        let h = try TestHome()
        let r = try loginRig(.claude, home: h, slug: slug)
        let file = try Launcher.writeLoginCommandFile(r.launch, env: r.env, appProgram: r.program.path)
        let name = file.lastPathComponent
        #expect(try FileManager.default.contentsOfDirectory(atPath: r.env.tmpDir.path) == [name], "the one new file sits in the tmp folder itself")
        #expect(name.hasPrefix("launch-") && name.hasSuffix(".command"))
        let plainCharacters = Set("abcdefghijklmnopqrstuvwxyz0123456789-.")
        #expect(name.allSatisfy(plainCharacters.contains), "\(name)")
        let o = try loginOutcome(file, r, canary: true)
        #expect(o.status == 0, "\(o.output)")
        #expect(!FileOps.entryExists(r.canary), "something in the script ran as a command")
        // The last check is still handed the slug as it is.
        #expect(try LoginGateCommand.parse(Array(only(r.gateStarts).words.dropFirst()))?.ref.slug == slug)
        #expect(try starts(r.toolStarts).count == 1)
        #expect(!FileOps.entryExists(file), "removed itself")
    }

    @Test(arguments: [Identity.Tool.claude, .codex], [false, true])
    func aLoginScriptPassesTheSyntaxCheck(_ tool: Identity.Tool, _ isDefault: Bool) throws {
        let h = try TestHome()
        let ordinary = try loginRig(tool, isDefault: isDefault, home: h)
        let odd = try loginRig(tool, isDefault: isDefault, home: try TestHome(), inside: Hostile.quote.text, slug: Hostile.lineBreak.text,
                               name: Hostile.doubleQuote.text, folderName: Hostile.substitution.text, argument: Hostile.backtick.text)
        for r in [ordinary, odd] {
            let script = try loginFile(r)
            let check = Process()
            check.executableURL = URL(fileURLWithPath: "/bin/zsh")
            check.arguments = ["-f", "-n", script.path]
            check.environment = ["PATH": "/usr/bin:/bin", "HOME": r.env.home.path, "ZDOTDIR": r.startup.path]
            check.standardInput = FileHandle.nullDevice
            let pipe = Pipe()
            check.standardOutput = pipe
            check.standardError = pipe
            try check.run()
            let said = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            check.waitUntilExit()
            #expect(check.terminationStatus == 0, "\(said)")
            #expect(said.isEmpty, "\(said)")
            // Reading it ran none of it.
            #expect(FileOps.entryExists(script))
            try expectNothingStarted(r, "a syntax check")
        }
    }

    /// The whole script, line for line, written out here a second time by hand.
    @Test(arguments: [Identity.Tool.claude, .codex], [false, true])
    func aLoginScriptIsTheAgreedLinesAndNoOthers(_ tool: Identity.Tool, _ isDefault: Bool) throws {
        let h = try TestHome()
        let r = try loginRig(tool, isDefault: isDefault, home: h, name: "It's Work", agreed: .cantTell)
        #expect(LaunchTests.accountChanged == LoginGateCommand.line(.accountChanged) + "\n", "the line the last check prints for a changed account")
        let refusal = "{ echo 'Ornetic: this account changed. Nothing was started.'; exit 1; }"
        let name = variable(tool)
        var lines = ["#!/bin/zsh -l", "rm -f -- \"$0\"", "[[ \"$HOME\" == " + r.env.home.path.shellQuoted + " ]] || " + refusal]
        if let folder = r.folder {
            lines.append("export " + name + "=" + folder.shellQuoted)
            lines.append("[[ \"$" + name + "\" == " + folder.shellQuoted + " ]] || " + refusal)
        } else {
            lines.append("unset " + name)
            lines.append("[[ -z \"${" + name + "+x}\" ]] || " + refusal)
        }
        let gate = LoginGateCommand.arguments(r.launch.ref, cli: r.launch.cli, agreed: .cantTell)
        #expect(gate.count == 3 && gate.last == "cant-tell")
        lines.append("printf '\\033]0;%s · %s\\007' " + (tool == .codex ? "'Codex'" : "'Claude'") + " 'It'\\''s Work'")
        lines.append(r.program.path.shellQuoted + " pdctl 'login-gate' " + gate.map(\.shellQuoted).joined(separator: " ") + " || exit 1")
        lines.append("exec " + r.launch.cli.realPath.shellQuoted + " " + (tool == .codex ? "'login'" : "'/login'"))
        #expect(try loginText(r) == lines.joined(separator: "\n") + "\n")
    }

    // MARK: A name in the window title

    /// Names with a character a terminal takes as a command, each next to the same name without it. The
    /// characters are written by their numbers, so none of them stands in this file.
    static let namesWithCommands: [(String, String)] = [
        ("Wo\u{1B}rk", "Work"),
        ("Work\u{07}", "Work"),
        ("Wo\nrk", "Work"),
        ("\tWork", "Work"),
        ("Wo\u{7F}rk", "Work"),
        ("Wo\u{9B}rk", "Work"),
        ("Work\u{1B}]0;Other\u{07}", "Work]0;Other"),
        ("\u{1B}\u{07}\n\t\u{7F}\u{9B}\r\u{00A0}Wörk · 2\u{85}", "\u{00A0}Wörk · 2"),
        ("\u{1B}\u{9B}", ""),
    ]

    /// The line of a script that sets the window title.
    func titleLine(_ script: String) throws -> String {
        let lines = script.components(separatedBy: "\n").filter { $0.hasPrefix("printf ") }
        try #require(lines.count == 1, "\(lines.count) title lines")
        return lines[0]
    }

    @Test(arguments: [Identity.Tool.claude, .codex], [false, true])
    func aNamesControlCharactersNeverReachTheWindowTitle(_ tool: Identity.Tool, _ isDefault: Bool) throws {
        for (name, cleaned) in LaunchTests.namesWithCommands {
            let h = try TestHome()
            let r = try loginRig(tool, isDefault: isDefault, home: h, name: name)
            var plain = r
            plain.launch.name = cleaned
            let text = try loginText(r)
            let note = String(reflecting: name)

            // The whole script is the script of the same account under the name without those characters, so
            // every other line is as it was.
            #expect(try text == loginText(plain), "\(note)")
            let line = try titleLine(text)
            #expect(line == "printf '\\033]0;%s · %s\\007' " + tool.appName.shellQuoted + " " + cleaned.shellQuoted, "\(note)")
            #expect(!line.unicodeScalars.contains { $0.properties.generalCategory == .control }, "\(note)")
            // A line break in the name adds no line: the script has the eight lines of any login.
            #expect(text.components(separatedBy: "\n").count == 9 && text.hasSuffix("\n"), "\(note)")

            // Run for real, the script prints the title with the cleaned name and nothing else, and the last
            // check and the tool are handed the account exactly as before.
            let o = try loginOutcome(file(text, "login.command", in: h), r)
            #expect(o.status == 0, "\(note): \(o.output)")
            #expect(o.output == title(tool, cleaned), "\(note)")
            let asked = try only(r.gateStarts)
            #expect(asked.words == ["pdctl", "login-gate"] + LoginGateCommand.arguments(r.launch.ref, cli: r.launch.cli, agreed: r.launch.agreed), "\(note)")
            #expect(LoginGateCommand.parse(Array(asked.words.dropFirst()))?.ref == r.launch.ref, "\(note)")
            #expect(asked.folder(tool) == r.folder, "\(note)")
            let started = try only(r.toolStarts)
            #expect(started.program == r.launch.cli.realPath, "\(note)")
            #expect(started.words == [r.launch.argument], "\(note)")
            #expect(started.folder(tool) == r.folder, "\(note)")
        }
    }

    /// The name is in the title line and in no other: two accounts that differ only in their names get scripts
    /// that differ only in that line, and what the last check is handed does not hold the name at all.
    @Test(arguments: [Identity.Tool.claude, .codex], [false, true])
    func theNameIsOnlyInTheWindowTitle(_ tool: Identity.Tool, _ isDefault: Bool) throws {
        let h = try TestHome()
        let r = try loginRig(tool, isDefault: isDefault, home: h, name: "Quite Another Name")
        var other = r
        other.launch.name = "Zebra"
        let one = try loginText(r).components(separatedBy: "\n")
        let two = try loginText(other).components(separatedBy: "\n")
        try #require(one.count == two.count)
        let differing = zip(one, two).filter { $0.0 != $0.1 }
        #expect(differing.count == 1)
        #expect(try differing.first?.0 == titleLine(loginText(r)))
        #expect(one.filter { $0.contains("Quite Another Name") }.count == 1)
        let gate = LoginGateCommand.arguments(r.launch.ref, cli: r.launch.cli, agreed: r.launch.agreed)
        #expect(gate == LoginGateCommand.arguments(other.launch.ref, cli: other.launch.cli, agreed: other.launch.agreed))
        #expect(!gate.contains { $0.contains("Quite Another Name") })
    }

    @Test func aNameWithoutControlCharactersIsLeftAsItIs() throws {
        for name in ["Work", "It's Work", "Wörk · 2", "日本語 🙂", "a\u{00A0}b", "e\u{301}", "\u{200B}zero\u{2028}width", ""] {
            #expect(Launcher.titleName(name) == name, "\(String(reflecting: name))")
            #expect(Array(Launcher.titleName(name).unicodeScalars) == Array(name.unicodeScalars), "\(String(reflecting: name))")
        }
        // Every one of the sixty-five control characters goes, and nothing next to them does.
        var all = "a"
        for value in Array(UInt32(0)...0x1F) + Array(UInt32(0x7F)...0x9F) { all.unicodeScalars.append(try #require(Unicode.Scalar(value))) }
        all += "z"
        #expect(all.unicodeScalars.count == 67)
        #expect(Launcher.titleName(all) == "az")
        #expect(Launcher.titleName(" \u{20}~\u{A0}") == " \u{20}~\u{A0}", "the characters on either side of them stay")
    }

    /// A zero byte in the name still means no script at all: it is refused before the name is cleaned.
    @Test func aZeroByteInTheNameStillRefusesTheLogin() throws {
        let h = try TestHome()
        let r = try loginRig(.claude, home: h)
        for name in ["Wo\0rk", "\0", "Wo\u{1B}\0rk", "Work\0\u{07}"] {
            var launch = r.launch
            launch.name = name
            #expect(Launcher.loginScript(launch, env: r.env, appProgram: r.program.path) == nil, "\(String(reflecting: name))")
            #expect(throws: Launcher.loginNotPrepared) { _ = try Launcher.writeLoginCommandFile(launch, env: r.env, appProgram: r.program.path) }
        }
        #expect(try loginFiles(r).isEmpty)
    }

    // MARK: Opening a login's file

    /// The names of the login files in the tmp folder.
    func loginFiles(_ r: LoginRig) throws -> [String] {
        guard FileOps.entryExists(r.env.tmpDir) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: r.env.tmpDir.path).filter { $0.hasPrefix("launch-") && $0.hasSuffix(".command") }
    }

    /// The program that opens the terminal is answered here, so nothing is opened. It says it failed: the call
    /// throws what it said, and the file it was to open is gone.
    @Test(arguments: [Identity.Tool.claude, .codex])
    func aLoginsFileIsDeletedWhenTheTerminalCouldNotBeOpened(_ tool: Identity.Tool) throws {
        let h = try TestHome()
        let r = try loginRig(tool, home: h)
        var asked: [[String]] = []
        var thereWhileOpening: [Bool] = []
        #expect(throws: PDError.cliFailed(command: "open -a Some Terminal", status: 1, stderr: "no such application")) {
            _ = try Launcher.openLogin(r.launch, env: r.env, terminalApp: "Some Terminal", appProgram: r.program.path) { program, arguments in
                asked.append([program] + arguments)
                thereWhileOpening.append(arguments.last.map { FileOps.entryExists(URL(fileURLWithPath: $0)) } ?? false)
                return ProcessResult(status: 1, stdout: "", stderr: "no such application")
            }
        }
        try #require(asked.count == 1)
        #expect(asked[0].count == 4 && Array(asked[0].prefix(3)) == ["/usr/bin/open", "-a", "Some Terminal"])
        #expect(asked[0].last?.hasPrefix(r.env.tmpDir.path + "/launch-work-") == true)
        #expect(thereWhileOpening == [true], "the file was written before the terminal was asked to open it")
        #expect(try loginFiles(r).isEmpty, "the file was left behind")
        #expect(try FileManager.default.contentsOfDirectory(atPath: r.env.tmpDir.path).isEmpty)
        try expectNothingStarted(r, "a terminal that could not be opened")

        // A program that ran out of time has failed too, whatever status it is given.
        #expect(throws: PDError.self) {
            _ = try Launcher.openLogin(r.launch, env: r.env, terminalApp: "Some Terminal", appProgram: r.program.path) { _, _ in
                ProcessResult(status: 0, stdout: "", stderr: "", timedOut: true)
            }
        }
        #expect(try loginFiles(r).isEmpty, "the file was left behind")

        // So has one that could not be run at all: its error goes on as it is, and the file goes first.
        #expect(throws: PDError.io("cannot run it")) {
            _ = try Launcher.openLogin(r.launch, env: r.env, terminalApp: "Some Terminal", appProgram: r.program.path) { _, _ in
                throw PDError.io("cannot run it")
            }
        }
        #expect(try loginFiles(r).isEmpty, "the file was left behind")
        #expect(FileOps.entryExists(r.env.tmpDir), "only the file goes, not its folder")
    }

    @Test(arguments: [Identity.Tool.claude, .codex])
    func aLoginsFileStaysForTheTerminalThatWasOpened(_ tool: Identity.Tool) throws {
        let h = try TestHome()
        let r = try loginRig(tool, home: h)
        var asked: [[String]] = []
        let file = try Launcher.openLogin(r.launch, env: r.env, terminalApp: "Some Terminal", appProgram: r.program.path) { program, arguments in
            asked.append([program] + arguments)
            return ProcessResult(status: 0, stdout: "", stderr: "")
        }
        #expect(asked == [["/usr/bin/open", "-a", "Some Terminal", file.path]])
        #expect(try loginFiles(r) == [file.lastPathComponent])
        #expect(file.deletingLastPathComponent().path == r.env.tmpDir.path)
        #expect(try mode(file) == 0o700)
        #expect(try String(contentsOf: file, encoding: .utf8) == loginText(r))
        // Nothing ran it: the stand-in only answered.
        try expectNothingStarted(r, "a terminal that was only asked for")
    }

    /// A login that cannot be prepared never reaches the program that opens the terminal.
    @Test func aLoginThatCannotBePreparedOpensNothing() throws {
        let h = try TestHome()
        let r = try loginRig(.claude, home: h)
        var launch = r.launch
        launch.ref.tool = .antigravity
        var asked = 0
        #expect(throws: Launcher.loginNotPrepared) {
            _ = try Launcher.openLogin(launch, env: r.env, terminalApp: "Some Terminal", appProgram: r.program.path) { _, _ in
                asked += 1
                return ProcessResult(status: 0, stdout: "", stderr: "")
            }
        }
        #expect(asked == 0)
        #expect(try loginFiles(r).isEmpty)
    }
}

/// Opens a real Terminal window (opt-in: PD_LAUNCH_TEST=1). The fake `claude` exits right away.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PD_LAUNCH_TEST"] == "1"))
struct TerminalLaunchTests {
    @Test func terminalRunsTheCommandFileWithinTenSeconds() throws {
        let h = try TestHome()
        let two = try h.makeProfile("two")
        let r = try LaunchTests().rig(for: two, home: h)
        let start = Date()
        let file = try Launcher.open(two, cwd: h.root, env: r.env, terminalApp: "Terminal")
        let m = try #require(LaunchTests().waitForMarker(r.marker, seconds: 10))
        #expect(m["dir"] == two.dir.path)
        #expect(Date().timeIntervalSince(start) < 10)
        #expect(!FileOps.exists(file))
    }
}
