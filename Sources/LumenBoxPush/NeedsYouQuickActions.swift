import Foundation
import LumenBoxContract

/// A button under a "needs you" banner (`INV-2283`, `INV-2699`). Which buttons a banner has is
/// decided when the notification is read, from the server's own word of the item
/// (`Notification.actions`, `stepUpRequired`); what a tapped one does is decided again from a fresh
/// read of `/inbox` (`decision(on:)`). Allowing once and refusing run in the background without
/// opening the app; verifying opens the app so the person can read and prove it. The banner itself
/// decides nothing.
public enum NeedsYouQuickAction: String, CaseIterable, Sendable, Equatable {
    /// A tool approval is allowed for this one call. Never for the session, never always: those
    /// are the app's to ask for.
    case allowOnce = "lumenbox.needsyou.allow-once"
    /// A tool approval is refused.
    case deny = "lumenbox.needsyou.deny"
    /// One that needs a proof first is opened in the app, where the proof is asked for. Opening
    /// is all it does.
    case verify = "lumenbox.needsyou.verify"

    /// Every button asks for the device to be unlocked first: none is under a thumb on a locked
    /// screen.
    public var requiresUnlock: Bool { true }

    /// Whether this button runs in the background without bringing the app to the front (`INV-2699`):
    /// allowing once and refusing do; verifying opens the app.
    public var decidesWithoutApp: Bool { self != .verify }
}

/// What a tapped button comes to, against the list as it stands when the app opens.
public enum NeedsYouQuickDecision: Equatable, Sendable {
    /// Allowed for this one call — the only allowing a banner does.
    case allowOnce
    /// Refused.
    case deny
    /// The item is opened and nothing is decided: it is gone, or no longer offers what the banner
    /// offered, or came to need a proof.
    case open
}

extension NeedsYouQuickAction {
    /// The button as the item stands now. A banner may sit for hours: the item may have been
    /// answered, have run out, or changed over to needing a proof since — and then the person is
    /// brought to it rather than a decision made in their name.
    public func decision(on item: InboxItem?) -> NeedsYouQuickDecision {
        guard let item, item.kind == .known(.approval) else { return .open }
        switch self {
        case .verify:
            return .open
        case .allowOnce:
            // Only what the item offers, only for this call, and only where no proof is asked for.
            guard !item.stepUpRequired, item.allows(.allow),
                  item.approval?.scopes.contains(.known(.once)) == true else { return .open }
            return .allowOnce
        case .deny:
            // Only what the item offers, and where no proof came to be asked for since. Refusing
            // without a proof is the app's own way (`InboxFlow.deny`): from a banner, an item that
            // changed is opened and nothing is decided, refusing included.
            guard !item.stepUpRequired, item.allows(.deny) else { return .open }
            return .deny
        }
    }
}

/// The category a "needs you" notification is posted under: the buttons it has. The app registers
/// every one of these before the first notification arrives; the extension names one on each
/// notification it reads.
public enum NeedsYouNotificationCategory: String, CaseIterable, Sendable, Equatable {
    case allowOnceAndDeny = "lumenbox.needsyou.approval"
    case allowOnce = "lumenbox.needsyou.approval.allow-once"
    case deny = "lumenbox.needsyou.approval.deny"
    case verify = "lumenbox.needsyou.verify"

    public var actions: [NeedsYouQuickAction] {
        switch self {
        case .allowOnceAndDeny: [.allowOnce, .deny]
        case .allowOnce: [.allowOnce]
        case .deny: [.deny]
        case .verify: [.verify]
        }
    }

    /// The buttons a notification of this item has; nil: none — the notification opens the item
    /// as it is. Only a tool approval is decided from a banner, and only what it offers now: one
    /// that came to need a proof is opened and verified in the app, where it can be read first.
    public static func of(
        kind: OpenEnum<NotificationSummary.Kind>,
        actions: [String]?,
        stepUpRequired: Bool?
    ) -> NeedsYouNotificationCategory? {
        guard kind == .known(.approval) else { return nil }
        if stepUpRequired == true { return .verify }
        let offered = Set(actions ?? [])
        switch (offered.contains("allow"), offered.contains("deny")) {
        case (true, true): return .allowOnceAndDeny
        case (true, false): return .allowOnce
        case (false, true): return .deny
        case (false, false): return nil
        }
    }
}
