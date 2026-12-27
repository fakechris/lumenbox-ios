import LumenBoxAuth
import LumenBoxContract
import SwiftUI

struct MessageExportSheet: View {
    let flow: ConversationFlow
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<String> = []
    @State private var review: Review?
    @FocusState private var editingMask: Bool
    @State private var phrase = ""
    @State private var problem: LocalizedStringKey?
    @State private var busy = false
    @State private var sharing = false

    private struct Review {
        let export: MessageExport
        let image: UIImage
    }

    private var choices: [Message] { MessageExport.choices(from: flow.messages) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if let review {
                    preview(review)
                } else {
                    picker
                }
                actionBar
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(review == nil ? Text("Select messages") : Text("Review image"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                if review != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Reselect") { reset() }.disabled(busy)
                    }
                }
            }
            .sheet(isPresented: $sharing) {
                if let review { ImageActivity(image: review.image) }
            }
            .task(id: busy) {
                guard busy else { return }
                defer { busy = false }
                problem = nil
                do {
                    if let review {
                        try await flow.confirmExport(review.export)
                        try Task.checkCancellation()
                        sharing = true
                    } else {
                        let ids = choices.map(\.id).filter(selection.contains)
                        guard ids.count == selection.count else { throw MessageExport.Failure.changed }
                        let export = try await flow.previewExport(ids)
                        try Task.checkCancellation()
                        review = try render(export)
                    }
                } catch MessageExport.Failure.denied {
                    reset()
                    problem = "Sharing denied. Check your sign-in and export permissions."
                } catch MessageExport.Failure.changed {
                    reset()
                    problem = "Messages changed. Review the selection and preview again."
                } catch MessageExport.Failure.tooLarge {
                    reset()
                    problem = "Image too long. Select fewer or shorter messages."
                } catch {
                    reset()
                    problem = "Couldn’t verify messages. Check your connection or update the host, then preview again."
                }
            }
        }
    }

    private var actionBar: some View {
        VStack(spacing: 12) {
            Divider()
            if let problem {
                Text(problem).font(.callout).foregroundStyle(.red)
                    .multilineTextAlignment(.center).padding(.horizontal)
            }
            Button {
                busy = true
            } label: {
                Group {
                    if busy {
                        ProgressView()
                    } else if review == nil {
                        Label("Preview image", systemImage: "photo")
                    } else {
                        Label("Share image", systemImage: "square.and.arrow.up")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(selection.isEmpty || !phrase.isEmpty || busy)
            .padding(.horizontal)
            .padding(.bottom, 12)
        }
        .background(.bar)
    }

    private func reset() {
        review = nil
        phrase = ""
        problem = nil
        selection.formIntersection(choices.map(\.id))
    }

    private var picker: some View {
        List {
            Section {
                ForEach(choices) { message in
                    let selected = selection.contains(message.id)
                    Button {
                        problem = nil
                        if selected { selection.remove(message.id) } else { selection.insert(message.id) }
                    } label: {
                        HStack {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                            VStack(alignment: .leading) {
                                Text(message.kind == .known(.person) ? LocalizedStringKey("Person") : "Agent")
                                    .font(.caption.bold())
                                Text(verbatim: message.text ?? "").lineLimit(4).foregroundStyle(.primary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!selected && selection.count >= MessageExport.limit)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("export." + message.id)
                }
            } header: {
                Text(L10n.format("%lld of 50 selected", selection.count))
            } footer: {
                Text("Only loaded text messages can be shared. The host checks access and masks sensitive text before preview.")
            }
        }
        .disabled(busy)
        .overlay {
            if choices.isEmpty {
                ContentUnavailableView("No eligible messages", systemImage: "text.bubble",
                    description: Text("Load earlier messages or wait for a reply."))
            }
        }
    }

    private func preview(_ review: Review) -> some View {
        VStack {
            Text("Check the entire image. Hide any other private text before sharing.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                SecureField("Text to hide", text: $phrase)
                    .focused($editingMask)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("Hide") {
                    var masked = review.export
                    masked.mask(phrase)
                    editingMask = false
                    guard masked.items.map(\.text) != review.export.items.map(\.text) else {
                        problem = "No matching text in the image."
                        return
                    }
                    do {
                        self.review = try render(masked)
                        phrase = ""
                        problem = nil
                    } catch {
                        reset()
                        problem = "Image too long. Select fewer or shorter messages."
                    }
                }
                .disabled(phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .disabled(busy)
            ScrollView {
                Image(uiImage: review.image).resizable().scaledToFit()
                    .overlay(Rectangle().strokeBorder(.gray.opacity(0.45)))
                    .shadow(color: .black.opacity(0.09), radius: 4, y: 2)
                    .padding(.vertical, 6)
                    .accessibilityLabel(Text(verbatim: review.export.items.map(\.text).joined(separator: "\n")))
                    .accessibilityIdentifier("export.preview")
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .scrollDismissesKeyboard(.immediately)
            .accessibilityIdentifier("export.scroll")
        }
        .padding(.horizontal)
    }

    private func render(_ export: MessageExport) throws -> Review {
        guard export.items.reduce(0, { $0 + $1.text.utf8.count }) <= MessageExport.maxBytes else {
            throw MessageExport.Failure.tooLarge
        }
        let lines = NSMutableAttributedString()
        for item in export.items {
            let author = item.kind == .person ? String(localized: "Person") : String(localized: "Agent")
            lines.append(NSAttributedString(string: author + "\n", attributes: [
                .font: UIFont.boldSystemFont(ofSize: 14), .foregroundColor: UIColor.systemIndigo
            ]))
            lines.append(NSAttributedString(string: item.text + "\n\n", attributes: [
                .font: UIFont.systemFont(ofSize: 17), .foregroundColor: UIColor.black
            ]))
        }
        let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let bounds = lines.boundingRect(with: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude),
                                        options: options, context: nil)
        let size = CGSize(width: 360, height: ceil(bounds.height) + 40)
        guard size.height <= 6000 else { throw MessageExport.Failure.tooLarge }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            lines.draw(with: CGRect(x: 20, y: 20, width: 320, height: size.height - 40),
                       options: options, context: nil)
        }
        return Review(export: export, image: image)
    }
}

private struct ImageActivity: UIViewControllerRepresentable {
    let image: UIImage

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [image], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
