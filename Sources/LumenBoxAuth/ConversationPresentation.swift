import Foundation
import LumenBoxContract
import Observation

// MARK: - Process Coalescing & Progressive Disclosure (INV-2281)

/// One step or reasoning line inside a collapsed process capsule (`INV-2281`).
public struct ProcessEntry: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case thinking
        case toolStep
        case notice
        case status
    }

    public let id: String
    public let kind: Kind
    public let text: String
    public let finished: Bool
    public let ok: Bool?

    public init(id: String, kind: Kind, text: String, finished: Bool = true, ok: Bool? = nil) {
        self.id = id
        self.kind = kind
        self.text = text
        self.finished = finished
        self.ok = ok
    }
}

/// Consecutive reasoning (`thinking` / `aside`), tool steps merged into
/// one low-contrast single-line capsule that defaults to collapsed and expands smoothly on tap.
public struct ProcessGroup: Identifiable, Equatable, Sendable {
    public let id: String
    public let entries: [ProcessEntry]
    public let sourceMessageIDs: [String]

    public init(id: String, entries: [ProcessEntry], sourceMessageIDs: [String] = []) {
        self.id = id
        self.entries = entries
        self.sourceMessageIDs = sourceMessageIDs
    }

    public var stepCount: Int {
        entries.filter { $0.kind == .toolStep }.count
    }

    public var thinkingCount: Int {
        entries.filter { $0.kind == .thinking }.count
    }

    public var isActive: Bool {
        entries.contains { !$0.finished }
    }

    /// Concise single-line summary shown in the collapsed capsule header.
    public var latestSummary: String {
        guard let last = entries.last(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            return ""
        }
        return last.text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The same group with nothing under way, for when the host is out of reach and nothing
    /// moves: what was being done is shown as it stood, without the breath.
    public func asItStood() -> ProcessGroup {
        ProcessGroup(
            id: id,
            entries: entries.map { entry in
                entry.finished ? entry : ProcessEntry(id: entry.id, kind: entry.kind, text: entry.text, finished: true, ok: nil)
            },
            sourceMessageIDs: sourceMessageIDs
        )
    }
}

/// One visual row of the conversation timeline after process coalescing (`INV-2281`).
public enum ConversationTimelineItem: Identifiable, Equatable, Sendable {
    case message(Message)
    case processGroup(ProcessGroup)

    public var id: String {
        switch self {
        case .message(let message):
            "msg:\(message.id)"
        case .processGroup(let group):
            "proc:\(group.id)"
        }
    }
}

/// Only recorded starts can own multiple capsules. A partial page or an unrecognised
/// trigger stays segment-only; live events have no shared turn key with the record.
public struct ProcessTurns {
    public private(set) var owner: [String: String] = [:]
    public private(set) var groups: [String: [String]] = [:]
    public private(set) var earlierDeliveries: [String: [MessageAttachment]] = [:]

    public init(_ items: [ConversationTimelineItem], record: [Message]? = nil) {
        var start: Message?
        for item in items {
            switch item {
            case .message(let message):
                if message.conversationId != start?.conversationId || message.id.hasPrefix(ConversationFlow.standInPrefix) {
                    start = nil
                }
                switch message.kind {
                case .known(.person), .known(.notice):
                    start = message
                case .known(.teammate), .other: start = nil
                default: break
                }
            case .processGroup(let group):
                if group.id.hasPrefix(ConversationFlow.standInPrefix) { start = nil }
                guard let start else { continue }
                owner[group.id] = start.id
                groups[start.id, default: []].append(group.id)
            }
        }
        // Hidden notices still delimit legacy deliveries, even when progress stays in the same capsule.
        let messages = record ?? items.compactMap { item -> Message? in
            if case .message(let message) = item { return message }
            return nil
        }
        var deliveries: [String: MessageAttachment] = [:]
        var conversation: String?
        for message in messages {
            if message.conversationId != conversation || message.id.hasPrefix(ConversationFlow.standInPrefix) {
                conversation = nil
                deliveries.removeAll()
            }
            switch message.kind {
            case .known(.person), .known(.notice):
                conversation = message.conversationId
                deliveries.removeAll()
            case .known(.teammate), .other:
                conversation = nil
                deliveries.removeAll()
            case .known(.agent) where conversation != nil:
                if message.text?.contains("/outbox/") == true, !deliveries.isEmpty {
                    earlierDeliveries[message.id] = Array(deliveries.values)
                }
                for file in message.attachments ?? [] {
                    if let id = file.deliverableId { deliveries[id] = file }
                }
            default: break
            }
        }
    }

