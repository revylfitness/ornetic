import Foundation

/// A dated six-row example made entirely from synthetic files. Never imports live account state.
public enum CodexPluginDemo {
    public static func populate(_ env: PDEnvironment) throws {
        precondition(PluginDemo.isTemporary(env.home))
        let fx = try PluginFixture(home: env.home)
        try FileOps.ensureDirectory(env.defaultCodexHome)
        let rows = [
            ("emil", "emil-design", "emilkowalski/skills"), ("pstack", "cursor-plugins", "cursor/plugins"),
            ("parallel", "parallel-web", "parallel-web/parallel"), ("openaeo", "jam", "jam/openaeo"),
            ("expo", "claude-plugins-official", "anthropics/claude-plugins-official"),
            ("stripe", "claude-plugins-official", "anthropics/claude-plugins-official"),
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
        let m = env.defaultCodexHome
        let config = m.appendingPathComponent("config.toml")
        var data = (try? Data(contentsOf: config)) ?? Data()
        data.append(
            Data(
                "\n[marketplaces.claude-plugins-official]\nsource_type = \"git\"\nsource = \"https://github.com/anthropics/claude-plugins-official.git\"\n\n[plugins.\"expo@claude-plugins-official\"]\nenabled = true\n"
                    .utf8))
        try FileOps.atomicWrite(data, to: config)
        let pkg = m.appendingPathComponent("plugins/cache/claude-plugins-official/expo/1.13.9/.codex-plugin/plugin.json")
        try FileOps.atomicWrite(Data(#"{"name":"expo","version":"1.13.9"}"#.utf8), to: pkg)
        try FileOps.atomicWrite(
            Data("{}".utf8),
            to: m.appendingPathComponent(
                "plugins/cache/openai-curated-remote/stripe/8.5.0/.codex-remote-plugin-install.json"))
        let groups = PluginWorld.read(env).groups
        if let g = groups.first(where: { $0.settings.listed.contains(PluginID("pstack@cursor-plugins")!) }),
            let mid = CodexPluginReport.read(env).members.first?.id
        {
            try CodexPluginPrefs.change(env) { $0.follows[mid] = g.id }
        }
    }
}
