import LumenBoxAuth
import SwiftUI

struct QuestionHistory: View {
    let questions: [ConversationTimeline.Question]
    let hasOlder: Bool
    let jump: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if questions.isEmpty {
                        Text("No questions in loaded messages")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(questions) { question in
                        let title = L10n.format("Question %lld", question.number)
                        let words = question.text.isEmpty ? String(localized: "Message without text") : question.text
                        NavigationLink {
                            ScrollView {
                                Text(verbatim: words)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding()
                            }
                            .navigationTitle(title)
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("Cancel") { dismiss() }
                                }
                            }
                            .safeAreaInset(edge: .bottom) {
                                Button("Jump to question") { jump(question.id) }
                                    .buttonStyle(.borderedProminent)
                                    .padding()
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(title)
                                    Spacer()
                                    if let at = question.at, let date = APITime.parse(at) {
                                        Text(date.formatted(date: .abbreviated, time: .shortened))
                                    }
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                Text(verbatim: words).lineLimit(3)
                            }
                        }
                        .accessibilityIdentifier("question." + question.id)
                    }
                } header: {
                    Text("Loaded messages · oldest first")
                } footer: {
                    if hasOlder {
                        Text("Load earlier messages at the top of the conversation to see more questions.")
                    }
                }
            }
            .navigationTitle("Question history")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}