    public func visible(_ items: [ConversationTimelineItem], collapsed: Set<String>) -> [ConversationTimelineItem] {
        items.filter { item in
            guard case .processGroup(let group) = item, let turn = owner[group.id] else { return true }
            return !collapsed.contains(turn)
        }
    }
}

/// Pure, deterministic transformer that turns raw `Message` history + echoes and live streaming
/// state into noise-reduced timeline items (`INV-2281`).
public enum ConversationTimeline {
    public struct Question: Identifiable, Equatable, Sendable {
        public let id: String
        public let number: Int
        public let at: String?
        public let text: String
    }

    public static func questions(in items: [ConversationTimelineItem]) -> [Question] {
        var result: [Question] = []
        for item in items {
            guard case .message(let message) = item, message.kind == .known(.person) else { continue }
            result.append(Question(id: item.id, number: result.count + 1, at: message.at, text: message.text ?? ""))
        }
        return result
    }

    public static func unrepresentedFiles(_ files: [String], attachments: [MessageAttachment]) -> [String] {
        var counts: [String: Int] = [:]
        for attachment in attachments { counts[attachment.name, default: 0] += 1 }
        return files.filter { name in
            guard counts[name, default: 0] > 0 else { return true }
            counts[name, default: 0] -= 1
            return false
        }
    }

    public struct ThinkingSplit: Equatable, Sendable {
        public let thoughts: [String]
        public let visibleText: String
        public let hasUnclosedThinking: Bool

        public init(thoughts: [String], visibleText: String, hasUnclosedThinking: Bool) {
            self.thoughts = thoughts
            self.visibleText = visibleText
            self.hasUnclosedThinking = hasUnclosedThinking
        }
    }

