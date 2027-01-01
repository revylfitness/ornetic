import Darwin
import Foundation

/// This route precedes the normal scan, Claude version probe and the login shell.
public struct GrokPluginCtl {
    public static let usage = """
        pdctl plugins --grok [--json] [--demo]
        pdctl plan plugins --grok [--prepare --member MEMBER (--add-marketplace NAME | --install ID | --install-anyway ID | --update-marketplace NAME | --update-plugin ID) [--save]]
        pdctl show|apply|undo gp-ID
        pdctl reconcile --grok
        pdctl plugins resume --grok --member MEMBER [--incident gp-ID]
        pdctl plugins --grok reset-prefs
        """

    public static func handles(_ args: [String]) -> Bool {
        guard let cmd = args.first else { return false }
        return (["plugins", "plan", "reconcile"].contains(cmd) && args.contains("--grok"))
            || (["apply", "show", "undo"].contains(cmd) && args.dropFirst().contains { $0.hasPrefix("gp-") })
    }

    public static func demo(
        _ args: [String], out: @escaping (String) -> Void = { print($0) },
        err: @escaping (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
    ) -> Int32 {
        guard args.first == "plugins", args.filter({ $0 == "--demo" }).count == 1,
              !args.contains("--codex"),
              Set(args).isSubset(of: ["plugins", "--grok", "--demo", "--json"])
        else {
            err(usage)
            return 2
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ornetic-grok-demo-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let fx = try PluginFixture(home: root)
            try fx.addAccount(nil)
            try fx.setSettings()
            try GrokPluginDemo.populate(fx.env)
            return GrokPluginCtl(env: fx.env, out: out, err: err).run(args.filter { $0 != "--demo" })
        } catch {
            err(GrokPluginService.message(error))
            return 1
        }
    }

    let env: PDEnvironment, out: (String) -> Void, err: (String) -> Void, read: () -> String?
    public init(
        env: PDEnvironment, out: @escaping (String) -> Void = { print($0) },
        err: @escaping (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) },
        read: @escaping () -> String? = { readLine() }
    ) {
        self.env = env
        self.out = out
        self.err = err
        self.read = read
    }

    func foreground() -> Bool {
        isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1 && tcgetpgrp(STDIN_FILENO) == getpgrp()
    }

    func confirm(_ text: String) throws {
        try cpRequire(
            foreground(), "Open a foreground terminal to review this change. Piped input and --yes cannot approve it.")
        out(text)
        out("Type YES to confirm this review:")
        try cpRequire(read() == "YES", "Cancelled.")
    }

    static func lines(_ r: GrokPluginReport) -> [String] {
        var lines = ["Grok Build plugin sync", GrokPluginPrefs.automationReason]
        for m in r.members {
            lines.append("\n" + m.names.joined(separator: ", ") + " · " + m.id + " · " + m.home.path)
            if let blocked = m.blocked { lines.append(blocked) }
            if let group = m.group { lines.append("Follows Claude group " + group) }
            for row in m.rows {
                lines.append("  \(row.grokID) · \(row.state)" + (row.version.map { " · " + $0 } ?? "") + " — " + row.detail)
            }
            if !m.extra.isEmpty { lines.append("Grok Build only: " + m.extra.joined(separator: ", ")) }
        }
        if r.members.isEmpty { lines.append("No Grok Build accounts found.") }
        for id in r.unavailablePendingMembers {
            lines.append("Previous account " + id + " · An interrupted operation needs read-only recovery.")
        }
        for receipt in r.unavailableIncidents {
            lines.append("Previous account " + receipt.member + " · " + receipt.id + " · " + receipt.detail)
        }
        return lines
    }

