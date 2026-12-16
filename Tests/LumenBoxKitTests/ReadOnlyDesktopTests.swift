import Foundation
import CoreGraphics
import ImageIO
import LumenBoxContract
@testable import LumenBoxDesktop
import LumenBoxRelay
import LumenBoxTransport
import Testing
import UniformTypeIdentifiers

@Suite("Read-only desktop tickets and RFB 3.8")
struct ReadOnlyDesktopTests {
    @Test("A read-only fixture is constructible without app navigation")
    @MainActor
    func demoFixtureIsReachable() {
        _ = ReadOnlyDesktopViewerScreen.demoFixture
    }

    @Test("Tickets request view only, validate both paths, and preserve organization WSS routing")
    func viewTicketAndOrganizationRoute() async throws {
        let ticket = ticketJSON()
        let transport = RecordingTransport(response: TransportResponse(statusCode: 200, body: ticket))
        let stream = RecordingByteStream()
        let opener = RecordingStreamOpener(stream: stream)
        let origin = URL(string: "https://org.example/proxy")!
        let client = ReadOnlyDesktopClient(
            transport: transport,
            route: .organization(origin: origin),
            streamOpener: opener
        )

        _ = try await client.connect(agentID: "agent-1")
        let request = try #require(transport.requests.first)
        #expect(request.method == "POST")
        #expect(request.path == "/api/v1/desktops/agent-1/tickets")
        let body = try #require(request.body)
        #expect(try JSONDecoder().decode(DesktopTicketRequest.self, from: body).mode == .known(.view))
        #expect(await opener.openedRoute == "organization")

        let directPath = try ReadOnlyDesktopTicketPath.validate(
            "/desktop/box/agent-1/websockify?ticket=one%2Ftime",
            ticket: "one/time",
            relay: false
        )
        let socket = try ReadOnlyDesktopTicketPath.webSocketURL(
            origin: origin,
            path: directPath
        )
        #expect(socket.absoluteString == "wss://org.example/proxy/desktop/box/agent-1/websockify?ticket=one%2Ftime")
    }

    @Test("Relay desktop requests use only the vnc-ro target and the issued ticket path")
    func relayTicketRoute() throws {
        let ticket = try JSONDecoder().decode(DesktopTicket.self, from: ticketJSON())
        let request = try NetworkReadOnlyDesktopStreamOpener.relayRequest(ticket: ticket)
        #expect(request.target == .vncRO)
        #expect(request.path == "/vnc-ro/0/websockify?ticket=view-token")
        #expect(request.headers.isEmpty)
    }

