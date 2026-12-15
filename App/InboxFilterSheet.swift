import LumenBoxAuth
import LumenBoxContract
import SwiftUI

/// Choosing what the list of what waits is asked for (`InboxFilter`; `INV-2997`): by one agent, by
/// one kind of thing, only what is merely to read, and words. What is asked for is kept only while
/// the list stands.
struct InboxFilterSheet: View {
    /// What the list is asked with, once applied.
    @Binding var filter: InboxFilter
    /// The agents that may be chosen, as the installation lists them.
    let agents: [Agent]
    @Environment(\.dismiss) private var dismiss
    @State private var draft: InboxFilter

    init(filter: Binding<InboxFilter>, agents: [Agent]) {
        _filter = filter
        self.agents = agents
        _draft = State(initialValue: filter.wrappedValue)
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Agent", selection: $draft.agentId) {
                    Text("All agents").tag(String?.none)
                    ForEach(agents) { agent in
                        Text(agent.name).tag(Optional(agent.id))
                    }
                }
                .pickerStyle(.navigationLink)
                Picker("Kind", selection: $draft.kind) {
                    Text("All kinds").tag(String?.none)
                    ForEach(InboxWords.kinds, id: \.rawValue) { kind in
                        Text(InboxWords.kind(.known(kind))).tag(Optional(kind.rawValue))
                    }
                }
                .pickerStyle(.navigationLink)
                Toggle("Only what is to read", isOn: $draft.onlyToRead)
                TextField("Words", text: $draft.words)
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("needsyou.filter.words")
                Section {
                    Button("Clear the filter") { draft = .none }
                        .disabled(draft.isEmpty)
                }
            }
            .navigationTitle("Filter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        filter = draft
                        dismiss()
                    }
                    .accessibilityIdentifier("needsyou.filter.apply")
                }
            }
        }
    }
}
