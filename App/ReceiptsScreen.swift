import LumenBoxAuth
import LumenBoxContract
import SwiftUI

/// What became of what waited (`GET /api/v1/inbox/receipts`; `INV-2997`): one installation's
/// receipts, the newest first — what was decided, by whom, from where and when, and what the
/// person wrote. Read-only. What was read is kept, to be read again while the installation
/// cannot be reached.
struct ReceiptsScreen: View {
    let flow: InboxReceiptsFlow

    var body: some View {
        List {
            if flow.wasReset {
                Section {
                    Text("The server no longer keeps what came before this. What follows is what it still has.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(flow.receipts, id: \.id) { receipt in
                ReceiptRow(receipt: receipt)
            }
            if let problem = flow.lastProblem {
                Section {
                    problem.message
                    Button("Try again") { Task { await flow.load() } }
                }
            }
            if flow.hasMore {
                Section {
                    Button("Load more") { Task { await flow.loadMore() } }
                }
            }
        }
        .overlay {
            if case .loading = flow.phase, flow.receipts.isEmpty {
                ProgressView()
            } else if flow.receipts.isEmpty, case .ready = flow.phase {
                ContentUnavailableView("Nothing was handled yet", systemImage: "checkmark.circle")
            } else if flow.receipts.isEmpty, case .failed(let problem) = flow.phase {
                ContentUnavailableView {
                    Label("Could not read what was handled", systemImage: "exclamationmark.bubble")
                } description: {
                    problem.message
                } actions: {
                    Button("Try again") { Task { await flow.load() } }
                }
            }
        }
        .navigationTitle("Handled")
        .navigationBarTitleDisplayMode(.inline)
        .task { await flow.load() }
        .refreshable { await flow.load() }
    }
}

/// One receipt: what it was about, then one line of what became of it — what, for how long when
/// that was a term, by whom, from where — then when, and what the person wrote.
struct ReceiptRow: View {
    let receipt: InboxReceipt

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(receipt.title ?? InboxWords.receiptKind(receipt.kind))
                .font(.headline)
            Text(line)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Text(InboxWords.when(receipt.at))
                if let agent = receipt.agentName {
                    Text(L10n.format("Agent: %@", agent))
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let action = receipt.approval?.action, action != receipt.title {
                Text(action)
                    .font(.subheadline)
            }
            if let reason = receipt.approval?.reason, !reason.isEmpty {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let text = receipt.text, !text.isEmpty {
                Text(text)
                    .font(.subheadline)
                    .textSelection(.enabled)
            }
            if let files = receipt.files, !files.isEmpty {
                Text(L10n.format("%lld files", files.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var line: String {
        var parts = [InboxWords.outcome(receipt.outcome)]
        if let term = receipt.approval.flatMap({ InboxWords.term($0.decision) }) { parts.append(term) }
        parts.append(InboxWords.who(receipt.by))
        if let door = receipt.by.door.flatMap(InboxWords.door) { parts.append(door) }
        return parts.joined(separator: " · ")
    }
}
