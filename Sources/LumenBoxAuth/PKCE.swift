import CryptoKit
import Foundation
import Security

/// OAuth 2.0 PKCE for a device's sign-in (RFC 7636), as `POST /api/v1/auth/oauth/start` and
/// `POST /api/v1/auth/oauth/exchange` take it: the challenge is `S256`, the verifier is 43 to 128
/// characters of `A-Z a-z 0-9 - . _ ~`.
public struct PKCECode: Sendable, Equatable {
    public static let method = "S256"
    public static let verifierLengthRange = 43...128

    /// Kept in memory only, and only until the exchange: it must never leave the device unhashed.
    public let verifier: String

    /// 32 random bytes as unpadded base64url: 43 characters.
    public static func generate() -> PKCECode {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max) }
        }
        // A 43-character base64url string is always a valid verifier, so this cannot fail.
        return PKCECode(verifier: Self.base64URL(Data(bytes)))!
    }

    public init?(verifier: String) {
        guard Self.verifierLengthRange.contains(verifier.count),
            verifier.unicodeScalars.allSatisfy({ $0.isASCII && Self.verifierAlphabet.contains($0) })
        else { return nil }
        self.verifier = verifier
    }

    /// `BASE64URL(SHA-256(ASCII(verifier)))` without padding: 43 characters.
    public var challenge: String {
        Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    private static let verifierAlphabet: CharacterSet = {
        var set = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        set.insert(charactersIn: "-._~")
        return set
    }()

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
