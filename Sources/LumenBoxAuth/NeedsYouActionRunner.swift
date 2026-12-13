import Foundation
import LumenBoxContract
import LumenBoxPush
import LumenBoxStorage

/// What came of a button tapped under a "needs you" banner (`INV-2699`), answered without the app
/// being opened.
public enum NeedsYouActionOutcome: Equatable, Sendable {
    /// Allowed for this one call, and the installation took it.
    case allowed
    /// Refused, and the installation took it.
    case refused
    /// The answer could not reach the installation to be taken now, and is kept in the outbound
    /// queue under the `Idempotency-Key` it was first given, to replay on the next reading. Never
    /// silent: the person is told it has not been taken yet.
    case keptToGo
    /// The item is no longer among what waits: it was answered, or ran out, since the banner arrived.
    case noLongerWaits
    /// The item no longer offers what the banner offered, came to need a proof, or the app's own
    /// lock is on: nothing was decided in the background; it is for the app.
    case needsTheApp
    /// The installation is gone from this phone, or was signed in again since the banner arrived:
    /// nothing of it is asked.
    case notThisSignIn
    /// What waits could not be read now, so nothing was decided — never on a list kept from before.
    case unreadable(InstallationProblem)
    /// The installation refused the answer.
    case refusedByServer(InstallationProblem)
    /// The background execution deadline ran out before the answer finished: handled as a failure,
    /// never abandoned silently.
    case timedOut

    /// Whether the notification is removed without another word: only when the answer was taken, or
    /// when the banner belonged to another sign-in. Anything else replaces the banner with why
    /// (`INV-2699`): a failure nobody sees is taken for a yes.
    public var goesUnsaid: Bool {
        self == .allowed || self == .refused || self == .notThisSignIn
    }
}

/// Localized templates for replacement notifications when a banner action cannot finish silently
/// (`INV-2699`). Supplied by the app from `App/Localizable.xcstrings` so the package stays testable.
public struct NeedsYouActionCopy: Sendable {
    public let noLongerWaits: String
    public let needsVerifying: String
    public let unlockToConfirm: String
    public let allowCannotReach: @Sendable (_ installationName: String) -> String
    public let denyCannotReach: @Sendable (_ installationName: String) -> String
    public let allowKeptToGo: @Sendable (_ installationName: String) -> String
    public let denyKeptToGo: @Sendable (_ installationName: String) -> String
    public let allowSignInAgain: String
    public let denySignInAgain: String
    public let allowExpired: String
    public let denyExpired: String
    public let allowFailed: String
    public let denyFailed: String
    public let openToHandle: String

    public init(
        noLongerWaits: String,
        needsVerifying: String,
        unlockToConfirm: String,
        allowCannotReach: @escaping @Sendable (_ installationName: String) -> String,
        denyCannotReach: @escaping @Sendable (_ installationName: String) -> String,
        allowKeptToGo: @escaping @Sendable (_ installationName: String) -> String,
        denyKeptToGo: @escaping @Sendable (_ installationName: String) -> String,
        allowSignInAgain: String,
        denySignInAgain: String,
        allowExpired: String,
        denyExpired: String,
        allowFailed: String,
        denyFailed: String,
        openToHandle: String
    ) {
        self.noLongerWaits = noLongerWaits
        self.needsVerifying = needsVerifying
        self.unlockToConfirm = unlockToConfirm
        self.allowCannotReach = allowCannotReach
        self.denyCannotReach = denyCannotReach
        self.allowKeptToGo = allowKeptToGo
        self.denyKeptToGo = denyKeptToGo
        self.allowSignInAgain = allowSignInAgain
        self.denySignInAgain = denySignInAgain
        self.allowExpired = allowExpired
        self.denyExpired = denyExpired
        self.allowFailed = allowFailed
        self.denyFailed = denyFailed
        self.openToHandle = openToHandle
    }
}

/// The replacement notification posted in place of a tapped banner whenever a background action
/// did not finish silently (`INV-2699`): its title says why, its body names the item without
/// leaking sensitive details, it carries no quick-action buttons (`category` is always nil), and
/// its `reference` routes a tap straight to the recoverable dock card.
public struct NeedsYouActionNotice: Equatable, Sendable {
    public let title: String
    public let body: String
    public let reference: WakeNotificationReference
    /// A failure or status notice never carries quick-action buttons: tapping it opens the app.
    public let category: NeedsYouNotificationCategory? = nil

    /// Returns the notice to post in place of the tapped banner, or `nil` when the banner should be
    /// removed without posting another (`outcome.goesUnsaid`).
    public static func make(
        outcome: NeedsYouActionOutcome,
        action: NeedsYouQuickAction,
        installationName: String,
        bannerTitle: String,
        reference: WakeNotificationReference,
        appLocked: Bool = false,
        copy: NeedsYouActionCopy
    ) -> NeedsYouActionNotice? {
        guard !outcome.goesUnsaid else { return nil }
        let isDeny = action == .deny
        let title: String
        switch outcome {
        case .allowed, .refused, .notThisSignIn:
            return nil
        case .noLongerWaits:
            title = copy.noLongerWaits
        case .needsTheApp:
            title = appLocked ? copy.unlockToConfirm : copy.needsVerifying
        case .keptToGo:
            title = isDeny ? copy.denyKeptToGo(installationName) : copy.allowKeptToGo(installationName)
        case .timedOut:
            title = isDeny ? copy.denyCannotReach(installationName) : copy.allowCannotReach(installationName)
        case .unreadable(let problem), .refusedByServer(let problem):
            if problem.needsSignInAgain {
                title = isDeny ? copy.denySignInAgain : copy.allowSignInAgain
            } else if problem.isExpiredOrGone {
                title = isDeny ? copy.denyExpired : copy.allowExpired
            } else if problem == .offline {
                title = isDeny ? copy.denyCannotReach(installationName) : copy.allowCannotReach(installationName)
            } else {
                title = isDeny ? copy.denyFailed : copy.allowFailed
            }
        }
        let trimmed = bannerTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = (!trimmed.isEmpty && trimmed != WakeNotificationResolver.fallbackTitle)
            ? trimmed
            : copy.openToHandle
        return NeedsYouActionNotice(title: title, body: body, reference: reference)
    }
}