    public func run(_ args: [String]) -> Int32 {
        func usage() -> Int32 {
            err(Self.usage)
            return 2
        }
        if args.contains("--codex") { return usage() }
        if args.contains("--demo") { return Self.demo(args, out: out, err: err) }
        let service = GrokPluginService(env: env)
        do {
            if let cmd = args.first, ["apply", "show", "undo"].contains(cmd) {
                if args.contains("--yes") && cmd == "apply" {
                    err("A fresh foreground review is required.")
                    return 1
                }
                guard args.count == 2, GrokPluginPlan.isID(args[1]) else { return usage() }
                if cmd == "undo" {
                    err("Ornetic cannot undo a Grok Build plugin change. Inspect it in Grok Build.")
                    return 1
                }
                if cmd == "apply" {
                    try cpRequire(foreground(), "Shared Grok Build accounts require a foreground terminal review.")
                }
                if cmd == "show" {
                    for r in try service.reviews(args[1]) { out(r.text) }
                    return 0
                }
                let remaining = try service.pendingReviews(args[1])
                for r in remaining {
                    try confirm(r.text)
                    let result = try service.apply(r)
                    out(result.detail + " " + result.timeLabel + " " + result.at.ISO8601Format())
                    if !result.outcome.satisfied { return 1 }
                }
                if remaining.isEmpty { out("All requested steps match their verified checkpoints.") }
                return 0
            }
            guard args.filter({ $0 == "--grok" }).count == 1 else { return usage() }
            let a = args.filter { $0 != "--grok" }
            if a == ["plugins", "reset-prefs"] {
                let proof = try GrokPluginPrefs.damagedEvidence(env)
                try confirm(
                    "Reset damaged Grok Build plugin preferences? Following selections, skips and account opt-outs will return to their defaults. Both automatic switches remain off."
                )
                try GrokPluginPrefs.resetDamaged(env, evidence: proof)
                return 0
            }
            if a == ["reconcile"] {
                let receipts = try service.recover()
                for r in receipts { out(r.member + " · " + r.id + " · " + r.detail) }
                return receipts.allSatisfy { $0.outcome.satisfied } ? 0 : 1
            }
            if a.starts(with: ["plugins", "resume"]) {
                if a.contains("--yes") {
                    err("Review the displayed incidents in a foreground terminal.")
                    return 1
                }
                let p = try PluginCtl.parse(Array(a.dropFirst(2)), bools: [], valued: ["--member", "--incident"])
                guard p.positionals.isEmpty, let mids = p.values["--member"], mids.count == 1 else { return usage() }
                let member = try service.member(mids[0])
                let all = try service.incidents(member: member.id)
                let ids = p.values["--incident"] ?? all.map(\.id)
                let selected = all.filter { ids.contains($0.id) }
                guard Set(ids) == Set(selected.map(\.id)) else { return usage() }
                if selected.isEmpty {
                    out("No incidents for this account.")
                    return 0
                }
                let details = selected.map { r in
                    ([r.id + " · " + r.detail]
                        + r.observations.keys.sorted().map { "  " + $0 + ": " + r.observations[$0]! }).joined(
                            separator: "\n")
                }
                try confirm(
                    ([member.names.joined(separator: ", ") + " · " + member.home.path] + details + [
                        "Acknowledge only these incidents. No operation is retried."
                    ]).joined(separator: "\n"))
                try service.acknowledge(member: member.id, displayed: selected)
                out("Acknowledged the displayed incidents.")
                return 0
            }
            if a == ["plugins"] || a == ["plugins", "--json"] || a == ["plan", "plugins"] {
                let report = GrokPluginReport.read(env)
                if a.contains("--json") {
                    out(String(decoding: try GPStore.encode(report), as: UTF8.self))
                } else {
                    out(Self.lines(report).joined(separator: "\n"))
                }
                return 0
            }
            guard a.starts(with: ["plan", "plugins"]) else { return usage() }
            let selectors: [String: GrokPluginAction] = [
                "--add-marketplace": .addMarketplace,
                "--install": .install,
                "--install-anyway": .installAnyway,
                "--update-marketplace": .updateMarketplace,
                "--update-plugin": .updatePlugin,
            ]
            let p = try PluginCtl.parse(
                Array(a.dropFirst(2)), bools: ["--prepare", "--save"], valued: Set(selectors.keys).union(["--member"]))
            guard p.flags.contains("--prepare"), p.positionals.isEmpty, let members = p.values["--member"],
                  members.count == 1,
                  p.values.count == 2, let (key, action) = selectors.first(where: { p.values[$0.key] != nil }),
                  let values = p.values[key], values.count == 1 || action == .install && values.count <= 16
            else { return usage() }
            let m = try service.member(members[0])
            try cpRequire(m.blocked == nil, m.blocked ?? "This account is unavailable.")
            let market = action == .addMarketplace || action == .updateMarketplace
            var desired = [String]()
            for value in values {
                guard market ? PluginID.isSafeName(value) : PluginID(value)?.isSafe == true else { return usage() }
                guard let row = m.rows.first(where: { r in
                    r.actions.contains(action)
                        && (market
                            ? r.grokMarketName == value
                            : r.grokID == value || r.claudeID == value)
                })
                else { throw CPError.refused("No eligible plugin matches this selection. Check this account’s status.") }
                desired.append(row.claudeID)
            }
            let reviews: [GrokPluginReview]
            switch action {
            case .install:
                reviews = try service.prepareInstalls(member: m.id, desired: desired)
            case .updateMarketplace:
                reviews = try service.prepareUpdates(member: m.id, market: values[0])
            case .addMarketplace, .installAnyway, .updatePlugin:
                reviews = [try service.prepare(member: m.id, desired: desired[0], action: action)]
            }
            for review in reviews { out(review.text) }
            if p.flags.contains("--save"), let last = reviews.last {
                out("Saved " + last.id)
            } else {
                for r in reviews { try service.discard(r.id) }
            }
            return 0
        } catch is PluginCtl.UsageError { return usage() } catch {
            err(GrokPluginService.message(error))
            return 1
        }
    }
}
