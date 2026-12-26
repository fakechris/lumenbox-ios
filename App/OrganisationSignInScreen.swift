import LumenBoxAuth
import LumenBoxContract
import SwiftUI

/// Signing in to an organisation (`docs/110 §4.1`): the server's address, its sign-in channels,
/// the system's sign-in browser, and what came back. Everything it shows is `flow.phase`.
struct OrganisationSignInScreen: View {
    @Bindable var flow: OrganisationSignInFlow
    /// Set when the person confirmed the QR code a signed-in page showed (`INV-2662`): this screen
    /// opens with a code only after `OrganisationLinkConfirmationGate` let the link through.
    var pairing: OrganisationPairingOffer?
    var journey: UUID?
    let onSignedIn: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            switch flow.phase {
            case .address(let problem):
                addressForm(problem)
            case .discovering(let address):
                ProgressView(L10n.format("Finding %@…", address))
            case .chooseProvider:
                channels
            case .signingIn(let method):
                ProgressView {
                    switch method {
                    case .oauth(let provider): Text(L10n.format("Signing in with %@…", provider.displayName))
                    case .pairingCode: Text("Signing in with the pairing code…")
                    }
                }
            case .askedToJoin(let message):
                AskedToJoinView(message: message, tryAgain: flow.tryAgain, back: flow.backToAddress)
            case .signedIn:
                ContentUnavailableView(
                    "Signed in",
                    systemImage: "checkmark.circle",
                    description: Text("The organisation is in your list.")
                )
            case .failed(let problem):
                FailureView(problem: problem, retry: flow.retry, back: flow.backToAddress)
            }
        }
        .navigationTitle("Sign in")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if case .signedIn = flow.phase {
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: {
                        Text(LocalizedStringKey("Done"), tableName: "OrganisationSignIn")
                    }
                }
            } else {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        // The confirmed code is redeemed when the screen appears, once.
        .task(id: pairing) {
            if let pairing { await flow.signIn(with: pairing, journey: journey) }
        }
        .onChange(of: flow.phase) { _, phase in
            if case .signedIn = phase { onSignedIn() }
        }
    }

    // MARK: - Screens

    private func addressForm(_ problem: OrganisationSignInFlow.AddressProblem?) -> some View {
        Form {
            Section {
                TextField("box.example.com", text: $flow.address)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onSubmit { Task { await flow.submitAddress() } }
            } header: {
                Text("Organisation's server")
            } footer: {
                Text(problem?.message ?? "The address your organisation gave you.")
            }
            Button("Continue") {
                Task { await flow.submitAddress() }
            }
            .disabled(flow.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var channels: some View {
        List {
            Section(flow.server.map { $0.origin.host ?? "" } ?? "") {
                ForEach(flow.providers) { provider in
                    Button {
                        Task { await flow.signIn(through: provider) }
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(provider.displayName)
                                Text(vendor(provider.type))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "person.badge.key")
                        }
                    }
                }
            }
        }
    }

    private func vendor(_ type: OpenEnum<AuthProvider.Kind>) -> String {
        switch type {
        case .known(.dingtalk): String(localized: "DingTalk")
        case .known(.feishu): String(localized: "Feishu")
        case .other(let raw): raw
        }
    }
}

/// `asked_to_join` (`docs/110 §4.1`): the person asked to join, an Admin has to let them in, and
/// nothing was kept on the phone.
struct AskedToJoinView: View {
    let message: String
    let tryAgain: () -> Void
    let back: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Waiting for the Admins", systemImage: "person.crop.circle.badge.clock")
        } description: {
            Text(message)
        } actions: {
            Button("Try again", action: tryAgain)
                .buttonStyle(.borderedProminent)
            Button("Use another address", action: back)
        }
    }
}

struct FailureView: View {
    let problem: OrganisationSignInFlow.Problem
    let retry: () -> Void
    let back: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Could not sign in", systemImage: "exclamationmark.bubble")
        } description: {
            problem.message
        } actions: {
            Button("Try again", action: retry)
                .buttonStyle(.borderedProminent)
            Button("Change the address", action: back)
        }
    }
}