    /// Extracts `<think>…</think>` segments from agent text (including an unclosed `<think>` tail
    /// while tokens are still streaming) so reasoning stays inside the collapsed process capsule.
    ///
    /// A closed block counts as a thought when it says something. The open tail, when there is
    /// one, is always the last thought — blank or not — so that `hasUnclosedThinking` means
    /// exactly "the last thought is still streaming".
    public static func splitThinking(from text: String) -> ThinkingSplit {
        let openTag = "<think>"
        let closeTag = "</think>"
        guard text.range(of: openTag, options: .caseInsensitive) != nil else {
            return ThinkingSplit(thoughts: [], visibleText: text, hasUnclosedThinking: false)
        }

        var thoughts: [String] = []
        var visible = ""
        var cursor = text.startIndex
        var unclosed = false

        while cursor < text.endIndex {
            guard let openRange = text.range(of: openTag, options: .caseInsensitive, range: cursor..<text.endIndex) else {
                visible.append(contentsOf: text[cursor...])
                break
            }
            visible.append(contentsOf: text[cursor..<openRange.lowerBound])
            let bodyStart = openRange.upperBound
            if let closeRange = text.range(of: closeTag, options: .caseInsensitive, range: bodyStart..<text.endIndex) {
                let thought = text[bodyStart..<closeRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                if !thought.isEmpty { thoughts.append(thought) }
                cursor = closeRange.upperBound
            } else {
                thoughts.append(text[bodyStart...].trimmingCharacters(in: .whitespacesAndNewlines))
                unclosed = true
                break
            }
        }

        let cleanedVisible = visible.trimmingCharacters(in: .whitespacesAndNewlines)
        return ThinkingSplit(thoughts: thoughts, visibleText: cleanedVisible, hasUnclosedThinking: unclosed)
    }

    /// The steps recorded on a message, as entries of a capsule.
    private static func stepEntries(of message: Message) -> [ProcessEntry] {
        (message.steps ?? []).enumerated().compactMap { index, line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return ProcessEntry(id: "\(message.id):step:\(index)", kind: .toolStep, text: trimmed, finished: true, ok: true)
        }
    }

    /// Coalesces consecutive reasoning/tool messages into single collapsed process
    /// capsules while keeping conversation answers, cards, questions, and user messages distinct.
    public static func build(from messages: [Message], echoes: [Message] = []) -> [ConversationTimelineItem] {
        var items: [ConversationTimelineItem] = []
        var bufferEntries: [ProcessEntry] = []
        var bufferMessageIDs: [String] = []
        var bufferID: String?

        func flushBuffer() {
            guard !bufferEntries.isEmpty, let id = bufferID else {
                bufferEntries = []
                bufferMessageIDs = []
                bufferID = nil
                return
            }
            items.append(.processGroup(ProcessGroup(id: id, entries: bufferEntries, sourceMessageIDs: bufferMessageIDs)))
            bufferEntries = []
            bufferMessageIDs = []
            bufferID = nil
        }

        func appendToBuffer(messageID: String, entries: [ProcessEntry]) {
            guard !entries.isEmpty else { return }
            if bufferID == nil { bufferID = messageID }
            if bufferMessageIDs.last != messageID {
                bufferMessageIDs.append(messageID)
            }
            bufferEntries.append(contentsOf: entries)
        }

        let all = messages + echoes
        for message in all {
            // Stand-ins have no recorded turn ID. Isolate even a steps-only stand-in.
            let standIn = message.id.hasPrefix(ConversationFlow.standInPrefix)
            if standIn { flushBuffer() }
            defer { if standIn { flushBuffer() } }
            switch message.kind {
            case .known(.steps):
                appendToBuffer(messageID: message.id, entries: stepEntries(of: message))

            case .known(.notice):
                let label = (message.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let words = (message.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let internalLabels = ["", "System context", "System", "系统", "continued from a handoff the host wrote"]
                if internalLabels.contains(label), !label.isEmpty || internalLabels.contains(words) {
                    var entries = stepEntries(of: message)
                    if !internalLabels.contains(words) {
                        entries.append(ProcessEntry(id: "\(message.id):notice", kind: .toolStep, text: words, finished: true))
                    }
                    appendToBuffer(messageID: message.id, entries: entries)
                    continue
                }
                flushBuffer()
                items.append(.message(message))
            case .known(.status):
                // Notices delimit turns (even without a label); status may be a failure reason.
                flushBuffer()
                items.append(.message(message))

            case .known(.agent):
                let rawText = message.text ?? ""
                let hasFiles = message.attachments?.isEmpty == false || message.files?.isEmpty == false
                let split = splitThinking(from: rawText)

                // The recorded steps and the reasoning go into the capsule above the answer.
                // Reasoning in the record is over, whatever its tags say: nothing here is under way.
                var extracted = stepEntries(of: message)
                for (index, thought) in split.thoughts.enumerated() where !thought.isEmpty {
                    extracted.append(ProcessEntry(id: "\(message.id):think:\(index)", kind: .thinking, text: thought, finished: true))
                }

                // An `aside` without files is commentary beside tool steps: the capsule holds it,
                // with any steps recorded on it, and there is no answer row.
                if !message.isAgentAnswer {
                    let commentary = split.visibleText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !commentary.isEmpty {
                        extracted.append(ProcessEntry(id: "\(message.id):aside", kind: .thinking, text: commentary, finished: true))
                    }
                    appendToBuffer(messageID: message.id, entries: extracted)
                    continue
                }

                appendToBuffer(messageID: message.id, entries: extracted)

                if split.visibleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !hasFiles {
                    // Only reasoning or steps: coalesced in the process capsule. Nothing at all —
                    // no words, files or steps: no row (`INV-2666`).
                    continue
                }
                flushBuffer()
                // The message as it was, when nothing was taken out of it; else its visible words.
                // A tag that held nothing was still taken out: it is not put back.
                if split.visibleText == rawText, message.steps?.isEmpty ?? true {
                    items.append(.message(message))
                } else {
                    items.append(.message(Message(
                        id: message.id,
                        conversationId: message.conversationId,
                        kind: message.kind,
                        at: message.at,
                        text: split.visibleText,
                        from: message.from,
                        aside: message.aside,
                        label: message.label,
                        files: message.files,
                        sentIds: message.sentIds,
                        card: message.card,
                        question: message.question,
                        steps: nil,
                        attachments: message.attachments,
                        fileReferences: message.fileReferences,
                        sidePoint: message.sidePoint,
                        sidechats: message.sidechats
                    )))
                }

            default:
                flushBuffer()
                items.append(.message(message))
            }
        }

        flushBuffer()
        return items
    }

    /// Builds a single collapsed/expandable live process capsule for an in-flight turn.
    public static func liveProcessGroup(
        from live: ConversationFlow.Live,
        isWorking: Bool
    ) -> (group: ProcessGroup?, visibleText: String) {
        let split = splitThinking(from: live.text)
        var entries: [ProcessEntry] = []

        for (index, step) in live.steps.enumerated() {
            entries.append(ProcessEntry(
                id: "live:step:\(index)",
                kind: .toolStep,
                text: step.phrase,
                finished: step.ended,
                ok: step.ok
            ))
        }
        for (index, thought) in split.thoughts.enumerated() {
            // The open tail, when there is one, is the last thought (`splitThinking`).
            let isOpen = index == split.thoughts.count - 1 && split.hasUnclosedThinking
            entries.append(ProcessEntry(
                id: "live:think:\(index)",
                kind: .thinking,
                text: thought,
                finished: !isOpen
            ))
        }
        if entries.isEmpty, isWorking, split.visibleText.isEmpty {
            entries.append(ProcessEntry(
                id: "live:thinking",
                kind: .thinking,
                text: "",
                finished: false
            ))
        }
        guard !entries.isEmpty else {
            return (nil, split.visibleText)
        }
        return (ProcessGroup(id: "live", entries: entries), split.visibleText)
    }
}

extension Message {
    var isAgentAnswer: Bool {
        kind == .known(.agent) && (aside != true || attachments?.isEmpty == false ||
                                  files?.isEmpty == false || fileReferences?.isEmpty == false)
    }
}

// MARK: - Anti-Scroll-Hijack Anchor State Machine (INV-2281)

/// Tracks whether the user is reading at the bottom of the conversation or scrolled up through
/// earlier messages (`INV-2281`). Incoming updates never hijack scroll while scrolled up; instead
/// only newly appended messages increment the floating "Jump to bottom" count.
@MainActor
@Observable
public final class ConversationScrollAnchor {
    public private(set) var isPinnedToBottom: Bool = true
    public private(set) var unreadUpdateCount: Int = 0

    private var previewing = false
    public private(set) var readingQuestionID: String?

    public func beginPreview() {
        previewing = true
    }

    public func endPreview(target: String?) {
        previewing = false
        if let target { readingQuestionID = target }
        if target != nil || unreadUpdateCount > 0 {
            isPinnedToBottom = false
        }
    }

    public var showsJumpToBottom: Bool { !isPinnedToBottom }
    public var shouldFollow: Bool { isPinnedToBottom && !previewing }

    public init() {}

    /// The user scrolled away from the bottom to read earlier messages.
    public func userScrolledAwayFromBottom() {
        guard !previewing else { return }
        isPinnedToBottom = false
    }

    /// The user returned to the bottom of the stream.
    public func userReachedBottom() {
        guard !previewing, readingQuestionID == nil else { return }
        isPinnedToBottom = true
        unreadUpdateCount = 0
    }

    /// Stable message identities exclude tool rows and survive the live-to-saved handoff.
    /// Ignore older pages inserted above the last known message.
    public func recordAppendedMessages(from old: [String], to new: [String]) {
        guard !shouldFollow, !new.isEmpty else { return }
        if let last = old.last {
            guard let index = new.lastIndex(of: last) else { return }
            unreadUpdateCount += new.count - index - 1
        } else {
            unreadUpdateCount += new.count
        }
    }

    /// Records new messages. Returns `true` only when the view is already
    /// anchored at the bottom and may smoothly follow; returns `false` when the user is reading
    /// history so scroll position is never hijacked.
    @discardableResult
    public func recordIncomingUpdate(count: Int = 1) -> Bool {
        if shouldFollow {
            return true
        }
        unreadUpdateCount += max(1, count)
        return false
    }

    /// The user tapped the floating jump-to-bottom capsule.
    @discardableResult
    public func jumpToBottom() -> Bool {
        readingQuestionID = nil
        isPinnedToBottom = true
        unreadUpdateCount = 0
        return true
    }

    /// The user sent a message of their own, re-pinning to the bottom.
    @discardableResult
    public func userSentMessage() -> Bool {
        guard readingQuestionID == nil, !previewing else { return false }
        isPinnedToBottom = true
        unreadUpdateCount = 0
        return true
    }

    public func reset() {
        previewing = false
        readingQuestionID = nil
        isPinnedToBottom = true
        unreadUpdateCount = 0
    }
}

// MARK: - Honest Working & Reachability Indicator (INV-2281)

/// Strictly couples the agent's breathing/working indicator to `isHostReachable && isTurnRunning`
/// (`INV-2281`):
/// - When the host drops offline or sleeps, any working or settling animation stops immediately
///   (zero fake loading) and an honest offline/sleeping state is surfaced.
/// - When a turn finishes while the host remains reachable, the indicator holds for `holdDuration`
///   (default 2.5 seconds) for a smooth visual transition to idle.
@MainActor
@Observable
public final class HonestWorkingStateMachine {
    public enum Phase: Equatable, Sendable {
        case idle
        case working
        /// Turn ended while reachable: smooth 2.5s wind-down before settling to `.idle`.
        case settling
        case offline
        case sleeping
    }

    public static let defaultHoldDuration: TimeInterval = 2.5

    public private(set) var phase: Phase = .idle
    /// How many holds have run out, settled or cut short: what a test can wait for.
    public private(set) var finishedHolds = 0
    public var isWorkingIndicatorVisible: Bool { phase == .working || phase == .settling }
    public var isOfflineBannerVisible: Bool { phase == .offline || phase == .sleeping }

    private let holdDuration: TimeInterval
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private var holdTask: Task<Void, Never>?
    private var generation = 0
    private var lastReachable = false
    private var lastRunning = false

    public init(
        holdDuration: TimeInterval = HonestWorkingStateMachine.defaultHoldDuration,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { duration in
            try await Task.sleep(for: .seconds(duration))
        }
    ) {
        self.holdDuration = max(0, holdDuration)
        self.sleep = sleep
    }

    /// Recomputes the honest indicator phase from live reachability and turn-running inputs.
    public func update(isHostReachable: Bool, isHostSleeping: Bool = false, isTurnRunning: Bool) {
        lastReachable = isHostReachable
        lastRunning = isTurnRunning

        if !isHostReachable {
            cancelHold()
            phase = isHostSleeping ? .sleeping : .offline
            return
        }

        if isTurnRunning {
            cancelHold()
            phase = .working
            return
        }

        // Reachable and not currently running:
        if phase == .working {
            startHold()
        } else if phase == .settling {
            // Keep existing 2.5s wind-down running until it finishes.
        } else {
            cancelHold()
            phase = .idle
        }
    }

    /// Cancels any pending hold timer (e.g., when leaving the conversation screen).
    public func stop() {
        cancelHold()
        phase = .idle
    }

    private func startHold() {
        cancelHold()
        guard holdDuration > 0 else {
            phase = .idle
            return
        }
        phase = .settling
        generation &+= 1
        let current = generation
        let duration = holdDuration
        let sleep = self.sleep
        holdTask = Task { [weak self] in
            // A wait that failed ended the hold as well; only one cancelled is left alone, and a
            // hold that was replaced or cut short has nothing more to say (`generation`).
            try? await sleep(duration)
            guard let self else { return }
            self.finishedHolds += 1
            guard !Task.isCancelled, self.generation == current else { return }
            self.holdTask = nil
            if self.lastReachable, !self.lastRunning, self.phase == .settling {
                self.phase = .idle
            }
        }
    }

    private func cancelHold() {
        generation &+= 1
        holdTask?.cancel()
        holdTask = nil
    }
}

// MARK: - Rich Markdown Blocks (Code with Language + GFM Tables) (INV-2281)

/// Splits agent Markdown into prose, fenced code blocks (preserving language tag), and GFM pipe
/// tables for native rendering in SwiftUI (`INV-2281`).
public enum MarkdownBlockParser {
    /// CommonMark treats punctuation followed immediately by a letter as a non-closing
    /// delimiter. Give Chinese prose a temporary word boundary, not a visible space.
    public static func inline(_ prose: String) -> AttributedString {
        var source = prose
        var marker: String?
        if prose.contains("**") {
            let closing = /(?:^|[^\\*])\*\*[^*\n]*[：。！？；，、）】》”]\*\*(?=[\p{L}\p{N}])/
            for match in prose.matches(of: closing).reversed() {
                let end = prose.index(match.range.upperBound, offsetBy: -2)
                guard !Stream.insideCode(prose[..<end]) else { continue }
                let boundary = marker ?? UUID().uuidString
                marker = boundary
                source.insert(contentsOf: boundary, at: end)
            }
        }
        if source.contains("/home/box/work/") {
            let path = /\]\((\/home\/box\/work\/[^\n()<>]+ [^\n()<>]*\.md)\)/
            let original = source
            for match in original.matches(of: path).reversed() {
                guard !Stream.insideCode(original[..<match.range.lowerBound]) else { continue }
                source.replaceSubrange(match.1.startIndex..<match.1.endIndex, with: "<" + match.1 + ">")
            }
        }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard var result = try? AttributedString(markdown: source, options: options) else { return AttributedString(prose) }
        if let marker {
            while let range = result.range(of: marker) { result.removeSubrange(range) }
        }
        return result
    }

    /// Only the host can bind a Markdown destination to a deliverable. Older hosts
    /// supply sent copies for outbox links instead.
    public static func attachment(for url: URL, in attachments: [MessageAttachment],
                                  references: [MessageFileReference]? = nil,
                                  earlierDeliveries: [MessageAttachment] = []) -> MessageAttachment? {
        guard url.scheme == nil, url.host == nil, url.query == nil, url.fragment == nil else { return nil }
        let path = url.path(percentEncoded: false)
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/home/box/work/"),
              parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        if let references {
            let matches = references.filter { $0.href == url.absoluteString }
            guard matches.count == 1, let match = matches.first, !match.deliverableId.isEmpty else { return nil }
            return match.attachment
        }
        guard path.hasPrefix("/home/box/work/chats/"), parts.count >= 8,
              parts[parts.count - 2] == "outbox", let name = parts.last else { return nil }
        let local = attachments.filter { $0.name == name }
        let matches = local.isEmpty ? earlierDeliveries.filter { $0.name == name && $0.deliverableId != nil } : local
        guard matches.count == 1, let file = matches.first,
              file.unavailable != true || file.deliverableId != nil else { return nil }
        return file
    }

    public enum Block: Equatable, Sendable {
        case prose(String)
        case code(language: String?, code: String)
        case table(headers: [String], rows: [[String]])
    }

    public enum Prose: Equatable, Sendable {
        case heading(level: Int, text: String)
        case paragraph(String)
        case bullet(String)
        case divider
        case equation(String, source: String)
    }

    /// Only for prose, after fences and tables are isolated. Keep ordinary line breaks
    /// together so inline marks and links can span multiple lines.
    public static func paragraphs(_ prose: String) -> [Prose] {
        var result: [Prose] = []
        var start = prose.startIndex
        for formula in MarkdownMath.formulas(in: prose) where formula.display {
            result += textParagraphs(String(prose[start..<formula.range.lowerBound]))
            result.append(.equation(formula.latex, source: String(prose[formula.range])))
            start = formula.range.upperBound
        }
        result += textParagraphs(String(prose[start...]))
        return result
    }

    private static func textParagraphs(_ prose: String) -> [Prose] {
        var result: [Prose] = []
        var lines: [Substring] = []
        var bullet = false
        func flush() {
            guard !lines.isEmpty else { return }
            let text = lines.joined(separator: "\n")
            result.append(bullet ? .bullet(text) : .paragraph(text))
            lines.removeAll(keepingCapacity: true)
            bullet = false
        }

        for line in prose.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.allSatisfy(\.isWhitespace) {
                flush()
                continue
            }
            let marks = line.lazy.filter { !$0.isWhitespace }
            if let marker = marks.first, "-*_".contains(marker),
               marks.prefix(3).count == 3, marks.allSatisfy({ $0 == marker }) {
                flush()
                result.append(.divider)
                continue
            }
            let level = line.prefix { $0 == "#" }.count
            if (1...6).contains(level), line.dropFirst(level).first?.isWhitespace == true {
                flush()
                let title = line.dropFirst(level).drop(while: \.isWhitespace)
                result.append(.heading(level: level, text: String(title)))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
                flush()
                bullet = true
                lines.append(line.dropFirst(2))
            } else {
                lines.append(line)
            }
        }
        flush()
        return result
    }

    /// A code fence: a run of backticks or tildes, three or more, with the block's language
    /// after it. It closes on the same marker, as long, with nothing but whitespace after it
    /// (GFM), so a block that holds a shorter fence keeps it.
    private struct Fence: Equatable {
        let marker: Character
        let length: Int
        let language: String?

        /// The fence a line opens, if it opens one.
        static func opening(_ line: String) -> Fence? {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let marker = trimmed.first, marker == "`" || marker == "~" else { return nil }
            let run = trimmed.prefix { $0 == marker }
            guard run.count >= 3 else { return nil }
            let info = trimmed.dropFirst(run.count).trimmingCharacters(in: .whitespaces)
            // What follows a backtick fence has no backtick in it.
            guard marker != "`" || !info.contains("`") else { return nil }
            return Fence(marker: marker, length: run.count, language: info.isEmpty ? nil : info)
        }

        func isClosed(by line: String) -> Bool {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.first == marker else { return false }
            let run = trimmed.prefix { $0 == marker }
            return run.count >= length && trimmed.dropFirst(run.count).allSatisfy { $0 == " " || $0 == "\t" }
        }
    }

    /// A per-answer cache. Only a blank line outside a fence can seal a paragraph:
    /// the next line could still turn a header into a table. Keep display math together.
    public final class Stream {
        private var source = ""
        private var sealedBytes = 0
        private var sealed: [Block] = []
        private var cells = 4096
        private var rendered: [Block] = []
        private var wasLive = false

        public init() {}

        public func blocks(for text: String, live: Bool) -> [Block] {
            if source == text, live == wasLive { return rendered }
            if !text.utf8.starts(with: source.utf8) {
                sealedBytes = 0
                sealed = []
                cells = 4096
            }
            source = text
            wasLive = live
            let tail = String(decoding: text.utf8.dropFirst(sealedBytes), as: UTF8.self)
            var start = tail.startIndex
            var fence: Fence?
            for line in tail.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
                guard line.endIndex < tail.endIndex else { break }
                if let open = fence {
                    if open.isClosed(by: String(line)) { fence = nil }
                } else if let open = Fence.opening(String(line)) {
                    fence = open
                } else if line.contains("$$") || line.contains(#"\["#) {
                    break
                } else if line.allSatisfy(\.isWhitespace) {
                    let end = tail.index(after: line.endIndex)
                    let segment = String(tail[start..<end])
                    guard let blocks = previewBlocks(segment, remainingCells: &cells) else {
                        cells = -1
                        break
                    }
                    sealed += blocks
                    sealedBytes += segment.utf8.count
                    start = end
                }
            }
            var budget = cells
            guard budget >= 0, var pending = previewBlocks(String(tail[start...]), remainingCells: &budget) else {
                rendered = [.prose(text)]
                return rendered
            }
            if live, case .prose(let words) = pending.last {
                pending[pending.count - 1] = .prose(Self.visibleTail(words))
            }
            rendered = sealed + pending
            return rendered
        }

        // Never display a multi-line URL just to remove it when its closing ')' arrives.
        // No synthetic target: the label becomes tappable only once the link is complete.
        private static func visibleTail(_ words: String) -> String {
            guard let marker = words.range(of: "](", options: .backwards),
                  let open = words[..<marker.lowerBound].lastIndex(of: "["),
                  !words[open...].contains("\n"),
                  !words[..<open].hasSuffix("\\"),
                  !insideCode(words[..<open]) else { return words }
            var depth = 1
            var escaped = false
            for character in words[marker.upperBound...] {
                if escaped { escaped = false; continue }
                if character == "\\" { escaped = true }
                if character == "(" { depth += 1 }
                if character == ")" { depth -= 1 }
                if depth == 0 { return words }
            }
            return String(words[..<open]) + words[words.index(after: open)..<marker.lowerBound]
        }

        fileprivate static func insideCode(_ prefix: Substring) -> Bool {
            var delimiter = 0
            var rest = prefix
            while let tick = rest.firstIndex(of: "`") {
                if delimiter == 0, isEscaped(rest[..<tick]) {
                    rest = rest[rest.index(after: tick)...]
                    continue
                }
                let run = rest[tick...].prefix { $0 == "`" }
                if delimiter == 0 { delimiter = run.count }
                else if delimiter == run.count { delimiter = 0 }
                rest = rest[run.endIndex...]
            }
            return delimiter != 0
        }
    }

