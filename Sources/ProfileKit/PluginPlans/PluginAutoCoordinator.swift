import Foundation

/// When the coordinator should look again. `schedule` makes sure `work` runs once within `delay`: an earlier
/// request that's still pending stays, a later one is replaced.
public protocol AutoScheduler: AnyObject, Sendable {
    func schedule(after delay: TimeInterval, _ work: @escaping @Sendable () -> Void)
}

/// Runs scheduled work on one serial queue, so passes never overlap. Uses the monotonic clock, which stops while the
/// Mac sleeps; the app sends a wake trigger for that.
public final class DispatchAutoScheduler: AutoScheduler, @unchecked Sendable {
    private let queue: DispatchQueue
    private let mu = NSLock()
    private var due: DispatchTime?
    private var generation = 0

    public init(queue: DispatchQueue = DispatchQueue(label: "Ornetic.plugin-auto", qos: .utility)) { self.queue = queue }

    public func schedule(after delay: TimeInterval, _ work: @escaping @Sendable () -> Void) {
        let at = DispatchTime.now() + max(0, delay)
        mu.lock()
        if let d = due, d <= at { mu.unlock(); return }
        due = at
        generation += 1
        let g = generation
        mu.unlock()
        queue.asyncAfter(deadline: at) { [self] in
            mu.lock()
            guard generation == g else { mu.unlock(); return }
            due = nil
            mu.unlock()
            work()
        }
    }
}

/// Runs automatic installs, updates and checks in the background, one at a time (plan §2.10). Each pass reloads
/// everything, asks `PluginAutoPolicy` for at most one action, runs it under the app lock and lets go of the lock.
/// Never removes anything.
public final class PluginAutoCoordinator: @unchecked Sendable {
    public enum Trigger: String, Sendable { case launch, refresh, wake, idle, switchChanged, lockRetry, due }

    public enum PassOutcome: Hashable, Sendable {
        /// Not launched yet, or launch recovery hasn't finished.
        case notStarted
        case gated(AutoGate, wakeAt: Date?)
        case idle(wakeAt: Date?)
        case lockBusy
        case failed(String)
        case ran(AutoAction, ok: Bool)
    }

    /// One automatic change that finished, for the batched notice.
    public struct Done: Hashable, Sendable {
        public var kind: PluginPlan.Kind
        public var memberKey: String
        public var memberName: String
        public var plugin: PluginID
        public init(kind: PluginPlan.Kind, memberKey: String, memberName: String, plugin: PluginID) {
            self.kind = kind; self.memberKey = memberKey; self.memberName = memberName; self.plugin = plugin
        }
    }

    /// How long to wait when the lock is busy or an earlier command is still going.
    public static let lockRetry: TimeInterval = 30
    /// The longest gap between passes, so nothing waits forever on a change no trigger reports (policy files, say).
    public static let heartbeat: TimeInterval = 3600
    /// How long an action that was refused before anything ran is left alone.
    public static let transientSkip: TimeInterval = 30 * 60
    /// How long an action Ornetic couldn't build (or a check it refused) is left alone.
    public static let refusedSkip: TimeInterval = 6 * 3600
    /// Automatic plans older than this, with no step running, are removed.
    public static let planKeep: TimeInterval = 30 * 24 * 3600
    /// How long a `claude --version` answer is reused.
    static let cliKeep: TimeInterval = 600

    public let env: PDEnvironment
    let claude: any ClaudeRunning
    let cliVersion: @Sendable () -> String?
    let isManaged: @Sendable (_ orgManaged: Bool) -> Bool
    let readWorld: @Sendable (PDEnvironment) -> PluginWorld
    let cache: FileDigestCache
    let now: @Sendable () -> Date
    let liveness: PluginLiveness
    let tryAcquire: @Sendable (PDEnvironment) -> AppLock.Acquire
    let scheduler: any AutoScheduler

    /// Called with every batch of finished changes, once nothing else is left to do. Any thread.
    public var onNotice: (@Sendable ([Done]) -> Void)?
    /// Called after anything ran, so the app can look again. Any thread.
    public var onChange: (@Sendable () -> Void)?

    private let mu = NSLock()
    private var launched = false
    private var recovered = false
    private var busy = false
    private var orgManaged = false
    private var lastRelease: Date?
    private var done: [Done] = []
    private var skipping: [AutoAction: Date] = [:]
    private var cli: (at: Date, value: String?)?

    public init(env: PDEnvironment, claude: any ClaudeRunning, cliVersion: (@Sendable () -> String?)? = nil,
                isManaged: @escaping @Sendable (Bool) -> Bool = { PluginPolicy.isManaged(orgManaged: $0) },
                readWorld: @escaping @Sendable (PDEnvironment) -> PluginWorld = { PluginWorld.read($0) },
                cache: FileDigestCache = .shared, now: @escaping @Sendable () -> Date = Date.init,
                liveness: PluginLiveness = .system,
                tryAcquire: @escaping @Sendable (PDEnvironment) -> AppLock.Acquire = { AppLock.tryAcquire($0) },
                scheduler: any AutoScheduler = DispatchAutoScheduler()) {
        self.env = env; self.claude = claude
        self.cliVersion = cliVersion ?? { claude.version() }
        self.isManaged = isManaged; self.readWorld = readWorld; self.cache = cache; self.now = now
        self.liveness = liveness; self.tryAcquire = tryAcquire; self.scheduler = scheduler
    }

