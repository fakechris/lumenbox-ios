import LumenBoxPush
import UserNotifications

/// The buttons a "needs you" banner can have, as the system keeps them (`INV-2283`): one category
/// for each set of buttons an item may offer (`NeedsYouNotificationCategory`), told to the system
/// before the first banner arrives. Their words are the list's and the dock's, and every one asks
/// for the device to be unlocked first.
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

    /// Unlocked first, always; and the app comes to the front, where the item is on screen as the
    /// button's decision is made — nothing is decided behind the lock screen. Refusing is shown as
    /// the way out it is.
    static func options(_ action: NeedsYouQuickAction) -> UNNotificationActionOptions {
        var options: UNNotificationActionOptions = [.foreground]
        if action.requiresUnlock { options.insert(.authenticationRequired) }
        if action == .deny { options.insert(.destructive) }
        return options
    }
}