    public static func parse(_ text: String) -> [Block] {
        previewBlocks(text) ?? [.prose(text)]
    }

    /// Rows are padded to header width. Bound the expanded size across the entire document.
    public static func previewBlocks(_ text: String) -> [Block]? {
        var remainingCells = 4096
        return previewBlocks(text, remainingCells: &remainingCells)
    }

    private static func previewBlocks(_ text: String, remainingCells: inout Int) -> [Block]? {
        // Lines as written, whether the text ends them with LF, CRLF, or CR.
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        var blocks: [Block] = []
        var proseLines: [String] = []
        var index = 0

        func flushProse() {
            let joined = proseLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                blocks.append(.prose(joined))
            }
            proseLines = []
        }

        while index < lines.count {
            let line = lines[index]

            // 1. A fenced code block.
            if let fence = Fence.opening(line) {
                flushProse()
                var codeLines: [String] = []
                index += 1
                while index < lines.count, !fence.isClosed(by: lines[index]) {
                    codeLines.append(lines[index])
                    index += 1
                }
                index = min(index + 1, lines.count)
                blocks.append(.code(language: fence.language, code: codeLines.joined(separator: "\n")))
                continue
            }

            // 2. GFM pipe table: header row + delimiter row (`| --- | :---: |`), then rows.
            if index + 1 < lines.count,
               let headers = parseTableRow(line),
               headers.count >= 2,
               isTableDelimiter(lines[index + 1], expectedColumns: headers.count) {
                guard headers.count <= 64, headers.count <= remainingCells else { return nil }
                remainingCells -= headers.count
                flushProse()
                index += 2
                var rows: [[String]] = []
                while index < lines.count {
                    // A blank line, a fence, or a line without a pipe ends the table: a paragraph
                    // that follows a table without a blank line stays prose, as it reads.
                    let rowLine = lines[index]
                    if rowLine.trimmingCharacters(in: .whitespaces).isEmpty || Fence.opening(rowLine) != nil { break }
                    guard let cells = parseTableRow(rowLine) else { break }
                    guard headers.count <= remainingCells else { return nil }
                    remainingCells -= headers.count
                    rows.append(normalize(cells, count: headers.count))
                    index += 1
                }
                blocks.append(.table(headers: headers, rows: rows))
                continue
            }

            proseLines.append(line)
            index += 1
        }

