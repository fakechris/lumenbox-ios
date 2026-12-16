import CoreGraphics
import Foundation
import LumenBoxContract
import Observation
import SwiftUI

public struct ReadOnlyDesktopAgent: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let hasDesktop: Bool

    public init(id: String, name: String, hasDesktop: Bool = true) {
        self.id = id
        self.name = name
        self.hasDesktop = hasDesktop
    }
}

/// User-facing strings for `ReadOnlyDesktopViewerScreen`, allowing the host app to supply localised
/// strings from its String Catalog (`App/Localizable.xcstrings`, `INV-2614`) while keeping a
/// self-contained English default for library tests and previews.
public struct ReadOnlyDesktopViewerCopy: Sendable {
    public let simulatedTitle: String
    public let liveTitle: String
    public let agentPickerLabel: String
    public let watchButton: String
    public let connectingButton: String
    public let refreshButton: String
    public let disconnectButton: String
    public let resetViewButton: String
    public let canvasAccessibilityLabel: String
    public let frameCaption: @Sendable (_ desktopName: String, _ width: Int, _ height: Int) -> String
    public let statusText: @Sendable (ReadOnlyDesktopViewerModel.Status) -> String
    public let emptyStateTitle: @Sendable (ReadOnlyDesktopViewerModel.EmptyState) -> String
    public let emptyStateGuidance: @Sendable (ReadOnlyDesktopViewerModel.EmptyState) -> String

    public init(
        simulatedTitle: String,
        liveTitle: String,
        agentPickerLabel: String,
        watchButton: String,
        connectingButton: String,
        refreshButton: String,
        disconnectButton: String,
        resetViewButton: String,
        canvasAccessibilityLabel: String,
        frameCaption: @escaping @Sendable (_ desktopName: String, _ width: Int, _ height: Int) -> String,
        statusText: @escaping @Sendable (ReadOnlyDesktopViewerModel.Status) -> String,
        emptyStateTitle: @escaping @Sendable (ReadOnlyDesktopViewerModel.EmptyState) -> String,
        emptyStateGuidance: @escaping @Sendable (ReadOnlyDesktopViewerModel.EmptyState) -> String
    ) {
        self.simulatedTitle = simulatedTitle
        self.liveTitle = liveTitle
        self.agentPickerLabel = agentPickerLabel
        self.watchButton = watchButton
        self.connectingButton = connectingButton
        self.refreshButton = refreshButton
        self.disconnectButton = disconnectButton
        self.resetViewButton = resetViewButton
        self.canvasAccessibilityLabel = canvasAccessibilityLabel
        self.frameCaption = frameCaption
        self.statusText = statusText
        self.emptyStateTitle = emptyStateTitle
        self.emptyStateGuidance = emptyStateGuidance
    }

    public static let english = ReadOnlyDesktopViewerCopy(
        simulatedTitle: "Simulated desktop fixture",
        liveTitle: "Live desktop",
        agentPickerLabel: "Agent",
        watchButton: "Watch",
        connectingButton: "Connecting…",
        refreshButton: "Refresh",
        disconnectButton: "Disconnect",
        resetViewButton: "Reset view",
        canvasAccessibilityLabel: "Read-only desktop image. Gestures only pan and zoom this image.",
        frameCaption: { desktopName, width, height in
            "\(desktopName) · \(width)×\(height)"
        },
        statusText: { status in
            switch status {
            case .chooseDesktop:
                "Choose a desktop to watch."
            case .noDesktopAvailable:
                "No desktop available."
            case .simulatedPreview:
                "Simulated preview · view only"
            case .requestingTicket:
                "Requesting a 60-second view ticket…"
            case .connecting:
                "Connecting to the read-only desktop…"
            case .watching(let desktopName, let frameNumber):
                "Watching · \(desktopName) · frame \(frameNumber)"
            case .streamEnded:
                "Desktop stream ended. Select Watch to reconnect."
            case .streamFailed:
                "Could not read the desktop stream. Select Watch to reconnect."
            case .ticketFailed:
                "Could not request a desktop view ticket. Confirm the agent is available, then try again."
            case .refreshFailed:
                "Could not refresh the read-only desktop."
            case .reconnecting(let attempt, let tries):
                "Desktop stream dropped. Connecting again · try \(attempt) of \(tries)."
            case .disconnected:
                "Desktop disconnected. Select Watch to reconnect."
            }
        },
        emptyStateTitle: { state in
            switch state {
            case .noAgents: "No agents available"
            case .noDesktop: "No desktop available"
            case .readyToWatch: "No desktop frame"
            }
        },
        emptyStateGuidance: { state in
            switch state {
            case .noAgents:
                "Connect an agent with a desktop to start a read-only session."
            case .noDesktop:
                "None of the available agents currently has a desktop. Connect a desktop-capable agent to start a read-only session."
            case .readyToWatch:
                "Choose a desktop and select Watch. Disconnect is available while connecting."
            }
        }
    )
}

