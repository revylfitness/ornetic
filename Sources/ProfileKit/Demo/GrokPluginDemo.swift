import Foundation

/// Synthetic Grok Build plugin example. Never imports live account state.
public enum GrokPluginDemo {
    public static func populate(_ env: PDEnvironment) throws {
        precondition(PluginDemo.isTemporary(env.home))
        let fx = try PluginFixture(home: env.home)
        try FileOps.ensureDirectory(env.defaultGrokHome)

        let rows = [
            ("expo", "claude-plugins-official", "anthropics/claude-plugins-official"),
            ("stripe", "claude-plugins-official", "anthropics/claude-plugins-official"),
            ("parallel", "parallel-web", "parallel-web/parallel"),
            ("emil", "emil-design", "emilkowalski/skills"),
        ]
        var enabled = [String: JSONValue]()
        var declared = [String: JSONValue]()
        for (market, plugins) in Dictionary(grouping: rows, by: { $0.1 }) {
            let source = PluginFixture.github(plugins[0].2)
            for (name, _, _) in plugins { enabled[name + "@" + market] = .bool(true) }
            declared[market] = PluginFixture.declaration(source)
            try fx.addMarketplace(market, source: source, plugins: plugins.map { .init($0.0) }, to: [nil])
        }
        try PluginDemo.merge(into: fx.sharedSettings, enabled: enabled, declared: declared)

        // Mark `stripe@claude-plugins-official` as installed at user scope in default Claude so Grok sees it as "covered".
        try fx.install("stripe@claude-plugins-official", in: nil, version: "8.5.0")

        // Seed `$GROK_HOME/config.toml` with `claude-plugins-official` configured and `expo` installed in Grok Build.
        let m = env.defaultGrokHome
        let config = m.appendingPathComponent("config.toml")
        var data = (try? Data(contentsOf: config)) ?? Data()
        data.append(
            Data(
                "\n[[marketplace.sources]]\nname = \"claude-plugins-official\"\ngit = \"https://github.com/anthropics/claude-plugins-official.git\"\n\n[plugins]\nenabled = [\"expo\"]\n"
                    .utf8))
        try FileOps.atomicWrite(data, to: config)

        let installedDir = m.appendingPathComponent("installed-plugins/expo-1234abcd")
        try FileOps.atomicWrite(
            Data(#"{"name":"expo","version":"1.13.9"}"#.utf8),
            to: installedDir.appendingPathComponent(".grok-plugin/plugin.json"))
        let registry: JSONValue = .object([
            "version": .int(1),
            "repos": .object([
                "expo-1234abcd": .object([
                    "path": .string(installedDir.path),
                    "plugins": .object(["expo": .object(["version": .string("1.13.9")])]),
                    "marketplace": .object([
                        "source_url_or_path": .string("https://github.com/anthropics/claude-plugins-official.git"),
                        "source_display_name": .string("claude-plugins-official"),
                        "plugin_subdir": .string("plugins/expo"),
                    ]),
                ]),
            ]),
        ])
        try FileOps.atomicWrite(
            Data(registry.prettyString.utf8),
            to: m.appendingPathComponent("installed-plugins/registry.json"))

        let groups = PluginWorld.read(env).groups
        if let g = groups.first(where: { $0.settings.listed.contains(PluginID("expo@claude-plugins-official")!) }),
           let mid = GrokPluginReport.read(env).members.first?.id
        {
            try GrokPluginPrefs.change(env) { $0.follows[mid] = g.id }
        }
    }
}