        flushProse()
        return blocks
    }

    /// The cells of a line with a pipe in it, which may stand without pipes at its ends. A line
    /// with one cell is a row of one cell: a table's rows may be shorter than its header
    /// (`normalize`), so a lone cell is a row too, and it is the header that must have two.
    private static func parseTableRow(_ line: String) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }
        var body = Substring(trimmed)
        if body.hasPrefix("|") { body = body.dropFirst() }
        // A pipe at the end closes the row, unless a backslash stands before it: then it is the
        // last cell's own.
        if body.hasSuffix("|"), !isEscaped(body.dropLast()) { body = body.dropLast() }
        return splitUnescapedPipes(body).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Whether a backslash stands before what follows the text, so that it is escaped: an odd
    /// number of them is one escape and the rest.
    private static func isEscaped(_ text: Substring) -> Bool {
        text.reversed().prefix { $0 == "\\" }.count % 2 == 1
    }

    /// Splits cells at the pipes that are not escaped. A backslash takes the next pipe; every
    /// other backslash is the text's own, as a path's `C:\temp` is.
    private static func splitUnescapedPipes(_ text: Substring) -> [String] {
        var cells: [String] = []
        var current = ""
        var backslashes = 0
        for character in text {
            if character == "|", backslashes % 2 == 1 {
                current.removeLast()
                current.append("|")
            } else if character == "|" {
                cells.append(current)
                current = ""
            } else {
                current.append(character)
            }
            backslashes = character == "\\" ? backslashes + 1 : 0
        }
        cells.append(current)
        return cells
    }

    private static func isTableDelimiter(_ line: String, expectedColumns: Int) -> Bool {
        guard let cells = parseTableRow(line), cells.count == expectedColumns else { return false }
        return cells.allSatisfy { cell in
            // One dash at least, with a colon at either end or both for alignment.
            var body = Substring(cell)
            if body.hasPrefix(":") { body = body.dropFirst() }
            if body.hasSuffix(":") { body = body.dropLast() }
            return !body.isEmpty && body.allSatisfy { $0 == "-" }
        }
    }

    private static func normalize(_ cells: [String], count: Int) -> [String] {
        if cells.count == count { return cells }
        if cells.count < count { return cells + Array(repeating: "", count: count - cells.count) }
        return Array(cells.prefix(count))
    }
}

