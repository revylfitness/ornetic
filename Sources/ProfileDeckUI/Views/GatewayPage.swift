import SwiftUI
import AppKit
import GatewayControl
import GatewayCore

@MainActor struct GatewayPage: View {
    var isDemo: Bool
    @Environment(AppModel.self) private var app
    @State private var state = ControlSnapshot()
    @State private var sheet: GatewaySheet?
    @State private var notice = ""
    @State private var working = false
    @State private var hasEasy = false
    @State private var easyPort: Int?
    @State private var installed = false
    @State private var attemptedReload = false
    @State private var refreshingQuotas = false
    @State private var lastQuotaFetch: Date?
    private var address: String { "http://127.0.0.1:\(state.runningPort ?? state.port)" }
    private var quotasByID: [String: AccountQuota] { Dictionary(uniqueKeysWithValues: state.quotas.map { ($0.id, $0) }) }
    private var quotaEligibleAccounts: [GatewayAccount] { state.accounts.filter { $0.enabled && [.claude, .codex].contains($0.provider) } }
    private var recentSummary: GatewayUsageSummary { GatewayUsageSummary.build(from: state.activity, accounts: state.accounts, window: .week) }
    private let cardColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]
    private var statusColor: Color {
        if state.runningPort != nil { return .green }
        if GatewayRegistration.needsApproval { return .orange }
        return .secondary
    }
    private var policyLabel: String {
        switch state.policy {
        case .roundRobin: "Round robin"
        case .firstAvailable: "First available"
        case .weighted: "Weighted"
        }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    GatewayCard(padding: 14) {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 12) {
                                Image(systemName: "network")
                                    .font(.title2)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 34, height: 34)
                                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Local API").font(.headline)
                                    HStack(spacing: 6) {
                                        Circle()
                                            .fill(statusColor)
                                            .frame(width: 7, height: 7)
                                        Text(state.state)
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if !isDemo {
                                    if GatewayRegistration.needsApproval { Button("Login Items…") { GatewayRegistration.settings() } }
                                    else if !state.configured && hasEasy { Button("Review EasyCLIProxyAPI Import…") { sheet = .migration } }
                                    else if !state.configured { Button("Set Up…") { Task { await setup() } }.disabled(!installed || working) }
                                    else if state.runningPort != nil { Button("Stop") { Task { await act(.stop) } } }
                                    else { Button("Start") { Task { await act(.start) } }.buttonStyle(.borderedProminent).disabled(working) }
                                }
                            }
                            if state.configured {
                                Divider().opacity(0.6)
                                HStack {
                                    Text("Address")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(address)
                                        .font(.callout.monospacedDigit())
                                        .textSelection(.enabled)
                                    Button {
                                        let pb = NSPasteboard.general
                                        pb.clearContents()
                                        pb.setString(address, forType: .string)
                                    } label: {
                                        Image(systemName: "doc.on.doc")
                                            .font(.caption)
                                    }
                                    .buttonStyle(.borderless)
                                    .help("Copy address")
                                    .accessibilityLabel("Copy address")
                                }
                            }
                            if hasEasy && state.configured {
                                Divider().opacity(0.6)
                                Button("Review EasyCLIProxyAPI Import…") { sheet = .migration }
                            }
                            if hasEasy && !state.configured && installed {
                                Divider().opacity(0.6)
                                Button("Set Up on a Separate Port…") { Task { await setup() } }.disabled(working)
                            }
                        }
                    }
                    if isDemo {
                        Text("The Local API is off in Demo.")
                            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 4)
                    } else if !installed {
                        Text("Open the installed Ornetic app to set up its background service.")
                            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 4)
                    } else if state.runningPort != nil {
                        Text("Apps can keep using this address when you quit Ornetic.")
                            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 4)
                    }
                }

                if state.configured, !quotaEligibleAccounts.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("Account Quotas")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                            if let updated = state.quotas.map(\.fetchedAt).max() {
                                Text("· Updated \(updated.formatted(date: .omitted, time: .shortened))")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                            if refreshingQuotas {
                                ProgressView().controlSize(.mini)
                            } else {
                                Button("Refresh") { Task { await refreshQuotas() } }
                                    .controlSize(.mini)
                                    .buttonStyle(.link)
                            }
                        }
                        .padding(.horizontal, 2)

                        LazyVGrid(columns: cardColumns, spacing: 10) {
                            ForEach(quotaEligibleAccounts) { account in
                                GatewayCard(padding: 12) {
                                    VStack(alignment: .leading, spacing: 8) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(account.name)
                                                .font(.callout.weight(.semibold))
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Text(quotaProviderBadge(account))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        if let until = state.cooldowns[account.id], until > Date() {
                                            CooldownBadge(until: until) {
                                                Task { _ = await run(.init(.resetCooldown, revision: state.revision, fields: ["id": account.id])) }
                                            }
                                        }
                                        if let quota = quotasByID[account.id] {
                                            QuotaBarsView(quota: quota)
                                        } else if refreshingQuotas {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Text("Click Refresh to load live quota.")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("Connections")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 2)
                    LazyVGrid(columns: cardColumns, spacing: 10) {
                        cardLink("T3 Code Hub", subtitle: "Usage limits & routing", icon: "chart.bar.xaxis", target: .hub)
                        cardLink("Connect an App…", subtitle: "Claude Code, Codex, others", icon: "plus.app", target: .connect)
                        cardLink("Connected Apps", subtitle: "Model client keys", icon: "app.connected.to.app.below.fill", target: .clients, count: state.clients.filter(\.enabled).count)
                        cardLink("Providers", subtitle: "OAuth & API keys", icon: "person.2", target: .accounts, count: state.accounts.count)
                        cardLink(
                            "Request Activity",
                            subtitle: recentSummary.total.requests > 0
                                ? "\(recentSummary.total.requests) req · \(GatewayUsageSummary.formatTokens(recentSummary.total.totalTokens)) tok (7d)"
                                : "Usage & request log",
                            icon: "clock",
                            target: .activity
                        )
                        cardLink(
                            "Service Settings",
                            subtitle: state.configured ? "Port \(state.port) · \(policyLabel)" : "Port, routing & aliases",
                            icon: "gearshape",
                            target: .settings
                        )
                    }
                }

                if !notice.isEmpty {
                    GatewayCard(padding: 10) {
                        Text(notice)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 24)
        }
        .accessibilityIdentifier("gateway.page")
        .sheet(item:$sheet){ which in
            GatewayPanel(which:which,state:state,base:state.configured ? address:(easyPort.map{"http://127.0.0.1:"+String($0)} ?? ""),demo:isDemo,profiles:app.accounts.compactMap { a in app.identity(a.id).flatMap { ($0.isClaude || $0.isCodex) ? (a.name,$0.dir.path,$0.isCodex) : nil } },send:{r in await run(r)},close:{sheet=nil})
        }
        .task {
            guard !isDemo else{return}
            installed=GatewayRegistration.installed; hasEasy=FileManager.default.fileExists(atPath:EasySource.installedRoot.appendingPathComponent("cpa-core/config.yaml").path)
            if hasEasy { easyPort = await Task.detached { try? EasySource(EasySource.installedRoot).listenerPort(loopbackOnly:true) }.value }
            while !Task.isCancelled {
                if GatewayRegistration.enabled, !working {
                    var reply = await GatewayClientConnection.perform(.init(.status))
                    if reply.snapshot == nil, !attemptedReload {
                        attemptedReload = true
                        if (try? GatewayRegistration.reload()) != nil {
                            try? await Task.sleep(for: .milliseconds(500))
                            reply = await GatewayClientConnection.perform(.init(.status))
                        }
                    }
                    if let s = reply.snapshot {
                        state = s
                        attemptedReload = false
                        let shouldAutoFetch = s.configured
                            && s.accounts.contains { $0.enabled && [.claude, .codex].contains($0.provider) }
                            && !refreshingQuotas
                            && (lastQuotaFetch == nil || Date().timeIntervalSince(lastQuotaFetch!) > 120)
                        if shouldAutoFetch {
                            Task { await refreshQuotas() }
                        }
                    }
                    else if let e = reply.error { state.state = e }
                }
                else if GatewayRegistration.needsApproval { state.state="Allow Ornetic in Login Items" }
                try? await Task.sleep(for:.seconds(3))
            }
        }
    }
    private func cardLink(_ title: String, subtitle: String?, icon: String, target: GatewaySheet, count: Int? = nil) -> some View {
        GatewayActionCard(title: title, subtitle: subtitle, icon: icon, count: count) {
            sheet = target
        }
        .accessibilityIdentifier("gateway." + target.rawValue)
    }
    private func setup() async {
        do { try GatewayRegistration.enable()
            if GatewayRegistration.needsApproval {state.state="Allow Ornetic in Login Items";return}
            await act(.setup)
        } catch {notice=error.localizedDescription}
    }
    private func run(_ r:ControlRequest) async -> ControlReply {
        if r.verb == .previewImport, !isDemo, hasEasy, !GatewayRegistration.enabled {
            do { let (p,listener)=try await Task.detached {
                    let p=try EasySource(EasySource.installedRoot).preview(key:Data(UUID().uuidString.utf8))
                    return (p, ListenerInspection.inspect(port:p.port))
                }.value
                return .init(preview:p,listener:listener) }
            catch {return .init(error:"The Easy configuration could not be verified.")}
        }
        if r.verb == .importEasy, !isDemo, !GatewayRegistration.enabled {
            do {
                try GatewayRegistration.enable()
                if GatewayRegistration.needsApproval {
                    state.state = "Allow Ornetic in Login Items"
                    return .init(error: "Allow Ornetic in Login Items first, then click Import again.")
                }
            } catch { return .init(error: error.localizedDescription) }
        }
        guard !isDemo,GatewayRegistration.enabled else {return .init(error:"Set up the Local API in the installed Ornetic app first.")}
        working=true; defer {working=false}
        var reply=await GatewayClientConnection.perform(r)
        if (reply.snapshot == nil || reply.error == GatewayError.unauthorized.rawValue), !isDemo, GatewayRegistration.installed {
            if (try? GatewayRegistration.reload()) != nil {
                try? await Task.sleep(for: .milliseconds(500))
                reply = await GatewayClientConnection.perform(r)
            }
        }
        if let s=reply.snapshot {state=s};notice=reply.error ?? reply.message ?? "";return reply
    }
    private func act(_ v:ControlVerb) async { _ = await run(.init(v,revision:state.revision)) }
    private func quotaProviderBadge(_ account: GatewayAccount) -> String {
        let plan = quotasByID[account.id]?.plan ?? account.plan
        if let plan, !plan.isEmpty { return "\(account.provider.title) · \(plan.capitalized)" }
        return account.provider.title
    }
    private func refreshQuotas() async {
        guard !isDemo, GatewayRegistration.enabled, !refreshingQuotas else { return }
        refreshingQuotas = true
        lastQuotaFetch = Date()
        defer { refreshingQuotas = false }
        let reply = await GatewayClientConnection.perform(.init(.fetchQuotas))
        if let s = reply.snapshot { state = s }
        else if let err = reply.error { notice = err }
    }
}
private enum GatewaySheet: String, Identifiable { case hub, connect, clients, accounts, activity, settings, migration, instances
    var id:String {rawValue}
    var title:String { switch self {case .hub:"T3 Code Hub"; case .connect:"Connect an App";case .clients:"Connected Apps";case .accounts:"Providers & Accounts";case .activity:"Request Activity";case .settings:"Service Settings";case .instances:"Managed Instances";case .migration:"Import from EasyCLIProxyAPI"} }
}

