import Foundation
import LumenBoxContract
import LumenBoxRelay
import LumenBoxTransport
import Observation

/// Whether this device may use the desktop clipboard here (`GET /api/v1/me`): the person is a
/// driver or an Admin, and the credential carries `desktop:clipboard`.
public struct DesktopClipboardPermission: Sendable, Equatable {
    public static let scope = "desktop:clipboard"

    public let isDriverOrAdmin: Bool
    public let hasScope: Bool

    public var isAllowed: Bool { isDriverOrAdmin && hasScope }

    public init(role: OpenEnum<PersonRole>, scopes: [String]) {
        // A role this build does not know is left for the server to judge.
        isDriverOrAdmin = role != .known(.viewer)
        hasScope = scopes.contains(Self.scope)
    }
}

/// Why the desktop clipboard could not be used. The app turns each case into localised copy.
public enum DesktopClipboardProblem: Error, Equatable, Sendable {
    /// Asked to bring the phone's clipboard over with nothing on it; nothing was sent.
    case emptyClipboard
    /// The credential does not carry `desktop:clipboard` (`api-scope-needed`).
    case scopeNeeded
    /// Using a desktop clipboard takes a driver or an Admin (`desktop-clipboard-refused`).
    case driveRoleRequired
    /// The agent's sandbox has no desktop to reach now (`desktop-unavailable`).
    case desktopUnavailable
    /// The server is older than this operation (`api-operation-unknown`, or a 404 that is not the
    /// server's own answer).
    case serverTooOld
    /// No such desktop, or none this device may read (`api-not-found`).
    case desktopNotFound
    /// The sandbox could not do it (`desktop-clipboard-failed`).
    case desktopFailed
    /// The person no longer has access, or the device was removed or signed out (`access-removed`).
    case accessRemoved
    case notSignedIn
    case offline
    case disconnected
    case unexpected

    /// What a refusal says, from its status and the server's own code.
    static func of(_ response: TransportResponse) -> DesktopClipboardProblem {
        if let code = (try? JSONDecoder().decode(ApiErrorEnvelope.self, from: response.body))?.code,
            let problem = Self.problem(code: code)
        {
            return problem
        }
        switch response.statusCode {
        case 401: return .notSignedIn
        // Not the server's own answer: an older server's page, or a proxy's.
        case 404: return .serverTooOld
        default: return .unexpected
        }
    }

    /// What a failure to reach the server says.
    static func of(_ error: Error) -> DesktopClipboardProblem {
        if let problem = error as? DesktopClipboardProblem { return problem }
        if let problem = Self.problem(code: (error as? ApiErrorEnvelope)?.code ?? "") { return problem }
        if error is RelayMuxError { return .disconnected }
        if error is URLError { return .offline }
        return .unexpected
    }

    private static func problem(code: String) -> DesktopClipboardProblem? {
        switch code {
        case "access-removed": .accessRemoved
        case "api-credential-needed", "api-credential-invalid", "api-credential-expired": .notSignedIn
        case "api-scope-needed": .scopeNeeded
        case "desktop-clipboard-refused": .driveRoleRequired
        case "desktop-unavailable": .desktopUnavailable
        // The server has no such operation; one that has it says which desktop is missing.
        case "api-operation-unknown": .serverTooOld
        case "api-not-found": .desktopNotFound
        case "desktop-clipboard-failed": .desktopFailed
        default: nil
        }
    }
}

/// The desktop clipboard of one agent (`POST /api/v1/desktops/{agentId}/clipboard`, `INV-2668`):
/// text goes from the phone to the desktop, and comes back the same way, over the installation's
/// own way in — an organisation's HTTPS or a personal Mac's encrypted relay session. Nothing
/// reaches the desktop beyond its clipboard unless a paste is asked for, which goes into whatever
/// window is active there. The desktop stream itself stays read-only.
public struct DesktopClipboardClient: Sendable {
    private let transportProvider: @Sendable () async throws -> any APITransport

    public init(transportProvider: @escaping @Sendable () async throws -> any APITransport) {
        self.transportProvider = transportProvider
    }