@MainActor
@Observable
public final class ReadOnlyDesktopViewerModel {
    /// Structured viewer status rendered via `ReadOnlyDesktopViewerCopy` in the host app.
    public enum Status: Equatable, Sendable {
        case chooseDesktop
        case noDesktopAvailable
        case simulatedPreview
        case requestingTicket
        case connecting
        case watching(desktopName: String, frameNumber: UInt64)
        case streamEnded
        case streamFailed
        case ticketFailed
        case refreshFailed
        /// The stream dropped, or its ticket was not to be had for now: asked again on its own,
        /// the nth try of a few, the last frame kept until one goes through or the tries are spent.
        case reconnecting(attempt: Int, tries: Int)
        case disconnected
    }

    /// Structured empty-state classification rendered via `ReadOnlyDesktopViewerCopy`.
    public enum EmptyState: Equatable, Sendable {
        case noAgents
        case noDesktop
        case readyToWatch
    }

    public private(set) var agents: [ReadOnlyDesktopAgent]
    public let isDemoFixture: Bool
    public var selectedAgentID: String? {
        didSet {
            // Another desktop chosen while an asking-again waits for this one's watch: that watch
            // is over — nothing more is asked, and not for the one chosen.
            guard oldValue != selectedAgentID else { return }
            endAsksAgain(as: .chooseDesktop)
        }
    }
    public private(set) var statusState: Status
    public var status: String { ReadOnlyDesktopViewerCopy.english.statusText(statusState) }
    public private(set) var snapshot: RFBFrameSnapshot?
    public private(set) var isConnecting = false