    @Test("Control, mismatched, and unsafe ticket paths are refused")
    func unsafeTicketPathsAreRejected() throws {
        #expect(throws: ReadOnlyRFBError.self) {
            try ReadOnlyDesktopTicketPath.validate("/vnc/0/websockify?ticket=view-token", ticket: "view-token", relay: true)
        }
        #expect(throws: ReadOnlyRFBError.self) {
            try ReadOnlyDesktopTicketPath.validate("/vnc-ro/0/../websockify?ticket=view-token", ticket: "view-token", relay: true)
        }
        #expect(throws: ReadOnlyRFBError.self) {
            try ReadOnlyDesktopTicketPath.validate("/desktop/0/websockify?ticket=other", ticket: "view-token", relay: false)
        }
        #expect(throws: ReadOnlyRFBError.self) {
            try ReadOnlyDesktopTicketPath.webSocketURL(
                origin: URL(string: "http://org.example")!,
                path: "/desktop/0/websockify?ticket=view-token"
            )
        }
    }

    @Test("RFB handshake, fragmented Raw, CopyRect, and Tight updates emit no input events")
    func rfbFragmentsAndReadOnlyMessages() async throws {
        let decoder = ReadOnlyRFB38Decoder()
        let handshake = serverHandshake(width: 2, height: 2, name: "Demo desktop")
        var setup = RFBDecoderOutput()
        for start in stride(from: 0, to: handshake.count, by: 3) {
            let end = min(start + 3, handshake.count)
            let part = try await decoder.consume(handshake.subdata(in: start..<end))
            setup.messages += part.messages
            setup.frames += part.frames
        }
        #expect(setup.messages == [
            .version,
            .securityNone,
            .clientInit(shared: true),
            .setPixelFormat,
            .setEncodings,
            .framebufferUpdateRequest(incremental: false, x: 0, y: 0, width: 2, height: 2),
        ])

        var raw = updateHeader(rectangles: 1)
        raw.append(rectHeader(x: 0, y: 0, width: 2, height: 1, encoding: 0))
        raw.append(contentsOf: [0, 0, 255, 0, 0, 255, 0, 0])
        let rawResult = try await decoder.consume(raw)
        let rawFrame = try #require(rawResult.frames.last)
        #expect(Array(rawFrame.bgraPixels.prefix(8)) == [0, 0, 255, 255, 0, 255, 0, 255])

        var copy = updateHeader(rectangles: 1)
        copy.append(rectHeader(x: 0, y: 1, width: 2, height: 1, encoding: 1))
        copy.append(contentsOf: [0, 0, 0, 0])
        let copied = try await decoder.consume(copy)
        let copiedFrame = try #require(copied.frames.last)
        #expect(copiedFrame.bgraPixels.subdata(in: 8..<16) == copiedFrame.bgraPixels.subdata(in: 0..<8))

        var tightFill = updateHeader(rectangles: 1)
        tightFill.append(rectHeader(x: 0, y: 0, width: 2, height: 1, encoding: 7))
        tightFill.append(contentsOf: [0x80, 7, 8, 9])
        let filled = try await decoder.consume(tightFill)
        #expect(Array(try #require(filled.frames.last).bgraPixels.prefix(8)) == [9, 8, 7, 255, 9, 8, 7, 255])

        let allMessages = setup.messages + rawResult.messages + copied.messages + filled.messages
        #expect(allMessages.allSatisfy { message in
            guard let first = try? message.encoded().first else { return false }
            return ![UInt8(4), 5, 6].contains(first)
        })
    }

    @Test("Tight uncompressed basic and palette blocks omit compact lengths and use RGB pixels")
    func tightBasicFilters() async throws {
        let decoder = ReadOnlyRFB38Decoder()
        _ = try await decoder.consume(serverHandshake(width: 2, height: 1, name: "Tight"))

        var basic = updateHeader(rectangles: 1)
        basic.append(rectHeader(x: 0, y: 0, width: 1, height: 1, encoding: 7))
        basic.append(contentsOf: [0xa0, 255, 0, 0])
        let basicFrame = try #require(try await decoder.consume(basic).frames.last)
        #expect(Array(basicFrame.bgraPixels.prefix(4)) == [0, 0, 255, 255])

        var palette = updateHeader(rectangles: 1)
        palette.append(rectHeader(x: 0, y: 0, width: 2, height: 1, encoding: 7))
        palette.append(contentsOf: [0xe0, 1, 1, 255, 0, 0, 0, 255, 0, 0x40])
        let paletteFrame = try #require(try await decoder.consume(palette).frames.last)
        #expect(Array(paletteFrame.bgraPixels.prefix(8)) == [0, 0, 255, 255, 0, 255, 0, 255])
    }

    @Test("Tight basic blocks under twelve bytes are raw without a length")
    func tightShortBasicBlocks() async throws {
        let decoder = ReadOnlyRFB38Decoder()
        _ = try await decoder.consume(serverHandshake(width: 1, height: 1, name: "Short Tight"))

        var unfiltered = updateHeader(rectangles: 1)
        unfiltered.append(rectHeader(x: 0, y: 0, width: 1, height: 1, encoding: 7))
        unfiltered.append(contentsOf: [0x00, 255, 0, 0])
        let unfilteredFrame = try #require(try await decoder.consume(unfiltered).frames.last)
        #expect(Array(unfilteredFrame.bgraPixels.prefix(4)) == [0, 0, 255, 255])

        var copyFiltered = updateHeader(rectangles: 1)
        copyFiltered.append(rectHeader(x: 0, y: 0, width: 1, height: 1, encoding: 7))
        copyFiltered.append(contentsOf: [0x40, 0, 0, 255, 0])
        let copyFrame = try #require(try await decoder.consume(copyFiltered).frames.last)
        #expect(Array(copyFrame.bgraPixels.prefix(4)) == [0, 255, 0, 255])

        var paletteFiltered = updateHeader(rectangles: 1)
        paletteFiltered.append(rectHeader(x: 0, y: 0, width: 1, height: 1, encoding: 7))
        paletteFiltered.append(contentsOf: [0x50, 1, 1, 255, 0, 0, 0, 255, 0, 0x80])
        let paletteFrame = try #require(try await decoder.consume(paletteFiltered).frames.last)
        #expect(Array(paletteFrame.bgraPixels.prefix(4)) == [0, 255, 0, 255])
    }

    @Test("ServerCutText larger than 64 KiB is discarded incrementally")
    func largeServerCutTextIsDiscardedIncrementally() async throws {
        let decoder = ReadOnlyRFB38Decoder()
        _ = try await decoder.consume(serverHandshake(width: 1, height: 1, name: "Clipboard"))

        let length = 65_537
        var header = Data([3, 0, 0, 0])
        append(UInt32(length), to: &header)
        _ = try await decoder.consume(header)

        let chunk = Data(repeating: 0x41, count: 4_096)
        for _ in 0..<(length / chunk.count) {
            _ = try await decoder.consume(chunk)
        }

        var finalChunk = Data(repeating: 0x41, count: length % chunk.count)
        finalChunk.append(updateHeader(rectangles: 1))
        finalChunk.append(rectHeader(x: 0, y: 0, width: 1, height: 1, encoding: 0))
        finalChunk.append(contentsOf: [0, 0, 255, 0])
        let frame = try #require(try await decoder.consume(finalChunk).frames.last)
        #expect(frame.desktopName == "Clipboard")
        #expect(Array(frame.bgraPixels.prefix(4)) == [0, 0, 255, 255])
    }

    @Test("Tight gradient clamps the predictor to the channel range")
    func tightGradientPredictor() async throws {
        let decoder = ReadOnlyRFB38Decoder()
        _ = try await decoder.consume(serverHandshake(width: 2, height: 2, name: "Gradient"))
        var gradient = updateHeader(rectangles: 1)
        gradient.append(rectHeader(x: 0, y: 0, width: 2, height: 2, encoding: 7))
        gradient.append(contentsOf: [0xe0, 2, 100, 100, 100, 166, 166, 166, 176, 176, 176, 3, 3, 3])
        let frame = try #require(try await decoder.consume(gradient).frames.last)
        #expect(Array(frame.bgraPixels) == [
            100, 100, 100, 255, 10, 10, 10, 255,
            20, 20, 20, 255, 3, 3, 3, 255,
        ])
    }

    @Test("Tight accepts externally zlib-wrapped Z_SYNC_FLUSH stream chunks")
    func tightZlibSyncFlushGolden() async throws {
        let decoder = ReadOnlyRFB38Decoder()
        _ = try await decoder.consume(serverHandshake(width: 4, height: 1, name: "Z_SYNC_FLUSH"))

        let firstCompressed = Data([0x78, 0x9c, 0xfa, 0xcf, 0xc0, 0xc0, 0xf0, 0x1f, 0x84, 0x81, 0, 0, 0, 0, 0xff, 0xff])
        var first = updateHeader(rectangles: 1)
        first.append(rectHeader(x: 0, y: 0, width: 4, height: 1, encoding: 7))
        first.append(0x00)
        first.append(compactLength(firstCompressed.count))
        first.append(firstCompressed)
        let boundary = first.count - 5
        #expect(try await decoder.consume(Data(first.prefix(boundary))).frames.isEmpty)
        let firstFrame = try #require(try await decoder.consume(Data(first.dropFirst(boundary))).frames.last)
        #expect(Array(firstFrame.bgraPixels) == [
            0, 0, 255, 255, 0, 255, 0, 255,
            255, 0, 0, 255, 255, 255, 255, 255,
        ])

        let secondCompressed = Data([0xfa, 0xff, 0x1f, 0x4c, 0x83, 0xf9, 0, 0, 0, 0, 0xff, 0xff])
        var second = updateHeader(rectangles: 1)
        second.append(rectHeader(x: 0, y: 0, width: 4, height: 1, encoding: 7))
        second.append(0x00)
        second.append(compactLength(secondCompressed.count))
        second.append(secondCompressed)
        let secondFrame = try #require(try await decoder.consume(second).frames.last)
        #expect(Array(secondFrame.bgraPixels) == [
            0, 255, 255, 255, 255, 255, 0, 255,
            255, 0, 255, 255, 0, 0, 0, 255,
        ])
    }

    @Test("Tight JPEG rectangle decodes to BGRA pixels")
    func tightJPEGFixture() async throws {
        let decoder = ReadOnlyRFB38Decoder()
        _ = try await decoder.consume(serverHandshake(width: 1, height: 1, name: "JPEG"))
        let sourcePixels = Data([0, 0, 255, 255])
        let provider = try #require(CGDataProvider(data: sourcePixels as CFData))
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
            .union(.byteOrder32Little)
        let image = try #require(CGImage(
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let encoded = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(encoded, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))

        var update = updateHeader(rectangles: 1)
        update.append(rectHeader(x: 0, y: 0, width: 1, height: 1, encoding: 7))
        update.append(0x90)
        update.append(compactLength(encoded.length))
        update.append(encoded as Data)
        let frame = try #require(try await decoder.consume(update).frames.last)
        let pixel = Array(frame.bgraPixels.prefix(4))
        #expect(pixel[0] < 20)
        #expect(pixel[1] < 20)
        #expect(pixel[2] > 200)
        #expect(pixel[3] == 255)
    }

    @Test("RFB refuses a server that does not offer ticket-authenticated None security")
    func refusesNonTicketSecurity() async throws {
        let decoder = ReadOnlyRFB38Decoder()
        var handshake = Data("RFB 003.008\n".utf8)
        handshake.append(contentsOf: [1, 2])
        await #expect(throws: ReadOnlyRFBError.self) { try await decoder.consume(handshake) }
    }

    @Test("Viewer skips agents without a desktop and disconnects an in-flight watch")
    @MainActor
    func viewerAgentFilteringAndConnectingDisconnect() async throws {
        let noDesktopClient = ReadOnlyDesktopClient(
            transport: RecordingTransport(response: TransportResponse(statusCode: 500, headers: [:], body: Data())),
            route: .organization(origin: URL(string: "https://example.test")!)
        )
        let noDesktop = ReadOnlyDesktopViewerModel(
            client: noDesktopClient,
            agents: [ReadOnlyDesktopAgent(id: "offline", name: "Offline", hasDesktop: false)]
        )
        #expect(noDesktop.desktopAgents.isEmpty)
        #expect(noDesktop.selectedAgentID == nil)
        #expect(noDesktop.status == "No desktop available.")
        #expect(!noDesktop.shouldShowStatusLine)
        #expect(noDesktop.emptyStateTitle == "No desktop available")
        #expect(noDesktop.emptyStateGuidance == "None of the available agents currently has a desktop. Connect a desktop-capable agent to start a read-only session.")
        #expect(!noDesktop.emptyStateGuidance.localizedCaseInsensitiveContains("disabled"))
        #expect(!noDesktop.status.contains("Choose a desktop"))
        #expect(!noDesktop.status.contains("Select Watch"))
        #expect(!noDesktop.canDisconnect)
        await noDesktop.disconnect()
        #expect(noDesktop.status == "No desktop available.")
        #expect(!noDesktop.shouldShowStatusLine)
        #expect(!noDesktop.status.contains("Select Watch"))

        let noAgents = ReadOnlyDesktopViewerModel(client: noDesktopClient, agents: [])
        #expect(noAgents.selectedAgentID == nil)
        #expect(noAgents.status == "No desktop available.")
        #expect(!noAgents.shouldShowStatusLine)
        #expect(noAgents.emptyStateTitle == "No agents available")
        #expect(noAgents.emptyStateGuidance == "Connect an agent with a desktop to start a read-only session.")
        #expect(!noAgents.status.contains("Choose a desktop"))
        await noAgents.disconnect()
        #expect(!noAgents.status.contains("Select Watch"))

        let transport = DelayedDesktopTransport()
        let client = ReadOnlyDesktopClient(
            transport: transport,
            route: .organization(origin: URL(string: "https://example.test")!)
        )
        let model = ReadOnlyDesktopViewerModel(
            client: client,
            agents: [ReadOnlyDesktopAgent(id: "online", name: "Online")]
        )
        #expect(model.shouldShowStatusLine)
        #expect(model.emptyStateGuidance == "Choose a desktop and select Watch. Disconnect is available while connecting.")
        let watch = Task { await model.startWatching() }
        await transport.waitUntilCalled()
        #expect(model.isConnecting)
        #expect(model.canDisconnect)
        await model.startWatching()
        #expect(await transport.callCount() == 1)
        await model.disconnect()
        await transport.complete(TransportResponse(statusCode: 500, headers: [:], body: Data()))
        await watch.value
        #expect(!model.isConnecting)
        #expect(!model.canDisconnect)
        #expect(await transport.callCount() == 1)
    }

    @Test("A ticket completing after disconnect closes the stale stream")
    @MainActor
    func lateTicketClosesStaleSession() async {
        let transport = DelayedDesktopTransport()
        let stream = ControlledDesktopByteStream()
        let client = ReadOnlyDesktopClient(
            transport: transport,
            route: .organization(origin: URL(string: "https://example.test")!),
            streamOpener: RecordingStreamOpener(stream: stream)
        )
        let model = ReadOnlyDesktopViewerModel(client: client, agents: [ReadOnlyDesktopAgent(id: "online", name: "Online")])
        let watch = Task { await model.startWatching() }
        await transport.waitUntilCalled()
        await model.disconnect()
        await transport.complete(TransportResponse(statusCode: 200, headers: [:], body: ticketJSON()))
        await watch.value
        #expect(!model.canDisconnect)
        #expect(await stream.closeCount() == 1)
    }

    @Test("Desktop session closes the stream at EOF")
    func sessionClosesAtEOF() async {
        let stream = ControlledDesktopByteStream()
        let session = ReadOnlyDesktopSession(stream: stream)
        let reader = Task {
            do {
                for try await _ in session.frames() {}
                return false
            } catch {
                return true
            }
        }
        await stream.waitUntilReceiving()
        await stream.finish()
        #expect(!(await reader.value))
        #expect(await stream.closeCount() == 1)
    }

    @Test("Desktop session closes the stream after a receive error")
    func sessionClosesAfterReceiveError() async {
        let stream = ControlledDesktopByteStream()
        let session = ReadOnlyDesktopSession(stream: stream)
        let reader = Task {
            do {
                for try await _ in session.frames() {}
                return false
            } catch {
                return true
            }
        }
        await stream.waitUntilReceiving()
        await stream.fail()
        #expect(await reader.value)
        #expect(await stream.closeCount() == 1)
    }

    @Test("Desktop session closes the stream when its consumer is cancelled")
    func sessionClosesWhenConsumerCancels() async {
        let stream = ControlledDesktopByteStream()
        let session = ReadOnlyDesktopSession(stream: stream)
        let reader = Task {
            do {
                for try await _ in session.frames() {}
            } catch {}
        }
        await stream.waitUntilReceiving()
        reader.cancel()
        await reader.value
        #expect(await stream.closeCount() == 1)
    }

    @Test("Viewer asks again after EOF: the last frame stays, a new ticket is asked for after the wait, and a frame starts the tries again")
    @MainActor
    func viewerAsksAgainAfterEOF() async {
        await verifyViewerAsksAgain(afterError: false)
    }

    @Test("Viewer asks again after the stream fails, the same way")
    @MainActor
    func viewerAsksAgainAfterError() async {
        await verifyViewerAsksAgain(afterError: true)
    }

    @MainActor
    private func verifyViewerAsksAgain(afterError: Bool) async {
        let firstStream = ControlledDesktopByteStream()
        let reconnectStream = ControlledDesktopByteStream()
        let transport = RecordingTransport(response: TransportResponse(statusCode: 200, body: ticketJSON()))
        let opener = QueueDesktopStreamOpener(streams: [firstStream, reconnectStream])
        let client = ReadOnlyDesktopClient(
            transport: transport,
            route: .organization(origin: URL(string: "https://example.test")!),
            streamOpener: opener
        )
        let waits = HeldWaits()
        let model = ReadOnlyDesktopViewerModel(client: client, agents: [ReadOnlyDesktopAgent(id: "online", name: "Online")])
        model.reconnectWait = { _ in await waits.hold() }

        #expect(!model.canRefresh)
        await model.startWatching()
        await firstStream.waitUntilReceiving()
        #expect(model.snapshot == nil)
        #expect(!model.canRefresh)
        await firstStream.emit(frameUpdate(name: "First connection"))
        await firstStream.waitUntilReceiving()
        for _ in 0..<100 where model.snapshot == nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.snapshot?.desktopName == "First connection")
        #expect(model.canRefresh)

        if afterError {
            await firstStream.fail()
        } else {
            await firstStream.finish()
        }
        // Dropped: asked again on its own — the first try of a few — and the last frame stays
        // meanwhile; nothing is asked for until the wait is over.
        for _ in 0..<100 where model.statusState != .reconnecting(attempt: 1, tries: ReadOnlyDesktopViewerModel.reconnectTries) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.statusState == .reconnecting(attempt: 1, tries: ReadOnlyDesktopViewerModel.reconnectTries))
        #expect(model.isReconnecting && model.canDisconnect)
        // Still the one watched: its going is seen, and another chosen ends the wait.
        #expect(model.watchingAgentID == "online")
        #expect(model.snapshot?.desktopName == "First connection")
        #expect(!model.canRefresh && !model.isWatching)
        await waits.waitForHolds(1)
        #expect(transport.requests.count == 1)
        await model.requestFullRefresh()
        #expect(!model.canRefresh)

        // The wait over: a new ticket, a new stream; a frame from it starts the tries again.
        await waits.release()
        await reconnectStream.waitUntilReceiving()
        #expect(transport.requests.count == 2)
        // The last frame is still the one shown, and the new session can be asked to refresh it.
        #expect(model.snapshot?.desktopName == "First connection")
        #expect(model.canDisconnect)
        #expect(model.canRefresh)
        #expect(!model.isReconnecting)
        await reconnectStream.emit(frameUpdate(name: "Reconnected"))
        await reconnectStream.waitUntilReceiving()
        for _ in 0..<100 where model.snapshot?.desktopName != "Reconnected" {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.snapshot?.desktopName == "Reconnected")
        #expect(model.canRefresh && model.isWatching && !model.isReconnecting)
        #expect(model.status.contains("Watching"))
    }

    @Test("Viewer gives up after its tries: what became of the watch is said, and Watch is the way back")
    @MainActor
    func viewerGivesUpAfterTries() async {
        // The ticket is not to be had: the server fails, each time it is asked.
        let transport = RecordingTransport(response: TransportResponse(statusCode: 500, body: Data()))
        let client = ReadOnlyDesktopClient(
            transport: transport,
            route: .organization(origin: URL(string: "https://example.test")!),
            streamOpener: QueueDesktopStreamOpener(streams: [])
        )
        let model = ReadOnlyDesktopViewerModel(client: client, agents: [ReadOnlyDesktopAgent(id: "online", name: "Online")])
        model.reconnectWait = { _ in }

        await model.startWatching()
        for _ in 0..<2000 where model.statusState != .ticketFailed || model.isReconnecting {
            try? await Task.sleep(for: .milliseconds(2))
        }

        #expect(model.statusState == .ticketFailed)
        #expect(!model.isReconnecting && !model.canDisconnect)
        // The person's own ask, and one for each try after it.
        #expect(transport.requests.count == ReadOnlyDesktopViewerModel.reconnectTries + 1)
        #expect(model.snapshot == nil)
    }

    @Test("A stream that ends before any frame is a try too: a watch that never stood does not start the tries again")
    @MainActor
    func viewerCountsStreamsWithoutFrames() async {
        let ending = (0..<(ReadOnlyDesktopViewerModel.reconnectTries + 1)).map { _ in RecordingByteStream() }
        let transport = RecordingTransport(response: TransportResponse(statusCode: 200, body: ticketJSON()))
        let client = ReadOnlyDesktopClient(
            transport: transport,
            route: .organization(origin: URL(string: "https://example.test")!),
            streamOpener: QueueDesktopStreamOpener(streams: ending)
        )
        let model = ReadOnlyDesktopViewerModel(client: client, agents: [ReadOnlyDesktopAgent(id: "online", name: "Online")])
        model.reconnectWait = { _ in }

        await model.startWatching()
        for _ in 0..<2000 where model.statusState != .streamEnded || model.isReconnecting {
            try? await Task.sleep(for: .milliseconds(2))
        }

        #expect(model.statusState == .streamEnded)
        #expect(!model.isReconnecting)
        #expect(transport.requests.count == ReadOnlyDesktopViewerModel.reconnectTries + 1)
    }

    @Test("A refusal is the answer to the person, not a passing thing: not asked again")
    @MainActor
    func viewerDoesNotAskAgainAfterRefusal() async {
        for status in [401, 403, 404] {
            let transport = RecordingTransport(response: TransportResponse(statusCode: status, body: Data()))
            let client = ReadOnlyDesktopClient(
                transport: transport,
                route: .organization(origin: URL(string: "https://example.test")!),
                streamOpener: QueueDesktopStreamOpener(streams: [])
            )
            let model = ReadOnlyDesktopViewerModel(client: client, agents: [ReadOnlyDesktopAgent(id: "online", name: "Online")])
            model.reconnectWait = { _ in Issue.record("asked to wait for an asking-again after a refusal") }

            await model.startWatching()

            #expect(model.statusState == .ticketFailed)
            #expect(!model.isReconnecting && !model.canDisconnect)
            #expect(transport.requests.count == 1)
        }
    }

    @Test("The host's word on its own error stands: no sign-in, access removed and a final refusal are not asked again; a passing one is")
    @MainActor
    func viewerHeedsTheHost() async throws {
        let offline = URLError(.notConnectedToInternet)
        #expect(!ReadOnlyDesktopViewerModel.mayAskAgain(offline, classified: .notSignedIn))
        #expect(!ReadOnlyDesktopViewerModel.mayAskAgain(offline, classified: .accessRemoved))
        #expect(!ReadOnlyDesktopViewerModel.mayAskAgain(offline, classified: .refused(code: "api-scope-needed", message: "")))
        #expect(ReadOnlyDesktopViewerModel.mayAskAgain(offline, classified: .refused(code: "api-rate-limited", message: "")))
        // The host's own word: a refusal of its own is final even under a code that is not one of
        // the server's — a refresh answered 403 with nothing said. A bare 429 or 5xx may pass.
        #expect(!ReadOnlyDesktopViewerModel.mayAskAgain(offline, classified: .refused(code: "http-403", message: "")))
        #expect(!ReadOnlyDesktopViewerModel.mayAskAgain(offline, classified: .refused(code: "http-404", message: "")))
        #expect(!ReadOnlyDesktopViewerModel.mayAskAgain(offline, classified: .refused(code: "api-role-needed", message: "")))
        #expect(ReadOnlyDesktopViewerModel.mayAskAgain(offline, classified: .refused(code: "http-429", message: "")))
        #expect(ReadOnlyDesktopViewerModel.mayAskAgain(offline, classified: .refused(code: "http-503", message: "")))
        #expect(ReadOnlyDesktopViewerModel.mayAskAgain(offline, classified: .disconnected))
        #expect(ReadOnlyDesktopViewerModel.mayAskAgain(offline, classified: nil))
        func envelope(_ code: String) throws -> ApiErrorEnvelope {
            try JSONDecoder().decode(ApiErrorEnvelope.self, from: Data(#"{"code":"\#(code)","error":"none","requestId":"r-1"}"#.utf8))
        }
        let unavailable = try envelope("desktop-unavailable")
        let failedServer = try envelope("api-internal")
        let controlRefused = try envelope("desktop-control-refused")
        let noScope = try envelope("api-scope-needed")
        #expect(ReadOnlyDesktopViewerModel.mayAskAgain(unavailable, classified: nil))
        #expect(ReadOnlyDesktopViewerModel.mayAskAgain(failedServer, classified: nil))
        #expect(!ReadOnlyDesktopViewerModel.mayAskAgain(controlRefused, classified: nil))
        #expect(!ReadOnlyDesktopViewerModel.mayAskAgain(noScope, classified: nil))
        #expect(!ReadOnlyDesktopViewerModel.mayAskAgain(ReadOnlyRFBError("invalid_view_ticket", "No"), classified: nil))
        #expect(!ReadOnlyDesktopViewerModel.mayAskAgain(ReadOnlyRFBError("security_failed", "No"), classified: nil))
        #expect(!ReadOnlyDesktopViewerModel.mayAskAgain(ReadOnlyRFBError("unsupported_security_type", "No"), classified: nil))
        #expect(!ReadOnlyDesktopViewerModel.mayAskAgain(ReadOnlyRFBError("security_result_failed", "No"), classified: nil))
        #expect(ReadOnlyDesktopViewerModel.mayAskAgain(ReadOnlyRFBError("frame_too_large", "Passes"), classified: nil))
        #expect(ReadOnlyDesktopViewerModel.mayAskAgain(ReadOnlyRFBError("ticket_request_failed", "No", status: 503), classified: nil))
        #expect(!ReadOnlyDesktopViewerModel.mayAskAgain(ReadOnlyRFBError("ticket_request_failed", "No", status: 403), classified: nil))
        // What an error is does not turn on the status it came with.
        #expect(ReadOnlyRFBError("ticket_request_failed", "No", status: 503) == ReadOnlyRFBError("ticket_request_failed", "No"))

        // Through the model: the server's answer passes (503), but the host's word is the person's
        // answer — not signed in, or a refusal of its own — said at once, and not asked again.
        let answers: [ReadOnlyDesktopAgentsFlow.Problem] = [
            .notSignedIn,
            .refused(code: "http-403", message: ""),
            .refused(code: "api-role-needed", message: ""),
        ]
        for answer in answers {
            let transport = RecordingTransport(response: TransportResponse(statusCode: 503, body: Data()))
            let client = ReadOnlyDesktopClient(
                transport: transport,
                route: .organization(origin: URL(string: "https://example.test")!),
                streamOpener: QueueDesktopStreamOpener(streams: [])
            )
            let model = ReadOnlyDesktopViewerModel(
                client: client, agents: [ReadOnlyDesktopAgent(id: "online", name: "Online")], classifyError: { _ in answer }
            )
            model.reconnectWait = { _ in Issue.record("asked to wait for an asking-again") }
            await model.startWatching()

            #expect(model.statusState == .ticketFailed)
            #expect(!model.isReconnecting)
            #expect(transport.requests.count == 1)
        }
    }

    @Test("The person's Disconnect during the wait stops the asking-again: nothing more is asked for")
    @MainActor
    func viewerStopsAskingAgainWhenDisconnected() async {
        let firstStream = ControlledDesktopByteStream()
        let transport = RecordingTransport(response: TransportResponse(statusCode: 200, body: ticketJSON()))
        let client = ReadOnlyDesktopClient(
            transport: transport,
            route: .organization(origin: URL(string: "https://example.test")!),
            streamOpener: QueueDesktopStreamOpener(streams: [firstStream])
        )
        let waits = HeldWaits()
        let model = ReadOnlyDesktopViewerModel(client: client, agents: [ReadOnlyDesktopAgent(id: "online", name: "Online")])
        model.reconnectWait = { _ in await waits.hold() }

        await model.startWatching()
        await firstStream.waitUntilReceiving()
        await firstStream.finish()
        for _ in 0..<100 where model.statusState != .reconnecting(attempt: 1, tries: ReadOnlyDesktopViewerModel.reconnectTries) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.isReconnecting)

        await model.disconnect()

        #expect(model.statusState == .disconnected)
        #expect(!model.isReconnecting && !model.canDisconnect)
        #expect(model.snapshot == nil)
        // The wait let go afterwards: a stopped asking-again asks for nothing.
        await waits.release()
        for _ in 0..<200 { await Task.yield() }
        #expect(transport.requests.count == 1)
        #expect(model.statusState == .disconnected)
    }

    @Test("Another desktop chosen while an asking-again waits: that watch is over — nothing is asked for the one chosen, and the frame goes")
    @MainActor
    func viewerEndsAsksAgainWhenAnotherDesktopIsChosen() async {
        let firstStream = ControlledDesktopByteStream()
        let secondStream = ControlledDesktopByteStream()
        let transport = RecordingTransport(response: TransportResponse(statusCode: 200, body: ticketJSON()))
        let client = ReadOnlyDesktopClient(
            transport: transport,
            route: .organization(origin: URL(string: "https://example.test")!),
            streamOpener: QueueDesktopStreamOpener(streams: [firstStream, secondStream])
        )
        let waits = HeldWaits()
        let model = ReadOnlyDesktopViewerModel(
            client: client,
            agents: [ReadOnlyDesktopAgent(id: "ada", name: "Ada"), ReadOnlyDesktopAgent(id: "grace", name: "Grace")]
        )
        model.reconnectWait = { _ in await waits.hold() }

        #expect(model.selectedAgentID == "ada")
        await model.startWatching()
        await firstStream.waitUntilReceiving()
        await firstStream.emit(frameUpdate(name: "Ada's desktop"))
        await firstStream.waitUntilReceiving()
        for _ in 0..<100 where model.snapshot == nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
        await firstStream.finish()
        for _ in 0..<100 where model.statusState != .reconnecting(attempt: 1, tries: ReadOnlyDesktopViewerModel.reconnectTries) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.isReconnecting && model.watchingAgentID == "ada")

        model.selectedAgentID = "grace"

        #expect(!model.isReconnecting && !model.canDisconnect)
        #expect(model.snapshot == nil)
        #expect(model.statusState == .chooseDesktop)
        #expect(model.watchingAgentID == nil)
        // The wait let go afterwards: nothing is asked for Grace on Ada's behalf.
        await waits.release()
        for _ in 0..<200 { await Task.yield() }
        #expect(transport.requests.count == 1)
        #expect(model.statusState == .chooseDesktop)

        // Grace's desktop is watched when the person asks for it, and by name.
        await model.startWatching()
        await secondStream.waitUntilReceiving()
        #expect(transport.requests.last?.path == "/api/v1/desktops/grace/tickets")
        #expect(model.watchingAgentID == "grace")
    }

    @Test("The watched desktop gone while an asking-again waits: the watch ends as a disconnect does, and the frame goes")
    @MainActor
    func viewerEndsAsksAgainWhenTheWatchedDesktopGoes() async {
        // Another desktop left, and none left.
        let cases: [([ReadOnlyDesktopAgent], ReadOnlyDesktopViewerModel.Status)] = [
            ([ReadOnlyDesktopAgent(id: "grace", name: "Grace")], .disconnected),
            ([], .noDesktopAvailable),
        ]
        for (left, status) in cases {
            let firstStream = ControlledDesktopByteStream()
            let transport = RecordingTransport(response: TransportResponse(statusCode: 200, body: ticketJSON()))
            let client = ReadOnlyDesktopClient(
                transport: transport,
                route: .organization(origin: URL(string: "https://example.test")!),
                streamOpener: QueueDesktopStreamOpener(streams: [firstStream])
            )
            let waits = HeldWaits()
            let model = ReadOnlyDesktopViewerModel(
                client: client,
                agents: [ReadOnlyDesktopAgent(id: "ada", name: "Ada"), ReadOnlyDesktopAgent(id: "grace", name: "Grace")]
            )
            model.reconnectWait = { _ in await waits.hold() }

            await model.startWatching()
            await firstStream.waitUntilReceiving()
            await firstStream.finish()
            for _ in 0..<100 where model.statusState != .reconnecting(attempt: 1, tries: ReadOnlyDesktopViewerModel.reconnectTries) {
                try? await Task.sleep(for: .milliseconds(5))
            }
            #expect(model.isReconnecting)

            await model.updateAgents(left)

            #expect(!model.isReconnecting && !model.canDisconnect)
            #expect(model.snapshot == nil)
            #expect(model.statusState == status)
            #expect(model.selectedAgentID == left.first?.id && model.watchingAgentID == nil)
            // The wait let go afterwards: nothing is asked for another on Ada's behalf.
            await waits.release()
            for _ in 0..<200 { await Task.yield() }
            #expect(transport.requests.count == 1)
            #expect(model.statusState == status)
        }
    }

    @Test("A security handshake the server refuses is an answer, not a passing thing: the watch ends at once")
    @MainActor
    func viewerDoesNotAskAgainAfterASecurityRejection() async {
        let stream = ControlledDesktopByteStream()
        let transport = RecordingTransport(response: TransportResponse(statusCode: 200, body: ticketJSON()))
        let client = ReadOnlyDesktopClient(
            transport: transport,
            route: .organization(origin: URL(string: "https://example.test")!),
            streamOpener: QueueDesktopStreamOpener(streams: [stream])
        )
        let model = ReadOnlyDesktopViewerModel(client: client, agents: [ReadOnlyDesktopAgent(id: "ada", name: "Ada")])
        model.reconnectWait = { _ in Issue.record("asked to wait for an asking-again after a security rejection") }

        await model.startWatching()
        await stream.waitUntilReceiving()
        // The server's security handshake: no security offered, and why.
        var refusal = Data("RFB 003.008\n".utf8)
        refusal.append(contentsOf: [0, 0, 0, 0, 3])
        refusal.append(contentsOf: Array("bad".utf8))
        await stream.emit(refusal)
        for _ in 0..<200 where model.statusState != .streamFailed {
            try? await Task.sleep(for: .milliseconds(2))
        }

        #expect(model.statusState == .streamFailed)
        #expect(!model.isReconnecting && !model.canDisconnect)
        #expect(model.snapshot == nil && model.watchingAgentID == nil)
        // The person's ask only: no ticket for an asking-again.
        #expect(transport.requests.count == 1)
    }

    @Test("Agents flow loads paginated /api/v1/agents, filters desktop-capable agents, and guards cursor loops")
    @MainActor
    func agentsFlowPaginationAndFiltering() async throws {
        let page1 = AgentPage(
            items: [
                Agent(id: "ag-1", name: "Builder", boxId: "box-1", boxName: "Main", teams: [], status: .known(.working), isHome: true, hasDesktop: true),
                Agent(id: "ag-2", name: "TextOnly", boxId: "box-1", boxName: "Main", teams: [], status: .known(.idle), isHome: false, hasDesktop: false),
            ],
            nextCursor: "cursor+page/2"
        )
        let page2 = AgentPage(
            items: [
                Agent(id: "ag-2", name: "TextOnly", boxId: "box-1", boxName: "Main", teams: [], status: .known(.idle), isHome: false, hasDesktop: false),
                Agent(id: "ag-3", name: "Browser", boxId: "box-1", boxName: "Main", teams: [], status: .known(.idle), isHome: false, hasDesktop: true),
                Agent(id: "ag-4", name: "Unknown", boxId: "box-1", boxName: "Main", teams: [], status: .known(.idle), isHome: false, hasDesktop: nil),
            ],
            // Server repeats its own cursor — flow must stop instead of looping.
            nextCursor: "cursor+page/2"
        )
        let encoder = JSONEncoder()
        let transport = ScriptedDesktopTransport(responses: [
            TransportResponse(statusCode: 200, body: try encoder.encode(page1)),
            TransportResponse(statusCode: 200, body: try encoder.encode(page2)),
        ])
        let client = ReadOnlyDesktopClient(
            transport: transport,
            route: .organization(origin: URL(string: "https://org.example")!)
        )
        let flow = ReadOnlyDesktopAgentsFlow(client: client, transportProvider: { transport })

        await flow.load()
        #expect(flow.phase == .ready)
        #expect(flow.agents.map(\.id) == ["ag-1", "ag-2", "ag-3", "ag-4"])
        #expect(flow.desktopAgents == [
            ReadOnlyDesktopAgent(id: "ag-1", name: "Builder", hasDesktop: true),
            ReadOnlyDesktopAgent(id: "ag-3", name: "Browser", hasDesktop: true),
        ])
        #expect(transport.requests.count == 2)
        #expect(transport.requests[0].path == "/api/v1/agents?limit=100")
        #expect(transport.requests[1].path == "/api/v1/agents?limit=100&cursor=cursor%2Bpage%2F2")
        #expect(!flow.isLoading)

        // Reaching maxPages while distinct pages still remain must report incomplete loading instead of publishing a truncated list as .ready.
        let truncatedTransport = ScriptedDesktopTransport(responses: [
            TransportResponse(statusCode: 200, body: try encoder.encode(AgentPage(items: page1.items, nextCursor: "c-2"))),
            TransportResponse(statusCode: 200, body: try encoder.encode(AgentPage(items: page2.items, nextCursor: "c-3"))),
        ])
        let boundedFlow = ReadOnlyDesktopAgentsFlow(
            client: client,
            transportProvider: { truncatedTransport },
            maxPages: 2
        )
        await boundedFlow.load()
        #expect(boundedFlow.phase == .failed(.unexpected))
        #expect(boundedFlow.agents.isEmpty)
    }

    @Test("Agents flow classifies access-removed, offline, disconnected, and custom errors")
    @MainActor
    func agentsFlowErrorHandling() async throws {
        let page = AgentPage(
            items: [
                Agent(id: "ag-1", name: "Builder", boxId: "box-1", boxName: "Main", teams: [], status: .known(.idle), isHome: true, hasDesktop: true),
            ],
            nextCursor: nil
        )
        let accessRemovedBody = try JSONEncoder().encode(
            ApiErrorEnvelope(code: "access-removed", error: "Removed")
        )
        let transport = ScriptedDesktopTransport(responses: [
            TransportResponse(statusCode: 200, body: try JSONEncoder().encode(page)),
            TransportResponse(statusCode: 401, body: accessRemovedBody),
        ])
        let client = ReadOnlyDesktopClient(
            transport: transport,
            route: .organization(origin: URL(string: "https://org.example")!)
        )
        let flow = ReadOnlyDesktopAgentsFlow(client: client, transportProvider: { transport })

        await flow.load()
        #expect(flow.phase == .ready)
        #expect(flow.desktopAgents.count == 1)

        // 401 access-removed must clear cached agents so revoked installation data does not linger.
        await flow.load()
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.agents.isEmpty)

        let offlineFlow = ReadOnlyDesktopAgentsFlow(
            client: client,
            transportProvider: { throw URLError(.notConnectedToInternet) }
        )
        await offlineFlow.load()
        #expect(offlineFlow.phase == .failed(.offline))

        let disconnectedFlow = ReadOnlyDesktopAgentsFlow(
            client: client,
            transportProvider: { throw RelayMuxError.muxClosed }
        )
        await disconnectedFlow.load()
        #expect(disconnectedFlow.phase == .failed(.disconnected))

        let customFlow = ReadOnlyDesktopAgentsFlow(
            client: client,
            transportProvider: { throw ControlledDesktopStreamError.failed },
            classifyError: { error in
                (error as? ControlledDesktopStreamError) == .failed ? .notSignedIn : nil
            }
        )
        await customFlow.load()
        #expect(customFlow.phase == .failed(.notSignedIn))
    }

    @Test("Personal relay route resolves its live RelayMux provider and validates /vnc-ro/ ticket path")
    func personalRelayRouteUsesProviderAndReadOnlyTicket() async throws {
        let transport = RecordingTransport(response: TransportResponse(statusCode: 200, body: ticketJSON()))
        let stream = RecordingByteStream()
        let opener = RecordingStreamOpener(stream: stream)
        let client = ReadOnlyDesktopClient(
            transport: transport,
            route: .personalRelay { throw RelayMuxError.muxClosed },
            streamOpener: opener
        )

        _ = try await client.connect(agentID: "agent-1")
        #expect(await opener.openedRoute == "personal")
        #expect(transport.requests.first?.path == "/api/v1/desktops/agent-1/tickets")

        // Real NetworkReadOnlyDesktopStreamOpener invokes the personalRelay provider when opening the stream.
        let realClient = ReadOnlyDesktopClient(
            transport: transport,
            route: .personalRelay { throw RelayMuxError.muxClosed }
        )
        await #expect(throws: RelayMuxError.muxClosed) {
            _ = try await realClient.connect(agentID: "agent-1")
        }
    }

    @Test("Viewer statusState, updateAgents, and custom localized copy follow desktop availability")
    @MainActor
    func viewerStatusEnumUpdateAgentsAndCopy() async {
        let stream = ControlledDesktopByteStream()
        let transport = RecordingTransport(response: TransportResponse(statusCode: 200, body: ticketJSON()))
        let opener = QueueDesktopStreamOpener(streams: [stream])
        let client = ReadOnlyDesktopClient(
            transport: transport,
            route: .organization(origin: URL(string: "https://example.test")!),
            streamOpener: opener
        )
        let model = ReadOnlyDesktopViewerModel(
            client: client,
            agents: [ReadOnlyDesktopAgent(id: "ag-1", name: "Builder", hasDesktop: true)]
        )
        #expect(model.statusState == .chooseDesktop)
        #expect(model.emptyState == .readyToWatch)

        await model.startWatching()
        await stream.waitUntilReceiving()
        #expect(model.statusState == .connecting)
        await stream.emit(frameUpdate(name: "Box Desktop"))
        await stream.waitUntilReceiving()
        for _ in 0..<100 where model.snapshot == nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.statusState == .watching(desktopName: "Box Desktop", frameNumber: 1))

        // Refreshing agents while the watched agent still has a desktop keeps the live stream open.
        await model.updateAgents([
            ReadOnlyDesktopAgent(id: "ag-1", name: "Builder", hasDesktop: true),
            ReadOnlyDesktopAgent(id: "ag-2", name: "Designer", hasDesktop: true),
        ])
        #expect(model.canDisconnect)
        #expect(model.selectedAgentID == "ag-1")
        #expect(await stream.closeCount() == 0)

        // When the watched agent loses its desktop, the viewer disconnects cleanly and selects the remaining desktop.
        await model.updateAgents([
            ReadOnlyDesktopAgent(id: "ag-1", name: "Builder", hasDesktop: false),
            ReadOnlyDesktopAgent(id: "ag-2", name: "Designer", hasDesktop: true),
        ])
        #expect(!model.canDisconnect)
        #expect(model.snapshot == nil)
        #expect(model.selectedAgentID == "ag-2")
        #expect(model.statusState == .disconnected)
        #expect(await stream.closeCount() == 1)

        // Dropping all desktop agents switches to noDesktopAvailable / noDesktop.
        await model.updateAgents([ReadOnlyDesktopAgent(id: "ag-1", name: "Builder", hasDesktop: false)])
        #expect(model.selectedAgentID == nil)
        #expect(model.statusState == .noDesktopAvailable)
        #expect(model.emptyState == .noDesktop)

        let customCopy = ReadOnlyDesktopViewerCopy(
            simulatedTitle: "模拟",
            liveTitle: "实时桌面",
            agentPickerLabel: "智能体",
            watchButton: "观看",
            connectingButton: "连接中…",
            refreshButton: "刷新",
            disconnectButton: "断开",
            resetViewButton: "重置视图",
            canvasAccessibilityLabel: "只读桌面",
            frameCaption: { "\($0) · \($1)×\($2)" },
            statusText: { _ in "中文状态" },
            emptyStateTitle: { _ in "无画面" },
            emptyStateGuidance: { _ in "请选择桌面" }
        )
        _ = ReadOnlyDesktopViewerScreen(client: client, agents: model.agents, copy: customCopy)
        #expect(customCopy.statusText(.chooseDesktop) == "中文状态")
        #expect(customCopy.emptyStateTitle(.noDesktop) == "无画面")
    }

    @Test("A slow disconnect closing an old stream does not wipe a newer watch's frame or status")
    @MainActor
    func staleDisconnectDoesNotClearNewerWatch() async {
        let slowClosing = SlowClosingDesktopByteStream()
        let freshStream = ControlledDesktopByteStream()
        let transport = RecordingTransport(response: TransportResponse(statusCode: 200, body: ticketJSON()))
        let opener = QueueDesktopStreamOpener(streams: [slowClosing, freshStream])
        let client = ReadOnlyDesktopClient(
            transport: transport,
            route: .organization(origin: URL(string: "https://example.test")!),
            streamOpener: opener
        )
        let model = ReadOnlyDesktopViewerModel(
            client: client,
            agents: [
                ReadOnlyDesktopAgent(id: "ag-1", name: "First", hasDesktop: true),
                ReadOnlyDesktopAgent(id: "ag-2", name: "Second", hasDesktop: true),
            ]
        )

        await model.startWatching()
        await slowClosing.waitUntilReceiving()

        // Disconnect suspends inside slowClosing.close().
        let disconnecting = Task { await model.disconnect() }
        await slowClosing.waitUntilClosing()

        // While the old stream is still closing, the user switches to ag-2 and receives a live frame.
        model.selectedAgentID = "ag-2"
        await model.startWatching()
        await freshStream.waitUntilReceiving()
        await freshStream.emit(frameUpdate(name: "Second Desktop"))
        await freshStream.waitUntilReceiving()
        for _ in 0..<100 where model.snapshot == nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.snapshot?.desktopName == "Second Desktop")

        // Now let the older disconnect finish closing the old stream.
        await slowClosing.finishClose()
        await disconnecting.value
        #expect(model.snapshot?.desktopName == "Second Desktop")
        #expect(model.statusState == .watching(desktopName: "Second Desktop", frameNumber: 1))
        await model.disconnect()
    }

    private func frameUpdate(name: String) -> Data {
        var data = serverHandshake(width: 1, height: 1, name: name)
        data.append(updateHeader(rectangles: 1))
        data.append(rectHeader(x: 0, y: 0, width: 1, height: 1, encoding: 0))
        data.append(contentsOf: [0, 0, 255, 0])
        return data
    }

    private func ticketJSON(mode: String = "view") -> Data {
        Data("""
        {"ticket":"view-token","path":"/desktop/box/agent-1/websockify?ticket=view-token","relayPath":"/vnc-ro/0/websockify?ticket=view-token","mode":"\(mode)","expiresInSeconds":60,"expiresAt":"2030-01-01T00:00:00Z"}
        """.utf8)
    }

    private func serverHandshake(width: Int, height: Int, name: String) -> Data {
        var data = Data("RFB 003.008\n".utf8)
        data.append(contentsOf: [1, 1, 0, 0, 0, 0])
        append(UInt16(width), to: &data)
        append(UInt16(height), to: &data)
        data.append(Data(repeating: 0, count: 16))
        append(UInt32(name.utf8.count), to: &data)
        data.append(contentsOf: name.utf8)
        return data
    }

    private func updateHeader(rectangles: Int) -> Data {
        var data = Data([0, 0])
        append(UInt16(rectangles), to: &data)
        return data
    }

    private func rectHeader(x: Int, y: Int, width: Int, height: Int, encoding: Int32) -> Data {
        var data = Data()
        append(UInt16(x), to: &data)
        append(UInt16(y), to: &data)
        append(UInt16(width), to: &data)
        append(UInt16(height), to: &data)
        var encoded = encoding.bigEndian
        withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
        return data
    }

    private func append(_ value: UInt16, to data: inout Data) {
        var encoded = value.bigEndian
        withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
    }

    private func append(_ value: UInt32, to data: inout Data) {
        var encoded = value.bigEndian
        withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
    }

    private func compactLength(_ value: Int) -> Data {
        if value < 128 { return Data([UInt8(value)]) }
        if value < 16_384 { return Data([UInt8((value & 0x7f) | 0x80), UInt8(value >> 7)]) }
        return Data([UInt8((value & 0x7f) | 0x80), UInt8(((value >> 7) & 0x7f) | 0x80), UInt8(value >> 14)])
    }

}

