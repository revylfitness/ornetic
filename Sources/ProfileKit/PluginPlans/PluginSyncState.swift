import Foundation

// Shared by `pdctl`, the automatic coordinator and the app: the drift context from Ornetic's own files, and the
// installs and updates that could be planned.

extension DriftContext {
    /// The context from the current preferences, history and CLI version. `history` is nil when it's damaged.
    public static func current(prefs: PluginPrefs.Load, history: PluginHistory?, cliVersion: String?) -> DriftContext {
        var c = DriftContext()
        c.syncOff = prefs.prefs?.syncOff ?? []
        c.prefsUnreadable = prefs.prefs == nil
        c.cliOK = PluginCLI.isSupported(cliVersion)
        c.historyDamaged = history == nil
        history?.apply(to: &c)
        return c
    }
}

/// One install or update Ornetic could plan for a pair.
public struct PluginCandidate: Hashable, Sendable {
    public var kind: PluginPlan.Kind
    public var member: MemberDrift
    public var pair: PairState
    public var plugin: PluginID { pair.plugin }
}

public enum PluginCandidates {
    /// Installs for missing pairs and, with `updates`, updates for installed pairs that have one. Once per
    /// (member, plugin). `members`: member keys to include, nil for all.
    public static func list(_ g: GroupDrift, updates: Bool, members: Set<String>? = nil) -> [PluginCandidate] {
        var out: [PluginCandidate] = []
        for m in g.members where members?.contains(m.member.key) ?? true {
            for p in m.pairs {
                switch p.headline {
                case .missing:
                    out.append(PluginCandidate(kind: .install, member: m, pair: p))
                case .ok, .needsSetup:
                    if updates, p.record != nil, case .updateAvailable? = p.update {
                        out.append(PluginCandidate(kind: .update, member: m, pair: p))
                    }
                default:
                    break
                }
            }
        }
        return out
    }
}
