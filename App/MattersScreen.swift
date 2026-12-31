import LumenBoxAuth
import LumenBoxContract
import LumenBoxStorage
import SwiftUI

/// The 事 tab (`INV-2697`): what waits on the person — every installation's, counted together —
/// the installation shown's tasks, its automations (`INV-2996`) and its sandboxes (`INV-2997`),
/// read-only here. Its segments are the Mac's own words.
/// Something waits: the tab opens on it. An item named from elsewhere — one the box on the first
/// screen could not open in a conversation (`INV-2698`), or a notification's (`INV-2687`) — is
/// found and marked here.
struct MattersScreen: View {
    @Binding var segment: Segment
    @Binding var locating: NeedsYouLocate?
    /// A task opened by its id, as a tapped banner names one (`INV-2687`): pushed onto this stack.
    @Binding var openingTask: TaskRoute?
    /// Whether the tasks are the list or the board.
    @Binding var tasksShown: TasksScreen.Shown
    @Binding var unavailableCompletionInstallation: String?
    /// A row of what waits was tapped for an item settled in a conversation (`INV-2700`): the tabs
    /// take the person there, and the conversation's dock finds the item.
    let openConversation: (_ installationId: String, _ conversationId: String, _ itemId: String) -> Void
    let pushDelegate: PushNotificationDelegate

    @Environment(AppModel.self) private var model

    enum Segment: Hashable {
        case needsYou
        case tasks
        case automations
        case boxes
    }

    var body: some View {
        Group {
            switch segment {
            case .needsYou:
                NeedsYouScreen(
                    sources: model.needsYouSources,
                    locating: $locating,
                    conversations: { model.conversations(for: $0.installation).conversations },
                    ensureConversations: { source in
                        let list = model.conversations(for: source.installation)
                        // Only where something waits whose way on depends on it.
                        guard list.phase != .ready,
                              source.flow.items.contains(where: { $0.agentId != nil || $0.conversationId != nil }) else { return }
                        await list.load()
                    },
                    openConversation: openConversation,
                    openTask: { installationId, workId in
                        openingTask = TaskRoute(installationId: installationId, workId: workId)
                    },
                    // The installation shown's: its list as read with a filter, its agents to choose
                    // by, and what became of what waited there (`INV-2997`).
                    filtered: model.needsYouSources.first { $0.id == model.currentInstallation?.id }.map { source in
                        NeedsYouFiltered(source: source, flow: model.inboxFilter(for: source.installation))
                    },
                    agents: model.currentInstallation.map { model.roster(for: $0).agents } ?? [],
                    receipts: model.currentInstallation.map { model.receipts(for: $0) }
                )
            case .tasks:
                if let installation = model.currentInstallation {
                    TasksScreen(
                        flow: model.board(for: installation),
                        conversations: model.conversations(for: installation),
                        shown: $tasksShown
                    )
                }
            case .automations:
                if let installation = model.currentInstallation {
                    AutomationsScreen(
                        flow: model.automations(for: installation),
                        conversations: model.conversations(for: installation)
                    )
                }
            case .boxes:
                if let installation = model.currentInstallation {
                    BoxesScreen(flow: model.boxes(for: installation))
                }
            }
        }
        .id(model.currentInstallation?.id)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if segment != .needsYou, model.installations.count > 1, let current = model.currentInstallation {
                    Text(current.displayName).font(.caption).foregroundStyle(.secondary)
                }
                segments
            }
        }
        .alert("Could not open the completed task", isPresented: Binding(
            get: {
                unavailableCompletionInstallation != nil
                    && unavailableCompletionInstallation == model.currentInstallation?.id
                    && segment == .tasks && tasksShown == .board
            },
            set: { if !$0 { unavailableCompletionInstallation = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The task is unavailable. You can still browse the board.")
        }
        .navigationDestination(item: $openingTask) { route in
            if let installation = model.installations.first(where: { $0.id == route.installationId }) {
                TaskOpeningScreen(
                    workId: route.workId,
                    board: model.board(for: installation),
                    conversations: model.conversations(for: installation)
                )
            }
        }
    }

    private var segments: some View {
        Picker("Matters", selection: $segment) {
            Text("Needs you").tag(Segment.needsYou)
            Text("Tasks").tag(Segment.tasks)
            Text("Automations").tag(Segment.automations)
            Text("Sandboxes").tag(Segment.boxes)
        }
        .pickerStyle(.segmented)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
        .accessibilityIdentifier("matters.segments")
    }
}
