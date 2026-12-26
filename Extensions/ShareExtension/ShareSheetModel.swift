import LumenBoxHealth
import Foundation
import LumenBoxAuth
import LumenBoxContract
import LumenBoxStorage
import Observation
import UniformTypeIdentifiers

/// The share sheet's own (`INV-3048`): what the other app handed over is read here, in this
/// process, into the chosen installation's own queue — nothing is asked of a server — and the app
/// sends it when it is next in front (`ShareOutboxFlow`).
///
/// What is read is staged as it comes, before the person has said where it goes: the words and the
/// target are settled at the end, when the share is put in. A sheet dismissed, or one whose
/// installation is changed, takes back what it staged.

/// What the other app handed over. `NSItemProvider` is the system's own object, safe wherever it
/// is read from; it is only not said to be sendable, so it is said so here.
private struct Handed: @unchecked Sendable {
    let providers: [NSItemProvider]
}

@MainActor
@Observable
final class ShareSheetModel {
    enum Phase: Equatable {
        /// The installations are being found, and what was handed over read.
        case reading
        case ready
        /// Nothing that could go was handed over.
        case nothing
        /// No installation on this phone to share to.
        case noInstallation
        /// It could not be put in.
        case failed
    }

    private(set) var phase = Phase.reading
    private(set) var installations: [InstallationConnection] = []
    /// The installation to share to: the first on this phone to begin with. Another chosen, what
    /// was handed over is read again into that one's queue.
    var chosen: String?
    private(set) var agents: [Agent] = []
    private(set) var conversations: [Conversation] = []
    /// Where it goes: an agent's own conversation, or one the person picked.
    var target: ShareTarget?
    /// The person's words beside what was shared.
    var note = ""
    private(set) var items: [SharedItem] = []
    private(set) var notices: [ShareNotice] = []

    private let handed: Handed
    /// Nil where this phone's storage could not be opened.
    private let store: InstallationStore?
    private var reader: ShareReader?
    /// Put in: what was staged is the queue's now, and is no longer taken back.
    private var putIn = false
    private var journey: UUID?

    func endImport(_ result: JourneyResult) {
        Journeys.shared.finish(journey, result)
        journey = nil
    }
    private var shareId = UUID().uuidString.lowercased()
    private var outcomes: [ShareReader.Outcome] = []

    init(providers: [NSItemProvider], store: InstallationStore?) {
        self.handed = Handed(providers: providers)
        self.store = store
    }

    /// What will go of the share as it stands.
    var plan: SharePlan {
        ShareIntake.plan(items, sourceApp: nil, note: note, for: target ?? .agent(id: "", name: ""))
    }

    var canSend: Bool {
        // The phase was settled when what was handed over was read; the words may have gone since.
        phase == .ready && target != nil && !plan.isEmpty
    }

    /// Finds the installations, and reads what was handed over into the chosen one's queue.
    func load() async {
        if journey == nil { journey = Journeys.shared.begin(.share) }
        discardStaged()
        phase = .reading
        target = nil
        items = []
        notices = []
        outcomes = []
        guard let store else {
            endImport(.unavailable)
            phase = .noInstallation
            return
        }
        _ = store.reloadConnectionsFromDisk()
        installations = store.topLevelNeedsYouProjection().compactMap { store.connection(byId: $0.installationId) }
        guard !installations.isEmpty else {
            endImport(.unavailable)
            phase = .noInstallation
            return
        }
        guard installations.contains(where: { $0.id == chosen }) else {
            // The first one is chosen; the sheet asks again for it.
            chosen = installations.first?.id
            return
        }
        guard let chosen, let connection = store.connection(byId: chosen) else {
            endImport(.unavailable)
            phase = .noInstallation
            return
        }
        do {
            let offline = try store.offlineStore(forConnectionId: chosen)
            let queue = ShareQueue(store: offline)
            let reader = ShareReader(queue: queue, installation: (store: store, connection: connection))
            self.reader = reader
            // What the app last read of the installation: its agents with the one written to last
            // first, and its latest conversations this phone may write in.
            let cached = SharePick.conversations(in: offline)
            agents = SharePick.suggested(agents: SharePick.agents(in: offline), conversations: cached)
            conversations = Array(cached.prefix(10))
            target = agents.first.map { ShareTarget.agent(id: $0.id, name: $0.name) }
            // What a stop left of earlier shares is taken away before this one is staged.
            try queue.sweep(keeping: (try? queue.pending().map(\.id)) ?? [], olderThan: 3_600)
            // This reading has a share of its own. Asked again meanwhile — the installation was
            // changed, or the sheet went away — it is no longer the sheet's reading, and the file
            // that arrived late is taken back rather than left behind.
            let mine = shareId
            let read = await Self.read(handed, by: reader, shareId: mine)
            guard mine == shareId, !Task.isCancelled else {
                try? queue.discard(mine)
                return
            }
            outcomes = read
            for outcome in read {
                switch outcome {
                case .read(let item): items.append(item)
                case .refused(let notice): notices.append(notice)
                }
            }
            if plan.isEmpty { endImport(.invalid) }
            phase = plan.isEmpty ? .nothing : .ready
        } catch {
            endImport(.other)
            phase = .failed
        }
    }

    /// As Send asks: the share is put in the chosen installation's queue. Where it could not be, the
    /// sheet says so and offers to try again.
    func send() -> Bool {
        // Nothing that would go — the last of the words taken back — is nothing to put in: said
        // as that, not as a failure.
        guard !plan.isEmpty else {
            endImport(.invalid)
            phase = .nothing
            return false
        }
        if put() { return true }
        endImport(.other)
        phase = .failed
        return false
    }

    /// Off the main actor, where the reader is, with what was handed over passed in as its own.
    private nonisolated static func read(
        _ handed: Handed, by reader: ShareReader, shareId: String
    ) async -> [ShareReader.Outcome] {
        await reader.read(handed.providers, shareId: shareId)
    }

    /// Puts the share in the chosen installation's queue. False where it could not be.
    func put() -> Bool {
        guard let reader, let target, let chosen, let connection = store?.connection(byId: chosen) else { return false }
        do {
            let taken = try reader.put(
                outcomes, shareId: shareId, sourceApp: nil, note: note, target: target,
                clientMessageId: UUID().uuidString.lowercased(), fileMessageId: UUID().uuidString.lowercased(),
                sessionID: connection.installationSessionID, journeyID: journey
            )
            // Nothing was put in, though asked: not a sending.
            guard taken.record != nil else { return false }
            journey = nil
            putIn = true
            return true
        } catch {
            return false
        }
    }

    /// What was staged and not put in is taken back; a share put in keeps its place.
    func discardStaged() {
        guard let reader, !putIn else { return }
        try? reader.queue.discard(shareId)
        shareId = UUID().uuidString.lowercased()
    }
}
