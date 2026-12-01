import CoreGraphics
import Foundation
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

@MainActor
@Observable
public final class ReadOnlyDesktopViewerModel {
    public let agents: [ReadOnlyDesktopAgent]
    public let isDemoFixture: Bool
    public var selectedAgentID: String?
    public private(set) var status: String
    public private(set) var snapshot: RFBFrameSnapshot?
    public private(set) var isConnecting = false

    public var desktopAgents: [ReadOnlyDesktopAgent] { agents.filter(\.hasDesktop) }
    public var canDisconnect: Bool { isConnecting || session != nil }
    public var canRefresh: Bool { session != nil && snapshot != nil && !isConnecting }

    private let client: ReadOnlyDesktopClient?
    private var session: ReadOnlyDesktopSession?
    private var reader: Task<Void, Never>?
    private var connectionTask: Task<ReadOnlyDesktopSession, Error>?
    private var watchGeneration = 0

    public init(client: ReadOnlyDesktopClient, agents: [ReadOnlyDesktopAgent]) {
        self.client = client
        self.agents = agents
        isDemoFixture = false
        selectedAgentID = agents.first(where: \.hasDesktop)?.id
        status = agents.contains(where: \.hasDesktop)
            ? "Choose a desktop to watch."
            : Self.noDesktopStatus(for: agents)
    }

    private init(agents: [ReadOnlyDesktopAgent], snapshot: RFBFrameSnapshot) {
        client = nil
        self.agents = agents
        isDemoFixture = true
        selectedAgentID = agents.first?.id
        status = "Simulated preview · view only"
        self.snapshot = snapshot
    }

    public func startWatching() async {
        guard let client,
              let selectedAgentID,
              desktopAgents.contains(where: { $0.id == selectedAgentID }),
              !isConnecting else { return }
        watchGeneration &+= 1
        let generation = watchGeneration
        isConnecting = true
        status = "Requesting a 60-second view ticket…"
        reader?.cancel()
        reader = nil
        let previousSession = session
        session = nil
        snapshot = nil
        await previousSession?.close()
        guard generation == watchGeneration else { return }
        let connection = Task { try await client.connect(agentID: selectedAgentID) }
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
            status = "Connecting to the read-only desktop…"
            reader = Task { [weak self] in
                do {
                    for try await frame in session.frames() {
                        guard !Task.isCancelled else { return }
                        guard let self, self.watchGeneration == generation else { return }
                        self.snapshot = frame
                        self.status = "Watching · \(frame.desktopName) · frame \(frame.frameNumber)"
                    }
                    guard !Task.isCancelled else { return }
                    self?.readerDidFinish(generation, status: "Desktop stream ended. Select Watch to reconnect.")
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.readerDidFinish(generation, status: "Could not read the desktop stream. Select Watch to reconnect.")
                }
            }
        } catch {
            guard generation == watchGeneration else { return }
            connectionTask = nil
            isConnecting = false
            status = "Could not request a desktop view ticket. Confirm the agent is available, then try again."
        }
    }

    public func requestFullRefresh() async {
        guard canRefresh, let session else { return }
        do {
            try await session.requestFullRefresh()
        } catch {
            status = "Could not refresh the read-only desktop."
        }
    }

    public func disconnect() async {
        watchGeneration &+= 1
        isConnecting = false
        connectionTask?.cancel()
        connectionTask = nil
        reader?.cancel()
        reader = nil
        let currentSession = session
        session = nil
        await currentSession?.close()
        snapshot = nil
        if client != nil {
            status = desktopAgents.isEmpty
                ? Self.noDesktopStatus(for: agents)
                : "Desktop disconnected. Select Watch to reconnect."
        }
    }

    private static func noDesktopStatus(for agents: [ReadOnlyDesktopAgent]) -> String {
        agents.isEmpty
            ? "No desktop available. Connect an agent with a desktop to start a read-only session."
            : "No desktop available. None of the available agents has a desktop. Other agents are disabled."
    }

    private func readerDidFinish(_ generation: Int, status: String) {
        guard generation == watchGeneration else { return }
        reader = nil
        session = nil
        isConnecting = false
        snapshot = nil
        self.status = status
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
    @State private var model: ReadOnlyDesktopViewerModel
    @State private var zoom: CGFloat = 1
    @GestureState private var magnification: CGFloat = 1
    @State private var pan = CGSize.zero
    @GestureState private var drag = CGSize.zero

    public init(client: ReadOnlyDesktopClient, agents: [ReadOnlyDesktopAgent]) {
        _model = State(initialValue: ReadOnlyDesktopViewerModel(client: client, agents: agents))
    }

    public static var demoFixture: ReadOnlyDesktopViewerScreen {
        ReadOnlyDesktopViewerScreen(previewModel: ReadOnlyDesktopViewerModel.previewModel())
    }

    init(previewModel: ReadOnlyDesktopViewerModel) {
        _model = State(initialValue: previewModel)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.isDemoFixture ? "Simulated desktop fixture" : "Live desktop")
                .font(.title2.weight(.semibold))

            Picker("Agent", selection: $model.selectedAgentID) {
                ForEach(model.desktopAgents) { agent in
                    Text(agent.name).tag(Optional(agent.id))
                }
            }
            .disabled(model.desktopAgents.isEmpty || model.isConnecting)

            HStack {
                Button(model.isConnecting ? "Connecting…" : "Watch") { Task { await model.startWatching() } }
                    .disabled(model.selectedAgentID == nil || model.isConnecting)
                Button("Refresh") { Task { await model.requestFullRefresh() } }
                    .disabled(!model.canRefresh)
                Button("Disconnect") { Task { await model.disconnect() } }
                    .disabled(!model.canDisconnect)
            }

            Text(model.status)
                .font(.footnote)
                .foregroundStyle(.secondary)

            if let snapshot = model.snapshot, let image = Self.image(for: snapshot) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("\(snapshot.desktopName) · \(snapshot.width)×\(snapshot.height)")
                            .font(.caption.weight(.medium))
                        Spacer()
                        if zoom != 1 || pan != .zero {
                            Button("Reset view") { zoom = 1; pan = .zero }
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
                    .accessibilityLabel("Read-only desktop image. Gestures only pan and zoom this image.")
                }
            } else {
                let title = model.agents.isEmpty ? "No agents available" : model.desktopAgents.isEmpty ? "No desktop available" : "No desktop frame"
                let guidance = model.agents.isEmpty
                    ? "Connect an agent with a desktop to start a read-only session."
                    : model.desktopAgents.isEmpty
                        ? "None of the available agents has a desktop. Other agents are disabled."
                        : "Choose a desktop and select Watch. Disconnect is available while connecting."
                ContentUnavailableView(title, systemImage: "display", description: Text(guidance))
                    .frame(maxWidth: .infinity, minHeight: 200)
            }

            Spacer(minLength: 0)
        }
        .padding()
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

#Preview("Read-only desktop fixture") {
    ReadOnlyDesktopViewerScreen.demoFixture
}
