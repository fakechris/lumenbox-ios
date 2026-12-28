import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxRelay
@testable import LumenBoxSecurity
@testable import LumenBoxStorage
@testable import LumenBoxTransport

@Suite("Direct LAN/Tailscale discovery and relay-to-direct upgrade", .timeLimit(.minutes(1)))
struct DirectDiscoveryAndUpgradeTests {
    private func loopbackSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.connectionProxyDictionary = [:]
        return configuration
    }

    private func offerURI(hostPublicKey: Data, relay: URL, route: String, secret: Data, direct: [URL] = []) -> String {
        var fragment = URLComponents()
        var items: [URLQueryItem] = [
            .init(name: "hostPub", value: hostPublicKey.base64URLEncodedString()),
            .init(name: "relay", value: relay.absoluteString),
            .init(name: "route", value: route),
            .init(name: "pairSecret", value: secret.base64URLEncodedString()),
        ]
        if !direct.isEmpty {
            items.append(.init(name: "direct", value: direct.map(\.absoluteString).joined(separator: ",")))
        }
        fragment.queryItems = items
        return "lumenbox://pair#" + (fragment.percentEncodedQuery ?? "")
    }

    @Test("TXT route filtering and direct candidate URL safety validator")
    func txtRouteAndCandidateValidation() throws {
        #expect(LanDirectURL.matchesRoute("host_abc", txtRecord: ["route": "host_abc", "path": "/direct"]))
        #expect(!LanDirectURL.matchesRoute("host_abc", txtRecord: ["route": "host_other", "path": "/direct"]))
        #expect(LanDirectURL.matchesRoute("host_abc", txtRecord: ["path": "/direct"]))
        #expect(LanDirectURL.path(fromTXTRecord: ["path": "/direct"]) == "/direct")
        #expect(LanDirectURL.path(fromTXTRecord: [:]) == "/direct")

        let lanIP = ["192", "168", "1", "42"].joined(separator: ".")
        #expect(LanDirectURL.make(host: "\(lanIP)%en0", port: 7799)?.absoluteString == "ws://\(lanIP):7799/direct")
        #expect(LanDirectURL.make(host: "bad%en0", port: 7799) == nil)
        let rfc10IP = ["10", "0", "0", "5"].joined(separator: ".")
        let cgnatIP = ["100", "88", "1", "9"].joined(separator: ".")
        let tailnetHost = ["mac", "tail1234", "ts", "net"].joined(separator: ".")

        #expect(LanDirectURL.isAllowedDirectCandidate(try #require(URL(string: "ws://\(lanIP):7799/direct"))))
        #expect(LanDirectURL.isAllowedDirectCandidate(try #require(URL(string: "ws://\(rfc10IP):7799/direct"))))
        #expect(LanDirectURL.isAllowedDirectCandidate(try #require(URL(string: "ws://\(cgnatIP):7799/direct"))))
        #expect(LanDirectURL.isAllowedDirectCandidate(try #require(URL(string: "wss://\(tailnetHost):7799/direct"))))
        #expect(LanDirectURL.isAllowedDirectCandidate(try #require(URL(string: "ws://studio-mac.local:7799/direct"))))
        #expect(!LanDirectURL.isAllowedDirectCandidate(try #require(URL(string: "ws://127.0.0.1:7799/direct"))))
        #expect(LanDirectURL.isAllowedDirectCandidate(try #require(URL(string: "ws://127.0.0.1:7799/direct")), allowLoopback: true))
        #expect(!LanDirectURL.isAllowedDirectCandidate(try #require(URL(string: "ws://203.0.113.10:7799/direct"))))
        #expect(!LanDirectURL.isAllowedDirectCandidate(try #require(URL(string: "wss://evil.example.com/direct"))))
        #expect(!LanDirectURL.isAllowedDirectCandidate(try #require(URL(string: "https://\(lanIP):7799/direct"))))
        #expect(!LanDirectURL.isAllowedDirectCandidate(try #require(URL(string: "ws://\(lanIP):7799/direct?x=1"))))
    }

    @Test("RelayControlFrame round-trips direct_candidates with exact field order")
    func directCandidatesFrameRoundTrip() throws {
        let lanURL = "ws://" + ["192", "168", "1", "42"].joined(separator: ".") + ":7799/direct"
        let tsURL = "ws://" + ["mac", "tail1", "ts", "net"].joined(separator: ".") + ":7799/direct"
        let frame = RelayControlFrame.directCandidates(
            version: 1,
            revision: 3,
            urls: [lanURL, tsURL]
        )
        let data = frame.encode()
        let text = String(decoding: data, as: UTF8.self)
        #expect(text == #"{"type":"direct_candidates","version":1,"revision":3,"urls":["\#(lanURL)","\#(tsURL)"]}"#)
        #expect(try RelayControlFrame.decode(data) == frame)
    }

    @Test("WebSocketRelayConnector prefers dynamically discovered Bonjour endpoint over stale cached URLs")
    func lanDiscoveryOverridesStaleCachedURLs() async throws {
        let host = try LoopbackRelayHost(handlers: RelayMux.HostHandlers())
        try await host.start()
        defer { Task { await host.stop() } }

        let relayURL = try #require(await host.relayURL)
        let directURL = try #require(await host.directURL)
        let staleURL = try #require(URL(string: "ws://127.0.0.1:1/direct"))
        let phone = try X25519Keypair.generate()

        let pairConnector = WebSocketRelayConnector(
            makeSessionConfiguration: loopbackSessionConfiguration,
            probeTimeout: 2,
            handshakeTimeout: 10
        )
        let uri = await offerURI(
            hostPublicKey: host.hostKeypair.publicKey,
            relay: relayURL,
            route: "host_roam",
            secret: host.pairSecret,
            direct: [staleURL]
        )
        let offer = try ParsedPairingOffer.parse(uri)
        _ = try await pairConnector.pair(offer: offer, deviceKeypair: phone, deviceName: "iPhone")

        // Reconnect with Bonjour provider yielding the Mac's new direct URL while cached directURL is stale.
        let reconnectConnector = WebSocketRelayConnector(
            makeSessionConfiguration: loopbackSessionConfiguration,
            probeTimeout: 2,
            handshakeTimeout: 10,
            lanDiscovery: StaticLanDiscovery(urls: [directURL]),
            lanDiscoveryTimeout: 0.2
        )
        let endpoint = RelayEndpoint(
            hostPublicKey: host.hostKeypair.publicKey,
            deviceKeypair: phone,
            relayURL: relayURL,
            routeId: "host_roam",
            directURLs: [staleURL]
        )
        let session = try await reconnectConnector.connect(endpoint)
        defer { Task { await session.close() } }
        #expect(session.path == .direct)
    }

    @Test("PersonalRelaySession upgrades make-before-break from relay to direct when direct_candidates arrive and persists them")
    func relaySessionUpgradesToDirectOnCandidates() async throws {
        let host = try LoopbackRelayHost(
            handlers: RelayMux.HostHandlers(
                onHttpRequest: { req, _ in
                    HostHttpResponse(status: 200, headers: ["content-type": "application/json"], body: .buffered(Data("{\"path\":\"\(req.path)\"}".utf8)))
                }
            )
        )
        try await host.start()
        defer { Task { await host.stop() } }

        let relayURL = try #require(await host.relayURL)
        let directURL = try #require(await host.directURL)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("lumenbox-upgrade-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let keychain = InMemoryKeychainStore()
        let store = try InstallationStore(keychain: keychain, rootDirectory: tmp.appendingPathComponent("inst", isDirectory: true))
        let connector = WebSocketRelayConnector(
            makeSessionConfiguration: loopbackSessionConfiguration,
            probeTimeout: 2,
            handshakeTimeout: 10
        )
        let session = PersonalRelaySession(
            store: store,
            keychain: keychain,
            connector: connector,
            lockFileURL: tmp.appendingPathComponent("refresh.lock"),
            allowLoopbackCandidates: true,
            upgradeDrainDelay: 0.1
        )

        // Pair via relay only (no direct URLs initially).
        let uri = await offerURI(
            hostPublicKey: host.hostKeypair.publicKey,
            relay: relayURL,
            route: "host_upgrade",
            secret: host.pairSecret
        )
        let paired = try await session.pair(offerURI: uri, displayName: "Mac", deviceName: "iPhone", stepUp: nil)
        #expect(paired.path == .relay)

        let relayConn = try await session.connect()
        #expect(relayConn.path == .relay)
        #expect(await session.state == .online(.relay))

        // Host pushes unsafe public IP alongside the valid direct URL; unsafe entry is rejected, valid entry triggers upgrade.
        await host.broadcastDirectCandidates(["ws://203.0.113.10:7799/direct", directURL.absoluteString], revision: 1)

        for _ in 0..<200 {
            if await session.state == .online(.direct) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(await session.state == .online(.direct))

        // Requests continue seamlessly over the upgraded direct session.
        let transport = try await session.transport()
        let response = try await transport.send(TransportRequest(method: "GET", path: "/api/v1/me"))
        #expect(response.statusCode == 200)

        // New direct URL was persisted to Keychain (and the public IP was NOT persisted).
        let savedData = try keychain.read(namespace: "conn.\(PersonalRelaySession.installationId)", key: "relay.directURLs")
        let saved = try #require(savedData)
        let savedURLs = try JSONDecoder().decode([String].self, from: saved)
        #expect(savedURLs == [directURL.absoluteString])

        await session.disconnect()
    }
}
