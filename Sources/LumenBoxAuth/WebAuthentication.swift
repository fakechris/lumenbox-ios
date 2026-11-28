import AuthenticationServices
import Foundation

public enum WebAuthError: Error, Sendable, Equatable {
    /// The person dismissed the sign-in browser.
    case cancelled
    case failedToStart
    case endedWithoutCallback
}

/// How the sign-in browser is told to come back (`ASWebAuthenticationSession.Callback`).
public enum WebAuthCallback: Sendable, Equatable {
    case customScheme(String)
    /// A universal link: its host must be in the app's Associated Domains entitlement.
    case https(host: String, path: String)
}

/// Sends the person to the sign-in page in the system's authentication browser and gives back the
/// address that browser was sent to. Injected, so a test can answer with a callback URL.
public protocol WebAuthPresenter: Sendable {
    func openSignIn(_ url: URL, callback: WebAuthCallback) async throws -> URL
}

/// `ASWebAuthenticationSession` (`docs/110 §4.1`): the person signs in at the vendor in a session
/// the app never sees, and the browser is sent back to the app's redirect.
@MainActor
public final class ASWebAuthenticationSessionPresenter: WebAuthPresenter {
    private let anchorProvider: @MainActor () -> ASPresentationAnchor

    /// - Parameter anchorProvider: the window the browser sheet is shown from.
    public init(anchorProvider: @escaping @MainActor () -> ASPresentationAnchor) {
        self.anchorProvider = anchorProvider
    }

    public func openSignIn(_ url: URL, callback: WebAuthCallback) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            // The session must outlive this closure until the browser returns.
            let keeper = SessionKeeper()
            let handler: ASWebAuthenticationSession.CompletionHandler = { callbackURL, error in
                if let callbackURL {
                    continuation.resume(returning: callbackURL)
                } else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                    continuation.resume(throwing: WebAuthError.cancelled)
                } else {
                    continuation.resume(throwing: error ?? WebAuthError.endedWithoutCallback)
                }
                keeper.session = nil
                keeper.anchor = nil
            }
            let session: ASWebAuthenticationSession
            if #available(iOS 17.4, macOS 14.4, *) {
                let expected: ASWebAuthenticationSession.Callback
                switch callback {
                case .customScheme(let scheme):
                    expected = .customScheme(scheme)
                case .https(let host, let path):
                    expected = .https(host: host, path: path)
                }
                session = ASWebAuthenticationSession(url: url, callback: expected, completionHandler: handler)
            } else {
                switch callback {
                case .customScheme(let scheme):
                    session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme, completionHandler: handler)
                case .https:
                    // Before 17.4 only a custom scheme can be awaited; an https app link cannot.
                    continuation.resume(throwing: WebAuthError.failedToStart)
                    return
                }
            }
            keeper.session = session
            session.prefersEphemeralWebBrowserSession = true
            // The property is weak: the provider is kept here for as long as the session runs, or
            // the browser would be shown without a window to be shown from.
            let anchor = AnchorProvider(anchorProvider)
            keeper.anchor = anchor
            session.presentationContextProvider = anchor
            guard session.start() else {
                keeper.session = nil
                keeper.anchor = nil
                continuation.resume(throwing: WebAuthError.failedToStart)
                return
            }
        }
    }
}

private final class SessionKeeper: @unchecked Sendable {
    private let lock = NSLock()
    private var held: ASWebAuthenticationSession?
    private var heldAnchor: AnchorProvider?

    var session: ASWebAuthenticationSession? {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }

    var anchor: AnchorProvider? {
        get { lock.withLock { heldAnchor } }
        set { lock.withLock { heldAnchor = newValue } }
    }
}

@MainActor
private final class AnchorProvider: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let anchorProvider: @MainActor () -> ASPresentationAnchor

    init(_ anchorProvider: @escaping @MainActor () -> ASPresentationAnchor) {
        self.anchorProvider = anchorProvider
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchorProvider()
    }
}
