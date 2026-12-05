import Foundation
import ProfileKit

/// Every word the user reads goes through here. The engine's vocabulary (profile, catalog, drift…) never reaches the screen.
public enum Copy {
    /// Words that must never appear in the UI (tested on presenter output and on the live accessibility tree).
    public static let banned = ["drift", "catalog", "set", "sets", "tracked", "tracking", "managed", "unmanaged", "reconcile",
                                "profile", "profiles", "fix", "plan", "plans", "journal", "finding", "findings", "explicit",
                                "source", "own copy", "override", "overrides", "sign in", "signed in", "sign-in"]
    /// The first banned word in `s`, if any (whole words, any case).
    public static func bannedWord(in s: String, ignoring names: [String] = []) -> String? {
        var t = s
        for a in names where !a.isEmpty { t = t.replacingOccurrences(of: a, with: " ") }
        let lower = t.lowercased()
        for w in banned {
            let pattern = "(?<![a-z0-9_-])" + NSRegularExpression.escapedPattern(for: w) + "(?![a-z0-9_-])"
            if lower.range(of: pattern, options: .regularExpression) != nil { return w }
        }
        return nil
    }

    /// Rewrites engine messages (errors, warnings) in plain words.
    public static func scrub(_ s: String) -> String {
        var t = s
        let map: [(String, String)] = [
            ("open Claude Code with this profile once first", "open Claude with this account once first"),
            ("catalog servers", "servers"), ("the catalog's", "the shared"), ("The catalog", "The server list"), ("the catalog", "the server list"),
            ("catalog", "server list"), ("Catalog", "Server list"),
            ("profiles", "accounts"), ("Profiles", "Accounts"), ("profile", "account"), ("Profile", "Account"),
            ("override problem", "per-account value problem"), ("overrides", "per-account values"), ("override", "per-account value"),
            ("Open Drift to keep the edit or restore the server list version.", "Use Review to choose which version to keep."),
            ("drift", "changes"), ("Drift", "Changes"),
            ("tracking", "keeping in step"), ("tracked", "kept in step"), ("Track", "Keep in step"),
            ("unmanaged", "not kept in step"), ("managed", "kept in step"),
            ("plan", "change"), ("Plan", "Change"), ("journal", "history"), ("Journal", "History"),
        ]
        for (a, b) in map {
            let pattern = "(?<![A-Za-z0-9_-])" + NSRegularExpression.escapedPattern(for: a) + "(?![A-Za-z0-9_-])"
            t = t.replacingOccurrences(of: pattern, with: b, options: .regularExpression)
        }
        return t
    }

    /// The name shown for an account.
    public static func name(_ i: Identity) -> String {
        if i.slug == "claude-explicit" || i.displayName.contains("(explicit)") { return "Default (separate login)" }
        return i.displayName
    }

    /// "Default", "Default and 2", "Default, 2 and api", "Default, 2 and 3 more".
    public static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        case 3: return "\(names[0]), \(names[1]) and \(names[2])"
        default: return "\(names[0]), \(names[1]) and \(names.count - 2) more"
        }
    }

    public static func count(_ n: Int, _ one: String, _ many: String? = nil) -> String {
        "\(n) \(n == 1 ? one : (many ?? one + "s"))"
    }

    public static func login(_ st: ProfileStatus?) -> String {
        guard let st else { return "Not found" }
        if let e = st.email { return e }
        switch st.kind {
        case .subscription: return "Subscription"
        case .apiViaSettings: return "API key"
        case .orgManaged: return "Organization"
        case .notLoggedIn: return "Not logged in"
        case .loggedIn: return "Logged in"
        case .notNeeded: return "Not needed"
        }
    }
}
