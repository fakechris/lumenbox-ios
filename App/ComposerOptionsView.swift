import LumenBoxAuth
import LumenBoxContract
import SwiftUI

struct ComposerOptionsView: View {
    let list: ConversationsFlow
    let agentId: String
    let roster: RosterFlow
    let showTemplates: Bool
    @Binding var draft: String

    @State private var templates: [StarterPrompt] = []
    @State private var skills: [Skill] = []
    @State private var loading = false
    @State private var unavailable = false
    @State private var retry = 0

    private var trigger: ComposerTrigger? { ComposerTrigger(draft) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let trigger {
                suggestions(trigger)
            } else if showTemplates && draft.isEmpty {
                strip {
                    ForEach(Array(templates.enumerated()), id: \.offset) { _, template in
                        Button(template.title) { draft = template.promptTemplate }
                    }
                }
            }
        }
        .task(id: showTemplates) {
            guard showTemplates else { return }
            do {
                let options = try await list.starterPrompts(for: agentId)
                guard !Task.isCancelled else { return }
                templates = options.isEmpty ? Self.defaults : options
            } catch {
                guard !Task.isCancelled else { return }
                templates = (error as? InstallationProblem) == .accessRemoved ? [] : Self.defaults
            }
        }
        .task(id: trigger?.kind == .skill ? retry : nil) {
            guard trigger?.kind == .skill else { return }
            await loadSkills()
        }
    }

    @ViewBuilder private func suggestions(_ trigger: ComposerTrigger) -> some View {
        if trigger.kind == .mention {
            let matches = roster.agents.filter { trigger.matches($0.name, $0.id, $0.title) }
            strip {
                ForEach(matches) { agent in
                    Button("@" + agent.name) { draft = trigger.mentioning(agent.name) }
                }
                if matches.isEmpty { Text("No matching agents") }
            }
        } else if loading {
            ProgressView().controlSize(.small).padding(.horizontal)
        } else if unavailable {
            HStack {
                Text("Skills unavailable")
                Button("Retry") { retry += 1 }
            }.font(.footnote).padding(.horizontal)
        } else {
            let matches = skills.filter { trigger.matches($0.name, $0.slug, $0.description) }
            strip {
                ForEach(matches, id: \.slug) { skill in
                    Button(skill.name) { draft = trigger.using(skill) }
                        .accessibilityHint(skill.description)
                }
                if matches.isEmpty { Text("No matching skills") }
            }
        }
    }

    private func strip<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8, content: content)
                .font(.subheadline)
                .buttonStyle(.bordered)
                .padding(.horizontal, 12)
                .padding(.top, 6)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func loadSkills() async {
        loading = true
        skills = []
        unavailable = false
        do {
            let options = try await list.skills(for: agentId)
            guard !Task.isCancelled else { return }
            skills = options
        } catch {
            guard !Task.isCancelled else { return }
            unavailable = true
        }
        loading = false
    }

    private static let defaults: [StarterPrompt] = [
        .init(title: String(localized: "Daily brief"),
              promptTemplate: String(localized: "Summarize progress and blockers, then list today’s top three priorities:")),
        .init(title: String(localized: "Diagnose a failure"),
              promptTemplate: String(localized: "Find the root cause, suggest a fix and explain how to verify it. Symptoms:")),
        .init(title: String(localized: "Digest a long document"),
              promptTemplate: String(localized: "Summarize the key conclusions, disagreements and decisions I need to make:"))
    ]
}
