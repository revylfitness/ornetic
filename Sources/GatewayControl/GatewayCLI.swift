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
        guard args.count == 1, let v=ControlVerb(rawValue:args[0]), [.status,.start,.stop,.restore].contains(v) else { print("Usage: pdctl gateway status | inspect | import [--port N] | start | stop | restore");return 2 }
        let r=await GatewayClientConnection.perform(.init(v))
        if let error=r.error {print(error);return 1}
        if let s=r.snapshot {print("Local API: \(s.state)");if let port=s.runningPort{print("Listening on http://127.0.0.1:\(port)")}}
        if let m=r.message {print(m)};return 0
    }
}