    /// The most times a watch that dropped is asked again on its own, and how long is waited before
    /// each: the stream closes after fifteen minutes with nothing moving, and a way drops.
    public static let reconnectTries = 6
    public static let reconnectWaits: [Duration] = [
        .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30),
    ]
    /// How the wait before an asking-again is spent: the clock's, unless a test holds it.
    public var reconnectWait: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    public var desktopAgents: [ReadOnlyDesktopAgent] { agents.filter(\.hasDesktop) }
    /// The desktop is on the line: a session is open and nothing is being asked of it.
    public var isWatching: Bool { session != nil && !isConnecting }
    /// An asking-again is waiting to be made: the person may stop it, or ask now.
    public var isReconnecting: Bool { reconnecting != nil }
    public var canDisconnect: Bool { isConnecting || session != nil || isReconnecting }
    public var canRefresh: Bool { session != nil && snapshot != nil && !isConnecting }
    public var shouldShowStatusLine: Bool { !desktopAgents.isEmpty }
    public var emptyState: EmptyState {
        if agents.isEmpty { return .noAgents }
        if desktopAgents.isEmpty { return .noDesktop }
        return .readyToWatch
    }
    var emptyStateTitle: String { ReadOnlyDesktopViewerCopy.english.emptyStateTitle(emptyState) }
    var emptyStateGuidance: String { ReadOnlyDesktopViewerCopy.english.emptyStateGuidance(emptyState) }

    private let client: ReadOnlyDesktopClient?
    private var session: ReadOnlyDesktopSession?
    public private(set) var watchingAgentID: String?
    private var reader: Task<Void, Never>?
    private var connectionTask: Task<ReadOnlyDesktopSession, Error>?
    private var watchGeneration = 0
    /// The asking-again under way: one at a time, and of one watch.
    private var reconnecting: Task<Void, Never>?
    /// The tries made since the watch dropped; counted from the start again once a frame came.
    private var tries = 0
    /// What the host knows of its own errors (`ReadOnlyDesktopAgentsFlow`'s), asked before this
    /// module's own reading: whether to ask again waits on what the error is.
    private let classifyError: @Sendable (Error) -> ReadOnlyDesktopAgentsFlow.Problem?

    public init(
        client: ReadOnlyDesktopClient,
        agents: [ReadOnlyDesktopAgent],
        classifyError: @escaping @Sendable (Error) -> ReadOnlyDesktopAgentsFlow.Problem? = { _ in nil }
    ) {
        self.client = client
        self.agents = agents
        self.classifyError = classifyError
        isDemoFixture = false
        selectedAgentID = agents.first(where: \.hasDesktop)?.id
        statusState = agents.contains(where: \.hasDesktop) ? .chooseDesktop : .noDesktopAvailable
    }

    private init(agents: [ReadOnlyDesktopAgent], snapshot: RFBFrameSnapshot) {
        client = nil
        self.agents = agents
        classifyError = { _ in nil }
        isDemoFixture = true
        selectedAgentID = agents.first?.id
        statusState = .simulatedPreview
        self.snapshot = snapshot
    }

    /// Updates the available agents after reloading `/api/v1/agents`, keeping an active watch alive
    /// when its agent still exposes a desktop and disconnecting cleanly if that desktop went away.
    public func updateAgents(_ newAgents: [ReadOnlyDesktopAgent]) async {
        guard !isDemoFixture, newAgents != agents else { return }
        agents = newAgents
        let availableIDs = Set(desktopAgents.map(\.id))
        if let watchingAgentID, !availableIDs.contains(watchingAgentID) {
            await disconnect()
        }
        if let selectedAgentID, !availableIDs.contains(selectedAgentID) {
            self.selectedAgentID = desktopAgents.first?.id
        } else if selectedAgentID == nil {
            selectedAgentID = desktopAgents.first?.id
        }
        if !isConnecting, session == nil {
            if desktopAgents.isEmpty {
                statusState = .noDesktopAvailable
            } else if statusState == .noDesktopAvailable {
                statusState = .chooseDesktop
            }
        }
    }

    /// The person's watch: its own. One waiting to be asked again is not kept, and its tries
    /// start from the beginning.
    public func startWatching() async {
        guard let selectedAgentID,
              desktopAgents.contains(where: { $0.id == selectedAgentID }),
              !isConnecting else { return }
        reconnecting?.cancel()
        reconnecting = nil
        tries = 0
        watchGeneration &+= 1
        await watch(watchGeneration, agentID: selectedAgentID)
    }

    /// Asks for the ticket and reads the stream of one watch — the person's, or an asking-again
    /// of it after a drop. The last frame stays while it is asked again, and goes when the tries
    /// are spent. It is the one agent's desktop all along: an asking-again never goes to another.
    private func watch(_ generation: Int, agentID: String) async {
        guard let client else { return }
        isConnecting = true
        watchingAgentID = agentID
        statusState = .requestingTicket
        reader?.cancel()
        reader = nil
        let previousSession = session
        session = nil
        if tries == 0 { snapshot = nil }
        await previousSession?.close()
        guard generation == watchGeneration else { return }
        let connection = Task { try await client.connect(agentID: agentID) }
        connectionTask = connection
        do {
            let session = try await connection.value
            guard generation == watchGeneration else {
                await session.close()
                return
            }
            connectionTask = nil
            self.session = session
            isConnecting = false
            statusState = .connecting
            reader = Task { [weak self] in
                do {
                    for try await frame in session.frames() {
                        guard !Task.isCancelled else { return }
                        guard let self, self.watchGeneration == generation else { return }
                        // A frame came: the watch stood, and a later drop starts its tries again.
                        self.tries = 0
                        self.snapshot = frame
                        self.statusState = .watching(desktopName: frame.desktopName, frameNumber: frame.frameNumber)
                    }
                    guard !Task.isCancelled else { return }
                    self?.readerDidFinish(generation, status: .streamEnded, error: nil)
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.readerDidFinish(generation, status: .streamFailed, error: error)
                }
            }
        } catch {
            guard generation == watchGeneration else { return }
            connectionTask = nil
            isConnecting = false
            // A ticket not to be had may pass: asked again. A refusal is the answer to the person.
            if Self.mayAskAgain(error, classified: classifyError(error)) {
                askAgain(generation, or: .ticketFailed)
            } else {
                endWatch(as: .ticketFailed)
            }
        }
    }

    /// Whether what stopped a watch may pass if it is asked again — nothing to reach, a way that
    /// dropped, a server that failed or asks to wait — or is the answer to the person: no leave,
    /// no credential, no such desktop, a security handshake the server refuses. What the host
    /// knows of its own errors is asked first: a refusal of its own is the person's answer even
    /// when its code is not one of the server's — a refresh answered `403` with nothing said.
    static func mayAskAgain(_ error: any Error, classified: ReadOnlyDesktopAgentsFlow.Problem?) -> Bool {
        switch classified {
        case .accessRemoved, .notSignedIn: return false
        case .refused(let code, _): return Self.mayPass(code)
        case .disconnected, .offline, .unexpected, nil: break
        }
        if let envelope = error as? ApiErrorEnvelope {
            return Self.mayPass(envelope.code)
        }
        if let refused = error as? ReadOnlyRFBError {
            switch refused.code {
            case "ticket_request_failed":
                return refused.status != 401 && refused.status != 403 && refused.status != 404
            // The security handshake the server refuses — the ticketed connection rejected, a
            // failure word too long, None security not offered or the negotiation failed: asking
            // again asks the same.
            case "control_ticket_refused", "invalid_view_ticket", "invalid_agent_id",
                 "security_failed", "unsupported_security_type", "security_result_failed":
                return false
            default:
                return true
            }
        }
        return true
    }

    /// The server's codes that say "not now" rather than "no" (`errors.ts`: every `429` and `5xx`
    /// it answers with, and a desktop that has nothing to watch *now*). A refusal under any other
    /// code is the answer to the person.
    static let passingCodes: Set<String> = [
        "api-rate-limited", "sign-in-limited", "api-internal", "admin-ledger-failed", "box-not-running",
        "desktop-clipboard-failed", "desktop-unavailable",
    ]

    /// Whether a refusal's code says the thing may pass: one of the server's own, or a bare status
    /// the host read off an answer that said nothing else — `http-429`, `http-5xx`.
    static func mayPass(_ code: String) -> Bool {
        if passingCodes.contains(code) { return true }
        guard code.hasPrefix("http-") else { return false }
        guard let status = Int(code.dropFirst("http-".count)) else { return false }
        return status == 429 || (500...599).contains(status)
    }

    /// A watch that dropped is asked again a few times, waiting longer before each. When the
    /// tries are spent, what became of it is said, and the person's Watch is the way back.
    private func askAgain(_ generation: Int, or status: Status) {
        guard let agentID = watchingAgentID,
              tries < Self.reconnectTries, Self.reconnectWaits.indices.contains(tries) else {
            endWatch(as: status)
            return
        }
        tries += 1
        let wait = Self.reconnectWaits[tries - 1]
        statusState = .reconnecting(attempt: tries, tries: Self.reconnectTries)
        reconnecting?.cancel()
        reconnecting = Task { [weak self] in
            guard let self else { return }
            do { try await self.reconnectWait(wait) } catch { return }
            // Stopped meanwhile — the person disconnected, chose another desktop, or asked on
            // their own.
            guard !Task.isCancelled, self.watchGeneration == generation else { return }
            // The asking-again is made: it is a watch now, not a wait.
            self.reconnecting = nil
            await self.watch(generation, agentID: agentID)
        }
    }

    /// The watch is over: nothing more is asked for it, and the frame kept for it goes.
    private func endWatch(as status: Status) {
        tries = 0
        reconnecting?.cancel()
        reconnecting = nil
        watchingAgentID = nil
        snapshot = nil
        statusState = status
    }

    /// An asking-again that waits: ended, as Disconnect would — the watch is another one now,
    /// so what waits asks for nothing.
    private func endAsksAgain(as status: Status) {
        guard isReconnecting else { return }
        watchGeneration &+= 1
        endWatch(as: status)
    }

    public func requestFullRefresh() async {
        guard canRefresh, let session else { return }
        do {
            try await session.requestFullRefresh()
        } catch {
            statusState = .refreshFailed
        }
    }

    public func disconnect() async {
        watchGeneration &+= 1
        let disconnectGeneration = watchGeneration
        reconnecting?.cancel()
        reconnecting = nil
        tries = 0
        isConnecting = false
        watchingAgentID = nil
        connectionTask?.cancel()
        connectionTask = nil
        reader?.cancel()
        reader = nil
        let currentSession = session
        session = nil
        await currentSession?.close()
        guard watchGeneration == disconnectGeneration else { return }
        snapshot = nil
        if client != nil {
            statusState = desktopAgents.isEmpty ? .noDesktopAvailable : .disconnected
        }
    }

    /// The stream ended or failed under a watch still the person's: asked again — unless what
    /// failed is an answer, not a passing thing. The desktop stays the watched one meanwhile, so
    /// its going is seen, and another chosen ends the wait.
    private func readerDidFinish(_ generation: Int, status: Status, error: (any Error)?) {
        guard generation == watchGeneration else { return }
        reader = nil
        session = nil
        isConnecting = false
        if let error, !Self.mayAskAgain(error, classified: classifyError(error)) {
            endWatch(as: status)
        } else {
            askAgain(generation, or: status)
        }
    }

    fileprivate static func previewModel() -> ReadOnlyDesktopViewerModel {
        let width = 320
        let height = 180
        var pixels = Data(count: width * height * 4)
        pixels.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for y in 0..<height {
                for x in 0..<width {
                    let offset = (y * width + x) * 4
                    bytes[offset] = UInt8((x * 255) / width)
                    bytes[offset + 1] = UInt8((y * 255) / height)
                    bytes[offset + 2] = 40
                    bytes[offset + 3] = 255
                }
            }
        }
        return ReadOnlyDesktopViewerModel(
            agents: [ReadOnlyDesktopAgent(id: "preview", name: "Demo desktop")],
            snapshot: RFBFrameSnapshot(width: width, height: height, desktopName: "Demo desktop", bgraPixels: pixels, frameNumber: 1)
        )
    }
}

