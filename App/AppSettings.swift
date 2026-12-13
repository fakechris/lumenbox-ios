import LocalAuthentication
import LumenBoxAuth
import LumenBoxPush
import SwiftUI
import UserNotifications

/// What the person chooses about how the app looks (`INV-2701`), kept in the app's defaults and
/// read by the root view.
enum Appearance {
    static let schemeKey = "appearance.scheme"
    static let textSizeKey = "appearance.textSize"

    enum Scheme: String, CaseIterable {
        case system
        case light
        case dark

        static func title(_ scheme: Scheme) -> String {
            switch scheme {
            case .system: String(localized: "Match the system")
            case .light: String(localized: "Light")
            case .dark: String(localized: "Dark")
            }
        }

        /// What the root view is asked for; nil to follow the system.
        var color: ColorScheme? {
            switch self {
            case .system: nil
            case .light: .light
            case .dark: .dark
            }
        }
    }

    enum TextSize: String, CaseIterable {
        case standard
        case large
        case larger

        static func title(_ size: TextSize) -> String {
            switch size {
            case .standard: String(localized: "Standard")
            case .large: String(localized: "Large")
            case .larger: String(localized: "Larger")
            }
        }

        /// What the app's text may grow from. The system's own size is not fought: the standard
        /// takes it as it comes, and the others raise the floor under it — above the system's own
        /// default (`.large`), or "Large" would change nothing where the phone is left as it is.
        var range: ClosedRange<DynamicTypeSize> {
            switch self {
            case .standard: .xSmall ... .accessibility5
            case .large: .xLarge ... .accessibility5
            case .larger: .xxxLarge ... .accessibility5
            }
        }
    }

    /// The language the system gives this app, in its own words. It is chosen in the system's
    /// settings for the app, which is where the row leads.
    static var language: String {
        let code = Bundle.main.preferredLocalizations.first ?? Locale.current.identifier
        let locale = Locale(identifier: code)
        return locale.localizedString(forIdentifier: code)?.capitalized(with: locale) ?? code
    }
}

extension AppLock {
    /// What the system asks, when the cover is lifted.
    static var reason: String {
        String(localized: "Unlock LumenBox")
    }

    /// The lock named by what this device asks for: Face ID where there is one, Touch ID where
    /// that is what it has, and the passcode otherwise.
    static let title: LocalizedStringKey = {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return switch context.biometryType {
        case .faceID: "Require Face ID to open"
        case .touchID: "Require Touch ID to open"
        default: "Require the passcode to open"
        }
    }()

    /// The device's own lock: Face ID or Touch ID where they are, and the system passcode always
    /// where it is set. Mirrored into the App Group defaults so the notification service extension
    /// omits quick-action buttons while the lock is on (`INV-2699`).
    static func system() -> AppLock {
        AppLock(
            defaults: .standard,
            mirror: UserDefaults(suiteName: AppModel.groupIdentifier)
        ) { reason in
            let context = LAContext()
            _ = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        }
    }

    /// Whether the device can be unlocked at all. With no screen lock there is nothing to
    /// recognise the person by, and covering the app would lock them out of it.
    static func deviceCanBeUnlocked() -> Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }
}

extension DeliveryFacts.Permission {
    /// The system's leave for this app, as it stands now. Read off the main actor: the system's
    /// settings object is not `Sendable`, so only the word crosses back.
    static func now() async -> DeliveryFacts.Permission {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: .allowed
        case .notDetermined: .notDetermined
        case .denied: .denied
        @unknown default: .denied
        }
    }
}
