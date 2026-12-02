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

/// Consecutive reasoning (`thinking` / `aside`), tool steps, notices, and status lines merged into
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

/// Pure, deterministic transformer that turns raw `Message` history + echoes and live streaming
/// state into noise-reduced timeline items (`INV-2281`).
public enum ConversationTimeline {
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
                let thought = text[bodyStart...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !thought.isEmpty { thoughts.append(thought) }
                unclosed = true
                break
            }
        }

        let cleanedVisible = visible.trimmingCharacters(in: .whitespacesAndNewlines)
        return ThinkingSplit(thoughts: thoughts, visibleText: cleanedVisible, hasUnclosedThinking: unclosed)
    }

    /// Coalesces consecutive reasoning/tool/notice/status messages into single collapsed process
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
            switch message.kind {
            case .known(.steps):
                let steps = (message.steps ?? []).enumerated().compactMap { index, line -> ProcessEntry? in
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return nil }
                    return ProcessEntry(id: "\(message.id):step:\(index)", kind: .toolStep, text: trimmed, finished: true, ok: true)
                }
                appendToBuffer(messageID: message.id, entries: steps)

            case .known(.notice):
                let label = (message.label ?? message.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !label.isEmpty {
                    appendToBuffer(messageID: message.id, entries: [
                        ProcessEntry(id: "\(message.id):notice", kind: .notice, text: label, finished: true),
                    ])
                }

            case .known(.status):
                let status = (message.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !status.isEmpty {
                    appendToBuffer(messageID: message.id, entries: [
                        ProcessEntry(id: "\(message.id):status", kind: .status, text: status, finished: true),
                    ])
                }

            case .known(.agent):
                let rawText = message.text ?? ""
                let hasFiles = !(message.files ?? []).isEmpty
                // An `aside == true` agent message without files is commentary beside tool steps.
                if message.aside == true, !hasFiles {
                    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        appendToBuffer(messageID: message.id, entries: [
                            ProcessEntry(id: "\(message.id):aside", kind: .thinking, text: trimmed, finished: true),
                        ])
                    }
                    continue
                }

                // Stand-in messages may carry recorded steps alongside their text; pull steps and
                // any embedded `<think>` blocks into the collapsed process capsule above the answer.
                var extracted: [ProcessEntry] = []
                if let steps = message.steps, !steps.isEmpty {
                    for (index, line) in steps.enumerated() {
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            extracted.append(ProcessEntry(id: "\(message.id):step:\(index)", kind: .toolStep, text: trimmed, finished: true, ok: true))
                        }
                    }
                }
                let split = splitThinking(from: rawText)
                for (index, thought) in split.thoughts.enumerated() {
                    extracted.append(ProcessEntry(id: "\(message.id):think:\(index)", kind: .thinking, text: thought, finished: !split.hasUnclosedThinking))
                }
                appendToBuffer(messageID: message.id, entries: extracted)

                let hasVisibleText = !split.visibleText.isEmpty
                if !hasVisibleText && !hasFiles && !extracted.isEmpty {
                    // Pure reasoning/steps message: keep it coalesced in the process capsule.
                    continue
                }
                flushBuffer()
                if split.thoughts.isEmpty && (message.steps?.isEmpty ?? true) {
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
                        steps: nil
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
            let isLast = index == split.thoughts.count - 1
            entries.append(ProcessEntry(
                id: "live:think:\(index)",
                kind: .thinking,
                text: thought,
                finished: !(isLast && split.hasUnclosedThinking)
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

// MARK: - Anti-Scroll-Hijack Anchor State Machine (INV-2281)

/// Tracks whether the user is reading at the bottom of the conversation or scrolled up through
/// earlier messages (`INV-2281`). Incoming updates never hijack scroll while scrolled up; instead
/// they increment `unreadUpdateCount` for the floating "Jump to bottom" capsule.
@MainActor
@Observable
public final class ConversationScrollAnchor {
    public private(set) var isPinnedToBottom: Bool = true
    public private(set) var unreadUpdateCount: Int = 0

    public var showsJumpToBottom: Bool { !isPinnedToBottom }

    public init() {}

    /// The user scrolled away from the bottom to read earlier messages.
    public func userScrolledAwayFromBottom() {
        isPinnedToBottom = false
    }

    /// The user returned to the bottom of the stream.
    public func userReachedBottom() {
        isPinnedToBottom = true
        unreadUpdateCount = 0
    }

    /// Records new messages or streaming deltas. Returns `true` only when the view is already
    /// anchored at the bottom and may smoothly follow; returns `false` when the user is reading
    /// history so scroll position is never hijacked.
    @discardableResult
    public func recordIncomingUpdate(count: Int = 1) -> Bool {
        if isPinnedToBottom {
            return true
        }
        unreadUpdateCount += max(1, count)
        return false
    }

    /// The user tapped the floating jump-to-bottom capsule.
    @discardableResult
    public func jumpToBottom() -> Bool {
        isPinnedToBottom = true
        unreadUpdateCount = 0
        return true
    }

    /// The user sent a message of their own, re-pinning to the bottom.
    @discardableResult
    public func userSentMessage() -> Bool {
        isPinnedToBottom = true
        unreadUpdateCount = 0
        return true
    }

    public func reset() {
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
            do {
                try await sleep(duration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            guard self.generation == current else { return }
            guard self.lastReachable, !self.lastRunning, self.phase == .settling else { return }
            self.holdTask = nil
            self.phase = .idle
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
    public enum Block: Equatable, Sendable {
        case prose(String)
        case code(language: String?, code: String)
        case table(headers: [String], rows: [[String]])
    }

    public static func parse(_ text: String) -> [Block] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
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
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // 1. Fenced code block (` ```lang `).
            if trimmed.hasPrefix("```") {
                flushProse()
                let langRaw = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces)
                let language = langRaw.isEmpty ? nil : langRaw
                var codeLines: [String] = []
                index += 1
                while index < lines.count {
                    let candidate = lines[index]
                    if candidate.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        index += 1
                        break
                    }
                    codeLines.append(candidate)
                    index += 1
                }
                blocks.append(.code(language: language, code: codeLines.joined(separator: "\n")))
                continue
            }

            // 2. GFM pipe table: header row + delimiter row (`| --- | :---: |`).
            if index + 1 < lines.count,
               let headers = parseTableRow(line),
               headers.count >= 2,
               isTableDelimiter(lines[index + 1], expectedColumns: headers.count) {
                flushProse()
                index += 2
                var rows: [[String]] = []
                while index < lines.count {
                    let rowLine = lines[index]
                    let rowTrimmed = rowLine.trimmingCharacters(in: .whitespaces)
                    if rowTrimmed.isEmpty || rowTrimmed.hasPrefix("```") { break }
                    guard let cells = parseTableRow(rowLine) else { break }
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
        if body.hasSuffix("|") { body = body.dropLast() }
        return splitUnescapedPipes(body).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func splitUnescapedPipes(_ text: Substring) -> [String] {
        var result: [String] = []
        var current = ""
        var escaped = false
        for ch in text {
            if escaped {
                current.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if escaped { current.append("\\") }
        result.append(current)
        return result
    }

    private static func isTableDelimiter(_ line: String, expectedColumns: Int) -> Bool {
        guard let cells = parseTableRow(line), cells.count == expectedColumns else { return false }
        return cells.allSatisfy { cell in
            let core = cell.trimmingCharacters(in: .whitespaces)
            guard !core.isEmpty else { return false }
            var body = Substring(core)
            if body.hasPrefix(":") { body = body.dropFirst() }
            if body.hasSuffix(":") { body = body.dropLast() }
            return body.count >= 3 && body.allSatisfy { $0 == "-" }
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