@MainActor private struct GatewayPanel: View {
    @State var which: GatewaySheet
    let state:ControlSnapshot, base:String, demo:Bool, profiles:[(String,String,Bool)]
    let send:(ControlRequest) async -> ControlReply, close:()->Void
    @State private var note=""
    @State private var name=""
    @State private var secret=""
    @State private var models=""
    @State private var remote=""
    @State private var alias=""
    @State private var target=""
    @State private var port=""
    @State private var effort=""
    @State private var provider:GatewayProvider = .claude
    @State private var kind:GrantKind = .apiKey
    @State private var routes=[GatewayProfileRoute]()
    @State private var rehearsalEvidence=""
    @State private var preview:EasyPreview?
    @State private var listener:ListenerInspection?
    @State private var clientID=""
    @State private var callback=""
    @State private var redirect=""
    @State private var signingIn=true
    @State private var authorizing=false
    @State private var replaceAccountID:String?=nil
    @State private var showAdvancedOAuth=false
    @State private var showManualCallback=false
    @State private var refreshingQuotas=false
    @State private var remoteMode=false
    @State private var profileMode=false
    @State private var adding=false
    @State private var busy=false
    @State private var appChoice="Codex"
    @State private var  removal:String?
    @State private var  filter=""
    private var remoteURL:URL? {
        guard let u=URL(string:remote),u.scheme=="https",u.host != nil,u.user==nil,u.password==nil,u.fragment==nil,u.query==nil else{return nil};return u
    }
    private var displayedBase:String { remoteMode ? (remoteURL?.absoluteString ?? "") : base }
    private var viewingEasy:Bool { !state.configured && !base.isEmpty && !remoteMode }
    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            HStack { Text(which.title).font(.title2.bold());Spacer();Button("Done",action:close).keyboardShortcut(.defaultAction).accessibilityIdentifier("sheet.done") }.padding(20)
            Divider()
            if which == .activity {
                GatewayActivityDashboard(state: state, filter: $filter)
            } else if which == .accounts {
                accountsCards
            } else {
                Form {
                    switch which {
                    case .hub: hub
                    case .connect: connections
                    case .clients: clients
                    case .accounts: EmptyView()
                    case .activity: EmptyView()
                    case .instances: GatewayInstances(snapshot:state,send:send)
                    case .settings: settings
                    case .migration: migration
                    }
                    if !note.isEmpty { Section { Text(note).foregroundStyle(.secondary).textSelection(.enabled) } }
                }.formStyle(.grouped)
            }
        }.frame(width:580,height:580)
        .onChange(of:which){_,next in note="";name=next == .clients && appChoice != "Other app" ? appChoice:"";secret="";callback="";adding=false;authorizing=false;replaceAccountID=nil;showAdvancedOAuth=false;showManualCallback=false }
        .onChange(of:state.signInPending){wasPending,isPending in
            if authorizing && wasPending && !isPending {
                authorizing = false
                adding = false
                replaceAccountID = nil
                callback = ""
                name = ""
                note = state.signInStatus ?? "Account connected."
            }
        }
        .task(id: authorizing) {
            guard authorizing, !demo else { return }
            while !Task.isCancelled && authorizing {
                try? await Task.sleep(for: .seconds(1))
                guard authorizing else { break }
                let reply = await send(.init(.status))
                if let snap = reply.snapshot, !snap.signInPending {
                    authorizing = false
                    adding = false
                    replaceAccountID = nil
                    callback = ""
                    name = ""
                    note = snap.signInStatus ?? "Account connected."
                    break
                }
            }
        }
        .task {guard !demo else{return}; let choices=profiles;routes=await Task.detached{choices.map{GatewayProfileRoute.read(name:$0.0,directory:URL(fileURLWithPath:$0.1),codex:$0.2)}}.value}
        .onAppear {port=String(state.port)}
        .confirmationDialog(which == .clients ? "Revoke this key?" : "Remove this account?",isPresented:Binding(get:{removal != nil},set:{if !$0 {removal=nil}}),presenting:removal) { id in
            Button(which == .clients ? "Revoke Key" : "Remove Account",role:.destructive){ invoke(which == .clients ? .revokeKey : .removeAccount,["id":id]); removal=nil }
            Button("Cancel",role:.cancel){removal=nil}
        } message:{ id in Text(which == .clients ? "Affected apps: " + (state.clients.first{$0.id==id}?.consumers.joined(separator:", ") ?? "Unknown") : "Clients using this account may need another provider.") }
    }
    @ViewBuilder var hub:some View {
        Picker("Connection",selection:$profileMode){Text("Usage hub").tag(false);Text("Model requests").tag(true)}.pickerStyle(.segmented)
        Section {
            Picker("T3 environment",selection:$remoteMode){ Text("This Mac").tag(false);Text("Private HTTPS").tag(true) }
            if remoteMode {TextField("Private HTTPS base URL",text:$remote,prompt:Text("https://models.example.com/team"))}
        }
        if !profileMode {
            Section {
                copyRow("Hub URL",displayedBase)
                HStack { Text("Management key");Spacer();Text(state.canRevealManagement ? "••••••••" : state.configured ? "Retained · cannot display" : viewingEasy ? "Managed by EasyCLIProxyAPI" : "Not configured").foregroundStyle(.secondary)
                    if state.canRevealManagement { Button("Copy"){invoke(.revealKey,["id":"management"],copy:true)} } }
                copyRow("Label (optional)","Ornetic")
            } header:{ Text("Settings → Providers → Usage providers → Add hub") } footer:{ Text("In T3, select the environment that runs the provider. Refresh Usage → Limits there to verify the saved hub.") }
            if viewingEasy {Text("This is Easy’s configured address. Keep your existing T3 hub and key while you review the import.")}
            else if !state.configured {Text("Set up Local API to get Ornetic connection details.")}
            else if remoteMode && displayedBase.isEmpty {Text("Enter the private HTTPS address that the T3 server can reach.")}
            else if state.runningPort == nil {Text("Ornetic is stopped. Start it before testing a new hub.")}
            else {Text("Setup details ready. Saving the hub in T3 connects Usage → Limits.")}
            if state.configured && !state.canRevealManagement {Button("Create a Key for Another Environment…"){invoke(.addManagementKey,[:],copy:true)}}
            if remoteMode { Text("Use a distinct private hostname for each hub. T3 cannot distinguish model traffic for two hubs on different paths of the same origin.") }
        } else {
            Picker("Provider",selection:$appChoice) {Text("Codex").tag("Codex");Text("Claude Code").tag("Claude Code")}
            Section {
                if remoteMode {Text("These profiles are on this Mac. Check the selected CLI profile on the remote T3 server.").foregroundStyle(.secondary)}
                copyRow("Model endpoint",displayedBase.isEmpty ? "" : displayedBase.trimmingCharacters(in:CharacterSet(charactersIn:"/")) + (appChoice=="Codex" ? "/v1" : ""))
                ForEach(routes.filter{$0.codex == (appChoice=="Codex")}){ p in
                    VStack(alignment:.leading,spacing:4) {
                        Text(p.name).font(.headline);copyRow(p.codex ? "Codex home":"Claude config directory",p.directory)
                        if let endpoint=p.endpoint {copyRow("Saved endpoint",endpoint)
                            if !remoteMode,endpoint.trimmingCharacters(in:CharacterSet(charactersIn:"/")) != displayedBase+(p.codex ? "/v1":"") {Text("This profile currently points to a different address.").foregroundStyle(.secondary)}
                        }
                        if let provider=p.provider {LabeledContent("Provider",value:provider)}
                        if let model=p.model {copyRow("Model",model)}
                        if let effort=p.effort {LabeledContent("Reasoning",value:effort)}
                        if let format=p.format {LabeledContent("Protocol",value:format)}
                        LabeledContent("Model client key",value:p.modelKeySource ?? "Check the CLI environment")
                        if let detail=p.detail {Text(detail).foregroundStyle(.secondary)}
                    }.padding(.vertical,3)
                }
                if appChoice=="Claude Code",let model=state.aliases["opus"]?.model {copyRow("opus",model)}
                Text(appChoice=="Codex" ? "Choose the CODEX_HOME directory and its Responses model and reasoning effort in T3." : "Choose the CLAUDE_CONFIG_DIR for the Claude profile in T3.")
                Button("View model client keys…"){which = .clients}
            } header:{ Text("Use existing CLI") } footer:{ Text("Model requests use a client key. The management key only connects the usage hub.") }
        }
    }
    var connections:some View {
        Section("Choose an app") {
            Button("T3 Code"){which = .hub}.accessibilityIdentifier("gateway.choose.t3")
            ForEach(["Claude Code","Codex","Other app"],id:\.self){ app in Button(app){name=app;appChoice=app;which = .clients} }
        }
    }
    var clients:some View {
        Group {
            Section("Model client keys") {
                if state.clients.isEmpty {Text("No model client keys yet.").foregroundStyle(.secondary)}
                ForEach(state.clients){ c in
                    HStack { VStack(alignment:.leading){Text(c.name);Text(c.enabled ? (c.consumers.isEmpty ? "Existing consumers unknown" : c.consumers.joined(separator:", ")) : "Revoked").font(.caption).foregroundStyle(.secondary)};Spacer()
                        if c.enabled {Button("Copy"){invoke(.revealKey,["id":c.id],copy:true)};Button("Revoke…"){removal=c.id}} }
                }
            }
            Section("Issue a key") { TextField("App name",text:$name);Button("Create and Copy Key"){invoke(.issueKey,["name":name],copy:true)}.disabled(!state.configured || name.isEmpty || busy) }
        }
    }
    private var panelQuotasByID: [String: AccountQuota] {
        Dictionary(uniqueKeysWithValues: state.quotas.map { ($0.id, $0) })
    }
    var accountsCards: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Accounts")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if state.configured && state.accounts.contains(where: { $0.enabled && [.claude, .codex].contains($0.provider) }) {
                        if refreshingQuotas {
                            ProgressView().controlSize(.mini)
                        } else {
                            Button("Refresh Quotas") { refreshPanelQuotas() }
                                .controlSize(.mini)
                                .buttonStyle(.link)
                        }
                    }
                    Button(adding ? "Cancel Add" : "Add Provider…") {
                        adding.toggle()
                        if adding { replaceAccountID = nil; signingIn = [.claude, .codex].contains(provider) }
                    }
                    .controlSize(.small)
                }

                if adding {
                    GatewayCard(padding: 14) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(replaceAccountID != nil ? "Re-authenticate \(provider.title)" : "Add Provider")
                                .font(.callout.weight(.semibold))
                            if replaceAccountID == nil {
                                HStack {
                                    Picker("Provider", selection: $provider) {
                                        ForEach(GatewayProvider.allCases, id: \.self) { Text($0.title).tag($0) }
                                    }
                                    .frame(maxWidth: 200)
                                    TextField("Label (optional for OAuth)", text: $name)
                                        .textFieldStyle(.roundedBorder)
                                }
                                if [.claude, .codex].contains(provider) {
                                    Picker("Connection", selection: $signingIn) {
                                        Text("Browser sign-in").tag(true)
                                        Text("API key").tag(false)
                                    }
                                    .pickerStyle(.segmented)
                                }
                            }
                            if signingIn && [.claude, .codex].contains(provider) {
                                if authorizing {
                                    HStack(spacing: 8) {
                                        ProgressView().controlSize(.small)
                                        Text(state.signInStatus ?? "Waiting for browser sign-in…")
                                            .font(.callout)
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        Button("Cancel") { cancelSignIn() }
                                            .controlSize(.small)
                                    }
                                    DisclosureGroup("Paste callback URL manually", isExpanded: $showManualCallback) {
                                        VStack(alignment: .leading, spacing: 8) {
                                            SecureField("Redirected address from the browser", text: $callback)
                                                .textFieldStyle(.roundedBorder)
                                            Button("Finish Sign-In") {
                                                invoke(.finishSignIn, ["callback": callback])
                                                callback = ""
                                                authorizing = false
                                                adding = false
                                                replaceAccountID = nil
                                            }
                                            .disabled(callback.isEmpty || busy)
                                        }
                                        .padding(.top, 4)
                                    }
                                    .font(.caption)
                                } else {
                                    HStack {
                                        Button("Sign in with \(provider.title)…") { beginSignIn(replace: replaceAccountID) }
                                            .buttonStyle(.borderedProminent)
                                            .disabled(!state.configured || busy)
                                        Spacer()
                                    }
                                    Text("Opens \(provider == .claude ? "claude.ai" : "auth.openai.com") in your browser and captures the localhost callback automatically.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    DisclosureGroup("Advanced OAuth settings", isExpanded: $showAdvancedOAuth) {
                                        VStack(alignment: .leading, spacing: 8) {
                                            TextField("OAuth client ID (default built-in)", text: $clientID)
                                                .textFieldStyle(.roundedBorder)
                                            TextField("Redirect URL", text: $redirect, prompt: Text(provider == .codex ? "http://localhost:1455/auth/callback" : "http://localhost:54545/callback"))
                                                .textFieldStyle(.roundedBorder)
                                            TextField("Model IDs, separated by commas (optional)", text: $models)
                                                .textFieldStyle(.roundedBorder)
                                        }
                                        .padding(.top, 4)
                                    }
                                    .font(.caption)
                                }
                            } else {
                                SecureField("Provider credential", text: $secret)
                                    .textFieldStyle(.roundedBorder)
                                TextField("Model IDs, separated by commas (optional)", text: $models)
                                    .textFieldStyle(.roundedBorder)
                                Button("Add Account") {
                                    invoke(.addAccount, ["name": name, "provider": provider.rawValue, "kind": kind.rawValue, "token": secret, "models": models])
                                    secret = ""
                                    adding = false
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(name.isEmpty || secret.isEmpty || !state.configured || busy)
                            }
                        }
                    }
                }

                if state.accounts.isEmpty {
                    GatewayCard {
                        Text("No providers added.").foregroundStyle(.secondary)
                    }
                } else {
                    VStack(spacing: 10) {
                        ForEach(state.accounts) { a in
                            GatewayCard(padding: 12) {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 8) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(a.name)
                                                .font(.callout.weight(.semibold))
                                            HStack(spacing: 6) {
                                                Text(a.provider.title)
                                                if let plan = panelQuotasByID[a.id]?.plan ?? a.plan, !plan.isEmpty {
                                                    Text("· \(plan.capitalized)")
                                                }
                                            }
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if state.needsSignIn.contains(a.id) {
                                            Text("Sign-in required")
                                                .font(.caption)
                                                .foregroundStyle(.orange)
                                        }
                                        if [.claude, .codex].contains(a.provider) {
                                            Button(state.needsSignIn.contains(a.id) ? "Sign In…" : "Re-sign In…") {
                                                provider = a.provider
                                                name = a.name
                                                replaceAccountID = a.id
                                                signingIn = true
                                                adding = true
                                                beginSignIn(replace: a.id)
                                            }
                                            .controlSize(.small)
                                            .disabled(!state.configured || busy)
                                        }
                                        if state.renewable.contains(a.id) {
                                            Button("Renew") { invoke(.renewAccount, ["id": a.id]) }
                                                .controlSize(.small)
                                                .disabled(busy)
                                        }
                                        Toggle("Enabled", isOn: Binding(get: { a.enabled }, set: { invoke(.enableAccount, ["id": a.id, "enabled": String($0)]) }))
                                            .toggleStyle(.switch)
                                            .controlSize(.small)
                                            .labelsHidden()
                                            .accessibilityLabel("Enable " + a.name)
                                        Button(role: .destructive) { removal = a.id } label: {
                                            Image(systemName: "minus.circle")
                                        }
                                        .buttonStyle(.borderless)
                                        .accessibilityLabel("Remove " + a.name)
                                    }
                                    if let until = state.cooldowns[a.id], until > Date() {
                                        CooldownBadge(until: until) {
                                            invoke(.resetCooldown, ["id": a.id])
                                        }
                                    }
                                    if a.enabled, let quota = panelQuotasByID[a.id] {
                                        QuotaBarsView(quota: quota)
                                    }
                                }
                            }
                        }
                    }
                }

                if !note.isEmpty {
                    GatewayCard(padding: 10) {
                        Text(note)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(20)
        }
    }
    var settings:some View {
        Group {
            Section("Service") {
                Toggle("Start Local API at login",isOn:Binding(get:{state.atLogin},set:{invoke(.configure,["atLogin":String($0)])}))
                Toggle("Collect request activity",isOn:Binding(get:{state.usage},set:{invoke(.configure,["usage":String($0)])}))
                Toggle("Pause rate-limited accounts",isOn:Binding(get:{!(state.disableCooling ?? false)},set:{invoke(.configure,["disableCooling":String(!$0)])}))
                HStack{TextField("Loopback port",text:$port);Button("Save"){invoke(.configure,["port":port])}}
                if state.runningPort != nil && state.runningPort != state.port {Text("Stop and start the service to apply the saved port.")}
                Picker("Account routing",selection:Binding(get:{state.policy},set:{invoke(.configure,["policy":$0.rawValue])})) {
                    Text("Round robin").tag(RoutingPolicy.roundRobin);Text("First available").tag(RoutingPolicy.firstAvailable);Text("Weighted").tag(RoutingPolicy.weighted)
                }
            }.disabled(!state.configured)
            Section {Button("Manage Other Instances…"){which = .instances}}
            Section("Model aliases"){
                ForEach(state.aliases.keys.sorted(),id:\.self){ k in HStack{ Text(k);Spacer();Text(state.aliases[k]?.model ?? ""); Button("Remove"){invoke(.removeAlias,["name":k])} }}
                TextField("Alias",text:$alias);TextField("Provider model",text:$target);TextField("Reasoning effort (optional)",text:$effort)
                Button("Save Alias"){var f=["name":alias,"model":target];if !effort.isEmpty {f["effort"]=effort};invoke(.setAlias,f)}.disabled(!state.configured || alias.isEmpty || target.isEmpty)
            }
        }
    }
    @ViewBuilder var migration:some View {
        Section("Existing gateway") {
            Text("Keep the address, client keys and T3 hub your apps already use.")
            Button(preview == nil ? "Inspect This Mac":"Inspect Again") {
                guard !busy else{return};busy=true
                Task {let reply=await send(.init(.previewImport));rehearsalEvidence="";preview=reply.preview;listener=reply.listener;note=reply.error ?? "";busy=false}
            }.disabled(demo || busy)
        }
        if let p=preview {
            Section("What would move") {
                LabeledContent("Address",value:"http://127.0.0.1:"+String(p.port))
                if let listener {LabeledContent("Current owner",value:listener.title)}
                ForEach(p.counts.keys.sorted(),id:\.self){k in LabeledContent(k.capitalized+" accounts",value:String(p.counts[k] ?? 0))}
                LabeledContent("Model client keys",value:String(p.clientKeyCount))
                LabeledContent("Pause rate-limited accounts",value:p.disableCooling == true ? "Off" : "On")
                LabeledContent("Management key",value:p.verifierOnly ? "Retained · cannot display":"Configured")
                if p.hasHistory {LabeledContent("Usage history",value:"Present")}
            }
            Section("Import") {
                if !p.blockers.isEmpty {
                    ForEach(p.blockers, id: \.self) { reason in Label(reason, systemImage: "exclamationmark.triangle") }
                    if let fields = p.settingsToReview, !fields.isEmpty {
                        DisclosureGroup("Review \(fields.count) settings") {
                            ForEach(fields, id: \.self) { field in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(field).font(.callout.monospaced()).textSelection(.enabled)
                                    if let why = EasyPreview.explanation(for: field) { Text(why).font(.caption).foregroundStyle(.secondary) }
                                }
                            }
                        }
                    }
                } else {
                    Button(busy ? "Importing…" : "Import into Ornetic") {
                        invoke(.importEasy, [:])
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(demo || busy)
                    Text("Copies your accounts, client keys, management key, and routing settings without modifying EasyCLIProxyAPI. Quit EasyCLIProxyAPI before starting Ornetic on port \(p.port) so both apps don't refresh the same OAuth tokens.")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Spare-port check") {
                Button(busy ? "Checking…" : "Test on a Spare Port") { rehearse(p) }.disabled(demo || busy)
                Text(rehearsalEvidence.isEmpty ? "Optional: verify the bundled service with temporary accounts while Easy stays running." : rehearsalEvidence).foregroundStyle(.secondary)
            }
        }
    }
    private func rehearse(_ p:EasyPreview) {
        guard !busy else{return};busy=true
        let url=Bundle.main.bundleURL.appendingPathComponent("Contents/Library/Helpers/OrneticGatewayRehearsal")
        let counts=[p.counts["claude"] ?? 0,p.counts["codex"] ?? 0]
        Task {
            let good=await Task.detached {
                guard let host=try? GatewayPlatform.signingInfo(),let signer=try? GatewayPlatform.signingInfo(url),signer.id==host.id+".gateway.rehearsal",signer.team==host.team else {return false}
                let proc=Process();proc.executableURL=url;proc.arguments=counts.map(String.init);proc.standardInput=FileHandle.nullDevice;proc.standardOutput=FileHandle.nullDevice;proc.standardError=FileHandle.nullDevice
                do {try proc.run();proc.waitUntilExit();return proc.terminationStatus==0} catch {return false}
            }.value
            rehearsalEvidence=good ? "Passed with fictional accounts. The live gateway has not been switched." : "Could not verify the spare-port service. Run this check from the signed Ornetic app."
            busy=false
        }
    }
    private func beginSignIn(replace: String? = nil) {
        guard !busy else{return};busy=true
        Task {
            var f = ["provider": provider.rawValue, "name": name, "models": models]
            if !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { f["clientID"] = clientID }
            if !redirect.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { f["redirect"] = redirect }
            if let replace, !replace.isEmpty { f["replace"] = replace }
            let r=await send(.init(.beginSignIn,revision:state.revision,fields:f))
            if let v=r.value,let u=URL(string:v),u.scheme=="https",["claude.ai","auth.openai.com"].contains(u.host),NSWorkspace.shared.open(u) {
                authorizing=true;note=r.message ?? ""
            } else {note=r.error ?? "The sign-in page could not be opened."}
            busy=false
        }
    }
    private func cancelSignIn() {
        authorizing = false
        replaceAccountID = nil
        callback = ""
        invoke(.cancelSignIn, [:])
    }
    private func refreshPanelQuotas() {
        guard !refreshingQuotas else { return }
        refreshingQuotas = true
        Task {
            let r = await send(.init(.fetchQuotas))
            if let err = r.error { note = err }
            refreshingQuotas = false
        }
    }
    func copyRow(_ label:String,_ value:String)->some View { HStack{Text(label);Spacer();Text(value.isEmpty ? "Not available" : value).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(2);if !value.isEmpty{ Button {copyText(value)} label:{Image(systemName:"doc.on.doc")}.buttonStyle(.borderless).accessibilityLabel("Copy "+label) }} }
    func copyText(_ v:String){let p=NSPasteboard.general;p.clearContents();p.setString(v,forType:.string)}
    func invoke(_ verb:ControlVerb,_ fields:[String:String],copy:Bool=false){
        guard !busy else{return};busy=true
        Task {let r=await send(.init(verb,revision:state.revision,fields:fields));if copy,let v=r.value {copyText(v);note="Copied."}else{note=r.error ?? r.message ?? "Saved."};busy=false}
    }
}
