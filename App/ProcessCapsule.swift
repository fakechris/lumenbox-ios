import LumenBoxAuth
import SwiftUI

/// Consecutive reasoning and tool steps in one low-contrast capsule (`ProcessGroup`, `INV-2281`):
/// a single breathing line by default, its timeline when tapped. A line that is still under way
/// breathes; one that ended shows whether it went well.
struct ProcessCapsule: View {
    let group: ProcessGroup
    /// The capsules open, kept by the screen: opened by hand or by a search hit, closed by either.
    @Binding var expandedGroups: Set<String>

    private var isOpen: Bool { expandedGroups.contains(group.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                ChatHaptics.tap()
                withAnimation(.easeInOut(duration: 0.22)) {
                    if expandedGroups.contains(group.id) {
                        expandedGroups.remove(group.id)
                    } else {
                        expandedGroups.insert(group.id)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if group.isActive {
                        BreathingDot()
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                    }
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                    if group.entries.count > 1 {
                        Text(L10n.format("%lld steps", group.entries.count))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isOpen ? String(localized: "Hide the steps") : String(localized: "Show the steps"))
            .accessibilityValue(summary)

            if !isOpen {
                ForEach(group.entries.filter { $0.ok == false }) { entry in
                    Label(entry.text, systemImage: "xmark.circle")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }

            if isOpen {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(group.entries) { entry in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: icon(for: entry))
                                .font(.caption2)
                                .foregroundStyle(entry.finished ? (entry.ok == false ? .red : .secondary) : .secondary)
                            Text(entry.text.isEmpty ? String(localized: "Thinking…") : entry.text)
                                .font(.callout)
                                .foregroundStyle(entry.kind == .thinking ? .secondary : .primary)
                            if !entry.finished {
                                ProgressView()
                                    .controlSize(.mini)
                            }
                        }
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.fill.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private var summary: String {
        if group.latestSummary.isEmpty {
            return String(localized: "Thinking…")
        }
        return group.latestSummary
    }

    private func icon(for entry: ProcessEntry) -> String {
        switch entry.kind {
        case .thinking: "brain"
        case .toolStep: entry.finished ? (entry.ok == false ? "xmark.circle" : "checkmark.circle") : "gearshape"
        case .notice: "bolt"
        case .status: "info.circle"
        }
    }
}

/// A small dot that breathes while the agent works: quiet, and only while it really is working.
struct BreathingDot: View {
    @State private var breathing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Circle()
            .fill(.tint.opacity(0.85))
            .frame(width: 7, height: 7)
            .scaleEffect(breathing && !reduceMotion ? 1.45 : 0.85)
            .opacity(breathing && !reduceMotion ? 0.45 : 0.95)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                    breathing = true
                }
            }
            .accessibilityHidden(true)
    }
}