@MainActor
public struct ReadOnlyDesktopViewerScreen: View {
    @Environment(\.scenePhase) private var scenePhase
    private let agents: [ReadOnlyDesktopAgent]
    private let copy: ReadOnlyDesktopViewerCopy
    /// The clipboard actions under the picture (`INV-2668`); `nil` for the demo fixture.
    private let clipboard: (flow: DesktopClipboardFlow, copy: DesktopClipboardCopy)?
    @State private var model: ReadOnlyDesktopViewerModel
    @State private var zoom: CGFloat = 1
    @GestureState private var magnification: CGFloat = 1
    @State private var pan = CGSize.zero
    @GestureState private var drag = CGSize.zero

    /// - Parameter clipboard: the flow behind the two actions under the picture, with its copy;
    ///   without one the picture has no actions.
    /// - Parameter classifyError: what the host knows of its own errors, for whether a ticket that
    ///   was not to be had is asked again (`ReadOnlyDesktopViewerModel.mayAskAgain`).
    public init(
        client: ReadOnlyDesktopClient,
        agents: [ReadOnlyDesktopAgent],
        copy: ReadOnlyDesktopViewerCopy = .english,
        clipboard: DesktopClipboardFlow? = nil,
        clipboardCopy: DesktopClipboardCopy = .english,
        classifyError: @escaping @Sendable (Error) -> ReadOnlyDesktopAgentsFlow.Problem? = { _ in nil }
    ) {
        self.agents = agents
        self.copy = copy
        self.clipboard = clipboard.map { (flow: $0, copy: clipboardCopy) }
        _model = State(
            initialValue: ReadOnlyDesktopViewerModel(client: client, agents: agents, classifyError: classifyError)
        )
    }

