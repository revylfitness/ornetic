import AppKit
import ProfileKit
import DeckPresenter

/// What the model keeps about the login beside the coordinator itself.
struct LoginWiring {
    /// The parts the coordinator was given. Nil until some are attached.
    var parts: LoginPartsRule.Parts?
    /// The stand-in behind the parts, when the parts are the stand-in ones.
    var standIn: LoginStandIn?
    /// The login window's host, when there is one.
    var host: AccountLoginWindowHost?
    /// A Log In press was handed to the coordinator, so its parts stay what they are.
    var pressed = false
    /// The account the login window was last put up for.
    var attemptName: String?
    /// Asks for the login lock for Remove Account, without waiting. Until parts are attached it is never given.
    var removalLock: @Sendable () -> AccountLoginTake = { .failed }
}

extension AppModel {
    /// The parts of a model nobody has attached anything to: every press is refused, and the model's own alert
    /// says so.
    func refusingLoginParts() -> AccountLoginDeps {
        var parts = AccountLoginDeps.refusing
        parts.showRefusal = { [weak self] in self?.show(message: $0) }
        return parts
    }

    /// Gives the coordinator its parts, and says which ones it got. Nil means nothing was changed: that is the
    /// answer once a Log In press has been handed over, and while a login is being decided, running or shown.
    ///
    /// The parts that were asked for are not always the ones attached. Demo data never gets the real parts, and
    /// real data never gets the stand-in ones. In both cases every press is refused instead.
    @discardableResult
    public func attachLogin(_ asked: LoginPartsRule.Parts, standIn: LoginStandIn = LoginStandIn(),
                            host: AccountLoginWindowHost? = nil) -> LoginPartsRule.Parts? {
        guard !loginWiring.pressed, !login.isBusy, !login.isQuitting, login.window == nil, login.sheet == nil
        else { return nil }
        let parts: LoginPartsRule.Parts = switch asked {
        case .standIn: deps.isDemo ? .standIn : .refusing
        case .live: deps.isDemo ? .refusing : .live
        case .refusing: .refusing
        }
        var wiring = LoginWiring()
        wiring.parts = parts
        let made: AccountLoginDeps
        switch parts {
        case .refusing:
            made = refusingLoginParts()
            // Real data is guarded by the real lock even here. Demo data has no lock to ask.
            if !deps.isDemo { wiring.removalLock = Self.realRemovalLock(env) }
        case .standIn:
            wiring.standIn = standIn
            wiring.host = host
            wiring.removalLock = { standIn.removalTake() }
            made = standIn.parts(
                showWindow: { [weak self] title, closed in
                    self?.noteLoginWindow()
                    host?.show(title: title, closed: closed)
                },
                closeWindow: { host?.close() },
                openTerminal: { [weak self] in self?.openLoginTerminal($0) },
                showRefusal: { [weak self] in self?.show(message: $0) })
        case .live:
            let shown = host ?? AccountLoginWindowHost()
            wiring.host = shown
            wiring.removalLock = Self.realRemovalLock(env)
            made = AccountLoginDeps.live(env, AccountLoginDeps.Surface(
                switchOn: { [weak self] in self?.input?.settings.inAppLogin ?? false },
                showWindow: { [weak self] title, closed in
                    self?.noteLoginWindow()
                    shown.show(title: title, closed: closed)
                },
                closeWindow: { shown.close() },
                anchor: { shown.window },
                openTerminal: { [weak self] in self?.openLoginTerminal($0) },
                showRefusal: { [weak self] in self?.show(message: $0) }))
        }
        // The window draws the coordinator the model has at the moment the window is put up.
        wiring.host?.content = { [weak self] in self.map { AccountLoginWindowHost.controller(for: $0.login) } }
        loginWiring = wiring
        login = AccountLoginCoordinator(made)
        tellStandIn()
        return parts
    }

    /// The reference the last load made for an account. Nil when that load could not tell which folder the
    /// account uses.
    public func loginReference(_ slug: String) -> AccountRef? { loginReferences[slug] }

    /// The reference a control takes along for what it asks for: the account's, when it asks for a Log In.
    public func loginReference(for intent: Intent) -> AccountRef? {
        if case .logIn(let slug) = intent { return loginReference(slug) }
        return nil
    }

    /// The one way a login starts. `reference` is the one the pressed control was drawn with. A reference made for
    /// another account counts as none, and with none the coordinator refuses.
    public func logIn(_ slug: String, reference: AccountRef?, press: AccountLoginCoordinator.Press = .logIn) {
        loginWiring.pressed = true
        let carried = reference.flatMap { $0.slug == slug ? $0 : nil }
        login.press(press, reference: carried, name: input?.name(slug) ?? slug)
    }

    /// Does what a control asks for. A Log In takes along the reference the control was drawn with.
    public func perform(_ intent: Intent, carrying reference: AccountRef?) {
        if case .logIn(let slug) = intent {
            logIn(slug, reference: reference)
        } else {
            perform(intent)
        }
    }

