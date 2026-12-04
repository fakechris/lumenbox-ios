import LumenBoxAuth
import LumenBoxContract
import LumenBoxStorage
import SwiftUI

/// The 事 tab (`INV-2697`): what waits on the person — every installation's, counted together —
/// and the installation shown's tasks. Its segments are the Mac sidebar's own words; the third,
/// automations, waits for the contract to have routines to read and is not offered until then.
/// Something waits: the tab opens on it. An item named from elsewhere — one the box on the first
/// screen could not open in a conversation (`INV-2698`), or a notification's (`INV-2687`) — is
/// found and marked here.
struct MattersScreen: View {
    @Binding var segment: Segment
    @Binding var locating: NeedsYouLocate?
    /// A task opened by its id, as a tapped banner names one (`INV-2687`): pushed onto this stack.
    @Binding var openingTask: TaskRoute?
    let pushDelegate: PushNotificationDelegate

    @Environment(AppModel.self) private var model

    enum Segment: Hashable {
        case needsYou
        case tasks
    }

    var body: some View {
        Group {
            switch segment {
            case .needsYou:
                NeedsYouScreen(sources: model.needsYouSources, locating: $locating)
            case .tasks:
                if let installation = model.currentInstallation {
                    BoardScreen(
                        flow: model.board(for: installation),
                        conversations: model.conversations(for: installation)
                    )
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { segments }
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
        }
        .pickerStyle(.segmented)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
        .accessibilityIdentifier("matters.segments")
    }
}
