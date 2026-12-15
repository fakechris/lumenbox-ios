import LumenBoxAuth
import LumenBoxContract
import SwiftUI

/// The 沙盒 segment of the 事 tab (`GET /api/v1/boxes`; `INV-2997`): each box the person holds —
/// how it stands, how much of what waits is its, and whether it was handed over from somebody
/// whose sign-ins may not have been cleared first. Read-only: a box is not managed from here.
struct BoxesScreen: View {
    let flow: BoxesFlow

    var body: some View {
        List {
            ForEach(flow.boxes, id: \.id) { box in
                BoxRow(box: box)
            }
            if let problem = flow.lastProblem {
                Section {
                    problem.message
                    Button("Try again") { Task { await flow.load() } }
                }
            }
        }
        .overlay {
            if case .loading = flow.phase, flow.boxes.isEmpty {
                ProgressView()
            } else if flow.boxes.isEmpty, case .ready = flow.phase {
                ContentUnavailableView("No sandboxes yet.", systemImage: "shippingbox")
            } else if flow.boxes.isEmpty, case .failed(let problem) = flow.phase {
                ContentUnavailableView {
                    Label("Could not read the sandboxes", systemImage: "exclamationmark.shippingbox")
                } description: {
                    problem.message
                } actions: {
                    Button("Try again") { Task { await flow.load() } }
                }
            }
        }
        .navigationTitle("Sandboxes")
        .navigationBarTitleDisplayMode(.inline)
        // Keyed to the flow: another installation's boxes come with another flow, and are read.
        .task(id: ObjectIdentifier(flow)) { await flow.load() }
        .refreshable { await flow.load() }
    }
}

/// One box: its name, how it stands and how much waits in it, and whose it was before — said in
/// the warning colour while that one's sign-ins may still stand.
struct BoxRow: View {
    let box: Box

    private var uncleared: Bool { box.handedFrom?.signIns == "uncleared" }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(box.name)
                .font(.headline)
            HStack(spacing: 8) {
                Text(BoxWords.state(box.state))
                    .foregroundStyle(BoxWords.well(box.state) ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                if let needsYou = box.needsYou {
                    Text(L10n.format("%lld need you", needsYou))
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let from = box.handedFrom {
                Text(
                    uncleared
                        ? L10n.format("Handed over from %@. They may still be signed in here.", from.name)
                        : L10n.format("Handed over from %@.", from.name)
                )
                .font(.caption)
                .foregroundStyle(uncleared ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// What the app calls how a box stands (`Box.state`), in the person's language. The contract's
/// words are the server's; one this app was not built with comes as it came.
enum BoxWords {
    static func state(_ state: String) -> String {
        switch state {
        case "ready": String(localized: "Ready")
        case "unreachable": String(localized: "Cannot be reached")
        case "provisioning": String(localized: "Being prepared")
        case "failed": String(localized: "Failed")
        case "detached": String(localized: "Detached")
        case "deleting": String(localized: "Being deleted")
        case "interrupted": String(localized: "Interrupted")
        default: state
        }
    }

    /// Whether nothing is the matter with it.
    static func well(_ state: String) -> Bool {
        state == "ready" || state == "provisioning"
    }
}
