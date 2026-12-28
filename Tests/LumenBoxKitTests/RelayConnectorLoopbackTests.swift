import Foundation
import Testing
@testable import LumenBoxRelay
@testable import LumenBoxTransport

private final class Notices: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [HostSleepingNotice] = []

    func append(_ notice: HostSleepingNotice) {
        lock.withLock { items.append(notice) }
    }

    var all: [HostSleepingNotice] {
        lock.withLock { items }
    }
}

/// A rendezvous for the probes of one test: each probe that arrives waits for all the others,
/// so whether they were in flight at the same time is seen from what happened, not from the
/// clock (`INV-2633`). A probe that never meets the others gives up after `limit`, so a connector
/// that ran them one after another fails the test instead of hanging it.
private actor ProbeRendezvous {
    private let expected: Int
    private var arrived = 0
    private var waiting: [Int: CheckedContinuation<Void, Never>] = [:]
    private var nextWaiting = 0
    /// Whether every probe was in flight at one moment: the last to arrive found all the others
    /// still waiting for it.
    private(set) var met = false

    init(expected: Int) {
        self.expected = expected
    }

    func arriveAndWait(limit: Duration) async {
        arrived += 1
        if arrived >= expected {
            met = waiting.count == expected - 1
            let released = waiting
            waiting = [:]
            released.values.forEach { $0.resume() }
            return
        }
        let id = nextWaiting
        nextWaiting += 1
        await withCheckedContinuation { continuation in
            waiting[id] = continuation
            Task {
                try? await Task.sleep(for: limit)
                giveUp(id)
            }
        }
    }

    private func giveUp(_ id: Int) {
        waiting.removeValue(forKey: id)?.resume()
    }
}

