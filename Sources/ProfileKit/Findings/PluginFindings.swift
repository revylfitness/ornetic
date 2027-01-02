import Foundation

extension Findings {
    /// Plugin sync's findings (plan §2.12), for the menu bar: plugin sync stopped, then each folder's missing plugins,
    /// then each plugin that needs options entered, that Ornetic can't change, or that has a proven update.
    /// `identitySlug` is the folder's first shown account. Reasons that stop every folder (the history, the
    /// preferences, the CLI version) and read-only folders aren't repeated per plugin.
    public static func plugins(_ report: PluginDriftReport, halts: [PluginHistory.Halt], historyDamaged: Bool) -> [Finding] {
        var out: [Finding] = []
        if historyDamaged {
            out.append(Finding(kind: .pluginSyncHalted, identitySlug: "plugins", severity: .warning, title: "Plugin sync stopped",
                               detail: PluginJournal.damagedMessage))
        } else if !halts.isEmpty {
            out.append(Finding(kind: .pluginSyncHalted, identitySlug: "plugins", severity: .warning, title: "Plugin sync stopped",
                               detail: PluginJournal.haltedMessage))
        }
        let everywhere: Set<String> = [BlockReason.historyDamaged.code, BlockReason.prefsUnreadable.code, BlockReason.cliTooOld.code]
        var setup: [Finding] = [], blocked: [Finding] = [], updates: [Finding] = []
        for g in report.groups {
            for m in g.members {
                let slug = m.member.representative?.slug ?? m.member.accounts.first?.slug ?? m.member.id
                let who = m.member.name
                let missing = m.pairs.filter { $0.headline == .missing }.map(\.plugin)
                if !missing.isEmpty {
                    out.append(Finding(kind: .pluginsMissing, identitySlug: slug, severity: .warning,
                                       title: "\(who) is missing \(missing.count) plugin\(missing.count == 1 ? "" : "s")",
                                       detail: names(missing.map(\.name))))
                }
                for s in m.pairs {
                    let id = s.plugin.description
                    switch s.headline {
                    case .needsSetup(let keys):
                        setup.append(Finding(kind: .pluginNeedsSetup, identitySlug: slug, severity: .notice,
                                             title: "\(s.plugin.name) needs setup on \(who)",
                                             detail: "Enter \(names(keys)) in Claude (/plugin).", paths: [id]))
                    case .blocked(let r) where !everywhere.contains(r.code) && !m.member.hiddenOnly:
                        blocked.append(Finding(kind: .pluginBlocked, identitySlug: slug, severity: .notice,
                                               title: "Ornetic can't change \(s.plugin.name) on \(who)",
                                               detail: r.message(for: s.plugin), paths: [id]))
                    default: break
                    }
                    if s.record != nil, s.headline == .ok || isNeedsSetup(s.headline), case .updateAvailable(_, true)? = s.update {
                        updates.append(Finding(kind: .pluginUpdateAvailable, identitySlug: slug, severity: .notice,
                                               title: "\(s.plugin.name) has an update on \(who)",
                                               detail: s.update?.text(for: s.plugin) ?? "", paths: [id]))
                    }
                }
            }
        }
        return out + setup + blocked + updates
    }

    static func isNeedsSetup(_ h: Headline) -> Bool { if case .needsSetup = h { true } else { false } }

    /// "a", "a and b", "a, b and c".
    static func names(_ n: [String]) -> String {
        n.count <= 1 ? (n.first ?? "") : n.dropLast().joined(separator: ", ") + " and " + n.last!
    }
}

extension Findings {
    public static func codexPlugins(_ report: CodexPluginReport) -> [Finding] {
        report.members.compactMap { member in
            guard let slug = member.slugs.first else { return nil }
            let name = member.names.joined(separator: ", ")
            if !member.incidents.isEmpty {
                return Finding(kind: .pluginSyncHalted, identitySlug: slug, severity: .notice,
                               title: "Codex plugin sync stopped for " + name, detail: "Inspect the recorded effects on the Plugins page.")
            }
            let missing = member.rows.filter { $0.state == "missing" }.map(\.codexID)
            guard member.blocked == nil, !missing.isEmpty else { return nil }
            return Finding(kind: .pluginsMissing, identitySlug: slug, severity: .info, title: "Plugins missing on " + name,
                           detail: missing.joined(separator: ", "), paths: missing)
        }
    }

    public static func grokPlugins(_ report: GrokPluginReport) -> [Finding] {
        var out: [Finding] = report.members.compactMap { member in
            guard let slug = member.slugs.first else { return nil }
            let name = member.names.joined(separator: ", ")
            if !member.incidents.isEmpty {
                return Finding(kind: .pluginSyncHalted, identitySlug: slug, severity: .notice,
                               title: "Grok Build plugin sync stopped for " + name,
                               detail: "Inspect the recorded effects on the Plugins page.")
            }
            let missing = member.rows.filter { $0.state == "missing" }.map(\.grokID)
            guard member.blocked == nil, !missing.isEmpty else { return nil }
            return Finding(kind: .pluginsMissing, identitySlug: slug, severity: .info,
                           title: "Plugins missing on " + name,
                           detail: missing.joined(separator: ", "), paths: missing)
        }
        if !report.unavailableIncidents.isEmpty || !report.unavailablePendingMembers.isEmpty {
            out.insert(Finding(kind: .pluginSyncHalted, identitySlug: "grok-plugins", severity: .notice,
                               title: "Grok Build plugin sync stopped for a removed account",
                               detail: "Inspect the recorded effects on the Plugins page."), at: 0)
        }
        return out
    }
}
