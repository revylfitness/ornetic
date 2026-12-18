import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
import CryptoKit

/// The environment a login's command-line tool is started with: only the listed names, whatever Ornetic's own
/// environment holds. Nothing here starts a program or reads a stored login; every path is made up.
@Suite struct AccountLoginEnvironmentTests {
    typealias Env = AccountLoginEnvironment

    static let home = URL(fileURLWithPath: "/Users/pat")
    static let childPath = "/Users/pat/.local/bin:/opt/homebrew/bin:/usr/bin:/bin"
    static let relay = Env.Relay(browser: "/Applications/Ornetic.app/Contents/Helpers/ornetic-open-link",
                                 socket: "/Users/pat/Library/Application Support/Ornetic/link-relay")

    /// The recorded path is not in its standard form, and the real path is another text altogether, so the
    /// tests can tell which one a selector was made from.
    static func ref(_ tool: Identity.Tool, isDefault: Bool, recorded: String = "/Users/pat/Accounts/extra/../work",
                    real: String = "/Volumes/Data/Accounts/work") -> AccountRef {
        AccountRef(slug: "work", tool: tool, isDefault: isDefault, recordedPath: recorded, realPath: real,
                   folder: DirIdentity(device: 1, inode: 2))
    }

    static func build(_ ref: AccountRef, parent: [String: String] = [:], home: URL = home,
                      childPath: String = childPath, relay: Env.Relay? = nil) -> Env.Built? {
        Env.build(for: ref, parent: parent, home: home, childPath: childPath, relay: relay)
    }

    /// The four kinds of login, each with every name its environment holds, written out in full.
    static let cases: [(name: String, ref: AccountRef, relay: Env.Relay?, names: Set<String>)] = [
        ("Claude Code, default account", ref(.claude, isDefault: true), relay,
         ["HOME", "USER", "LOGNAME", "PATH", "TMPDIR", "LANG", "SHELL", "TERM", "NO_COLOR", "DISABLE_AUTOUPDATER",
          "BROWSER", "ORNETIC_LOGIN_SOCKET"]),
        ("Claude Code, another account", ref(.claude, isDefault: false), relay,
         ["HOME", "USER", "LOGNAME", "PATH", "TMPDIR", "LANG", "SHELL", "TERM", "NO_COLOR", "DISABLE_AUTOUPDATER",
          "BROWSER", "ORNETIC_LOGIN_SOCKET", "CLAUDE_CONFIG_DIR"]),
        ("Codex, default account", ref(.codex, isDefault: true), nil,
         ["HOME", "USER", "LOGNAME", "PATH", "TMPDIR", "LANG", "SHELL", "TERM", "NO_COLOR", "DISABLE_AUTOUPDATER"]),
        ("Codex, another account", ref(.codex, isDefault: false), nil,
         ["HOME", "USER", "LOGNAME", "PATH", "TMPDIR", "LANG", "SHELL", "TERM", "NO_COLOR", "DISABLE_AUTOUPDATER",
          "CODEX_HOME"]),
    ]

    /// The five plain values taken from the parent.
    static let copied: [String: String] = [
        "USER": "pat-in-parent",
        "LOGNAME": "pat-at-the-console",
        "TMPDIR": "/var/folders/ab/cdef/T/",
        "SHELL": "/opt/homebrew/bin/fish",
        "LANG": "de_DE.UTF-8",
    ]

