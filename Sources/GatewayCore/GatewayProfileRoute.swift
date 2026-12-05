import Foundation
import ProfileKit
import Darwin

/// Only the two documented settings files are opened. Nothing here reads login material or returns a token.
public struct GatewayProfileRoute:Identifiable,Sendable {
    public var id:String {directory}
    public let name:String, directory:String, codex:Bool
    public var endpoint:String?, provider:String?, model:String?, effort:String?, format:String?, detail:String?
    public var modelKeyConfigured=false
    public var modelKeySource:String?
    public static func read(name:String,directory:URL,codex:Bool)->Self {
        var result=Self(name:name,directory:directory.path,codex:codex)
        let file=directory.appendingPathComponent(codex ? "config.toml":"settings.json")
        // Resolve the settings symlink shared by Ornetic profiles, but accept only a settings file
        // named for this format. Never follow a redirect to an unrelated file.
        let dest=file.resolvingSymlinksInPath()
        guard dest.lastPathComponent==file.lastPathComponent else {result.detail="The settings link has an unexpected destination.";return result}
        let fd=open(dest.path,O_RDONLY|O_NONBLOCK|O_NOFOLLOW)
        guard fd>=0 else {result.detail="No readable profile settings.";return result}
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true);var st=stat()
        guard fstat(fd,&st)==0,st.st_mode&S_IFMT==S_IFREG,st.st_uid==geteuid(),st.st_size<=4<<20,let bytes=try? handle.read(upToCount:(4<<20)+1),bytes.count<=4<<20 else {result.detail="Cannot verify these profile settings.";return result}
        func address(_ raw:String?) ->String? {
            guard let raw,let u=URLComponents(string:raw),let h=u.host,!h.isEmpty,u.user==nil,u.password==nil,u.query==nil,u.fragment==nil,
                  u.scheme=="https" || (u.scheme=="http" && ["localhost","127.0.0.1","::1","[::1]"].contains(h)) else {return nil};return raw
        }
        if codex {
            guard let config=try? TOMLDocument(data:bytes).root else {result.detail="Codex settings could not be read.";return result}
            var fields=config
            if let profile=config["profile"]?.stringValue {
                guard let overrides=config["profiles"]?.tableValue?[profile]?.tableValue else {result.detail="Check the selected Codex profile in T3.";return result}
                fields.merge(overrides){_,new in new}
            }
            result.provider=fields["model_provider"]?.stringValue;result.model=fields["model"]?.stringValue;result.effort=fields["model_reasoning_effort"]?.stringValue
            let route=fields["model_providers"]?.tableValue?[result.provider ?? ""]?.tableValue
            result.endpoint=address(route?["base_url"]?.stringValue);result.format=route?["wire_api"]?.stringValue
            if let key=route?["env_key"]?.stringValue,!key.isEmpty {result.modelKeySource="Environment variable in config.toml"}
            else if let token=route?["experimental_bearer_token"]?.stringValue,!token.isEmpty {result.modelKeySource="Saved in config.toml"}
        } else {
            guard let doc=try? JSONValue.parse(bytes),let e=doc["env"]?.objectValue else {result.detail="No custom Claude endpoint in these settings.";return result}
            result.endpoint=address(e["ANTHROPIC_BASE_URL"]?.stringValue);result.provider="Claude";result.format="Messages"
            let alias=doc["model"]?.stringValue ?? e["ANTHROPIC_MODEL"]?.stringValue
            if let alias {let key="ANTHROPIC_DEFAULT_"+alias.uppercased()+"_MODEL";result.model=e[key]?.stringValue.map{alias+" → "+$0} ?? alias}
            else if let opus=e["ANTHROPIC_DEFAULT_OPUS_MODEL"]?.stringValue {result.model="opus → "+opus}
            if let token=e["ANTHROPIC_AUTH_TOKEN"]?.stringValue,!token.isEmpty {result.modelKeySource="ANTHROPIC_AUTH_TOKEN in settings.json"}
            else if let token=e["ANTHROPIC_API_KEY"]?.stringValue,!token.isEmpty {result.modelKeySource="ANTHROPIC_API_KEY in settings.json"}
            else if let helper=doc["apiKeyHelper"]?.stringValue,!helper.isEmpty {result.modelKeySource="Configured key helper"}
        }
        result.modelKeyConfigured = result.modelKeySource != nil
        return result
    }
}