    private func locked<T>(_ body: () -> T) -> T { mu.lock(); defer { mu.unlock() }; return body() }

    // MARK: Inputs

    /// Starts the coordinator: launch recovery first, then passes.
    public func launch() {
        locked { launched = true }
        request(after: 0)
    }

    /// Something changed that could make automatic work possible or due.
    public func trigger(_ t: Trigger) { request(after: 0) }

    /// The app's own work in progress (a sheet, an alert, an apply, a switch change). Going idle triggers a pass.
    public func setBusy(_ b: Bool) {
        let wasBusy = locked { () -> Bool in let w = busy; busy = b; return w }
        if wasBusy && !b { trigger(.idle) }
    }

    /// Whether any account's settings say Claude is managed by an organization.
    public func setOrgManaged(_ m: Bool) { locked { orgManaged = m } }

    public var isRecovered: Bool { locked { recovered } }
    public var lastAutoRelease: Date? { locked { lastRelease } }
    public var pendingDone: [Done] { locked { done } }

    private func request(after delay: TimeInterval) {
        scheduler.schedule(after: delay) { [weak self] in self?.tick() }
    }

    // MARK: Passes

    /// Launch recovery if it's still needed, then one pass. Runs on the scheduler's queue (tests call it directly).
    @discardableResult
    public func tick() -> PassOutcome {
        guard locked({ launched }) else { return .notStarted }
        if !isRecovered, !recoverAtLaunch() { return .notStarted }
        return pass()
    }

    /// Settles what an earlier run left open and tidies old automatic plans. False when it has to wait.
    func recoverAtLaunch() -> Bool {
        guard let lock = tryAcquire(env).lock else {
            request(after: Self.lockRetry)
            return false
        }
        defer { lock.release() }
        switch PluginRecovery.recoverLocked(env, readWorld: readWorld, now: now, liveness: liveness) {
        case .waiting, .failed:
            request(after: Self.lockRetry)
            return false
        case .done, .damaged:
            Self.removeOldAutoPlans(env, now: now())
            locked { recovered = true }
            return true
        }
    }

    func currentCLI(at t: Date) -> String? {
        if let c = locked({ cli }), t >= c.at, t.timeIntervalSince(c.at) < Self.cliKeep { return c.value }
        let v = cliVersion()
        locked { cli = (t, v) }
        return v
    }

    func decide(at t: Date) -> AutoDecision {
        let (busy, last, org, skip) = locked { (busy, lastRelease, orgManaged, skipping) }
        let cli = currentCLI(at: t)
        return PluginAutoPolicy.decide(world: readWorld(env), prefs: PluginPrefs.load(env), journal: PluginHistory.load(env),
                                       plans: PluginPlan.all(env), now: t, busy: busy, lastAutoRelease: last, cli: cli,
                                       managed: isManaged(org), recovered: true, skipping: skip, cache: cache)
    }

    func pass() -> PassOutcome {
        let t = now()
        let first = decide(at: t)
        guard first.action != nil else { return settle(first, at: t) }

        guard let lock = tryAcquire(env).lock else {
            request(after: Self.lockRetry)
            return .lockBusy
        }
        var held = true
        func release() {
            guard held else { return }
            held = false
            lock.release()
            let at = now()
            locked { lastRelease = at }
        }
        defer { release() }

        switch PluginRecovery.recoverLocked(env, readWorld: readWorld, now: now, liveness: liveness) {
        case .done: break
        case .waiting(let pid):
            release()
            request(after: Self.lockRetry)
            return .failed(PluginRecovery.waitingMessage(pid))
        case .damaged:
            release()
            request(after: Self.heartbeat)
            return .failed(PluginJournal.damagedMessage)
        case .failed(let m):
            release()
            request(after: Self.lockRetry)
            return .failed(m)
        }

        // Everything again, now that nothing else can change plugin files.
        let t2 = now()
        let second = decide(at: t2)
        guard let action = second.action else {
            release()
            return settle(second, at: t2)
        }
        let cli = currentCLI(at: t2)
        let ok: Bool
        var finished: Done?
        switch action {
        case .install(let m, let p), .update(let m, let p):
            let kind: PluginPlan.Kind = if case .install = action { .install } else { .update }
            (ok, finished) = runChange(action, kind: kind, member: m, plugin: p, cli: cli, lock: lock)
        case .check(let m, let mk):
            let r = PluginChecks.runLocked(env, claude: claude, cliVersion: cli, lock: lock, memberKey: m, marketplace: mk,
                                           readWorld: readWorld, now: now)
            if r.status == nil { skip(action, for: Self.refusedSkip) }
            ok = r.status == .ok
        }
        release()

        if let finished {
            locked { done.append(finished) }
            let pending = Set(PluginHistory.load(env)?.pendingSetup.filter { $0.member == finished.memberKey } ?? [])
            if !pending.isEmpty {
                PluginRecovery.runSetupChecks(env, claude: claude, cliVersion: cli, readWorld: readWorld, now: now, only: pending)
            }
        }
        onChange?()
        request(after: PluginAutoPolicy.spacing)
        return .ran(action, ok: ok)
    }

