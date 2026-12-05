import Foundation
@testable import ProfileKit

/// A clock tests can move.
final class TestClock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
}

extension PluginLiveness {
    /// Every earlier group has exited.
    static let dead = PluginLiveness(groupAlive: { _ in false }, startTime: { _ in nil })
    /// Every earlier group is still running, with the start time it was recorded with.
    static func alive(startTime: UInt64? = nil) -> PluginLiveness {
        PluginLiveness(groupAlive: { _ in true }, startTime: { _ in startTime })
    }
}

/// A plugin scene plus the fake CLI, a fixed fingerprint key and a movable clock: everything a runner test needs.
final class PluginRun {
    let scene: PluginScene
    let fake: FakeClaude
    let clock = TestClock()
    let key: Data
    var cliVersion: String? = "2.1.400"
    var managed = false

    var fx: PluginFixture { scene.fx }
    var env: PDEnvironment { scene.fx.env }

    init(names: [String?] = [nil], plugins: [PluginFixture.CatalogPlugin] = [.init("a")],
         enabled: [String: JSONValue] = ["a@m": true]) throws {
        scene = try PluginScene()
        try scene.standard(names: names, plugins: plugins, enabled: enabled)
        fake = FakeClaude(home: scene.root)
        key = PluginFingerprintKey.load(scene.fx.env, create: true)!
    }

    // MARK: Plans

    func step(_ stepId: String, _ plugin: String, kind: PluginPlan.Kind = .install, in name: String? = nil,
              origin: PluginPlan.Origin = .manual) throws -> PluginPlan.Step {
        let g = scene.group
        switch PluginStepBuilder.step(stepId, kind: kind, plugin: .of(plugin), member: scene.member(name, in: g), group: g,
                                      key: key, origin: origin, cache: FileDigestCache()) {
        case .success(let s): return s
        case .failure(let r): throw r
        }
    }

    @discardableResult
    func plan(_ steps: [PluginPlan.Step], origin: PluginPlan.Origin = .manual) throws -> PluginPlan {
        let p = PluginStepBuilder.plan(origin: origin, group: scene.group, steps: steps, now: clock.now)
        try p.save(env)
        return p
    }

    /// One manual install step of `a` for the default account, saved.
    func installPlan(_ plugin: String = "a@m", kind: PluginPlan.Kind = .install, origin: PluginPlan.Origin = .manual) throws -> PluginPlan {
        try plan([step("s1", plugin, kind: kind, origin: origin)], origin: origin)
    }

    // MARK: Running

    var readWorld: (PDEnvironment) -> PluginWorld { { [fx] _ in fx.world() } }
    var nowFn: () -> Date { { [clock] in clock.now } }

    var runner: PluginPlanRunner {
        PluginPlanRunner(env: env, claude: fake, cliVersion: cliVersion, managed: managed, readWorld: readWorld,
                         cache: FileDigestCache(), now: nowFn, lockDeadline: 1)
    }

    @discardableResult
    func apply(_ plan: PluginPlan, _ stepIds: [String]? = nil) -> PluginPlanRunner.ApplyReport {
        runner.apply(planId: plan.id, stepIds: stepIds)
    }

    @discardableResult
    func recover(_ liveness: PluginLiveness = .dead) -> PluginRecovery.Outcome {
        guard let lock = AppLock.acquire(env, deadline: 1).lock else { return .failed("lock") }
        defer { lock.release() }
        return PluginRecovery.recoverLocked(env, readWorld: readWorld, now: nowFn, liveness: liveness)
    }

    func setPrefs(_ change: (inout PluginPrefs) -> Void) throws { try PluginPrefs.update(env, change) }

    // MARK: Reading back

    var history: PluginHistory { PluginHistory.load(env)! }
    var journalData: Data { (try? Data(contentsOf: env.pluginJournalFile)) ?? Data() }
    var journalText: String { String(decoding: journalData, as: UTF8.self) }
    var entries: [PJEntry] { PluginHistory.load(env)?.lines.map(\.entry) ?? [] }
    var types: [String] { entries.map(\.type) }
    var results: [PJResult] { entries.compactMap { if case .result(let r) = $0 { r } else { nil } } }
    var intents: [PJIntent] { entries.compactMap { if case .intent(let i) = $0 { i } else { nil } } }
    var setupChecks: [PJSetupCheck] { entries.compactMap { if case .setupCheck(let s) = $0 { s } else { nil } } }
    var checks: [PJCheck] { entries.compactMap { if case .check(let c) = $0 { c } else { nil } } }

    func memberKey(_ name: String? = nil) -> String { scene.member(name).key }

    /// `name`'s user record of `id`, as the world reads it.
    func record(_ id: String, in name: String? = nil) -> PluginRecord? { scene.member(name).store.user[.of(id)] }

    func settingsView() throws -> SettingsView { try SettingsView.read(scene.group.settingsPath, key: key) }

    /// Shared settings, as JSON.
    func settings() -> [String: JSONValue] {
        (try? JSONValue.parse(Data(contentsOf: fx.sharedSettings)))?.objectValue ?? [:]
    }

    func writeSettings(_ o: [String: JSONValue]) throws { try fx.write(.object(o), to: fx.sharedSettings) }
}
