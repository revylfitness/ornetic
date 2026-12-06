import Foundation
import GatewayCore
public enum GatewayCLI {
    private struct Status: Encodable {
        let state:String, session:String
        let configured:Bool, atLogin:Bool
        let port:Int, runningPort:Int?, generation:String?, instance:String?
        let accounts:Int, modelKeys:Int
    }
    public static func run(_ args:[String]) async -> Int32 {
        if args == ["status","--json"] {
            let r=await GatewayClientConnection.perform(.init(.status))
            guard let s=r.snapshot else {
                print(r.error==GatewayError.locked.rawValue ? #"{"state":"locked"}"# : #"{"state":"unavailable"}"#);return 1
            }
            let value=Status(state:s.state,session:GatewayPlatform.sessionEpoch,configured:s.configured,atLogin:s.atLogin,
                port:s.port,runningPort:s.runningPort,generation:s.generation,instance:s.instance,accounts:s.accounts.count,modelKeys:s.clients.count)
            guard let data=try? JSONEncoder().encode(value) else {return 1}
            print(String(decoding:data,as:UTF8.self));return 0
        }
        if args == ["inspect-history"] || args == ["inspect-history","--by-key"] {
            do {
                let read = try EasySource(EasySource.installedRoot).inspectHistory()
                guard let s = read.summary else { print("No recognized Easy usage history."); return 1 }
                print("Easy history: \(s.events) events; \(s.succeeded) successful, \(s.failed) failed, \(s.canceled) canceled.")
                print("Tokens: \(s.total) total; \(s.input) input, \(s.output) output, \(s.reasoning) reasoning, \(s.cacheRead) cache reads, \(s.cacheWrite) cache writes.")
                print("Inbox: \(s.pendingInbox) pending; \(s.failedInbox) unresolved or discarded. Read-only snapshot; no queue was drained.")
                if let report = read.report {
                    let priced = report.groups.reduce(Int64(0)) { $0 + $1.priced }
                    let known = report.groups.filter { read.labels[$0.id] != nil }.count
                    print("Key groups: \(known) configured, \(report.groups.filter(\.hasKey).count-known) historical, \(report.groups.filter { !$0.hasKey }.count) without a recorded key.")
                    print("Easy catalog and saved-price estimate: " + String(format:"$%.6f",report.groups.reduce(0){$0+$1.estimatedUSD}) +
                          " across \(priced) of \(s.events) events; \(s.events-priced) outside the estimate.")
                    if args.last == "--by-key" {
                        for (i,row) in report.groups.sorted(by:{ $0.events != $1.events ? $0.events > $1.events : $0.tokens > $1.tokens }).enumerated() {
                            let label = read.labels[row.id] ?? ((row.hasKey ? "Historical key" : "Unkeyed group") + " (row \(i+1))")
                            print("  \(label): \(row.events) events, \(row.tokens) tokens, \(row.priced) priced.")
                        }
                    }
                } else { print("Per-key and saved-price reporting are unavailable for this schema.") }
                return 0
            } catch { print("Could not verify the Easy history schema or read a consistent snapshot."); return 1 }
        }
        if args == ["inspect"] {
            do {
                let preview=try EasySource(EasySource.installedRoot).preview(key:Data(UUID().uuidString.utf8))
                print("EasyCLIProxyAPI: \(preview.accountCount) accounts, \(preview.clientKeyCount) model keys, port \(preview.port).")
                print("Management key: \(preview.verifierOnly ? "retained verifier; cannot display" : "configured").")
                let listener=ListenerInspection.inspect(port:preview.port)
                print("Listener: "+listener.title+"; established connections: "+(listener.connections.map(String.init) ?? "unknown"))
                for reason in preview.blockers+(preview.handoffRequirements ?? [])+listener.reasons { print(reason) }
                for field in preview.settingsToReview ?? [] { print("  " + field + (EasyPreview.explanation(for:field).map { ": " + $0 } ?? "")) }
                return 0
            } catch {print("Could not inspect the installed EasyCLIProxyAPI configuration.");return 1}
        }
        guard args.count == 1, let v=ControlVerb(rawValue:args[0]), [.status,.start,.stop,.restore].contains(v) else { print("Usage: pdctl gateway status | inspect | inspect-history | start | stop | restore");return 2 }
        let r=await GatewayClientConnection.perform(.init(v))
        if let error=r.error {print(error);return 1}
        if let s=r.snapshot {print("Local API: \(s.state)");if let port=s.runningPort{print("Listening on http://127.0.0.1:\(port)")}}
        if let m=r.message {print(m)};return 0
    }
}
