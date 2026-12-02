import AVFoundation
import LumenBoxAuth
import LumenBoxContract
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The conversations of one installation (`ConversationsFlow`, `INV-2247`): what each is about,
/// whether the agent is in a turn in it, and whether something is new in it since it was last read.
/// The list is read when the screen appears — from the change ledger, so it is current — and kept
/// so from the events stream while the screen is on.
struct ConversationsScreen: View {
    let flow: ConversationsFlow
    @Environment(\.scenePhase) private var scenePhase
    @State private var readingMore = false

    var body: some View {
        List {
            ForEach(flow.conversations) { conversation in
                NavigationLink {
                    ConversationScreen(flow: flow.conversation(conversation.id), list: flow)
                } label: {
                    row(conversation)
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
            } else if flow.phase == .ready, flow.conversations.isEmpty {
                ContentUnavailableView(
                    "No conversations yet",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("What is said to the agent on the Mac or the page shows here.")
                )
            } else if case .failed(let problem) = flow.phase {
                ContentUnavailableView {
                    Label("Could not read the conversations", systemImage: "exclamationmark.bubble")
                } description: {
                    problem.message
                } actions: {
                    Button("Try again") { Task { await flow.load() } }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .navigationTitle("Conversations")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await flow.load()
            guard !Task.isCancelled else { return }
            await flow.watch()
        }
        .onDisappear { flow.unwatch() }
        .refreshable { await flow.load() }
        // Back from the background: caught up from the ledger first.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await flow.load() } }
        }
    }

    private func row(_ conversation: Conversation) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(conversation.title)
                Text(subtitle(conversation))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if conversation.running {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Working on it")
            } else if flow.hasChanged(conversation) {
                Image(systemName: "circle.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(.tint)
                    .accessibilityLabel("Something new")
            }
        }
        .accessibilityValue(flow.hasChanged(conversation) ? "Something new" : "")
    }

    private func subtitle(_ conversation: Conversation) -> String {
        conversation.running ? String(localized: "Working on it") : conversation.agentName
    }
}

/// One conversation on the phone (`ConversationFlow`): the record, the agent's words as they come,
/// and the person's own — sent once however the way behaves. Its stream is read while the screen is
/// on, and no longer.
struct ConversationScreen: View {
    let flow: ConversationFlow
    let list: ConversationsFlow
    @State private var drafting = ""
    @State private var attachments: [Upload] = []
    @State private var knownUploads: [String: Upload] = [:]
    @State private var photos: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var uploadingCount = 0
    @State private var sending = false
    @State private var problem: InstallationProblem?
    @State private var voice = VoiceMemo()

