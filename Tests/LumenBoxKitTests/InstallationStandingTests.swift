import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxRelay
import LumenBoxStorage
@testable import LumenBoxTransport

/// How an installation stands, as 我 says it (`INV-2701`): one standing for each way it can be
/// reached or not, from what the flows know.
@Suite("How an installation stands")
struct InstallationStandingTests {
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func aFastOrganisationPublishesBeforeASlowOrganisationFinishes() async {
        func installation(_ id: String, kind: InstallationConnection.Kind = .organisation) -> InstallationConnection {
            InstallationConnection(id: id, connId: id, kind: kind, displayName: id, serverOriginOrRelayURL: "https://org.example")
        }
        let (released, gate) = AsyncStream<Void>.makeStream()
        let slow = installation("slow")
        let fast = installation("fast")
        let mac = installation("mac", kind: .personalMac)
        var states: [String] = []
        await InstallationStanding.refreshOrganisations([slow, fast, mac], read: { installation in
            if installation == slow {
                for await _ in released {}
                return .unreachable
            }
            return .connected(.server)
        }) { installation, standing in
            if installation == fast {
                #expect(standing == .connected(.server))
                gate.finish()
            }
            states.append(installation.id)
        }
        #expect(states == ["fast", "slow"])
    }

    @Test("A personal Mac, from its flow: connected on either path, reached for again, asleep; nothing while none is paired")
    func personalMac() {
        #expect(InstallationStanding.of(.online(path: .direct)) == .connected(.ownNetwork))
        #expect(InstallationStanding.of(.online(path: .relay)) == .connected(.relay))
        #expect(InstallationStanding.of(.reconnecting(lastSeenAt: nil)) == .reconnecting(lastSeenAt: nil))
        #expect(InstallationStanding.of(.reconnecting(lastSeenAt: "2026-12-04T09:00:00Z")) == .reconnecting(lastSeenAt: "2026-12-04T09:00:00Z"))
        #expect(InstallationStanding.of(.sleeping(lastSeenAt: "2026-12-04T09:00:00Z", reason: "host_sleeping")) == .asleep(lastSeenAt: "2026-12-04T09:00:00Z"))
        #expect(InstallationStanding.of(.scanning(problem: nil)) == nil)
        #expect(InstallationStanding.of(.pairing) == nil)
    }

    @Test("An organisation, from how a request of its server ended: reached, the network, or the sign-in")
    func organisation() {
        #expect(InstallationStanding.of(nil as (any Error)?) == .connected(.server))
        #expect(InstallationStanding.of(URLError(.notConnectedToInternet)) == .unreachable)
        #expect(InstallationStanding.of(URLError(.cannotFindHost)) == .unreachable)
        #expect(InstallationStanding.of(URLError(.timedOut)) == .unreachable)
        #expect(InstallationStanding.of(InstallationProblem.offline) == .unreachable)
        #expect(InstallationStanding.of(DeviceSessionError.signInRequired) == .signInExpired)
        #expect(InstallationStanding.of(InstallationProblem.notSignedIn) == .signInExpired)
        #expect(InstallationStanding.of(DeviceSessionError.accessRemoved) == .signInExpired)
        // The server answered, even to refuse or to say it is busy: it is reached.
        #expect(InstallationStanding.of(DeviceSessionError.refused(code: "forbidden", message: "")) == .connected(.server))
        #expect(InstallationStanding.of(DeviceSessionError.temporarilyUnavailable(status: 503, code: "busy", message: "")) == .connected(.server))
        #expect(InstallationStanding.of(DeviceSessionError.unexpectedResponse("DevicePage")) == .connected(.server))
    }

    @Test("Only what is reached can be asked for something; each standing is named for the bundle")
    func reachableAndNamed() {
        #expect(InstallationStanding.connected(.ownNetwork).isReachable)
        #expect(InstallationStanding.connected(.relay).isReachable)
        #expect(InstallationStanding.connected(.server).isReachable)
        #expect(InstallationStanding.reconnecting(lastSeenAt: nil).isReachable == false)
        #expect(InstallationStanding.asleep(lastSeenAt: "2026-12-04T09:00:00Z").isReachable == false)
        #expect(InstallationStanding.signInExpired.isReachable == false)
        #expect(InstallationStanding.unreachable.isReachable == false)

        #expect(InstallationStanding.connected(.ownNetwork).name == "connected.ownNetwork")
        #expect(InstallationStanding.connected(.relay).name == "connected.relay")
        #expect(InstallationStanding.connected(.server).name == "connected.server")
        #expect(InstallationStanding.reconnecting(lastSeenAt: nil).name == "reconnecting")
        #expect(InstallationStanding.asleep(lastSeenAt: "2026-12-04T09:00:00Z").name == "asleep")
        #expect(InstallationStanding.signInExpired.name == "signInExpired")
        #expect(InstallationStanding.unreachable.name == "unreachable")
    }
}
