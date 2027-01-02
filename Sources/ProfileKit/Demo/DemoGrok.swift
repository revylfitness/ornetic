import Foundation

/// A made-up default Grok Build home (`~/.grok` under a demo root) with one server of each kind the app handles,
/// plus its own skills, agents, and synthetic login file. Never points at the real Grok Build.
public enum DemoGrok {
    /// Servers next to the demo's shared four (github, linear, filesystem, context7):
    /// - `linear`: same as shared.
    /// - `filesystem`: different version of shared (keeps its own).
    /// - `notion`: only Grok Build has it, shareable.
    /// - `helper`: only Grok Build has it, uses `cwd` (left alone).
    public static func configText(root: URL) -> String {
        """
        [mcp_servers.linear]
        url = "https://mcp.linear.app/mcp"

        [mcp_servers.filesystem]
        command = "npx"
        args = ["-y", "@modelcontextprotocol/server-filesystem", "~/Projects"]

        [mcp_servers.notion]
        url = "https://mcp.notion.example/mcp"

        [mcp_servers.helper]
        command = "helper-mcp"
        cwd = "\(root.path)/work"

        """
    }

    /// Writes `~/.grok/config.toml` (0600, in a 0700 folder) and a synthetic login file under `root`.
    @discardableResult
    public static func write(root: URL) throws -> URL {
        let home = root.appendingPathComponent(".grok")
        try FileOps.ensureDirectory(home, mode: 0o700)
        let file = home.appendingPathComponent("config.toml")
        try Data(configText(root: root).utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let login = CodexLoginFile.url(home: home)
        try Data("{\"demo\":true}\n".utf8).write(to: login)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: login.path)
        return file
    }

    /// Grok Build's own skills and agents next to the demo's shared ones:
    /// - `skills/deploy-check`: Grok Build's own skill.
    /// - `skills/release-notes`: empty folder in the way of a shared skill.
    /// - `~/.agents/skills/lint-fix`: shared across tools natively.
    /// - `agents/triage.md`: Grok Build's own agent.
    public static func writeSkillsAndAgents(root: URL) throws {
        let skills = root.appendingPathComponent(".grok/skills")
        let own = skills.appendingPathComponent("deploy-check")
        try FileOps.ensureDirectory(own)
        try Data("---\nname: deploy-check\ndescription: Checks a deploy.\n---\nDemo content.\n".utf8)
            .write(to: own.appendingPathComponent("SKILL.md"))
        try FileOps.ensureDirectory(skills.appendingPathComponent("release-notes"))

        let sharedAgentsSkills = root.appendingPathComponent(".agents/skills/lint-fix")
        try FileOps.ensureDirectory(sharedAgentsSkills)
        try Data("---\nname: lint-fix\ndescription: Checks lint.\n---\nDemo content.\n".utf8)
            .write(to: sharedAgentsSkills.appendingPathComponent("SKILL.md"))

        let agents = root.appendingPathComponent(".grok/agents")
        try FileOps.ensureDirectory(agents)
        try Data("---\nname: triage\ndescription: Triages incoming tasks.\n---\nDemo agent.\n".utf8)
            .write(to: agents.appendingPathComponent("triage.md"))
    }
}
