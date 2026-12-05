import Foundation
import GatewayCore
import Darwin

public struct ListenerInspection:Codable,Sendable {
    public enum Owner:String,Codable,Sendable {case easy,ornetic,other,vacant,unknown}
    public var owner:Owner
    public var connections:Int?
    public var pid:Int32?
    public var reasons:[String]
    public var title:String {switch owner {case .easy:"EasyCLIProxyAPI";case .ornetic:"Ornetic";case .other:"Another process";case .vacant:"No listener";case .unknown:"Owner unavailable"}}
    private static func sockets(_ port:Int, state:String) ->(Int32,String) {
        let p=Process(),pipe=Pipe()
        p.executableURL=URL(fileURLWithPath:"/usr/sbin/lsof");p.arguments=["-nP","-w","-a","-iTCP:"+String(port),"-sTCP:"+state,"-Fpcun"]
        p.standardOutput=pipe;p.standardError=FileHandle.nullDevice
        do {try p.run()} catch {return (-1,"")}
        let out=pipe.fileHandleForReading.readDataToEndOfFile();p.waitUntilExit()
        return (p.terminationStatus,String(decoding:out,as:UTF8.self))
    }
    public static func inspect(port:Int,worker:Int32?=nil)->Self {
        guard (1...65535).contains(port) else {return .init(owner:.unknown,reasons:["Invalid port."])}
        let (rc,raw)=sockets(port,state:"LISTEN")
        let pids=raw.split(separator:"\n").filter{$0.first=="p"}.compactMap{Int32($0.dropFirst())}
        if rc==1 && raw.isEmpty {return .init(owner:.vacant,connections:0,reasons:["No process owns this port."])}
        guard rc==0,pids.count==1,let pid=pids.first else {return .init(owner:.unknown,reasons:["Cannot identify one listener."])}
        var path=[CChar](repeating:0,count:4096);let n=proc_pidpath(pid,&path,UInt32(path.count))
        let exe=URL(fileURLWithPath:String(decoding:path.prefix(while:{$0 != 0}).map{UInt8(bitPattern:$0)},as:UTF8.self)).standardizedFileURL
        let owner:Owner
        if n<=0 {owner = .unknown}
        else if pid==worker {owner = .ornetic}
        else if exe==EasySource.installedRoot.appendingPathComponent("cpa-core/cli-proxy-api").standardizedFileURL && raw.split(separator:"\n").contains(Substring("u"+String(geteuid()))) {owner = .easy}
        else {owner = .other}
        let (er,lines)=sockets(port,state:"ESTABLISHED")
        let conns=(er==0 || er==1 && lines.isEmpty) ? lines.split(separator:"\n").filter{$0.first=="n" && $0.dropFirst().hasPrefix("127.0.0.1:"+String(port)+"->")}.count:nil
        var reasons=[String]()
        if owner != .easy {reasons.append("The expected Easy listener could not be confirmed.")}
        if conns == nil {reasons.append("Current connections could not be checked.")} else if (conns ?? 0)>0 {reasons.append("Existing connections are still open.")}
        // Core 8.1.6 exposes counts, but no atomic gate to prevent a new sender during a normal app quit.
        reasons.append("An idle reading alone cannot stop a new client from connecting during a switch.")
        return .init(owner:owner,connections:conns,pid:pid,reasons:reasons)
    }
}