    private var trimmed: String { drafting.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                if flow.hasOlder {
                    Section {
                        Button("Load earlier messages") { Task { await flow.loadOlder() } }
                    }
                }
                ForEach(flow.messages) { message in
                    MessageView(message: message, flow: flow)
                }
                ForEach(flow.echoes) { echo in
                    MessageView(message: echo, flow: flow)
                }
                ForEach(flow.pending) { pending in
                    PendingView(pending: pending, flow: flow) { restore(pending) }
                }
                if flow.live.running || !flow.live.text.isEmpty || !flow.live.steps.isEmpty {
                    LiveView(live: flow.live)
                }
                Color.clear.frame(height: 1).id("bottom")
            }
            .onChange(of: flow.messages.last?.id) { _, _ in scrollToBottom(proxy) }
            .onChange(of: flow.echoes.last?.id) { _, _ in scrollToBottom(proxy) }
            .onChange(of: flow.pending.last?.id) { _, _ in scrollToBottom(proxy) }
            .onChange(of: flow.live.text) { _, _ in scrollToBottom(proxy) }
        }
        .overlay {
            if flow.phase == .loading {
                ProgressView()
            } else if case .failed(let problem) = flow.phase {
                ContentUnavailableView {
                    Label("Could not read the conversation", systemImage: "exclamationmark.bubble")
                } description: {
                    problem.message
                } actions: {
                    Button("Try again") { Task { await flow.start() } }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .safeAreaInset(edge: .bottom) { composer }
        .navigationTitle(list.conversations.first { $0.id == flow.conversationId }?.title ?? String(localized: "Conversation"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !flow.canWrite {
                ToolbarItem(placement: .topBarTrailing) {
                    Image(systemName: "lock")
                        .accessibilityLabel("Read only")
                }
            }
        }
        .task {
            await flow.start()
            list.markRead(flow.conversationId)
        }
        .onDisappear {
            voice.cancel()
            flow.stop()
        }
        .onChange(of: photos) { _, items in
            photos = []
            Task { await upload(items) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            Task { await importFile(result) }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        proxy.scrollTo("bottom", anchor: .bottom)
    }

    // MARK: - The composer

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(attachments) { upload in
                            HStack(spacing: 4) {
                                Label(upload.name, systemImage: "paperclip")
                                Button {
                                    attachments.removeAll { $0.id == upload.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove")
                            }
                            .font(.caption)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.fill.quaternary, in: Capsule())
                        }
                    }
                }
            }
            if uploadingCount > 0 {
                ProgressView("Uploading…")
            }
            if let problem {
                problem.message
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if voice.recording {
                HStack {
                    Label("Recording…", systemImage: "mic.fill")
                        .foregroundStyle(.red)
                    Spacer()
                    Button("Stop and attach") {
                        if let memo = voice.stop() {
                            Task {
                                uploadingCount += 1
                                defer { uploadingCount -= 1 }
                                await put(memo.data, name: memo.name, mimeType: memo.mimeType)
                            }
                        }
                    }
                }
            }
            HStack(alignment: .bottom) {
                TextField("Message", text: $drafting, axis: .vertical)
                    .lineLimit(1...6)
                    .textFieldStyle(.roundedBorder)
                    .disabled(!flow.canWrite)
                if flow.canWrite {
                    Menu {
                        PhotosPicker(selection: $photos, matching: .images) {
                            Label("Photo", systemImage: "photo")
                        }
                        Button {
                            importing = true
                        } label: {
                            Label("File", systemImage: "doc")
                        }
                        Button {
                            Task { await voice.start() }
                        } label: {
                            Label("Voice memo", systemImage: "mic")
                        }
                    } label: {
                        Image(systemName: "paperclip")
                    }
                    .accessibilityLabel("Attach")
                    if flow.live.running {
                        Button {
                            Task { await flow.stopTurn() }
                        } label: {
                            Image(systemName: "stop.circle.fill")
                        }
                        .accessibilityLabel("Stop")
                    } else {
                        Button {
                            send()
                        } label: {
                            Image(systemName: "arrow.up.circle.fill")
                        }
                        .disabled(sending || uploadingCount > 0 || (trimmed.isEmpty && attachments.isEmpty))
                        .accessibilityLabel("Send")
                    }
                }
            }
        }
        .padding(8)
        .background(.bar)
    }

    private func send() {
        guard !sending, uploadingCount == 0 else { return }
        let words = trimmed
        let sentAttachments = attachments
        let ids = sentAttachments.map(\.id)
        sending = true
        drafting = ""
        attachments = []
        problem = nil
        Task {
            defer { sending = false }
            let failure = await flow.send(words, attachmentIds: ids)
            // Keep newer user edits intact; if the composer is still untouched, restore the whole
            // failed message, otherwise PendingView lets the user restore both text and attachments.
            if let failure {
                problem = failure
                if drafting.isEmpty, attachments.isEmpty {
                    drafting = words
                    attachments = sentAttachments
                }
            }
        }
    }

    /// Restores a failed message's text and attachments into the composer without dropping existing ones.
    private func restore(_ failed: ConversationFlow.Pending) {
        if !failed.text.isEmpty {
            drafting = drafting.isEmpty ? failed.text : (drafting + "\n" + failed.text)
        }
        let existingIds = Set(attachments.map(\.id))
        for id in failed.attachmentIds where !existingIds.contains(id) {
            if let upload = knownUploads[id] {
                attachments.append(upload)
            }
        }
    }

    private func upload(_ items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { return }
        uploadingCount += 1
        defer { uploadingCount -= 1 }
        var loadFailed = false
        for (index, item) in items.enumerated() {
            guard let data = try? await item.loadTransferable(type: Data.self) else {
                loadFailed = true
                continue
            }
            let type = item.supportedContentTypes.first
            let ext = type?.preferredFilenameExtension ?? "jpg"
            await put(data, name: "photo-" + String(index + 1) + "." + ext, mimeType: type?.preferredMIMEType ?? "image/jpeg")
        }
        if loadFailed, problem == nil {
            problem = .unexpected
        }
    }

    private func importFile(_ result: Result<URL, Error>) async {
        uploadingCount += 1
        defer { uploadingCount -= 1 }
        guard case .success(let url) = result else {
            problem = .unexpected
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            problem = .unexpected
            return
        }
        let type = UTType(filenameExtension: url.pathExtension)
        await put(data, name: url.lastPathComponent, mimeType: type?.preferredMIMEType ?? "application/octet-stream")
    }

    private func put(_ data: Data, name: String, mimeType: String) async {
        do {
            let uploaded = try await flow.upload(data, name: name, mimeType: mimeType)
            knownUploads[uploaded.id] = uploaded
            attachments.append(uploaded)
            problem = nil
        } catch {
            problem = InstallationProblem.of(error)
        }
    }
}

/// A voice memo, recorded to a file the conversation's upload takes (`POST /uploads`, `voice`).
@MainActor
@Observable
final class VoiceMemo {
    private(set) var recording = false
    private var recorder: AVAudioRecorder?
    private var file: URL?
    private var generation = 0

    func start() async {
        guard !recording else { return }
        let token = generation
        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted, token == generation else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default)
            try session.setActive(true)
        } catch {
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("memo-" + UUID().uuidString + ".m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        guard let recorder = try? AVAudioRecorder(url: url, settings: settings), recorder.record() else {
            try? FileManager.default.removeItem(at: url)
            try? session.setActive(false)
            return
        }
        self.recorder = recorder
        file = url
        recording = true
    }

    func stop() -> (data: Data, name: String, mimeType: String)? {
        generation += 1
        recorder?.stop()
        recorder = nil
        recording = false
        try? AVAudioSession.sharedInstance().setActive(false)
        guard let file else { return nil }
        self.file = nil
        defer { try? FileManager.default.removeItem(at: file) }
        guard let data = try? Data(contentsOf: file) else { return nil }
        return (data, file.lastPathComponent, "audio/mp4")
    }

    func cancel() {
        generation += 1
        guard recording || recorder != nil || file != nil else { return }
        recorder?.stop()
        recorder = nil
        recording = false
        try? AVAudioSession.sharedInstance().setActive(false)
        if let file {
            self.file = nil
            try? FileManager.default.removeItem(at: file)
        }
    }
}

// MARK: - Messages

/// One message of the record, by its kind.
struct MessageView: View {
    let message: Message
    let flow: ConversationFlow

