import Darwin
import Foundation
import ProfileKit
import DeckPresenter

/// What a login holds of its link relay: the real one, or a scripted one in its place.
///
/// A relay is opened before the tool starts, told the tool once it runs, asked once more immediately before
/// the browser window is shown, closed when the attempt ends, and its folder is removed after the tool is gone.
public struct AccountLoginRelay: Sendable {
    /// Opens a relay for one attempt. `current` is asked whether the attempt is still the current one and
    /// still waiting for its link; `result` gets the one outcome. Nil when no relay could be opened, and then
    /// nothing is left behind.
    public typealias Opener = @Sendable (
        _ current: @escaping @Sendable () -> Bool,
        _ result: @escaping @Sendable (AccountLoginRelayServer.Outcome) -> Void
    ) -> AccountLoginRelay?

    /// The two paths the tool is started with.
    public var relay: AccountLoginEnvironment.Relay
    /// The attempt's own folder, which the tool starts in.
    public var folder: URL
    /// Tells the relay which tool Ornetic started. Only the first call counts.
    public var tool: @Sendable (AccountLoginRelayServer.Tool) -> Void
    /// The second check, immediately before the browser window is shown: whether the attempt is still the
    /// current one, the tool is still the process that was started, and the tool itself still holds the port
    /// of the accepted link; and, after the waiting that takes, whether the attempt is still the current one.
    /// It waits, for a moment as a rule and for about two seconds at most; see the server. It does not belong
    /// on the main thread.
    public var confirm: @Sendable () -> Bool
    /// Ends the relay. Nothing is delivered afterwards.
    public var close: @Sendable () -> Void
    /// Closes the relay and removes the attempt's folder. True when the folder is gone.
    public var removeFolder: @Sendable () -> Bool

    public init(relay: AccountLoginEnvironment.Relay, folder: URL,
                tool: @escaping @Sendable (AccountLoginRelayServer.Tool) -> Void,
                confirm: @escaping @Sendable () -> Bool,
                close: @escaping @Sendable () -> Void,
                removeFolder: @escaping @Sendable () -> Bool) {
        self.relay = relay
        self.folder = folder
        self.tool = tool
        self.confirm = confirm
        self.close = close
        self.removeFolder = removeFolder
    }
}

/// Takes a login's link from the helper that the tool opens it with, and accepts it only after checking who
/// sent it and what it is.
///
/// The relay listens on a socket in a folder that belongs to one attempt. Only the first connection counts.
/// Its message is read whole, and while the sender is still connected these are checked in this order: the
/// attempt is still waiting; the sender is this user running the helper; the sender's parent is the tool
/// Ornetic started and the sender is in the tool's group; the link is one the policy accepts; the port the link
/// names is listened on by the tool itself, on 127.0.0.1 only, and by nothing outside the tool's group; the
/// sender is still the same process. Only then is the sender answered and the link handed on. Whatever cannot
/// be found out counts as a refusal.
///
/// The tool itself has to hold the port, and not only some process of its group: a program that the tool was
/// made to start could listen on a port of its own, turn into the helper, and pass on a link that names that
/// port.
///
/// The link is kept nowhere: it goes from the socket to the one who opened the relay, and what is refused is
/// dropped. After a link was accepted the relay remembers its port and nothing else of it.
public final class AccountLoginRelayServer: Sendable {
    // MARK: What it is told and what it answers

    /// The tool Ornetic started for this login.
    public struct Tool: Sendable, Equatable {
        public var pid: pid_t
        /// The tool's process group.
        public var group: pid_t
        /// When the tool started, in microseconds since 1970, as the process table has it.
        public var started: UInt64

        public init(pid: pid_t, group: pid_t, started: UInt64) {
            self.pid = pid
            self.group = group
            self.started = started
        }
    }

    /// The times a relay keeps to, in seconds.
    public struct Timing: Sendable, Equatable {
        /// How long the one connection has, from the moment it is taken, to be read, checked and answered.
        public var read: TimeInterval
        /// For how long the tool's listener is looked for while the port is not yet listened on as it must be.
        /// For a connection it lies inside `read`.
        public var listenerRetry: TimeInterval
        /// The pause between two such looks.
        public var listenerPause: TimeInterval
        /// How long the look at the other loopback address may take.
        public var otherLoopback: TimeInterval

        public init(read: TimeInterval = 5, listenerRetry: TimeInterval = 1.5, listenerPause: TimeInterval = 0.05,
                    otherLoopback: TimeInterval = 0.5) {
            self.read = read
            self.listenerRetry = listenerRetry
            self.listenerPause = listenerPause
            self.otherLoopback = otherLoopback
        }
    }

    /// Who is at the other end of a connection.
    public struct Sender: Sendable, Equatable {
        public var pid: pid_t
        /// The user the sender connected as.
        public var user: uid_t
        /// The real path of the program the sender runs.
        public var program: String
        public var parent: pid_t
        public var group: pid_t
        /// When the sender started, in microseconds since 1970.
        public var started: UInt64

