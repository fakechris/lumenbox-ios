import Foundation
import LumenBoxStorage
import UniformTypeIdentifiers
#if os(iOS)
import os
#endif

/// Reads what the other app handed over, one item at a time, each file straight from the system's
/// copy into the share's directory: nothing is decoded whole, and no file is read once the sheet
/// is short of memory (`INV-3048`). The share sheet calls this in its own process; nothing here
/// reaches a server.
public struct ShareReader: Sendable {
    public enum Outcome: Sendable, Equatable {
        case read(SharedItem)
        case refused(ShareNotice)
    }

    /// What the process may still take, in bytes.
    public static var availableMemory: @Sendable () -> Int {
        #if os(iOS)
        return { Int(os_proc_available_memory()) }
        #else
        return { Int.max }
        #endif
    }

    public let queue: ShareQueue
    private let available: @Sendable () -> Int
    private let reserve: Int

    /// - Parameters:
    ///   - available: how much memory the process may still take, in bytes.
    ///   - reserve: what is left to the sheet itself: no file is read below it.
    public init(
        queue: ShareQueue,
        available: @escaping @Sendable () -> Int = ShareReader.availableMemory,
        reserve: Int = 32 * 1024 * 1024
    ) {
        self.queue = queue
        self.available = available
        self.reserve = reserve
    }

    /// Reads everything handed over, in the order it came, one item at a time; a file as it is
    /// read goes into the share's directory. What could not be read is refused by itself, and the
    /// rest still goes. An address is a page, with the title the other app named it by; words are
    /// words; anything the system holds a file of is a file.
    public func read(_ providers: [NSItemProvider], shareId: String) async -> [Outcome] {
        var outcomes: [Outcome] = []
        for (slot, provider) in providers.enumerated() {
            outcomes.append(await read(provider, shareId: shareId, slot: slot))
        }
        return outcomes
    }

    /// Reads everything handed over and puts the share in the queue: what was kept by the plan
    /// (`ShareIntake`), what was left out said one item at a time. Nothing is staged but what goes.
    ///
    /// Nil, and nothing left staged, when nothing would go.
    public func take(
        _ providers: [NSItemProvider],
        shareId: String,
        sourceApp: String?,
        note: String,
        target: ShareTarget,
        clientMessageId: String,
        fileMessageId: String,
        sessionID: UUID?,
        at: Date = Date(),
        limits: ShareLimits = ShareLimits()
    ) async throws -> ShareRecord? {
        var items: [SharedItem] = []
        var notices: [ShareNotice] = []
        for outcome in await read(providers, shareId: shareId) {
            switch outcome {
            case .read(let item): items.append(item)
            case .refused(let notice): notices.append(notice)
            }
        }
        let plan = ShareIntake.plan(items, sourceApp: sourceApp, note: note, for: target, limits: limits)
        let kept = Set(plan.files.map(\.slot))
        for item in items {
            guard case .file(let file) = item, !kept.contains(file.slot) else { continue }
            try queue.unstage(shareId, slot: file.slot)
        }
        guard !plan.isEmpty else {
            try queue.discard(shareId)
            return nil
        }
        let record = ShareRecord(
            id: shareId, target: target, words: plan.words, material: plan.material, files: plan.files,
            notices: notices + plan.notices, clientMessageId: clientMessageId, fileMessageId: fileMessageId,
            sessionID: sessionID, at: at
        )
        try queue.commit(record)
        return record
    }

    // MARK: - Inside

    private func read(_ provider: NSItemProvider, shareId: String, slot: Int) async -> Outcome {
        // A file the system holds is a file, whatever else it may be read as: a text file goes
        // whole, not as words cut to what a message holds.
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            return await file(provider, type: Self.fileType(of: provider) ?? .fileURL, shareId: shareId, slot: slot)
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier), let url = await address(provider) {
            if !url.isFileURL {
                let scheme = url.scheme?.lowercased()
                if scheme == "http" || scheme == "https" {
                    return .read(.link(url: url.absoluteString, title: provider.suggestedName))
                }
                return .refused(.unreadable(item: provider.suggestedName ?? url.absoluteString))
            }
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier), let text = await words(provider) {
            return .read(.text(text))
        }
        guard let type = Self.fileType(of: provider) else {
            return .refused(.unreadable(item: ShareIntake.fileName(provider.suggestedName ?? "")))
        }
        return await file(provider, type: type, shareId: shareId, slot: slot)
    }

    private func file(_ provider: NSItemProvider, type: UTType, shareId: String, slot: Int) async -> Outcome {
        // What the other app called it, with the type's ending where the name has none; else a
        // word of this app's own with it.
        let ending = type.preferredFilenameExtension.map { "." + $0 } ?? ""
        var name = ShareIntake.fileName(provider.suggestedName ?? "")
        if name == "attachment" {
            name = (type.conforms(to: .image) ? "image" : "attachment") + ending
        } else if (name as NSString).pathExtension.isEmpty, !ending.isEmpty {
            name += ending
        }
        guard available() > reserve else { return .refused(.lowMemory(item: name)) }
        do {
            let count = try await withFile(provider, type) { url in try queue.stage(shareId, slot: slot, from: url) }
            return .read(.file(ShareFile(
                name: name, mimeType: type.preferredMIMEType ?? "application/octet-stream", byteCount: count, slot: slot
            )))
        } catch {
            return .refused(.unreadable(item: name))
        }
    }

    /// The system's copy of the file, read into the share's directory while the system holds it out.
    private func withFile(
        _ provider: NSItemProvider, _ type: UTType, _ body: @escaping @Sendable (URL) throws -> Int
    ) async throws -> Int {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, any Error>) in
            provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                guard let url else {
                    continuation.resume(throwing: error ?? CocoaError(.fileNoSuchFile))
                    return
                }
                do {
                    continuation.resume(returning: try body(url))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func address(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                let url: URL?
                switch item {
                case let value as URL: url = value
                case let value as NSURL: url = value as URL
                case let value as String: url = URL(string: value)
                case let value as Data: url = String(data: value, encoding: .utf8).flatMap { URL(string: $0) }
                default: url = nil
                }
                continuation.resume(returning: url)
            }
        }
    }

    private func words(_ provider: NSItemProvider) async -> String? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                let text: String?
                switch item {
                case let value as String: text = value
                case let value as NSAttributedString: text = value.string
                case let value as Data: text = String(data: value, encoding: .utf8)
                default: text = nil
                }
                continuation.resume(returning: text)
            }
        }
    }

    /// The type to ask the system a file by: an image, else the first that is data and no address,
    /// else anything that is content.
    private static func fileType(of provider: NSItemProvider) -> UTType? {
        let types = provider.registeredTypeIdentifiers.compactMap(UTType.init)
        return types.first { $0.conforms(to: .image) }
            ?? types.first { $0.conforms(to: .data) && !$0.conforms(to: .url) }
            ?? types.first { $0.conforms(to: .content) }
    }
}
