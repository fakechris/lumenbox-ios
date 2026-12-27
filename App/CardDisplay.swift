import Charts
import LumenBoxAuth
import SwiftUI

extension CardComponent {
    private var tone: Color {
        switch string("tone") {
        case "ok": .green
        case "warn": .orange
        case "danger": .red
        case "info": .blue
        default: .secondary
        }
    }

    @ViewBuilder var display: some View {
        switch node.kind {
        case "Text", "Markdown":
            if string("variant").hasPrefix("h") {
                Text(string("text")).font(.headline).accessibilityAddTraits(.isHeader)
            } else { markdown }
        case "Code":
            heading
            ConversationMarkdownView(blocks: [.code(language: string("language"), code: string("text"))])
        case "Callout":
            VStack(alignment: .leading) {
                heading
                markdown
            }.padding(10).background(tone.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        case "Icon":
            let symbols = ["check": "checkmark.circle", "warning": "exclamationmark.triangle", "info": "info.circle",
                           "error": "xmark.circle", "star": "star", "favorite": "heart", "delete": "trash", "add": "plus"]
            Image(systemName: symbols[string("name")] ?? "circle").accessibilityLabel(string("name"))
        case "Badge":
            Text(string("text")).font(.caption.bold()).foregroundStyle(tone)
                .padding(.horizontal, 9).padding(.vertical, 5).background(tone.opacity(0.12), in: Capsule())
        case "Stat":
            VStack(alignment: .leading, spacing: 2) {
                Text(string("label")).font(.caption).foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(string("value")).font(.title2.bold()).monospacedDigit()
                    Text(string("unit")).foregroundStyle(.secondary)
                    if !string("delta").isEmpty { Text(string("delta")).foregroundStyle(tone) }
                }
            }
        case "KeyValue":
            let items = objects("items")
            ForEach(items.indices, id: \.self) { index in
                LabeledContent(CardSurface.string(items[index]["key"]), value: CardSurface.string(items[index]["value"]))
            }
        case "Progress": progress
        case "Chart":
            heading
            CardChart(points: objects("points"), line: string("kind") == "line", unit: string("unit"))
                .frame(height: max(100, min(360, value("height") as? Double ?? 160)))
        case "Link", "TaskProgress", "FilePreview": destination
        default:
            if !string("text").isEmpty { Text(string("text")) }
        }
    }

    @ViewBuilder private var heading: some View {
        if !string("title").isEmpty { Text(string("title")).font(.subheadline.bold()) }
    }

    private var markdown: some View {
        ConversationMarkdownView(blocks: MarkdownBlockParser.parse(string("text")), work: surroundings.work,
                                 attachments: attachments, openFile: surroundings.openFile)
    }

    private var progress: some View {
        let steps = objects("steps")
        let marks = ["todo": "circle", "doing": "circle.lefthalf.filled", "done": "checkmark.circle.fill",
                     "failed": "xmark.circle", "skipped": "minus.circle"]
        return VStack(alignment: .leading, spacing: 6) {
            heading
            if let percent = value("value") as? Double {
                ProgressView(value: min(100, max(0, percent)), total: 100)
            }
            ForEach(steps.indices, id: \.self) { i in
                let step = steps[i]
                let status = CardSurface.string(step["status"])
                Label(CardSurface.string(step["label"]), systemImage: marks[status] ?? "circle")
                    .accessibilityValue(status)
                if let note = step["note"] as? String { Text(note).font(.caption) }
            }
            HStack {
                Text(string("label"))
                if let percent = value("value") as? Double {
                    Spacer()
                    Text((percent / 100).formatted(.percent))
                }
            }.font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var destination: some View {
        let target = string(node.kind == "TaskProgress" ? "taskId" : node.kind == "FilePreview" ? "path" : "to")
        let label = string(node.kind == "FilePreview" ? "title" : "text")
        if let work = surroundings.work.first(where: { $0.id == target }), let url = AgentWork.address(of: work.id) {
            Link(label.isEmpty ? work.title : label, destination: url)
            if node.kind == "TaskProgress" { Text(work.stage ?? work.state.rawValue).font(.caption) }
        } else if node.kind == "Link", let url = URL(string: target), ["https", "http"].contains(url.scheme?.lowercased()), url.host != nil {
            Link(label.isEmpty ? target : label, destination: url)
        } else if let file = attachments.first(where: { $0.id == target || $0.name == target }), file.unavailable != true {
            Button(label.isEmpty ? file.name : label) { surroundings.openFile(file) }
        } else {
            // A box path is not a phone URL. Only open files the host made available.
            Label(label.isEmpty ? target : label, systemImage: "lock").foregroundStyle(.secondary)
        }
    }
}

private struct CardChart: View {
    let points: [CardSurface.Object]
    let line: Bool
    let unit: String

    var body: some View {
        if points.isEmpty {
            Text("No data").foregroundStyle(.secondary)
        } else {
            Chart(points.indices, id: \.self) { i in
                let point = points[i]
                let label = CardSurface.string(point["label"])
                if let number = point["value"] as? Double, number.isFinite {
                    let x = PlottableValue.value("Label", label)
                    let y = PlottableValue.value("Value", number)
                    if line {
                        LineMark(x: x, y: y).symbol(.circle)
                    } else {
                        BarMark(x: x, y: y)
                    }
                }
            }
            .chartYAxisLabel(unit)
        }
    }
}
