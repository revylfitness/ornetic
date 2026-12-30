import Foundation
import ProfileKit

/// What a login inside Ornetic is known to work with. A short built-in list; nothing outside it is ever in-app.
///
/// An entry matches only if every value it is bound to matches at the moment of a press. A mismatch is never
/// accepted in part: after a CLI update its hash no longer matches, and Log In opens Terminal.
public struct AccountLoginCapabilities: Hashable, Sendable {
    /// The private browser window, as it was checked.
    public struct Window: Hashable, Sendable {
        public var macOSMajor: Int
        /// The default browser's identifier.
        public var browser: String
        public var browserMajor: Int

        public init(macOSMajor: Int, browser: String, browserMajor: Int) {
            self.macOSMajor = macOSMajor
            self.browser = browser
            self.browserMajor = browserMajor
        }
    }

    /// What was recorded from the CLI, which is also what Ornetic accepts from it.
    public enum Route: Hashable, Sendable {
        /// Claude Code hands over a login link of this shape.
        case claudeLink(AccountLoginLinkPolicy)
        /// Codex shows a one-time code in these lines.
        case codexPrompt(AccountLoginPrompt.Recorded)

        public var tool: Identity.Tool {
            switch self {
            case .claudeLink: .claude
            case .codexPrompt: .codex
            }
        }
    }

    /// One build of a CLI whose first login was checked.
    public struct CLI: Hashable, Sendable {
        public var tool: Identity.Tool
        /// The SHA-256 of the CLI's program, as 64 lowercase hex characters.
        public var sha256: String
        /// The CLI's version text. For display only; it never decides a match.
        public var version: String
        /// What the check was read against: the date of the provider's pages, or the source tag.
        public var basis: String
        public var route: Route

        public init(tool: Identity.Tool, sha256: String, version: String, basis: String, route: Route) {
            self.tool = tool
            self.sha256 = sha256
            self.version = version
            self.basis = basis
            self.route = route
        }

        /// Whether the entry can match at all. It cannot when its hash isn't one, when it names nothing it was
        /// read against, or when its recorded result belongs to another CLI.
        public var isWhole: Bool {
            route.tool == tool && !basis.isEmpty && sha256.utf8.count == 64 && sha256.utf8.allSatisfy {
                (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0)
            }
        }
    }

    /// What this Mac is like at the moment of a press. A value that couldn't be read is nil and matches nothing.
    public struct Machine: Hashable, Sendable {
        public var macOSMajor: Int?
        public var browser: String?
        public var browserMajor: Int?

        public init(macOSMajor: Int?, browser: String?, browserMajor: Int?) {
            self.macOSMajor = macOSMajor
            self.browser = browser
            self.browserMajor = browserMajor
        }
    }

    public var windows: [Window]
    public var clis: [CLI]

    public init(windows: [Window], clis: [CLI]) {
        self.windows = windows
        self.clis = clis
    }

    /// Nothing is in-app.
    public static let none = AccountLoginCapabilities(windows: [], clis: [])

    /// What was checked: the browser window on 2026-12-17, both CLIs on 2026-12-30. Each entry is a candidate until the checks with a real account pass.
    public static let builtIn = AccountLoginCapabilities(
        windows: [
            Window(macOSMajor: 27, browser: "com.apple.Safari", browserMajor: 27),
        ],
        clis: [
            CLI(tool: .claude,
                sha256: "82c0947e258f28cc8531d6d37fb367f06f2731c9bc06368a54038250c34b8d89",
                version: "2.1.358",
                basis: "2026-12-30",
                route: .claudeLink(.claudeCode_2_1_358)),
            CLI(tool: .codex,
                sha256: "f30a99714dc984876864239ef60563949b1e21421a7c9180422f51fd39186bc6",
                version: "0.172.0",
                basis: "rust-v0.172.0",
                route: .codexPrompt(.codex_0_172_0)),
        ])

    /// True if the private browser window was checked on this macOS version with this default browser.
    public func windowMatches(_ machine: Machine) -> Bool {
        guard let macOS = machine.macOSMajor, let browser = machine.browser, !browser.isEmpty,
              let major = machine.browserMajor else { return false }
        return windows.contains { $0.macOSMajor == macOS && $0.browser == browser && $0.browserMajor == major }
    }

    /// The entry for this build of a CLI, if its first login was checked. The hash is compared as it is written;
    /// one that couldn't be computed matches nothing.
    public func cli(_ tool: Identity.Tool, sha256: String?) -> CLI? {
        guard let sha256 else { return nil }
        return clis.first { $0.isWhole && $0.tool == tool && $0.sha256 == sha256 }
    }

    /// Whether Log In for this tool starts inside Ornetic. It depends only on the tool: the switch in Settings,
    /// the CLI's hash and the private browser window. It needs no account.
    public func available(_ tool: Identity.Tool, switchOn: Bool, sha256: String?, machine: Machine) -> Bool {
        AccountLoginRules.inAppAvailable(switchOn: switchOn, cliMatches: cli(tool, sha256: sha256) != nil,
                                         windowMatches: windowMatches(machine))
    }
}
