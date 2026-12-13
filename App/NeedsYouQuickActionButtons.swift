import LumenBoxAuth
import LumenBoxPush
import UserNotifications

/// The buttons a "needs you" banner can have, as the system keeps them (`INV-2283`, `INV-2699`):
/// one category for each set of buttons an item may offer (`NeedsYouNotificationCategory`), told to
/// the system before the first banner arrives. Their words are the list's and the dock's, every one
/// asks for the device to be unlocked first, and allowing once or refusing runs in the background
/// without opening the app — only verifying brings the app to the front.
enum NeedsYouQuickActionButtons {
    static var categories: Set<UNNotificationCategory> {
        Set(NeedsYouNotificationCategory.allCases.map { category in
            UNNotificationCategory(
                identifier: category.rawValue,
                actions: category.actions.map { action in
                    UNNotificationAction(identifier: action.rawValue, title: title(action), options: options(action))
                },
                intentIdentifiers: [],
                options: []
            )
        })
    }

    /// What the button says: the words 「需要你」 and the dock use for the same thing.
    static func title(_ action: NeedsYouQuickAction) -> String {
        switch action {
        case .allowOnce: String(localized: "Allow once")
        case .deny: String(localized: "Refuse")
        case .verify: String(localized: "Open and verify")
        }
    }

    /// Unlocked first, always (`authenticationRequired`). Only `.verify` brings the app to the
    /// front (`.foreground`); `.allowOnce` and `.deny` execute in the background (`INV-2699`).
    static func options(_ action: NeedsYouQuickAction) -> UNNotificationActionOptions {
        var options: UNNotificationActionOptions = []
        if !action.decidesWithoutApp { options.insert(.foreground) }
        if action.requiresUnlock { options.insert(.authenticationRequired) }
        if action == .deny { options.insert(.destructive) }
        return options
    }
}

extension NeedsYouActionCopy {
    /// Localized copy for replacement notifications when a banner action cannot finish silently
    /// (`INV-2699`), drawn from `App/Localizable.xcstrings`.
    static var localized: NeedsYouActionCopy {
        NeedsYouActionCopy(
            noLongerWaits: String(localized: "This one no longer needs you."),
            needsVerifying: String(localized: "This now needs verifying."),
            unlockToConfirm: String(localized: "Unlock LumenBox to confirm."),
            allowCannotReach: { L10n.format("Could not allow: cannot reach %@", $0) },
            denyCannotReach: { L10n.format("Could not refuse: cannot reach %@", $0) },
            allowKeptToGo: { L10n.format("Could not allow: %@ unreachable, kept to send", $0) },
            denyKeptToGo: { L10n.format("Could not refuse: %@ unreachable, kept to send", $0) },
            allowSignInAgain: String(localized: "Could not allow: sign in again"),
            denySignInAgain: String(localized: "Could not refuse: sign in again"),
            allowExpired: String(localized: "Could not allow: this one expired"),
            denyExpired: String(localized: "Could not refuse: this one expired"),
            allowFailed: String(localized: "Could not allow: open LumenBox to try again"),
            denyFailed: String(localized: "Could not refuse: open LumenBox to try again"),
            openToHandle: String(localized: "Open LumenBox to handle it.")
        )
    }
}
