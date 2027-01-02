import Foundation
import ProfileKit

/// What the pages say where Codex makes a difference. Each one reads exactly as before when no Codex account is
/// shown, so a Mac without Codex sees the same window it always did.
extension Presenter {
    /// A Codex account is shown.
    public static func hasCodex(_ i: DeckInput) -> Bool { i.visible.contains(where: \.isCodex) }

    /// A Grok Build account is shown.
    public static func hasGrok(_ i: DeckInput) -> Bool { i.visible.contains(where: \.isGrok) }

    /// An Antigravity account is shown.
    public static func hasAntigravity(_ i: DeckInput) -> Bool { i.visible.contains(where: \.isAntigravity) }

    /// More than just Claude accounts are shown (Codex, Grok Build and/or Antigravity).
    public static func hasOtherTools(_ i: DeckInput) -> Bool { hasCodex(i) || hasGrok(i) || hasAntigravity(i) }

    /// Codex is on this Mac (an account, its command or its service): New Account offers the choice only then.
    public static func codexAvailable(_ i: DeckInput) -> Bool {
        i.scan.identities.contains(where: \.isCodex) || i.env.codexCommand != nil || i.env.codexService != nil
    }

    /// Grok Build is on this Mac (an account, its command or desktop app): New Account offers the choice only then.
    public static func grokAvailable(_ i: DeckInput) -> Bool {
        i.scan.identities.contains(where: \.isGrok) || i.env.grokCommand != nil || i.env.grokApp != nil
    }

    /// "Claude", "Codex", "Grok Build" or "Antigravity", for "Open …", "Opens … in" and "Needs a login in …".
    public static func appName(_ tool: Identity.Tool) -> String { tool.appName }

    /// The heading over Claude's accounts on a page. With another app shown, each group is named after
    /// its app; without another app there is nothing to tell apart, so it stays "Accounts".
    public static func claudeAccountsHeading(_ i: DeckInput) -> String { hasOtherTools(i) ? "Claude Code" : "Accounts" }

    /// The heading over Codex's accounts on a page.
    public static let codexAccountsHeading = "Codex"

    /// The heading over Grok Build's accounts on a page.
    public static let grokAccountsHeading = "Grok Build"

    /// The heading over Antigravity's accounts on a page.
    public static let antigravityAccountsHeading = "Antigravity"

    /// "Claude", "Claude or Codex", "Claude, Codex or Grok Build", etc.
    static func appChoices(_ i: DeckInput) -> String {
        var names = ["Claude"]
        if hasCodex(i) { names.append("Codex") }
        if hasGrok(i) { names.append("Grok Build") }
        if hasAntigravity(i) { names.append("Antigravity") }
        if names.count == 1 { return names[0] }
        return names.dropLast().joined(separator: ", ") + " or " + names.last!
    }

    // MARK: MCP Servers

    /// Under "Found in Your Accounts".
    public static func foundFooter(_ i: DeckInput) -> String {
        "These were added in \(appChoices(i)). Open one to add it to every account."
    }

    /// Under a found server's accounts. A server no other account could take (the ChatGPT app's, or one Claude
    /// can't use) is only described: it stays where it is, and nothing offers to add it everywhere.
    public static func foundServerFooter(name: String, _ i: DeckInput) -> String {
        guard let found = foundDefinition(name, i) else {
            let has = i.visible.filter { i.scan.status($0.slug)?.config.mcpServers[name] != nil }.map(\.slug)
            guard !has.isEmpty else { return "No account has this server now." }
            return "Only \(i.called(has)) \(has.count == 1 ? "has" : "have") this server. It stays as it is there."
        }
        if found.has.count == i.visible.count {
            return "Every account has this server, each added in \(hasOtherTools(i) ? "its own app" : "Claude"). Keep it here and new accounts get it too."
        }
        if found.differs.isEmpty { return "Only some accounts have this server." }
        let n = found.differs.count
        return "\(i.called(found.differs, first: true)) \(n == 1 ? "has" : "have") a different version, and \(n == 1 ? "keeps" : "keep") it until you choose Use Shared."
    }

    /// Under a shared server's Codex accounts, when Codex needs one of its keys from the environment. Codex gets
    /// keys only from the app's own Terminal and commands, never from the ChatGPT app or a plain `codex`.
    public static func codexKeyNote(name: String, id: String?, _ i: DeckInput) -> String? {
        guard let id, let s = i.catalog?.servers[id],
              !EnvHelper.neededKeys(sharedDefinition(id, name: name, i) ?? s.def, tool: .codex).isEmpty,
              i.visible.contains(where: { $0.isCodex && serverSwitch(name: name, id: id, slug: $0.slug, i).isOn }) else { return nil }
        return "Kept in the Keychain. Codex gets it when you open it from Ornetic or with a codex-<name> command. The ChatGPT app and the plain codex command don't."
    }

