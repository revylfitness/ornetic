import Foundation
import ProfileKit

/// `pdctl menu [--demo [scenario]] [--keys]`: the menu bar's menu as text, with each problem's notification keys
/// when asked. Read-only. Hidden from help: it's for tests and for checking copy.
public enum MenuCommand {
    public static func run(_ args: [String]) -> Int32 {
        CommandInput.with(args) { Swift.print(Presenter.menuBar($0).render(showKeys: args.contains("--keys"))) }
    }
}

/// What the read-only commands show: this Mac's accounts, or a demo built in a temporary folder and removed afterwards.
enum CommandInput {
    static func with(_ args: [String], _ body: (DeckInput) -> Void) -> Int32 {
        if let d = args.firstIndex(of: "--demo") {
            let name = args.indices.contains(d + 1) && !args[d + 1].hasPrefix("--") ? args[d + 1] : DemoScenario.realClone.rawValue
            guard let s = DemoScenario(rawValue: name) else {
                FileHandle.standardError.write(Data("Unknown demo \(name). Try: \(DemoScenario.allCases.map(\.rawValue).joined(separator: ", "))\n".utf8))
                return 2
            }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-status-\(UUID().uuidString.prefix(8))")
            defer { try? FileManager.default.removeItem(at: root) }
            do {
                let w = try DemoScenario.build(s, root: root)
                body(DeckInput.load(env: w.env, runner: w.runner, store: MemorySecretStore(w.secrets), probes: w.probes))
            } catch {
                FileHandle.standardError.write(Data("Couldn't build the demo: \(error)\n".utf8)); return 1
            }
            return 0
        }
        var env = PDEnvironment.live()
        let s = AppSettings.load(env)
        if let o = s.claudePathOverride, !o.isEmpty { env.claudePath = URL(fileURLWithPath: o) }
        body(DeckInput.load(env: env, runner: ClaudeCLI(env: env), store: AppKeychain(), probes: .live(env)))
        return 0
    }
}
