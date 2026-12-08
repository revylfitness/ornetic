import Foundation
import Security
import Darwin

public enum GatewayPlatform {
    public static var sessionEpoch: String {
        var id: SecuritySessionId = 0, size = 0
        guard SessionGetInfo(callerSecuritySession,&id,nil) == errSecSuccess,
              sysctlbyname("kern.bootsessionuuid",nil,&size,nil,0) == 0, size > 1 else { return "unavailable" }
        var bytes = [CChar](repeating:0,count:size)
        guard sysctlbyname("kern.bootsessionuuid",&bytes,&size,nil,0)==0 else { return "unavailable" }
        return String(decoding:bytes.prefix(while:{$0 != 0}).map { UInt8(bitPattern:$0) },as:UTF8.self) + ":" + String(id)
    }
    public static func signingInfo(_ url: URL? = nil) throws -> (id:String,team:String) {
        var staticCode: SecStaticCode?
        if let url { guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess else { throw GatewayError.unauthorized } }
        else {
            var code: SecCode?; guard SecCodeCopySelf([], &code) == errSecSuccess, let code, SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess else { throw GatewayError.unauthorized }
        }
        var info: CFDictionary?
        guard let staticCode, SecStaticCodeCheckValidity(staticCode, [], nil) == errSecSuccess,
              SecCodeCopySigningInformation(staticCode,SecCSFlags(rawValue:kSecCSSigningInformation),&info) == errSecSuccess,
              let dict = info as? [String:Any], let id = dict[kSecCodeInfoIdentifier as String] as? String,
              let team = dict[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of:"^[A-Z0-9]{10}$",options:.regularExpression) != nil else { throw GatewayError.unauthorized }
        return (id,team)
    }
    public static func requirement(id: String, team: String) -> String { #"anchor apple generic and identifier "\#(id)" and certificate leaf[subject.OU] = "\#(team)""# }
    /// A launchd BundleProgram may receive a bundle-relative argv[0], regardless of its working directory.
    public static func executableURL() throws -> URL {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(getpid(), &path, UInt32(path.count))
        guard length > 0 else { throw GatewayError.unauthorized }
        return URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil).resolvingSymlinksInPath()
    }
    public static func validInstalledHelper(id:String) -> Bool {
        guard let binary = try? executableURL() else { return false }
        let parent = binary.deletingLastPathComponent(), app = parent.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let path = app.standardizedFileURL.path
        let allowed = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Ornetic.app").path,"/Applications/Ornetic.app"]
        guard allowed.contains(path), parent.path == app.appendingPathComponent("Contents/Library/Helpers").path,
              let us = try? signingInfo(), us.id == id, let bundle = try? signingInfo(app), bundle.id == "dev.local.profiledeck", bundle.team == us.team else { return false }
        return true
    }
}