        public init(pid: pid_t, user: uid_t, program: String, parent: pid_t, group: pid_t, started: UInt64) {
            self.pid = pid
            self.user = user
            self.program = program
            self.parent = parent
            self.group = group
            self.started = started
        }
    }

    /// One listening TCP socket on a port, as one process holds it. A socket that several processes hold is
    /// listed once for each of them.
    public struct Listener: Sendable, Equatable {
        /// The process that holds the socket.
        public var pid: pid_t
        /// That process's group, or nil when it could not be read.
        public var group: pid_t?
        /// Whether the socket is an IPv4 socket and nothing else.
        public var ipv4: Bool
        /// The four bytes of the IPv4 address it is bound to, in the order they are written. Empty for any
        /// other socket.
        public var address: [UInt8]

        public init(pid: pid_t, group: pid_t?, ipv4: Bool, address: [UInt8]) {
            self.pid = pid
            self.group = group
            self.ipv4 = ipv4
            self.address = address
        }
    }

    /// What an attempt to connect to a port on the IPv6 loopback address showed.
    public enum Loopback: Sendable, Equatable {
        /// The connection was refused, or this Mac has no such address: nothing answers there.
        case nothing
        /// Something took the connection.
        case answers
        /// It could not be found out in time.
        case unknown
    }

    /// The one thing a relay delivers.
    public enum Outcome: Sendable, Equatable {
        /// The link, exactly as it was received. It passed every check and its sender was answered.
        case link(AccountLoginLink)
        /// Nothing was accepted. `unknownLink` when the link itself is not one the policy accepts, and
        /// `linkNotConfirmed` for everything else.
        case refused(AccountLoginFailure)
    }

    /// Every look a relay takes at the system. Only tests put something else in the place of `live`.
    public struct Dependencies: Sendable {
        /// The helper program. A sender must be running exactly this file.
        public var helper: URL?
        /// The user's temporary folder.
        public var temporary: @Sendable () -> URL
        /// What a link must look like.
        public var policy: AccountLoginLinkPolicy
        public var timing: Timing
        /// The user Ornetic runs as.
        public var user: @Sendable () -> uid_t
        /// Who is at the other end of this connected socket, or nil when that cannot be found out.
        public var sender: @Sendable (Int32) -> Sender?
        /// What the process table says about a process id.
        public var processStart: @Sendable (pid_t) -> AccountLoginLock.ProcessStart
        /// Every listening TCP socket on this port that the process table shows, or nil when the table could
        /// not be read.
        public var listeners: @Sendable (Int) -> [Listener]?
        /// Whether anything answers on this port at the IPv6 loopback address, found out within so many seconds.
        public var otherLoopback: @Sendable (Int, TimeInterval) -> Loopback

        public init(helper: URL?,
                    temporary: @escaping @Sendable () -> URL,
                    policy: AccountLoginLinkPolicy,
                    timing: Timing = Timing(),
                    user: @escaping @Sendable () -> uid_t,
                    sender: @escaping @Sendable (Int32) -> Sender?,
                    processStart: @escaping @Sendable (pid_t) -> AccountLoginLock.ProcessStart,
                    listeners: @escaping @Sendable (Int) -> [Listener]?,
                    otherLoopback: @escaping @Sendable (Int, TimeInterval) -> Loopback) {
            self.helper = helper
            self.temporary = temporary
            self.policy = policy
            self.timing = timing
            self.user = user
            self.sender = sender
            self.processStart = processStart
            self.listeners = listeners
            self.otherLoopback = otherLoopback
        }

        /// The real looks. `helper` is what `helper(for:)` found for the running program, and `policy` is the
        /// one recorded for the tool that is about to be started.
        public static func live(helper: URL?, policy: AccountLoginLinkPolicy) -> Dependencies {
            Dependencies(helper: helper,
                         temporary: { FileManager.default.temporaryDirectory },
                         policy: policy,
                         user: { getuid() },
                         sender: { AccountLoginRelayServer.peer(of: $0) },
                         processStart: { AccountLoginRelayServer.tableStart($0) },
                         listeners: { AccountLoginRelayServer.tableListeners(on: $0) },
                         otherLoopback: { AccountLoginRelayServer.connectedLoopback(port: $0, within: $1) })
        }
    }

    // MARK: One relay

    /// The two paths the tool is started with: the link that stands for the helper, and the socket.
    public let relay: AccountLoginEnvironment.Relay
    /// The attempt's own folder. The tool starts in it.
    public let folder: URL
    private let made: Made
    private let core: Core

    private init(relay: AccountLoginEnvironment.Relay, made: Made, core: Core) {
        self.relay = relay
        self.folder = URL(fileURLWithPath: made.path, isDirectory: true)
        self.made = made
        self.core = core
    }