    public static var demoFixture: ReadOnlyDesktopViewerScreen {
        ReadOnlyDesktopViewerScreen(previewModel: ReadOnlyDesktopViewerModel.previewModel(), copy: .english)
    }

    init(previewModel: ReadOnlyDesktopViewerModel, copy: ReadOnlyDesktopViewerCopy = .english) {
        self.agents = previewModel.agents
        self.copy = copy
        self.clipboard = nil
        _model = State(initialValue: previewModel)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: model.isDemoFixture ? copy.simulatedTitle : copy.liveTitle)
                .font(.title2.weight(.semibold))

            Picker(selection: $model.selectedAgentID) {
                ForEach(model.desktopAgents) { agent in
                    Text(verbatim: agent.name).tag(Optional(agent.id))
                }
            } label: {
                Text(verbatim: copy.agentPickerLabel)
            }
            .disabled(model.desktopAgents.isEmpty || model.isConnecting)

            HStack {
                Button {
                    Task { await model.startWatching() }
                } label: {
                    Text(verbatim: model.isConnecting ? copy.connectingButton : copy.watchButton)
                }
                .disabled(model.selectedAgentID == nil || model.isConnecting)

                Button {
                    Task { await model.requestFullRefresh() }
                } label: {
                    Text(verbatim: copy.refreshButton)
                }
                .disabled(!model.canRefresh)

                Button {
                    Task { await model.disconnect() }
                } label: {
                    Text(verbatim: copy.disconnectButton)
                }
                .disabled(!model.canDisconnect)
            }

