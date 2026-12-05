import Foundation

/// Makes a new Codex home: `~/.codex_<name>` at 0700 holding an empty `config.toml` at 0600.
/// It never overwrites anything, copies nothing else, and leaves Codex's own model defaults alone.
/// Its servers (with Shared Setup) are written afterwards by one change through `CodexBackend`.
public enum CodexAccountMaker {
    /// The slug a new Codex account named `name` gets: `codex-<name>`, unique across both kinds.
    public static func slug(forName name: String, taken: Set<String>) -> String {
        let base = Slug.sanitize(name)
        let prefixed = base.hasPrefix("codex-") ? base : "codex-" + base
        return Slug.unique(prefixed, taken: taken.union(Slug.reserved).union(["claude-explicit"]))
    }

    /// The folder for a slug: `codex-work` → `~/.codex_work`.
    public static func folder(forSlug slug: String, home: URL) -> URL {
        let rest = slug.hasPrefix("codex-") ? String(slug.dropFirst("codex-".count)) : slug
        return home.appendingPathComponent(".codex_" + rest.replacingOccurrences(of: "-", with: "_"))
    }

    /// Where a new Codex account named `name` would live, for the New Account sheet.
    public static func folderText(forName name: String) -> String {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "~/.codex_name" }
        return "~/" + folder(forSlug: slug(forName: name, taken: []), home: URL(fileURLWithPath: "/")).lastPathComponent
    }

    /// Creates the home and registers it. With `keepInStep`, the account follows the main list.
    public static func create(name: String, env: PDEnvironment, registry: inout Registry, catalog: inout Catalog,
                              keepInStep: Bool) throws -> Identity {
        let slug = slug(forName: name, taken: registry.slugs)
        let dir = folder(forSlug: slug, home: env.home)
        guard !FileOps.entryExists(dir) else { throw PDError.precondition("\(dir.path) already exists") }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try createEmpty(dir.appendingPathComponent("config.toml"))
        let color = registry.entries.count % 8
        registry.entries.append(Registry.Entry(path: dir.path, slug: slug, displayName: name, colorIndex: color, manual: false, tool: .codex))
        try registry.save(env)
        if keepInStep { catalog.profiles[slug] = catalog.newProfileDefaults }
        return Identity(slug: slug, dir: dir, isDefault: false, displayName: name, colorIndex: color, tool: .codex)
    }

    /// An empty file at 0600 that must not exist yet (never follows a link, never truncates).
    static func createEmpty(_ url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PDError.precondition("\(url.path) already exists") }
        close(fd)
    }
}