/// Answers an item from a button tapped under a banner, without the app (`INV-2699`): on the list as
/// it is read now, never on what the banner remembers or on what was kept from before, and only
/// where the item still offers what the banner offered.
public enum NeedsYouActionRunner {
    /// Budget inside the ~30 s iOS gives a background notification action, leaving time to post a
    /// replacement failure notice if the installation (e.g. a waking personal Mac over relay) does
    /// not answer in time.
    public static let defaultTimeout: Duration = .seconds(25)

    /// - Parameters:
    ///   - action: the button tapped under the banner.
    ///   - itemId: the item named by the banner's `userInfo`.
    ///   - connection: the installation named by the banner.
    ///   - deliveredAt: when the banner was delivered, checked against `sessions`.
    ///   - sessions: sign-in ledger; banners from a replaced sign-in ask nothing.
    ///   - appLocked: when the app's own lock is on, nothing is decided in the background.
    ///   - timeout: optional overall deadline; exceeding it ends in `.timedOut`.
    ///   - inbox: the installation's inbox flow.
    ///   - now: clock for the dock receipt when the server took the answer.
    ///   - prepare: optional pre-read connection step (e.g. waking a relay session) run inside the
    ///     deadline only after session and lock checks pass.
    ///   - answer: the app's own way of answering the item (`InboxFlow.allow`, `deny`), which
    ///     queues the answer under its persisted `Idempotency-Key` before sending.
    @MainActor
    public static func run(
        _ action: NeedsYouQuickAction,
        itemId: String,
        connection: InstallationConnection,
        deliveredAt: Date,
        sessions: PushSessionLedger,
        appLocked: Bool = false,
        timeout: Duration? = nil,
        inbox: InboxFlow,
        now: @escaping @Sendable () -> Date = { Date() },
        prepare: (@MainActor () async -> Void)? = nil,
        answer: @escaping @MainActor (_ item: InboxItem) async -> InstallationProblem?
    ) async -> NeedsYouActionOutcome {
        guard let timeout else {
            return await runWithoutTimeout(
                action, itemId: itemId, connection: connection, deliveredAt: deliveredAt,
                sessions: sessions, appLocked: appLocked, inbox: inbox, now: now,
                prepare: prepare, answer: answer
            )
        }
        let outcome = await PushOperationDeadline.run(timeout: timeout, fallback: NeedsYouActionOutcome.timedOut) {
            await Self.runWithoutTimeout(
                action, itemId: itemId, connection: connection, deliveredAt: deliveredAt,
                sessions: sessions, appLocked: appLocked, inbox: inbox, now: now,
                prepare: prepare, answer: answer
            )
        }
        if outcome == .timedOut {
            inbox.noteAnswerProblem(.offline, for: itemId)
        }
        return outcome
    }

    @MainActor
    private static func runWithoutTimeout(
        _ action: NeedsYouQuickAction,
        itemId: String,
        connection: InstallationConnection,
        deliveredAt: Date,
        sessions: PushSessionLedger,
        appLocked: Bool,
        inbox: InboxFlow,
        now: () -> Date,
        prepare: (@MainActor () async -> Void)?,
        answer: @MainActor (_ item: InboxItem) async -> InstallationProblem?
    ) async -> NeedsYouActionOutcome {
        // Removed from this phone, or signed out and in again since the banner was delivered.
        guard sessions.isOfCurrentSession(connection, deliveredAt: deliveredAt) else { return .notThisSignIn }
        // The app's own lock is on: nothing is decided in the background behind it.
        guard !appLocked else { return .needsTheApp }
        if let prepare { await prepare() }
        guard !Task.isCancelled else { return .timedOut }
        await inbox.load()
        guard !Task.isCancelled else { return .timedOut }
        // Only a list read now: one kept from before says nothing of what the item offers now.
        guard inbox.readOnLatestLoading, case .ready = inbox.phase else {
            let problem = inbox.lastReadProblem ?? .offline
            inbox.noteAnswerProblem(problem, for: itemId)
            return .unreadable(problem)
        }
        guard let item = inbox.items.first(where: { $0.id == itemId }) else {
            // If pagination stopped before the last page, the item may still wait on an unread
            // page: never falsely tell the person it no longer needs them.
            if inbox.nextCursor != nil {
                let problem = inbox.lastReadProblem ?? .offline
                inbox.noteAnswerProblem(problem, for: itemId)
                return .unreadable(problem)
            }
            return .noLongerWaits
        }
        guard action.decision(on: item) != .open else { return .needsTheApp }
        guard !Task.isCancelled else { return .timedOut }
        if let problem = await answer(item) {
            if case .refused("step-up-required", _, _) = problem { return .needsTheApp }
            return .refusedByServer(problem)
        }
        let decided: NeedDockState.Answer = action == .deny ? .refused : .allowed(.once)
        if inbox.lastAnswerWaits {
            inbox.noteBannerReceipt(item: item, answer: decided, yetToGo: true, now: now())
            return .keptToGo
        }
        inbox.noteBannerReceipt(item: item, answer: decided, yetToGo: false, now: now())
        return action == .deny ? .refused : .allowed
    }
}
