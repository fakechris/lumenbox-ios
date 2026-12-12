import LumenBoxAuth
import LumenBoxContract
import SwiftUI

struct ReplyPreviewButton: View {
    let item: InboxItem
    let flow: InboxFlow
    @State private var showing = false

    var body: some View {
        Button("Review reply") { showing = true }
            .sheet(isPresented: $showing) {
                ReplyPreviewSheet(item: item, flow: flow)
            }
    }
}

private struct ReplyPreviewSheet: View {
    let item: InboxItem
    let flow: InboxFlow
    @Environment(\.dismiss) private var dismiss
    @State private var preview: InboxFlow.Preview?
    @State private var failure: String?
    @State private var request: Task<Void, Never>?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            List {
                if let preview {
                    Section("Recipient") { Text(verbatim: preview.reply.destination) }
                    Section("Original reply") {
                        Text(verbatim: preview.reply.content).textSelection(.enabled)
                    }
                    if preview.reply.fate != "not-sent" {
                        Text("Delivery was not confirmed. Sending again may create a duplicate.")
                            .foregroundStyle(.orange)
                    }
                    Section {
                        if item.permits(.resend, preview: preview.reply) {
                            Button("Send again") { submit(preview, .resend) }
                        }
                        if item.permits(.discard, preview: preview.reply) {
                            Button("Discard reply", role: .destructive) { submit(preview, .discard) }
                        }
                    }
                }
                if let failure {
                    Text(verbatim: failure)
                    Button("Refresh preview") { request = Task { await load() } }
                }
                if busy { ProgressView() }
            }
            .disabled(busy)
            .navigationTitle("Review reply")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Close") { dismiss() }
            }
            .onDisappear { request?.cancel() }
            .task { await load() }
        }
    }

    private func load() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        failure = nil
        do {
            preview = try await flow.previewReply(item)
        } catch {
            show(error)
        }
    }

    private func submit(_ value: InboxFlow.Preview, _ action: ReplyDecision) {
        guard !busy else { return }
        busy = true
        request = Task {
            defer { busy = false }
            do {
                let result = try await flow.recoverReply(value, action: action)
                if result == "sent" || result == "discarded" {
                    dismiss()
                } else {
                    preview = nil
                    failure = String(localized: "Delivery is still unconfirmed. Check the recipient before trying again.")
                }
            } catch {
                show(error)
            }
        }
    }

    private func show(_ error: Error) {
        preview = nil
        if case .refused(_, let message, _) = InstallationProblem.of(error), !message.isEmpty {
            failure = message
        } else {
            failure = String(localized: "Could not verify the reply. Refresh before trying again.")
        }
    }
}
