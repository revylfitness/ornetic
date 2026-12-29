import Foundation
import GatewayCore
public enum GatewayCLI {
    private struct Status: Encodable {
        let state:String, session:String
        let configured:Bool, atLogin:Bool
        let port:Int, runningPort:Int?, generation:String?, instance:String?
        let policy:String, sessionAffinity:Bool, modelLevelCooling:Bool
        let accounts:Int, modelKeys:Int
        let autoUpdateT3Favorites: Bool, t3FavoritesStatus: String?, t3FavoritesCheckedAt: String?
        let catalogCounts: [String: Int], catalogUpdatedAt: String?
    }
    public static func run(_ args:[String]) async -> Int32 {
        if args == ["status","--json"] {
            let r=await GatewayClientConnection.perform(.init(.status))
            guard let s=r.snapshot else {
                print(r.error==GatewayError.locked.rawValue ? #"{"state":"locked"}"# : #"{"state":"unavailable"}"#);return 1
            }
            let value=Status(state:s.state,session:GatewayPlatform.sessionEpoch,configured:s.configured,atLogin:s.atLogin,
                port:s.port,runningPort:s.runningPort,generation:s.generation,instance:s.instance,
                policy:s.policy.rawValue,sessionAffinity:s.sessionAffinity,modelLevelCooling:s.modelLevelCooling,
                accounts:s.accounts.count,modelKeys:s.clients.count,
                autoUpdateT3Favorites:s.autoUpdateT3Favorites,t3FavoritesStatus:s.t3FavoritesStatus,
                t3FavoritesCheckedAt:s.t3FavoritesCheckedAt?.ISO8601Format(),
                catalogCounts:s.catalogCounts,catalogUpdatedAt:s.catalogUpdatedAt?.ISO8601Format())
            guard let data=try? JSONEncoder().encode(value) else {return 1}
            print(String(decoding:data,as:UTF8.self));return 0
        }
        if args == ["inspect"] {
            do {
                let preview=try EasySource(EasySource.installedRoot).preview(key:Data(UUID().uuidString.utf8))
                print("EasyCLIProxyAPI: \(preview.accountCount) accounts, \(preview.clientKeyCount) model keys, port \(preview.port).")
                print("Management key: \(preview.verifierOnly ? "retained verifier; cannot display" : "configured").")
                let listener=ListenerInspection.inspect(port:preview.port)
                print("Listener: "+listener.title+"; established connections: "+(listener.connections.map(String.init) ?? "unknown"))
                for reason in preview.blockers { print(reason) }
                for field in preview.settingsToReview ?? [] { print("  " + field + (EasyPreview.explanation(for:field).map { ": " + $0 } ?? "")) }
                return 0
            } catch {print("Could not inspect the installed EasyCLIProxyAPI configuration.");return 1}
        }
        if args.first == "import" && (args.count == 1 || (args.count == 3 && args[1] == "--port" && Int(args[2]) != nil)) {
            var fields: [String: String] = [:]
            if args.count == 3 { fields["port"] = args[2] }
            let r = await GatewayClientConnection.perform(.init(.importEasy, fields: fields))
            if let error = r.error { print(error); return 1 }
            if let m = r.message { print(m) }
            return 0
        }
        if args == ["quotas"] {
            let r = await GatewayClientConnection.perform(.init(.fetchQuotas))
            if let error = r.error { print(error); return 1 }
            guard let s = r.snapshot else { print("No gateway state available."); return 1 }
            let byID = Dictionary(uniqueKeysWithValues: s.quotas.map { ($0.id, $0) })
            let rel = RelativeDateTimeFormatter()
            rel.unitsStyle = .abbreviated
            for a in s.accounts where a.enabled {
                print("\(a.name) (\(a.provider.title))")
                if let until = s.cooldowns[a.id], until > Date() {
                    print("  cooldown: until \(rel.localizedString(for: until, relativeTo: Date()))")
                }
                if let perModel = s.modelCooldowns[a.id] {
                    for model in perModel.keys.sorted() {
                        if let until = perModel[model], until > Date() {
                            print("  cooldown (\(model)): until \(rel.localizedString(for: until, relativeTo: Date()))")
                        }
                    }
                }
                if let notice = s.refreshNotice(for: a.id) {
                    print("  " + notice)
                } else if let q = byID[a.id] {
                    if let err = q.error, q.isAuthError || q.windows.isEmpty {
                        print("  error: \(err)")
                    } else {
                        for w in q.windows {
                            let pct = Int(w.usedPercent.rounded())
                            let reset = w.resetsAt.map { " · resets \(rel.localizedString(for: $0, relativeTo: Date()))" } ?? ""
                            print("  \(w.label): \(pct)%\(reset)")
                        }
                    }
                } else {
                    print("  (no quota data)")
                }
            }
            let accountIDs = Set(s.accounts.map(\.id))
            for q in s.quotas where !accountIDs.contains(q.id) {
                print("\(q.accountName ?? q.provider.title) (\(q.provider.title))")
                if let err = q.error, q.windows.isEmpty {
                    print("  error: \(err)")
                } else {
                    for w in q.windows {
                        let pct = Int(w.usedPercent.rounded())
                        let reset = w.resetsAt.map { " · resets \(rel.localizedString(for: $0, relativeTo: Date()))" } ?? ""
                        print("  \(w.label): \(pct)%\(reset)")
                    }
                }
            }
            return 0
        }
        if args == ["models"] {
            let r = await GatewayClientConnection.perform(.init(.refreshModels, fields: ["syncCodex": "true"]))
            if let error = r.error { print(error); return 1 }
            if let m = r.message { print(m) }
            return 0
        }
        guard args.count == 1, let v=ControlVerb(rawValue:args[0]), [.status,.start,.stop,.restore].contains(v) else { print("Usage: pdctl gateway status | quotas | models | inspect | import [--port N] | start | stop | restore");return 2 }
        let r=await GatewayClientConnection.perform(.init(v))
        if let error=r.error {print(error);return 1}
        if let s=r.snapshot {print("Local API: \(s.state)");if let port=s.runningPort{print("Listening on http://127.0.0.1:\(port)")}}
        if let m=r.message {print(m)};return 0
    }
}