    /// Whether this device may use the desktop clipboard here.
    public func permission() async throws -> DesktopClipboardPermission {
        let transport = try await transportProvider()
        let response = try await transport.send(TransportRequest(method: "GET", path: "/api/v1/me"))
        guard (200..<300).contains(response.statusCode) else {
            throw DesktopClipboardProblem.of(response)
        }
        let me = try JSONDecoder().decode(Me.self, from: response.body)
        return DesktopClipboardPermission(role: me.role, scopes: me.credential.scopes)
    }

    /// Puts `text` on the desktop's clipboard, and pastes it into the active window there when
    /// `paste`. What the desktop's clipboard holds afterwards is the answer.
    public func write(_ text: String, paste: Bool, agentID: String) async throws -> DesktopClipboardResult {
        try await send(DesktopClipboardRequest(text: text, paste: paste), agentID: agentID)
    }

    /// The desktop's clipboard as it stands; nothing is written there.
    public func read(agentID: String) async throws -> DesktopClipboardResult {
        try await send(DesktopClipboardRequest(), agentID: agentID)
    }

    private func send(_ request: DesktopClipboardRequest, agentID: String) async throws -> DesktopClipboardResult {
        let agent = try ReadOnlyDesktopClient.pathSegment(agentID)
        let transport = try await transportProvider()
        // Every call is its own: a `POST` goes with an `Idempotency-Key` made for it, so a retry
        // repeats the first answer and never the operation.
        let response = try await transport.send(
            TransportRequest(
                method: "POST",
                path: "/api/v1/desktops/\(agent)/clipboard",
                headers: ["content-type": "application/json"],
                body: try JSONEncoder().encode(request)
            )
        )
        guard (200..<300).contains(response.statusCode) else {
            throw DesktopClipboardProblem.of(response)
        }
        return try JSONDecoder().decode(DesktopClipboardResult.self, from: response.body)
    }
}

/// The two actions under the desktop picture (`INV-2668`) and what they said. One request at a
/// time, each with its own `Idempotency-Key`. The phone's clipboard is read and written through
/// what the app hands in, so nothing here touches UIKit, and what came from the desktop is never
/// kept here: it goes to the phone's clipboard and the word of it says only that.
@MainActor
@Observable
public final class DesktopClipboardFlow {
    /// What an action did.
    public enum Outcome: Equatable, Sendable {
        case pasted
        /// On the desktop's clipboard, not pasted: the box there does not paste directly.
        case copiedToDesktop
        case desktopClipboardEmpty
        case copiedToPhone
    }

    /// The last thing said; `nil` until one was.
    public enum Word: Equatable, Sendable {
        case done(Outcome)
        case refused(DesktopClipboardProblem)
    }

    /// Whether this device may use the clipboard here, once read; `nil` until then, and after a
    /// reading that failed — the server decides then, and says so.
    public private(set) var permission: DesktopClipboardPermission?
    public private(set) var isBusy = false
    public private(set) var word: Word?

    private let client: DesktopClipboardClient
    private let readPhoneClipboard: @MainActor () -> String?
    private let writePhoneClipboard: @MainActor (String) -> Void

    public init(
        client: DesktopClipboardClient,
        readPhoneClipboard: @escaping @MainActor () -> String?,
        writePhoneClipboard: @escaping @MainActor (String) -> Void
    ) {
        self.client = client
        self.readPhoneClipboard = readPhoneClipboard
        self.writePhoneClipboard = writePhoneClipboard
    }

    /// Whether the actions are offered: what was read says so, or nothing was.
    public var isOffered: Bool { permission?.isAllowed ?? true }

    /// Reads whether this device may use the clipboard here. A reading that fails changes nothing:
    /// the actions stay offered, and the server's refusal says why if it is asked.
    public func loadPermission() async {
        do {
            permission = try await client.permission()
        } catch {
            permission = nil
        }
    }

    /// Brings the phone's clipboard to the desktop and pastes it there. Nothing is sent when the
    /// clipboard is empty.
    public func pasteToDesktop(agentID: String) async {
        guard !isBusy else { return }
        guard let text = readPhoneClipboard(), !text.isEmpty else {
            word = .refused(.emptyClipboard)
            return
        }
        await act(
            { try await client.write(text, paste: true, agentID: agentID) },
            then: { $0.pasted == true ? .pasted : .copiedToDesktop }
        )
    }