    /// A relay that nothing refers to any more is a closed one.
    deinit { core.close() }

    /// Opens a relay for one attempt, before the tool starts: makes the attempt's folder, listens on the
    /// socket in it, and sets the link to the helper beside it.
    ///
    /// - `current` is asked, from a background thread, whether the attempt is still the current one and still
    ///   waiting for its link.
    /// - `result` gets the one outcome, from a background thread, at most once and never after `close` has
    ///   returned. What arrives within no time at all is the caller's own to notice: a relay that hears
    ///   nothing delivers nothing.
    ///
    /// Nil when anything could not be made; whatever was made by then is taken away again. The call touches
    /// the disk and returns at once.
    public static func open(_ deps: Dependencies, current: @escaping @Sendable () -> Bool,
                            result: @escaping @Sendable (Outcome) -> Void) -> AccountLoginRelayServer? {
        guard let given = deps.helper, given.isFileURL, let helper = realPath(given.path), isProgram(helper),
              let parent = parent(for: deps.temporary()), let made = makeFolder(in: parent)
        else { return nil }
        let socketPath = made.path + "/" + socketName
        let linkPath = made.path + "/" + linkName
        var listening: Int32 = -1
        var pair: [Int32] = [-1, -1]
        var whole = false
        defer {
            if !whole {
                for socket in [listening, pair[0], pair[1]] where socket >= 0 { Darwin.close(socket) }
                unlink(socketPath)
                unlink(linkPath)
                rmdir(made.path)
            }
        }
        listening = bound(at: socketPath) ?? -1
        guard listening >= 0, symlink(helper, linkPath) == 0,
              socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0,
              fcntl(pair[0], F_SETFD, FD_CLOEXEC) == 0, fcntl(pair[1], F_SETFD, FD_CLOEXEC) == 0
        else { return nil }
        whole = true
        let core = Core(deps, helper: helper, listening: listening, woken: pair[0], waker: pair[1],
                        current: current, result: result)
        Thread { core.run() }.start()
        return AccountLoginRelayServer(relay: AccountLoginEnvironment.Relay(browser: linkPath, socket: socketPath),
                                       made: made, core: core)
    }

    /// The same, as the one shape a login holds.
    public static func opener(_ deps: Dependencies) -> AccountLoginRelay.Opener {
        { current, result in open(deps, current: current, result: result)?.handle }
    }

    /// This relay as the shape a login holds. The shape keeps the relay.
    public var handle: AccountLoginRelay {
        AccountLoginRelay(relay: relay, folder: folder, tool: { self.tool($0) }, confirm: { self.confirm() },
                          close: { self.close() }, removeFolder: { self.removeFolder() })
    }

    /// Tells the relay which tool Ornetic started. A connection that came first waits for this inside its
    /// reading time, and is refused when it never comes. Only the first call counts. Returns at once.
    public func tool(_ tool: Tool) { core.tell(tool) }

    /// The second check, immediately before the browser window is shown. True only when each of these holds,
    /// asked in this order:
    ///
    /// 1. A link was accepted and the relay is not closed.
    /// 2. `current` says that the attempt is still the current one.
    /// 3. The tool is still the process that was started: the process table has the same start time for it.
    /// 4. The port of the accepted link is listened on by the tool itself, on 127.0.0.1 only, and by nothing
    ///    outside the tool's group.
    /// 5. Nothing answers on that port at the other loopback address.
    /// 6. The relay is still not closed.
    /// 7. `current` still says that the attempt is the current one. This is asked last, after all the
    ///    waiting, so that an attempt that was given up meanwhile is not confirmed.
    ///
    /// It waits: for a look through the process table, which is taken again for up to `Timing.listenerRetry`
    /// while the port is not listened on as it must be, and then for the look at the other loopback address,
    /// which may take as long as `Timing.otherLoopback`. `close` ends the wait. It does not belong on the
    /// main thread.
    public func confirm() -> Bool { core.confirm() }

    /// Stops listening and drops a connection that is being read or checked. Nothing is delivered after it
    /// returns. It may be called again, and from any thread, also from inside `result`.
    ///
    /// It waits for the listening socket to be let go, which happens at once, and for a `result` that is being
    /// delivered right now on the background thread to return. `result` must therefore not wait for the thread
    /// that closes.
    public func close() { core.close() }

    /// Closes the relay and removes the attempt's folder with everything in it, for after the tool is gone.
    /// The folder is removed only while it is still the very directory that was made; it is deleted, never
    /// moved anywhere. True when nothing stands under its name any more. The call touches the disk.
    public func removeFolder() -> Bool {
        core.close()
        return AccountLoginRelayServer.remove(made)
    }

    // MARK: The helper

    static let helperName = "OrneticLinkRelay"

