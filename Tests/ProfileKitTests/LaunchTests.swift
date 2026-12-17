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
        { echo "dir=${CLAUDE_CONFIG_DIR-<unset>}"; echo "codex=${CODEX_HOME-<unset>}"; echo "pwd=$(pwd -P)"; echo "args=$*"; echo "x=${PD_X-}"; } > \(marker.path.shellQuoted)

        """, at: cli)
        env.claudePath = cli
        env.codexCommand = cli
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