private actor DelayedDesktopTransport: APITransport {
    private var calls = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var responseContinuation: CheckedContinuation<TransportResponse, Never>?

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        calls += 1
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
        return await withCheckedContinuation { responseContinuation = $0 }
    }

    func waitUntilCalled() async {
        if calls > 0 { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func complete(_ response: TransportResponse) {
        responseContinuation?.resume(returning: response)
        responseContinuation = nil
    }

    func callCount() -> Int { calls }
}

private actor QueueDesktopStreamOpener: ReadOnlyDesktopStreamOpening {
    private var streams: [any ReadOnlyDesktopByteStream]

    init(streams: [any ReadOnlyDesktopByteStream]) {
        self.streams = streams
    }

    func open(ticket: DesktopTicket, route: ReadOnlyDesktopRoute) async throws -> any ReadOnlyDesktopByteStream {
        guard !streams.isEmpty else { throw ControlledDesktopStreamError.failed }
        return streams.removeFirst()
    }
}

/// Holds every wait a viewer makes before asking again, until the test opens it.
private actor HeldWaits {
    private var held: [CheckedContinuation<Void, Never>] = []
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var opened = false
    private var came = 0

    func hold() async {
        came += 1
        arrivalWaiters.forEach { $0.resume() }
        arrivalWaiters.removeAll()
        if opened { return }
        await withCheckedContinuation { held.append($0) }
    }

    /// Waits until `count` waits have come to be held.
    func waitForHolds(_ count: Int) async {
        if came >= count { return }
        await withCheckedContinuation { arrivalWaiters.append($0) }
    }

    /// Opens it: every wait held now, and every one after, is over at once.
    func release() {
        opened = true
        held.forEach { $0.resume() }
        held = []
    }
}

private enum ControlledDesktopStreamError: Error {
    case failed
}

private actor ControlledDesktopByteStream: ReadOnlyDesktopByteStream {
    private var receiver: CheckedContinuation<Data?, Error>?
    private var receiveWaiters: [CheckedContinuation<Void, Never>] = []
    private var pendingChunks: [Data] = []
    private var ended = false
    private var closed = false
    private var closes = 0

    func send(_ message: ReadOnlyRFBClientMessage) async throws {}

    func receive() async throws -> Data? {
        if closed { return nil }
        if !pendingChunks.isEmpty { return pendingChunks.removeFirst() }
        if ended { return nil }
        return try await withCheckedThrowingContinuation { continuation in
            receiver = continuation
            let pending = receiveWaiters
            receiveWaiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    func close() async {
        closes += 1
        closed = true
        receiver?.resume(returning: nil)
        receiver = nil
    }

    func finish() {
        ended = true
        if pendingChunks.isEmpty {
            receiver?.resume(returning: nil)
            receiver = nil
        }
    }

    func fail() {
        ended = true
        pendingChunks.removeAll()
        receiver?.resume(throwing: ControlledDesktopStreamError.failed)
        receiver = nil
    }

    func emit(_ chunk: Data) {
        guard !ended, !closed else { return }
        if let receiver {
            receiver.resume(returning: chunk)
            self.receiver = nil
        } else {
            pendingChunks.append(chunk)
        }
    }

    func waitUntilReceiving() async {
        if receiver != nil { return }
        await withCheckedContinuation { receiveWaiters.append($0) }
    }

    func closeCount() -> Int { closes }
}

private final class RecordingTransport: APITransport, @unchecked Sendable {
    private let lock = NSLock()
    private let response: TransportResponse
    private var recorded: [TransportRequest] = []

    init(response: TransportResponse) { self.response = response }

    var requests: [TransportRequest] { lock.withLock { recorded } }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        lock.withLock { recorded.append(request) }
        return response
    }
}

private actor RecordingByteStream: ReadOnlyDesktopByteStream {
    private(set) var sent: [ReadOnlyRFBClientMessage] = []

    func send(_ message: ReadOnlyRFBClientMessage) async throws { sent.append(message) }
    func receive() async throws -> Data? { nil }
    func close() async {}
}

private actor SlowClosingDesktopByteStream: ReadOnlyDesktopByteStream {
    private var receiver: CheckedContinuation<Data?, Error>?
    private var receiveWaiters: [CheckedContinuation<Void, Never>] = []
    private var closingWaiters: [CheckedContinuation<Void, Never>] = []
    private var closeRelease: CheckedContinuation<Void, Never>?
    private var isClosing = false
    private var closed = false

    func send(_ message: ReadOnlyRFBClientMessage) async throws {}

    func receive() async throws -> Data? {
        if closed || isClosing { return nil }
        return try await withCheckedThrowingContinuation { continuation in
            receiver = continuation
            let pending = receiveWaiters
            receiveWaiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    func close() async {
        guard !isClosing else { return }
        isClosing = true
        receiver?.resume(returning: nil)
        receiver = nil
        let pending = closingWaiters
        closingWaiters.removeAll()
        pending.forEach { $0.resume() }
        await withCheckedContinuation { closeRelease = $0 }
        closed = true
    }

    func waitUntilReceiving() async {
        if receiver != nil { return }
        await withCheckedContinuation { receiveWaiters.append($0) }
    }

    func waitUntilClosing() async {
        if isClosing { return }
        await withCheckedContinuation { closingWaiters.append($0) }
    }

    func finishClose() {
        closeRelease?.resume()
        closeRelease = nil
    }
}

private final class ScriptedDesktopTransport: APITransport, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [TransportResponse]
    private var recorded: [TransportRequest] = []

    init(responses: [TransportResponse]) { queue = responses }

    var requests: [TransportRequest] { lock.withLock { recorded } }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        lock.withLock {
            recorded.append(request)
            guard !queue.isEmpty else {
                return TransportResponse(statusCode: 500, body: Data())
            }
            return queue.removeFirst()
        }
    }
}

private actor RecordingStreamOpener: ReadOnlyDesktopStreamOpening {
    private let stream: any ReadOnlyDesktopByteStream
    private(set) var openedRoute: String?

    init(stream: any ReadOnlyDesktopByteStream) { self.stream = stream }

    func open(ticket: DesktopTicket, route: ReadOnlyDesktopRoute) async throws -> any ReadOnlyDesktopByteStream {
        switch route {
        case .organization: openedRoute = "organization"
        case .personal, .personalRelay: openedRoute = "personal"
        }
        return stream
    }
}