    /// Everything a parent's environment could hold that must not reach the tool. Each value carries the same
    /// mark, so one that got through anywhere is found.
    static let refused: [String: String] = {
        let names = [
            // Keys, tokens and service addresses of the providers.
            "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "ANTHROPIC_MODEL",
            "ANTHROPIC_CUSTOM_HEADERS", "ANTHROPIC_BEDROCK_BASE_URL",
            "OPENAI_API_KEY", "OPENAI_BASE_URL", "OPENAI_ORG_ID", "OPENAI_ORGANIZATION",
            "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_ENTRYPOINT",
            "CLAUDE_CODE_API_KEY_HELPER_TTL_MS", "CLAUDE_CODE_SKIP_AUTH",
            // Every setting of Codex but the one that names the account's folder.
            "CODEX_API_KEY", "CODEX_ACCESS_TOKEN", "CODEX_AUTHAPI_BASE_URL", "CODEX_REFRESH_TOKEN_URL_OVERRIDE",
            "CODEX_REVOKE_TOKEN_URL_OVERRIDE", "CODEX_APP_SERVER_LOGIN_CLIENT_ID", "CODEX_INTERNAL_ORIGINATOR_OVERRIDE",
            "CODEX_AGENT_IDENTITY_TOKEN", "CODEX_AGENT_IDENTITY_KEY", "CODEX_CA_CERTIFICATE", "CODEX_SANDBOX",
            "CODEX_SQLITE_HOME", "CODEX_AUTH", "CODEX_HOME_OLD",
            // What changes how a program is loaded or run.
            "NODE_OPTIONS", "NODE_PATH", "NODE_EXTRA_CA_CERTS", "NODE_TLS_REJECT_UNAUTHORIZED",
            "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH", "DYLD_FRAMEWORK_PATH", "DYLD_FALLBACK_LIBRARY_PATH",
            "LD_PRELOAD", "BUN_OPTIONS", "ELECTRON_RUN_AS_NODE",
            // Proxies and certificates, in both spellings.
            "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "all_proxy", "no_proxy",
            "SSL_CERT_FILE", "SSL_CERT_DIR", "REQUESTS_CA_BUNDLE", "CURL_CA_BUNDLE",
            // The names the builder sets itself: the parent's own values of them are never used.
            "HOME", "PATH", "BROWSER", "ORNETIC_LOGIN_SOCKET", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "TERM", "NO_COLOR",
            "DISABLE_AUTOUPDATER",
            // Near misses of the five copied names: a name is taken only when it is exactly the listed one.
            "user", "User", "logname", "tmpdir", "shell", "lang", "USERNAME", "LOGNAME2", "TMPDIR_OLD", "SHELLOPTS",
            "LANGUAGE", "LC_ALL", "LC_CTYPE", "_USER", "USER ",
            // Other things often found in an environment.
            "SSH_AUTH_SOCK", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "GITHUB_TOKEN", "GH_TOKEN", "XDG_CONFIG_HOME",
            "XPC_SERVICE_NAME", "__CFBundleIdentifier", "COLORTERM", "FORCE_COLOR", "EDITOR", "PWD", "OLDPWD", "",
        ]
        var out: [String: String] = [:]
        for name in names { out[name] = "/refused/\(name.lowercased())" }
        return out
    }()

    static func hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: What is in it

    @Test func onlyTheListedNamesArePresent() throws {
        for item in Self.cases {
            let built = try #require(Self.build(item.ref, relay: item.relay), "\(item.name)")
            #expect(Set(built.values.keys) == item.names, "\(item.name)")
            #expect(built.values.count == item.names.count, "\(item.name)")
        }
        // The cases differ only in the names that belong to the tool and the account.
        #expect(Self.cases.map { $0.names.count } == [12, 13, 10, 11])
    }

    @Test func theFixedValuesAreExact() throws {
        for item in Self.cases {
            let values = try #require(Self.build(item.ref, parent: Self.copied, relay: item.relay), "\(item.name)").values
            #expect(values["HOME"] == "/Users/pat", "\(item.name)")
            #expect(values["PATH"] == "/Users/pat/.local/bin:/opt/homebrew/bin:/usr/bin:/bin", "\(item.name)")
            #expect(values["TERM"] == "dumb", "\(item.name)")
            #expect(values["NO_COLOR"] == "1", "\(item.name)")
            #expect(values["DISABLE_AUTOUPDATER"] == "1", "\(item.name)")
            #expect(values["USER"] == "pat-in-parent", "\(item.name)")
            #expect(values["LOGNAME"] == "pat-at-the-console", "\(item.name)")
            #expect(values["TMPDIR"] == "/var/folders/ab/cdef/T/", "\(item.name)")
            #expect(values["SHELL"] == "/opt/homebrew/bin/fish", "\(item.name)")
            #expect(values["LANG"] == "de_DE.UTF-8", "\(item.name)")
        }
    }