    /// Nothing to run: hand over the batched notice when nothing is about to run, and plan the next look.
    func settle(_ d: AutoDecision, at t: Date) -> PassOutcome {
        if d.gate.map({ !$0.isPassing }) ?? true {
            let batch = locked { () -> [Done] in let b = done; done = []; return b }
            if !batch.isEmpty { onNotice?(batch) }
        }
        switch d.gate {
        case .busy?:
            break // Going idle triggers a pass.
        case .recovering?:
            request(after: Self.lockRetry)
        default:
            let wait = d.wakeAt.map { max(0, $0.timeIntervalSince(t)) } ?? Self.heartbeat
            request(after: min(wait, Self.heartbeat))
        }
        if let g = d.gate { return .gated(g, wakeAt: d.wakeAt) }
        return .idle(wakeAt: d.wakeAt)
    }

    /// Builds a one-step automatic plan and runs it under `lock`.
    func runChange(_ action: AutoAction, kind: PluginPlan.Kind, member key: String, plugin: PluginID, cli: String?,
                   lock: AppLock) -> (ok: Bool, done: Done?) {
        let world = readWorld(env)
        guard let g = world.group(containing: key), let m = g.member(key) else {
            skip(action, for: Self.refusedSkip)
            return (false, nil)
        }
        guard let fkey = PluginFingerprintKey.load(env, create: true) else {
            skip(action, for: Self.transientSkip)
            return (false, nil)
        }
        let step: PluginPlan.Step
        switch PluginStepBuilder.step("s1", kind: kind, plugin: plugin, member: m, group: g, key: fkey, origin: .auto, cache: cache) {
        case .success(let s): step = s
        case .failure:
            skip(action, for: Self.refusedSkip)
            return (false, nil)
        }
        let plan = PluginStepBuilder.plan(origin: .auto, group: g, steps: [step], now: now())
        do { try plan.save(env) } catch {
            skip(action, for: Self.transientSkip)
            return (false, nil)
        }
        let org = locked { orgManaged }
        let runner = PluginPlanRunner(env: env, claude: claude, cliVersion: cli, managed: isManaged(org), readWorld: readWorld,
                                      cache: cache, now: now)
        let (report, _) = runner.runStepLocked(plan, step, lock: lock)
        switch report.outcome {
        case .result(.done, _):
            return (true, Done(kind: kind, memberKey: key, memberName: m.name, plugin: plugin))
        case .result:
            // Failed and stale results back off through the journal; halting ones stop everything.
            return (false, nil)
        case .transient, .notRun:
            skip(action, for: Self.transientSkip)
            return (false, nil)
        }
    }

    func skip(_ a: AutoAction, for interval: TimeInterval) {
        let until = now().addingTimeInterval(interval)
        locked { skipping[a] = until }
    }

    // MARK: Housekeeping

    /// Removes automatic plans older than 30 days that have no step running. Callers hold the lock.
    static func removeOldAutoPlans(_ env: PDEnvironment, now: Date) {
        guard let h = PluginHistory.load(env) else { return }
        for plan in PluginPlan.all(env) where plan.origin == .auto && now.timeIntervalSince(plan.createdAt) > planKeep {
            guard !plan.steps.contains(where: { h.stepState(plan.id, $0.stepId) == .running }) else { continue }
            try? FileManager.default.removeItem(at: PluginPlan.file(env, plan.id))
        }
    }

    // MARK: Notice

    /// "Installed expo, parallel and stripe on Account 3. Restart open Claude sessions to use them."
    public static func noticeText(_ batch: [Done]) -> (title: String, body: String)? {
        guard !batch.isEmpty else { return nil }
        struct Line: Hashable { var kind: PluginPlan.Kind; var member: String }
        var order: [Line] = []
        var names: [Line: [String]] = [:]
        var memberNames: [String: String] = [:]
        for d in batch {
            let l = Line(kind: d.kind, member: d.memberKey)
            if names[l] == nil { order.append(l) }
            if !(names[l, default: []].contains(d.plugin.name)) { names[l, default: []].append(d.plugin.name) }
            memberNames[d.memberKey] = d.memberName
        }
        let sentences = order.map { l in
            "\(l.kind == .install ? "Installed" : "Updated") \(list(names[l] ?? [])) on \(memberNames[l.member] ?? l.member)."
        }
        let count = batch.count
        let tail = count == 1 ? "Restart open Claude sessions to use it." : "Restart open Claude sessions to use them."
        return ("Plugins synced", (sentences + [tail]).joined(separator: " "))
    }

    static func list(_ items: [String]) -> String {
        items.count <= 1 ? (items.first ?? "") : items.dropLast().joined(separator: ", ") + " and " + items.last!
    }
}