    /// Where the helper sits for a running program: only for a program at `Contents/MacOS/‹name›` inside an
    /// app, and only when `Contents/Library/Helpers/OrneticLinkRelay` in that app is a file that can be run.
    /// Nil for everything else; a helper beside the program is not looked for.
    public static func helper(for program: URL?, isProgram: (String) -> Bool = AccountLoginRelayServer.isProgram) -> URL? {
        guard let program, program.isFileURL else { return nil }
        let parts = program.pathComponents
        guard parts.count >= 5, parts[0] == "/", !parts[parts.count - 1].isEmpty,
              parts[parts.count - 2] == "MacOS", parts[parts.count - 3] == "Contents",
              parts[parts.count - 4].hasSuffix(".app"), parts[parts.count - 4].count > 4,
              !parts.contains(".."), !parts.contains(".")
        else { return nil }
        let path = "/" + parts[1 ..< parts.count - 2].joined(separator: "/") + "/Library/Helpers/" + helperName
        guard isProgram(path) else { return nil }
        return URL(fileURLWithPath: path, isDirectory: false)
    }

    /// Whether this path is a plain file, not a link to one, that this user may run.
    public static func isProgram(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o111 != 0 else { return false }
        return access(path, X_OK) == 0
    }

    // MARK: The attempt's folder

    static let folderTemplate = "ornetic-login-XXXXXXXX"
    static let socketName = "relay.sock"
    static let linkName = "open-link"
    static let fallbackParent = "/private/tmp"
    /// The longest path the socket may have, in bytes.
    static let longestSocketPath = 100

    /// A folder this relay made: its path, and which directory it is.
    struct Made: Sendable, Equatable {
        var path: String
        var device: dev_t
        var inode: ino_t
    }

    /// The folder the attempt's folder is made in: the user's temporary folder, or the system's when the
    /// socket's path would be too long there, or when the path would hold a character that the variable
    /// naming the link's opener gives a meaning of its own: a space, `%` or `:`.
    static func parent(for temporary: URL) -> String? {
        guard temporary.isFileURL else { return nil }
        let base = temporary.path
        guard base.hasPrefix("/") else { return nil }
        let folder = (base.hasSuffix("/") ? base : base + "/") + folderTemplate
        let socket = folder + "/" + socketName
        let unfit: [UInt8] = [UInt8(ascii: " "), UInt8(ascii: "%"), UInt8(ascii: ":")]
        if socket.utf8.count > longestSocketPath || folder.utf8.contains(where: { unfit.contains($0) }) {
            return fallbackParent
        }
        return base
    }

