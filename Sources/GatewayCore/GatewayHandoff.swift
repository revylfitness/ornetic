import Foundation
import Darwin

/// Encrypted, durable authority for both the supervisor's dispatch and the worker's upstream admissions.
/// Network clients cannot reserve a turn or commit a migration.
public struct GatewayHandoff: Sendable {
    public enum Phase: String, Codable, Sendable { case armed, fenced, copied, testing, restoring, restored, committed }
    public enum Slot: String, CaseIterable, Codable, Sendable { case limits, codex, claude }
    public struct Trial: Codable, Sendable {
        public var accounts: [String:GatewayProvider] // public management indices
        public var clientID, codexModel, claudeModel, marker: String
        public var codexEffort: String?
        public init(accounts: [String:GatewayProvider], clientID: String, codexModel: String, claudeModel: String) {
            self.accounts=accounts; self.clientID=clientID;self.codexModel=codexModel;self.claudeModel=claudeModel
            codexEffort="xhigh"
            marker = "Ornetic check " + UUID().uuidString
        }
    }
    public struct ModelReceipt: Codable, Sendable {
        public let accountIndex, operation, model, clientID, generation: String
        public let effort: String?
        public let at: Date
        public init(accountIndex:String,operation:String,model:String,clientID:String,generation:String,effort:String?) {
            self.accountIndex=accountIndex; self.operation=operation; self.model=model; self.clientID=clientID
            self.generation=generation; self.effort=effort; at=Date()
        }
    }
    public struct Journal: Codable, Sendable {
        public var id: UUID, phase: Phase, originalInstance: String, originalRevision: String
        public var deadline: Date, reserved: [Slot], confirmed: [Slot], candidate: String?
        public var trial: Trial, session: String, uptimeDeadline: TimeInterval
        public var admissions = Set<String>(), receipts = Set<String>()
        public var mutationStarted = false
        public var originalOrneticRevision:Int?
        public var models: [Slot:ModelReceipt]?
        public var stageContract, finalCopySeal: String?
    }
    let vault: GatewayVault
    public init(_ vault: GatewayVault) { self.vault=vault }
    private var url: URL { vault.root.appendingPathComponent("handoff.sealed") }
    private func lock(exclusive: Bool = true) throws -> GatewayFileLock { try GatewayFileLock(vault.root.appendingPathComponent("handoff.lock"),wait:true,exclusive:exclusive) }
    public func read() throws -> Journal { try JSONDecoder().decode(Journal.self,from:vault.unseal(GatewayDisk.read(url),purpose:"gateway-handoff-v1")) }
    public func existing() throws -> Journal? { do { return try read() } catch GatewayError.unconfigured { return nil } }
    private func write(_ row:Journal) throws { try GatewayDisk.write(vault.seal(JSONEncoder().encode(row),purpose:"gateway-handoff-v1"),to:url) }
    private func valid(_ row:Journal,_ now:Date) -> Bool { row.session == GatewayPlatform.sessionEpoch && now < row.deadline && ProcessInfo.processInfo.systemUptime < row.uptimeDeadline }
    public func ordinary<T>(_ body:() throws -> T) throws -> T {
        try withExtendedLifetime(lock(exclusive:false)) {
            if let j = try existing(), j.phase != .committed { throw GatewayError.blocked }
            return try body()
        }
    }
    public func mode(generation:String, now:Date = Date()) throws -> Journal? {
        guard let j=try existing(),j.phase != .committed else {return nil}
        guard j.phase == .testing,j.candidate == generation,valid(j,now) else {throw GatewayError.blocked}
        return j
    }
    public func arm(original:String, revision:String, trial:Trial, now:Date = Date()) throws -> Journal {
        try withExtendedLifetime(lock()) {
            guard try existing() == nil, !original.isEmpty,!revision.isEmpty,!trial.accounts.isEmpty,
                  !trial.clientID.isEmpty,!trial.marker.isEmpty,GatewayPlatform.sessionEpoch != "unavailable" else {throw GatewayError.blocked}
            let image:GatewayImage
            var contract: String?
            if !vault.isRehearsal {
                let stage = try EasySource.staged(in:vault)
                let current = try EasySource(EasySource.installedRoot).preview(key:vault.workerKey())
                guard stage.revision == revision, current.revision == revision, current.blockers.isEmpty,
                      (current.handoffRequirements ?? []).isEmpty else { throw GatewayError.blocked }
                if let history = stage.history { guard try EasyHistory.verify(history,in:vault)?.inboxResolved == true else { throw GatewayError.blocked } }
                image = stage.candidate; contract = stage.contract
            } else if FileManager.default.fileExists(atPath:vault.root.appendingPathComponent("stage/import.sealed").path) {
                let stage = try EasySource.staged(in:vault)
                guard stage.revision == revision else { throw GatewayError.conflict }
                image = stage.candidate; contract = stage.contract
            }
            else {image=try vault.read()}
            let enabled=image.accounts.filter(\.enabled)
            guard !enabled.isEmpty,Dictionary(uniqueKeysWithValues:enabled.map{($0.index,$0.provider)})==trial.accounts,
                  image.clients.contains(where:{$0.enabled && $0.id==trial.clientID}),
                  image.rotations?.isEmpty != false,enabled.allSatisfy({a in
                      guard let g=image.grants[a.id],!g.pending else {return false}
                      return g.kind == .apiKey || (g.expires ?? .distantPast)>=now.addingTimeInterval(900)
                  }) else {throw GatewayError.blocked}
            var j=Journal(id:UUID(),phase:.armed,originalInstance:original,originalRevision:revision,deadline:now.addingTimeInterval(300),reserved:[],confirmed:[],candidate:nil,trial:trial,session:GatewayPlatform.sessionEpoch,uptimeDeadline:ProcessInfo.processInfo.systemUptime+300)
            j.stageContract=contract;j.originalOrneticRevision=try vault.read().revision;try write(j);return j
        }
    }
    private func mutate(_ id:UUID,_ body:(inout Journal)throws->Void) throws {
        try withExtendedLifetime(lock()) {
            var j=try read();guard j.id==id else {throw GatewayError.conflict};try body(&j);try write(j)
        }
    }
    /// Flush before the first incumbent mutation. Clearing a failed journal does not replenish the live budget.
    public func consumeAttempt(_ id:UUID) throws {
        try mutate(id){ j in guard j.phase == .armed,!j.mutationStarted,valid(j,Date()) else {throw GatewayError.blocked};j.mutationStarted=true }
    }
    /// Called only after the recorded incumbent is fenced and a final source copy has been verified.
    /// A crash between the sealed snapshot, replacement and acknowledgement can be replayed.
    public func activateStaged(_ id:UUID,verifiedSourceRevision:String) throws {
        try withExtendedLifetime(lock()){
            let j=try read(),stage=try EasySource.staged(in:vault),old=try vault.read()
            guard j.id==id,j.phase == .copied,j.mutationStarted,valid(j,Date()),
                  let contract = j.stageContract, let seal = j.finalCopySeal,
                  try EasySource.verifyFinalCopy(in:vault,revision:j.originalRevision,contract:contract) == seal,
                  stage.revision==verifiedSourceRevision,stage.revision==j.originalRevision else {throw GatewayError.conflict}
            let backup=vault.root.appendingPathComponent("stage/before-activation.sealed")
            if old.instance==stage.candidate.instance {
                guard FileManager.default.fileExists(atPath:backup.path),old.importRevision==stage.revision else {throw GatewayError.corrupt};return
            }
            guard old.revision==j.originalOrneticRevision else {throw GatewayError.conflict}
            if !FileManager.default.fileExists(atPath:backup.path) {
                try GatewayDisk.write(vault.seal(JSONEncoder().encode(old),purpose:"prior-state-v1"),to:backup)
            }
            let known=try JSONDecoder().decode(GatewayImage.self,from:vault.unseal(GatewayDisk.read(backup),purpose:"prior-state-v1"))
            guard known.instance==old.instance,known.revision==old.revision else {throw GatewayError.conflict}
            try vault.editState(old.revision){ s in s=stage.candidate;s.revision=old.revision }
        }
    }
    public func advance(_ id:UUID,to phase:Phase,candidate:String?=nil,now:Date=Date()) throws {
        try mutate(id){ j in
            switch (j.phase,phase) {
            case (.armed,.fenced),(.fenced,.copied),(.copied,.testing):
                guard j.mutationStarted,valid(j,now) else {throw GatewayError.blocked}
                // No adapter on the installed Mac can yet exclude all independent
                // senders and refreshers. A phase change is not proof of ownership.
                guard vault.isRehearsal else { throw GatewayError.blocked }
                if let contract = j.stageContract, phase == .copied || phase == .testing {
                    let seal = try EasySource.verifyFinalCopy(in:vault,revision:j.originalRevision,contract:contract)
                    if phase == .copied { j.finalCopySeal = seal }
                    else {
                        let state = try vault.read(), staged = try EasySource.staged(in:vault)
                        guard j.finalCopySeal == seal, state.instance == staged.candidate.instance,
                              state.importRevision == j.originalRevision else { throw GatewayError.conflict }
                    }
                } else if phase != .fenced, j.stageContract == nil,
                          FileManager.default.fileExists(atPath:vault.root.appendingPathComponent("stage/import.sealed").path) {
                    throw GatewayError.blocked
                }
                if phase == .testing {guard let candidate,!candidate.isEmpty else {throw GatewayError.invalid};j.candidate=candidate}
            case (.testing,.committed):
                guard vault.isRehearsal, valid(j,now),j.confirmed==Slot.allCases,
                      j.models?[.codex] != nil,j.models?[.claude] != nil else {throw GatewayError.blocked}
                if let contract = j.stageContract {
                    guard let seal = j.finalCopySeal,
                          try EasySource.verifyFinalCopy(in:vault,revision:j.originalRevision,contract:contract) == seal,
                          valid(j,Date()) else { throw GatewayError.conflict }
                }
            case (.armed,.restoring),(.fenced,.restoring),(.copied,.restoring),(.testing,.restoring),(.committed,.restoring),(.restoring,.restored):break
            default:throw GatewayError.conflict
            };j.phase=phase
        }
    }
    public func reserve(_ slot:Slot,id:UUID,generation:String,now:Date=Date()) throws {
        try mutate(id){ j in guard j.phase == .testing,j.candidate==generation,valid(j,now),j.reserved==j.confirmed,
                                    Slot.allCases.dropFirst(j.reserved.count).first==slot else {throw GatewayError.blocked}
            j.reserved.append(slot)
        }
    }
    private func access(_ id:UUID,_ generation:String,_ slot:Slot,_ body:(inout Journal)throws->Void) throws {
        try mutate(id){ j in
            guard j.phase == .testing,j.candidate==generation,valid(j,Date()),j.reserved.last==slot,!j.confirmed.contains(slot) else {throw GatewayError.blocked}
            try body(&j)
        }
    }
    public func admit(_ id:UUID,generation:String,slot:Slot,operation:String) throws {
        try access(id,generation,slot){j in guard j.admissions.insert(operation).inserted else {throw GatewayError.blocked}}
    }
    public func observed(_ id:UUID,generation:String,slot:Slot,operation:String) throws {
        try access(id,generation,slot){j in guard slot == .limits,j.admissions.contains(operation) else {throw GatewayError.blocked};j.receipts.insert(operation)}
    }
    public func observedModel(_ id:UUID,slot:Slot,receipt:ModelReceipt) throws {
        try access(id,receipt.generation,slot){j in
            let codex=slot == .codex
            guard slot != .limits, j.admissions.contains(slot.rawValue),j.models?[slot] == nil,
                  receipt.clientID==j.trial.clientID, j.trial.accounts[receipt.accountIndex] == (codex ? .codex:.claude),
                  receipt.operation == (codex ? GatewayOperation.responses.rawValue:GatewayOperation.messages.rawValue),
                  receipt.model == (codex ? j.trial.codexModel:j.trial.claudeModel),
                  !codex || receipt.effort == (j.trial.codexEffort ?? "xhigh") else {throw GatewayError.blocked}
            if j.models == nil { j.models=[:] }
            j.models?[slot]=receipt;j.receipts.insert(slot.rawValue)
        }
    }
    public func confirm(_ slot:Slot,id:UUID,generation:String) throws {
        try access(id,generation,slot){j in
            let required:Set<String> = slot == .limits ? Set(["list"]+j.trial.accounts.keys.map{"usage:"+$0}) : [slot.rawValue]
            guard required.isSubset(of:j.receipts), slot == .limits || j.models?[slot] != nil else {throw GatewayError.blocked};j.confirmed.append(slot)
        }
    }
    public func failTrial(_ id:UUID,generation:String) {
        try? mutate(id){j in guard j.phase == .testing,j.candidate==generation else {throw GatewayError.conflict};j.phase = .restoring}
    }
}
