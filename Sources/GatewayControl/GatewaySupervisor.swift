import Foundation
import Security
import GatewayRuntime
import GatewayCore

public actor GatewaySupervisor {
    public let vault: GatewayVault
    private let binary: URL
    private let fixture: URL?
    private let session: String
    private var process: Process?
    private var writer: FileHandle?
    private var failures: [Date] = []
    private var explanation: String?
    private var launchTask: Task<Void,Never>?
    private var oauthTransport:ProviderTransport?
    private var challenge:(challenge:OAuthChallenge,name:String,models:[String],replaceID:String?)?
    private var callbackListener:OAuthCallbackListener?
    private var signInStatus:String?
    private var cachedQuotas:[String:AccountQuota] = [:]
    private func transport() throws -> ProviderTransport {
        if oauthTransport == nil {oauthTransport=try ProviderTransport(fixture:fixture)}
        guard let oauthTransport else {throw GatewayError.unavailable};return oauthTransport
    }
    private func oauth() throws -> ProviderOAuth {
        return try ProviderOAuth(vault:vault,transport:try transport())
    }
    private func stopSignInListener() {
        callbackListener?.stop()
        callbackListener = nil
    }
    private func completeSignIn(callback: String) async throws -> String {
        guard let pending = challenge else { throw GatewayError.invalid }
        _ = try pending.challenge.code(in: callback)
        stopSignInListener()
        try GatewayHandoff(vault).ordinary { challenge = nil }
        let grant = try await oauth().complete(pending.challenge, callback: callback)
        let profile = ProviderOAuth.decodeIDToken(grant.idToken)
        let resolvedName: String = {
            let trimmed = pending.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed.lowercased() != pending.challenge.provider.title.lowercased() { return trimmed }
            return profile.email ?? (trimmed.isEmpty ? pending.challenge.provider.title : trimmed)
        }()
        try vault.change { img in
            if let replaceID = pending.replaceID, let idx = img.accounts.firstIndex(where: { $0.id == replaceID && $0.provider == pending.challenge.provider }) {
                if let email = profile.email { img.accounts[idx].email = email }
                if let workspace = profile.workspace { img.accounts[idx].workspace = workspace }
                if let plan = profile.plan { img.accounts[idx].plan = plan }
                img.grants[replaceID] = grant
                img.clearCooldowns(for: replaceID)
                img.rotations?[replaceID] = nil
                img.refreshFailures?[replaceID] = nil
            } else {
                var account = GatewayAccount(
                    id: UUID().uuidString,
                    index: UUID().uuidString,
                    name: resolvedName,
                    provider: pending.challenge.provider,
                    models: pending.models.isEmpty ? nil : pending.models
                )
                account.email = profile.email
                account.workspace = profile.workspace
                account.plan = profile.plan
                img.accounts.append(account)
                img.grants[account.id] = grant
            }
        }
        if let replaceID = pending.replaceID {
            cachedQuotas[replaceID] = nil
            vault.saveQuotas(Array(cachedQuotas.values))
        }
        signInStatus = pending.replaceID != nil ? "Account re-authenticated." : "Account connected."
        return signInStatus!
    }
    private func handleAutomaticCallback(_ callback: String) async {
        do {
            _ = try await completeSignIn(callback: callback)
        } catch {
            stopSignInListener()
            signInStatus = (error as? GatewayError)?.rawValue ?? "Sign-in could not be completed."
        }
    }
    private func fetchAllQuotas() async throws {
        let img = try vault.read()
        let client = try transport()
        let oauthHelper = try oauth()
        let activeIDs = Set(img.accounts.map(\.id)).union([AccountQuota.localAntigravityID])
        cachedQuotas = cachedQuotas.filter { activeIDs.contains($0.key) }

        var resolved: [(GatewayAccount, GatewayGrant)] = []
        var renewedInPass = Set<String>()
        let hasVaultAntigravity = img.accounts.contains { $0.enabled && $0.provider == .antigravity }
        for account in img.accounts where account.enabled && [.claude, .codex, .antigravity].contains(account.provider) {
            guard let original = img.grants[account.id] else { continue }
            if account.provider == .antigravity {
                resolved.append((account, original))
                continue
            }
            guard let grant = try? await oauthHelper.usableGrant(account.id, grant: original) else {
                cachedQuotas[account.id] = nil
                continue
            }
            if grant != original { renewedInPass.insert(account.id) }
            resolved.append((account, grant))
        }

        let checkLocalAntigravity = !vault.isRehearsal && !hasVaultAntigravity
        let results = await withTaskGroup(of: AccountQuota?.self, returning: [AccountQuota].self) { group in
            for (account, grant) in resolved {
                group.addTask {
                    await QuotaFetcher.fetch(account: account, grant: grant, transport: client)
                }
            }
            if checkLocalAntigravity {
                group.addTask {
                    await QuotaFetcher.fetchLocalAntigravity()
                }
            }
            var out: [AccountQuota] = []
            for await item in group {
                if let item { out.append(item) }
            }
            return out
        }
        if checkLocalAntigravity && !results.contains(where: { $0.id == AccountQuota.localAntigravityID }) {
            cachedQuotas[AccountQuota.localAntigravityID] = nil
        }
        let resolvedByID = Dictionary(uniqueKeysWithValues: resolved.map { ($0.0.id, $0) })
        for var item in results {
            if item.statusCode == 401,
               !renewedInPass.contains(item.id),
               let (account, grant) = resolvedByID[item.id],
               grant.kind == .oauth, !grant.pending,
               [.claude, .codex].contains(account.provider),
               grant.refreshToken != nil, grant.oauthClientID != nil,
               let renewed = try? await oauthHelper.renew(account.id, observed: grant),
               renewed.generation != grant.generation || renewed.token != grant.token {
                item = await QuotaFetcher.fetch(account: account, grant: renewed, transport: client)
            }
            if item.isAuthError {
                // Never mask expired/revoked credentials behind stale quota bars.
                cachedQuotas[item.id] = item
            } else if item.windows.isEmpty, let existing = cachedQuotas[item.id], !existing.windows.isEmpty {
                // Keep last known quota windows when a refresh hits a transient error (e.g. HTTP 429).
                var preserved = existing
                preserved.error = item.error
                preserved.statusCode = item.statusCode
                cachedQuotas[item.id] = preserved
            } else {
                cachedQuotas[item.id] = item
            }
        }
        vault.saveQuotas(Array(cachedQuotas.values))
    }
    private var catalogTimer: Task<Void, Never>?
    private var catalogRequest: Task<ModelCatalogFetcher.FetchResult, Error>?
    private var lastCatalogAttempt: Date?
    private var favoritesCheck: (date: Date, status: String)?

    private func scheduleCatalog() {
        guard !vault.isRehearsal else { return }
        catalogTimer?.cancel()
        catalogTimer = Task { [weak self] in
            await CatalogSchedule.run {
                await self?.automaticRefresh()
            }
        }
    }

    private func automaticRefresh(force: Bool = false) async {
        guard process?.isRunning == true, !Task.isCancelled else { return }
        if !force {
            if catalogRequest != nil { return }
            if let lastCatalogAttempt, Date().timeIntervalSince(lastCatalogAttempt) < 60 { return }
        }
        do {
            let fetched = try await fetchCatalog()
            checkFavorites(fetched)
        } catch {
            if !Task.isCancelled {
                favoritesCheck = (Date(), "Couldn’t check for new models. Ornetic will retry at the next refresh.")
            }
        }
    }

    private func checkFavorites(_ fetched: ModelCatalogFetcher.FetchResult) {
        // Recheck the switch after the network request. Never promote a cached result
        // for a provider that failed this check, or write preferences during a handoff.
        guard !Task.isCancelled, process?.isRunning == true else { return }
        do {
            try GatewayHandoff(vault).ordinary {
                let current = try vault.read()
                guard current.autoUpdateT3Favorites == true else { return }
                let fresh = current.availableCatalog(fetched.modelsByProvider)
                let settings = vault.isRehearsal ? ModelDefaults(home: vault.root) : ModelDefaults()
                let result = try settings.upgradeT3Favorites(fresh: fresh)
                favoritesCheck = (Date(), result)
            }
        } catch {
            let reason = (error as? ModelDefaults.Failure)?.rawValue ?? "Couldn’t update T3 Code favorites."
            favoritesCheck = (Date(), reason + " Ornetic will retry at the next refresh.")
        }
    }

    private func fetchCatalog() async throws -> ModelCatalogFetcher.FetchResult {
        if let catalogRequest { return try await catalogRequest.value }
        let request = Task { try await self.loadCatalog() }
        catalogRequest = request
        lastCatalogAttempt = Date()
        defer { catalogRequest = nil }
        return try await request.value
    }

    private func loadCatalog() async throws -> ModelCatalogFetcher.FetchResult {
        let img = try GatewayHandoff(vault).ordinary { try vault.read() }
        let client = try transport()
        let oauthHelper = try oauth()
        var grants = img.grants
        for account in img.accounts where account.enabled && [.claude, .codex].contains(account.provider) {
            if let grant = grants[account.id] {
                grants[account.id] = try? await oauthHelper.usableGrant(account.id, grant: grant)
            }
        }
        let fetched = await ModelCatalogFetcher.fetch(accounts: img.accounts, grants: grants, transport: client)
        try Task.checkCancellation()
        guard !fetched.modelsByProvider.isEmpty else { return fetched }
        try vault.change { s in
            guard s.accounts == img.accounts else { throw GatewayError.conflict }
            var merged = s.catalogModels ?? [:]
            for (provider, models) in fetched.modelsByProvider {
                merged[provider] = models
            }
            s.catalogModels = merged
            s.catalogUpdatedAt = Date()
        }
        return fetched
    }

    private func catalogSummary(_ fetched: ModelCatalogFetcher.FetchResult, syncCodex: Bool) -> String {
        guard !fetched.modelsByProvider.isEmpty else {
            return fetched.errors.isEmpty ? "No enabled Claude or Codex accounts to query." : fetched.errors.joined(separator: " ")
        }
        var parts: [String] = []
        if let c = fetched.modelsByProvider[GatewayProvider.claude.rawValue] { parts.append("\(c.count) Claude") }
        if let o = fetched.modelsByProvider[GatewayProvider.codex.rawValue] { parts.append("\(o.count) Codex") }
        var summary = "Updated catalog: " + parts.joined(separator: ", ") + " models."
        if syncCodex && !vault.isRehearsal, let rawCodex = fetched.rawCodexPayload {
            switch ModelCatalogFetcher.syncCodexCatalog(rawCodexData: rawCodex) {
            case .synced(_, let added, let total):
                summary += added > 0 ? " Codex catalog synced (+\(added), \(total) total)." : " Codex catalog up to date (\(total) models)."
            case .skipped:
                break
            case .failed(let reason):
                summary += " \(reason)"
            }
        }
        if !fetched.errors.isEmpty {
            summary += " " + fetched.errors.joined(separator: " ")
        }
        return summary
    }
    private var bootstrapped = false
    private struct Intent: Codable { var session: String; var running: Bool }
    public init(vault: GatewayVault, binary: URL, fixture: URL? = nil, session: String? = nil) {
        self.vault = vault; self.binary = binary; self.fixture = fixture
        self.session = session ?? GatewayPlatform.sessionEpoch
    }
    private var intentURL: URL { vault.root.appendingPathComponent("run.json") }
    private func saved() -> Intent? { (try? GatewayDisk.read(intentURL)).flatMap { try? JSONDecoder().decode(Intent.self,from:$0) } }
    private func want(_ running:Bool) throws { try GatewayDisk.write(JSONEncoder().encode(Intent(session:session,running:running)),to:intentURL) }
    public func reconcile() async {
        guard !bootstrapped else { return }; bootstrapped=true
        guard vault.exists else { return }
        do {
            let img=try vault.read(), last=saved()
            if cachedQuotas.isEmpty {
                for q in vault.loadQuotas() { cachedQuotas[q.id] = q }
            }
            if !vault.isRehearsal,let j=try GatewayHandoff(vault).existing(),j.phase != .committed {
                if j.phase == .restored {explanation="Previous service restored";return}
                let result=try await GatewayRecovery(vault).run(MacRecovery(vault:vault));explanation=result == .restored ? "Previous service restored":"Restore needs attention";return
            }
            if (last?.session == session ? last?.running == true : img.atLogin) { try want(true); try spawn() }
        } catch GatewayError.locked {
            explanation="Unlock the gateway’s private store to resume."
            launchTask=Task {try? await Task.sleep(for:.seconds(5));guard !Task.isCancelled else{return};bootstrapped=false;await reconcile()}
        } catch { explanation=(error as? GatewayError)?.rawValue ?? "The service could not resume." }
    }
    private func spawn() throws {
        if process?.isRunning == true { return }
        let p=Process(), input=Pipe()
        p.executableURL=binary
        if vault.isRehearsal, let fixture { p.arguments=["--supervised-rehearsal",vault.root.path,fixture.absoluteString,String(try vault.read().port)] }
        else {
            guard !vault.isRehearsal, fixture == nil, GatewayPlatform.validInstalledHelper(id:GatewayIdentity.supervisor),
                  let sig=try? GatewayPlatform.signingInfo(binary), sig.id == GatewayIdentity.worker, sig.team == (try? GatewayPlatform.signingInfo().team) else { throw GatewayError.unauthorized }
            let img=try vault.read()
            let owner = ListenerInspection.inspect(port: img.port)
            if owner.owner == .easy || owner.owner == .other {
                throw GatewayError.busy
            }
            p.arguments=["--serve"]
        }
        p.standardInput=input; p.standardOutput=FileHandle.nullDevice; p.standardError=FileHandle.nullDevice
        let secret=try vault.workerKey()
        p.terminationHandler={ [weak self] ended in Task { await self?.ended(ended.processIdentifier) } }
        try? FileManager.default.removeItem(at:vault.root.appendingPathComponent("ready.json"))
        try p.run(); process=p; writer=input.fileHandleForWriting
        do { if !vault.isRehearsal { try writer?.write(contentsOf:secret) } }
        catch { p.terminate(); throw GatewayError.locked }
        explanation=nil
        scheduleCatalog()
    }
    private func stopCatalog() {
        catalogTimer?.cancel()
        catalogTimer = nil
        lastCatalogAttempt = nil
        catalogRequest?.cancel()
    }
    private func ended(_ pid:Int32) {
        guard process?.processIdentifier == pid else { return }; process=nil; try? writer?.close(); writer=nil
        stopCatalog()
        guard saved()?.running == true else { return }
        failures=failures.filter { Date().timeIntervalSince($0)<60 }; failures.append(Date())
        if failures.count >= 3 { try? want(false); explanation="The service stopped three times. Check the port, then restart."; return }
        explanation="Restarting"; let delay=failures.count
        launchTask=Task { try? await Task.sleep(for:.seconds(delay)); guard !Task.isCancelled, saved()?.running == true else { return }
            do { try spawn() } catch { explanation=(error as? GatewayError)?.rawValue ?? "Could not restart." }
        }
    }
    private func snapshot(includeActivity: Bool = true) throws -> ControlSnapshot {
        guard vault.exists else { return .init() }
        let s=try vault.read(); var view=ControlSnapshot(image:s)
        if let p=process,p.isRunning {
            let f=vault.root.appendingPathComponent("ready.json")
            if let d=try? GatewayDisk.read(f),let ready=try? JSONDecoder().decode(GatewayReadiness.self,from:d),
               ready.pid==p.processIdentifier,ready.instance==s.instance,ListenerInspection.inspect(port:ready.port,worker:p.processIdentifier).owner == .ornetic { view.state="Running";view.generation=ready.generation;view.runningPort=ready.port }
            else {view.state="Starting"}
        } else if let explanation { view.state=explanation }
        if includeActivity {
            view.activity = Array((try GatewayRecords(vault).list(limit: 2000)).reversed())
        }
        var quotas = s.accounts.compactMap { cachedQuotas[$0.id] }
        if !s.accounts.contains(where: { $0.enabled && $0.provider == .antigravity }),
           let localAgy = cachedQuotas[AccountQuota.localAntigravityID] {
            quotas.append(localAgy)
        }
        view.quotas = quotas
        if view.autoUpdateT3Favorites {
            view.t3FavoritesStatus = favoritesCheck?.status
            view.t3FavoritesCheckedAt = favoritesCheck?.date
        }
        view.signInPending = challenge != nil
        view.signInStatus = signInStatus
        return view
    }
    public func perform(_ r: ControlRequest) async -> ControlReply {
        do {
            var value:String?,message:String?
            switch r.verb {
            case .status: break
            case .addInstance:
                guard let name=r.fields["name"],!name.isEmpty,name.count<=128,let base=r.fields["base"],let key=r.fields["key"] else {throw GatewayError.invalid}
                if vault.isRehearsal,base != fixture?.absoluteString {throw GatewayError.blocked}
                let api=try RemoteCPA(base:base,credential:key),identity=try await api.identity()
                let item=ManagedInstance(name:name,base:base,serverID:identity)
                try vault.change(r.revision){s in
                    guard !(s.remotes ?? []).contains(where:{$0.base==base || $0.serverID==identity}) else {throw GatewayError.conflict}
                    if s.remotes==nil {s.remotes=[]};if s.remoteKeys==nil {s.remoteKeys=[:]}
                    s.remotes?.append(item);s.remoteKeys?[item.id]=key
                };message="Instance connected."
            case .readInstance,.saveInstance,.removeInstance:
                let img=try vault.read()
                guard let id=r.fields["id"],let item=img.remotes?.first(where:{$0.id==id}),let key=img.remoteKeys?[id] else {throw GatewayError.invalid}
                if r.verb == .removeInstance {try vault.change(r.revision){$0.remotes?.removeAll{$0.id==id};$0.remoteKeys?[id]=nil};message="Connection removed."}
                else {
                    let api=try RemoteCPA(base:item.base,credential:key)
                    if r.verb == .saveInstance {
                        guard let yaml=r.fields["draft"],let etag=r.fields["etag"],img.revision==r.revision else {throw GatewayError.conflict}
                        try await api.save(yaml,etag:etag,instance:item.serverID);message="Configuration saved."
                    }
                    let doc=try await api.read(instance:item.serverID);return .init(try snapshot(),value:doc.text,message:message,etag:doc.etag)
                }
            case .beginSignIn:
                let img=try vault.read()
                guard img.revision==r.revision, let p=GatewayProvider(rawValue:r.fields["provider"] ?? "") else {throw GatewayError.invalid}
                let rawClient = r.fields["clientID"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let client = rawClient.isEmpty ? (OAuthChallenge.defaultClientID(for: p) ?? "") : rawClient
                guard !client.isEmpty else { throw GatewayError.invalid }
                let rawName = r.fields["name"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let replaceID = r.fields["replace"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedReplaceID: String?
                if let replaceID, !replaceID.isEmpty {
                    guard img.accounts.contains(where: { $0.id == replaceID && $0.provider == p }) else { throw GatewayError.invalid }
                    resolvedReplaceID = replaceID
                } else {
                    resolvedReplaceID = nil
                }
                let name = rawName.isEmpty ? (img.accounts.first { $0.id == resolvedReplaceID }?.name ?? p.title) : rawName
                guard name.count <= 256 else { throw GatewayError.invalid }
                let rawRedirect = r.fields["redirect"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let redirect = rawRedirect.isEmpty ? (OAuthChallenge.defaultRedirect(for: p) ?? "") : rawRedirect
                let c=try OAuthChallenge(provider:p,clientID:client,redirect:redirect)
                let models=(r.fields["models"] ?? "").split(separator:",").map{String($0).trimmingCharacters(in:.whitespaces)}.filter{!$0.isEmpty}
                stopSignInListener()
                signInStatus = nil
                try GatewayHandoff(vault).ordinary { challenge=(c,name,models,resolvedReplaceID) }
                var listening = false
                if !vault.isRehearsal {
                    if let listener = try? OAuthCallbackListener(challenge: c, onCallback: { [weak self] callbackURL in
                        Task { await self?.handleAutomaticCallback(callbackURL) }
                    }) {
                        callbackListener = listener
                        listening = true
                    }
                }
                value = c.authorization.absoluteString
                if listening {
                    signInStatus = "Waiting for browser sign-in…"
                    message = "Finish signing in in your browser — Ornetic will connect automatically."
                } else {
                    message = "Complete sign-in in your browser, then paste the redirected address."
                }
            case .finishSignIn:
                guard let callback=r.fields["callback"] else {throw GatewayError.invalid}
                message = try await completeSignIn(callback: callback)
            case .cancelSignIn:
                stopSignInListener()
                challenge = nil
                signInStatus = nil
                message = "Sign-in cancelled."
            case .fetchQuotas:
                try await fetchAllQuotas()
            case .refreshModels:
                if r.fields["onLaunch"] == "true" {
                    await automaticRefresh()
                    break
                }
                let fetched = try await fetchCatalog()
                // Direct T3 actions already apply their own selection in the app.
                if r.fields["clientAction"] != "true" { checkFavorites(fetched) }
                let summary = catalogSummary(fetched, syncCodex: r.fields["syncCodex"] != "false")
                var reply = ControlReply(try snapshot(includeActivity: false), message: summary)
                reply.refreshedModels = try vault.read().availableCatalog(fetched.modelsByProvider)
                return reply
            case .renewAccount:
                guard let id=r.fields["id"],try vault.read().revision==r.revision else {throw GatewayError.conflict}
                do {
                    _ = try await oauth().renew(id)
                } catch {
                    if let current = try? snapshot(includeActivity: false), let notice = current.refreshNotice(for: id) {
                        return ControlReply(current, error: notice)
                    }
                    throw error
                }
                if cachedQuotas[id]?.isAuthError == true {
                    cachedQuotas[id] = nil
                    vault.saveQuotas(Array(cachedQuotas.values))
                }
                message="Account renewed."
            case .setup:
                // A new setup beside an installed incumbent defaults to a different address.
                let port:Int
                if vault.isRehearsal {port=0} else if FileManager.default.fileExists(atPath:EasySource.installedRoot.path) {
                    let other=try EasySource(EasySource.installedRoot).listenerPort();port=other==8318 ? 8319:8318
                } else {port=8317}
                _ = try vault.bootstrap(port:port)
                if !vault.isRehearsal {try GatewayRescue.keep(GatewayPlatform.executableURL(),in:vault)}
            case .start:
                _ = try vault.read(); failures=[]; try want(true)
                do { try spawn() } catch { try want(false); throw error }
            case .stop:
                stopCatalog()
                if vault.exists { try want(false) }; launchTask?.cancel(); explanation=nil
                if let p=process,p.isRunning { p.terminate() }; try? writer?.close(); writer=nil
            case .revealKey:
                let s=try vault.read()
                if r.fields["id"] == "management" { value=s.displayManagementKey }
                else if let id=r.fields["id"], s.clients.contains(where:{$0.id==id && $0.enabled}) { value=s.clientSecrets[id] }
                if value == nil { throw GatewayError.unsupported }
            case .previewImport:
                let source=EasySource(EasySource.installedRoot)
                guard !vault.isRehearsal else { throw GatewayError.blocked }
                // A preview has no persistent side effects and never sends a management request.
                let key = vault.exists ? try vault.workerKey() : Data(UUID().uuidString.utf8)
                let p=try source.preview(key:key)
                return .init(try snapshot(),preview:p,listener:ListenerInspection.inspect(port:p.port,worker:process?.processIdentifier))
            case .importEasy:
                guard !vault.isRehearsal else { throw GatewayError.blocked }
                let overridePort = r.fields["port"].flatMap(Int.init)
                stopCatalog()
                if let p = process, p.isRunning { p.terminate(); process = nil; try? writer?.close(); writer = nil }
                let imported = try EasySource(EasySource.installedRoot).importDirect(into: vault, port: overridePort)
                try GatewayRescue.keep(GatewayPlatform.executableURL(), in: vault)
                let owner = ListenerInspection.inspect(port: imported.port)
                if owner.owner == .easy {
                    message = "Imported \(imported.accounts.count) accounts on port \(imported.port). Quit EasyCLIProxyAPI, then click Start."
                } else {
                    message = "Imported \(imported.accounts.count) accounts on port \(imported.port). Ready to start."
                }
            case .restore:
                guard let j = try? GatewayHandoff(vault).read() else { return ControlReply(try snapshot(),message:"No gateway handoff to restore.") }
                if !vault.isRehearsal {
                    let result=try await GatewayRecovery(vault).run(MacRecovery(vault:vault),explicit:true)
                    guard result == .restored else {throw GatewayError.blocked};try want(false);message="Verified the original listener and its startup settings."
                } else {guard j.phase == .restored else {throw GatewayError.blocked};message="The previous owner is restored."}
            default:
                value = try GatewayEditor.edit(r, vault: vault)
                if r.verb == .configure, let raw = r.fields["autoUpdateT3Favorites"] {
                    favoritesCheck = nil
                    if Bool(raw) == true {
                        Task { await self.automaticRefresh(force: true) }
                    }
                }
            }
            let includeActivity = r.fields["includeActivity"] != "false"
            return ControlReply(try snapshot(includeActivity: includeActivity),value:value,message:message)
        } catch { return .init(error:(error as? GatewayError)?.rawValue ?? "The gateway operation could not be completed.") }
    }
}

enum CatalogSchedule {
    static let interval: Duration = .seconds(6 * 60 * 60)
    static func run(interval: Duration = interval, refresh: () async -> Void) async {
        while !Task.isCancelled {
            await refresh()
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }
}
