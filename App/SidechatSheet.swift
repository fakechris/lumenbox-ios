import LumenBoxAuth
import LumenBoxContract
import SwiftUI

struct SidechatRoute: Identifiable {
    let source: Message
    var destination: String?
    var id: String { source.id }
}

private extension EnvironmentValues {
    @Entry var hasSidechatMenu = false
}

/// Native text selection otherwise consumes the long press before the row menu.
struct MessageSelection: ViewModifier {
    @Environment(\.hasSidechatMenu) private var hasMenu

    func body(content: Content) -> some View {
        if hasMenu { content } else { content.textSelection(.enabled) }
    }
}

struct SidechatMenu: ViewModifier {
    let message: Message
    let enabled: Bool
    let mainId: String
    let open: (SidechatRoute) -> Void

    func body(content: Content) -> some View {
        if enabled, message.conversationId == mainId,
           message.sidePoint?.isEmpty == false || message.sidechats?.isEmpty == false {
            content.environment(\.hasSidechatMenu, true).contextMenu {
                if message.sidePoint?.isEmpty == false {
                    Button {
                        open(SidechatRoute(source: message))
                    } label: {
                        Label("Start side chat here", systemImage: "bubble.left.and.bubble.right")
                    }
                }
                ForEach(message.sidechats ?? [], id: \.conversationId) { link in
                    if !link.conversationId.isEmpty, link.conversationId != mainId {
                        Button {
                            open(SidechatRoute(source: message, destination: link.conversationId))
                        } label: {
                            Label(link.title.isEmpty ? String(localized: "Side chat") : link.title,
                                  systemImage: "arrow.up.right.bubble")
                        }
                    }
                }
                if let text = message.text, !text.isEmpty {
                    Button {
                        UIPasteboard.general.string = text
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                }
            }
        } else {
            content
        }
    }
}

struct SidechatDraft {
    var text = ""
    var attempted: StartSidechat?

    mutating func request(at point: String) -> StartSidechat {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let attempted, attempted.sidePoint == point, attempted.text == words { return attempted }
        let value = StartSidechat(sidePoint: point, text: words)
        attempted = value
        return value
    }
}

struct SidechatSheet: View {
    let route: SidechatRoute
    let main: ConversationFlow
    let list: ConversationsFlow
    @Binding var draft: SidechatDraft
    @Binding var recoveredQuestion: String
    @Environment(\.dismiss) private var dismiss
    @State private var started: String?
    @State private var sending = false
    @State private var problem: InstallationProblem?

    private var stale: Bool {
        if case .refused(_, _, 404) = problem { return true }
        return !main.messages.contains { $0.id == route.id && $0.sidePoint == route.source.sidePoint }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let id = started ?? route.destination {
                    ConversationScreen(flow: list.conversation(id), list: list, isSidechat: true)
                        .id(id)
                        .task { await main.refreshSidechatSource(route.source) }
                } else {
                    compose
                }
            }
            .navigationTitle("Side chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Label("Back to chat", systemImage: "chevron.backward")
                            .labelStyle(.iconOnly)
                    }
                    .disabled(sending)
                }
            }
        }
        .interactiveDismissDisabled(sending)
    }

    private var compose: some View {
        Form {
            Section {
                Text(route.source.text ?? "").lineLimit(4)
            } footer: {
                Text("Includes visible text through this message. Replies stay in the side chat.")
            }
            Section {
                TextField("Ask a separate question", text: $draft.text, axis: .vertical)
                    .lineLimit(3...8)
                    .accessibilityIdentifier("sidechat.input")
                    .disabled(sending)
                if stale {
                    Text("This message is unavailable. Refresh and choose a message again. Your question will be kept.")
                    Button("Refresh and choose again") {
                        recoveredQuestion = draft.text
                        draft = SidechatDraft()
                        Task { await main.refreshSidechatSource(route.source) }
                        dismiss()
                    }
                } else {
                    if problem == .offline {
                        Text("Could not reach the server. Check your connection and try again.")
                    } else if let problem {
                        problem.message.foregroundStyle(.red)
                    }
                    Button {
                        sending = true
                        Task { await send() }
                    } label: {
                        if sending { ProgressView() } else { Text("Send to side chat") }
                    }
                    .disabled(sending || !main.canWrite || draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .onAppear {
            if draft.text.isEmpty {
                draft.text = recoveredQuestion
                recoveredQuestion = ""
            }
        }
    }

    private func send() async {
        defer { sending = false }
        guard let point = route.source.sidePoint, !stale else { return }
        problem = nil
        let request = draft.request(at: point)
        do {
            started = try await list.startSidechat(from: main.conversationId, request: request)
            draft = SidechatDraft()
        } catch {
            problem = InstallationProblem.of(error)
        }
    }
}