            if model.shouldShowStatusLine {
                Text(verbatim: copy.statusText(model.statusState))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if let snapshot = model.snapshot, let image = Self.image(for: snapshot) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(verbatim: copy.frameCaption(snapshot.desktopName, snapshot.width, snapshot.height))
                            .font(.caption.weight(.medium))
                        Spacer()
                        if zoom != 1 || pan != .zero {
                            Button {
                                zoom = 1
                                pan = .zero
                            } label: {
                                Text(verbatim: copy.resetViewButton)
                            }
                            .font(.caption)
                        }
                    }
                    GeometryReader { geometry in
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .scaleEffect(zoom * magnification)
                            .offset(x: pan.width + drag.width, y: pan.height + drag.height)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                            .gesture(
                                MagnificationGesture()
                                    .updating($magnification) { value, state, _ in state = value }
                                    .onEnded { zoom = min(max(zoom * $0, 1), 5) }
                            )
                            .simultaneousGesture(
                                DragGesture(minimumDistance: 4)
                                    .updating($drag) { value, state, _ in state = value.translation }
                                    .onEnded { pan.width += $0.translation.width; pan.height += $0.translation.height }
                            )
                            .onTapGesture(count: 2) { zoom = 1; pan = .zero }
                    }
                    .frame(minHeight: 200)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .accessibilityLabel(Text(verbatim: copy.canvasAccessibilityLabel))
                }
            } else {
                ContentUnavailableView {
                    Label {
                        Text(verbatim: copy.emptyStateTitle(model.emptyState))
                    } icon: {
                        Image(systemName: "display")
                    }
                } description: {
                    Text(verbatim: copy.emptyStateGuidance(model.emptyState))
                }
                .frame(maxWidth: .infinity, minHeight: 200)
            }

            // For the desktop on the line when there is one, and for the chosen one before that;
            // offered only while the picture is live (`isWatching`).
            if let clipboard, let agentID = model.watchingAgentID ?? model.selectedAgentID {
                DesktopClipboardActions(
                    flow: clipboard.flow,
                    agentID: agentID,
                    enabled: model.isWatching && clipboard.flow.isOffered,
                    copy: clipboard.copy
                )
            }

            Spacer(minLength: 0)
        }
        .padding()
        .onChange(of: agents) { _, updated in
            Task { await model.updateAgents(updated) }
        }
        .onChange(of: model.snapshot == nil) { _, cleared in
            if cleared {
                zoom = 1
                pan = .zero
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase != .active else { return }
            Task { await model.disconnect() }
        }
        .onDisappear { Task { await model.disconnect() } }
    }

    private static func image(for snapshot: RFBFrameSnapshot) -> CGImage? {
        guard snapshot.width > 0, snapshot.height > 0,
              snapshot.bgraPixels.count == snapshot.width * snapshot.height * 4,
              let provider = CGDataProvider(data: snapshot.bgraPixels as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
            .union(.byteOrder32Little)
        return CGImage(
            width: snapshot.width,
            height: snapshot.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: snapshot.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: info,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

/// The clipboard actions under the desktop picture (`INV-2668`): two buttons, and the two lines
/// that say what the last one did or why neither can be used now. The lines keep their height
/// whether or not there is something to say, so the picture above them does not move.
@MainActor
private struct DesktopClipboardActions: View {
    let flow: DesktopClipboardFlow
    let agentID: String
    let enabled: Bool
    let copy: DesktopClipboardCopy

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    Task { await flow.pasteToDesktop(agentID: agentID) }
                } label: {
                    Label {
                        Text(verbatim: copy.pasteButton)
                    } icon: {
                        Image(systemName: "doc.on.doc")
                    }
                }
                .disabled(!enabled || flow.isBusy)
                .accessibilityIdentifier("desktop-clipboard.paste")

                Button {
                    Task { await flow.copyFromDesktop(agentID: agentID) }
                } label: {
                    Label {
                        Text(verbatim: copy.copyButton)
                    } icon: {
                        Image(systemName: "doc.on.clipboard")
                    }
                }
                .disabled(!enabled || flow.isBusy)
                .accessibilityIdentifier("desktop-clipboard.copy")
            }
            Text(verbatim: feedback)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2, reservesSpace: true)
                .accessibilityIdentifier("desktop-clipboard.feedback")
        }
    }

    /// What the two lines say: the last action's word, what is under way, or why the actions are
    /// not offered.
    private var feedback: String {
        if let word = flow.word {
            switch word {
            case .done(let outcome): return copy.outcome(outcome)
            case .refused(let problem): return copy.problem(problem)
            }
        }
        if flow.isBusy { return copy.working }
        if let permission = flow.permission, !permission.isAllowed {
            return permission.isDriverOrAdmin ? copy.needsScope : copy.needsDriveRole
        }
        return ""
    }
}

#Preview("Read-only desktop fixture") {
    ReadOnlyDesktopViewerScreen.demoFixture
}
