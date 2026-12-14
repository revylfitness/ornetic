import Foundation
import ProfileKit
import DeckPresenter

/// `pdctl remove-server NAME [--yes]`: the app's Delete button from a terminal. Shows what would change;
/// with --yes, applies it the same way the app does (backed up, in History, undoable). Codex accounts are
/// included, named as Codex's.
@MainActor
public enum RemoveServerCommand {
    public static func run(_ args: [String]) -> Int32 {
        guard name(args) != nil else { return usage() }
        let model = AppModel(deps: .live(), actions: RecordedActions(chosenFolder: nil))
        var code: Int32?
        Task { @MainActor in
            code = await run(args, model: model, out: { print($0) },
                             err: { FileHandle.standardError.write(Data(($0 + "\n").utf8)) })
        }
        while code == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        return code ?? 1
    }

    static func name(_ args: [String]) -> String? { args.first { !$0.hasPrefix("--") } }

    static func usage() -> Int32 {
        FileHandle.standardError.write(Data("Usage: pdctl remove-server NAME [--yes]\n".utf8))
        return 2
    }

    /// An account as the command names it: a Codex or Antigravity account says so, unless its name already does.
    static func accountName(_ slug: String, _ input: DeckInput?) -> String {
        let n = input?.name(slug) ?? slug
        guard let tool = input?.scan.identity(slug)?.tool, tool != .claude else { return n }
        let app = tool.appName
        return n == app ? n : "\(n) (\(app))"
    }

    static func run(_ args: [String], model: AppModel, out: (String) -> Void, err: (String) -> Void) async -> Int32 {
        guard let name = name(args) else { err("Usage: pdctl remove-server NAME [--yes]"); return 2 }
        model.loadNow()
        guard let c = model.input?.catalog, let id = c.serverID(named: name) else {
            err("\(name) isn't in the server list."); return 1
        }
        guard let plan = model.deletePreview(id) else { return 1 }
        let names = { (slug: String) in accountName(slug, model.input) }
        out("Delete \(name):")
        out("  • take it off the server list")
        for op in plan.ops {
            switch op.kind {
            case .mcpRemove: out("  • remove it from \(names(op.identitySlug))")
            case .untrack: out("  • stop following it on \(names(op.identitySlug))")
            default: out("  • \(op.summary) on \(names(op.identitySlug))")
            }
        }
        guard args.contains("--yes") else { out("\nNothing changed. Add --yes to do it."); return 0 }
        let done = await model.deleteServer(id)
        if let t = model.lastMessage { out("\n" + t) }
        if done { out("Undo it from Ornetic (Settings ▸ History) or `pdctl undo <id>` (see `pdctl plans`).") }
        if let e = model.lastError { err(e) }
        return done ? 0 : 1
    }
}
