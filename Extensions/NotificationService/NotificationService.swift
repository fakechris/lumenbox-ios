import Foundation
import UserNotifications
import LumenBoxContract
import LumenBoxPush

public final class NotificationService: UNNotificationServiceExtension {
    public override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        let bestAttempt = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        bestAttempt.title = WakeNotificationResolver.fallbackTitle
        bestAttempt.body = WakeNotificationResolver.fallbackBody
        contentHandler(bestAttempt)
    }
}
