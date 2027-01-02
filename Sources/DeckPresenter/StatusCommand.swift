import Foundation
import ProfileKit

/// `pdctl status [--demo [scenario]] [--json]`: the main screen as text. Read-only.
public enum StatusCommand {
    public static func run(_ args: [String]) -> Int32 {
        CommandInput.with(args) { Swift.print(render($0, json: args.contains("--json"))) }
    }

    /// The main screen as text, or as JSON. With a Codex account, Claude's accounts are under "Claude Code" and
    /// Codex's under "Codex", as on the app's pages; without one, Claude's are under "Accounts".
    public static func render(_ i: DeckInput, json: Bool) -> String {
        let st = Presenter.statusLine(i)
        let accounts = Presenter.accountRows(i)
        let servers = Presenter.serverRows(i)
        if json {
            var o: [String: Any] = ["status": st.text, "allGood": st.allGood]
            if let b = st.button { o["button"] = b }
            o["accounts"] = accounts.map { a -> [String: Any] in
                var d: [String: Any] = ["id": a.id, "name": a.name, "detail": a.detail, "tool": a.tool.rawValue,
                                        "button": a.primary == .open ? "Open" : "Log In"]
                if let n = a.note { d["note"] = n }
                return d
            }
            o["servers"] = servers.map { s -> [String: Any] in
                var d: [String: Any] = ["name": s.name, "usesKeys": s.usesKeys]
                if let x = s.detail { d["detail"] = x }
                if let b = s.button { d["button"] = b }
                return d
            }
            guard let data = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]) else { return "{}" }
            return String(decoding: data, as: UTF8.self)
        }
        var lines: [String] = []
        func add(_ line: String) {
            var l = line
            while l.last == " " { l.removeLast() }
            lines.append(l)
        }
        add(st.text)
        if let b = st.button { add("  → \(b)") }
        let w = max(8, accounts.map(\.name.count).max() ?? 0)
        func list(_ heading: String, _ rows: [AccountRow]) {
            guard !rows.isEmpty else { return }
            add("\n\(heading)")
            for a in rows {
                add("  \(a.name.padding(toLength: w, withPad: " ", startingAt: 0))  \(a.detail)\(a.note.map { "  (\($0))" } ?? "")\(a.primary == .logIn ? "  [Log In]" : "")")
            }
        }
        list(Presenter.claudeAccountsHeading(i), accounts.filter { $0.tool == .claude })
        list(Presenter.codexAccountsHeading, accounts.filter { $0.tool == .codex })
        list(Presenter.grokAccountsHeading, accounts.filter { $0.tool == .grok })
        list(Presenter.antigravityAccountsHeading, accounts.filter { $0.tool == .antigravity })
        if !servers.isEmpty {
            add("\nServers")
            let sw = max(8, servers.map(\.name.count).max() ?? 0)
            for s in servers {
                add("  \(s.name.padding(toLength: sw, withPad: " ", startingAt: 0))\(s.usesKeys ? "  🔑" : "")\(s.detail.map { "  \($0)" } ?? "")\(s.button.map { "  [\($0)]" } ?? "")")
            }
        }
        if i.hiddenCount > 0 { add("\n(\(Copy.count(i.hiddenCount, "hidden account")))") }
        return lines.joined(separator: "\n")
    }
}
