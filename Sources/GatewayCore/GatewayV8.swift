import Foundation
import CryptoKit
import ProfileKit
import Yams

public struct V8Document:Sendable {
    public let yaml:String, value:JSONValue, etag:String
    public init(_ image:GatewayImage) throws {
        if let raw=image.configurationYAML {yaml=raw;value=try Self.parse(raw)}
        else {
            let routing:String=switch image.policy {case .roundRobin:"round-robin";case .firstAvailable:"fill-first";case .weighted:"weighted-round-robin"}
            var server = image.http.fields
            server["server-id"] = .string(image.instance); server["host"] = "127.0.0.1"; server["port"] = .int(Int64(image.port))
            var fields: [String:JSONValue]=["config-version":8,"server":.object(server),"management":["disable-control-panel":.bool(!image.servesPanel)],
                   "multimedia":["video-result-auth-cache-ttl":.string(image.videoCacheTTL ?? "3h")],
                   "routing":["strategy":.string(routing),"cooldown":["disable-cooling":.bool(image.disableCooling ?? false)],
                              "retry":["request-retry":.int(Int64(image.retryRounds ?? 0)),
                                       "max-retry-credentials":.int(Int64(image.retryAccountLimit ?? 0)),
                                       "max-retry-interval":.int(Int64(image.retryMaxInterval ?? 0))]],
                   "observability":["usage":["usage-statistics-enabled":.bool(image.usage),"redis-usage-queue-retention-seconds":.int(Int64(image.usageQueueRetention ?? 60))]]]
            if let on = image.responsesSocketCompression { fields["upstream"]=["codex":["websocket-compression":.bool(on)]] }
            value = .object(fields)
            yaml=value.prettyString+"\n" // JSON is valid YAML; subsequent YAML PUT preserves the submitted bytes.
        }
        etag="\""+SHA256.hash(data:Data(yaml.utf8)).map{String(format:"%02x",$0)}.joined()+"\""
    }
    public static func parse(_ text:String)throws->JSONValue {
        guard text.utf8.count<=2<<20,let value=try Yams.load(yaml:text) as? [String:Any],
              JSONSerialization.isValidJSONObject(value) else {throw GatewayError.invalid}
        return try JSONValue.parse(JSONSerialization.data(withJSONObject:value))
    }
    public static func apply(_ value:JSONValue,yaml:String?,to s:inout GatewayImage)throws {
        guard let root=value.objectValue,Set(root.keys).isSubset(of:["config-version","server","management","routing","observability","multimedia","upstream"]),root["config-version"]==8,
              let server=root["server"]?.objectValue,Set(server.keys).isSubset(of:["host","port","server-id","max-request-body-bytes","response-compression"]),server["host"]=="127.0.0.1",
              server["server-id"]?.stringValue==s.instance,case .int(let p)=server["port"],(1024...65535).contains(p),
              let route=root["routing"]?.objectValue,Set(route.keys).isSubset(of:["strategy","cooldown","retry"]),let strategy=route["strategy"]?.stringValue,
              let obs=root["observability"]?.objectValue,Set(obs.keys)==["usage"],let usage=obs["usage"]?.objectValue,Set(usage.keys).isSubset(of:["usage-statistics-enabled","redis-usage-queue-retention-seconds"]),
              let collects=usage["usage-statistics-enabled"]?.boolValue else {throw GatewayError.unsupported}
        switch strategy {case "round-robin":s.policy = .roundRobin;case "fill-first":s.policy = .firstAvailable;case "weighted-round-robin":s.policy = .weighted;default:throw GatewayError.unsupported}
        if let upstream = root["upstream"] {
            guard let on=upstream["codex"]?["websocket-compression"]?.boolValue, upstream == ["codex":["websocket-compression":.bool(on)]] else {throw GatewayError.unsupported}
            s.responsesSocketCompression=on
        } else {s.responsesSocketCompression = s.importRevision == nil ? nil : true}
        if let block=route["cooldown"] {
            guard let fields=block.objectValue,Set(fields.keys)==["disable-cooling"],let flag=fields["disable-cooling"]?.boolValue else {throw GatewayError.unsupported}
            s.disableCooling=flag
        } else {s.disableCooling=nil}
        let retry = route["retry"]?.objectValue
        guard route["retry"] == nil || retry != nil,
              Set(retry?.keys.map { $0 } ?? []).isSubset(of:["request-retry","max-retry-credentials","max-retry-interval"]) else {throw GatewayError.unsupported}
        func setting(_ name: String) throws -> Int? {
            guard let value = retry?[name] else { return nil }
            guard case .int(let n) = value, let result = Int(exactly:n), result >= 0 else {throw GatewayError.unsupported}
            return result
        }
        s.retryAccountLimit = try setting("max-retry-credentials")
        s.retryRounds = try setting("request-retry")
        s.retryMaxInterval = try setting("max-retry-interval")
        guard GatewayImage.supportsRetry(rounds:s.retryRounds ?? 0, disableCooling:s.disableCooling,
                                         activeOverrides:s.accounts.filter(\.enabled).map(\.disableCooling)) else {throw GatewayError.unsupported}
        if let m = root["multimedia"] {
            guard let fields = m.objectValue, Set(fields.keys) == ["video-result-auth-cache-ttl"],
                  let ttl = fields["video-result-auth-cache-ttl"]?.stringValue, GatewayImage.videoSeconds(ttl) != nil else { throw GatewayError.unsupported }
            s.videoCacheTTL = ttl
        } else { s.videoCacheTTL = nil }
        if let management = root["management"] {
            guard let fields = management.objectValue, Set(fields.keys) == ["disable-control-panel"],
                  let disabled = fields["disable-control-panel"]?.boolValue, disabled || s.panelAsset == GatewayPanel.digest else { throw GatewayError.unsupported }
            s.disableControlPanel = disabled
        }
        if let value = usage["redis-usage-queue-retention-seconds"] {
            guard case .int(let n) = value, (0...3600).contains(n) else { throw GatewayError.unsupported }
            s.usageQueueRetention = Int(n)
        } else { s.usageQueueRetention = nil }
        s.httpSettings = try GatewayHTTPSettings(server:server)
        s.port=Int(p);s.usage=collects;s.configurationYAML=yaml ?? (value.prettyString+"\n")
    }
    public static func merge(_ base:JSONValue,_ patch:JSONValue)->JSONValue {
        guard var obj=base.objectValue,let changes=patch.objectValue else {return patch}
        for (k,v) in changes {obj[k]=obj[k].map{merge($0,v)} ?? v};return .object(obj)
    }
}
public struct ManagedInstance:Identifiable,Codable,Sendable {
    public var id:String, name:String, base:String, serverID:String
    public init(name:String,base:String,serverID:String){id=UUID().uuidString;self.name=name;self.base=base;self.serverID=serverID}
}
