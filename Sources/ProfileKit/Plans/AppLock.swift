import Foundation

/// An exclusive `flock` on the app data folder, so the app and `pdctl` never apply or settle changes at the same time.
///
/// The lock belongs to the open file, not the process: a child that inherits the descriptor (plugin commands get it
/// on fd 3) keeps it held until the child exits, even if Ornetic dies. One owner holds it, and only it releases.
/// Nothing acquires while already holding it: two `open()`s in one process conflict like two processes.
public final class AppLock: @unchecked Sendable {
    public enum Acquire {
        case acquired(AppLock)
        /// Still held by someone else at the deadline.
        case busy
        /// The lock file couldn't be opened or locked (errno). Callers fail closed.
        case error(Int32)

        public var lock: AppLock? { if case .acquired(let l) = self { l } else { nil } }
    }

    /// How long a user's apply waits for another change to finish (plan §2.9).
    public static let userDeadline: TimeInterval = 240
    static let pollInterval: TimeInterval = 0.2

    public static let busyMessage = "Another change is still running. Try again in a moment."
    public static let waitingMessage = "Waiting for another Ornetic change to finish…"

    /// The locked descriptor. Plugin commands inherit it on fd 3.
    public let fd: Int32
    private let state = NSLock()
    private var released = false

    private init(fd: Int32) { self.fd = fd }

    deinit {
        // Closing alone never unlocks while a child still has the file open; only `release()` does.
        if !released { close(fd) }
    }

    /// Unlocks and closes, once. Unlocking frees the lock for every holder of the file, so callers never release
    /// while a child that inherited it is alive.
    public func release() {
        state.lock(); defer { state.unlock() }
        guard !released else { return }
        released = true
        flock(fd, LOCK_UN)
        close(fd)
    }

    /// Close our descriptor without unlocking an inherited descriptor still owned by a supervised writer.
    func closeOwner() {
        state.lock(); defer { state.unlock() }
        guard !released else { return }
        released = true
        close(fd)
    }

    public var isReleased: Bool { state.lock(); defer { state.unlock() }; return released }

    static func lockFile(_ env: PDEnvironment) -> URL { env.appSupport.appendingPathComponent(".lock") }

    /// One attempt that doesn't wait (the coordinator's way in).
    public static func tryAcquire(_ env: PDEnvironment) -> Acquire { acquire(env, deadline: 0) }

    /// Polls with `LOCK_NB` every 200 ms until `deadline` seconds have passed on a monotonic clock.
    /// `waiting` runs once, after the first busy attempt.
    public static func acquire(_ env: PDEnvironment, deadline: TimeInterval, waiting: (() -> Void)? = nil) -> Acquire {
        acquire(env, deadline: deadline, waiting: waiting, attempt: { flock($0, LOCK_EX | LOCK_NB) == 0 ? 0 : errno }, clock: .system)
    }

    struct Clock: Sendable {
        var now: @Sendable () -> TimeInterval
        var sleep: @Sendable (TimeInterval) -> Void

        static let system = Clock(
            now: { TimeInterval(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000 },
            sleep: { usleep(useconds_t(max(0, $0) * 1_000_000)) }
        )
    }

    /// `attempt` returns 0 when locked, else an errno. Tests inject it and the clock.
    static func acquire(_ env: PDEnvironment, deadline: TimeInterval, waiting: (() -> Void)?,
                        attempt: (Int32) -> Int32, clock: Clock) -> Acquire {
        do { try FileOps.ensureDirectory(env.appSupport) } catch { return .error(EIO) }
        let fd = open(lockFile(env).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .error(errno) }
        let end = clock.now() + deadline
        var announced = false
        while true {
            let e = attempt(fd)
            if e == 0 { return .acquired(AppLock(fd: fd)) }
            if e == EINTR, clock.now() < end { continue }
            guard e == EWOULDBLOCK || e == EINTR else { close(fd); return .error(e) }
            let now = clock.now()
            if now >= end { close(fd); return .busy }
            if !announced { announced = true; waiting?() }
            clock.sleep(min(pollInterval, end - now))
        }
    }

    /// The text for a failed acquire.
    public static func message(_ a: Acquire) -> String? {
        switch a {
        case .acquired: nil
        case .busy: busyMessage
        case .error(let e): "Couldn't lock Ornetic's data folder: \(String(cString: strerror(e)))"
        }
    }
}