    var body: some View {
        switch message.kind {
        case .known(.person):
            WordsView(text: message.text ?? "")
                .frame(maxWidth: .infinity, alignment: .trailing)
                .foregroundStyle(.secondary)
        case .known(.agent), .known(.teammate):
            VStack(alignment: .leading, spacing: 4) {
                if let from = message.from {
                    Text(from)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                WordsView(text: message.text ?? "")
                ForEach(message.files ?? [], id: \.self) { file in
                    Label(file, systemImage: "paperclip")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .known(.notice):
            Label(message.label ?? String(localized: "A turn started"), systemImage: "bolt")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .known(.status):
            Text(message.text ?? "")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .known(.steps):
            DisclosureGroup("Steps") {
                ForEach(message.steps ?? [], id: \.self) { step in
                    Text(step)
                        .font(.callout)
                }
            }
        case .known(.card):
            if let card = message.card {
                CardView(card: card, flow: flow)
            }
        case .known(.question):
            QuestionView(question: message.question, flow: flow)
        case .other:
            VStack(alignment: .leading, spacing: 2) {
                Text(message.label ?? message.text ?? "")
                Text("Handle this where it lives: on the Mac, or in the browser.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// The agent's words with fenced code in them: prose with its inline marks, and each block
/// monospaced, scrolled sideways.
struct WordsView: View {
    private enum Part {
        case prose(String)
        case code(String)
    }

    let text: String
    private var parts: [Part] {
        var parts: [Part] = []
        var prose = ""
        var code: String?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("```") {
                if let open = code {
                    parts.append(.code(open))
                    code = nil
                } else {
                    if !prose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append(.prose(prose)) }
                    prose = ""
                    code = ""
                }
            } else if code != nil {
                code! += line + "\n"
            } else {
                prose += line + "\n"
            }
        }
        if let open = code { parts.append(.code(open)) }
        if !prose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append(.prose(prose)) }
        return parts
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                switch part {
                case .prose(let prose):
                    Text(Self.attributed(prose))
                        .textSelection(.enabled)
                case .code(let code):
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(code)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .padding(8)
                    .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    /// Inline marks only — bold, links, inline code — as the agent wrote them; what cannot be read
    /// is shown as it is.
    private static func attributed(_ prose: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: prose, options: options)) ?? AttributedString(prose)
    }
}

/// A card the agent drew (`CardMessages`): its words and its buttons, each sending its event.
struct CardView: View {
    let card: MessageCard
    let flow: ConversationFlow
    @State private var problem: InstallationProblem?
    private var messages: CardMessages { CardMessages(a2ui: card.a2ui) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = card.title {
                Text(title)
                    .font(.headline)
            }
            ForEach(Array(messages.texts.enumerated()), id: \.offset) { _, text in
                Text(text.text)
                    .font(text.heading ? .headline : .body)
            }
            ForEach(Array(messages.buttons.enumerated()), id: \.offset) { _, button in
                Button {
                    Task {
                        await flow.act(surfaceId: card.surfaceId, action: button.action, contextJson: button.contextJson)
                        problem = flow.lastProblem
                    }
                } label: {
                    Text(button.label)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(card.closed == true)
            }
            if let problem {
                problem.message
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(12)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }
}

/// A question the agent asked with answers to choose from: one press is one answer.
struct QuestionView: View {
    let question: MessageQuestion?
    let flow: ConversationFlow
    @State private var problem: InstallationProblem?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(question?.question ?? "")
            ForEach(question?.options ?? [], id: \.self) { option in
                Button {
                    Task {
                        let failure = await flow.send(option)
                        problem = failure
                    }
                } label: {
                    Text(option)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!flow.canWrite)
            }
            if let problem {
                problem.message
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(12)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }
}

/// The turn under way: the agent's words as they come, and the steps it says it is taking.
struct LiveView: View {
    let live: ConversationFlow.Live

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !live.steps.isEmpty {
                DisclosureGroup("Steps") {
                    ForEach(Array(live.steps.enumerated()), id: \.offset) { _, step in
                        HStack(spacing: 6) {
                            if step.ended {
                                Image(systemName: step.ok == false ? "xmark" : "checkmark")
                                    .foregroundStyle(step.ok == false ? .red : .secondary)
                            } else {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Text(step.phrase)
                                .font(.callout)
                        }
                    }
                }
            }
            if !live.text.isEmpty {
                WordsView(text: live.text)
            } else if live.running {
                Text("Thinking…")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What the person sent from here that the server has not taken yet, by how it stands.
struct PendingView: View {
    let pending: ConversationFlow.Pending
    let flow: ConversationFlow
    let restore: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !pending.text.isEmpty {
                Text(pending.text)
                    .foregroundStyle(.secondary)
            }
            switch pending.state {
            case .sending:
                ProgressView()
                    .controlSize(.small)
            case .queued:
                HStack {
                    Text("Goes when the connection is back.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Send now") { Task { await flow.flush() } }
                        .font(.caption)
                }
            case .failed(let problem):
                problem.message
                    .font(.caption)
                    .foregroundStyle(.red)
                Button("Put the words back") { restore() }
                    .font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}
