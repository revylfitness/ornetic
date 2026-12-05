import Foundation

/// A made-up default Codex home (`~/.codex` under a demo root) with one server of each kind the app has to
/// handle. Every value is made up, nothing in it is ever run, and it never points at the real Codex.
public enum DemoCodex {
    /// The servers, next to the demo's shared four (github, linear, filesystem, context7):
    /// - `linear`: the same as the shared one.
    /// - `filesystem`: a different version of a shared one (it keeps its own).
    /// - `node_repl`: comes with the ChatGPT app (left alone).
    /// - `posthog`: Codex sends `${POSTHOG_AUTH_HEADER}` as written (Claude would fill it in).
    /// - `notion`: only Codex has it, and Claude can use it.
    /// - `helper`: only Codex has it, and Claude can't use it (it picks its own folder).
    /// github and context7 aren't there.
    public static func configText(root: URL) -> String {
        """
        model = "demo-model"

        [mcp_servers.linear]
        url = "https://mcp.linear.app/mcp"

        [mcp_servers.filesystem]
        command = "npx"
        args = ["-y", "@modelcontextprotocol/server-filesystem", "~/Projects"]

        [mcp_servers.node_repl]
        command = "\(root.path)/Apps/ChatGPT.app/Contents/Resources/node_repl"
        env = { CODEX_HOME = "\(root.path)/.codex" }

        [mcp_servers.posthog]
        url = "https://mcp.posthog.example/mcp"
        http_headers = { Authorization = "${POSTHOG_AUTH_HEADER}" }

        [mcp_servers.notion]
        url = "https://mcp.notion.example/mcp"

        [mcp_servers.helper]
        command = "helper-mcp"
        cwd = "\(root.path)/work"

        """
    }

    /// Writes `~/.codex/config.toml` (0600, in a 0700 folder) under `root`. Returns the file.
    @discardableResult
    public static func write(root: URL) throws -> URL {
        let home = root.appendingPathComponent(".codex")
        try FileOps.ensureDirectory(home, mode: 0o700)
        let file = home.appendingPathComponent("config.toml")
        try Data(configText(root: root).utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return file
    }

    /// Codex's own skills next to the demo's shared two (code-review, release-notes):
    /// - `deploy-check`: a skill of Codex's own.
    /// - `release-notes`: an empty folder where a shared skill would go.
    /// - `.system/skill-maker`: one Codex keeps for itself.
    /// - `~/.agents/skills/lint-fix`: one Codex also reads, from outside its folder.
    public static func writeSkills(root: URL) throws {
        let skills = root.appendingPathComponent(".codex/skills")
        for (folder, text) in [("deploy-check", "---\nname: deploy-check\ndescription: Checks a deploy.\n---\nDemo content.\n"),
                               (".system/skill-maker", "---\nname: skill-maker\ndescription: Makes skills.\n---\nDemo content.\n")] {
            let dir = skills.appendingPathComponent(folder)
            try FileOps.ensureDirectory(dir)
            try Data(text.utf8).write(to: dir.appendingPathComponent("SKILL.md"))
        }
        try FileOps.ensureDirectory(skills.appendingPathComponent("release-notes"))
        let agents = root.appendingPathComponent(".agents/skills/lint-fix")
        try FileOps.ensureDirectory(agents)
        try Data("---\nname: lint-fix\ndescription: Fixes lint.\n---\nDemo content.\n".utf8).write(to: agents.appendingPathComponent("SKILL.md"))
    }
}
