import Darwin
import Foundation

/// Makes a new Grok Build home: `~/.grok_<name>` at 0700 holding a fresh `config.toml` at 0600 with
/// harness compatibility disabled so the new account stays separate from Claude, Cursor and Codex files.
/// Never overwrites anything, and never touches an existing `~/.grok/config.toml`.
public enum GrokAccountMaker {
    /// Initial `config.toml` for brand-new Ornetic-created Grok Build accounts.
    public static let initialConfig = """
        [compat.claude]
        mcps = false
        skills = false
        agents = false
        rules = false
        hooks = false

        [compat.cursor]
        mcps = false
        skills = false
        agents = false
        rules = false
        hooks = false

        [compat.codex]
        skills = false
        hooks = false

        """

    /// The slug a new Grok Build account named `name` gets: `grok-<name>`, unique across all tools.
    public static func slug(forName name: String, taken: Set<String>) -> String {
        let base = Slug.sanitize(name)
        let prefixed = base.hasPrefix("grok-") ? base : "grok-" + base
        return Slug.unique(prefixed, taken: taken.union(Slug.reserved).union(["claude-explicit"]))
    }

    /// The folder for a slug: `grok-work` → `~/.grok_work`.
    public static func folder(forSlug slug: String, home: URL) -> URL {
        let rest = slug.hasPrefix("grok-") ? String(slug.dropFirst("grok-".count)) : slug
        return home.appendingPathComponent(".grok_" + rest.replacingOccurrences(of: "-", with: "_"))
    }

    /// Where a new Grok Build account named `name` would live, for the New Account sheet.
    public static func folderText(forName name: String) -> String {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "~/.grok_name" }
        return "~/" + folder(forSlug: slug(forName: name, taken: []), home: URL(fileURLWithPath: "/")).lastPathComponent
    }

    /// Creates the home and registers it. With `keepInStep`, the account follows the main list.
    public static func create(name: String, env: PDEnvironment, registry: inout Registry, catalog: inout Catalog,
                              keepInStep: Bool) throws -> Identity {
        let slug = slug(forName: name, taken: registry.slugs)
        let dir = folder(forSlug: slug, home: env.home)
        guard !FileOps.entryExists(dir) else { throw PDError.precondition("\(dir.path) already exists") }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try writeExclusive(Data(initialConfig.utf8), to: dir.appendingPathComponent("config.toml"))
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
        let color = registry.entries.count % 8
        registry.entries.append(Registry.Entry(path: dir.path, slug: slug, displayName: name, colorIndex: color, manual: false, tool: .grok))
        try registry.save(env)
        if keepInStep { catalog.profiles[slug] = catalog.newProfileDefaults }
        return Identity(slug: slug, dir: dir, isDefault: false, displayName: name, colorIndex: color, tool: .grok)
    }

    /// Writes bytes to a brand-new 0600 file that must not exist yet (never follows a link, never truncates).
    static func writeExclusive(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PDError.precondition("\(url.path) already exists") }
        defer { close(fd) }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw PDError.io("Couldn't write \(url.path) (errno \(errno))")
                }
                offset += n
            }
        }
    }
}
