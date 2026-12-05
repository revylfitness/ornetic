import Foundation
import GatewayCore
import GatewayRuntime

do {
    let args = Array(CommandLine.arguments.dropFirst()), vault: GatewayVault, target: ProviderTransport, port: Int
    if args.count == 4, ["--rehearsal","--supervised-rehearsal"].contains(args[0]), let url = URL(string:args[2]), let p = Int(args[3]) {
        vault = try .rehearsal(URL(fileURLWithPath:args[1])); target = try .init(fixture:url); port = p
        if args[0]=="--supervised-rehearsal" {DispatchQueue.global().async { _=FileHandle.standardInput.readDataToEndOfFile();exit(0) }}
    } else if args == ["--serve"], GatewayPlatform.validInstalledHelper(id:"dev.local.profiledeck.gateway.worker") {
        let pipe = FileHandle.standardInput
        var key = Data()
        while key.count < 32, let part = try pipe.read(upToCount:32-key.count), !part.isEmpty { key.append(part) }
        vault = try .liveWorker(key); port = try vault.read().port; target = try .init()
        DispatchQueue.global().async { _ = pipe.readDataToEndOfFile(); exit(0) }
    } else { throw GatewayError.unauthorized }
    var generation=UUID().uuidString
    if vault.isRehearsal,let j=try GatewayHandoff(vault).existing(),j.phase == .testing,let candidate=j.candidate {generation=candidate}
    if !vault.isRehearsal,try EasySource.needsHandoff(vault.read()) {
        guard try GatewayHandoff(vault).read().phase == .committed else {throw GatewayError.blocked}
    }
    let workerEpoch=generation
    if try GatewayHandoff(vault).existing() != nil {
        Task.detached {
            while true {
                do {try await Task.sleep(for:.milliseconds(250))} catch {return}
                do {_=try GatewayHandoff(vault).mode(generation:workerEpoch)} catch {exit(0)}
            }
        }
    }
    try await GatewayServer.run(vault:vault,port:port,transport:target,generation:generation) { row in
        try GatewayDisk.write(JSONEncoder().encode(row),to:vault.root.appendingPathComponent("ready.json"))
    }
} catch {
    FileHandle.standardError.write(Data(((error as? GatewayError)?.rawValue ?? "The gateway could not start. Check the saved port and service status.").utf8)); exit(1)
}
