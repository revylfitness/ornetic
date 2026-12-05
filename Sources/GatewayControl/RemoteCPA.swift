import Foundation
import GatewayCore

private final class RemoteRedirectPolicy:NSObject,URLSessionTaskDelegate,@unchecked Sendable {
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,completionHandler:@escaping(URLRequest?)->Void){completionHandler(nil)}
}
public struct RemoteCPA:Sendable {
    let base:URL,secret:String
    public init(base:String,credential:String) throws {
        guard let u=URLComponents(string:base),let h=u.host,!h.isEmpty,u.user==nil,u.password==nil,u.query==nil,u.fragment==nil,
              u.scheme=="https" || (u.scheme=="http" && ["127.0.0.1","localhost","[::1]"].contains(h)),
              !credential.isEmpty,credential.utf8.count<=4096,!credential.unicodeScalars.contains(where:{CharacterSet.controlCharacters.contains($0)}),
              let url=u.url else {throw GatewayError.invalid}
        self.base=url;secret=credential
    }
    public struct Document:Sendable {public let text:String,etag:String}
    func request(_ route:String,_ method:String,body:String?=nil,etag:String?=nil) async throws ->(Data,HTTPURLResponse) {
        let config=URLSessionConfiguration.ephemeral;config.urlCredentialStorage=nil;config.httpCookieStorage=nil;config.urlCache=nil
        config.timeoutIntervalForRequest=8;config.timeoutIntervalForResource=15
        let session=URLSession(configuration:config,delegate:RemoteRedirectPolicy(),delegateQueue:nil);defer{session.invalidateAndCancel()}
        var req=URLRequest(url:base.appendingPathComponent("v8/management/"+route))
        req.httpMethod=method;req.setValue("Bearer "+secret,forHTTPHeaderField:"Authorization");req.setValue(etag,forHTTPHeaderField:"If-Match")
        if let body {guard body.utf8.count<=2<<20 else {throw GatewayError.invalid};req.httpBody=Data(body.utf8);req.setValue("application/yaml",forHTTPHeaderField:"Content-Type")}
        let (stream,r)=try await session.bytes(for:req)
        guard let http=r as? HTTPURLResponse else {throw GatewayError.unavailable}
        switch http.statusCode {case 200..<300:break;case 401,403:throw GatewayError.unauthorized;case 409,412:throw GatewayError.conflict;default:throw GatewayError.unavailable}
        var data=Data();for try await byte in stream {guard data.count<2<<20 else {throw GatewayError.invalid};data.append(byte)}
        return (data,http)
    }
    public func identity() async throws ->String {
        let (bytes,r)=try await request("server/server-id","GET")
        guard let obj=(try? JSONSerialization.jsonObject(with:bytes)) as? [String:Any],let id=obj["server-id"] as? String,UUID(uuidString:id) != nil,
              r.value(forHTTPHeaderField:"X-CPA-SERVER-ID")==id else {throw GatewayError.conflict};return id
    }
    public func read(instance:String) async throws ->Document {
        let (data,r)=try await request("config.yaml","GET")
        guard r.value(forHTTPHeaderField:"X-CPA-SERVER-ID")==instance,let tag=r.value(forHTTPHeaderField:"ETag"),tag.hasPrefix("\""),tag.hasSuffix("\""),
              let text=String(data:data,encoding:.utf8) else {throw GatewayError.conflict};return .init(text:text,etag:tag)
    }
    public func save(_ text:String,etag:String,instance:String) async throws {
        let current=try await read(instance:instance)
        guard current.etag==etag,try V8Document.parse(current.text)["server"]?["server-id"]?.stringValue==instance,
              try V8Document.parse(text)["server"]?["server-id"]?.stringValue==instance else {throw GatewayError.conflict}
        let (_,r)=try await request("config.yaml","PUT",body:text,etag:etag)
        guard r.value(forHTTPHeaderField:"X-CPA-SERVER-ID")==instance else {throw GatewayError.conflict}
    }
}
