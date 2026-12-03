#if DEBUG
import LumenBoxAuth
import SwiftUI

struct OrganisationQrConfirmationFixture: View {
    private static let uri = "lumenbox://org#server=https%3A%2F%2Forg.example.test%3A8443"

    private enum Copy {
        static let title = String(localized: "fixture.title", table: "OrganisationQrConfirmationFixture")
        static let confirmationTitle = String(localized: "fixture.confirmation.title", table: "OrganisationQrConfirmationFixture")
        static let confirmationExplanation = String(localized: "fixture.confirmation.explanation", table: "OrganisationQrConfirmationFixture")
        static let confirmDestination = String(localized: "fixture.confirm-destination", table: "OrganisationQrConfirmationFixture")
        static let cancelledTitle = String(localized: "fixture.cancelled.title", table: "OrganisationQrConfirmationFixture")
        static let cancelledExplanation = String(localized: "fixture.cancelled.explanation", table: "OrganisationQrConfirmationFixture")
        static let handoffTitle = String(localized: "fixture.handoff.title", table: "OrganisationQrConfirmationFixture")
        static let handoffExplanation = String(localized: "fixture.handoff.explanation", table: "OrganisationQrConfirmationFixture")
        static let rescan = String(localized: "fixture.rescan", table: "OrganisationQrConfirmationFixture")
        static let unavailableTitle = String(localized: "fixture.unavailable.title", table: "OrganisationQrConfirmationFixture")
        static let unavailableExplanation = String(localized: "fixture.unavailable.explanation", table: "OrganisationQrConfirmationFixture")
    }

    private enum Screen {
        case unavailable
        case confirming(OrganisationDiscoveryOffer)
        case cancelled
        case handoffPreview(OrganisationDiscoveryOffer)
    }

    @State private var gate = OrganisationLinkConfirmationGate()
    @State private var screen: Screen = .unavailable

    var body: some View {
        NavigationStack {
            Form {
                switch screen {
                case .confirming(let offer):
                    Section {
                        Text(offer.serverOrigin.absoluteString)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("org-qr-fixture.destination")
                        Text(Copy.confirmationExplanation)
                            .accessibilityIdentifier("org-qr-fixture.confirmation-explanation")
                        Button(role: .cancel) { cancel(offer) } label: { Text(String(localized: "Cancel")) }
                            .accessibilityIdentifier("org-qr-fixture.cancel")
                        Button { confirm(offer) } label: { Text(Copy.confirmDestination) }
                            .accessibilityIdentifier("org-qr-fixture.confirm")
                    } header: {
                        Text(Copy.confirmationTitle)
                    }
                case .cancelled:
                    Section {
                        Text(Copy.cancelledExplanation)
                            .accessibilityIdentifier("org-qr-fixture.cancelled-explanation")
                        rescanButton
                    } header: {
                        Text(Copy.cancelledTitle)
                    }
                case .handoffPreview(let offer):
                    Section {
                        Text(offer.serverOrigin.absoluteString)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("org-qr-fixture.handoff-destination")
                        Text(Copy.handoffExplanation)
                            .accessibilityIdentifier("org-qr-fixture.handoff-explanation")
                        rescanButton
                    } header: {
                        Text(Copy.handoffTitle)
                    }
                case .unavailable:
                    Section {
                        Text(Copy.unavailableExplanation)
                        rescanButton
                    } header: {
                        Text(Copy.unavailableTitle)
                    }
                }
            }
            .navigationTitle(Text(Copy.title))
            .onAppear(perform: scanFixture)
        }
    }

    private var rescanButton: some View {
        Button(action: scanFixture) {
            Text(Copy.rescan)
        }
        .accessibilityIdentifier("org-qr-fixture.rescan")
    }

    private func scanFixture() {
        guard let offer = try? OrganisationDiscoveryOffer.parse(Self.uri) else {
            screen = .unavailable
            return
        }
        gate.offer(.discovery(offer))
        screen = .confirming(offer)
    }

    private func cancel(_ offer: OrganisationDiscoveryOffer) {
        gate.cancel(.discovery(offer))
        screen = .cancelled
    }

    private func confirm(_ offer: OrganisationDiscoveryOffer) {
        guard case .discovery(let confirmedOffer) = gate.continueToSignIn(.discovery(offer)) else { return }
        screen = .handoffPreview(confirmedOffer)
    }
}
#endif
