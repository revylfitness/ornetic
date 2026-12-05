import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// The Plugins page's states (plan §2.12, §2.13), read from the demo scenes: what the page, the menu bar and the
/// account page say, that none of it uses engine words, and that the page's actions work against the demo's Claude.
@Suite @MainActor struct PluginSyncSnapshotTests {
    final class Scene {
        let root: URL
        let deps: Deps
        init(_ scene: PluginDemoScene?) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-plugin-scene-\(scene?.rawValue ?? "none")-\(UUID().uuidString.prefix(6))")
            deps = try Deps.demo(.allSame, root: root, plugins: scene)
        }
        deinit { try? FileManager.default.removeItem(at: root) }
        var snapshot: PluginSyncSnapshot { PluginSyncSnapshot.build(env: deps.env, runner: deps.runner, orgManaged: false, now: PluginDemo.at) }
        var input: DeckInput { DeckInput.load(env: deps.env, runner: deps.runner, store: deps.store, probes: deps.probes) }
        @MainActor func model() -> AppModel {
            let m = AppModel(deps: deps, actions: RecordedActions(chosenFolder: nil))
            m.loadNow()
            return m
        }
    }

    static let review = PluginID(name: "review", marketplace: "acme")
    static let lint = PluginID(name: "lint", marketplace: "acme")
    static let deploy = PluginID(name: "deploy", marketplace: "internal")

    func pair(_ p: PluginSyncSnapshot, _ slug: String, _ id: PluginID) -> PairState? {
        p.report.groups.flatMap(\.members).first { $0.member.accounts.contains { $0.slug == slug } }?.pair(id)
    }

    // MARK: Scenes

    @Test func inSync() throws {
        let s = try Scene(.inSync)
        let p = s.snapshot
        #expect(p.listedCount == 2)
        #expect(p.cards.isEmpty && p.banners.isEmpty && p.missing.isEmpty && p.setupRows.isEmpty)
        #expect(!p.needsAttention && p.canChange && p.canAuto)
        #expect(pair(p, "work", Self.review)?.headline == .ok)
        #expect(pair(p, "claude-default", Self.lint)?.headline == .ok || pair(p, "default", Self.lint)?.headline == .ok)
        #expect(Presenter.pluginProblems(s.input).isEmpty)
        #expect(p.accountLines("work")?.map(\.plugin) == [Self.lint, Self.review] || p.accountLines("work")?.map(\.plugin) == [Self.review, Self.lint])
        #expect(p.accountLines("personal") == nil, "personal has its own settings, which list nothing")
    }

    @Test func outOfDate() throws {
        let s = try Scene(.outOfDate)
        let p = s.snapshot
        let card = try #require(p.cards.only)
        #expect(card.title.contains("work") || card.title.contains("Work"), "\(card.title)")
        #expect(pair(p, "work", Self.lint)?.headline == .missing)
        #expect(p.needsAttention)
        let menu = Presenter.pluginProblems(s.input)
        #expect(menu.contains { $0.kind == .pluginsMissing }, "\(menu.map(\.heading))")
    }

    @Test func blocked() throws {
        let s = try Scene(.blocked)
        let p = s.snapshot
        guard case .blocked? = pair(p, "work", Self.deploy)?.headline else {
            Issue.record("deploy on work: \(String(describing: pair(p, "work", Self.deploy)?.headline))"); return
        }
        let menu = Presenter.pluginProblems(s.input)
        let b = try #require(menu.first { $0.kind == .pluginBlocked })
        #expect(b.heading == "Ornetic can't change 1 plugin", "one plugin, though two folders lack it")
        #expect(b.subtitle == "deploy")
    }

    @Test func needsSetup() throws {
        let s = try Scene(.needsSetup)
        let p = s.snapshot
        #expect(pair(p, "work", Self.review)?.headline == .needsSetup(["region"]))
        let row = try #require(p.setupRows.only)
        #expect(row.pair.plugin == Self.review)
        #expect(row.text.contains("needs region"), "\(row.text)")
        let menu = Presenter.pluginProblems(s.input)
        #expect(menu.first { $0.kind == .pluginNeedsSetup }?.heading == "1 plugin needs options entered")
    }

    @Test func halted() throws {
        let s = try Scene(.halted)
        let p = s.snapshot
        #expect(p.isHalted && !p.canChange && p.reviewCards.isEmpty)
        #expect(p.banners == [.halted])
        let h = try #require(p.halts.only)
        #expect(p.haltText(h, { _ in "then" }).hasSuffix(": lint@acme, then"), "\(p.haltText(h, { _ in "then" }))")
        #expect(p.resumeConfirmation.message.contains("lint@acme"))
        #expect(p.orphans.count == 1, "its plan file is gone, so History lists it on its own")
        let menu = Presenter.pluginProblems(s.input)
        #expect(menu.first?.kind == .pluginHalted)
        #expect(menu.first?.subtitle == "Check the plugins it names, then resume")
    }

    @Test func historyDamaged() throws {
        let s = try Scene(.historyDamaged)
        let p = s.snapshot
        #expect(p.historyDamaged && !p.canChange)
        #expect(p.banners == [.historyDamaged])
        let menu = Presenter.pluginProblems(s.input)
        #expect(menu.first?.kind == .pluginHalted)
        #expect(menu.first?.subtitle == "Start a new history file to continue")
    }

    @Test func noScenePlainDemo() throws {
        let s = try Scene(nil)
        let p = s.snapshot
        #expect(p.listedCount == 0 && p.banners.isEmpty && p.cards.isEmpty && !p.needsAttention)
    }

    // MARK: Words

    @Test func noEngineWords() throws {
        var texts: [String] = [
            PluginSyncSnapshot.autoInstallTitle, PluginSyncSnapshot.autoUpdateTitle, PluginSyncSnapshot.autoInstallLine,
            PluginSyncSnapshot.footer, PluginSyncSnapshot.addAccountNotice, PluginSyncSnapshot.noUndoText,
        ]
        for c in [PluginSyncSnapshot.resetConfirmation, PluginSyncSnapshot.newHistoryConfirmation] { texts += [c.title, c.message, c.button] }
        for b: PluginSyncSnapshot.Banner in [.halted, .historyDamaged, .prefsUnreadable, .cwdNotEmpty("~/x"), .cliTooOld] {
            texts += [b.text, b.button].compactMap { $0 }
        }
        for scene in PluginDemoScene.allCases {
            let s = try Scene(scene)
            let p = s.snapshot
            texts += [p.autoUpdateLine, p.lastCheckText()]
            texts += p.cards.map(\.title) + p.setupRows.map(\.text) + p.halts.map { p.haltText($0) } + p.orphans.map(\.text)
            let r = p.resumeConfirmation
            texts += [r.title, r.message, r.button]
            for g in p.report.groups {
                texts += g.marketplaceNotes.map(\.text)
                for m in g.members {
                    texts.append(m.member.name)
                    for pr in m.pairs { texts += [PluginCtl.headline(pr)] + PluginCtl.details(pr) }
                }
            }
            for slug in ["work", "personal", "api"] { texts += (p.accountLines(slug) ?? []).map(\.text) }
            for f in Findings.plugins(p.report, halts: p.halts, historyDamaged: p.historyDamaged) { texts += [f.title, f.detail] }
            for m in Presenter.pluginProblems(s.input) { texts += [m.heading, m.subtitle].compactMap { $0 } }
        }
        for t in texts {
            #expect(Copy.bannedWord(in: t, ignoring: []) == nil, "“\(t)”")
        }
    }

    // MARK: Actions

    @Test func reviewThenInstall() async throws {
        let s = try Scene(.outOfDate)
        let m = s.model()
        let groupId = try #require(m.pluginSnapshot.cards.only?.groupId)
        await m.reviewPlugins(groupId: groupId)
        #expect(m.lastError == nil, "\(m.lastError ?? "")")
        guard case .plugins(let planId)? = m.sheet else { Issue.record("no review sheet: \(String(describing: m.sheet))"); return }
        let row = try #require(m.pluginSnapshot.plan(planId))
        #expect(PluginReviewSheet.title(row) == "Install and Update Plugins")
        #expect(PluginReviewSheet.action(row) == "Install")
        #expect(row.steps.count == 2)
        await m.installPlugins(planId)
        #expect(m.lastError == nil, "\(m.lastError ?? "")")
        #expect(m.sheet == nil, "the sheet closes when every step finished")
        let p = m.pluginSnapshot
        #expect(p.missing.isEmpty && p.cards.isEmpty, "\(p.cards.map(\.title))")
        #expect(pair(p, "work", Self.review)?.record?.version == "1.2.0")
        #expect(p.history.map(\.plan.id) == [planId], "History lists the run")
    }

    @Test func cancelLeavesThingsAsTheyWere() async throws {
        let s = try Scene(.outOfDate)
        let m = s.model()
        await m.reviewPlugins(groupId: try #require(m.pluginSnapshot.cards.only?.groupId))
        guard case .plugins(let planId)? = m.sheet else { Issue.record("no review sheet"); return }
        await m.cancelPlugins(planId)
        #expect(m.sheet == nil && m.lastError == nil)
        #expect(pair(m.pluginSnapshot, "work", Self.lint)?.headline == .missing)
        #expect(m.pluginSnapshot.plan(planId)?.status == .cancelled)
    }

    @Test func resumeAfterAStop() async throws {
        let s = try Scene(.halted)
        let m = s.model()
        m.askResumePluginSync()
        let ask = try #require(m.ask)
        #expect(ask.confirmation.message.contains("lint@acme"))
        m.ask = nil
        await ask.run()
        #expect(!m.pluginSnapshot.isHalted && m.pluginSnapshot.canChange, "\(m.lastError ?? "")")
    }

    @Test func startNewHistoryFile() async throws {
        let s = try Scene(.historyDamaged)
        let m = s.model()
        m.askStartNewPluginHistory()
        let ask = try #require(m.ask)
        m.ask = nil
        await ask.run()
        #expect(!m.pluginSnapshot.historyDamaged, "\(m.lastError ?? "")")
        let kept = try FileManager.default.contentsOfDirectory(atPath: s.deps.env.pluginJournalFile.deletingLastPathComponent().path)
        #expect(kept.contains { $0.hasPrefix("plugin-journal") && $0 != "plugin-journal.jsonl" }, "the damaged file stays: \(kept)")
    }

    @Test func checkAgainClearsSetup() async throws {
        let s = try Scene(.needsSetup)
        let m = s.model()
        let row = try #require(m.pluginSnapshot.setupRows.only)
        await m.checkPluginSetup(row.pair)
        #expect(m.lastError == nil, "\(m.lastError ?? "")")
        #expect(m.pluginSnapshot.setupRows.isEmpty, "the demo's Claude says nothing's left to enter")
    }

    @Test func checkForUpdates() async throws {
        let s = try Scene(.inSync)
        let m = s.model()
        await m.checkPluginUpdates()
        #expect(m.lastError == nil, "\(m.lastError ?? "")")
        #expect(m.pluginSnapshot.lastCheck != nil)
    }

    @Test func addAccountNotice() async throws {
        let s = try Scene(.inSync)
        let m = s.model()
        try await m.createAccount(name: "notice")
        let slug = try #require(m.pluginNoticeSlug, "a new account on the shared settings file gets the notice")
        #expect(m.pluginSnapshot.listsPlugins(slug))
        m.openPluginsFromNotice()
        #expect(m.pluginNoticeSlug == nil && m.place == .item(.page(.plugins)))
        try await m.createAccount(name: "alone", useShared: false)
        #expect(m.pluginNoticeSlug == nil, "its own settings list nothing, so no notice")
    }

    @Test func demoClaudeRefusesOtherFolders() throws {
        let s = try Scene(.inSync)
        let cli = DemoPluginCLI(home: s.deps.env.home)
        #expect(throws: PDError.self) {
            try cli.run(PluginCommand.install(PluginSyncSnapshotTests.review), target: .dir(URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude")))
        }
        #expect(throws: PDError.self) { try cli.run(["plugin", "uninstall", "review@acme"], target: .defaultProfile) }
    }
}