// MARK: - In-Conversation Full-Text Search (INV-2281)

/// Full-text search across visible messages and collapsed process timelines (`INV-2281`).
public enum ConversationSearch {
    public struct Match: Equatable, Sendable {
        /// Matches `ConversationTimelineItem.id` for direct `ScrollViewProxy.scrollTo`.
        public let itemID: String
        /// Non-nil when the match is inside a collapsed `ProcessGroup` so the UI auto-expands it.
        public let processGroupID: String?

        public init(itemID: String, processGroupID: String? = nil) {
            self.itemID = itemID
            self.processGroupID = processGroupID
        }
    }

    public static func matches(query: String, in items: [ConversationTimelineItem]) -> [Match] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        var found: [Match] = []
        for item in items {
            switch item {
            case .message(let message):
                if messageMatches(message, query: needle) {
                    found.append(Match(itemID: item.id, processGroupID: nil))
                }
            case .processGroup(let group):
                if group.entries.contains(where: { $0.text.localizedCaseInsensitiveContains(needle) }) {
                    found.append(Match(itemID: item.id, processGroupID: group.id))
                }
            }
        }
        return found
    }

    @MainActor
    public static func selectIndex(current: Int?, count: Int, direction: Int, anchor: ConversationScrollAnchor) -> Int? {
        let index = direction > 0
            ? nextIndex(current: current, count: count)
            : previousIndex(current: current, count: count)
        if index != nil { anchor.userScrolledAwayFromBottom() }
        return index
    }

    public static func nextIndex(current: Int?, count: Int) -> Int? {
        guard count > 0 else { return nil }
        guard let current, current >= 0, current < count else { return 0 }
        return (current + 1) % count
    }

    public static func previousIndex(current: Int?, count: Int) -> Int? {
        guard count > 0 else { return nil }
        guard let current, current >= 0, current < count else { return count - 1 }
        return (current - 1 + count) % count
    }

    private static func messageMatches(_ message: Message, query: String) -> Bool {
        if let text = message.text, text.localizedCaseInsensitiveContains(query) { return true }
        if let from = message.from, from.localizedCaseInsensitiveContains(query) { return true }
        if let label = message.label, label.localizedCaseInsensitiveContains(query) { return true }
        if let files = message.files, files.contains(where: { $0.localizedCaseInsensitiveContains(query) }) { return true }
        if let attachments = message.attachments, attachments.contains(where: { $0.name.localizedCaseInsensitiveContains(query) }) { return true }
        if let question = message.question {
            if question.question.localizedCaseInsensitiveContains(query) { return true }
            if let options = question.options, options.contains(where: { $0.localizedCaseInsensitiveContains(query) }) { return true }
        }
        if let card = message.card {
            if let title = card.title, title.localizedCaseInsensitiveContains(query) { return true }
            let parsed = CardMessages(a2ui: card.a2ui)
            if parsed.texts.contains(where: { $0.text.localizedCaseInsensitiveContains(query) }) { return true }
            if parsed.buttons.contains(where: { $0.label.localizedCaseInsensitiveContains(query) }) { return true }
        }
        return false
    }
}
