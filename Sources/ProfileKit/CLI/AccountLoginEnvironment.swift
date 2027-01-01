import Foundation

/// The environment a login's command-line tool is started with.
///
/// It is built from nothing. Only the names set in `build` ever appear, and of the parent's environment only
/// five plain values are taken, each by its exact name. So no key, token, service address, proxy, certificate
/// or loader setting that happens to be in Ornetic's own environment, and nothing saved with the account, can
/// reach the tool. A selector or a relay name in the parent's environment is never taken over either. The
/// two of the five that are paths, the folder for short-lived files and the shell, are taken only when they
/// are full paths: the tool must not be handed a path that means another place in every folder it works in.
public enum AccountLoginEnvironment {
    /// The link relay's two paths. Claude Code is told to open a link with the first; the helper at the first
    /// finds Ornetic at the second.
    public struct Relay: Sendable, Equatable {
        public var browser: String
        public var socket: String

        public init(browser: String, socket: String) {
            self.browser = browser
            self.socket = socket
        }
    }

    public struct Built: Sendable, Equatable {
        public let values: [String: String]

        /// `NAME=value`, sorted by name: the same values give the same list every time.
        public var list: [String] { values.keys.sorted().map { "\($0)=\(values[$0] ?? "")" } }
    }

    /// The language used when the parent names none.
    static let defaultLanguage = "en_US.UTF-8"
    /// The folder for short-lived files used when the parent names none, or names one that is not a full path.
    static let defaultTemporaryFolder = "/tmp"
    /// The shell used when the parent names none, or names one that is not a full path.
    static let defaultShell = "/bin/zsh"

    /// The environment for logging this account in, or nil when there is none to build: Antigravity has no
    /// login inside Ornetic, Claude Code needs the relay, Codex takes none, and no value may be empty, hold a
    /// zero byte or, where it is a path, be relative.
    ///
    /// `parent` stands for Ornetic's own environment. `home` and `childPath` are Ornetic's own values: the
    /// parent's `HOME` and `PATH` are never used. The parent's `TMPDIR` and `SHELL` are used only when they
    /// start with a slash; a relative one is dropped for the fixed stand-in, like a missing one.
    public static func build(for ref: AccountRef, parent: [String: String], home: URL, childPath: String,
                             relay: Relay?) -> Built? {
        let homePath = home.path
        // The user's name, when the parent does not give it, is the last part of the home folder's path.
        let user = home.lastPathComponent
        guard absolute(homePath), usable(childPath), usable(user), !user.contains("/") else { return nil }
        var out: [String: String] = [
            "HOME": homePath,
            "PATH": childPath,
            "USER": taken("USER", from: parent) ?? user,
            "LOGNAME": taken("LOGNAME", from: parent) ?? user,
            "TMPDIR": takenPath("TMPDIR", from: parent) ?? defaultTemporaryFolder,
            "SHELL": takenPath("SHELL", from: parent) ?? defaultShell,
            "LANG": taken("LANG", from: parent) ?? defaultLanguage,
            "TERM": "dumb",
            "NO_COLOR": "1",
            "DISABLE_AUTOUPDATER": "1",
        ]
        switch ref.tool {
        case .antigravity, .grok:
            return nil
        case .claude:
            guard let relay, absolute(relay.browser), absolute(relay.socket) else { return nil }
            out["BROWSER"] = relay.browser
            out["ORNETIC_LOGIN_SOCKET"] = relay.socket
            if !ref.isDefault {
                // Claude Code names its Keychain entry after this very text, so it is the same text the
                // check of the Keychain works from.
                guard absolute(ref.recordedPath) else { return nil }
                let folder = AccountLoginProbe.startPath(ref.recordedPath)
                guard absolute(folder) else { return nil }
                out["CLAUDE_CONFIG_DIR"] = folder
            }
        case .codex:
            guard relay == nil else { return nil }
            if !ref.isDefault {
                guard absolute(ref.realPath) else { return nil }
                out["CODEX_HOME"] = ref.realPath
            }
        }
        return Built(values: out)
    }

    /// The same, with Ornetic's own home folder and child path, and the environment Ornetic itself runs in.
    public static func build(for ref: AccountRef, relay: Relay?, _ env: PDEnvironment,
                             parent: [String: String] = ProcessInfo.processInfo.environment) -> Built? {
        build(for: ref, parent: parent, home: env.home, childPath: env.childPATH, relay: relay)
    }

    /// One of the five plain values of the parent, or nil when it is missing, empty or holds a zero byte.
    private static func taken(_ name: String, from parent: [String: String]) -> String? {
        guard let value = parent[name], usable(value) else { return nil }
        return value
    }

    /// One of the two of them that are paths, or nil when it is missing, empty, holds a zero byte or does not
    /// start with a slash.
    private static func takenPath(_ name: String, from parent: [String: String]) -> String? {
        guard let value = taken(name, from: parent), absolute(value) else { return nil }
        return value
    }

    private static func usable(_ value: String) -> Bool { !value.isEmpty && !value.utf8.contains(0) }

    private static func absolute(_ path: String) -> Bool { usable(path) && path.hasPrefix("/") }
}