    @Test func theRelayAndTheSelectorsAreSetOnlyWhereTheyBelong() throws {
        let claudeDefault = try #require(Self.build(Self.ref(.claude, isDefault: true), relay: Self.relay)).values
        #expect(claudeDefault["BROWSER"] == "/Applications/Ornetic.app/Contents/Helpers/ornetic-open-link")
        #expect(claudeDefault["ORNETIC_LOGIN_SOCKET"] == "/Users/pat/Library/Application Support/Ornetic/link-relay")
        #expect(claudeDefault["CLAUDE_CONFIG_DIR"] == nil)
        #expect(claudeDefault["CODEX_HOME"] == nil)

        let claudeOther = try #require(Self.build(Self.ref(.claude, isDefault: false), relay: Self.relay)).values
        #expect(claudeOther["BROWSER"] == Self.relay.browser)
        #expect(claudeOther["ORNETIC_LOGIN_SOCKET"] == Self.relay.socket)
        // The recorded path in its standard form: neither as it was written down nor the real path.
        #expect(claudeOther["CLAUDE_CONFIG_DIR"] == "/Users/pat/Accounts/work")
        #expect(claudeOther["CODEX_HOME"] == nil)

        let codexDefault = try #require(Self.build(Self.ref(.codex, isDefault: true))).values
        for name in ["BROWSER", "ORNETIC_LOGIN_SOCKET", "CLAUDE_CONFIG_DIR", "CODEX_HOME"] {
            #expect(codexDefault[name] == nil, "\(name)")
        }

        let codexOther = try #require(Self.build(Self.ref(.codex, isDefault: false))).values
        // The folder's real path, exactly.
        #expect(codexOther["CODEX_HOME"] == "/Volumes/Data/Accounts/work")
        for name in ["BROWSER", "ORNETIC_LOGIN_SOCKET", "CLAUDE_CONFIG_DIR"] {
            #expect(codexOther[name] == nil, "\(name)")
        }
    }

    // MARK: What never gets in

    @Test func aParentFullOfRefusedNamesChangesNothingButTheFiveCopiedValues() throws {
        var stuffed = Self.refused
        for (name, value) in Self.copied { stuffed[name] = value }
        #expect(stuffed.count == Self.refused.count + 5)

        for item in Self.cases {
            let plain = try #require(Self.build(item.ref, parent: Self.copied, relay: item.relay), "\(item.name)")
            let built = try #require(Self.build(item.ref, parent: stuffed, relay: item.relay), "\(item.name)")
            #expect(built == plain, "\(item.name)")
            #expect(Set(built.values.keys) == item.names, "\(item.name)")
            // No refused value got in under any name.
            #expect(built.values.values.filter { $0.contains("/refused/") }.isEmpty, "\(item.name)")
            #expect(built.list.filter { $0.contains("/refused/") }.isEmpty, "\(item.name)")
            // The names the builder sets itself keep its own values.
            #expect(built.values["HOME"] == "/Users/pat", "\(item.name)")
            #expect(built.values["PATH"] == Self.childPath, "\(item.name)")
            #expect(built.values["TERM"] == "dumb", "\(item.name)")
            #expect(built.values["NO_COLOR"] == "1", "\(item.name)")
            #expect(built.values["DISABLE_AUTOUPDATER"] == "1", "\(item.name)")
        }
    }

    @Test func noRefusedNameGetsInOnItsOwn() throws {
        // One at a time, with nothing else in the parent: no name rides in because another is missing.
        for item in Self.cases {
            let empty = try #require(Self.build(item.ref, relay: item.relay), "\(item.name)")
            for (name, value) in Self.refused {
                let built = try #require(Self.build(item.ref, parent: [name: value], relay: item.relay))
                #expect(built == empty, "\(item.name): \(name)")
            }
        }
    }

