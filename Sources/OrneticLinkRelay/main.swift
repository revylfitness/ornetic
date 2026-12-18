import Darwin

// The program a login's tool is told to open its link with.
//
// It hands the link to Ornetic over a local socket, waits for one byte that says the link was looked at, and
// ends. It says nothing itself: whatever happens, it ends with status 0 and nothing on either of its streams.
// The link goes to the socket and nowhere else.

/// How long the whole run may take, counted from its own start.
let limit: UInt64 = 5_000_000_000
/// The longest link that is sent, in bytes.
let longest = 4096
/// The longest socket path that is connected to, in bytes. Ornetic never makes a longer one.
let longestPath = 100

/// Nanoseconds on a clock that only moves forward and keeps moving while the Mac sleeps.
func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) }

/// Waits until the socket can be used for `events`, or until `deadline`. True only when it can be used; what
/// the socket then has to say comes from the call made on it next.
func ready(_ socket: Int32, _ events: Int32, by deadline: UInt64) -> Bool {
    while true {
        let moment = now()
        guard moment < deadline else { return false }
        var waiting = pollfd(fd: socket, events: Int16(events), revents: 0)
        let milliseconds = Int32(min((deadline - moment + 999_999) / 1_000_000, limit / 1_000_000))
        let answer = poll(&waiting, 1, milliseconds)
        if answer > 0 { return true }
        if answer < 0, errno != EINTR { return false }
    }
}

/// Sends all of `bytes`, or gives up at `deadline`. True only when every byte was taken.
func deliver(_ socket: Int32, _ bytes: UnsafeRawBufferPointer, by deadline: UInt64) -> Bool {
    guard let base = bytes.baseAddress else { return false }
    var sent = 0
    while sent < bytes.count {
        guard now() < deadline else { return false }
        let taken = send(socket, base + sent, bytes.count - sent, 0)
        if taken > 0 {
            sent += taken
        } else if taken < 0, errno == EINTR {
            continue
        } else if taken < 0, errno == EAGAIN || errno == EWOULDBLOCK {
            guard ready(socket, POLLOUT, by: deadline) else { return false }
        } else {
            return false
        }
    }
    return true
}

/// Connects to the socket at `path`, or gives up at `deadline`. The socket never waits by itself and never
/// raises the signal for a closed connection. Nil when no connection was made.
func connected(to path: UnsafePointer<CChar>, by deadline: UInt64) -> Int32? {
    var address = sockaddr_un()
    let room = MemoryLayout.size(ofValue: address.sun_path)
    let length = strlen(path)
    // A path that is not whole, that is longer than any path Ornetic makes, or that does not fit with its
    // closing zero, names no socket.
    guard length >= 1, length <= longestPath, length < room, path[0] == CChar(UInt8(ascii: "/")) else { return nil }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyMemory(from: UnsafeRawBufferPointer(start: path, count: length)) }

    let made = socket(AF_UNIX, SOCK_STREAM, 0)
    guard made >= 0 else { return nil }
    var on: Int32 = 1
    guard setsockopt(made, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
          fcntl(made, F_SETFD, FD_CLOEXEC) == 0,
          fcntl(made, F_SETFL, O_NONBLOCK) == 0
    else {
        close(made)
        return nil
    }
    let answer = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(made, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    if answer == 0 { return made }
    // A connection that is still being made is waited for, and then asked how it went.
    if errno == EINPROGRESS || errno == EINTR, ready(made, POLLOUT, by: deadline) {
        var problem: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(made, SOL_SOCKET, SO_ERROR, &problem, &size) == 0, problem == 0 { return made }
    }
    close(made)
    return nil
}

/// Hands the one argument to Ornetic. Every way out of here is silent.
func relay(startedAt start: UInt64) {
    let deadline = start + limit
    // Exactly one argument, read as the bytes it was given in.
    guard CommandLine.argc == 2, let link = CommandLine.unsafeArgv[1] else { return }
    let count = strlen(link)
    let opening = "https://"
    guard count >= 1, count <= longest, count >= opening.utf8.count, strncmp(link, opening, opening.utf8.count) == 0
    else { return }
    // Where to send it comes from this one variable and from nowhere else.
    guard let path = getenv("ORNETIC_LOGIN_SOCKET") else { return }
    guard let socket = connected(to: path, by: deadline) else { return }
    defer { close(socket) }

    // Four bytes of length, most significant first, and then the link.
    var message = [UInt8](repeating: 0, count: 4 + count)
    message[0] = UInt8(truncatingIfNeeded: count >> 24)
    message[1] = UInt8(truncatingIfNeeded: count >> 16)
    message[2] = UInt8(truncatingIfNeeded: count >> 8)
    message[3] = UInt8(truncatingIfNeeded: count)
    message.withUnsafeMutableBytes { $0.baseAddress?.advanced(by: 4).copyMemory(from: link, byteCount: count) }
    guard message.withUnsafeBytes({ deliver(socket, $0, by: deadline) }) else { return }
    // Nothing more follows. The other side reads up to this end and then looks at who sent it, which is why
    // this program stays until it is answered or its time is up.
    guard shutdown(socket, SHUT_WR) == 0 else { return }
    var answer: UInt8 = 0
    while ready(socket, POLLIN, by: deadline) {
        let got = recv(socket, &answer, 1, 0)
        if got < 0, errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
        return
    }
}

let start = now()
// A connection closed by the other side ends a send with an error, never the program with a signal.
signal(SIGPIPE, SIG_IGN)
relay(startedAt: start)
exit(0)