    /// Brings the desktop's clipboard to the phone as it is, without showing it.
    public func copyFromDesktop(agentID: String) async {
        guard !isBusy else { return }
        await act(
            { try await client.read(agentID: agentID) },
            then: { result in
                guard !result.text.isEmpty else { return .desktopClipboardEmpty }
                writePhoneClipboard(result.text)
                return .copiedToPhone
            }
        )
    }

    /// One action from end to end: busy while the request is under way, so the other waits; the
    /// word of what was asked is not kept from before; a failure is said as what it is.
    private func act(
        _ request: () async throws -> DesktopClipboardResult,
        then outcome: (DesktopClipboardResult) -> Outcome
    ) async {
        isBusy = true
        word = nil
        defer { isBusy = false }
        do {
            word = .done(outcome(try await request()))
        } catch {
            word = .refused(DesktopClipboardProblem.of(error))
        }
    }
}

/// User-facing strings for the clipboard actions, as `ReadOnlyDesktopViewerCopy` is for the screen:
/// the host app supplies localised ones from its String Catalog, and the library keeps English.
public struct DesktopClipboardCopy: Sendable {
    public let pasteButton: String
    public let copyButton: String
    public let working: String
    /// Offered for neither: why, said while the actions are disabled.
    public let needsDriveRole: String
    public let needsScope: String
    public let outcome: @Sendable (DesktopClipboardFlow.Outcome) -> String
    public let problem: @Sendable (DesktopClipboardProblem) -> String

    public init(
        pasteButton: String,
        copyButton: String,
        working: String,
        needsDriveRole: String,
        needsScope: String,
        outcome: @escaping @Sendable (DesktopClipboardFlow.Outcome) -> String,
        problem: @escaping @Sendable (DesktopClipboardProblem) -> String
    ) {
        self.pasteButton = pasteButton
        self.copyButton = copyButton
        self.working = working
        self.needsDriveRole = needsDriveRole
        self.needsScope = needsScope
        self.outcome = outcome
        self.problem = problem
    }

    public static let english = DesktopClipboardCopy(
        pasteButton: "Paste to desktop",
        copyButton: "Copy from desktop",
        working: "Using the desktop clipboard…",
        needsDriveRole: "Using the desktop clipboard takes a driver or an Admin.",
        needsScope: "This sign-in does not include the desktop clipboard. Ask your admin to update the server, then sign in or pair again.",
        outcome: Self.outcome,
        problem: Self.problem
    )

    private static func outcome(_ outcome: DesktopClipboardFlow.Outcome) -> String {
        switch outcome {
        case .pasted: "Pasted into the desktop."
        case .copiedToDesktop: "Text is on the desktop's clipboard. Update the sandbox there for it to paste directly."
        case .desktopClipboardEmpty: "The desktop clipboard is empty."
        case .copiedToPhone: "Copied to this phone."
        }
    }

    private static func problem(_ problem: DesktopClipboardProblem) -> String {
        switch problem {
        case .emptyClipboard: "The phone's clipboard is empty. Copy text first."
        case .scopeNeeded: english.needsScope
        case .driveRoleRequired: english.needsDriveRole
        case .desktopUnavailable: "The desktop is unavailable. Start the sandbox or reconnect, then try again."
        case .serverTooOld: "Update the LumenBox server to use the desktop clipboard."
        case .desktopNotFound: "This desktop can no longer be reached. Choose another, or ask your admin for access."
        case .desktopFailed: "The desktop clipboard could not be used. Check the connection and try again."
        case .accessRemoved: "This device no longer has access to the organisation."
        case .notSignedIn: "Sign in again to use the desktop clipboard."
        case .offline: "Could not reach the server. Check your connection and try again."
        case .disconnected: "The Mac is not connected right now. Wait for it to reconnect, then try again."
        case .unexpected: "The desktop clipboard could not be used. Try again."
        }
    }
}