    @Test func aSelectorOrARelayNameInTheParentIsNeverTakenOver() throws {
        let parent = [
            "CLAUDE_CONFIG_DIR": "/Users/pat/Accounts/someone-else",
            "CODEX_HOME": "/Users/pat/Accounts/someone-else",
            "BROWSER": "/usr/bin/open",
            "ORNETIC_LOGIN_SOCKET": "/tmp/another-socket",
        ]
        // A default account gets no selector, and Codex gets no relay, whatever the parent says.
        let codex = try #require(Self.build(Self.ref(.codex, isDefault: true), parent: parent)).values
        for name in parent.keys { #expect(codex[name] == nil, "\(name)") }
        let claude = try #require(Self.build(Self.ref(.claude, isDefault: true), parent: parent, relay: Self.relay)).values
        #expect(claude["CLAUDE_CONFIG_DIR"] == nil)
        #expect(claude["CODEX_HOME"] == nil)
        #expect(claude["BROWSER"] == Self.relay.browser)
        #expect(claude["ORNETIC_LOGIN_SOCKET"] == Self.relay.socket)
        // Another account gets its own folder, not the parent's.
        let other = try #require(Self.build(Self.ref(.claude, isDefault: false), parent: parent, relay: Self.relay)).values
        #expect(other["CLAUDE_CONFIG_DIR"] == "/Users/pat/Accounts/work")
        let codexOther = try #require(Self.build(Self.ref(.codex, isDefault: false), parent: parent)).values
        #expect(codexOther["CODEX_HOME"] == "/Volumes/Data/Accounts/work")
        #expect(codexOther["CLAUDE_CONFIG_DIR"] == nil)
    }

    @Test func theRealEnvironmentOfThisProcessAddsNoName() throws {
        // The parent here is whatever this test run was started with.
        let env = PDEnvironment(home: Self.home, appSupport: URL(fileURLWithPath: "/Users/pat/data"),
                                childPATH: Self.childPath)
        for item in Self.cases {
            let built = try #require(Env.build(for: item.ref, relay: item.relay, env), "\(item.name)")
            #expect(Set(built.values.keys) == item.names, "\(item.name)")
            #expect(built.values["HOME"] == "/Users/pat", "\(item.name)")
            #expect(built.values["PATH"] == Self.childPath, "\(item.name)")
            #expect(built.values["TERM"] == "dumb", "\(item.name)")
            // With a parent handed over, it is the same as building from the parts.
            #expect(Env.build(for: item.ref, relay: item.relay, env, parent: Self.copied)
                == Self.build(item.ref, parent: Self.copied, relay: item.relay), "\(item.name)")
            #expect(Env.build(for: item.ref, relay: item.relay, env, parent: ProcessInfo.processInfo.environment)
                == built, "\(item.name)")
        }
    }

    // MARK: Values the parent does not give

    @Test func aMissingValueGetsItsFixedStandIn() throws {
        for item in Self.cases {
            let values = try #require(Self.build(item.ref, relay: item.relay), "\(item.name)").values
            // The user's name is the last part of the home folder's path.
            #expect(values["USER"] == "pat", "\(item.name)")
            #expect(values["LOGNAME"] == "pat", "\(item.name)")
            #expect(values["TMPDIR"] == "/tmp", "\(item.name)")
            #expect(values["SHELL"] == "/bin/zsh", "\(item.name)")
            #expect(values["LANG"] == "en_US.UTF-8", "\(item.name)")
        }
        #expect(Env.defaultLanguage == "en_US.UTF-8")
        #expect(Env.defaultTemporaryFolder == "/tmp")
        #expect(Env.defaultShell == "/bin/zsh")
    }

    @Test func anEmptyValueOrOneWithAZeroByteCountsAsMissing() throws {
        let ref = Self.ref(.codex, isDefault: true)
        let standIn = try #require(Self.build(ref)).values
        for bad in ["", "\0", "pat\0", "\0pat", "a\0b"] {
            for name in Self.copied.keys {
                var parent = Self.copied
                parent[name] = bad
                let values = try #require(Self.build(ref, parent: parent)).values
                #expect(values[name] == standIn[name], "\(name)")
                // The other four are still the parent's.
                for other in Self.copied.keys where other != name {
                    #expect(values[other] == Self.copied[other], "\(name): \(other)")
                }
            }
        }
        // No value of the result ever holds a zero byte.
        let all = Dictionary(uniqueKeysWithValues: Self.copied.keys.map { ($0, "x\0y") })
        let values = try #require(Self.build(ref, parent: all)).values
        #expect(values == standIn)
        #expect(values.values.filter { $0.utf8.contains(0) || $0.isEmpty }.isEmpty)
    }

    @Test func eachCopiedValueComesFromItsOwnNameOnly() throws {
        let ref = Self.ref(.codex, isDefault: true)
        let standIn = try #require(Self.build(ref)).values
        for name in Self.copied.keys {
            // The two that are paths are full paths here, or they would not be taken at all.
            let only = Self.paths.contains(name) ? "/only-\(name)" : "only-\(name)"
            let values = try #require(Self.build(ref, parent: [name: only])).values
            #expect(values[name] == only, "\(name)")
            #expect(values[name] != standIn[name], "\(name)")
            for other in Self.copied.keys where other != name {
                #expect(values[other] == standIn[other], "\(name): \(other)")
            }
        }
    }

    // MARK: The two values that are paths

    /// The two of the five copied values that name a place.
    static let paths: Set<String> = ["TMPDIR", "SHELL"]
    /// Texts that are not a full path: each means another place in every folder the tool works in.
    static let relativePaths = ["tmp", "./tmp", "../tmp", "~/tmp", "var/folders/ab/T/", " /tmp", "bin/zsh", "zsh", "."]

    @Test func aRelativeFolderForShortLivedFilesIsNotTaken() throws {
        for item in Self.cases {
            for relative in Self.relativePaths {
                var parent = Self.copied
                parent["TMPDIR"] = relative
                let values = try #require(Self.build(item.ref, parent: parent, relay: item.relay),
                                          "\(item.name): \(relative)").values
                #expect(values["TMPDIR"] == "/tmp", "\(item.name): \(relative)")
                // The other four are still the parent's, the shell among them.
                for other in Self.copied.keys where other != "TMPDIR" {
                    #expect(values[other] == Self.copied[other], "\(item.name): \(relative): \(other)")
                }
                #expect(Set(values.keys) == item.names, "\(item.name): \(relative)")
            }
        }
    }

    @Test func aRelativeShellIsNotTaken() throws {
        for item in Self.cases {
            for relative in Self.relativePaths {
                var parent = Self.copied
                parent["SHELL"] = relative
                let values = try #require(Self.build(item.ref, parent: parent, relay: item.relay),
                                          "\(item.name): \(relative)").values
                #expect(values["SHELL"] == "/bin/zsh", "\(item.name): \(relative)")
                for other in Self.copied.keys where other != "SHELL" {
                    #expect(values[other] == Self.copied[other], "\(item.name): \(relative): \(other)")
                }
                #expect(Set(values.keys) == item.names, "\(item.name): \(relative)")
            }
        }
    }

    @Test func aFullPathIsTakenAsItIsAndOnlyThePathsMustBeFull() throws {
        let ref = Self.ref(.codex, isDefault: true)
        // Full paths are kept to the letter, whatever they look like after the first slash.
        for full in ["/", "/tmp", "/var/folders/ab/cdef/T/", "/private/tmp/../tmp", "/opt/homebrew/bin/fish", "/with space/sh"] {
            for name in Self.paths {
                var parent = Self.copied
                parent[name] = full
                let values = try #require(Self.build(ref, parent: parent)).values
                #expect(values[name] == full, "\(name): \(full)")
            }
        }
        // Both relative at once: both stand-ins, and the three that are not paths are untouched.
        var both = Self.copied
        both["TMPDIR"] = "tmp"
        both["SHELL"] = "fish"
        let values = try #require(Self.build(ref, parent: both)).values
        #expect(values["TMPDIR"] == "/tmp")
        #expect(values["SHELL"] == "/bin/zsh")
        #expect(values["USER"] == "pat-in-parent")
        #expect(values["LOGNAME"] == "pat-at-the-console")
        #expect(values["LANG"] == "de_DE.UTF-8")
        // The three that are not paths need no slash: a name or a language never starts with one.
        for name in Self.copied.keys where !Self.paths.contains(name) {
            let taken = try #require(Self.build(ref, parent: [name: "no-slash"])).values
            #expect(taken[name] == "no-slash", "\(name)")
        }
        // No value that names a place is ever relative, whatever the parent says.
        for item in Self.cases {
            let all = Dictionary(uniqueKeysWithValues: Self.copied.keys.map { ($0, "relative/\($0)") })
            let built = try #require(Self.build(item.ref, parent: all, relay: item.relay), "\(item.name)").values
            for name in ["HOME", "TMPDIR", "SHELL", "BROWSER", "ORNETIC_LOGIN_SOCKET", "CLAUDE_CONFIG_DIR", "CODEX_HOME"] {
                guard let value = built[name] else { continue }
                #expect(value.hasPrefix("/"), "\(item.name): \(name)")
            }
        }
    }

    // MARK: When there is no environment to build

    @Test func antigravityHasNoLoginInsideOrnetic() throws {
        for isDefault in [true, false] {
            #expect(Self.build(Self.ref(.antigravity, isDefault: isDefault)) == nil)
            #expect(Self.build(Self.ref(.antigravity, isDefault: isDefault), relay: Self.relay) == nil)
            #expect(Self.build(Self.ref(.antigravity, isDefault: isDefault), parent: Self.copied, relay: Self.relay) == nil)
        }
    }

    @Test func claudeCodeNeedsTheWholeRelayAndCodexTakesNone() throws {
        for isDefault in [true, false] {
            #expect(Self.build(Self.ref(.claude, isDefault: isDefault)) == nil)
            #expect(Self.build(Self.ref(.codex, isDefault: isDefault), relay: Self.relay) == nil)
            let bad = ["", "relative/helper", "./helper", "helper", "~/helper", " /space/first", "/zero\0byte", "\0"]
            for path in bad {
                #expect(Self.build(Self.ref(.claude, isDefault: isDefault),
                                   relay: Env.Relay(browser: path, socket: Self.relay.socket)) == nil, "browser \(path)")
                #expect(Self.build(Self.ref(.claude, isDefault: isDefault),
                                   relay: Env.Relay(browser: Self.relay.browser, socket: path)) == nil, "socket \(path)")
            }
        }
    }

    @Test func aSelectorThatIsNotAFullPathGivesNoEnvironment() throws {
        for path in ["", "relative/folder", "./folder", "~/folder", "folder", "/zero\0byte"] {
            #expect(Self.build(Self.ref(.claude, isDefault: false, recorded: path), relay: Self.relay) == nil, "\(path)")
            #expect(Self.build(Self.ref(.codex, isDefault: false, real: path)) == nil, "\(path)")
            // A default account has no selector, so its folder's path plays no part.
            #expect(Self.build(Self.ref(.claude, isDefault: true, recorded: path, real: path), relay: Self.relay) != nil,
                    "\(path)")
            #expect(Self.build(Self.ref(.codex, isDefault: true, recorded: path, real: path)) != nil, "\(path)")
        }
        // Each tool's selector comes from its own path: the other one may be anything.
        #expect(Self.build(Self.ref(.claude, isDefault: false, real: "relative"), relay: Self.relay)?
            .values["CLAUDE_CONFIG_DIR"] == "/Users/pat/Accounts/work")
        #expect(Self.build(Self.ref(.codex, isDefault: false, recorded: "relative"))?
            .values["CODEX_HOME"] == "/Volumes/Data/Accounts/work")
    }

    @Test func aHomeFolderOrChildPathThatCannotBeUsedGivesNoEnvironment() throws {
        let ref = Self.ref(.codex, isDefault: true)
        #expect(Self.build(ref, home: URL(fileURLWithPath: "/")) == nil)
        let relative = try #require(URL(string: "relative/pat"))
        #expect(relative.path == "relative/pat")
        #expect(Self.build(ref, home: relative) == nil)
        #expect(Self.build(ref, childPath: "") == nil)
        #expect(Self.build(ref, childPath: "/usr/bin\0:/bin") == nil)
        // The parent's own values do not stand in for them.
        #expect(Self.build(ref, parent: ["HOME": "/Users/pat", "PATH": "/usr/bin", "USER": "pat", "LOGNAME": "pat"],
                           childPath: "") == nil)
        #expect(Self.build(ref, parent: ["HOME": "/Users/pat", "PATH": "/usr/bin", "USER": "pat", "LOGNAME": "pat"],
                           home: relative) == nil)
    }

    // MARK: The selector and the Keychain name

    @Test func claudeCodeIsStartedWithTheVeryTextItsKeychainNameIsMadeFrom() throws {
        // Claude Code names its Keychain entry after the text of the selector. If Ornetic looked under a name
        // made from another spelling of the folder, it would look in the wrong place.
        let spellings = ["/Users/pat/Accounts/extra/../work", "/Users/pat/Accounts/work/", "/Users/pat/Accounts/./work",
                         "/Users/pat//Accounts/work", "/Users/pat/Accounts/work"]
        for recorded in spellings {
            let ref = Self.ref(.claude, isDefault: false, recorded: recorded)
            let selector = try #require(Self.build(ref, relay: Self.relay)?.values["CLAUDE_CONFIG_DIR"], "\(recorded)")
            #expect(selector == AccountLoginProbe.startPath(recorded), "\(recorded)")
            #expect(selector == "/Users/pat/Accounts/work", "\(recorded)")
            let name = try #require(AccountLoginProbe.storeName(ref), "\(recorded)")
            #expect(name.service == "Claude Code-credentials-" + String(Self.hex(selector).prefix(8)), "\(recorded)")
            #expect(name.account == nil, "\(recorded)")
        }
        // The default account has no selector, and its Keychain name carries no folder.
        let plain = Self.ref(.claude, isDefault: true)
        #expect(Self.build(plain, relay: Self.relay)?.values["CLAUDE_CONFIG_DIR"] == nil)
        #expect(AccountLoginProbe.storeName(plain)?.service == "Claude Code-credentials")
    }

    @Test func codexIsStartedWithTheVeryTextItsKeychainNameIsMadeFrom() throws {
        let ref = Self.ref(.codex, isDefault: false)
        let selector = try #require(Self.build(ref)?.values["CODEX_HOME"])
        #expect(selector == ref.realPath)
        let name = try #require(AccountLoginProbe.storeName(ref))
        #expect(name.service == "Codex Auth")
        #expect(name.account == "cli|" + String(Self.hex(selector).prefix(16)))
    }

    // MARK: The list

    @Test func theListIsSortedByNameAndTheSameEveryTime() throws {
        let codex = try #require(Self.build(Self.ref(.codex, isDefault: false)))
        #expect(codex.list == [
            "CODEX_HOME=/Volumes/Data/Accounts/work",
            "DISABLE_AUTOUPDATER=1",
            "HOME=/Users/pat",
            "LANG=en_US.UTF-8",
            "LOGNAME=pat",
            "NO_COLOR=1",
            "PATH=/Users/pat/.local/bin:/opt/homebrew/bin:/usr/bin:/bin",
            "SHELL=/bin/zsh",
            "TERM=dumb",
            "TMPDIR=/tmp",
            "USER=pat",
        ])
        let claude = try #require(Self.build(Self.ref(.claude, isDefault: false), parent: Self.copied, relay: Self.relay))
        #expect(claude.list == [
            "BROWSER=/Applications/Ornetic.app/Contents/Helpers/ornetic-open-link",
            "CLAUDE_CONFIG_DIR=/Users/pat/Accounts/work",
            "DISABLE_AUTOUPDATER=1",
            "HOME=/Users/pat",
            "LANG=de_DE.UTF-8",
            "LOGNAME=pat-at-the-console",
            "NO_COLOR=1",
            "ORNETIC_LOGIN_SOCKET=/Users/pat/Library/Application Support/Ornetic/link-relay",
            "PATH=/Users/pat/.local/bin:/opt/homebrew/bin:/usr/bin:/bin",
            "SHELL=/opt/homebrew/bin/fish",
            "TERM=dumb",
            "TMPDIR=/var/folders/ab/cdef/T/",
            "USER=pat-in-parent",
        ])
        for item in Self.cases {
            let first = try #require(Self.build(item.ref, parent: Self.copied, relay: item.relay), "\(item.name)")
            for _ in 0..<20 {
                let again = try #require(Self.build(item.ref, parent: Self.copied, relay: item.relay), "\(item.name)")
                #expect(again == first, "\(item.name)")
                #expect(again.list == first.list, "\(item.name)")
            }
            #expect(first.list.count == first.values.count, "\(item.name)")
            #expect(first.list == first.list.sorted(), "\(item.name)")
            // Every entry is a name, one equals sign and the value, and no name comes twice.
            let names = first.list.map { entry in String(entry.prefix(while: { $0 != "=" })) }
            #expect(Set(names) == item.names, "\(item.name)")
            #expect(names.count == Set(names).count, "\(item.name)")
        }
    }
}
