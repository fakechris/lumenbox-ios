import Foundation
import LumenBoxContract

/// A value a banner carries on to the app through `userInfo`: a string or a whole number — what a
/// property list holds, so the app takes none of it on faith as `Any`.
public enum NotificationUserInfoValue: Equatable, Sendable {
    case string(String)
    case number(Int)

    /// The same value as notification content takes it.
    var objectValue: Any {
        switch self {
        case .string(let string): string
        case .number(let number): NSNumber(value: number)
        }
    }
}

/// What a banner says about itself (`INV-2687`): the wake it was woken for, and — once the
/// extension read the notification — the item it names. Redaction hides words; the reference is
/// not one of them, and goes with a redacted banner all the same. A fallback banner names nothing.
public struct WakeNotificationReference: Equatable, Sendable {
    public static let connIdKey = "connId"
    public static let seqKey = "seq"
    public static let itemIdKey = "itemId"
    public static let kindKey = "kind"

    public let connId: String
    public let seq: Int
    /// The inbox item; for a notification about work, the work's id.
    public let itemId: String?
    /// The notification's kind, as its name says it — one the phone knows or not.
    public let kind: String?

    public init(connId: String, seq: Int, itemId: String? = nil, kind: String? = nil) {
        self.connId = connId
        self.seq = seq
        self.itemId = itemId
        self.kind = kind
    }

    /// The wake alone: what a fallback banner carries.
    public init(wake: WakePayload) {
        self.init(connId: wake.connId, seq: wake.seq)
    }

    public var wake: WakePayload {
        WakePayload(connId: connId, seq: seq)
    }

    /// A work ended: `itemId` is the work's id, not an inbox item's.
    public var isWork: Bool {
        kind == NotificationSummary.Kind.work.rawValue
    }

    /// The same wake, naming the item read for it.
    public func naming(itemId: String, kind: String?) -> WakeNotificationReference {
        WakeNotificationReference(connId: connId, seq: seq, itemId: itemId, kind: kind)
    }

    /// What the extension writes into the banner: the wake, and the item when one was read —
    /// and nothing else. A fallback banner carries the wake alone.
    public var userInfo: [String: NotificationUserInfoValue] {
        var values = [Self.connIdKey: NotificationUserInfoValue.string(connId), Self.seqKey: .number(seq)]
        if let itemId {
            values[Self.itemIdKey] = .string(itemId)
        }
        if let kind {
            values[Self.kindKey] = .string(kind)
        }
        return values
    }

    /// `userInfo` as notification content takes it: the same four keys at most, each a string.
    public var objectUserInfo: [AnyHashable: Any] {
        var values: [AnyHashable: Any] = [:]
        for (key, value) in userInfo {
            values[key] = value.objectValue
        }
        return values
    }

    /// The reference a delivered banner carries. Nil when the banner names no wake: a `connId`
    /// that is not a non-empty string, or a `seq` that is not a non-negative whole number — a
    /// boolean and a fraction are not one. An item named by an empty string is not named.
    public init?(userInfo: [AnyHashable: Any]) {
        guard let connId = userInfo[Self.connIdKey] as? String, !connId.isEmpty,
              let sequence = userInfo[Self.seqKey] as? NSNumber,
              CFGetTypeID(sequence) != CFBooleanGetTypeID(),
              sequence.doubleValue == sequence.doubleValue.rounded(.towardZero),
              let seq = Int(exactly: sequence.int64Value),
              seq >= 0 else { return nil }
        self.connId = connId
        self.seq = seq
        itemId = (userInfo[Self.itemIdKey] as? String).flatMap(\.nonEmpty)
        kind = (userInfo[Self.kindKey] as? String).flatMap(\.nonEmpty)
    }
}

private extension String {
    var nonEmpty: String? {
        isEmpty ? nil : self
    }
}
