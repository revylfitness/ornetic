import Darwin
import Darwin.membership
import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// The link relay: the helper a login's tool opens its link with, and the server in Ornetic that takes the link
/// from it and accepts it only after checking who sent it and what it is.
///
/// No real tool and no browser is run. Where the real helper runs, the test process stands for the tool: it
/// starts the helper, is told to the relay with its own process id, group and start time, and listens itself on
/// the port the link names, so the real look at the sender and the real look through the process table decide.
/// Everything else is scripted through the relay's dependencies. Folders are temporary and removed again, ports
/// are picked by the system, and tests end only children they started.
@Suite struct AccountLoginRelayTests {
    typealias Server = AccountLoginRelayServer
    typealias Outcome = AccountLoginRelayServer.Outcome
    typealias StandIn = AccountLoginRelayStandIn

    static let limit: TimeInterval = 10
    static let policy = AccountLoginLinkPolicy.claudeCode_2_1_348

    // MARK: Small tools

    /// Seconds on a clock that only moves forward.
    static func clock() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000 }

    static func waitUntil(_ limit: TimeInterval = limit, _ done: () -> Bool) -> Bool {
        let end = clock() + limit
        while !done() {
            if clock() >= end { return false }
            usleep(5_000)
        }
        return true
    }

    /// A value that several threads may read and change.
    final class Kept<T: Sendable>: @unchecked Sendable {   // `value` is touched only while holding `lock`
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func get() -> T { lock.withLock { value } }
        func change(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
        func take<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
    }

    /// A folder of its own with a short path, so that a socket's path fits below it: in the temporary folder
    /// when that is short enough, and otherwise, or when `short` is asked for, in the system's.
    static func scratch(short: Bool = false) throws -> URL {
        let temporary = FileManager.default.temporaryDirectory.path
        let parent = short || temporary.utf8.count > 55 ? "/private/tmp" : temporary
        var name = Array((parent + "/olr-XXXXXX").utf8CString)
        try #require(name.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress) } != nil)
        return URL(fileURLWithPath: String(decoding: name.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self),
                   isDirectory: true)
    }

    static func discard(_ url: URL) { try? FileManager.default.removeItem(at: url) }

    static func mode(_ path: String) -> mode_t? {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode : nil
    }

    static func exists(_ url: URL) -> Bool { mode(url.path) != nil }

    static func names(in url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? ["(unreadable)"]).sorted()
    }

    /// A file that can be run, standing for a program.
    static func makeProgram(_ url: URL) throws {
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
        try #require(chmod(url.path, 0o755) == 0)
    }

    /// Lets this user make folders in a folder and nothing else, and passes that on to every folder made in
    /// it: a rule on the folder that denies adding files, which the system hands down to new folders. False
    /// when the rule could not be set.
    static func forbidFiles(in folder: String) -> Bool {
        var rules: acl_t? = acl_init(1)
        guard rules != nil else { return false }
        defer { if let rules { acl_free(UnsafeMutableRawPointer(rules)) } }
        var who = [UInt8](repeating: 0, count: 16)
        var entry: acl_entry_t?
        var rights: acl_permset_t?
        var flags: acl_flagset_t?
        guard mbr_uid_to_uuid(getuid(), &who) == 0,
              acl_create_entry(&rules, &entry) == 0, let entry,
              acl_set_tag_type(entry, ACL_EXTENDED_DENY) == 0,
              acl_set_qualifier(entry, who) == 0,
              acl_get_permset(entry, &rights) == 0, let rights,
              acl_add_perm(rights, ACL_ADD_FILE) == 0,
              acl_set_permset(entry, rights) == 0,
              acl_get_flagset_np(UnsafeMutableRawPointer(entry), &flags) == 0, let flags,
              acl_add_flag_np(flags, ACL_ENTRY_DIRECTORY_INHERIT) == 0,
              acl_set_flagset_np(UnsafeMutableRawPointer(entry), flags) == 0
        else { return false }
        return acl_set_file(folder, ACL_TYPE_EXTENDED, rules) == 0
    }

    /// The helper as the build made it. A helper that was not built fails the test.
    static func built() throws -> URL {
        let checkout = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let helper = checkout.appendingPathComponent(".build/debug/OrneticLinkRelay")
        try #require(Server.isProgram(Server.realPath(helper.path) ?? ""), "the helper is built with the tests")
        return helper
    }

    /// The test process, as the tool a relay is told.
    static func me() throws -> Server.Tool {
        let row = try #require(Server.row(getpid()))
        return Server.Tool(pid: getpid(), group: getpgrp(), started: row.started)
    }

    /// Opens a relay, and fails the test when it does not open.
    static func opened(_ dependencies: Server.Dependencies, current: @escaping @Sendable () -> Bool = { true },
                       result: @escaping @Sendable (Outcome) -> Void = { _ in }) throws -> Server {
        let server = Server.open(dependencies, current: current, result: result)
        return try #require(server)
    }

    /// Opens through the shape a login holds, and fails the test when nothing opens.
    static func opened(_ opener: AccountLoginRelay.Opener, current: @escaping @Sendable () -> Bool = { true },
                       result: @escaping @Sendable (Outcome) -> Void = { _ in }) throws -> AccountLoginRelay {
        let relay = opener(current, result)
        return try #require(relay)
    }

    /// A link of the recorded shape that names this port.
    static func link(port: Int) -> String {
        AccountLoginLinkPolicyTests.link(AccountLoginLinkPolicyTests.parts(port: String(port)))
    }

    /// A message as the helper sends it: four bytes of length, most significant first, and the bytes.
    static func framed(_ bytes: [UInt8], stating length: Int? = nil) -> [UInt8] {
        let stated = length ?? bytes.count
        return [UInt8(truncatingIfNeeded: stated >> 24), UInt8(truncatingIfNeeded: stated >> 16),
                UInt8(truncatingIfNeeded: stated >> 8), UInt8(truncatingIfNeeded: stated)] + bytes
    }

    static func framed(_ text: String) -> [UInt8] { framed(Array(text.utf8)) }

    // MARK: Sockets of the test's own

    static func local(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    /// Makes a socket of the test's own safe to use: a closed other side gives an error and no signal, and
    /// no child gets the socket.
    static func tame(_ socket: Int32) {
        var on: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(socket, F_SETFD, FD_CLOEXEC)
    }

    /// Reads what arrives on a socket up to its end, or until the time is up.
    static func received(_ socket: Int32, within limit: TimeInterval) -> (bytes: [UInt8], ended: Bool) {
        var bytes: [UInt8] = []
        var piece = [UInt8](repeating: 0, count: 8192)
        let end = clock() + limit
        while true {
            let left = end - clock()
            guard left > 0 else { return (bytes, false) }
            var waiting = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, Int32(left * 1000) + 1) > 0 else { continue }
            let got = recv(socket, &piece, piece.count, 0)
            if got > 0 {
                bytes.append(contentsOf: piece[0 ..< got])
            } else if got == 0 {
                return (bytes, true)
            } else if errno != EINTR, errno != EAGAIN {
                return (bytes, false)
            }
        }
    }

    /// One connection to a relay's socket, made by the test process.
    final class Client {
        enum Answer: Equatable {
            case byte(UInt8)
            /// The other side closed without a byte.
            case closed
            /// Nothing came in the time.
            case nothing
        }

        private var socket: Int32

        init?(_ path: String) {
            guard var address = AccountLoginRelayTests.local(path) else { return nil }
            let made = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard made >= 0 else { return nil }
            AccountLoginRelayTests.tame(made)
            let answer = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(made, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard answer == 0 else {
                Darwin.close(made)
                return nil
            }
            socket = made
        }

        @discardableResult
        func send(_ bytes: [UInt8]) -> Bool {
            var sent = 0
            while sent < bytes.count {
                let taken = bytes.withUnsafeBytes { Darwin.send(socket, $0.baseAddress! + sent, bytes.count - sent, 0) }
                if taken > 0 { sent += taken } else if errno != EINTR { return false }
            }
            return true
        }

        /// Says that nothing more follows.
        func finish() { shutdown(socket, SHUT_WR) }

        func answer(within limit: TimeInterval = AccountLoginRelayTests.limit) -> Answer {
            let end = AccountLoginRelayTests.clock() + limit
            while true {
                let left = end - AccountLoginRelayTests.clock()
                guard left > 0 else { return .nothing }
                var waiting = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
                guard poll(&waiting, 1, Int32(left * 1000) + 1) > 0 else { continue }
                var byte: UInt8 = 0
                let got = recv(socket, &byte, 1, 0)
                if got == 1 { return .byte(byte) }
                if got == 0 || (errno != EINTR && errno != EAGAIN) { return .closed }
            }
        }

        func close() {
            if socket >= 0 { Darwin.close(socket) }
            socket = -1
        }

        deinit { close() }
    }

    /// A local socket the test itself listens on, in the place of a relay, to see what the helper does.
    final class Post {
        let path: String
        private var socket: Int32

        init?(_ path: String) {
            guard var address = AccountLoginRelayTests.local(path) else { return nil }
            let made = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard made >= 0 else { return nil }
            AccountLoginRelayTests.tame(made)
            let answer = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(made, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard answer == 0, listen(made, 8) == 0 else {
                Darwin.close(made)
                return nil
            }
            self.path = path
            socket = made
        }

        /// The next connection, or nil when none comes in the time.
        func taken(within limit: TimeInterval = AccountLoginRelayTests.limit) -> Int32? {
            var waiting = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, Int32(limit * 1000)) > 0 else { return nil }
            let connection = accept(socket, nil, nil)
            guard connection >= 0 else { return nil }
            AccountLoginRelayTests.tame(connection)
            return connection
        }

        func close() {
            if socket >= 0 { Darwin.close(socket) }
            socket = -1
        }

        deinit { close() }
    }

    /// A TCP socket bound to an address, listening or only holding its port. Port 0 lets the system pick.
    static func tcp(_ address: String, port: Int = 0, listening: Bool, onlySix: Bool = true) -> (socket: Int32, port: Int)? {
        let six = address.contains(":")
        let socket = Darwin.socket(six ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { return nil }
        _ = fcntl(socket, F_SETFD, FD_CLOEXEC)
        var bound: Int32 = -1
        var number = 0
        if six {
            var only: Int32 = onlySix ? 1 : 0
            setsockopt(socket, IPPROTO_IPV6, IPV6_V6ONLY, &only, socklen_t(MemoryLayout<Int32>.size))
            var name = sockaddr_in6()
            var size = socklen_t(MemoryLayout<sockaddr_in6>.size)
            name.sin6_len = UInt8(size)
            name.sin6_family = sa_family_t(AF_INET6)
            name.sin6_port = in_port_t(port).bigEndian
            if inet_pton(AF_INET6, address, &name.sin6_addr) == 1 {
                bound = withUnsafeMutablePointer(to: &name) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer -> Int32 in
                        guard bind(socket, pointer, size) == 0 else { return -1 }
                        return getsockname(socket, pointer, &size)
                    }
                }
                number = Int(in_port_t(bigEndian: name.sin6_port))
            }
        } else {
            var name = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            name.sin_len = UInt8(size)
            name.sin_family = sa_family_t(AF_INET)
            name.sin_port = in_port_t(port).bigEndian
            if inet_pton(AF_INET, address, &name.sin_addr) == 1 {
                bound = withUnsafeMutablePointer(to: &name) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer -> Int32 in
                        guard bind(socket, pointer, size) == 0 else { return -1 }
                        return getsockname(socket, pointer, &size)
                    }
                }
                number = Int(in_port_t(bigEndian: name.sin_port))
            }
        }
        guard bound == 0, !listening || listen(socket, 8) == 0 else {
            Darwin.close(socket)
            return nil
        }
        return (socket, number)
    }

    /// A port the system picked, on which the test process listens at 127.0.0.1 as a tool does. Nothing is
    /// bound to the number at ::1: a socket that only held the number there would leave a try at it without
    /// any answer, which a relay reads as not being able to tell.
    final class Port {
        let number: Int
        let listening: Int32
        private var open = true

        init() throws {
            let four = try #require(AccountLoginRelayTests.tcp("127.0.0.1", listening: true))
            number = four.port
            listening = four.socket
        }

        /// Stops listening and lets the number go.
        func stop() {
            guard open else { return }
            open = false
            Darwin.close(listening)
        }

        deinit { stop() }
    }

    /// A socket at ::1, listening or only holding its number, on a number the test also holds at 127.0.0.1
    /// without listening. No port of another test can get that number meanwhile, so what stands at ::1 here
    /// is never met by a test that expects nothing there.
    final class OtherLoopback {
        let number: Int
        let socket: Int32
        private let held: Int32
        private var open = true

        init(listening: Bool) throws {
            var found: (number: Int, socket: Int32, held: Int32)?
            for _ in 0 ..< 32 where found == nil {
                guard let four = AccountLoginRelayTests.tcp("127.0.0.1", listening: false) else { continue }
                if let six = AccountLoginRelayTests.tcp("::1", port: four.port, listening: listening) {
                    found = (four.port, six.socket, four.socket)
                } else {
                    Darwin.close(four.socket)
                }
            }
            let made = try #require(found)
            number = made.number
            socket = made.socket
            held = made.held
        }

        func stop() {
            guard open else { return }
            open = false
            Darwin.close(socket)
            Darwin.close(held)
        }

        deinit { stop() }
    }

    // MARK: Children of the test's own

    /// How a child ended and what it left on its two streams.
    struct Ran {
        /// The status the system gave, or nil when the child had to be ended by the test.
        let status: Int32?
        let out: [UInt8]
        let err: [UInt8]
        /// From its start to its end.
        let seconds: Double

        /// Ended by itself with status 0 and with nothing on either stream.
        var quiet: Bool {
            guard let status else { return false }
            return status & 0x7f == 0 && (status >> 8) & 0xff == 0 && out.isEmpty && err.isEmpty
        }
    }

    /// A child the test started, with both of its streams kept. It gets no open file of the test's but the
    /// ones named, and every signal as it is by default.
    final class Spawned {
        let pid: pid_t
        private let began = AccountLoginRelayTests.clock()
        private var streams: [Int32]
        private var running = true

        /// `inside` is the folder the child starts in, when that is not to be the test's own.
        init?(_ program: String, _ arguments: [String] = [], environment: [String: String] = [:],
              ownGroup: Bool = false, inheriting: [Int32] = [], inside: String? = nil) {
            var out: [Int32] = [-1, -1]
            var err: [Int32] = [-1, -1]
            guard pipe(&out) == 0 else { return nil }
            guard pipe(&err) == 0 else {
                Darwin.close(out[0])
                Darwin.close(out[1])
                return nil
            }
            for end in out + err { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_adddup2(&actions, out[1], 1)
            posix_spawn_file_actions_adddup2(&actions, err[1], 2)
            for kept in inheriting { posix_spawn_file_actions_addinherit_np(&actions, kept) }
            if let inside { posix_spawn_file_actions_addchdir_np(&actions, inside) }
            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            var flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
            if ownGroup {
                flags |= POSIX_SPAWN_SETPGROUP
                posix_spawnattr_setpgroup(&attributes, 0)
            }
            var every = sigset_t()
            var none = sigset_t()
            sigfillset(&every)
            sigemptyset(&none)
            posix_spawnattr_setsigdefault(&attributes, &every)
            posix_spawnattr_setsigmask(&attributes, &none)
            posix_spawnattr_setflags(&attributes, Int16(flags))
            let argv: [UnsafeMutablePointer<CChar>?] = ([program] + arguments).map { strdup($0) } + [nil]
            let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup($0.key + "=" + $0.value) } + [nil]
            defer { for text in argv + envp { free(text) } }
            var child: pid_t = 0
            let answer = posix_spawn(&child, program, &actions, &attributes, argv, envp)
            Darwin.close(out[1])
            Darwin.close(err[1])
            guard answer == 0 else {
                Darwin.close(out[0])
                Darwin.close(err[0])
                return nil
            }
            pid = child
            streams = [out[0], err[0]]
        }

        /// Waits for the child to end by itself, keeping what it writes. A child that is still there when the
        /// time is up is ended, as this test started it.
        func finish(_ limit: TimeInterval = AccountLoginRelayTests.limit) -> Ran {
            let end = AccountLoginRelayTests.clock() + limit
            var kept: [[UInt8]] = [[], []]
            var piece = [UInt8](repeating: 0, count: 4096)
            while streams.contains(where: { $0 >= 0 }), AccountLoginRelayTests.clock() < end {
                var waiting = streams.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
                guard poll(&waiting, 2, 50) > 0 else { continue }
                for index in 0 ..< 2 where streams[index] >= 0 && waiting[index].revents != 0 {
                    let got = read(streams[index], &piece, piece.count)
                    if got > 0 {
                        kept[index].append(contentsOf: piece[0 ..< got])
                    } else if got == 0 || (errno != EINTR && errno != EAGAIN) {
                        Darwin.close(streams[index])
                        streams[index] = -1
                    }
                }
            }
            var status: Int32 = 0
            var ended = false
            while running {
                let got = waitpid(pid, &status, WNOHANG)
                if got == pid {
                    ended = true
                    running = false
                } else if got < 0, errno != EINTR {
                    // Somebody else has taken the child's status already; there is nothing left to end.
                    running = false
                } else if AccountLoginRelayTests.clock() >= end {
                    break
                } else {
                    usleep(2_000)
                }
            }
            let seconds = AccountLoginRelayTests.clock() - began
            stop()
            return Ran(status: ended ? status : nil, out: kept[0], err: kept[1], seconds: seconds)
        }

        /// Ends the child, when it is still there, and lets go of its streams.
        func stop() {
            if running {
                kill(pid, SIGKILL)
                var status: Int32 = 0
                while waitpid(pid, &status, 0) < 0, errno == EINTR {}
                running = false
            }
            for stream in streams where stream >= 0 { Darwin.close(stream) }
            streams = [-1, -1]
        }

        deinit { stop() }
    }

    // MARK: A scripted relay

    /// The values of a made-up tool, its helper and its listener, for the scripted looks.
    enum Fake {
        static let tool = Server.Tool(pid: 1_999_999_001, group: 1_999_999_001, started: 1_700_000_000_000_000)
        static let port = 54_321
        /// Stands for the helper's real path, which a trial only knows once its folder is made.
        static let theHelper = "(the helper)"

        static func sender(pid: pid_t = 1_999_999_002, user: uid_t = getuid(), program: String = theHelper,
                           parent: pid_t = tool.pid, group: pid_t = tool.group,
                           started: UInt64 = 1_700_000_000_500_000) -> Server.Sender {
            Server.Sender(pid: pid, user: user, program: program, parent: parent, group: group, started: started)
        }

        static func listener(pid: pid_t = tool.pid, group: pid_t? = tool.group, ipv4: Bool = true,
                             address: [UInt8] = [127, 0, 0, 1]) -> Server.Listener {
            Server.Listener(pid: pid, group: group, ipv4: ipv4, address: address)
        }
    }

    /// What the scripted looks answer, and the order they were taken in. Without a change everything is as a
    /// good login has it. Lists are answered in order, and their last entry stays.
    final class Script: Sendable {
        let asked = Kept<[String]>([])
        let ports = Kept<[Int]>([])
        let current = Kept(true)
        let user = Kept<uid_t>(getuid())
        let senders = Kept<[Server.Sender?]>([Fake.sender()])
        let start = Kept<AccountLoginLock.ProcessStart>(.at(Fake.tool.started))
        let listeners = Kept<[[Server.Listener]?]>([[Fake.listener()]])
        let other = Kept<Server.Loopback>(.nothing)
        let helper = Kept("")

        func note(_ what: String) { asked.change { $0.append(what) } }
        func count(_ what: String) -> Int { asked.get().filter { $0 == what }.count }
        /// The looks in their order, with looks through the table that follow one another counted as one.
        var order: [String] {
            asked.get().reduce(into: []) { if $1 != "listeners" || $0.last != "listeners" { $0.append($1) } }
        }

        func dependencies(helper: URL?, temporary: URL, timing: Server.Timing) -> Server.Dependencies {
            Server.Dependencies(
                helper: helper, temporary: { temporary }, policy: AccountLoginRelayTests.policy, timing: timing,
                user: {
                    self.note("user")
                    return self.user.get()
                },
                sender: { _ in
                    self.note("sender")
                    let next = self.senders.take { $0.count > 1 ? $0.removeFirst() : $0.first ?? nil }
                    guard var sender = next else { return nil }
                    if sender.program == Fake.theHelper { sender.program = self.helper.get() }
                    return sender
                },
                processStart: { pid in
                    self.note("start")
                    return pid == Fake.tool.pid ? self.start.get() : .noProcess
                },
                listeners: { port in
                    self.note("listeners")
                    self.ports.change { $0.append(port) }
                    return self.listeners.take { $0.count > 1 ? $0.removeFirst() : $0.first ?? nil }
                },
                otherLoopback: { port, _ in
                    self.note("other")
                    self.ports.change { $0.append(port) }
                    return self.other.get()
                })
        }
    }

    /// One relay with scripted looks, in a folder of its own, and what it delivered.
    struct Trial {
        let root: URL
        /// The real path of the file that stands for the helper.
        let helper: String
        let script: Script
        let server: Server
        let outcomes: Kept<[Outcome]>

        /// A whole message with a link the policy accepts.
        var good: [UInt8] { AccountLoginRelayTests.framed(AccountLoginRelayTests.link(port: Fake.port)) }
        /// What a relay delivers for that message when it accepts it.
        var accepted: [Outcome] {
            AccountLoginRelayTests.policy.accept(Array(AccountLoginRelayTests.link(port: Fake.port).utf8)).map { [.link($0)] } ?? []
        }
    }

    /// Opens a relay with scripted looks, runs `body`, and takes everything away again.
    static func withTrial(_ timing: Server.Timing = Server.Timing(), script: Script = Script(), tell: Bool = true,
                          adjust: (inout Server.Dependencies) -> Void = { _ in },
                          delivered: @escaping @Sendable (Outcome) -> Void = { _ in },
                          _ body: (Trial) throws -> Void) throws {
        let root = try scratch()
        defer { discard(root) }
        let helper = root.appendingPathComponent("Helper")
        try makeProgram(helper)
        let real = try #require(Server.realPath(helper.path))
        script.helper.change { $0 = real }
        var dependencies = script.dependencies(helper: helper, temporary: root, timing: timing)
        adjust(&dependencies)
        let outcomes = Kept<[Outcome]>([])
        let opened = Server.open(dependencies, current: {
            script.note("current")
            return script.current.get()
        }, result: { outcome in
            outcomes.change { $0.append(outcome) }
            delivered(outcome)
        })
        let server = try #require(opened)
        defer { _ = server.removeFolder() }
        if tell { server.tool(Fake.tool) }
        try body(Trial(root: root, helper: real, script: script, server: server, outcomes: outcomes))
    }

    /// Sends one message as the test process, says that nothing follows, and gives what the relay delivered
    /// and what it answered the sender.
    static func exchange(_ trial: Trial, _ message: [UInt8]) throws -> (outcomes: [Outcome], answer: Client.Answer) {
        let client = try #require(Client(trial.server.relay.socket))
        defer { client.close() }
        client.send(message)
        client.finish()
        #expect(waitUntil { !trial.outcomes.get().isEmpty })
        return (trial.outcomes.get(), client.answer())
    }

    static let unconfirmed: [Outcome] = [.refused(.linkNotConfirmed)]
    static let unknown: [Outcome] = [.refused(.unknownLink)]

    // MARK: The real helper and the real looks

    /// Starts the real helper the way a tool does: through the link in the attempt's folder, with the one
    /// variable that names the socket.
    static func helper(of server: Server, _ arguments: [String], ownGroup: Bool = false) throws -> Spawned {
        try #require(Spawned(server.relay.browser, arguments, environment: ["ORNETIC_LOGIN_SOCKET": server.relay.socket],
                             ownGroup: ownGroup))
    }

    @Test func aLinkFromTheRealHelperIsAcceptedOnceAndAnswered() throws {
        let built = try Self.built()
        let me = try Self.me()
        let root = try Self.scratch()
        defer { Self.discard(root) }
        let port = try Port()
        var dependencies = Server.Dependencies.live(helper: built, policy: Self.policy)
        dependencies.temporary = { root }
        // Room for a busy Mac: a look that succeeds ends at once, so the longer limits cost nothing.
        dependencies.timing.listenerRetry = 4
        dependencies.timing.otherLoopback = 4
        // While the port is looked for, the helper has to be there still: it stays until it is answered.
        let child = Kept<pid_t>(0)
        let there = Kept<[Bool]>([])
        let look = dependencies.listeners
        dependencies.listeners = { number in
            var status: Int32 = 0
            let pid = child.get()
            there.change { $0.append(pid > 0 && waitpid(pid, &status, WNOHANG) == 0) }
            return look(number)
        }
        let outcomes = Kept<[Outcome]>([])
        let server = try Self.opened(dependencies, result: { outcome in
            outcomes.change { $0.append(outcome) }
        })
        defer { _ = server.removeFolder() }
        #expect(!server.confirm(), "nothing is accepted yet")

        let text = Self.link(port: port.number)
        let helper = try Self.helper(of: server, [text])
        child.change { $0 = helper.pid }
        server.tool(me)
        let ran = helper.finish()
        #expect(ran.quiet, "status \(String(describing: ran.status)), \(ran.out.count) and \(ran.err.count) bytes written")
        #expect(Self.waitUntil { !outcomes.get().isEmpty })
        let link = try #require(Self.policy.accept(Array(text.utf8)))
        #expect(outcomes.get() == [.link(link)])
        // One look as a rule, and another when a child that some other test is starting held the port for an
        // instant at the first.
        #expect(!there.get().isEmpty && there.get().allSatisfy { $0 }, "the helper was there while the port was looked for")
        if case .link(let got)? = outcomes.get().first {
            #expect(got.port == port.number && got.handOver()?.absoluteString == text, "the bytes as they were sent")
        }

        // The second check, with the real looks: the test process is the live tool and still listens.
        #expect(server.confirm())
        // A child that another test is starting may hold the port for an instant after the test let it go.
        port.stop()
        #expect(Self.shows(port.number, []), "the port is let go")
        #expect(!server.confirm(), "nothing listens on the port any more")
        usleep(100_000)
        #expect(outcomes.get().count == 1)
    }

    @Test func theRealHelperSendsALinkThePolicyDoesNotKnow() throws {
        let built = try Self.built()
        let root = try Self.scratch()
        defer { Self.discard(root) }
        var dependencies = Server.Dependencies.live(helper: built, policy: Self.policy)
        dependencies.temporary = { root }
        let outcomes = Kept<[Outcome]>([])
        let server = try Self.opened(dependencies, result: { outcome in
            outcomes.change { $0.append(outcome) }
        })
        defer { _ = server.removeFolder() }
        let helper = try Self.helper(of: server, ["https://example.invalid/somewhere"])
        server.tool(try Self.me())
        #expect(helper.finish().quiet)
        #expect(Self.waitUntil { !outcomes.get().isEmpty })
        #expect(outcomes.get() == Self.unknown)
        #expect(!server.confirm())
    }

    /// Runs one sender against a relay with the real looks, with the test process as the tool that listens,
    /// and gives what the relay delivered.
    static func realRun(listening: Bool = true, _ send: (Server, String) throws -> Void) throws -> [Outcome] {
        let built = try built()
        let root = try scratch()
        defer { discard(root) }
        let port = try Port()
        if !listening {
            // A child that another test is starting may hold the port for an instant after the test let it go.
            port.stop()
            #expect(shows(port.number, []), "the port is let go")
        }
        var dependencies = Server.Dependencies.live(helper: built, policy: policy)
        dependencies.temporary = { root }
        // A port that nothing listens on is looked for until the time for that is over, so it is kept short.
        if !listening { dependencies.timing.listenerRetry = 0.2 }
        // The try at the other loopback address ends at once when nothing answers; the room is for a busy Mac.
        dependencies.timing.otherLoopback = 4
        let outcomes = Kept<[Outcome]>([])
        let server = try Self.opened(dependencies, result: { outcome in
            outcomes.change { $0.append(outcome) }
        })
        defer { _ = server.removeFolder() }
        server.tool(try me())
        try send(server, link(port: port.number))
        #expect(waitUntil { !outcomes.get().isEmpty })
        return outcomes.get()
    }

    @Test func aSenderThatIsNotTheHelperIsRefused() throws {
        // The test process itself, with a link that is right in every way.
        let own = try Self.realRun { server, text in
            let client = try #require(Client(server.relay.socket))
            client.send(Self.framed(text))
            client.finish()
            #expect(client.answer() == .closed, "a sender that is refused is not answered")
        }
        #expect(own == Self.unconfirmed)

        // The helper's own program, run from a copy that lies somewhere else.
        let copies = try Self.scratch()
        defer { Self.discard(copies) }
        let copy = copies.appendingPathComponent("OrneticLinkRelay")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: try #require(Server.realPath(try Self.built().path))), to: copy)
        let copied = try Self.realRun { server, text in
            let helper = try #require(Spawned(copy.path, [text], environment: ["ORNETIC_LOGIN_SOCKET": server.relay.socket]))
            #expect(helper.finish().quiet)
        }
        #expect(copied == Self.unconfirmed)
    }

    @Test func theRealHelperIsRefusedUnlessTheToolItselfStartedItInItsGroup() throws {
        // Started by a shell the test started: the helper's parent is the shell and not the tool.
        let throughShell = try Self.realRun { server, text in
            let shell = try #require(Spawned("/bin/sh", ["-c", "\"$1\" \"$2\"; exit 0", "sh", server.relay.browser, text],
                                             environment: ["ORNETIC_LOGIN_SOCKET": server.relay.socket]))
            #expect(shell.finish().quiet)
        }
        #expect(throughShell == Self.unconfirmed)

        // Started by the tool, but into a group of its own.
        let otherGroup = try Self.realRun { server, text in
            let ran = try Self.helper(of: server, [text], ownGroup: true).finish()
            #expect(ran.quiet)
        }
        #expect(otherGroup == Self.unconfirmed)

        // Started as it should be, while the tool does not listen on the port the link names.
        let noListener = try Self.realRun(listening: false) { server, text in
            let ran = try Self.helper(of: server, [text]).finish()
            #expect(ran.quiet)
        }
        #expect(noListener == Self.unconfirmed)

        // And the same start with the tool listening is accepted, so the refusals above are the checks' own.
        let accepted = try Self.realRun { server, text in
            let ran = try Self.helper(of: server, [text]).finish()
            #expect(ran.quiet)
        }
        #expect(accepted.count == 1)
        if case .link? = accepted.first {} else { Issue.record("a right start was refused: \(accepted)") }
    }

    @Test func aPortThatOnlyAChildOfTheToolHoldsIsRefusedByTheRealLooks() throws {
        // The real helper and the real looks, with the test process as the tool. A program the tool started,
        // in the tool's group, holds the listener alone, as a program would that listens for itself and then
        // has a link sent that names its own port.
        let built = try Self.built()
        let root = try Self.scratch()
        defer { Self.discard(root) }
        var dependencies = Server.Dependencies.live(helper: built, policy: Self.policy)
        dependencies.temporary = { root }
        // The try at the other loopback address is not what is shown here, and on a busy Mac it can take
        // longer than its limit, so it is answered at once: nothing is there.
        dependencies.otherLoopback = { _, _ in .nothing }
        // A port the tool does not hold is looked at until the time for that is over, so that time is short
        // where a refusal is all that is awaited.
        var brief = dependencies
        brief.timing.listenerRetry = 0.3
        // Where the tool has to be found holding the port the looks get longer: other tests start programs all
        // the while, and each of those holds the tool's listening socket for an instant.
        var patient = dependencies
        patient.timing.listenerRetry = 3
        // Hands the test's listening socket to a child in the test's group, and lets the test's own go.
        func handedToAChild(_ port: Port) throws -> Spawned {
            let holder = try #require(Spawned("/bin/sleep", ["30"], inheriting: [port.listening]))
            port.stop()
            var found: [Server.Listener] = []
            let alone = Self.waitUntil {
                found = Server.tableListeners(on: port.number) ?? []
                return found.map { $0.pid } == [holder.pid]
            }
            #expect(alone, "the child holds the port alone: \(found)")
            #expect(found.first?.group == getpgrp(), "in the tool's group")
            return holder
        }

        // At the first check: the link names the port that only the child holds.
        let first = try Port()
        let holder = try handedToAChild(first)
        defer { holder.stop() }
        let refused = Kept<[Outcome]>([])
        let server = try Self.opened(brief, result: { outcome in
            refused.change { $0.append(outcome) }
        })
        defer { _ = server.removeFolder() }
        server.tool(try Self.me())
        let unanswered = try Self.helper(of: server, [Self.link(port: first.number)]).finish()
        #expect(unanswered.quiet)
        #expect(Self.waitUntil { !refused.get().isEmpty })
        #expect(refused.get() == Self.unconfirmed)
        #expect(!server.confirm())

        // At the second check: the link is accepted while the tool listens, and then the tool's listener goes
        // to a child and the tool's own is let go. The last look lasts as long as the looks are given.
        let second = try Port()
        let accepted = Kept<[Outcome]>([])
        let later = try Self.opened(patient, result: { outcome in
            accepted.change { $0.append(outcome) }
        })
        defer { _ = later.removeFolder() }
        later.tool(try Self.me())
        let answered = try Self.helper(of: later, [Self.link(port: second.number)]).finish()
        #expect(answered.quiet)
        #expect(Self.waitUntil { !accepted.get().isEmpty })
        if case .link? = accepted.get().first {} else { Issue.record("a right start was refused: \(accepted.get())") }
        #expect(later.confirm(), "the tool itself listens")
        let heir = try handedToAChild(second)
        defer { heir.stop() }
        #expect(!later.confirm(), "only a child of the tool holds the port now")
        #expect(accepted.get().count == 1)
    }

    @Test func theOtherLoopbackIsReallyTriedBeforeALinkIsAccepted() throws {
        let real: (inout Server.Dependencies) -> Void = { $0.otherLoopback = { Server.connectedLoopback(port: $0, within: $1) } }
        // The table shows the tool's listener alone, and yet something answers on the same port at ::1.
        let six = try OtherLoopback(listening: true)
        defer { six.stop() }
        try Self.withTrial(adjust: real) { trial in
            let got = try Self.exchange(trial, Self.framed(Self.link(port: six.number)))
            #expect(got.outcomes == Self.unconfirmed && got.answer == .closed)
            #expect(!trial.server.confirm())
        }
        // Something holds the number there and does not answer at all: that cannot be told from something
        // that listens, and is refused when the short time for the try is over.
        let silent = try OtherLoopback(listening: false)
        defer { silent.stop() }
        var timing = Server.Timing()
        timing.otherLoopback = 0.2
        try Self.withTrial(timing, adjust: real) { trial in
            let began = Self.clock()
            let got = try Self.exchange(trial, Self.framed(Self.link(port: silent.number)))
            #expect(got.outcomes == Self.unconfirmed && got.answer == .closed)
            #expect(Self.clock() - began >= 0.15, "the try was given its time")
        }
        // With nothing at all on the number there, the same kind of link is accepted. A number nothing holds
        // says so at once on a quiet Mac; on a busy one that was seen to take longer than the usual limit of
        // the try, so the try gets a long one here.
        let port = try Port()
        defer { port.stop() }
        let quiet = Self.link(port: port.number)
        try Self.withTrial(Server.Timing(read: 20, otherLoopback: 8), adjust: real) { trial in
            let got = try Self.exchange(trial, Self.framed(quiet))
            #expect(got.outcomes == Self.policy.accept(Array(quiet.utf8)).map { [.link($0)] })
            #expect(got.answer == .byte(Server.answer))
            #expect(trial.server.confirm(), "and the second check tries there again")
            #expect(trial.script.ports.get().allSatisfy { $0 == port.number })
        }
    }

    // MARK: The helper by itself

    /// Runs the built helper against a socket of the test's own, started in the folder `inside` when one is
    /// named.
    static func helper(_ arguments: [String], socket: String?, more: [String: String] = [:],
                       inside: String? = nil) throws -> Spawned {
        var environment = more
        if let socket { environment["ORNETIC_LOGIN_SOCKET"] = socket }
        return try #require(Spawned(try built().path, arguments, environment: environment, inside: inside))
    }

    /// Whether a process has a broken connection give it an error and no signal, as the process table has it;
    /// nil when that cannot be read.
    static func ignoresBrokenPipe(_ pid: pid_t) -> Bool? {
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.size,
              info.kp_proc.p_pid == pid else { return nil }
        return info.kp_proc.p_sigignore & (1 << UInt32(SIGPIPE - 1)) != 0
    }

    @Test func theHelperSendsNothingForAnythingButOneLink() throws {
        let root = try Self.scratch()
        defer { Self.discard(root) }
        let post = try #require(Post(root.path + "/s.sock"))
        let tooLong = "https://" + String(repeating: "a", count: 4097 - 8)
        #expect(tooLong.utf8.count == 4097)
        let cases: [[String]] = [
            [],
            ["https://example.invalid/one", "https://example.invalid/two"],
            ["https://example.invalid/one", ""],
            [""],
            ["http://example.invalid/"],
            ["https:/example.invalid/"],
            ["HTTPS://example.invalid/"],
            [" https://example.invalid/"],
            ["file:///etc/hosts"],
            ["https:/"],
            [tooLong],
        ]
        for arguments in cases {
            let ran = try Self.helper(arguments, socket: post.path).finish()
            #expect(ran.quiet, "\(arguments.count) arguments, the first \(arguments.first?.prefix(12) ?? "")")
            #expect(ran.seconds < 4, "nothing to wait for")
        }
        #expect(post.taken(within: 0.2) == nil, "nobody connected")
    }

    @Test func theHelperSendsItsOneLinkWholeAndThenWaitsToBeAnswered() throws {
        let root = try Self.scratch()
        defer { Self.discard(root) }
        let post = try #require(Post(root.path + "/s.sock"))
        let longest = "https://" + String(repeating: "b", count: 4096 - 8)
        let shortest = "https://"
        #expect(longest.utf8.count == 4096)
        for text in [longest, shortest, Self.link(port: 54_321)] {
            let helper = try Self.helper([text], socket: post.path)
            let connection = try #require(post.taken())
            defer { close(connection) }
            let got = Self.received(connection, within: Self.limit)
            #expect(got.ended, "the helper says that nothing follows")
            #expect(got.bytes == Self.framed(text), "four bytes of length and the link, \(text.utf8.count) bytes")
            // It is still there: it waits for its answer.
            var status: Int32 = 0
            #expect(waitpid(helper.pid, &status, WNOHANG) == 0)
            // A connection that breaks under it would give it an error and no signal. A whole message fits
            // into what a local socket keeps for its sender, so a send is never caught half done by a closing
            // other side; what the helper has set for that case is therefore looked at itself. A child here
            // starts with every signal as it is by default, so this is the helper's own doing.
            #expect(Self.ignoresBrokenPipe(helper.pid) == true)
            var answer = Server.answer
            #expect(send(connection, &answer, 1, 0) == 1)
            let ran = helper.finish()
            #expect(ran.quiet && ran.seconds < 4)
        }
        #expect(post.taken(within: 0.1) == nil, "one connection for each run")
    }

    @Test func theHelperEndsQuietlyWithoutAPlaceToSendTo() throws {
        let root = try Self.scratch()
        defer { Self.discard(root) }
        let text = Self.link(port: 54_321)
        let file = root.appendingPathComponent("plain")
        try Data("not a socket".utf8).write(to: file)
        let post = try #require(Post(root.path + "/s.sock"))
        let relative = "s.sock"
        let gone = try #require(Post(root.path + "/gone.sock"))
        gone.close()
        let places: [String?] = [
            nil, "", root.path + "/nothing-here", file.path, root.path, relative, gone.path,
            "/" + String(repeating: "x", count: 200),
        ]
        for place in places {
            let ran = try Self.helper([text], socket: place).finish()
            #expect(ran.quiet && ran.seconds < 4, "\(place ?? "no variable")")
        }
        // A name that is no whole path is not used, even from the folder where it would lead to a socket.
        let beside = try Self.helper([text], socket: relative, inside: root.path).finish()
        #expect(beside.quiet && beside.seconds < 4)
        #expect(post.taken(within: 0.2) == nil, "nobody connected through a name without its folder")
        // Only the one variable names the place: others that look alike do not.
        let others = ["ORNETIC_LOGIN_SOCKET_": post.path, "ornetic_login_socket": post.path, "LOGIN_SOCKET": post.path,
                      "BROWSER_SOCKET": post.path]
        let ran = try Self.helper([text], socket: nil, more: others).finish()
        #expect(ran.quiet && ran.seconds < 4)
        #expect(post.taken(within: 0.2) == nil, "nobody connected")
    }

    @Test func theHelperConnectsToAPathOfOneHundredBytesAndToNoLongerOne() throws {
        // Ornetic makes no socket path of more than one hundred bytes, so the helper goes to none. A socket of
        // the test's own listens at each of these paths: the system itself takes paths of up to 103 bytes.
        #expect(Server.longestSocketPath == 100)
        let root = try Self.scratch(short: true)
        defer { Self.discard(root) }
        let text = Self.link(port: 54_321)
        let room = 100 - root.path.utf8.count - 1
        try #require(room >= 1)
        for (bytes, connects) in [(99, true), (100, true), (101, false), (102, false), (103, false)] {
            let path = root.path + "/" + String(repeating: "s", count: room + bytes - 100)
            #expect(path.utf8.count == bytes)
            let post = try #require(Post(path), "a socket of the test's own at a path of \(bytes) bytes")
            defer { post.close() }
            let helper = try Self.helper([text], socket: path)
            if connects {
                let connection = try #require(post.taken(), "the helper connects to a path of \(bytes) bytes")
                defer { close(connection) }
                let got = Self.received(connection, within: Self.limit)
                #expect(got.ended && got.bytes == Self.framed(text), "the link whole, to a path of \(bytes) bytes")
                var answer = Server.answer
                #expect(send(connection, &answer, 1, 0) == 1)
                let ran = helper.finish()
                #expect(ran.quiet && ran.seconds < 4, "\(bytes) bytes")
            } else {
                // It ends at once, with status 0 and nothing written, and nobody ever connected.
                let ran = helper.finish()
                #expect(ran.quiet && ran.seconds < 4, "\(bytes) bytes: status \(String(describing: ran.status)) after \(ran.seconds) s")
                #expect(post.taken(within: 0.3) == nil, "nobody connected to a path of \(bytes) bytes")
            }
        }
    }

    @Test func theHelperIsGoneAfterFiveSecondsWhateverTheOtherSideDoes() throws {
        let root = try Self.scratch()
        defer { Self.discard(root) }
        // One side takes the link and never answers; the other never even takes the connection.
        let silent = try #require(Post(root.path + "/silent.sock"))
        let deaf = try #require(Post(root.path + "/deaf.sock"))
        let text = "https://" + String(repeating: "c", count: 4096 - 8)
        let first = try Self.helper([text], socket: silent.path)
        let second = try Self.helper([text], socket: deaf.path)
        let connection = try #require(silent.taken())
        defer { close(connection) }
        let got = Self.received(connection, within: Self.limit)
        #expect(got.ended && got.bytes == Self.framed(text))
        let ran = [first.finish(Self.limit), second.finish(Self.limit)]
        #expect(ran.allSatisfy { $0.quiet }, "\(ran.map { String(describing: $0.status) })")
        #expect(ran.allSatisfy { $0.seconds >= 4.9 && $0.seconds < 8 }, "\(ran.map { $0.seconds })")
    }

    @Test func theHelperEndsQuietlyWhenTheOtherSideClosesEarly() throws {
        let root = try Self.scratch()
        defer { Self.discard(root) }
        let text = "https://" + String(repeating: "d", count: 4096 - 8)

        // Closed as soon as it is taken.
        let post = try #require(Post(root.path + "/s.sock"))
        var helper = try Self.helper([text], socket: post.path)
        close(try #require(post.taken()))
        var ran = helper.finish()
        #expect(ran.quiet && ran.seconds < 4)

        // Closed after the four bytes of length.
        helper = try Self.helper([text], socket: post.path)
        var connection = try #require(post.taken())
        var header = [UInt8](repeating: 0, count: 4)
        #expect(recv(connection, &header, 4, MSG_WAITALL) == 4)
        close(connection)
        ran = helper.finish()
        #expect(ran.quiet && ran.seconds < 4)

        // Closed a moment after it was taken, with the whole message sent and not a byte of it read.
        let unread = try #require(Post(root.path + "/unread.sock"))
        helper = try Self.helper([text], socket: unread.path)
        connection = try #require(unread.taken())
        usleep(200_000)
        close(connection)
        ran = helper.finish()
        #expect(ran.quiet && ran.seconds < 4, "status \(String(describing: ran.status)) after \(ran.seconds) s")

        // The whole place taken away while the helper waits to be taken.
        helper = try Self.helper([text], socket: unread.path)
        usleep(200_000)
        unread.close()
        ran = helper.finish()
        #expect(ran.quiet && ran.seconds < 4, "status \(String(describing: ran.status)) after \(ran.seconds) s")
    }

    // MARK: The message

    @Test func aWholeMessageIsAcceptedAndAnsweredWithOneByte() throws {
        try Self.withTrial { trial in
            let client = try #require(Client(trial.server.relay.socket))
            client.send(trial.good)
            client.finish()
            #expect(client.answer() == .byte(Server.answer))
            #expect(client.answer() == .closed, "one byte and no more")
            #expect(Self.waitUntil { !trial.outcomes.get().isEmpty })
            #expect(trial.outcomes.get() == trial.accepted && !trial.accepted.isEmpty)
            #expect(trial.script.ports.get() == [Fake.port, Fake.port], "the port the link names is the one looked for")
        }
        // The same message in small pieces with pauses, well inside the time.
        try Self.withTrial { trial in
            let client = try #require(Client(trial.server.relay.socket))
            let message = trial.good
            for piece in [message[0 ..< 1], message[1 ..< 3], message[3 ..< 4], message[4 ..< 5], message[5 ..< 200], message[200...]] {
                client.send(Array(piece))
                usleep(20_000)
            }
            usleep(50_000)
            client.finish()
            #expect(client.answer() == .byte(Server.answer))
            #expect(Self.waitUntil { !trial.outcomes.get().isEmpty })
            #expect(trial.outcomes.get() == trial.accepted)
        }
    }

    @Test func aMessageThatIsNotExactlyOneLinkIsRefused() throws {
        let link = Array(Self.link(port: Fake.port).utf8)
        let messages: [(String, [UInt8])] = [
            ("nothing at all", []),
            ("half a length", [0, 0]),
            ("a length and nothing after it", Self.framed([], stating: link.count)),
            ("a length of nothing", [0, 0, 0, 0]),
            ("a length of nothing before a link", Self.framed(link, stating: 0)),
            ("one byte short", Self.framed(Array(link.dropLast()), stating: link.count)),
            ("one byte more than stated", Self.framed(link, stating: link.count - 1)),
            ("one byte after the link", Self.framed(link) + [UInt8(ascii: "x")]),
            ("a line end after the link", Self.framed(link) + [10]),
            ("a second message", Self.framed(link) + Self.framed(link)),
            ("a length that is too long", Self.framed(link + [UInt8](repeating: UInt8(ascii: "a"), count: 4097 - link.count))),
            ("a length with its bytes the other way round", [UInt8(truncatingIfNeeded: link.count), UInt8(truncatingIfNeeded: link.count >> 8), 0, 0] + link),
            ("a very large length", [0xff, 0xff, 0xff, 0xff] + link),
            ("a negative length", [0x80, 0, 0, 1] + link),
        ]
        for (name, message) in messages {
            try Self.withTrial { trial in
                let got = try Self.exchange(trial, message)
                #expect(got.outcomes == Self.unconfirmed, "\(name)")
                #expect(got.answer == .closed, "\(name)")
                #expect(trial.script.asked.get().isEmpty, "\(name): refused before anything is looked at")
            }
        }
        // A byte too many is refused as soon as it is there: the sender need not say that nothing follows,
        // and the reading time, five seconds here, is not waited out.
        try Self.withTrial { trial in
            let client = try #require(Client(trial.server.relay.socket))
            let began = Self.clock()
            client.send(trial.good + [UInt8(ascii: "x")])
            #expect(Self.waitUntil(3) { !trial.outcomes.get().isEmpty }, "refused within \(Self.clock() - began) s")
            #expect(trial.outcomes.get() == Self.unconfirmed)
            #expect(client.answer() == .closed)
            #expect(trial.script.asked.get().isEmpty)
        }
    }

    @Test func theBoundsOfTheLengthAreExact() throws {
        // A message of one byte and one of 4096 are read whole and reach the policy, which does not know them.
        // One of 4097 is refused for its length, before anything is looked at.
        let fill = { (count: Int) in Array("https://".utf8) + [UInt8](repeating: UInt8(ascii: "a"), count: count - 8) }
        for (bytes, outcome, looked) in [([UInt8(ascii: "h")], Self.unknown, true), (fill(4096), Self.unknown, true),
                                         (fill(4095), Self.unknown, true), (fill(4097), Self.unconfirmed, false)] {
            try Self.withTrial { trial in
                let got = try Self.exchange(trial, Self.framed(bytes))
                #expect(got.outcomes == outcome, "\(bytes.count) bytes")
                #expect(got.answer == .closed)
                #expect(trial.script.asked.get().isEmpty != looked, "\(bytes.count) bytes")
            }
        }
        #expect(AccountLoginLinkPolicy.maxBytes == 4096)
    }

    @Test func aMessageThatDoesNotEndInTimeIsRefused() throws {
        let timing = Server.Timing(read: 0.4)
        // The whole link, and then no word that nothing follows.
        try Self.withTrial(timing) { trial in
            let client = try #require(Client(trial.server.relay.socket))
            let began = Self.clock()
            client.send(trial.good)
            #expect(Self.waitUntil { !trial.outcomes.get().isEmpty })
            #expect(trial.outcomes.get() == Self.unconfirmed)
            #expect(Self.clock() - began >= 0.35, "it was waited for as long as allowed")
            #expect(client.answer() == .closed)
            #expect(trial.script.asked.get().isEmpty)
        }
        // A sender that never stops for long, but takes more time than there is in all.
        try Self.withTrial(timing) { trial in
            let client = try #require(Client(trial.server.relay.socket))
            let message = trial.good
            var sent = 0
            let began = Self.clock()
            while trial.outcomes.get().isEmpty, sent < message.count, Self.clock() - began < Self.limit {
                client.send([message[sent]])
                sent += 1
                usleep(20_000)
            }
            #expect(Self.waitUntil { !trial.outcomes.get().isEmpty })
            #expect(trial.outcomes.get() == Self.unconfirmed)
            #expect(sent < message.count && Self.clock() - began < 3, "cut off after \(Self.clock() - began) s")
            #expect(client.answer() == .closed)
        }
        // Nothing sent at all.
        try Self.withTrial(timing) { trial in
            let client = try #require(Client(trial.server.relay.socket))
            #expect(Self.waitUntil { !trial.outcomes.get().isEmpty })
            #expect(trial.outcomes.get() == Self.unconfirmed)
            #expect(client.answer() == .closed)
        }
        // The word that nothing follows comes, but after the time.
        try Self.withTrial(timing) { trial in
            let client = try #require(Client(trial.server.relay.socket))
            client.send(trial.good)
            usleep(700_000)
            client.finish()
            #expect(Self.waitUntil { !trial.outcomes.get().isEmpty })
            #expect(trial.outcomes.get() == Self.unconfirmed)
            #expect(client.answer() == .closed)
        }
    }

    // MARK: The checks

    @Test func theChecksRunInTheirOrder() throws {
        try Self.withTrial { trial in
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == trial.accepted && got.answer == .byte(Server.answer))
            #expect(trial.script.asked.get() == ["current", "sender", "user", "start", "listeners", "other", "sender"])
        }
    }

    @Test func checksThatEndAfterTheTimeIsUpAcceptNothing() throws {
        // Everything is as it must be, but the last look, at the sender once more, takes longer than the
        // time there is for the whole connection.
        let looks = Kept(0)
        try Self.withTrial(Server.Timing(read: 0.4), adjust: { dependencies in
            let look = dependencies.sender
            dependencies.sender = { socket in
                let which = looks.take { count -> Int in
                    count += 1
                    return count
                }
                if which == 2 { usleep(700_000) }
                return look(socket)
            }
        }) { trial in
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == Self.unconfirmed && got.answer == .closed)
            #expect(trial.script.asked.get() == ["current", "sender", "user", "start", "listeners", "other", "sender"],
                    "every check was made, and passed")
            #expect(!trial.server.confirm(), "and nothing is there to confirm")
        }
    }

    @Test func eachFailedCheckRefusesWithoutAnAnswer() throws {
        let good = Fake.sender()
        let before = ["current", "sender", "user"]
        let port = before + ["start", "listeners"]
        let cases: [(name: String, change: (Script) -> Void, asked: [String])] = [
            ("the attempt has ended", { $0.current.change { $0 = false } }, ["current"]),
            ("the sender cannot be read", { $0.senders.change { $0 = [nil] } }, ["current", "sender"]),
            ("the sender is another user", { $0.senders.change { $0 = [Fake.sender(user: getuid() + 1)] } }, before),
            ("the sender is the system's own user", { $0.senders.change { $0 = [Fake.sender(user: getuid() == 0 ? 1 : 0)] } }, before),
            ("Ornetic runs as another user than the sender", { $0.user.change { $0 = getuid() + 1 } }, before),
            ("the sender runs another program", { $0.senders.change { $0 = [Fake.sender(program: "/usr/bin/true")] } }, before),
            ("the sender runs no program that can be read", { $0.senders.change { $0 = [Fake.sender(program: "")] } }, before),
            ("the sender has another parent", { $0.senders.change { $0 = [Fake.sender(parent: Fake.tool.pid + 1)] } }, before),
            ("the sender's parent is the sender's own group", { $0.senders.change { $0 = [Fake.sender(parent: 1)] } }, before),
            ("the tool started at another time", { $0.start.change { $0 = .at(Fake.tool.started + 1) } }, before + ["start"]),
            ("the tool started a second earlier", { $0.start.change { $0 = .at(Fake.tool.started - 1_000_000) } }, before + ["start"]),
            ("the tool is gone", { $0.start.change { $0 = .noProcess } }, before + ["start"]),
            ("the tool cannot be read", { $0.start.change { $0 = .unknown } }, before + ["start"]),
            ("the sender is in another group", { $0.senders.change { $0 = [Fake.sender(group: Fake.tool.group + 1)] } }, before + ["start"]),
            ("the table cannot be read", { $0.listeners.change { $0 = [nil] } }, port),
            ("a listener outside the group", { $0.listeners.change { $0 = [[Fake.listener(pid: 77, group: 77)]] } }, port),
            ("a listener outside the group beside the tool's", { $0.listeners.change { $0 = [[Fake.listener(), Fake.listener(pid: 77, group: 77)]] } }, port),
            ("a listener that only another process of the tool's group holds", { $0.listeners.change { $0 = [[Fake.listener(pid: Fake.tool.pid + 5)]] } }, port),
            ("a listener that only two other processes of the tool's group hold", { $0.listeners.change { $0 = [[Fake.listener(pid: Fake.tool.pid + 5), Fake.listener(pid: Fake.tool.pid + 6)]] } }, port),
            ("a listener whose group cannot be read", { $0.listeners.change { $0 = [[Fake.listener(group: nil)]] } }, port),
            ("a listener on every address", { $0.listeners.change { $0 = [[Fake.listener(address: [0, 0, 0, 0])]] } }, port),
            ("a listener on another address of the loopback", { $0.listeners.change { $0 = [[Fake.listener(address: [127, 0, 0, 2])]] } }, port),
            ("a listener on an address of the network", { $0.listeners.change { $0 = [[Fake.listener(address: [192, 168, 0, 1])]] } }, port),
            ("a listener with an address the wrong way round", { $0.listeners.change { $0 = [[Fake.listener(address: [1, 0, 0, 127])]] } }, port),
            ("a listener of the other family", { $0.listeners.change { $0 = [[Fake.listener(ipv4: false, address: [])]] } }, port),
            ("a listener of both families", { $0.listeners.change { $0 = [[Fake.listener(ipv4: false, address: [127, 0, 0, 1])]] } }, port),
            ("a listener of the other family beside the tool's", { $0.listeners.change { $0 = [[Fake.listener(), Fake.listener(ipv4: false, address: [])]] } }, port),
            ("the other loopback answers", { $0.other.change { $0 = .answers } }, port + ["other"]),
            ("the other loopback cannot be tried", { $0.other.change { $0 = .unknown } }, port + ["other"]),
            ("the sender is gone at the second look", { $0.senders.change { $0 = [good, nil] } }, port + ["other", "sender"]),
            ("another process at the second look", { $0.senders.change { $0 = [good, Fake.sender(pid: good.pid + 1)] } }, port + ["other", "sender"]),
            ("a process started later at the second look", { $0.senders.change { $0 = [good, Fake.sender(started: good.started + 1)] } }, port + ["other", "sender"]),
            ("another program at the second look", { $0.senders.change { $0 = [good, Fake.sender(program: "/usr/bin/true")] } }, port + ["other", "sender"]),
        ]
        for entry in cases {
            let script = Script()
            entry.change(script)
            // What does not fit at the port is looked at again until the time for that is over.
            try Self.withTrial(Server.Timing(listenerRetry: 0.1, listenerPause: 0.02), script: script) { trial in
                let got = try Self.exchange(trial, trial.good)
                #expect(got.outcomes == Self.unconfirmed, "\(entry.name)")
                #expect(got.answer == .closed, "\(entry.name): no answer for a sender that is refused")
                #expect(script.order == entry.asked, "\(entry.name)")
                if entry.asked == port { #expect(script.count("listeners") >= 2, "\(entry.name): looked at again") }
                #expect(!trial.server.confirm(), "\(entry.name)")
            }
        }
    }

    @Test func aProgramThatOnlyLooksLikeTheHelperIsRefused() throws {
        try Self.withTrial(tell: false) { trial in
            #expect(trial.helper.hasSuffix("/Helper"))
        }
        for alter in [{ $0.uppercased() }, { $0 + "/" }, { $0 + "2" }, { String($0.dropLast()) }, { "/private" + $0 },
                      { ($0 as NSString).deletingLastPathComponent + "/./Helper" }, { ($0 as NSString).lastPathComponent },
                      { $0.replacingOccurrences(of: "/Helper", with: "/helper") }] as [(String) -> String] {
            let script = Script()
            try Self.withTrial(script: script, tell: false) { trial in
                let program = alter(trial.helper)
                #expect(program != trial.helper)
                script.senders.change { $0 = [Fake.sender(program: program)] }
                trial.server.tool(Fake.tool)
                let got = try Self.exchange(trial, trial.good)
                #expect(got.outcomes == Self.unconfirmed && got.answer == .closed, "\(program)")
            }
        }
    }

    @Test func aSecondHolderInsideTheToolsGroupIsFine() throws {
        let script = Script()
        script.listeners.change { $0 = [[Fake.listener(), Fake.listener(pid: Fake.tool.pid + 5)]] }
        try Self.withTrial(script: script) { trial in
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == trial.accepted && got.answer == .byte(Server.answer))
        }
    }

    @Test func theToolItselfMustHoldThePortOfTheLink() throws {
        // A program the tool started is in the tool's group. It could listen on a port of its own, become the
        // helper, and send a link that names its port: so the tool's own process has to be among the holders.
        let member = Fake.listener(pid: Fake.tool.pid + 5)
        let outsider = Fake.listener(pid: 77, group: 77)
        let holders: [(name: String, found: [Server.Listener], fits: Bool)] = [
            ("the tool alone", [Fake.listener()], true),
            ("the tool and another process of its group", [Fake.listener(), member], true),
            ("another process of its group and the tool", [member, Fake.listener()], true),
            ("only another process of its group", [member], false),
            ("only two other processes of its group", [member, Fake.listener(pid: Fake.tool.pid + 6)], false),
            ("the tool and a process outside its group", [Fake.listener(), outsider], false),
            ("another process of its group and one outside it", [member, outsider], false),
        ]
        for entry in holders {
            // The first check, made while the sender is connected.
            let first = Script()
            first.listeners.change { $0 = [entry.found] }
            try Self.withTrial(Server.Timing(listenerRetry: 0.1, listenerPause: 0.02), script: first) { trial in
                let got = try Self.exchange(trial, trial.good)
                #expect(got.outcomes == (entry.fits ? trial.accepted : Self.unconfirmed), "\(entry.name)")
                #expect(got.answer == (entry.fits ? .byte(Server.answer) : .closed), "\(entry.name)")
                #expect(trial.server.confirm() == entry.fits, "\(entry.name)")
            }
            // The second check, of a link that was accepted while the tool alone held the port.
            let second = Script()
            try Self.withTrial(Server.Timing(listenerRetry: 0.1, listenerPause: 0.02), script: second) { trial in
                let got = try Self.exchange(trial, trial.good)
                #expect(got.outcomes == trial.accepted, "\(entry.name)")
                #expect(trial.server.confirm(), "\(entry.name): the tool holds the port")
                second.listeners.change { $0 = [entry.found] }
                #expect(trial.server.confirm() == entry.fits, "\(entry.name), at the second check")
                second.listeners.change { $0 = [[Fake.listener()]] }
                #expect(trial.server.confirm(), "\(entry.name): the tool holds the port alone again")
                #expect(second.count("sender") == 2, "\(entry.name): the second check never looks at the sender")
            }
        }
    }

    @Test func onlyTheLinkItselfIsReportedAsUnknown() throws {
        let strange = [
            "https://example.invalid/",
            Self.link(port: 80),
            Self.link(port: Fake.port) + "&more=1",
            Self.link(port: Fake.port).replacingOccurrences(of: "https://claude.com", with: "https://claude.com.example.invalid"),
        ]
        // With everything else right, a link the policy does not know is reported as that, after the sender
        // was looked at and before the port is looked for.
        for text in strange {
            try Self.withTrial { trial in
                let got = try Self.exchange(trial, Self.framed(text))
                #expect(got.outcomes == Self.unknown, "\(text.prefix(40))")
                #expect(got.answer == .closed)
                #expect(trial.script.asked.get() == ["current", "sender", "user", "start"])
            }
        }
        // The same link from a sender that fails an earlier check is reported as not confirmed.
        let earlier: [(Script) -> Void] = [
            { $0.current.change { $0 = false } },
            { $0.senders.change { $0 = [nil] } },
            { $0.senders.change { $0 = [Fake.sender(program: "/usr/bin/true")] } },
            { $0.senders.change { $0 = [Fake.sender(parent: 1)] } },
            { $0.senders.change { $0 = [Fake.sender(group: 1)] } },
            { $0.start.change { $0 = .noProcess } },
        ]
        for change in earlier {
            let script = Script()
            change(script)
            try Self.withTrial(script: script) { trial in
                let got = try Self.exchange(trial, Self.framed(strange[0]))
                #expect(got.outcomes == Self.unconfirmed)
            }
        }
        // And what would fail later does not change what is said about the link.
        let later: [(Script) -> Void] = [
            { $0.listeners.change { $0 = [nil] } },
            { $0.other.change { $0 = .answers } },
            { $0.senders.change { $0 = [Fake.sender(), nil] } },
        ]
        for change in later {
            let script = Script()
            change(script)
            try Self.withTrial(script: script) { trial in
                let got = try Self.exchange(trial, Self.framed(strange[0]))
                #expect(got.outcomes == Self.unknown)
            }
        }
        #expect(AccountLoginLinkPolicy.refusal == .unknownLink)
    }

    @Test func aListenerThatComesLateIsWaitedFor() throws {
        let script = Script()
        // Nothing listens at the first three looks, and then the tool does.
        script.listeners.change { $0 = [[], [], [], [Fake.listener()]] }
        try Self.withTrial(Server.Timing(read: 10, listenerRetry: 5, listenerPause: 0.05), script: script) { trial in
            let began = Self.clock()
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == trial.accepted && got.answer == .byte(Server.answer))
            #expect(script.count("listeners") == 4)
            #expect(Self.clock() - began >= 0.14, "a pause before each further look")
            #expect(script.count("other") == 1, "the other loopback is tried once, when the listener is there")
        }
    }

    @Test func aListenerThatDoesNotComeInTimeIsRefused() throws {
        // Never there.
        let never = Script()
        never.listeners.change { $0 = [[]] }
        try Self.withTrial(Server.Timing(read: 10, listenerRetry: 0.3, listenerPause: 0.02), script: never) { trial in
            let began = Self.clock()
            let got = try Self.exchange(trial, trial.good)
            let took = Self.clock() - began
            #expect(got.outcomes == Self.unconfirmed && got.answer == .closed)
            #expect(took >= 0.28 && took < 5, "looked for as long as allowed and no longer: \(took) s")
            #expect(never.count("listeners") >= 3 && never.count("other") == 0)
        }
        // There, but only long after the time to look for it, while the reading time would still allow it.
        let began = Kept<Double?>(nil)
        try Self.withTrial(Server.Timing(read: 30, listenerRetry: 0.2, listenerPause: 0.02), adjust: { dependencies in
            dependencies.listeners = { _ in
                let first = began.take { value -> Double in
                    if value == nil { value = Self.clock() }
                    return value ?? 0
                }
                return Self.clock() - first > 6 ? [Fake.listener()] : []
            }
        }) { trial in
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == Self.unconfirmed && got.answer == .closed)
        }
        // The time to look lies inside the reading time: when that is shorter, it decides.
        let short = Script()
        short.listeners.change { $0 = [[]] }
        try Self.withTrial(Server.Timing(read: 0.3, listenerRetry: 30, listenerPause: 0.02), script: short) { trial in
            let began = Self.clock()
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == Self.unconfirmed && got.answer == .closed)
            #expect(Self.clock() - began < 5)
        }
    }

    @Test func aListenerThatDoesNotFitIsRefusedWhenTheTimeToLookIsOver() throws {
        // A listener that is not the tool's is looked at again, and refused when it is still there at the end.
        let stays = Script()
        stays.listeners.change { $0 = [[Fake.listener(), Fake.listener(pid: 77, group: 77)]] }
        try Self.withTrial(Server.Timing(read: 10, listenerRetry: 0.3, listenerPause: 0.02), script: stays) { trial in
            let began = Self.clock()
            let got = try Self.exchange(trial, trial.good)
            let took = Self.clock() - began
            #expect(got.outcomes == Self.unconfirmed && got.answer == .closed)
            #expect(took >= 0.28 && took < 5, "looked at for as long as allowed and no longer: \(took) s")
            #expect(stays.count("listeners") >= 3 && stays.count("other") == 0)
        }
        // A table that cannot be read is read again in the same way, and refused when it never can be.
        let unread = Script()
        unread.listeners.change { $0 = [nil] }
        try Self.withTrial(Server.Timing(read: 10, listenerRetry: 0.2, listenerPause: 0.02), script: unread) { trial in
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == Self.unconfirmed && got.answer == .closed)
            #expect(unread.count("listeners") >= 3 && unread.count("other") == 0)
        }
        // The time to look lies inside the reading time here too.
        let short = Script()
        short.listeners.change { $0 = [[Fake.listener(address: [0, 0, 0, 0])]] }
        try Self.withTrial(Server.Timing(read: 0.3, listenerRetry: 30, listenerPause: 0.02), script: short) { trial in
            let began = Self.clock()
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == Self.unconfirmed && got.answer == .closed)
            #expect(Self.clock() - began < 5)
        }
    }

    @Test func aHolderThatIsGoneAtTheNextLookDoesNotRefuseALink() throws {
        // A child the tool is starting holds the tool's listening socket for an instant, in a group of its
        // own. At the next look it is gone, and one look at which everything fits is what a link needs.
        let script = Script()
        script.listeners.change { $0 = [[Fake.listener(), Fake.listener(pid: 77, group: 77)], nil, [Fake.listener()]] }
        try Self.withTrial(Server.Timing(read: 10, listenerRetry: 5, listenerPause: 0.05), script: script) { trial in
            let began = Self.clock()
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == trial.accepted && got.answer == .byte(Server.answer))
            #expect(script.count("listeners") == 3)
            #expect(Self.clock() - began >= 0.09, "a pause before each further look")
            #expect(script.order == ["current", "sender", "user", "start", "listeners", "other", "sender"])
            #expect(script.count("other") == 1, "the other loopback is tried once, when everything fits")
        }
    }

    @Test func aConnectionWaitsForTheToolToBeTold() throws {
        // Told a while after the message is in: accepted.
        try Self.withTrial(Server.Timing(read: 10), tell: false) { trial in
            let client = try #require(Client(trial.server.relay.socket))
            client.send(trial.good)
            client.finish()
            usleep(300_000)
            #expect(trial.outcomes.get().isEmpty && trial.script.asked.get().isEmpty, "nothing is decided before the tool is known")
            trial.server.tool(Fake.tool)
            #expect(client.answer() == .byte(Server.answer))
            #expect(Self.waitUntil { !trial.outcomes.get().isEmpty })
            #expect(trial.outcomes.get() == trial.accepted)
        }
        // Never told: refused when the reading time is over, and not before.
        try Self.withTrial(Server.Timing(read: 0.4), tell: false) { trial in
            let began = Self.clock()
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == Self.unconfirmed && got.answer == .closed)
            #expect(Self.clock() - began >= 0.35)
            #expect(trial.script.asked.get().isEmpty)
            // Told too late, nothing changes.
            trial.server.tool(Fake.tool)
            usleep(100_000)
            #expect(trial.outcomes.get() == Self.unconfirmed)
        }
        // Only the first tool told counts.
        try Self.withTrial(tell: false) { trial in
            trial.server.tool(Fake.tool)
            trial.server.tool(Server.Tool(pid: 5, group: 5, started: 5))
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == trial.accepted)
        }
        try Self.withTrial(tell: false) { trial in
            trial.server.tool(Server.Tool(pid: 5, group: 5, started: 5))
            trial.server.tool(Fake.tool)
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == Self.unconfirmed)
        }
    }

    @Test func aLinkWhoseSenderCannotBeAnsweredIsRefused() throws {
        // The sender is the real helper, with the looks scripted. Its end of the connection is in no other
        // process, so once it has been ended and collected nothing holds that end open. An end made by the
        // test process could be held open for an instant by a child that another test is starting, and an
        // answer sent in that instant would still go out.
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let first = Kept(true)
        try Self.withTrial(Server.Timing(read: 10), adjust: { dependencies in
            // The relay is held at its look at the other loopback, with the whole link read and everything
            // before that look found right, until the sender is gone.
            let look = dependencies.otherLoopback
            dependencies.otherLoopback = { port, limit in
                let holds = first.take { was -> Bool in
                    defer { was = false }
                    return was
                }
                if holds {
                    entered.signal()
                    // The test lets the relay go on. A test that never does fails here and does not hang.
                    if release.wait(timeout: .now() + 2 * AccountLoginRelayTests.limit) == .timedOut {
                        Issue.record("aLinkWhoseSenderCannotBeAnsweredIsRefused: the held look was never let go")
                    }
                }
                return look(port, limit)
            }
        }) { trial in
            defer { release.signal() }
            let helper = try Self.helper([Self.link(port: Fake.port)], socket: trial.server.relay.socket)
            #expect(entered.wait(timeout: .now() + Self.limit) == .success, "the link was read and looked at")
            #expect(trial.outcomes.get().isEmpty)
            // The sender goes away before it can be answered; the scripted looks still find everything right.
            helper.stop()
            release.signal()
            #expect(Self.waitUntil { !trial.outcomes.get().isEmpty })
            #expect(trial.outcomes.get() == Self.unconfirmed)
            #expect(trial.script.asked.get() == ["current", "sender", "user", "start", "listeners", "other", "sender"])
            #expect(!trial.server.confirm(), "nothing was accepted")
        }
    }

    @Test func aMessageForAnAttemptThatEndedMeanwhileIsRefused() throws {
        // The attempt is asked when the message is whole and the tool is known, not when the relay opens.
        let script = Script()
        try Self.withTrial(script: script, tell: false) { trial in
            let client = try #require(Client(trial.server.relay.socket))
            client.send(trial.good)
            client.finish()
            usleep(100_000)
            script.current.change { $0 = false }
            trial.server.tool(Fake.tool)
            #expect(Self.waitUntil { !trial.outcomes.get().isEmpty })
            #expect(trial.outcomes.get() == Self.unconfirmed)
            #expect(client.answer() == .closed)
            #expect(script.asked.get() == ["current"], "the sender is not even looked at")
        }
    }

    // MARK: Only the first connection

    @Test func aSecondConnectionIsNeverReadOrAnswered() throws {
        // The first is right and the second is right too: one link, one answer.
        try Self.withTrial(tell: false) { trial in
            let first = try #require(Client(trial.server.relay.socket))
            let second = Client(trial.server.relay.socket)
            second?.send(trial.good)
            second?.finish()
            first.send(trial.good)
            first.finish()
            trial.server.tool(Fake.tool)
            #expect(first.answer() == .byte(Server.answer))
            #expect(Self.waitUntil { !trial.outcomes.get().isEmpty })
            // The relay has let its listening socket go by now. A child that another test is starting at this
            // moment holds a copy of it for an instant, so the second connection may see the end a moment
            // late; it is waited for, and what comes is never an answer.
            #expect(second?.answer() ?? .closed == .closed)
            usleep(200_000)
            #expect(trial.outcomes.get() == trial.accepted)
            #expect(trial.script.count("sender") == 2, "one connection was looked at, twice")
            #expect(Self.waitUntil { Client(trial.server.relay.socket) == nil }, "nothing listens for a third")
        }
        // The first is wrong: a right second one does not make up for it.
        try Self.withTrial(tell: false) { trial in
            let first = try #require(Client(trial.server.relay.socket))
            let second = Client(trial.server.relay.socket)
            first.send([0, 0, 0, 0])
            first.finish()
            second?.send(trial.good)
            second?.finish()
            trial.server.tool(Fake.tool)
            #expect(Self.waitUntil { !trial.outcomes.get().isEmpty })
            #expect(first.answer() == .closed)
            #expect(second?.answer() ?? .closed == .closed)
            usleep(200_000)
            #expect(trial.outcomes.get() == Self.unconfirmed)
            #expect(trial.script.asked.get().isEmpty, "the second was never looked at")
            #expect(!trial.server.confirm())
        }
    }

    // MARK: The second check

    @Test func theSecondCheckHoldsOnlyWhileEverythingStillStands() throws {
        let script = Script()
        // What does not fit at the port is looked at again here too, for a time that is kept short.
        try Self.withTrial(Server.Timing(listenerRetry: 0.1, listenerPause: 0.02), script: script) { trial in
            #expect(!trial.server.confirm(), "nothing is accepted yet")
            #expect(script.asked.get().isEmpty, "and then nothing is looked at")
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == trial.accepted)

            var asked = script.asked.get().count
            #expect(trial.server.confirm())
            #expect(Array(script.asked.get().dropFirst(asked)) == ["current", "start", "listeners", "other", "current"],
                    "the attempt, the tool, the port, and the attempt once more; the helper is no part of it")
            #expect(script.ports.get().allSatisfy { $0 == Fake.port })

            let changes: [(name: String, change: () -> Void, restore: () -> Void)] = [
                ("the attempt has ended", { script.current.change { $0 = false } }, { script.current.change { $0 = true } }),
                ("the tool is gone", { script.start.change { $0 = .noProcess } }, { script.start.change { $0 = .at(Fake.tool.started) } }),
                ("another process has the tool's number", { script.start.change { $0 = .at(Fake.tool.started + 1) } }, { script.start.change { $0 = .at(Fake.tool.started) } }),
                ("the tool cannot be read", { script.start.change { $0 = .unknown } }, { script.start.change { $0 = .at(Fake.tool.started) } }),
                ("nothing listens any more", { script.listeners.change { $0 = [[]] } }, { script.listeners.change { $0 = [[Fake.listener()]] } }),
                ("the table cannot be read", { script.listeners.change { $0 = [nil] } }, { script.listeners.change { $0 = [[Fake.listener()]] } }),
                ("a listener outside the group", { script.listeners.change { $0 = [[Fake.listener(), Fake.listener(pid: 9, group: 9)]] } }, { script.listeners.change { $0 = [[Fake.listener()]] } }),
                ("a listener that only another process of the tool's group holds", { script.listeners.change { $0 = [[Fake.listener(pid: Fake.tool.pid + 5)]] } }, { script.listeners.change { $0 = [[Fake.listener()]] } }),
                ("a listener that only two other processes of the tool's group hold", { script.listeners.change { $0 = [[Fake.listener(pid: Fake.tool.pid + 5), Fake.listener(pid: Fake.tool.pid + 6)]] } }, { script.listeners.change { $0 = [[Fake.listener()]] } }),
                ("a listener on every address", { script.listeners.change { $0 = [[Fake.listener(address: [0, 0, 0, 0])]] } }, { script.listeners.change { $0 = [[Fake.listener()]] } }),
                ("a listener of the other family", { script.listeners.change { $0 = [[Fake.listener(ipv4: false, address: [])]] } }, { script.listeners.change { $0 = [[Fake.listener()]] } }),
                ("the other loopback answers", { script.other.change { $0 = .answers } }, { script.other.change { $0 = .nothing } }),
                ("the other loopback cannot be tried", { script.other.change { $0 = .unknown } }, { script.other.change { $0 = .nothing } }),
            ]
            for entry in changes {
                entry.change()
                asked = script.asked.get().count
                #expect(!trial.server.confirm(), "\(entry.name)")
                #expect(!script.asked.get().dropFirst(asked).contains("sender"), "\(entry.name): the helper is no part of it")
                entry.restore()
                #expect(trial.server.confirm(), "\(entry.name), put right again")
            }
            #expect(script.count("sender") == 2, "the helper was looked at for the link only")

            trial.server.close()
            asked = script.asked.get().count
            #expect(!trial.server.confirm(), "a closed relay confirms nothing")
            #expect(script.asked.get().count == asked)
        }
        // A port that is not listened on as it must be is looked at again, and what fits at a later look within
        // the time confirms: a holder that was there for an instant refuses nothing. The time to look is long
        // here, as the check ends at the look that fits and four looks are to be had whatever else the Mac does.
        let later = Script()
        try Self.withTrial(Server.Timing(listenerRetry: 10, listenerPause: 0.02), script: later) { trial in
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == trial.accepted)
            later.listeners.change { $0 = [[], [Fake.listener(), Fake.listener(pid: 9, group: 9)], nil, [Fake.listener()]] }
            let asked = later.asked.get().count
            let began = Self.clock()
            #expect(trial.server.confirm())
            #expect(Self.clock() - began < 9, "the check ends at the look that fits")
            #expect(Array(later.asked.get().dropFirst(asked))
                        == ["current", "start", "listeners", "listeners", "listeners", "listeners", "other", "current"])
            #expect(later.count("sender") == 2, "the helper was looked at for the link only")
        }
        // And what never fits is looked at for as long as allowed and no longer.
        let never = Script()
        try Self.withTrial(Server.Timing(listenerRetry: 1, listenerPause: 0.02), script: never) { trial in
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == trial.accepted)
            never.listeners.change { $0 = [[]] }
            let asked = never.count("listeners")
            let began = Self.clock()
            #expect(!trial.server.confirm())
            let took = Self.clock() - began
            #expect(took >= 0.9 && took < 10, "\(took) s")
            #expect(never.count("listeners") >= asked + 3)
            never.listeners.change { $0 = [[Fake.listener()]] }
            #expect(trial.server.confirm())
            #expect(never.count("sender") == 2, "the helper was looked at for the link only")
        }
        // After a refusal there is nothing to confirm.
        try Self.withTrial { trial in
            let got = try Self.exchange(trial, Self.framed("https://example.invalid/"))
            #expect(got.outcomes == Self.unknown)
            #expect(!trial.server.confirm())
        }
    }

    @Test func anAttemptThatEndsWhileTheSecondCheckLooksConfirmsNothing() throws {
        // The attempt is asked about first and, as the looks at the port may take a while, once more when
        // everything else is found right. Here it ends at the first of those looks.
        let script = Script()
        let ending = Kept(false)
        try Self.withTrial(Server.Timing(listenerRetry: 10, listenerPause: 0.02), script: script, adjust: { dependencies in
            let look = dependencies.listeners
            dependencies.listeners = { port in
                if ending.get() { script.current.change { $0 = false } }
                return look(port)
            }
        }) { trial in
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == trial.accepted)
            #expect(trial.server.confirm(), "the attempt is the current one")

            // The port is found right at the third look, and everything after it too.
            script.listeners.change { $0 = [[], [], [Fake.listener()]] }
            ending.change { $0 = true }
            var asked = script.asked.get().count
            #expect(!trial.server.confirm(), "the attempt ended while the port was looked for")
            #expect(Array(script.asked.get().dropFirst(asked))
                        == ["current", "start", "listeners", "listeners", "listeners", "other", "current"],
                    "every look was made and found right; the attempt was asked about last, and had ended")

            // The same looks with the attempt still the current one confirm.
            ending.change { $0 = false }
            script.current.change { $0 = true }
            script.listeners.change { $0 = [[], [], [Fake.listener()]] }
            asked = script.asked.get().count
            #expect(trial.server.confirm())
            #expect(Array(script.asked.get().dropFirst(asked))
                        == ["current", "start", "listeners", "listeners", "listeners", "other", "current"])
        }
    }

    @Test func closingEndsASecondCheckThatLooksAgain() throws {
        let script = Script()
        try Self.withTrial(Server.Timing(listenerRetry: 60, listenerPause: 0.02), script: script) { trial in
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == trial.accepted)
            script.listeners.change { $0 = [[]] }
            let before = script.count("listeners")
            let answer = Kept<Bool?>(nil)
            let server = trial.server
            Thread.detachNewThread {
                let confirmed = server.confirm()
                answer.change { $0 = confirmed }
            }
            #expect(Self.waitUntil { script.count("listeners") >= before + 2 }, "the check looks again and again")
            #expect(answer.get() == nil, "and has not answered")
            let began = Self.clock()
            server.close()
            #expect(Self.waitUntil { answer.get() != nil })
            #expect(answer.get() == false && Self.clock() - began < 5, "closing ends the wait, and nothing is confirmed")
        }
    }

    @Test func aRelayClosedWhileASecondCheckLooksConfirmsNothing() throws {
        // The second check finds everything as it must be, and the relay is closed before its last look
        // comes back.
        let held = Kept(false)
        let inside = DispatchSemaphore(value: 0)
        let free = DispatchSemaphore(value: 0)
        try Self.withTrial(adjust: { dependencies in
            let look = dependencies.otherLoopback
            dependencies.otherLoopback = { port, limit in
                let answer = look(port, limit)
                if held.get() {
                    inside.signal()
                    _ = free.wait(timeout: .now() + AccountLoginRelayTests.limit)
                }
                return answer
            }
        }) { trial in
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == trial.accepted)
            #expect(trial.server.confirm())
            held.change { $0 = true }
            let answer = Kept<Bool?>(nil)
            let server = trial.server
            Thread.detachNewThread {
                let confirmed = server.confirm()
                answer.change { $0 = confirmed }
            }
            let reached = inside.wait(timeout: .now() + Self.limit)
            #expect(reached == .success, "the check is at its last look")
            let began = Self.clock()
            server.close()
            #expect(Self.clock() - began < 5, "closing does not wait for the check")
            #expect(answer.get() == nil, "the check has not answered yet")
            free.signal()
            #expect(Self.waitUntil { answer.get() != nil })
            #expect(answer.get() == false, "a check that ends on a closed relay confirms nothing")
        }
    }

    // MARK: Closing and delivering

    @Test func closingTwiceAndFromManyThreadsIsHarmless() throws {
        try Self.withTrial { trial in
            let closed = Kept(0)
            for _ in 0 ..< 8 {
                Thread {
                    trial.server.close()
                    closed.change { $0 += 1 }
                }.start()
            }
            trial.server.close()
            trial.server.close()
            #expect(Self.waitUntil { closed.get() == 8 })
            // Waited for, as a child that another test is starting may hold the socket open for an instant.
            #expect(Self.waitUntil { Client(trial.server.relay.socket) == nil }, "nothing listens any more")
            #expect(!trial.server.confirm())
            usleep(100_000)
            #expect(trial.outcomes.get().isEmpty, "closing delivers nothing")
            #expect(Self.exists(trial.server.folder), "closing leaves the folder")
            #expect(trial.server.removeFolder())
            trial.server.close()
        }
    }

    @Test func nothingIsDeliveredAfterClose() throws {
        // Closed while a message is half read.
        try Self.withTrial { trial in
            let client = try #require(Client(trial.server.relay.socket))
            let message = trial.good
            client.send(Array(message.prefix(100)))
            usleep(100_000)
            trial.server.close()
            client.send(Array(message.dropFirst(100)))
            client.finish()
            #expect(client.answer() == .closed)
            usleep(200_000)
            #expect(trial.outcomes.get().isEmpty)
            #expect(trial.script.asked.get().isEmpty)
        }
        // Closed while the tool is waited for.
        try Self.withTrial(Server.Timing(read: 10), tell: false) { trial in
            let client = try #require(Client(trial.server.relay.socket))
            client.send(trial.good)
            client.finish()
            usleep(100_000)
            let began = Self.clock()
            trial.server.close()
            #expect(client.answer() == .closed)
            #expect(Self.clock() - began < 5, "the wait ends with the relay")
            trial.server.tool(Fake.tool)
            usleep(200_000)
            #expect(trial.outcomes.get().isEmpty)
        }
        // Closed while the port is looked for, with everything else right.
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        try Self.withTrial(adjust: { dependencies in
            dependencies.listeners = { _ in
                entered.signal()
                // The test lets the look go on. A test that never does fails here and does not hang.
                if release.wait(timeout: .now() + 2 * AccountLoginRelayTests.limit) == .timedOut {
                    Issue.record("nothingIsDeliveredAfterClose: the held look at the port was never let go")
                }
                return [Fake.listener()]
            }
        }) { trial in
            let client = try #require(Client(trial.server.relay.socket))
            client.send(trial.good)
            client.finish()
            #expect(entered.wait(timeout: .now() + Self.limit) == .success)
            trial.server.close()
            release.signal()
            #expect(client.answer() == .closed, "a sender is not told its link was taken when it was not")
            usleep(200_000)
            #expect(trial.outcomes.get().isEmpty)
            #expect(!trial.server.confirm())
        }
        // Closed while a missing listener is waited for.
        let waiting = Script()
        waiting.listeners.change { $0 = [[]] }
        try Self.withTrial(Server.Timing(read: 30, listenerRetry: 20, listenerPause: 10), script: waiting) { trial in
            let client = try #require(Client(trial.server.relay.socket))
            client.send(trial.good)
            client.finish()
            #expect(Self.waitUntil { waiting.count("listeners") >= 1 })
            let began = Self.clock()
            trial.server.close()
            #expect(client.answer() == .closed)
            #expect(Self.clock() - began < 5, "the pause ends with the relay")
            usleep(100_000)
            #expect(trial.outcomes.get().isEmpty)
        }
    }

    @Test func anOutcomeIsDeliveredOnceAndClosingFromInsideItDoesNotWait() throws {
        let server = Kept<Server?>(nil)
        let returned = Kept(0)
        try Self.withTrial(delivered: { _ in
            server.get()?.close()
            server.get()?.close()
            returned.change { $0 += 1 }
        }) { trial in
            server.change { $0 = trial.server }
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == trial.accepted)
            #expect(Self.waitUntil { returned.get() == 1 }, "closing from inside the delivery came back")
            usleep(200_000)
            #expect(trial.outcomes.get().count == 1 && returned.get() == 1)
            #expect(!trial.server.confirm(), "closed by its own delivery")
            server.change { $0 = nil }
        }
    }

    @Test func closeWaitsForADeliveryThatIsUnderWay() throws {
        let entered = DispatchSemaphore(value: 0)
        let left = Kept(false)
        try Self.withTrial(delivered: { _ in
            entered.signal()
            usleep(300_000)
            left.change { $0 = true }
        }) { trial in
            let client = try #require(Client(trial.server.relay.socket))
            client.send(trial.good)
            client.finish()
            #expect(entered.wait(timeout: .now() + Self.limit) == .success)
            trial.server.close()
            #expect(left.get(), "close came back only after the delivery had")
        }
    }

    @Test func aRelayThatNothingHoldsAnyMoreClosesItself() throws {
        let root = try Self.scratch()
        defer { Self.discard(root) }
        let helper = root.appendingPathComponent("Helper")
        try Self.makeProgram(helper)
        let outcomes = Kept<[Outcome]>([])
        var server = Server.open(Script().dependencies(helper: helper, temporary: root, timing: Server.Timing()),
                                 current: { true }, result: { outcome in outcomes.change { $0.append(outcome) } })
        let socket = try #require(server?.relay.socket)
        let waiting = try #require(Client(socket))
        server = nil
        #expect(Self.waitUntil { Client(socket) == nil }, "nothing listens once the relay is let go")
        #expect(waiting.answer() == .closed)
        usleep(100_000)
        #expect(outcomes.get().isEmpty)
    }

    @Test func theShapeALoginHoldsReachesTheRelay() throws {
        let root = try Self.scratch()
        defer { Self.discard(root) }
        let helper = root.appendingPathComponent("Helper")
        try Self.makeProgram(helper)
        let script = Script()
        script.helper.change { $0 = Server.realPath(helper.path) ?? "" }
        let outcomes = Kept<[Outcome]>([])
        let opener = Server.opener(script.dependencies(helper: helper, temporary: root, timing: Server.Timing()))
        let relay = try Self.opened(opener, result: { outcome in outcomes.change { $0.append(outcome) } })
        defer { _ = relay.removeFolder() }
        #expect(relay.relay.browser == relay.folder.path + "/open-link" && relay.relay.socket == relay.folder.path + "/relay.sock")
        #expect(!relay.confirm())
        relay.tool(Fake.tool)
        let client = try #require(Client(relay.relay.socket))
        client.send(Self.framed(Self.link(port: Fake.port)))
        client.finish()
        #expect(client.answer() == .byte(Server.answer))
        #expect(Self.waitUntil { !outcomes.get().isEmpty })
        #expect(relay.confirm())
        relay.close()
        #expect(!relay.confirm())
        #expect(Self.exists(relay.folder))
        #expect(relay.removeFolder() && !Self.exists(relay.folder))

        // An opener that cannot open gives nothing.
        let none = Server.opener(script.dependencies(helper: nil, temporary: root, timing: Server.Timing()))
        let nothing = none({ true }, { _ in })
        #expect(nothing == nil)
    }

    // MARK: The attempt's folder

    @Test func theAttemptFolderIsTheUsersAloneAndHoldsTheSocketAndTheLink() throws {
        try Self.withTrial { trial in
            let folder = trial.server.folder.path
            var info = stat()
            #expect(lstat(folder, &info) == 0)
            #expect(info.st_mode & S_IFMT == S_IFDIR && info.st_mode & 0o7777 == 0o700 && info.st_uid == getuid())
            #expect(trial.server.folder.hasDirectoryPath && trial.server.folder.isFileURL)
            #expect((folder as NSString).deletingLastPathComponent == trial.root.path, "made in the temporary folder it was given")
            #expect((folder as NSString).lastPathComponent.hasPrefix("ornetic-login-"))
            #expect(trial.server.relay == AccountLoginEnvironment.Relay(browser: folder + "/open-link", socket: folder + "/relay.sock"))
            #expect(Self.names(in: trial.server.folder) == ["open-link", "relay.sock"])

            #expect(lstat(trial.server.relay.socket, &info) == 0)
            #expect(info.st_mode & S_IFMT == S_IFSOCK && info.st_mode & 0o7777 == 0o600)
            #expect(trial.server.relay.socket.utf8.count <= 100)

            #expect(lstat(trial.server.relay.browser, &info) == 0)
            #expect(info.st_mode & S_IFMT == S_IFLNK)
            var target = [CChar](repeating: 0, count: 2048)
            let length = readlink(trial.server.relay.browser, &target, target.count - 1)
            #expect(length > 0)
            let leads = String(decoding: target.prefix(max(0, length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            #expect(leads == trial.helper, "the link leads to the helper's real path")
            #expect(leads == Server.realPath(leads) && leads.hasPrefix("/"))
        }
        // Two relays get two folders.
        try Self.withTrial { one in
            try Self.withTrial { other in
                #expect(one.server.folder != other.server.folder)
            }
        }
    }

    @Test func theLinkLeadsToTheRealPathOfAHelperGivenThroughALink() throws {
        let root = try Self.scratch()
        defer { Self.discard(root) }
        let real = root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false)
        try Self.makeProgram(real.appendingPathComponent("Helper"))
        #expect(symlink(real.path, root.path + "/through") == 0)
        #expect(symlink(root.path + "/through/Helper", root.path + "/Named") == 0)
        let given = root.appendingPathComponent("Named")
        let server = try Self.opened(Script().dependencies(helper: given, temporary: root, timing: Server.Timing()))
        defer { _ = server.removeFolder() }
        let leads = try FileManager.default.destinationOfSymbolicLink(atPath: server.relay.browser)
        #expect(leads == Server.realPath(real.path + "/Helper"))
        #expect(!leads.contains("through") && !leads.contains("Named"))
    }

    @Test func aFolderThatWouldNotDoGoesUnderTheSystemsTemporaryFolder() throws {
        let root = try Self.scratch()
        defer { Self.discard(root) }
        let helper = root.appendingPathComponent("Helper")
        try Self.makeProgram(helper)
        for name in ["with space", "with%percent", "with:colon", String(repeating: "l", count: 120)] {
            let base = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            let server = try Self.opened(Script().dependencies(helper: helper, temporary: base, timing: Server.Timing()))
            defer { _ = server.removeFolder() }
            let folder = server.folder.path
            #expect((folder as NSString).deletingLastPathComponent == "/private/tmp", "\(name.prefix(20))")
            #expect(Self.mode(folder).map { $0 & S_IFMT == S_IFDIR && $0 & 0o7777 == 0o700 } == true)
            #expect(Self.names(in: server.folder) == ["open-link", "relay.sock"])
            #expect(Self.names(in: base).isEmpty, "nothing is made where the folder would not do")
            #expect(Client(server.relay.socket) != nil, "the socket there listens")
            #expect(server.removeFolder() && !Self.exists(server.folder))
        }
    }

    @Test func theSocketPathMayBeOneHundredBytesAndNoMore() throws {
        // By the rule alone.
        let tail = "/ornetic-login-XXXXXXXX/relay.sock"
        #expect(tail.utf8.count == 34 && Server.longestSocketPath == 100)
        let fits = "/" + String(repeating: "a", count: 100 - tail.utf8.count - 1)
        #expect(Server.parent(for: URL(fileURLWithPath: fits, isDirectory: true)) == fits)
        #expect(Server.parent(for: URL(fileURLWithPath: fits + "a", isDirectory: true)) == "/private/tmp")
        #expect(Server.parent(for: URL(fileURLWithPath: String(fits.dropLast()), isDirectory: true)) == String(fits.dropLast()))
        // Bytes are counted, not letters, and they are the bytes of the path as the folder is then made with
        // it: a file's address may spell a letter with more bytes than the text it was made from.
        let wide = URL(fileURLWithPath: "/" + String(repeating: "é", count: 40), isDirectory: true)
        #expect(wide.path.count + tail.count <= 100 && wide.path.utf8.count + tail.utf8.count > 100)
        #expect(Server.parent(for: wide) == "/private/tmp")
        let narrow = URL(fileURLWithPath: "/" + String(repeating: "é", count: 10), isDirectory: true)
        #expect(narrow.path.utf8.count > narrow.path.count && narrow.path.utf8.count + tail.utf8.count <= 100)
        #expect(Server.parent(for: narrow).map { Array($0.utf8) } == Array(narrow.path.utf8))
        for letters in 11 ... 39 {
            let url = URL(fileURLWithPath: "/" + String(repeating: "é", count: letters), isDirectory: true)
            let inside = url.path.utf8.count + tail.utf8.count <= 100
            #expect(Server.parent(for: url) == (inside ? url.path : "/private/tmp"), "\(letters) letters")
        }
        // The three characters, anywhere in the path.
        for unfit in ["/a b", "/a%b", "/a:b", "/ab /c", "/%", "/x/y/z:"] {
            #expect(Server.parent(for: URL(fileURLWithPath: unfit, isDirectory: true)) == "/private/tmp", "\(unfit)")
        }
        for fine in ["/a_b", "/a-b.c", "/a+b", "/var/folders/zz/abc_123/T"] {
            #expect(Server.parent(for: URL(fileURLWithPath: fine, isDirectory: true)) == fine, "\(fine)")
        }
        #expect(Server.parent(for: URL(string: "https://example.invalid/tmp")!) == nil)

        // And on the disk: a folder whose socket path is exactly one hundred bytes is used, and its socket works.
        let root = try Self.scratch(short: true)
        defer { Self.discard(root) }
        let helper = root.appendingPathComponent("Helper")
        try Self.makeProgram(helper)
        let pad = 100 - tail.utf8.count - root.path.utf8.count - 1
        try #require(pad >= 1)
        for (extra, inside) in [(0, true), (1, false)] {
            let base = root.appendingPathComponent(String(repeating: "p", count: pad + extra), isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            let server = try Self.opened(Script().dependencies(helper: helper, temporary: base, timing: Server.Timing()))
            defer { _ = server.removeFolder() }
            let parent = (server.folder.path as NSString).deletingLastPathComponent
            #expect(parent == (inside ? base.path : "/private/tmp"), "\(extra) over")
            #expect(server.relay.socket.utf8.count == (inside ? 100 : "/private/tmp".utf8.count + tail.utf8.count))
            #expect(Client(server.relay.socket) != nil)
        }
    }

    @Test func aRelayThatCannotBeOpenedLeavesNothingBehind() throws {
        // A short path, so that every place below is tried itself and none is left for the system's folder.
        let root = try Self.scratch(short: true)
        defer { Self.discard(root) }
        let temporary = root.appendingPathComponent("t", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        let good = root.appendingPathComponent("Helper")
        try Self.makeProgram(good)
        let plain = root.appendingPathComponent("plain")
        try Data("plain".utf8).write(to: plain)
        #expect(symlink(root.path + "/nowhere", root.path + "/dangling") == 0)

        let helpers: [URL?] = [
            nil, plain, root, root.appendingPathComponent("missing"), root.appendingPathComponent("dangling"),
            URL(string: "https://example.invalid/Helper"),
        ]
        for helper in helpers {
            let server = Server.open(Script().dependencies(helper: helper, temporary: temporary, timing: Server.Timing()),
                                     current: { true }, result: { _ in })
            #expect(server == nil, "\(helper?.lastPathComponent ?? "no helper")")
            _ = server?.removeFolder()
        }
        // A temporary folder that is not there, one that is a file, and one that is no folder on this Mac.
        for place in [root.appendingPathComponent("none", isDirectory: true), plain,
                      URL(string: "https://example.invalid/tmp")!] {
            if place.isFileURL { #expect(Server.parent(for: place) == place.path, "the place itself is tried") }
            let server = Server.open(Script().dependencies(helper: good, temporary: place, timing: Server.Timing()),
                                     current: { true }, result: { _ in })
            #expect(server == nil, "\(place.lastPathComponent)")
            _ = server?.removeFolder()
        }
        #expect(Self.names(in: temporary).isEmpty)

        // A helper and a temporary folder as they must be, and still the relay cannot open: the folder for
        // the attempt can be made, and then nothing can be put into it. The folder is taken away again.
        let bare = root.appendingPathComponent("bare", isDirectory: true)
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: false)
        try #require(Self.forbidFiles(in: bare.path))
        let probe = bare.path + "/probe"
        #expect(mkdir(probe, 0o700) == 0, "a folder can be made there")
        let refused = symlink("/nowhere", probe + "/link") != 0 ? errno : 0
        #expect(refused == EACCES, "and nothing can be put into it")
        #expect(rmdir(probe) == 0)
        #expect(Server.parent(for: bare) == bare.path, "the place itself is tried")
        let server = Server.open(Script().dependencies(helper: good, temporary: bare, timing: Server.Timing()),
                                 current: { true }, result: { _ in })
        #expect(server == nil, "nothing could be put into the attempt's folder")
        _ = server?.removeFolder()
        #expect(Self.names(in: bare).isEmpty, "what was made for the attempt is gone again")
        #expect(Self.names(in: root) == ["Helper", "bare", "dangling", "plain", "t"])
    }

    @Test func theFolderIsRemovedWithWhatTheToolLeftInIt() throws {
        try Self.withTrial { trial in
            let folder = trial.server.folder
            try Data("left".utf8).write(to: folder.appendingPathComponent("left-behind"))
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("deeper/still"), withIntermediateDirectories: true)
            try Data("left".utf8).write(to: folder.appendingPathComponent("deeper/still/file"))
            #expect(trial.server.removeFolder())
            #expect(!Self.exists(folder))
            #expect(Self.waitUntil { Client(trial.server.relay.socket) == nil }, "removing the folder closes the relay")
            #expect(!trial.server.confirm())
            #expect(trial.server.removeFolder(), "a folder that is gone counts as removed")
            #expect(Self.names(in: trial.root) == ["Helper"], "only the folder went")
        }
        // Somebody else removed it first.
        try Self.withTrial { trial in
            try FileManager.default.removeItem(at: trial.server.folder)
            #expect(trial.server.removeFolder())
        }
        // A relay that has accepted its link and confirms it is closed by the removal, and confirms no more.
        try Self.withTrial { trial in
            let got = try Self.exchange(trial, trial.good)
            #expect(got.outcomes == trial.accepted)
            #expect(trial.server.confirm())
            #expect(trial.server.removeFolder() && !Self.exists(trial.server.folder))
            #expect(!trial.server.confirm(), "removing the folder closes the relay")
        }
    }

    @Test func aFolderThatIsNotTheOneMadeIsLeftAlone() throws {
        // Another folder stands under the name.
        try Self.withTrial { trial in
            let folder = trial.server.folder
            let aside = trial.root.appendingPathComponent("aside")
            try FileManager.default.moveItem(at: folder, to: aside)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data("kept".utf8).write(to: folder.appendingPathComponent("kept"))
            #expect(!trial.server.removeFolder())
            #expect(Self.names(in: folder) == ["kept"])
            #expect(Self.names(in: aside) == ["open-link", "relay.sock"], "the folder that was moved away is not followed")
        }
        // A link to the folder that was made stands under the name.
        try Self.withTrial { trial in
            let folder = trial.server.folder
            let aside = trial.root.appendingPathComponent("aside")
            try FileManager.default.moveItem(at: folder, to: aside)
            #expect(symlink(aside.path, folder.path) == 0)
            #expect(!trial.server.removeFolder())
            #expect(Self.mode(folder.path).map { $0 & S_IFMT == S_IFLNK } == true)
            #expect(Self.names(in: aside) == ["open-link", "relay.sock"])
        }
        // A file stands under the name.
        try Self.withTrial { trial in
            let folder = trial.server.folder
            try FileManager.default.removeItem(at: folder)
            try Data("a file".utf8).write(to: URL(fileURLWithPath: folder.path))
            #expect(!trial.server.removeFolder())
            #expect(Self.mode(folder.path).map { $0 & S_IFMT == S_IFREG } == true)
        }
        // The same directory under the same name is the one that is removed, whatever its rights are now.
        try Self.withTrial { trial in
            #expect(chmod(trial.server.folder.path, 0o755) == 0)
            #expect(trial.server.removeFolder() && !Self.exists(trial.server.folder))
        }
    }

    // MARK: Finding the helper

    @Test func theHelperIsFoundOnlyInsideAnAppBundle() throws {
        let root = try Self.scratch()
        defer { Self.discard(root) }
        let app = root.appendingPathComponent("Some.app")
        let program = app.appendingPathComponent("Contents/MacOS/Program")
        let helpers = app.appendingPathComponent("Contents/Library/Helpers")
        let helper = helpers.appendingPathComponent("OrneticLinkRelay")
        try FileManager.default.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        try Self.makeProgram(program)

        #expect(Server.helper(for: program) == nil, "no helper in the bundle")
        try Self.makeProgram(helper)
        #expect(Server.helper(for: program)?.path == helper.path)
        #expect(Server.helper(for: program)?.isFileURL == true)
        #expect(chmod(helper.path, 0o644) == 0)
        #expect(Server.helper(for: program) == nil, "a helper that cannot be run")
        try FileManager.default.removeItem(at: helper)
        #expect(symlink(program.path, helper.path) == 0)
        #expect(Server.helper(for: program) == nil, "a link in the helper's place")
        try FileManager.default.removeItem(at: helper)
        try FileManager.default.createDirectory(at: helper, withIntermediateDirectories: false)
        #expect(Server.helper(for: program) == nil, "a folder in the helper's place")

        // A program outside a bundle has no helper, also when one lies beside it.
        let loose = root.appendingPathComponent("loose")
        try FileManager.default.createDirectory(at: loose, withIntermediateDirectories: false)
        try Self.makeProgram(loose.appendingPathComponent("Program"))
        try Self.makeProgram(loose.appendingPathComponent("OrneticLinkRelay"))
        #expect(Server.helper(for: loose.appendingPathComponent("Program")) == nil)
        #expect(Server.helper(for: try Self.built().deletingLastPathComponent().appendingPathComponent("ProfileDeck")) == nil)

        // The rule for the path alone, with every file counting as a program.
        let asked = Kept<[String]>([])
        let any: (String) -> Bool = { path in
            asked.change { $0.append(path) }
            return true
        }
        #expect(Server.helper(for: URL(fileURLWithPath: "/Applications/Ornetic.app/Contents/MacOS/ProfileDeck"), isProgram: any)?.path
            == "/Applications/Ornetic.app/Contents/Library/Helpers/OrneticLinkRelay")
        #expect(Server.helper(for: URL(fileURLWithPath: "/a/b c/Ornetic Debug.app/Contents/MacOS/Any Name"), isProgram: any)?.path
            == "/a/b c/Ornetic Debug.app/Contents/Library/Helpers/OrneticLinkRelay")
        #expect(asked.get() == ["/Applications/Ornetic.app/Contents/Library/Helpers/OrneticLinkRelay",
                                "/a/b c/Ornetic Debug.app/Contents/Library/Helpers/OrneticLinkRelay"])
        let outside = [
            "/Applications/Ornetic.app/Contents/MacOS", "/Applications/Ornetic/Contents/MacOS/ProfileDeck",
            "/Applications/Ornetic.app/Contents/Resources/ProfileDeck", "/Applications/Ornetic.app/MacOS/ProfileDeck",
            "/Applications/Ornetic.app/Contents/MacOS/deeper/ProfileDeck", "/Applications/Ornetic.app/Contents/macos/ProfileDeck",
            "/Applications/Ornetic.app/contents/MacOS/ProfileDeck", "/Applications/Ornetic.APP/Contents/MacOS/ProfileDeck",
            "/.app/Contents/MacOS/ProfileDeck", "/Contents/MacOS/ProfileDeck", "/MacOS/ProfileDeck", "/ProfileDeck", "/",
            "/Applications/Ornetic.app/Contents/MacOS/../MacOS/ProfileDeck",
            "/Applications/Ornetic.app/Contents/Library/Helpers/OrneticLinkRelay",
            // A path that names a bundle in the right shape, and does not say plainly where it is.
            "/Applications/../Ornetic.app/Contents/MacOS/ProfileDeck", "/a/b/../../Ornetic.app/Contents/MacOS/ProfileDeck",
            "/../Ornetic.app/Contents/MacOS/ProfileDeck", "/a/./Ornetic.app/Contents/MacOS/ProfileDeck",
        ]
        #expect(URL(fileURLWithPath: "/Applications/../Ornetic.app/Contents/MacOS/ProfileDeck").pathComponents
            == ["/", "Applications", "..", "Ornetic.app", "Contents", "MacOS", "ProfileDeck"], "such a path is kept as it is given")
        for path in outside {
            #expect(Server.helper(for: URL(fileURLWithPath: path), isProgram: any) == nil, "\(path)")
        }
        #expect(Server.helper(for: nil, isProgram: any) == nil)
        #expect(Server.helper(for: URL(string: "https://example.invalid/Some.app/Contents/MacOS/Program"), isProgram: any) == nil)
        #expect(asked.get().count == 2, "nothing was looked for outside a bundle")
    }

    // MARK: The stand-in

    @Test func theStandInHandsOverWhatItIsToldAndKeepsWhatWasAsked() throws {
        let link = try #require(Self.policy.accept(Array(Self.link(port: Fake.port).utf8)))
        let standIn = StandIn(confirms: [true, false, true])
        let outcomes = Kept<[Outcome]>([])
        let current = Kept(true)
        #expect(!standIn.hand(.link(link)), "nothing is handed over before it is opened")
        #expect(standIn.asksCurrent() == nil && standIn.calls.isEmpty && standIn.tool == nil && !standIn.isClosed)

        let relay = try Self.opened(standIn.opener, current: { current.get() }, result: { outcome in outcomes.change { $0.append(outcome) } })
        #expect(relay.relay == standIn.relay && relay.folder == standIn.folder)
        #expect(relay.relay.browser.hasPrefix("/") && relay.relay.socket.hasPrefix("/"))
        #expect(!Self.exists(relay.folder), "nothing is made on the disk")
        #expect(standIn.asksCurrent() == true)
        current.change { $0 = false }
        #expect(standIn.asksCurrent() == false)

        relay.tool(Fake.tool)
        relay.tool(Server.Tool(pid: 5, group: 5, started: 5))
        #expect(standIn.tool == Fake.tool, "the first tool told is the one that counts")
        #expect(relay.confirm() && !relay.confirm() && relay.confirm() && relay.confirm(), "as scripted, and the last answer stays")
        standIn.script(confirms: [false])
        #expect(!relay.confirm())
        standIn.script(confirms: [true])

        #expect(standIn.hand(.link(link)))
        #expect(outcomes.get() == [.link(link)])
        #expect(!standIn.hand(.refused(.linkNotConfirmed)), "one outcome and no more")
        #expect(outcomes.get().count == 1)

        relay.close()
        #expect(standIn.isClosed && !relay.confirm(), "a closed relay confirms nothing")
        #expect(relay.removeFolder())
        standIn.script(removes: false)
        #expect(!relay.removeFolder())
        #expect(standIn.calls == [.open, .tool(Fake.tool), .tool(Server.Tool(pid: 5, group: 5, started: 5)),
                                  .confirm, .confirm, .confirm, .confirm, .confirm, .close, .confirm, .removeFolder, .removeFolder])
    }

    @Test func theStandInDeliversNothingOnceClosedAndCanFailToOpen() throws {
        let outcomes = Kept<[Outcome]>([])
        let standIn = StandIn(relay: AccountLoginEnvironment.Relay(browser: "/x/open-link", socket: "/x/relay.sock"),
                              folder: URL(fileURLWithPath: "/x", isDirectory: true), confirms: [true])
        let relay = try Self.opened(standIn.opener, result: { outcome in outcomes.change { $0.append(outcome) } })
        #expect(relay.relay.socket == "/x/relay.sock" && relay.folder.path == "/x")
        relay.close()
        #expect(!standIn.hand(.refused(.unknownLink)))
        #expect(outcomes.get().isEmpty)

        // Removing the folder closes too.
        let other = StandIn(confirms: [true])
        let second = try Self.opened(other.opener, result: { outcome in outcomes.change { $0.append(outcome) } })
        #expect(second.confirm())
        #expect(second.removeFolder())
        #expect(other.isClosed && !second.confirm() && !other.hand(.refused(.linkNotConfirmed)))
        #expect(outcomes.get().isEmpty)

        // Without a script the second check fails, as everything that cannot be told does.
        let bare = StandIn()
        let third = try Self.opened(bare.opener)
        #expect(!third.confirm())

        // One that does not open gives nothing, and remembers that it was asked.
        let shut = StandIn(opens: false)
        let unopened = shut.opener({ true }, { _ in })
        #expect(unopened == nil)
        #expect(shut.calls == [.open] && !shut.hand(.refused(.linkNotConfirmed)) && shut.asksCurrent() == nil)
        shut.script(opens: true)
        let late = try Self.opened(shut.opener, result: { outcome in outcomes.change { $0.append(outcome) } })
        #expect(shut.hand(.refused(.unknownLink)) && outcomes.get() == Self.unknown)
        late.close()
        #expect(shut.calls == [.open, .open, .close])

        // Opened once more after it was closed, a stand-in starts over: it is open again, confirms as scripted
        // and hands over one outcome more.
        #expect(shut.isClosed && !late.confirm())
        shut.script(confirms: [true])
        let again = try Self.opened(shut.opener, result: { outcome in outcomes.change { $0.append(outcome) } })
        #expect(!shut.isClosed && again.confirm())
        #expect(shut.hand(.refused(.linkNotConfirmed)) && !shut.hand(.refused(.linkNotConfirmed)))
        #expect(outcomes.get() == Self.unknown + Self.unconfirmed)
        #expect(shut.calls == [.open, .open, .close, .confirm, .open, .confirm])
    }

    // MARK: The real looks, each by itself

    @Test func theRealLookAtASenderReadsTheProcessAtTheOtherEnd() throws {
        let root = try Self.scratch()
        defer { Self.discard(root) }
        let post = try #require(Post(root.path + "/s.sock"))
        let client = try #require(Client(post.path))
        let connection = try #require(post.taken())
        defer { close(connection) }
        let sender = try #require(Server.peer(of: connection))
        let row = try #require(Server.row(getpid()))
        #expect(sender.pid == getpid() && sender.user == getuid() && sender.parent == getppid() && sender.group == getpgrp())
        #expect(sender.started == row.started)
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var name = [CChar](repeating: 0, count: Int(size) + 1)
        #expect(_NSGetExecutablePath(&name, &size) == 0)
        let mine = String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        #expect(sender.program == Server.realPath(mine) && sender.program.hasPrefix("/"))
        #expect(Server.peer(of: connection) == sender, "the same process gives the same answer")

        // Once the other end is closed the look has nothing to read, or reads the same process still when a
        // child that another test is starting at this moment holds the end open for an instant. It never
        // reads someone else.
        client.close()
        let after = Server.peer(of: connection)
        #expect(after == nil || after == sender)
        // Something that is no local connection has no sender.
        #expect(Server.peer(of: -1) == nil)
        let other = try #require(Self.tcp("127.0.0.1", listening: true))
        defer { close(other.socket) }
        #expect(Server.peer(of: other.socket) == nil)
    }

    @Test func theRealStartTimeIsTheOneALoginsRecordIsMadeFrom() throws {
        let mine = Server.tableStart(getpid())
        #expect(mine == AccountLoginLock.tableStart(getpid()))
        let row = try #require(Server.row(getpid()))
        #expect(mine == .at(row.started) && row.parent == getppid() && row.group == getpgrp())
        let now = UInt64(Date().timeIntervalSince1970 * 1_000_000)
        #expect(row.started > 1_600_000_000_000_000 && row.started <= now)
        if let seconds = Subprocess.startTime(getpid()) {
            #expect(row.started / 1_000_000 == seconds || row.started == seconds, "the same moment the runner reads")
        }
        #expect(Server.tableStart(0) == .unknown && Server.tableStart(-1) == .unknown)
        #expect(Server.tableStart(Fake.tool.pid) == .noProcess && Server.row(Fake.tool.pid) == nil)
        #expect(Server.tableStart(1) == AccountLoginLock.tableStart(1))
        let live = Server.Dependencies.live(helper: nil, policy: Self.policy)
        #expect(live.processStart(getpid()) == mine && live.user() == getuid() && live.helper == nil)
        #expect(live.timing == Server.Timing() && live.temporary() == FileManager.default.temporaryDirectory)
        #expect(live.policy == Self.policy)
    }

    /// Whether the real look through the table comes to show exactly these listeners on a port. A child that
    /// another test is starting holds every socket of the test process for an instant, so one look may show
    /// one holder more; the look is taken again until it shows what is there to stay.
    static func shows(_ port: Int, _ listeners: [Server.Listener]) -> Bool {
        waitUntil { Server.tableListeners(on: port) == listeners }
    }

    @Test func theRealLookThroughTheProcessTableSeesWhatListens() throws {
        let group = getpgrp()
        // The test process holds every listener here, so it is the tool.
        let me = Server.Tool(pid: getpid(), group: group, started: 1)
        // The tool's kind of listener.
        let port = try Port()
        #expect(Self.shows(port.number, [Server.Listener(pid: getpid(), group: group, ipv4: true, address: [127, 0, 0, 1])]))
        #expect(Self.waitUntil { Server.fits(Server.tableListeners(on: port.number), tool: me) })
        #expect(!Server.fits(Server.tableListeners(on: port.number), tool: Server.Tool(pid: getpid(), group: group + 1, started: 1)),
                "the tool's group is another")
        #expect(!Server.fits(Server.tableListeners(on: port.number), tool: Server.Tool(pid: Fake.tool.pid, group: group, started: 1)),
                "the tool is another process of the group")
        // On every address.
        let every = try #require(Self.tcp("0.0.0.0", listening: true))
        defer { close(every.socket) }
        #expect(Self.shows(every.port, [Server.Listener(pid: getpid(), group: group, ipv4: true, address: [0, 0, 0, 0])]))
        #expect(!Server.fits(Server.tableListeners(on: every.port), tool: me))
        // On the other loopback.
        let six = try OtherLoopback(listening: true)
        defer { six.stop() }
        #expect(Self.shows(six.number, [Server.Listener(pid: getpid(), group: group, ipv4: false, address: [])]))
        #expect(!Server.fits(Server.tableListeners(on: six.number), tool: me))
        // On every address of both families at once.
        let both = try #require(Self.tcp("::", listening: true, onlySix: false))
        defer { close(both.socket) }
        #expect(Self.shows(both.port, [Server.Listener(pid: getpid(), group: group, ipv4: false, address: [])]))
        #expect(!Server.fits(Server.tableListeners(on: both.port), tool: me))
        // Holding a port without listening on it.
        let held = try #require(Self.tcp("127.0.0.1", listening: false))
        defer { close(held.socket) }
        #expect(Server.tableListeners(on: held.port) == [])
        #expect(!Server.fits(Server.tableListeners(on: held.port), tool: me))
        // No port at all.
        #expect(Server.tableListeners(on: 0) == nil && Server.tableListeners(on: 65_536) == nil && Server.tableListeners(on: -1) == nil)
        // A list of processes that came back full may have left some out: it is not used, whatever it shows.
        #expect(Server.tableListeners(on: port.number, room: 4) == nil && Server.tableListeners(on: port.number, room: 1) == nil)
        #expect(Server.tableListeners(on: port.number, room: 0) == nil && Server.tableListeners(on: port.number, room: -1) == nil)
        #expect(Self.waitUntil { Server.tableListeners(on: port.number, room: 1_000_000)?.map { $0.pid } == [getpid()] },
                "with room to spare the same look shows the listener")

        #expect(!Server.fits(nil, tool: me) && !Server.fits([], tool: me))
        #expect(Server.fits([Fake.listener()], tool: Fake.tool))
        #expect(Server.fits([Fake.listener(), Fake.listener(pid: 3)], tool: Fake.tool))
        #expect(Server.fits([Fake.listener(pid: 3), Fake.listener()], tool: Fake.tool), "in whatever order they are found")
        // The tool itself has to be among the holders: other processes of its group are not enough.
        #expect(!Server.fits([Fake.listener(pid: 3)], tool: Fake.tool))
        #expect(!Server.fits([Fake.listener(pid: 3), Fake.listener(pid: 4)], tool: Fake.tool))
        #expect(!Server.fits([Fake.listener(), Fake.listener(pid: 3, group: 3)], tool: Fake.tool), "one holder is outside the group")
        #expect(!Server.fits([Fake.listener(pid: 3, group: 3)], tool: Fake.tool))
        let pid = Fake.tool.pid
        for group in [0, -1] as [pid_t] {
            #expect(!Server.fits([Fake.listener()], tool: Server.Tool(pid: pid, group: group, started: 1)), "group \(group)")
            #expect(!Server.fits([Fake.listener(group: group)], tool: Server.Tool(pid: pid, group: group, started: 1)), "group \(group)")
        }
        #expect(!Server.fits([Fake.listener(group: nil)], tool: Fake.tool))
        #expect(!Server.fits([Fake.listener(group: nil)], tool: Server.Tool(pid: pid, group: 0, started: 1)))
        // A tool without a number of its own holds nothing.
        for none in [0, -1] as [pid_t] {
            #expect(!Server.fits([Fake.listener(pid: none)], tool: Server.Tool(pid: none, group: Fake.tool.group, started: 1)), "tool \(none)")
        }
    }

    @Test func aListenerSharedWithAProcessOutsideTheGroupDoesNotFit() throws {
        let port = try Port()
        // A child in a group of its own that holds the very same listening socket.
        let outside = try #require(Spawned("/bin/sleep", ["30"], ownGroup: true, inheriting: [port.listening]))
        defer { outside.stop() }
        var found: [Server.Listener] = []
        let both = Self.waitUntil {
            found = Server.tableListeners(on: port.number) ?? []
            return Set(found.map { $0.pid }) == [getpid(), outside.pid]
        }
        #expect(both, "the test process and the child hold it: \(found)")
        #expect(found.first { $0.pid == outside.pid }?.group == outside.pid)
        // Whichever of the two holders is taken for the tool, the other one is outside its group.
        let me = Server.Tool(pid: getpid(), group: getpgrp(), started: 1)
        #expect(!Server.fits(found, tool: me))
        #expect(!Server.fits(found, tool: Server.Tool(pid: outside.pid, group: outside.pid, started: 1)))
        outside.stop()

        // A child in the tool's own group that holds it beside the tool is fine. The tool is the test process.
        let inside = try #require(Spawned("/bin/sleep", ["30"], inheriting: [port.listening]))
        defer { inside.stop() }
        var again: [Server.Listener] = []
        let two = Self.waitUntil {
            again = Server.tableListeners(on: port.number) ?? []
            return Set(again.map { $0.pid }) == [getpid(), inside.pid]
        }
        #expect(two, "the test process and the child hold it: \(again)")
        #expect(Server.fits(again, tool: me))
        // Either of the two holders may be the tool; a tool that is neither of them holds nothing.
        let child = Server.Tool(pid: inside.pid, group: getpgrp(), started: 1)
        #expect(Server.fits(again, tool: child))
        #expect(!Server.fits(again, tool: Server.Tool(pid: Fake.tool.pid, group: getpgrp(), started: 1)))

        // The test process lets its own socket go, and the child holds the listener alone. That is what a
        // program does that listens for itself inside the tool's group: the tool does not hold the port.
        port.stop()
        var last: [Server.Listener] = []
        let alone = Self.waitUntil {
            last = Server.tableListeners(on: port.number) ?? []
            return last.map { $0.pid } == [inside.pid]
        }
        #expect(alone, "the child holds it alone: \(last)")
        #expect(last.first?.group == getpgrp() && last.first?.address == [127, 0, 0, 1], "in the same group, on the loopback")
        #expect(!Server.fits(last, tool: me), "the tool is not among the holders")
        #expect(Server.fits(last, tool: child), "and the same look fits for the process that does hold it")
    }

    @Test func theRealTryAtTheOtherLoopbackTellsWhetherSomethingAnswers() throws {
        // Something listens there.
        let six = try OtherLoopback(listening: true)
        defer { six.stop() }
        #expect(Server.connectedLoopback(port: six.number, within: 3) == .answers)
        #expect(Server.connectedLoopback(port: six.number, within: 0) != .nothing, "no time to tell is not nothing")
        // Nothing was sent to it: the connection that was made ends without a byte.
        var waiting = pollfd(fd: six.socket, events: Int16(POLLIN), revents: 0)
        #expect(poll(&waiting, 1, 3000) == 1)
        let connection = accept(six.socket, nil, nil)
        #expect(connection >= 0)
        if connection >= 0 {
            let got = Self.received(connection, within: 3)
            #expect(got.ended && got.bytes.isEmpty)
            close(connection)
        }
        // Only 127.0.0.1 listens on the number: the try is turned away at once.
        let port = try Port()
        defer { port.stop() }
        let began = Self.clock()
        #expect(Server.connectedLoopback(port: port.number, within: 3) == .nothing)
        #expect(Self.clock() - began < 2, "turned away, not waited out")
        // Nothing has the number at all.
        port.stop()
        #expect(Server.connectedLoopback(port: port.number, within: 3) == .nothing)
        // The number is held there by something that does not listen: no answer comes either way, and when
        // the time is up the try has told nothing.
        let silent = try OtherLoopback(listening: false)
        defer { silent.stop() }
        let waited = Self.clock()
        #expect(Server.connectedLoopback(port: silent.number, within: 0.3) == .unknown)
        #expect(Self.clock() - waited >= 0.25 && Self.clock() - waited < 3)
        // No port at all.
        #expect(Server.connectedLoopback(port: 0, within: 3) == .unknown)
        #expect(Server.connectedLoopback(port: 65_536, within: 3) == .unknown)
    }

    @Test func aFailedTryAtTheOtherLoopbackIsReadCarefully() {
        // Refused, or no such address on this Mac: nothing answers there.
        for problem in [ECONNREFUSED, EADDRNOTAVAIL, EAFNOSUPPORT, EPROTONOSUPPORT, ENETUNREACH, EHOSTUNREACH] {
            #expect(Server.loopback(after: problem) == .nothing, "\(problem)")
        }
        // Everything else says nothing either way.
        for problem in [0, ETIMEDOUT, EINPROGRESS, EACCES, EPERM, ECONNRESET, ENOBUFS, EMFILE, ENFILE, EINTR, EALREADY, EISCONN, EBADF, -1] {
            #expect(Server.loopback(after: problem) == .unknown, "\(problem)")
        }
    }

    // MARK: Fixed values and what is shown

    @Test func theTimesAndNamesAreTheAgreedOnes() {
        let timing = Server.Timing()
        #expect(timing.read == 5 && timing.listenerRetry == 1.5 && timing.listenerPause == 0.05 && timing.otherLoopback == 0.5)
        #expect(Server.queue == 4 && Server.longestSocketPath == 100 && Server.answer == 6)
        #expect(Server.socketName == "relay.sock" && Server.linkName == "open-link" && Server.helperName == "OrneticLinkRelay")
        #expect(Server.fallbackParent == "/private/tmp" && Server.folderTemplate == "ornetic-login-XXXXXXXX")
        #expect(Server.nanoseconds(1.5) == 1_500_000_000 && Server.nanoseconds(0) == 0 && Server.nanoseconds(-1) == 0)
        #expect(Server.nanoseconds(.infinity) == 0 && Server.nanoseconds(.nan) == 0)
    }

    @Test func anOutcomeShowsNothingOfItsLink() throws {
        let text = Self.link(port: Fake.port)
        let link = try #require(Self.policy.accept(Array(text.utf8)))
        let outcome = Outcome.link(link)
        var dumped = ""
        dump(outcome, to: &dumped)
        var held = ""
        dump([outcome], to: &held)
        let shown = [String(describing: outcome), String(reflecting: outcome), "\(outcome)", "\([outcome])",
                     String(describing: Optional(outcome)), dumped, held]
        #expect(shown.allSatisfy { !$0.contains("claude") && !$0.contains("https") && !$0.contains(String(Fake.port)) })
        #expect(shown.allSatisfy { !$0.contains(AccountLoginLinkPolicyTests.state) && !$0.contains(AccountLoginLinkPolicyTests.challenge) })
        #expect(Mirror(reflecting: outcome).children.isEmpty)
        #expect(String(describing: outcome) == "link (not shown)")
        #expect(String(describing: Outcome.refused(.unknownLink)) == "refused (3)")
        #expect(String(reflecting: Outcome.refused(.linkNotConfirmed)) == "refused (4)")
        #expect(Outcome.link(link) == Outcome.link(link) && Outcome.link(link) != Outcome.refused(.unknownLink))
    }
}
