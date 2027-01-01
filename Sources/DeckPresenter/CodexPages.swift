import Foundation
import ProfileKit

/// What the pages say where Codex makes a difference. Each one reads exactly as before when no Codex account is
/// shown, so a Mac without Codex sees the same window it always did.
extension Presenter {
    /// A Codex account is shown.
    public static func hasCodex(_ i: DeckInput) -> Bool { i.visible.contains(where: \.isCodex) }

    /// An Antigravity account is shown.
    public static func hasAntigravity(_ i: DeckInput) -> Bool { i.visible.contains(where: \.isAntigravity) }

    /// More than just Claude accounts are shown (Codex and/or Antigravity).
    public static func hasOtherTools(_ i: DeckInput) -> Bool { hasCodex(i) || hasAntigravity(i) }

    /// Codex is on this Mac (an account, its command or its service): New Account offers the choice only then.
    public static func codexAvailable(_ i: DeckInput) -> Bool {
        i.scan.identities.contains(where: \.isCodex) || i.env.codexCommand != nil || i.env.codexService != nil
    }

    /// "Claude", "Codex" or "Antigravity", for "Open …", "Opens … in" and "Needs a login in …".
    public static func appName(_ tool: Identity.Tool) -> String { tool.appName }

    /// The heading over Claude's accounts on a page. With Codex or Antigravity shown, each group is named after
    /// its app ("Claude Code", "Codex", "Antigravity"); without another app there is nothing to tell apart, so it stays "Accounts".
    public static func claudeAccountsHeading(_ i: DeckInput) -> String { hasOtherTools(i) ? "Claude Code" : "Accounts" }

    /// The heading over Codex's accounts on a page.
    public static let codexAccountsHeading = "Codex"

    /// The heading over Antigravity's accounts on a page.
    public static let antigravityAccountsHeading = "Antigravity"

    /// "Claude", "Claude or Codex", "Claude or Antigravity", or "Claude, Codex or Antigravity".
    static func appChoices(_ i: DeckInput) -> String {
        var names = ["Claude"]
        if hasCodex(i) { names.append("Codex") }
        if hasAntigravity(i) { names.append("Antigravity") }
        switch names.count {
        case 1: return names[0]
        case 2: return "\(names[0]) or \(names[1])"
        default: return "\(names[0]), \(names[1]) or \(names[2])"
        }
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

    /// Under "All Accounts" in the Add Server sheet.
    public static func allAccountsNote(_ i: DeckInput) -> String? {
        let codex = i.keptInStep.filter { i.identity($0)?.isCodex == true }
        let agy = i.keptInStep.filter { i.identity($0)?.isAntigravity == true }
        switch (codex.isEmpty, agy.isEmpty) {
        case (true, true): return nil
        case (false, true):
            return i.env.chatGPTApp != nil && codex.contains("codex") ? "All Accounts includes Codex, which the ChatGPT app also uses."
                : "All Accounts includes Codex."
        case (true, false):
            return "All Accounts includes Antigravity."
        case (false, false):
            return i.env.chatGPTApp != nil && codex.contains("codex")
                ? "All Accounts includes Codex (which the ChatGPT app also uses) and Antigravity."
                : "All Accounts includes Codex and Antigravity."
        }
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
