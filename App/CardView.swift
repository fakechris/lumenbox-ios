import LumenBoxAuth
import LumenBoxContract
import SwiftUI

struct CardView: View {
    let card: MessageCard
    let flow: ConversationFlow
    let surroundings: ConversationSurroundings
    let attachments: [MessageAttachment]
    @State private var surface: CardSurface
    @State private var sending = false
    @State private var sent: [String: String] = [:]
    @State private var problem: InstallationProblem?

    init(card: MessageCard, flow: ConversationFlow, surroundings: ConversationSurroundings, attachments: [MessageAttachment]) {
        self.card = card
        self.flow = flow
        self.surroundings = surroundings
        self.attachments = attachments
        _surface = State(initialValue: CardSurface(surfaceId: card.surfaceId, a2ui: card.a2ui))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title = card.title { Text(title).font(.headline) }
            let roots = surface.roots
            ForEach(roots, id: \.id) { root in
                CardComponent(node: root, surface: $surface, surroundings: surroundings, attachments: attachments,
                              sent: sent, send: send)
            }
            .disabled(card.closed == true || sending)
            if sending { ProgressView() }
            if let problem { problem.message.font(.caption).foregroundStyle(.red) }
            if card.closed == true { Label("Card closed", systemImage: "lock").font(.caption) }
            else if roots.isEmpty { Text("Card unavailable").font(.caption) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12))
        .onChange(of: card.a2ui) {
            surface.refresh(surfaceId: card.surfaceId, a2ui: card.a2ui)
            sent.removeAll()
            problem = nil
        }
    }

    private func send(_ node: CardSurface.Node, _ key: String) {
        guard !sending, card.closed != true, sent[node.identity] == nil, !surface.invalid(node),
              let event = surface.event(key, of: node) else { return }
        sending = true
        problem = nil
        Task {
            let result = await flow.act(surfaceId: card.surfaceId, action: event.action, contextJson: event.contextJson)
            sending = false
            problem = result
            if problem == nil {
                sent[node.identity] = key
                ChatHaptics.success()
            } else { ChatHaptics.failure() }
        }
    }
}

extension CardSurface.Node {
    var identity: String { scope + "/" + id }
}

struct CardComponent: View {
    let node: CardSurface.Node
    @Binding var surface: CardSurface
    let surroundings: ConversationSurroundings
    let attachments: [MessageAttachment]
    let sent: [String: String]
    let send: (CardSurface.Node, String) -> Void
    @State private var tab = 0
    @State private var showingModal = false

    var submitted: Bool { sent.values.contains("action") }

    func value(_ key: String) -> Any? { surface.value(key, of: node) }
    func string(_ key: String) -> String { CardSurface.string(value(key)) }
    func objects(_ key: String) -> [CardSurface.Object] { value(key) as? [CardSurface.Object] ?? [] }
    func binding<T>(_ fallback: T) -> Binding<T> {
        Binding(get: { value("value") as? T ?? fallback }, set: { surface.set($0, for: node) })
    }

    var body: some View {
        content
            .frame(maxWidth: node.properties["weight"] != nil ? .infinity : nil, alignment: .leading)
    }

    private func child(_ item: CardSurface.Node) -> some View {
        CardComponent(node: item, surface: $surface, surroundings: surroundings, attachments: attachments,
                      sent: sent, send: send)
    }

    private var children: some View {
        ForEach(node.children, id: \.identity) { item in child(item) }
    }

    @ViewBuilder private var content: some View {
        switch node.kind {
        case "Row":
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { children }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 10) { children }
            }
        case "Column", "List":
            if string("direction") == "horizontal" {
                ScrollView(.horizontal) { HStack { children } }
            } else {
                VStack(alignment: string("align") == "end" ? .trailing : string("align") == "center" ? .center : .leading, spacing: 12) {
                    ForEach(Array(node.children.enumerated()), id: \.element.identity) { i, item in
                        HStack(alignment: .top) {
                            if string("listStyle") == "ordered" { Text(verbatim: String(i + 1) + ".") }
                            if string("listStyle") == "unordered" { Text(verbatim: "•") }
                            child(item)
                        }
                    }
                }
            }
        case "Card":
            GroupBox { children }
        case "Divider": Divider()
        case "Tabs":
            let tabs = objects("tabs")
            Picker("", selection: $tab) {
                ForEach(tabs.indices, id: \.self) { i in
                    Text(CardSurface.string(tabs[i]["title"])).tag(i)
                }
            }.pickerStyle(.segmented)
            if node.children.indices.contains(tab) { child(node.children[tab]).id(tab) }
        case "Modal":
            if node.children.count == 2 {
                Button { showingModal = true } label: {
                    let trigger = node.children[0]
                    Text(CardSurface.string(surface.value("text", of: trigger.children.first ?? trigger)))
                }
                .buttonStyle(.bordered)
                .sheet(isPresented: $showingModal) {
                    NavigationStack {
                        ScrollView { child(node.children[1]).padding() }
                            .toolbar { Button("Close") { showingModal = false } }
                    }
                }
            }
        case "TextField", "CheckBox", "ChoicePicker", "Slider", "DateTimeInput":
            if submitted { summary } else { input }
        case "Table":
            CardTable(rows: objects("rows"), columns: objects("columns"), caption: string("caption"),
                      rowKey: value("rowKey") as? String, selectable: value("selectable") as? Bool == true,
                      sortable: value("sortable") as? Bool != false, readOnly: submitted, selection: binding([String]()))
        case "Button", "Approve":
            actions.disabled(surface.invalid(node))
            validation
        default: display
        }
    }

    @ViewBuilder var validation: some View {
        let rules = objects("checks")
        ForEach(rules.indices, id: \.self) { index in
            if rules[index]["condition"] as? Bool != true, let message = rules[index]["message"] as? String {
                Text(message).font(.caption).foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder private var actions: some View {
        let decision = node.kind == "Approve"
        VStack(alignment: .leading, spacing: 8) {
            if decision {
                if !string("title").isEmpty { Text(string("title")).font(.headline) }
                if !string("detail").isEmpty { Text(string("detail")).foregroundStyle(.secondary) }
            }
            if let key = sent[node.identity] {
                let label = key == "onApprove" ? string("approveLabel") : string("rejectLabel")
                let fallback = key == "onApprove" ? String(localized: "Approve") : String(localized: "Reject")
                let receipt = decision ? L10n.format("Host received your choice: “%@”", label.isEmpty ? fallback : label)
                    : String(localized: "Host received your response")
                Label(receipt, systemImage: "tray.and.arrow.down")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(receipt)
                    .accessibilityIdentifier("card.sent." + node.identity)
            } else if decision {
                HStack {
                    if surface.event("onApprove", of: node) != nil {
                        Button(string("approveLabel").isEmpty ? String(localized: "Approve") : string("approveLabel")) {
                            send(node, "onApprove")
                        }.buttonStyle(.borderedProminent)
                    }
                    if surface.event("onReject", of: node) != nil {
                        Button(string("rejectLabel").isEmpty ? String(localized: "Reject") : string("rejectLabel")) {
                            send(node, "onReject")
                        }.buttonStyle(.bordered)
                    }
                }
            } else if let event = surface.event("action", of: node) {
                Button { send(node, "action") } label: {
                    Group {
                        if let label = node.children.first { Text(CardSurface.string(surface.value("text", of: label))) }
                        else { Text(string("text").isEmpty ? event.action : string("text")) }
                    }.frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }
}
