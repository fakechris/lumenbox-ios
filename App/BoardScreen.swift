import LumenBoxAuth
import LumenBoxContract
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// The board and the work of one installation (`BoardFlow`, `INV-2247`): a section per state with
/// its cards, each leading to the work's words and what it handed over — a deliverable's bytes
/// shown in the system's preview.
struct BoardScreen: View {
    let flow: BoardFlow
    let conversations: ConversationsFlow
    @State private var readingMore = false

    private var extraWork: [Work] {
        let onBoard = Set((flow.board?.columns ?? []).flatMap(\.cards).map(\.id))
        return flow.work.filter { !onBoard.contains($0.id) }
    }

    var body: some View {
        List {
            ForEach(flow.board?.columns ?? [], id: \.id.rawValue) { column in
                Section {
                    ForEach(column.cards) { work in
                        NavigationLink {
                            WorkScreen(work: work, board: flow, conversations: conversations)
                        } label: {
                            card(work)
                        }
                    }
                    if column.total > column.cards.count {
                        Text(L10n.format("%lld more in this column", column.total - column.cards.count))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    LabeledContent(column.title) {
                        Text(column.total.formatted())
                    }
                }
            }
            if !extraWork.isEmpty {
                Section("More work") {
                    ForEach(extraWork) { work in
                        NavigationLink {
                            WorkScreen(work: work, board: flow, conversations: conversations)
                        } label: {
                            card(work)
                        }
                    }
                }
            }
            if flow.nextCursor != nil, case .ready = flow.phase {
                Section {
                    Button {
                        Task {
                            readingMore = true
                            await flow.loadMore()
                            readingMore = false
                        }
                    } label: {
                        HStack {
                            Text("Load more")
                            Spacer()
                            if readingMore { ProgressView() }
                        }
                    }
                    .disabled(readingMore)
                }
            }
        }
        .overlay {
            if flow.phase == .loading {
                ProgressView()
            } else if flow.phase == .ready, (flow.board?.columns ?? []).isEmpty, extraWork.isEmpty, flow.nextCursor == nil {
                ContentUnavailableView("Nothing on the board", systemImage: "rectangle.3.group", description: Text("Work the agent is asked for shows here."))
            } else if case .failed(let problem) = flow.phase {
                ContentUnavailableView {
                    Label("Could not read the board", systemImage: "exclamationmark.rectangle")
                } description: {
                    problem.message
                } actions: {
                    Button("Try again") { Task { await flow.load() } }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .navigationTitle("Board")
        .navigationBarTitleDisplayMode(.inline)
        .task { await flow.load() }
        .refreshable { await flow.load() }
    }

    /// A card: what it is, who is on it, and whether it waits on the person.
    private func card(_ work: Work) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(work.title)
            HStack(spacing: 6) {
                if work.waitsOnMe {
                    Text("Waits on you")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.tint.opacity(0.15), in: Capsule())
                }
                if let agent = work.agentName {
                    Text(agent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let due = work.due {
                    Text(L10n.format("due %@", due))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let summary = work.summary, !summary.isEmpty {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }
}

/// A task on the stack of 事, named by its id: where a tapped banner about one goes (`INV-2687`).
struct TaskRoute: Hashable {
    let installationId: String
    let workId: String
}

/// One card of the board opened by its id — it may be behind the board's first page, or not on
/// the board at all: read first, then the work's page.
struct TaskOpeningScreen: View {
    let workId: String
    let board: BoardFlow
    let conversations: ConversationsFlow
    @State private var work: Work?
    @State private var problem: InstallationProblem?

    var body: some View {
        Group {
            if let work {
                WorkScreen(work: work, board: board, conversations: conversations)
            } else if let problem {
                ContentUnavailableView {
                    Label("Could not read the task", systemImage: "exclamationmark.rectangle")
                } description: {
                    problem.message
                } actions: {
                    Button("Try again") { Task { await read() } }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Task")
        .navigationBarTitleDisplayMode(.inline)
        .task { await read() }
    }

    private func read() async {
        problem = nil
        guard let read = await board.card(workId) else {
            problem = board.lastProblem ?? .unexpected
            return
        }
        work = read
    }
}

/// One card of the board: the request, what was done so far, and what it handed over.
struct WorkScreen: View {
    let work: Work
    let board: BoardFlow
    let conversations: ConversationsFlow
    @State private var current: Work?
    @State private var opening: String?
    @State private var preview: PreparedPreviewFile?
    @State private var problem: InstallationProblem?

    private var shown: Work { current ?? work }

    var body: some View {
        List {
            Section {
                LabeledContent("State") { Text(shown.state.rawValue) }
                if let agent = shown.agentName {
                    LabeledContent("Agent") { Text(agent) }
                }
                if let due = shown.due {
                    LabeledContent("Due") { Text(due) }
                }
                if shown.waitsOnMe {
                    Label("This waits on you.", systemImage: "hand.raised")
                }
                if let conversation = shown.conversationId {
                    NavigationLink("Open the conversation") {
                        ConversationScreen(flow: conversations.conversation(conversation), list: conversations)
                    }
                }
            }
            if let summary = shown.summary, !summary.isEmpty {
                Section("What was done") {
                    Text(summary)
                        .textSelection(.enabled)
                }
            }
            if let description = shown.description, !description.isEmpty {
                Section("The request") {
                    Text(description)
                        .textSelection(.enabled)
                }
            }
            Section("Handed over") {
                ForEach(shown.deliverables ?? []) { deliverable in
                    Button {
                        Task { await open(deliverable) }
                    } label: {
                        HStack {
                            Image(systemName: "doc")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(deliverable.name)
                                if let note = deliverable.note {
                                    Text(note)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if opening == deliverable.id {
                                ProgressView()
                            } else {
                                Image(systemName: "arrow.up.forward.app")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(opening != nil)
                }
                if shown.deliverables?.isEmpty != false {
                    Text("Nothing yet.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(shown.title)
        .navigationBarTitleDisplayMode(.inline)
        // The board's record takes the page's place only where it says a later moment than the one
        // the page was opened with — the board's list may hold an older one than the roster gave —
        // and where it says the same one, each fills the other in (`AgentWork.reconciled`).
        .task {
            guard let read = await board.card(work.id) else { return }
            current = AgentWork.reconciled(work, with: read)
        }
        .sheet(item: $preview) { file in
            QuickLookPreview(file: file)
                .ignoresSafeArea()
        }
        .alert(
            "Could not open it",
            isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } }),
            presenting: problem
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { problem in
            problem.message
        }
    }

    /// A deliverable's record, then its bytes, written to a protected preview file before opening
    /// QuickLook so filesystem failures surface in the existing alert instead of a blank preview.
    private func open(_ deliverable: DeliverableRef) async {
        opening = deliverable.id
        defer { opening = nil }
        do {
            let record = try await board.deliverable(deliverable.id)
            let file = try await board.file(of: record)
            preview = try PreparedPreviewFile(file: file)
        } catch let installationProblem as InstallationProblem {
            problem = installationProblem
        } catch {
            problem = .unexpected
        }
    }
}

/// A deliverable's bytes prepared on disk under complete file protection for `QuickLookPreview`,
/// removing its temporary directory automatically once the preview closes.
final class PreparedPreviewFile: Identifiable {
    let id: String
    let directory: URL
    let url: URL

    init(file: BoardFlow.File) throws {
        // Strip directory components and traversal segments; QuickLook goes by extension, so
        // add one from the MIME type when the name has none.
        let base = (file.name as NSString).lastPathComponent
        var name = (base.isEmpty || base == "." || base == "..") ? file.id : base
        name = name.replacingOccurrences(of: "/", with: "-")
        if (name as NSString).pathExtension.isEmpty, let ext = UTType(mimeType: file.mimeType)?.preferredFilenameExtension {
            name += "." + ext
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("previews", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(name)
        do {
            try file.data.write(to: target, options: .completeFileProtection)
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
        self.id = file.id
        self.directory = dir
        self.url = target
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// A deliverable's bytes in the system's preview (`QuickLook`), backed by `PreparedPreviewFile`.
struct QuickLookPreview: UIViewControllerRepresentable {
    let file: PreparedPreviewFile

    func makeCoordinator() -> Coordinator {
        Coordinator(file: file)
    }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let file: PreparedPreviewFile

        init(file: PreparedPreviewFile) {
            self.file = file
            super.init()
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            file.url as NSURL
        }
    }
}
