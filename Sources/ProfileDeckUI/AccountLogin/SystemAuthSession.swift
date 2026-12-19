import AppKit
import AuthenticationServices
import Dispatch
import Foundation

/// The system's private browser window for one login. No other file names the system's login session.
///
/// The window is opened on one address and is asked to be private: it is to share no cookies and no site data
/// with the person's browser. macOS takes that as a request and does not say whether it was honoured. The
/// session can never hand anything back to Ornetic: its callback scheme is one nothing uses, and whatever the
/// system reports when the session is over is dropped where it arrives. The address goes to the session and
/// nowhere else: it is not kept, described or noted.
///
/// The system's header does not say which thread reports the end of a session, nor whether cancelling one
/// reports an end at all. So the end is taken on any thread and any number of times, always passed on to the
/// main thread later, and counted there at most once and never after a close.
@MainActor
public enum SystemAuthSession {
    /// The callback scheme given to the system. Ornetic registers no such scheme and the login never uses it;
    /// the system only wants one named.
    static let unusedScheme = "ornetic-login-window-unused"

    /// One session of the system's, as far as the window needs it. `Window` is what the session is shown in
    /// front of: a window of the app's, or in a test any value at all.
    struct Handle<Window> {
        /// Whether the session is set to be private.
        var isPrivate: @MainActor () -> Bool
        /// Shows the session in front of the given window. False when nothing was shown. Called at most once.
        var start: @MainActor (Window) -> Bool
        /// Closes the session's window.
        var cancel: @MainActor () -> Void
    }

    /// How a session is made. The app uses `live`; tests put their own in its place and open no browser.
    struct System<Window>: Sendable {
        /// Makes a session for an address without showing anything. `ended` may be called on any thread, any
        /// number of times, once the session is over for whatever reason.
        var make: @MainActor (_ address: URL, _ ended: @escaping @Sendable () -> Void) -> Handle<Window>
    }

    /// The system's own session.
    static let live = system(ASWebAuthenticationSession.self)

    /// How sessions of one kind are made and used. The app's kind is the system's own. A test names a kind of
    /// its own, one that shows nothing, to see what a session is given and what is asked of it. A session is
    /// asked to be private before anything can show it.
    static func system(_ kind: ASWebAuthenticationSession.Type) -> System<NSWindow> {
        System(make: { address, ended in
            let session = kind.init(url: address, callback: .customScheme(unusedScheme),
                                    completionHandler: dropping(ended))
            session.prefersEphemeralWebBrowserSession = true
            let kept = Kept()
            return Handle(
                isPrivate: { session.prefersEphemeralWebBrowserSession },
                start: { window in
                    let front = Front(window)
                    kept.front = front
                    session.presentationContextProvider = front
                    return session.start()
                },
                cancel: { session.cancel() })
        })
    }

    /// Tells the session which window it belongs to.
    private final class Front: NSObject, ASWebAuthenticationPresentationContextProviding {
        private let window: NSWindow

        init(_ window: NSWindow) {
            self.window = window
        }

        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
    }

    /// Holds the object above for as long as the handle lives, because the session itself holds it weakly.
    @MainActor
    private final class Kept {
        var front: Front?
    }

    /// What the system calls when a session is over. It takes the two values the system reports and reads
    /// neither: only the fact that the session is over is passed on. It belongs to no thread, because the
    /// system may call it on any.
    nonisolated static func dropping(_ ended: @escaping @Sendable () -> Void)
        -> @Sendable (URL?, (any Error)?) -> Void {
        { _, _ in ended() }
    }

    /// One window from its opening to its end.
    @MainActor
    private final class Life<Window> {
        private var handle: Handle<Window>?
        private var closed: (@MainActor () -> Void)?

        /// The window is showing. The session is held from here on, until it ends or is closed.
        func begin(_ handle: Handle<Window>, _ closed: @escaping @MainActor () -> Void) {
            self.handle = handle
            self.closed = closed
        }

        /// The system said the session is over. Only the first time after a start counts, and none after a close.
        func ended() {
            guard let closed else { return }
            self.closed = nil
            handle = nil
            closed()
        }

        /// Closes the window, once. After this the end of the session is no longer passed on.
        func close() {
            guard let handle else { return }
            self.handle = nil
            closed = nil
            handle.cancel()
        }
    }

    /// Opens the private browser window on an address, in front of the window `anchor` names.
    ///
    /// Nil when there is no window to put it in front of, or when macOS showed nothing; `closed` is then never
    /// called. Otherwise `closed` is called once, on the main thread and after this call has returned, when
    /// the window is gone for any reason other than the returned `close`. `close` closes the window once and
    /// does nothing after that, or after the window is gone.
    public static func open(_ address: URL, anchor: @MainActor () -> NSWindow?,
                            closed: @escaping @MainActor () -> Void) -> AccountLoginBrowser? {
        open(address, anchor: anchor, closed: closed, system: live)
    }

    static func open<Window>(_ address: URL, anchor: @MainActor () -> Window?,
                             closed: @escaping @MainActor () -> Void,
                             system: System<Window>) -> AccountLoginBrowser? {
        // Without a window to belong to, no session is made at all.
        guard let window = anchor() else { return nil }
        let life = Life<Window>()
        let handle = system.make(address) {
            // Never at once: whoever opened the window must have its answer before it hears of the end.
            DispatchQueue.main.async { MainActor.assumeIsolated { life.ended() } }
        }
        // A session that is not private is never shown. A start that shows nothing leaves nothing behind:
        // the session is let go here, and an end it may still report finds nothing to tell.
        guard handle.isPrivate(), handle.start(window) else { return nil }
        life.begin(handle, closed)
        return AccountLoginBrowser(close: { life.close() })
    }
}