    /// Makes a folder with a name of its own that only this user can enter.
    static func makeFolder(in parent: String) -> Made? {
        var name = Array(((parent.hasSuffix("/") ? parent : parent + "/") + folderTemplate).utf8CString)
        guard name.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress) }) != nil else { return nil }
        let path = String(decoding: name.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
              info.st_mode & 0o7777 == 0o700
        else {
            name.withUnsafeBufferPointer { _ = rmdir($0.baseAddress) }
            return nil
        }
        return Made(path: path, device: info.st_dev, inode: info.st_ino)
    }

    /// A socket that already listens at this path, for this user only.
    private static func bound(at path: String) -> Int32? {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count < MemoryLayout.size(ofValue: address.sun_path), !bytes.contains(0) else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { return nil }
        let answer = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard answer == 0, chmod(path, 0o600) == 0,
              fcntl(socket, F_SETFD, FD_CLOEXEC) == 0, fcntl(socket, F_SETFL, O_NONBLOCK) == 0,
              listen(socket, queue) == 0
        else {
            Darwin.close(socket)
            return nil
        }
        return socket
    }

    /// How many connections may wait to be taken.
    static let queue: Int32 = 4

    /// Removes a folder this relay made, but only while it is still that very directory: a directory, not a
    /// link, of this user, with the same device and inode. True when nothing stands under its name afterwards.
    static func remove(_ made: Made) -> Bool {
        var info = stat()
        guard lstat(made.path, &info) == 0 else { return errno == ENOENT }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
              info.st_dev == made.device, info.st_ino == made.inode
        else { return false }
        try? FileManager.default.removeItem(atPath: made.path)
        return lstat(made.path, &info) != 0 && errno == ENOENT
    }

    // MARK: The real looks

    /// Nanoseconds on a clock that only moves forward and keeps moving while the Mac sleeps.
    static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) }

    static func nanoseconds(_ seconds: TimeInterval) -> UInt64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return UInt64(min(seconds, 86_400) * 1_000_000_000)
    }

    /// The path with every link in it followed, or nil when it leads nowhere.
    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingCString: resolved)
    }

    /// What the process table has about one process.
    struct Row: Equatable {
        var started: UInt64
        var parent: pid_t
        var group: pid_t
    }

    private enum Table {
        case row(Row)
        case noProcess
        case unknown
    }

    private static func table(_ pid: pid_t) -> Table {
        guard pid > 0 else { return .unknown }
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0 else { return .unknown }
        if size == 0 { return .noProcess }
        guard size == MemoryLayout<kinfo_proc>.stride, info.kp_proc.p_pid == pid else { return .unknown }
        let at = info.kp_proc.p_un.__p_starttime
        guard at.tv_sec > 0, at.tv_usec >= 0, at.tv_usec < 1_000_000 else { return .unknown }
        return .row(Row(started: UInt64(at.tv_sec) * 1_000_000 + UInt64(at.tv_usec),
                        parent: info.kp_eproc.e_ppid, group: info.kp_eproc.e_pgid))
    }

    /// When a process started, as the process table has it. The same value a login's record is made from.
    static func tableStart(_ pid: pid_t) -> AccountLoginLock.ProcessStart {
        switch table(pid) {
        case .row(let row): .at(row.started)
        case .noProcess: .noProcess
        case .unknown: .unknown
        }
    }

    static func row(_ pid: pid_t) -> Row? {
        if case .row(let row) = table(pid) { return row }
        return nil
    }

    /// Who is at the other end of a connected local socket: the user it connected as, its process, and what
    /// the process table has about that process. The process is looked up before and after its program is
    /// read, and has to be the same one both times.
    static func peer(of socket: Int32) -> Sender? {
        var who = xucred()
        var size = socklen_t(MemoryLayout<xucred>.size)
        guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERCRED, &who, &size) == 0,
              size == socklen_t(MemoryLayout<xucred>.size), who.cr_version == XUCRED_VERSION
        else { return nil }
        var pid: pid_t = 0
        size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0,
              let before = row(pid), let program = program(of: pid), let after = row(pid), before == after
        else { return nil }
        return Sender(pid: pid, user: who.cr_uid, program: program, parent: before.parent, group: before.group,
                      started: before.started)
    }

    /// The real path of the program a process runs.
    static func program(of pid: pid_t) -> String? {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &path, UInt32(path.count))
        guard length > 0, Int(length) < path.count,
              let text = String(validating: path.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        else { return nil }
        return realPath(text)
    }

    /// Every listening TCP socket on a port that the process table shows, one entry for each process that
    /// holds it. The table shows the sockets of this user's processes; those of other users cannot be read
    /// and are left out. Nil when the table itself could not be read. `room` is for how many processes space
    /// is made, when that is not to be what the system says there are and some more.
    static func tableListeners(on port: Int, room: Int? = nil) -> [Listener]? {
        guard (1 ... 65_535).contains(port) else { return nil }
        let expected = proc_listallpids(nil, 0)
        guard expected > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: max(room ?? Int(expected) + 256, 1))
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        // A list that came back full may have left processes out.
        guard count > 0, Int(count) < pids.count else { return nil }
        var found: [Listener] = []
        for pid in pids.prefix(Int(count)) where pid > 0 {
            guard let sockets = sockets(of: pid) else { return nil }
            for socket in sockets {
                var info = socket_fdinfo()
                let size = Int32(MemoryLayout<socket_fdinfo>.size)
                guard proc_pidfdinfo(pid, socket, PROC_PIDFDSOCKETINFO, &info, size) == size,
                      info.psi.soi_kind == SOCKINFO_TCP
                else { continue }
                let tcp = info.psi.soi_proto.pri_tcp
                // The table keeps the port in the order it travels in: most significant byte first.
                guard tcp.tcpsi_state == TSI_S_LISTEN,
                      Int(UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport).bigEndian) == port
                else { continue }
                let ipv4 = Int32(tcp.tcpsi_ini.insi_vflag) == INI_IPV4
                let address = ipv4
                    ? withUnsafeBytes(of: tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr) { Array($0) }
                    : []
                found.append(Listener(pid: pid, group: row(pid)?.group, ipv4: ipv4, address: address))
            }
        }
        return found
    }

    /// The sockets a process has open. Empty for a process that cannot be read, which is every process of
    /// another user and every process that has just ended. Nil when a readable process kept changing.
    private static func sockets(of pid: pid_t) -> [Int32]? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        for _ in 0 ..< 4 {
            let room = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard room > 0 else { return [] }
            var open = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(room) / stride + 64)
            let filled = open.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
            guard filled > 0 else { return [] }
            // A list that came back full may have left something out; it is read again with more room.
            guard Int(filled) / stride < open.count else { continue }
            return open.prefix(Int(filled) / stride).filter { Int32($0.proc_fdtype) == PROX_FDTYPE_SOCKET }.map(\.proc_fd)
        }
        return nil
    }

    /// Whether what the table shows for a port fits a tool: the tool's own process holds a listener, and every
    /// listener is an IPv4 socket bound to 127.0.0.1 and held by a process of the tool's group. A listener
    /// that only other processes of the group hold does not fit: the tool waits for the browser on a port it
    /// holds itself, and a port that something it started holds alone is not the tool's. A table that could
    /// not be read fits nothing.
    static func fits(_ found: [Listener]?, tool: Tool) -> Bool {
        guard let found, tool.pid > 0, tool.group > 0, found.contains(where: { $0.pid == tool.pid }) else { return false }
        return found.allSatisfy { $0.ipv4 && $0.address == [127, 0, 0, 1] && $0.group == tool.group }
    }

    /// Tries to connect to a port on the IPv6 loopback address, within so many seconds. Nothing is sent, and
    /// a connection that is made is closed at once.
    static func connectedLoopback(port: Int, within seconds: TimeInterval) -> Loopback {
        guard (1 ... 65_535).contains(port) else { return .unknown }
        let socket = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
        guard socket >= 0 else { return loopback(after: errno) }
        defer { Darwin.close(socket) }
        var on: Int32 = 1
        guard fcntl(socket, F_SETFD, FD_CLOEXEC) == 0, fcntl(socket, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { return .unknown }
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = in_port_t(port).bigEndian
        address.sin6_addr = in6addr_loopback
        let answer = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        if answer == 0 { return .answers }
        var problem = errno
        if problem == EINPROGRESS {
            let end = now() + nanoseconds(seconds)
            while true {
                let moment = now()
                guard moment < end else { return .unknown }
                var waiting = pollfd(fd: socket, events: Int16(POLLOUT), revents: 0)
                let made = poll(&waiting, 1, Int32((end - moment + 999_999) / 1_000_000))
                if made > 0 { break }
                if made < 0, errno != EINTR { return .unknown }
            }
            var size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(socket, SOL_SOCKET, SO_ERROR, &problem, &size) == 0 else { return .unknown }
            if problem == 0 { return .answers }
        }
        return loopback(after: problem)
    }

    /// What a failed attempt to connect says. Nothing answers when the connection was refused, and when this
    /// Mac has no such address or no way to it. Any other failure says nothing either way.
    static func loopback(after problem: Int32) -> Loopback {
        switch problem {
        case ECONNREFUSED, EADDRNOTAVAIL, EAFNOSUPPORT, EPROTONOSUPPORT, ENETUNREACH, EHOSTUNREACH: .nothing
        default: .unknown
        }
    }

    // MARK: Listening, reading and checking

    /// The byte a sender is answered with.
    static let answer: UInt8 = 6

    /// The listening socket, its one connection, and what was decided. One thread of its own listens, reads
    /// and checks; `close` only tells it to stop.
    private final class Core: @unchecked Sendable {   // every `var` is read and written only while holding `lock`
        private struct Accepted {
            var port: Int
            var tool: Tool
        }

        private enum Verdict {
            case accepted(AccountLoginLink, Tool)
            case refused(AccountLoginFailure)
        }

        private enum First {
            case taken(Int32)
            case failed
            case closed
        }

        private let deps: Dependencies
        /// The helper's real path.
        private let helper: String
        private let current: @Sendable () -> Bool
        private let result: @Sendable (Outcome) -> Void
        /// The listening socket and the end of the pair that wakes the thread. The thread alone uses and
        /// closes them.
        private let listening: Int32
        private let woken: Int32
        /// The other end of the pair. `close` shuts it and the thread closes it, both under the lock.
        private let waker: Int32
        private let lock = NSCondition()
        private var listens = true
        private var wakes = true
        private var closed = false
        private var tool: Tool?
        private var delivered = false
        private var delivering: pthread_t?
        private var accepted: Accepted?

        init(_ deps: Dependencies, helper: String, listening: Int32, woken: Int32, waker: Int32,
             current: @escaping @Sendable () -> Bool, result: @escaping @Sendable (Outcome) -> Void) {
            self.deps = deps
            self.helper = helper
            self.listening = listening
            self.woken = woken
            self.waker = waker
            self.current = current
            self.result = result
        }

        // MARK: From any thread

        func tell(_ told: Tool) {
            lock.lock()
            if tool == nil { tool = told }
            lock.broadcast()
            lock.unlock()
        }

        func close() {
            lock.lock()
            closed = true
            if wakes { shutdown(waker, SHUT_RDWR) }
            lock.broadcast()
            // The thread lets go of the listening socket as soon as it is woken. A delivery under way is waited
            // for, unless it is that delivery which closes.
            let caller = pthread_self()
            while listens || delivering.map({ pthread_equal($0, caller) == 0 }) ?? false { lock.wait() }
            lock.unlock()
        }

        /// The second check. Its questions are asked in the order the relay's `confirm` lists them.
        func confirm() -> Bool {
            lock.lock()
            let kept = closed ? nil : accepted
            lock.unlock()
            guard let kept, current(), deps.processStart(kept.tool.pid) == .at(kept.tool.started) else { return false }
            let lookUntil = AccountLoginRelayServer.now() + AccountLoginRelayServer.nanoseconds(deps.timing.listenerRetry)
            guard listened(on: kept.port, by: kept.tool, lookingUntil: lookUntil) else { return false }
            guard isOpen() else { return false }
            // The looks above may have taken a while. Whether the attempt is still the current one is asked
            // once more, as the very last thing, so that nothing is confirmed for an attempt given up meanwhile.
            return current()
        }

        private func isOpen() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return !closed
        }

        // MARK: The thread

        func run() {
            let first = first()
            // Only the first connection counts, so nothing is listened for any longer: whatever else connects
            // is never taken, never read and never answered.
            lock.lock()
            Darwin.close(listening)
            listens = false
            lock.broadcast()
            lock.unlock()
            switch first {
            case .taken(let socket): deliver(verdict(on: socket))
            case .failed: deliver(.refused(.linkNotConfirmed))
            case .closed: break
            }
            lock.lock()
            Darwin.close(waker)
            wakes = false
            lock.unlock()
            Darwin.close(woken)
        }

        /// Waits for the first connection, or for `close`.
        private func first() -> First {
            while true {
                var waiting = [pollfd(fd: listening, events: Int16(POLLIN), revents: 0),
                               pollfd(fd: woken, events: Int16(POLLIN), revents: 0)]
                let answer = poll(&waiting, 2, -1)
                if answer < 0 {
                    if errno == EINTR { continue }
                    return .failed
                }
                if waiting[1].revents != 0 { return .closed }
                guard waiting[0].revents != 0 else { continue }
                let socket = accept(listening, nil, nil)
                if socket >= 0 { return .taken(socket) }
                guard errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK || errno == ECONNABORTED else { return .failed }
            }
        }

        /// Reads the connection's one message, checks it and its sender, answers the sender, and closes the
        /// connection. All of it has to fit into the reading time.
        private func verdict(on socket: Int32) -> Verdict {
            defer { Darwin.close(socket) }
            let deadline = AccountLoginRelayServer.now() + AccountLoginRelayServer.nanoseconds(deps.timing.read)
            var on: Int32 = 1
            // The connection never waits by itself, and a sender that is gone ends a send with an error.
            guard fcntl(socket, F_SETFD, FD_CLOEXEC) == 0, fcntl(socket, F_SETFL, O_NONBLOCK) == 0,
                  setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  let bytes = received(from: socket, by: deadline),
                  let tool = awaited(by: deadline)
            else { return .refused(.linkNotConfirmed) }
            let verdict = checked(bytes, from: socket, tool, by: deadline)
            // The one byte that tells the sender its link was taken. A sender that cannot be told is a sender
            // that is gone, and then nothing was taken.
            if case .accepted = verdict, !AccountLoginRelayServer.answered(socket) { return .refused(.linkNotConfirmed) }
            return verdict
        }

        /// Reads exactly one message: four bytes of length, most significant first, that many bytes, and then
        /// the end of the stream. Nil for anything else, when the time is up, and when the relay is closed.
        private func received(from socket: Int32, by deadline: UInt64) -> [UInt8]? {
            let longest = AccountLoginLinkPolicy.maxBytes
            // Room for the longest message and one byte more, so that a byte too many is seen.
            var buffer = [UInt8](repeating: 0, count: 4 + longest + 1)
            var count = 0
            var length: Int?
            while true {
                guard count < buffer.count else { return nil }
                let got = buffer.withUnsafeMutableBytes { recv(socket, $0.baseAddress?.advanced(by: count), $0.count - count, 0) }
                if got == 0 { break }
                if got < 0 {
                    if errno == EINTR { continue }
                    guard errno == EAGAIN || errno == EWOULDBLOCK, readable(socket, by: deadline) else { return nil }
                    continue
                }
                count += got
                if length == nil, count >= 4 {
                    let stated = Int(buffer[0]) << 24 | Int(buffer[1]) << 16 | Int(buffer[2]) << 8 | Int(buffer[3])
                    guard stated >= 1, stated <= longest else { return nil }
                    length = stated
                }
                if let length, count > 4 + length { return nil }
            }
            guard let length, count == 4 + length else { return nil }
            return Array(buffer[4 ..< 4 + length])
        }

        /// Waits until the connection has something to say. False when the time is up or the relay is closed.
        private func readable(_ socket: Int32, by deadline: UInt64) -> Bool {
            while true {
                let moment = AccountLoginRelayServer.now()
                guard moment < deadline else { return false }
                var waiting = [pollfd(fd: socket, events: Int16(POLLIN), revents: 0),
                               pollfd(fd: woken, events: Int16(POLLIN), revents: 0)]
                let answer = poll(&waiting, 2, Int32(min((deadline - moment + 999_999) / 1_000_000, 3_600_000)))
                if answer < 0, errno != EINTR { return false }
                guard answer > 0 else { continue }
                if waiting[1].revents != 0 { return false }
                if waiting[0].revents != 0 { return true }
            }
        }

        /// The tool Ornetic started, waited for until the time is up. Nil when it was never told.
        private func awaited(by deadline: UInt64) -> Tool? {
            lock.lock()
            defer { lock.unlock() }
            while tool == nil, !closed {
                let moment = AccountLoginRelayServer.now()
                guard moment < deadline else { return nil }
                _ = lock.wait(until: Date(timeIntervalSinceNow: Double(deadline - moment) / 1_000_000_000))
            }
            return closed ? nil : tool
        }

        /// The checks, in their order, while the sender is still connected.
        private func checked(_ bytes: [UInt8], from socket: Int32, _ tool: Tool, by deadline: UInt64) -> Verdict {
            let unconfirmed = Verdict.refused(.linkNotConfirmed)
            // The attempt is still the current one and still waiting for its link.
            guard isOpen(), current() else { return unconfirmed }
            // The sender is this user, running the helper and nothing else.
            guard let sender = deps.sender(socket), sender.user == deps.user(), sender.program == helper
            else { return unconfirmed }
            // The sender's parent is the tool Ornetic started, the same process as then, and the sender is in
            // the tool's group.
            guard sender.parent == tool.pid, deps.processStart(tool.pid) == .at(tool.started),
                  sender.group == tool.group
            else { return unconfirmed }
            // The link is one the policy accepts. This alone says that the link itself is unknown.
            guard let link = deps.policy.accept(bytes) else { return .refused(AccountLoginLinkPolicy.refusal) }
            // The port the link names is listened on by the tool itself and by nothing outside its group.
            let start = AccountLoginRelayServer.now()
            let lookUntil = min(start + AccountLoginRelayServer.nanoseconds(deps.timing.listenerRetry), deadline)
            guard listened(on: link.port, by: tool, lookingUntil: lookUntil, deadline: deadline) else { return unconfirmed }
            // The sender is still the process it was.
            guard let again = deps.sender(socket), again == sender else { return unconfirmed }
            guard AccountLoginRelayServer.now() < deadline, isOpen() else { return unconfirmed }
            return .accepted(link, tool)
        }

        /// Whether the port is listened on as it must be. It is only when one look through the table finds
        /// the tool itself listening, and beside it nothing but processes of its group. Until `end` a look
        /// that finds anything else is taken again after a pause: the tool may not listen yet, and a child
        /// that the tool is starting holds the tool's listening socket for an instant, outside the group when
        /// it gets a group of its own. What still does not fit at `end` is refused. The look at the other
        /// loopback address follows once, with what is left until `deadline` and no more than its own limit.
        private func listened(on port: Int, by tool: Tool, lookingUntil end: UInt64, deadline: UInt64 = .max) -> Bool {
            while !AccountLoginRelayServer.fits(deps.listeners(port), tool: tool) {
                guard paused(until: end) else { return false }
            }
            let moment = AccountLoginRelayServer.now()
            guard moment < deadline else { return false }
            let left = Double(deadline - moment) / 1_000_000_000
            return deps.otherLoopback(port, min(deps.timing.otherLoopback, left)) == .nothing
        }

        /// Waits one pause, or up to `end` when that comes first. False when `end` has come, and when the
        /// relay is closed.
        private func paused(until end: UInt64) -> Bool {
            let moment = AccountLoginRelayServer.now()
            guard moment < end else { return false }
            let pause = max(AccountLoginRelayServer.nanoseconds(deps.timing.listenerPause), 1_000_000)
            let until = Date(timeIntervalSinceNow: Double(min(pause, end - moment)) / 1_000_000_000)
            lock.lock()
            defer { lock.unlock() }
            while !closed, lock.wait(until: until) {}
            return !closed
        }

        /// Hands the outcome on: once, and never once the relay is closed.
        private func deliver(_ verdict: Verdict) {
            lock.lock()
            guard !closed, !delivered else {
                lock.unlock()
                return
            }
            delivered = true
            let outcome: Outcome
            switch verdict {
            case .accepted(let link, let tool):
                accepted = Accepted(port: link.port, tool: tool)
                outcome = .link(link)
            case .refused(let failure):
                outcome = .refused(failure)
            }
            delivering = pthread_self()
            lock.unlock()
            result(outcome)
            lock.lock()
            delivering = nil
            lock.broadcast()
            lock.unlock()
        }
    }

    /// Sends the one byte of answer. False when it could not be sent.
    private static func answered(_ socket: Int32) -> Bool {
        var byte = answer
        while true {
            let sent = send(socket, &byte, 1, 0)
            if sent == 1 { return true }
            guard sent < 0, errno == EINTR else { return false }
        }
    }
}

/// An outcome shows which kind it is and nothing of the link.
extension AccountLoginRelayServer.Outcome: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        switch self {
        case .link: "link (not shown)"
        case .refused(let failure): "refused (\(failure.rawValue))"
        }
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: nil) }
}
