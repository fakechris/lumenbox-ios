import Foundation
import LumenBoxContract

/// What one installation's inbox contributes across installations (`INV-2697`): what waits there,
/// and whether it is anything to go by.
public struct NeedsYouShare: Equatable, Sendable {
    public enum Reach: Equatable, Sendable {
        /// Read now, or read before and still what was waiting.
        case counted
        /// Asked for and not answered: not counted, and said so.
        case unreachable
        /// Not read yet, with nothing read before: not counted, and not said.
        case unknown
    }

    public let installationId: String
    public let installationName: String
    public let items: [InboxItem]
    public let reach: Reach
    /// Whether these are all that wait there. False while a page is still behind what was read: the
    /// count is at least what is held, not what it is.
    public let isWhole: Bool

    public init(installationId: String, installationName: String, items: [InboxItem], reach: Reach, isWhole: Bool = true) {
        self.installationId = installationId
        self.installationName = installationName
        self.items = items
        self.reach = reach
        self.isWhole = isWhole
    }
}

/// What waits on the person across every installation on this phone, derived here and nowhere
/// else (`INV-2697`): each installation's inbox read once and put together. It is the box on the
/// first screen, the badge on the icon while the app is open, and the `Needs you` list.
///
/// An installation that could not be asked is left out and named, never guessed at; one that has
/// not answered yet is left out and not named.
public struct NeedsYouBox: Equatable, Sendable {
    /// One item, with the installation it waits in.
    public struct Entry: Identifiable, Equatable, Sendable {
        public let installationId: String
        public let installationName: String
        public let item: InboxItem

        public var id: String { installationId + "/" + item.id }

        public init(installationId: String, installationName: String, item: InboxItem) {
            self.installationId = installationId
            self.installationName = installationName
            self.item = item
        }
    }

    /// How many of the tightest the box shows before it says how many more there are.
    public static let tightCount = 3

    /// Every item that is counted, in the shared order.
    public let entries: [Entry]
    /// The installations that could not be asked, by name.
    public let unreachable: [String]
    /// Whether nothing is left behind what was read. False while any installation counted still has
    /// a page to read: the count says at least.
    public let isWhole: Bool
    private let hasUnreadInstallation: Bool

    public init(shares: [NeedsYouShare]) {
        var placed: [(rank: NeedsYouOrdering.Rank, installation: Int, position: Int, entry: Entry)] = []
        var unreachable: [String] = []
        var whole = true
        var hasUnreadInstallation = false
        for (installation, share) in shares.enumerated() {
            switch share.reach {
            case .unknown:
                hasUnreadInstallation = true
            case .unreachable:
                unreachable.append(share.installationName)
            case .counted:
                whole = whole && share.isWhole
                for (position, item) in NeedsYouOrdering.sorted(share.items).enumerated() {
                    placed.append((
                        NeedsYouOrdering.rank(of: item),
                        installation,
                        position,
                        Entry(installationId: share.installationId, installationName: share.installationName, item: item)
                    ))
                }
            }
        }
        entries = placed.sorted { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            // Equal in the order: the installation first listed, then where it stood there.
            return (lhs.installation, lhs.position) < (rhs.installation, rhs.position)
        }.map(\.entry)
        self.unreachable = unreachable
        isWhole = whole
        self.hasUnreadInstallation = hasUnreadInstallation
    }

    public var count: Int { entries.count }

    /// What the box shows of them.
    public var tightest: [Entry] { Array(entries.prefix(Self.tightCount)) }

    /// How many are behind what the box shows.
    public var overflow: Int { max(0, count - Self.tightCount) }

    public var isWaiting: Bool { count > 0 }

    public var isCountConfirmed: Bool { isWhole && unreachable.isEmpty && !hasUnreadInstallation }

    public var isConfirmedEmpty: Bool { !isWaiting && isCountConfirmed }
}