    /// Under a shared server's Grok Build accounts, when Grok Build needs one of its keys from the environment.
    public static func grokKeyNote(name: String, id: String?, _ i: DeckInput) -> String? {
        guard let id, let s = i.catalog?.servers[id],
              !EnvHelper.neededKeys(sharedDefinition(id, name: name, i) ?? s.def, tool: .grok).isEmpty,
              i.visible.contains(where: { $0.isGrok && serverSwitch(name: name, id: id, slug: $0.slug, i).isOn }) else { return nil }
        return "Kept in the Keychain. Grok Build gets it when you open it from Ornetic or with a grok-<name> command. A plain grok command doesn't."
    }

    /// Under "All Accounts" in the Add Server sheet.
    public static func allAccountsNote(_ i: DeckInput) -> String? {
        let codex = i.keptInStep.filter { i.identity($0)?.isCodex == true }
        let grok = i.keptInStep.filter { i.identity($0)?.isGrok == true }
        let agy = i.keptInStep.filter { i.identity($0)?.isAntigravity == true }
        var parts: [String] = []
        if !codex.isEmpty {
            let chatGPT = i.env.chatGPTApp != nil && codex.contains("codex")
            if chatGPT {
                parts.append(grok.isEmpty && agy.isEmpty ? "Codex, which the ChatGPT app also uses" : "Codex (which the ChatGPT app also uses)")
            } else {
                parts.append("Codex")
            }
        }
        if !grok.isEmpty { parts.append("Grok Build") }
        if !agy.isEmpty { parts.append("Antigravity") }
        guard !parts.isEmpty else { return nil }
        let joined = parts.count == 1 ? parts[0] : parts.dropLast().joined(separator: ", ") + " and " + parts.last!
        return "All Accounts includes \(joined)."
    }

    /// What the New Account sheet says a new account starts with.
    public static func newAccountText(tool: Identity.Tool, useShared: Bool) -> String {
        guard useShared else { return "Starts with nothing shared. Turn things on from each page later, then log in separately." }
        switch tool {
        case .codex: return "Includes shared servers, instructions and skills. Log in separately after adding the account."
        case .grok: return "Includes shared servers, instructions, skills and agents. Log in separately after adding the account."
        case .antigravity: return "Includes shared servers and skills. Log in separately after adding the account."
        case .claude: return "Includes shared servers, settings, instructions, skills, agents and commands. Log in separately after adding the account."
        }
    }

    // MARK: A Codex or Antigravity account's page

    /// The lines under a Codex account's Shared Setup: who else reads its file, and what projects can add.
    public static func codexAccountNotes(slug: String, _ i: DeckInput) -> [String] {
        guard let a = i.identity(slug), a.isCodex else { return [] }
        var out: [String] = []
        if a.isDefault, i.env.chatGPTApp != nil {
            out.append("Also used by the ChatGPT app. Changes to shared servers also change Codex in the ChatGPT app.")
        }
        out.append("Projects can add their own servers in Codex.")
        return out
    }

    /// The lines under a Grok Build account's Shared Setup: compat inheritance notes, desktop app note, and project servers.
    public static func grokAccountNotes(slug: String, _ i: DeckInput) -> [String] {
        guard let a = i.identity(slug), a.isGrok else { return [] }
        var out: [String] = []
        let compat = i.shared.grok[slug]?.compat ?? i.scan.status(slug)?.config.grokCompat ?? GrokCompat()
        var inherited: [String] = []
        if compat.claude.mcps || compat.claude.skills || compat.claude.agents || compat.claude.rules || compat.claude.hooks {
            inherited.append("Claude")
        }
        if compat.cursor.mcps || compat.cursor.skills || compat.cursor.agents || compat.cursor.rules || compat.cursor.hooks {
            inherited.append("Cursor")
        }
        if compat.codex.skills || compat.codex.hooks {
            inherited.append("Codex")
        }
        if !inherited.isEmpty {
            let list = inherited.count == 1 ? inherited[0] : inherited.dropLast().joined(separator: ", ") + " and " + inherited.last!
            out.append("This account also reads \(list) files unless turned off in config.toml.")
        }
        if a.isDefault, i.env.grokApp != nil {
            out.append("Grok Build desktop app is also installed on this Mac.")
        }
        out.append("Projects can add their own servers in Grok Build.")
        return out
    }

    /// The lines under an Antigravity account's Shared Setup.
    public static func antigravityAccountNotes(slug: String, _ i: DeckInput) -> [String] {
        guard let a = i.identity(slug), a.isAntigravity else { return [] }
        return [
            "Changes to shared servers update mcp_config.json for Antigravity.",
            "Plugins installed in Antigravity can also provide their own servers.",
        ]
    }

    /// The Servers switch on a Codex or Antigravity account's page: keep its servers in step with the shared list.
    public static func keepInStepSwitch(slug: String, _ i: DeckInput) -> AccountSwitch {
        guard i.catalog != nil else { return AccountSwitch(.none("Turn on servers from the MCP Servers page first")) }
        if let st = i.scan.status(slug), case .unreadable = st.config.status {
            let file = i.identity(slug)?.tool.configFileName ?? "config.toml"
            return AccountSwitch(.none("Its \(file) can't be read"))
        }
        let on = i.catalog?.profiles[slug] != nil
        return AccountSwitch(.toggle(on, on ? "Gets shared servers. Its own stay as they are." : "Keeps only its own servers", false))
    }
}
