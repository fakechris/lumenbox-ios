public struct PushNotificationReference: Sendable, Equatable {
    public let identifier: String
    public let connectionID: String?

    public init(identifier: String, connectionID: String?) {
        self.identifier = identifier
        self.connectionID = connectionID
    }
}

public struct PushNotificationCleanupSelection: Sendable, Equatable {
    public let deliveredIdentifiers: [String]
    public let pendingIdentifiers: [String]

    public init(connectionID: String, delivered: [PushNotificationReference], pending: [PushNotificationReference]) {
        deliveredIdentifiers = delivered
            .filter { $0.connectionID == connectionID }
            .map(\.identifier)
        pendingIdentifiers = pending
            .filter { $0.connectionID == connectionID }
            .map(\.identifier)
    }
}
