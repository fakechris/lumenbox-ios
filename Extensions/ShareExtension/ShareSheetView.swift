import LumenBoxAuth
import LumenBoxContract
import LumenBoxStorage
import SwiftUI

/// The share sheet itself (`INV-3048`): where the share goes, a word beside it, and what — of what
/// the other app handed over — will go and what will not, each said by itself.
struct ShareSheetView: View {
    @Bindable var model: ShareSheetModel
    let cancel: () -> Void
    let sent: () -> Void

    var body: some View {
        Form {
            switch model.phase {
            case .reading:
                Text("Reading…")
            case .noInstallation:
                Text("Sign in to LumenBox first, then share from here.")
            case .nothing:
                Section {
                    Text("Nothing to share")
                }
                // Why nothing would go is still said.
                said
            case .failed:
                Section {
                    Text("The share could not be saved. Try again.")
                    Button("Try again") {
                        Task { await model.load() }
                    }
                }
                // One installation's storage failing holds no other back.
                anotherInstallation
            case .ready:
                ready
            }
        }
        .navigationTitle("Share to LumenBox")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", role: .cancel) {
                    model.endImport(.cancelled)
                    model.discardStaged()
                    cancel()
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Send") {
                    if model.send() {
                        sent()
                    }
                }
                .disabled(!model.canSend)
            }
        }
        .task(id: model.chosen) { await model.load() }
    }

    private var ready: some View {
        Group {
            anotherInstallation
            Section {
                Picker("To", selection: $model.target) {
                    ForEach(model.agents, id: \.id) { agent in
                        Text(agent.name).tag(Optional(ShareTarget.agent(id: agent.id, name: agent.name)))
                    }
                    ForEach(model.conversations, id: \.id) { conversation in
                        Text(conversation.title).tag(Optional(ShareTarget.conversation(id: conversation.id, title: conversation.title)))
                    }
                }
                phrases
                TextField("Add a note", text: $model.note, axis: .vertical)
                    .lineLimit(1...4)
            } footer: {
                // Nothing is asked of a server from here: said before Send, as the sheet closes on it.
                Text("Send saves this on your phone. It goes out the next time you open LumenBox.")
            }
            if !model.items.isEmpty || !notices.isEmpty {
                Section("What is shared") {
                    handed
                    said
                }
            }
        }
    }

    /// Where to share to, where this phone holds more than one installation.
    @ViewBuilder
    private var anotherInstallation: some View {
        if model.installations.count > 1 {
            Section {
                Picker("Installation", selection: $model.chosen) {
                    ForEach(model.installations, id: \.id) { installation in
                        Text(installation.displayName).tag(Optional(installation.id))
                    }
                }
            }
        }
    }

    /// The person's words at a tap: the phrase is the words.
    private var phrases: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach([String(localized: "Summarise this"), String(localized: "Pull out the to-dos"), String(localized: "File it away")], id: \.self) { phrase in
                    Button(phrase) { model.note = phrase }
                        .buttonStyle(.bordered)
                }
            }
        }
    }

    private var handed: some View {
        ForEach(Array(model.items.enumerated()), id: \.offset) { _, item in
            switch item {
            case .text(let text):
                Label {
                    Text(text.split(separator: "\n", maxSplits: 2).joined(separator: " "))
                        .lineLimit(2)
                } icon: {
                    Image(systemName: "text.alignleft")
                }
            case .link(let url, let title):
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title ?? URL(string: url)?.host() ?? url)
                        Text(url)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } icon: {
                    Image(systemName: "link")
                }
            case .file(let file):
                Label {
                    HStack {
                        Text(file.name).lineLimit(1)
                        Spacer()
                        Text(ByteCountFormatter.string(fromByteCount: Int64(file.byteCount), countStyle: .file))
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: file.mimeType.hasPrefix("image/") ? "photo" : "doc")
                }
            }
        }
    }

    /// What will not go, and why: what could not be read, and what the plan leaves out or cuts.
    private var notices: [ShareNotice] {
        model.notices + model.plan.notices
    }

    /// One line for each; the same sentence may come twice, for two files of one name.
    private var said: some View {
        ForEach(Array(notices.enumerated()), id: \.offset) { _, notice in
            Label(ShareSheetWords.sentence(notice), systemImage: "exclamationmark.triangle")
                .font(.footnote)
        }
    }
}

/// A notice in the person's language.
enum ShareSheetWords {
    static func sentence(_ notice: ShareNotice) -> String {
        switch notice {
        case .tooLarge(let item), .tooLargeImage(let item):
            String(format: String(localized: "%@ is larger than what one file may hold."), item)
        case .tooMany(let item):
            String(format: String(localized: "%@ is past the 10 files one share may carry."), item)
        case .empty(let item):
            String(format: String(localized: "%@ is empty."), item)
        case .unreadable(let item):
            String(format: String(localized: "%@ could not be read."), item)
        case .lowMemory(let item):
            String(format: String(localized: "%@ was not read: this phone is short of memory."), item)
        case .cutWords:
            String(localized: "Your note was cut to what one message may hold.")
        case .cutText:
            String(localized: "The text was cut to what one message may hold.")
        case .cutTitle:
            String(localized: "The title was cut.")
        case .cutAddress:
            String(localized: "The address was cut.")
        case .cutApp:
            String(localized: "The name of the app was cut.")
        }
    }
}
