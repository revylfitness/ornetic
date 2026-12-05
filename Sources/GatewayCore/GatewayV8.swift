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
            value=["config-version":8,"server":["server-id":.string(image.instance),"host":"127.0.0.1","port":.int(Int64(image.port))],
                   "routing":["strategy":.string(routing),"cooldown":["disable-cooling":.bool(image.disableCooling ?? false)],
                              "retry":["max-retry-credentials":.int(Int64(image.retryAccountLimit ?? 0))]],
                   "observability":["usage":["usage-statistics-enabled":.bool(image.usage)]]]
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
        guard let root=value.objectValue,Set(root.keys).isSubset(of:["config-version","server","routing","observability"]),root["config-version"]==8,
              let server=root["server"]?.objectValue,Set(server.keys).isSubset(of:["host","port","server-id"]),server["host"]=="127.0.0.1",
              server["server-id"]?.stringValue==s.instance,case .int(let p)=server["port"],(1024...65535).contains(p),
              let route=root["routing"]?.objectValue,Set(route.keys).isSubset(of:["strategy","cooldown","retry"]),let strategy=route["strategy"]?.stringValue,
              let obs=root["observability"]?.objectValue,Set(obs.keys)==["usage"],let usage=obs["usage"]?.objectValue,Set(usage.keys)==["usage-statistics-enabled"],
              let collects=usage["usage-statistics-enabled"]?.boolValue else {throw GatewayError.unsupported}
        switch strategy {case "round-robin":s.policy = .roundRobin;case "fill-first":s.policy = .firstAvailable;case "weighted-round-robin":s.policy = .weighted;default:throw GatewayError.unsupported}
        if let block=route["cooldown"] {
            guard let fields=block.objectValue,Set(fields.keys)==["disable-cooling"],let flag=fields["disable-cooling"]?.boolValue else {throw GatewayError.unsupported}
            s.disableCooling=flag
        } else {s.disableCooling=nil}
        if let block=route["retry"] {
            guard let fields=block.objectValue,Set(fields.keys)==["max-retry-credentials"],case .int(let n)=fields["max-retry-credentials"],let cap=Int(exactly:n),cap>=0 else {throw GatewayError.unsupported}
            s.retryAccountLimit=cap
        } else {s.retryAccountLimit=nil}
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