@Suite("WebSocket Noise_IK connector over a loopback relay and host", .timeLimit(.minutes(1)))
struct RelayConnectorLoopbackTests {
    /// Session for loopback sockets: proxies are disabled so the tests never wait on the host
    /// machine's system proxy configuration.
    private func loopbackSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.connectionProxyDictionary = [:]
        return configuration
    }

    /// Builds a `lumenbox://pair#…` offer the way the Mac app renders its QR code.
    private func pairingOffer(hostPublicKey: Data, relay: URL, route: String, secret: Data, direct: [URL]) throws -> ParsedPairingOffer {
        var fragment = URLComponents()
        fragment.queryItems = [
            .init(name: "hostPub", value: hostPublicKey.base64URLEncodedString()),
            .init(name: "relay", value: relay.absoluteString),
            .init(name: "route", value: route),
            .init(name: "pairSecret", value: secret.base64URLEncodedString()),
            .init(name: "direct", value: direct.map(\.absoluteString).joined(separator: ",")),
        ]
        return try ParsedPairingOffer.parse("lumenbox://pair#" + (fragment.percentEncodedQuery ?? ""))
    }

    private func waitFor(_ condition: @autoclosure () -> Bool) async throws {
        for _ in 0..<300 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func isTruncation(_ error: Error) -> Bool {
        if case RelayMuxError.streamTruncated = error { return true }
        return false
    }

    @Test("QR pairing prefers a reachable direct path, Noise_IK falls back to the relay, a gated download never blocks POST /stop, and truncation is reported")
    func loopbackEndToEnd() async throws {
        let slowGate = Gate()
        let downloadStarted = Gate()
        let neverStarted = Gate()
        let downloadDone = Counter()
        let stopCalls = Counter()
        let host = try LoopbackRelayHost(
            initialWindowBytes: 16 * 1024,
            handlers: RelayMux.HostHandlers(
                onHttpRequest: { request, context in
                    switch (request.method, request.path) {
                    case ("POST", "/api/v1/conversations/c1/stop"):
                        stopCalls.increment()
                        let body = #"{"stopped":true,"by":"\#(context.deviceId ?? "")"}"#
                        return HostHttpResponse(status: 200, headers: ["content-type": "application/json"], body: .buffered(Data(body.utf8)))
                    case ("GET", "/api/v1/deliverables/big"):
                        downloadStarted.open()
                        return HostHttpResponse(
                            status: 200,
                            headers: ["content-type": "application/octet-stream"],
                            body: .streamed(
                                AsyncThrowingStream { continuation in
                                    continuation.yield(Data(repeating: 0xaa, count: 24 * 1024))
                                    Task {
                                        await slowGate.wait()
                                        continuation.yield(Data(repeating: 0xbb, count: 24 * 1024))
                                        continuation.finish()
                                    }
                                }
                            )
                        )
                    case ("GET", "/api/v1/deliverables/never"):
                        neverStarted.open()
                        return HostHttpResponse(status: 200, body: .streamed(AsyncThrowingStream { _ in }))
                    case ("GET", "/api/v1/echo"):
                        let headers = request.headers.keys.sorted().map { "\($0)=\(request.headers[$0] ?? "")" }.joined(separator: ",")
                        return HostHttpResponse(status: 200, body: .buffered(Data(headers.utf8)))
                    default:
                        return HostHttpResponse(status: 404)
                    }
                },
                onOpenStream: { request, stream, _ in
                    guard request.target == .vncRO else {
                        await stream.close()
                        return
                    }
                    try await stream.send(Data("RFB 003.008\n".utf8))
                    await stream.close()
                }
            )
        )
        try await host.start()
        defer { Task { await host.stop() } }

        let relayURLValue = await host.relayURL
        let directURLValue = await host.directURL
        let relayURL = try #require(relayURLValue)
        let directURL = try #require(directURLValue)
        let hostPublicKey = host.hostKeypair.publicKey
        let connector = WebSocketRelayConnector(
            makeSessionConfiguration: loopbackSessionConfiguration,
            initialWindowBytes: 16 * 1024,
            // Under the suite's parallel load the loopback probe can take longer than a second,
            // and a probe that times out is a path not taken: the test would read it as a relay.
            probeTimeout: 3,
            handshakeTimeout: 10
        )
        let phone = try X25519Keypair.generate()

        // 1. mDNS-style discovery feeds the direct candidates, and pairing takes the direct path.
        var discovered: [URL] = []
        for await url in StaticLanDiscovery(urls: [directURL]).discoverDirectURLs() {
            discovered.append(url)
        }
        let secret = Data(repeating: 0x5a, count: 32)
        let offer = try pairingOffer(hostPublicKey: hostPublicKey, relay: relayURL, route: "host_loopback", secret: secret, direct: discovered)
        let pairing = try await connector.pair(offer: offer, deviceKeypair: phone, deviceName: "Loopback iPhone")
        #expect(
            pairing == PairingResult(deviceId: "dev_1", connId: "conn_dev_1", scopes: ["agents:read", "work:decide"], path: .direct)
        )
        let registered = await host.registeredDevices()
        #expect(registered == [LoopbackRegisteredDevice(deviceId: "dev_1", publicKey: phone.publicKey, deviceName: "Loopback iPhone", platform: "ios")])

        // The QR offer is one-time: replaying the consumed secret is refused by the host.
        do {
            _ = try await connector.pair(offer: offer, deviceKeypair: X25519Keypair.generate(), deviceName: "Attacker")
            Issue.record("Replaying a consumed QR offer must be refused")
        } catch let error as RelayConnectorError {
            #expect(error.isHostRefusal)
        }

        // 2. With the direct path unreachable, Noise_IK reconnects seamlessly through the relay.
        let notices = Notices()
        let unreachable = try #require(URL(string: "ws://127.0.0.1:1/direct"))
        let endpoint = RelayEndpoint(
            hostPublicKey: hostPublicKey,
            deviceKeypair: phone,
            relayURL: relayURL,
            routeId: "host_loopback",
            directURLs: [unreachable]
        )
        let session = try await connector.connect(endpoint, onHostSleeping: { notices.append($0) })
        #expect(session.path == .relay)
        #expect(session.deviceId == "dev_1")
        #expect(session.scopes == ["agents:read", "work:decide"])
        let activeSessions = await host.activeSessionCount()
        #expect(activeSessions == 1)

        // 3. A large gated download is in flight while POST /stop returns at once.
        let mux = session.mux
        let download = Task {
            let response = try await mux.request(VirtualHttpRequest(method: "GET", path: "/api/v1/deliverables/big"))
            downloadDone.increment()
            return response
        }
        await downloadStarted.wait()
        let stopStarted = Date()
        let stop = try await mux.request(
            VirtualHttpRequest(method: "POST", path: "/api/v1/conversations/c1/stop", headers: ["idempotency-key": "idem-1"], body: Data("{}".utf8))
        )
        let stopElapsed = Date().timeIntervalSince(stopStarted)
        #expect(stop.status == 200)
        #expect(stop.body == Data(#"{"stopped":true,"by":"dev_1"}"#.utf8))
        #expect(stopElapsed < 2)
        #expect(stopCalls.value == 1)
        #expect(downloadDone.value == 0)
        slowGate.open()
        let big = try await download.value
        #expect(big.status == 200)
        #expect(big.body.count == 48 * 1024)
        #expect(big.body.prefix(24 * 1024) == Data(repeating: 0xaa, count: 24 * 1024))
        #expect(big.body.suffix(24 * 1024) == Data(repeating: 0xbb, count: 24 * 1024))

        // 4. The read-only desktop stream rides the same session.
        let vnc = try await mux.openStream(VirtualStreamRequest(target: .vncRO, path: "/desktop/0/websockify"))
        var vncData = Data()
        for await chunk in vnc.chunks {
            vncData.append(chunk.data)
        }
        #expect(String(decoding: vncData, as: UTF8.self) == "RFB 003.008\n")
        #expect(vnc.closeOutcome == StreamCloseOutcome.peerEnd)

        // 5. The abstract /api/v1 transport runs on the multiplexer and carries the Idempotency-Key.
        let echoed = try await RelayMuxTransport(mux: mux).send(
            TransportRequest(method: "GET", path: "/api/v1/echo", headers: ["authorization": "Bearer lbxd_test"], idempotencyKey: "idem-xyz")
        )
        #expect(echoed.statusCode == 200)
        #expect(String(decoding: echoed.body, as: UTF8.self) == "authorization=Bearer lbxd_test,idempotency-key=idem-xyz")

        // 6. host_sleeping reaches the app through the real socket.
        await host.broadcastHostSleeping(reason: "suspend")
        try await waitFor(notices.all.count == 1)
        #expect(notices.all == [HostSleepingNotice(at: "2026-11-27T12:00:00Z", reason: "suspend")])

        // 7. The host dies mid-response: without an authenticated stream_end the call is truncated.
        let truncated = Task { try await mux.request(VirtualHttpRequest(method: "GET", path: "/api/v1/deliverables/never")) }
        await neverStarted.wait()
        await host.abortAllClients()
        do {
            _ = try await truncated.value
            Issue.record("A response cut off before stream_end must fail")
        } catch {
            #expect(isTruncation(error))
        }
        await #expect(throws: RelayMuxError.muxClosed) {
            try await mux.request(VirtualHttpRequest(method: "GET", path: "/api/v1/meta"))
        }
        await session.close()
    }

    @Test("An unauthenticated Bonjour response cannot block pairing or reconnect via relay",
          arguments: [#"{"type":"relay_error","reason":"host_offline"}"#, "not JSON"])
    func untrustedBonjourFallback(response: String) async throws {
        let host = try LoopbackRelayHost(handlers: RelayMux.HostHandlers(onHttpRequest: { _, _ in HostHttpResponse(status: 200) }))
        try await host.start()
        defer { Task { await host.stop() } }
        let relay = try #require(await host.relayURL)
        let direct = try #require(await host.directURL)
        let connector = WebSocketRelayConnector(
            makeSessionConfiguration: loopbackSessionConfiguration,
            lanDiscovery: StaticLanDiscovery(urls: [direct])
        )
        let phone = try X25519Keypair.generate()
        let key = host.hostKeypair.publicKey
        let offer = try pairingOffer(hostPublicKey: key, relay: relay, route: "host_loopback", secret: Data(repeating: 0x5a, count: 32), direct: [])
        await host.setDirectError(response)
        let pairing = try await connector.pair(offer: offer, deviceKeypair: phone, deviceName: "iPhone")
        #expect(pairing.path == .relay)
        let endpoint = RelayEndpoint(hostPublicKey: key, deviceKeypair: phone, relayURL: relay, routeId: "host_loopback")
        await host.setDirectError(#"{"type":"ik_ready","message":"AA"}"#)
        let session = try await connector.connect(endpoint)
        #expect(session.path == .relay)
        #expect(session.deviceId == pairing.deviceId)
        await session.close()
        #expect(await host.directHellos == ["pair_hello", "ik_hello"])
        #expect(await host.pairAttempts == 1)
    }

    @Test("An authenticated invalid pairing reply never spends the offer again via relay")
    func authenticatedPairFailureIsFinal() async throws {
        let frame = LoopbackClientApiFrame()
        frame.nullTokens = true
        let host = try LoopbackRelayHost(
            signsInWith: frame,
            handlers: RelayMux.HostHandlers(onHttpRequest: { _, _ in HostHttpResponse(status: 200) })
        )
        try await host.start()
        defer { Task { await host.stop() } }
        let relay = try #require(await host.relayURL)
        let direct = try #require(await host.directURL)
        let connector = WebSocketRelayConnector(
            makeSessionConfiguration: loopbackSessionConfiguration,
            lanDiscovery: StaticLanDiscovery(urls: [direct])
        )
        let phone = try X25519Keypair.generate()
        let offer = try pairingOffer(
            hostPublicKey: host.hostKeypair.publicKey, relay: relay, route: "host_loopback",
            secret: Data(repeating: 0x5a, count: 32), direct: []
        )
        await #expect(throws: RelayConnectorError.invalidHandshakePayload) {
            try await connector.pair(offer: offer, deviceKeypair: phone, deviceName: "iPhone")
        }
        #expect(await host.directHellos == ["pair_hello"])
        #expect(await host.pairAttempts == 1)
    }

    @Test("A revoked device is refused on reconnect, and an unregistered relay host reports hostOffline")
    func revocationAndOffline() async throws {
        let host = try LoopbackRelayHost(handlers: RelayMux.HostHandlers(onHttpRequest: { _, _ in HostHttpResponse(status: 200) }))
        try await host.start()
        defer { Task { await host.stop() } }
        let relayURL = try #require(await host.relayURL)
        let hostPublicKey = host.hostKeypair.publicKey
        let connector = WebSocketRelayConnector(makeSessionConfiguration: loopbackSessionConfiguration)
        let phone = try X25519Keypair.generate()

        // Without direct candidates the pairing itself goes through the relay.
        let offer = try pairingOffer(hostPublicKey: hostPublicKey, relay: relayURL, route: "host_loopback", secret: Data(repeating: 0x5a, count: 32), direct: [])
        let pairing = try await connector.pair(offer: offer, deviceKeypair: phone, deviceName: "iPhone")
        #expect(pairing.path == .relay)
        let endpoint = RelayEndpoint(hostPublicKey: hostPublicKey, deviceKeypair: phone, relayURL: relayURL, routeId: "host_loopback")
        let session = try await connector.connect(endpoint)
        #expect(session.path == .relay)
        let response = try await session.mux.request(VirtualHttpRequest(method: "GET", path: "/api/v1/meta"))
        #expect(response.status == 200)
        await session.close()

        // The Owner removed this phone: the host refuses its Noise_IK handshake (close code 4003).
        await host.revoke(deviceId: "dev_1")
        do {
            _ = try await connector.connect(endpoint)
            Issue.record("A revoked device must not reconnect")
        } catch let error as RelayConnectorError {
            #expect(error.isHostRefusal)
        }

        // The Mac is not connected to the relay at all.
        await host.setRelayHostRegistered(false)
        await #expect(throws: RelayConnectorError.hostOffline) { try await connector.connect(endpoint) }
    }

    @Test("A relay that never answers the routing handshake times out")
    func handshakeTimesOut() async throws {
        let silent = try LoopbackWebSocketServer()
        let port = try await silent.start()
        defer { silent.stop() }
        let endpoint = RelayEndpoint(
            hostPublicKey: try X25519Keypair.generate().publicKey,
            deviceKeypair: try X25519Keypair.generate(),
            relayURL: try #require(URL(string: "ws://127.0.0.1:\(port)/ws")),
            routeId: "silent"
        )
        let connector = WebSocketRelayConnector(makeSessionConfiguration: loopbackSessionConfiguration, handshakeTimeout: 0.3)
        await #expect(throws: RelayConnectorError.timeout) { try await connector.connect(endpoint) }
    }

    @Test("Direct candidates are probed concurrently, keep their order, and the relay is the last resort")
    func candidateOrdering() async throws {
        let probes = ProbeRendezvous(expected: 3)
        let connector = WebSocketRelayConnector(probeReachable: { url, _ in
            // Each probe waits for the other two: only probes run at once all get through, and
            // no clock is consulted, whatever the machine's load (`INV-2633`).
            await probes.arriveAndWait(limit: .seconds(5))
            return url.port != 1
        })
        let relay = try #require(URL(string: "wss://relay.example.invalid/ws"))
        let refused = try #require(URL(string: "ws://alpha.example.invalid:1/direct"))
        let second = try #require(URL(string: "ws://beta.example.invalid:7000/direct"))
        let third = try #require(URL(string: "ws://gamma.example.invalid:7001/direct"))
        let endpoint = RelayEndpoint(
            hostPublicKey: try X25519Keypair.generate().publicKey,
            deviceKeypair: try X25519Keypair.generate(),
            relayURL: relay,
            routeId: "ordering",
            directURLs: [refused, second, third]
        )

        let ordered = await connector.candidates(for: endpoint)

        #expect(await probes.met, "the three probes were in flight at one moment: they ran concurrently")
        #expect(ordered.map(\.url) == [second, third, relay])
        #expect(ordered.map(\.path) == [.direct, .direct, .relay])
    }

    @Test("The rendezvous tells probes run one after another from probes run at once")
    func rendezvousTellsApart() async {
        let oneAfterAnother = ProbeRendezvous(expected: 2)
        await oneAfterAnother.arriveAndWait(limit: .milliseconds(50))
        await oneAfterAnother.arriveAndWait(limit: .milliseconds(50))
        #expect(await oneAfterAnother.met == false, "the first had given up before the second came")

        let atOnce = ProbeRendezvous(expected: 2)
        async let first = atOnce.arriveAndWait(limit: .seconds(5))
        async let second = atOnce.arriveAndWait(limit: .seconds(5))
        _ = await (first, second)
        #expect(await atOnce.met)
    }

    @Test("Direct URLs are built from host, port, path, and TXT records")
    func directURLBuilding() async throws {
        #expect(LanDirectURL.make(host: "studio-mac.local", port: 7770)?.absoluteString == "ws://studio-mac.local:7770/direct")
        #expect(LanDirectURL.make(host: "fe80::1%en0", port: 7770, tls: true)?.absoluteString == "wss://[fe80::1%25en0]:7770/direct")
        #expect(LanDirectURL.make(host: "[::1]", port: 7770)?.absoluteString == "ws://[::1]:7770/direct")
        #expect(LanDirectURL.make(host: "studio-mac.local", port: 0) == nil)
        #expect(LanDirectURL.make(host: "studio-mac.local", port: 70_000) == nil)
        #expect(LanDirectURL.make(host: "", port: 7770) == nil)
        #expect(LanDirectURL.make(host: "studio-mac.local", port: 7770, path: "relative") == nil)
        #expect(LanDirectURL.path(fromTXTRecord: ["path": "/lan"]) == "/lan")
        #expect(LanDirectURL.path(fromTXTRecord: ["path": "nope"]) == LanDirectURL.defaultPath)
        #expect(LanDirectURL.path(fromTXTRecord: [:]) == "/direct")
        #expect(LanDirectURL.serviceType == "_lumenbox._tcp")

        // Stream targets keep the server's wire names and survive unknown ones.
        #expect(StreamTarget(wireValue: "conversation-stream") == .conversationStream)
        #expect(StreamTarget(wireValue: "vnc-ro") == .vncRO)
        #expect(StreamTarget(wireValue: "future-target") == .other("future-target"))
        #expect(StreamTarget.events.wireValue == "events")

        let url = try #require(URL(string: "ws://studio-mac.local:7770/direct"))
        var urls: [URL] = []
        for await discovered in StaticLanDiscovery(urls: [url]).discoverDirectURLs() {
            urls.append(discovered)
        }
        #expect(urls == [url])
    }

    @Test("A session says how it ended: the relay losing the Mac, or the socket closing under it")
    func sessionEndIsReported() async throws {
        let host = try LoopbackRelayHost(handlers: RelayMux.HostHandlers())
        try await host.start()
        defer { Task { await host.stop() } }
        let connector = WebSocketRelayConnector(
            makeSessionConfiguration: loopbackSessionConfiguration,
            initialWindowBytes: 16 * 1024,
            probeTimeout: 1,
            handshakeTimeout: 10
        )
        let relayURL = try #require(await host.relayURL)
        let hostPublicKey = host.hostKeypair.publicKey
        let phone = try X25519Keypair.generate()
        let offer = try pairingOffer(hostPublicKey: hostPublicKey, relay: relayURL, route: "host_loopback", secret: Data(repeating: 0x5a, count: 32), direct: [])
        _ = try await connector.pair(offer: offer, deviceKeypair: phone, deviceName: "Loopback iPhone")
        let endpoint = RelayEndpoint(hostPublicKey: hostPublicKey, deviceKeypair: phone, relayURL: relayURL, routeId: "host_loopback", directURLs: [])

        let lost = try await connector.connect(endpoint)
        await host.tellClientsHostOffline()
        let lostEnd = await lost.closed()
        #expect(lostEnd == .hostOffline)

        let dropped = try await connector.connect(endpoint)
        await host.abortAllClients()
        let droppedEnd = await dropped.closed()
        #expect(droppedEnd == .transport)

        let closedHere = try await connector.connect(endpoint)
        await closedHere.close()
        let localEnd = await closedHere.closed()
        #expect(localEnd == .transport)
    }
}
