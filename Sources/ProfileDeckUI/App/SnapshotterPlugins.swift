import SwiftUI
import AppKit
import ProfileKit
import DeckPresenter

/// Pictures of the Plugins page in each plugin scene, light and dark (plan §2.13): the page itself; for Out of
/// Date, the review sheet with its consent text and History after Install; for In Sync, Work's account card and a
/// new account's notice; for Halted, History with the stopped run.
extension Snapshotter {
    static func pluginShots(_ scenes: [PluginDemoScene], to out: URL) throws -> Int {
        var count = 0
        for scene in scenes {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-snap-plugins-\(scene.rawValue)-\(UUID().uuidString.prefix(6))")
            defer { try? FileManager.default.removeItem(at: root) }
            let model = AppModel(deps: try Deps.demo(.allSame, root: root, plugins: scene), actions: RecordedActions(chosenFolder: nil))
            model.loadNow()
            func url(_ name: String, _ dark: Bool) -> URL {
                out.appendingPathComponent("plugins-\(scene.rawValue)-\(name)\(dark ? "-dark" : "").png")
            }
            func window(_ name: String, height: CGFloat = 860, _ show: () -> Void) throws {
                show()
                for dark in [false, true] {
                    try renderWindow(HomeView().environment(model), size: CGSize(width: WindowSetup.windowWidth, height: height), dark: dark, to: url(name, dark))
                    count += 1
                }
            }
            func history() throws {
                model.settingsTab = .history
                defer { model.settingsTab = .general }
                for dark in [false, true] {
                    try renderWindow(SettingsView().environment(model), size: CGSize(width: 560, height: 460), dark: dark, to: url("history", dark))
                    count += 1
                }
            }

            try window("page") { model.go(.item(.page(.plugins))) }
            switch scene {
            case .outOfDate:
                guard let card = model.pluginSnapshot.reviewCards.first else { throw PDError.refused("no install card in \(scene.rawValue)") }
                try settle("the review sheet", model) { await model.reviewPlugins(groupId: card.groupId) }
                guard case .plugins(let planId)? = model.sheet else { throw PDError.refused("no review sheet: \(model.lastError ?? "")") }
                for dark in [false, true] {
                    try render(PluginReviewSheet(planId: planId).environment(model), size: nil, dark: dark, to: url("review", dark))
                    count += 1
                }
                try settle("the install", model) { await model.installPlugins(planId) }
                guard model.lastError == nil else { throw PDError.refused("Install: \(model.lastError ?? "")") }
                try window("page-after-install") { model.go(.item(.page(.plugins))) }
                try history()
            case .inSync:
                try window("account-work", height: 920) { model.go(.item(.account("work"))) }
                try settle("the new account", model) { _ = try? await model.createAccount(name: "Client") }
                guard let slug = model.pluginNoticeSlug else { throw PDError.refused("no plugin notice after Add Account") }
                try window("account-notice", height: 760) { model.go(.item(.account(slug))) }
            case .halted:
                try history()
            case .blocked, .needsSetup, .historyDamaged:
                break
            }
        }
        return count
    }

    /// Runs one of the app's actions and waits for it to finish, as the window would.
    static func settle(_ what: String, _ model: AppModel, _ action: @escaping @MainActor () async -> Void) throws {
        let flag = Flag()
        Task { @MainActor in await action(); flag.done = true }
        let deadline = Date().addingTimeInterval(20)
        while !(flag.done && !model.busy) {
            guard Date() < deadline else { throw PDError.refused("waited too long for \(what)") }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }

    @MainActor final class Flag { var done = false }
}
