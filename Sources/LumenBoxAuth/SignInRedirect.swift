import Foundation

public enum SignInRedirectError: Error, Sendable, Equatable {
    /// Not an address a sign-in may return to (a fragment, credentials, or some other scheme).
    case notAccepted(String)
}

/// Where the sign-in's browser comes back to with the code (`POST /api/v1/auth/oauth/start`
/// `redirectUri`). The server adds `code` and `state` to it, and at the exchange checks that the
/// app names it again, character for character (`docs/110 §4.4`).
///
/// `docs/110 §4.4` requires both apps, before general availability, to receive the code on a
/// verified https app link (iOS Universal Links) rather than only on the `lumenbox:` scheme, which
/// any other app on the phone can also register. The server today still answers every `https:`
/// address with `api-param-invalid`, so `SignInRedirect.default` is the scheme form; moving is one
/// line here plus the Associated Domains entitlement, and both forms parse the same way.
public struct SignInRedirect: Sendable, Hashable {
    public static let customScheme = "lumenbox://oauth/callback"
    public static let `default` = SignInRedirect(uri: customScheme)

    /// Exactly the string sent to the server, both at the start and at the exchange.
    public let uri: String

    public init(uri: String) {
        self.uri = uri
    }

    /// Whether the server accepts the address today, and whether this app can be sent back to it.
    public func validate() throws {
        guard let parts = URLComponents(string: uri), let scheme = parts.scheme?.lowercased() else {
            throw SignInRedirectError.notAccepted(uri)
        }
        guard parts.fragment == nil, parts.user == nil, parts.password == nil, parts.query == nil else {
            throw SignInRedirectError.notAccepted(uri)
        }
        switch scheme {
        case "lumenbox":
            break
        case "http":
            guard ["127.0.0.1", "[::1]", "::1"].contains(parts.host ?? ""), parts.port != nil else {
                throw SignInRedirectError.notAccepted(uri)
            }
        case "https":
            guard let host = parts.host, !host.isEmpty else { throw SignInRedirectError.notAccepted(uri) }
        default:
            throw SignInRedirectError.notAccepted(uri)
        }
    }

    private var parts: URLComponents? { URLComponents(string: uri) }

    /// What `ASWebAuthenticationSession` is told to wait for: the scheme, or the https app link
    /// (a universal link, recognized by its host and path).
    public var webAuthCallback: WebAuthCallback {
        guard let parts, let scheme = parts.scheme?.lowercased() else { return .customScheme("") }
        if scheme == "https" {
            return .https(host: parts.host ?? "", path: parts.percentEncodedPath)
        }
        return .customScheme(scheme)
    }

    /// Whether `url` is this address with parameters added: same scheme, host, port, and path.
    public func matches(_ url: URL) -> Bool {
        guard let mine = parts, let theirs = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }
        return mine.scheme?.lowercased() == theirs.scheme?.lowercased()
            && mine.host == theirs.host
            && mine.port == theirs.port
            && mine.percentEncodedPath == theirs.percentEncodedPath
    }
}

/// What an address the app was opened with is, as far as sign-in goes (`INV-2666`).
public enum SignInCallbackArrival: Sendable, Equatable {
    /// Not the sign-in's address: another link, for the app's own routing.
    case other
    /// The sign-in's address, with a sign-in under way: the sign-in's own to take.
    case expected
    /// The sign-in's address with none under way: what is left of one that was given up, or whose
    /// browser was left open past its time. Said to the person, who is asked to sign in again.
    case stale
}

public extension SignInCallbackParser {
    static func arrival(of url: URL, signingIn: Bool, to redirect: SignInRedirect = .default) -> SignInCallbackArrival {
        guard redirect.matches(url) else { return .other }
        return signingIn ? .expected : .stale
    }
}

/// What came back on the redirect: a code to exchange, or the vendor's refusal.
public enum SignInCallback: Sendable, Equatable {
    case code(String)
    case refused(code: String, description: String?)
}

public enum SignInCallbackError: Error, Sendable, Equatable {
    /// The address is not the one this sign-in started with.
    case notMyCallback
    /// The `state` is not the one this sign-in sent: somebody else's sign-in, or a replay.
    case unexpectedState
    case missingCode
}

public enum SignInCallbackParser {
    /// Reads the code (or the refusal) the server sent to `redirect`, checking `state` first.
    public static func parse(_ url: URL, to redirect: SignInRedirect, expectedState: String?) throws -> SignInCallback {
        guard redirect.matches(url), let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery else {
            throw SignInCallbackError.notMyCallback
        }
        // The parameters are form-encoded (RFC 6749 §4.1.2): `+` is a space, `%2B` a plus. `URLComponents`
        // already took the percent-escapes, so it cannot tell the two apart; the raw query can.
        var values: [String: String] = [:]
        for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = formDecoded(String(parts[0]))
            if values[name] == nil { values[name] = parts.count > 1 ? formDecoded(String(parts[1])) : "" }
        }
        func first(_ name: String) -> String? {
            values[name]
        }
        if let expectedState {
            guard first("state") == expectedState else { throw SignInCallbackError.unexpectedState }
        }
        if let error = first("error") {
            return .refused(code: error, description: first("error_description"))
        }
        guard let code = first("code"), !code.isEmpty else { throw SignInCallbackError.missingCode }
        return .code(code)
    }

    private static func formDecoded(_ part: String) -> String {
        (part.removingPercentEncoding ?? part).replacingOccurrences(of: "+", with: " ")
    }
}
