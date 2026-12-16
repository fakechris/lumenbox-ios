import LumenBoxAuth
import LumenBoxDesktop
import SwiftUI
import UniformTypeIdentifiers

/// Entry screen for an installation's read-only desktops (`INV-2614`): loads `/api/v1/agents`,
/// passes desktop-capable agents to `ReadOnlyDesktopViewerScreen` with localised strings, and
/// dismisses automatically if the installation leaves the phone (causing the viewer to disconnect).
/// The clipboard actions under the picture (`INV-2668`) go with it.
struct DesktopScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var flow: ReadOnlyDesktopAgentsFlow
    @State private var clipboard: DesktopClipboardFlow
    let installationId: String

    init(flow: ReadOnlyDesktopAgentsFlow, installationId: String) {
        _flow = State(initialValue: flow)
        _clipboard = State(initialValue: DesktopClipboardFlow(
            client: flow.clipboard,
            readPhoneClipboard: { PhoneClipboard.text },
            writePhoneClipboard: PhoneClipboard.conceal
        ))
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
                    copy: .localized,
                    clipboard: clipboard,
                    clipboardCopy: .localized,
                    classifyError: flow.classifyError
                )
            case .failed(let problem):
                ContentUnavailableView {
                    Label("Could not load desktops", systemImage: "display.trianglebadge.exclamationmark")
                } description: {
                    problem.message
                } actions: {
                    Button("Try again") {
                        Task {
                            await flow.load()
                            await clipboard.loadPermission()
                        }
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
                    Task {
                        await flow.load()
                        await clipboard.loadPermission()
                    }
                }
                .disabled(flow.isLoading)
            }
        }
        .task {
            await flow.load()
        }
        // Whether this device may use the clipboard here is read when the screen opens, apart from
        // the list, so a slow answer holds nothing back.
        .task {
            await clipboard.loadPermission()
        }
        .onChange(of: model.installations, initial: false) { _, installations in
            if !installations.contains(where: { $0.id == installationId }) {
                dismiss()
            }
        }
    }
}

/// The phone's clipboard for the desktop actions (`INV-2668`). Whether there is text is asked
/// without reading it, so the system's paste prompt comes only with "Paste to desktop". What comes
/// from the desktop is written with the `org.nspasteboard.ConcealedType` marker — what clipboard
/// managers go by to keep content out of their history — and is never shown by the app.
@MainActor
private enum PhoneClipboard {
    private static let concealedType = "org.nspasteboard.ConcealedType"

    static var text: String? {
        UIPasteboard.general.hasStrings ? UIPasteboard.general.string : nil
    }

    static func conceal(_ text: String) {
        UIPasteboard.general.setItems([[
            UTType.utf8PlainText.identifier: text,
            concealedType: Data(),
        ]])
    }
}