    /// Opens Terminal for a login the coordinator has decided on. This is the only place a login reaches the
    /// model's actions. A launch that fails is shown once and not tried again.
    func openLoginTerminal(_ request: AccountLoginTerminal) {
        let terminal = input?.settings.terminalApp ?? "Terminal"
        do {
            switch request {
            case .login(let ref, let name, let cli, let agreed):
                try actions.logIn(CheckedLogin(ref: ref, name: name, cli: cli, agreed: agreed), env: env, terminal: terminal)
            case .plain(let ref, let name):
                // The plain form goes by the account as the last load saw it, so that account must still be the
                // one the press was made for.
                guard let i = identity(ref.slug), i.isAntigravity, i.tool == ref.tool, i.isDefault == ref.isDefault,
                      loginReferences[ref.slug] == ref
                else {
                    show(message: AccountLoginText.failure(.accountChanged, tool: ref.tool, account: name))
                    return
                }
                try actions.logIn(i, env: env, terminal: terminal)
            }
        } catch {
            show(error)
        }
    }

    /// Makes a reference for every account of a load. It reads the saved list of accounts once, strictly, and
    /// looks at each folder. It cannot ask the Keychain. An account whose folder it cannot pin down gets none.
    nonisolated static func captureLoginReferences(_ input: DeckInput, _ env: PDEnvironment) -> [String: AccountRef] {
        let saved = Result { try Registry.loadStrict(env) }
        let parts = AccountLoginProbe.Dependencies(
            registry: { try saved.get() }, keychain: { _, _ in .error(-1) }, owner: getuid(),
            defaultFolders: [.claude: env.defaultFolder, .codex: env.defaultCodexHome,
                             .antigravity: env.defaultAntigravityHome],
            dataFolder: env.appSupport)
        var found: [String: AccountRef] = [:]
        for i in input.scan.identities {
            guard let ref = try? AccountLoginProbe.capture(slug: i.slug, parts), ref.tool == i.tool,
                  ref.isDefault == i.isDefault
            else { continue }
            found[i.slug] = ref
        }
        return found
    }

    /// Keeps the references that came with a load. Nothing is redrawn when they are the ones already kept.
    func storeLoginReferences(_ fresh: [String: AccountRef]) {
        if loginReferences != fresh { loginReferences = fresh }
        tellStandIn()
    }

    /// Tells the stand-in what the last load found, which is all it answers from.
    private func tellStandIn() {
        guard let standIn = loginWiring.standIn else { return }
        let noLogin = input.map { loaded in
            Set(loaded.scan.identities.map(\.slug).filter { loaded.scan.status($0)?.kind == .notLoggedIn })
        } ?? []
        standIn.loaded(references: loginReferences, noLogin: noLogin)
    }

    /// Remembers whose login window is going up.
    private func noteLoginWindow() {
        loginWiring.attemptName = login.window?.name
    }

    /// The new account whose page says how to get its plugins. It waits while the login window is up.
    public var shownPluginNoticeSlug: String? { login.windowIsUp ? nil : pluginNoticeSlug }

    /// The Mac woke up.
    public func macWoke() {
        pluginAutoWake()
        login.macWoke()
    }

    /// The answer to a quit. The login is told at once; the app may go when no change is being written and the
    /// login has answered. `reply` runs at most once, and only when the answer was "later".
    func quitReply(_ gate: QuitGate, reply: @escaping @MainActor () -> Void) -> NSApplication.TerminateReply {
        gate.terminate(busy: { self.busy }, tellLogin: { self.login.quit($0) }, reply: reply)
    }

    /// Runs a removal while holding the login lock, so that no login can start meanwhile, and gives the lock back
    /// when the removal has ended, whatever it said. Without the lock nothing is removed, and the answer is the
    /// sentence a Log In press would get for the same reason.
    func underRemovalLock(_ i: Identity, _ removal: @MainActor () async -> String?) async -> String? {
        if login.state.isActive || login.state == .stopping {
            return AccountLoginText.failure(.finishFirst, tool: i.tool, account: loginAttemptName(i))
        }
        let ask = loginWiring.removalLock
        let answer = await Task.detached { ask() }.value
        guard case .taken(let hold) = answer else {
            let why = AccountLoginRules.refusal(AccountLoginEnding.lock(answer)) ?? .notSafe
            return AccountLoginText.failure(why, tool: i.tool, account: loginAttemptName(i))
        }
        let said = await removal()
        await Task.detached { hold.release() }.value
        return said
    }

    /// The account a running login belongs to, as its window names it.
    private func loginAttemptName(_ i: Identity) -> String {
        login.window?.name ?? loginWiring.attemptName ?? Copy.name(i)
    }

    /// The real login lock, asked for a removal. Nothing can be started under it.
    nonisolated static func realRemovalLock(_ env: PDEnvironment) -> @Sendable () -> AccountLoginTake {
        {
            AccountLoginDeps.take(AccountLoginLock.take(for: .removal, .live(env))) { held in
                AccountLoginHold(
                    turnIntoAttempt: { false },
                    start: { _ in .failure(AccountLoginRunner.Failure(step: .lock, ending: .nothingStarted, recordRemains: false)) },
                    removeRecord: { false },
                    release: { held.release() })
            }
        }
    }
}
