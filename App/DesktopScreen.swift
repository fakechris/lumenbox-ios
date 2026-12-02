import LumenBoxAuth
import LumenBoxDesktop
import SwiftUI

/// Entry screen for an installation's read-only desktops (`INV-2614`): loads `/api/v1/agents`,
/// passes desktop-capable agents to `ReadOnlyDesktopViewerScreen` with localised strings, and
/// dismisses automatically if the installation leaves the phone (causing the viewer to disconnect).
struct DesktopScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var flow: ReadOnlyDesktopAgentsFlow
    let installationId: String

    init(flow: ReadOnlyDesktopAgentsFlow, installationId: String) {
        _flow = State(initialValue: flow)
        self.installationId = installationId
    }

    var body: some View {
        Group {
            switch flow.phase {
            case .idle, .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready:
                ReadOnlyDesktopViewerScreen(
                    client: flow.client,
                    agents: flow.agents,
                    copy: .localized
                )
            case .failed(let problem):
                ContentUnavailableView {
                    Label("Could not load desktops", systemImage: "display.trianglebadge.exclamationmark")
                } description: {
                    problem.message
                } actions: {
                    Button("Try again") {
                        Task { await flow.load() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .navigationTitle("Read-only desktop")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Reload") {
                    Task { await flow.load() }
                }
                .disabled(flow.isLoading)
            }
        }
        .task {
            await flow.load()
        }
        .onChange(of: model.installations, initial: false) { _, installations in
            if !installations.contains(where: { $0.id == installationId }) {
                dismiss()
            }
        }
    }
}
