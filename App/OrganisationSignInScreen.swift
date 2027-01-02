import LumenBoxAuth
import LumenBoxContract
import SwiftUI

/// Signing in to an organisation (`docs/110 §4.1`): the server's address, its sign-in channels,
/// the system's sign-in browser, and what came back. Everything it shows is `flow.phase`.
struct OrganisationSignInScreen: View {
    @Bindable var flow: OrganisationSignInFlow
    /// There is something behind this page to go back to while a wait goes on.
    var closes = true
    let cancel: () -> Void
    /// Signed in: whoever presented this takes it away, and the app is at the organisation.
    let onSignedIn: () -> Void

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
                    case .pairingCode: Text("Signing in with the code…")
                    }
                }
            case .askedToJoin(let message):
                if let wait = flow.wait {
                    JoinWaitView(flow: flow, wait: wait) {
                        flow.stopWaiting()
                        cancel()
                    }
                } else {
                    AskedToJoinView(message: message, tryAgain: flow.tryAgain, back: flow.backToAddress)
                }
            case .signedIn:
                ProgressView()
            case .failed(let problem):
                FailureView(problem: problem, retry: flow.retry, back: flow.backToAddress)
            }
        }
        .navigationTitle("Sign in")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                // Closing the page does not end a wait.
                if flow.wait == nil {
                    Button("Cancel", action: cancel)
                } else if closes {
                    Button("Close", action: cancel)
                }
            }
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
                Text("Organisation's address")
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
            Section {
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
            } header: {
                Text(verbatim: flow.server?.origin.host ?? "")
            } footer: {
                Text("Continue only if this is your organisation's address.")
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

/// The person asked to join, and this page goes on by itself once an Admin approves: it asks the
/// server while it is open and in front, and at once when the app is opened again.
struct JoinWaitView: View {
    let flow: OrganisationSignInFlow
    let wait: JoinWait
    let stop: () -> Void

    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ContentUnavailableView {
            Label("Waiting for an admin to approve", systemImage: "person.crop.circle.badge.clock")
                .accessibilityIdentifier("join.waiting")
        } description: {
            Text(L10n.format("Your request to join %@ was sent. You'll be signed in here once it's approved, even if you close the app and come back.", wait.name))
            if flow.waitsUnreached {
                Text("Can't reach the organisation right now. Trying again…")
                    .accessibilityIdentifier("join.unreached")
            }
        } actions: {
            Button("Stop waiting", action: stop)
                .accessibilityIdentifier("join.stop")
        }
        .task(id: scenePhase == .active) {
            if scenePhase == .active { await flow.waitForAdmins() }
        }
    }
}

/// `asked_to_join` (`docs/110 §4.1`) from a server that gives nothing to wait with: an Admin has to
/// let the person in, and then they sign in again.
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
            switch problem {
            case .joinWaitOver:
                Label("This wait is over", systemImage: "clock.badge.exclamationmark")
                    .accessibilityIdentifier("join.over")
            case .joinDeclined:
                Label("Your request was declined", systemImage: "person.crop.circle.badge.xmark")
                    .accessibilityIdentifier("join.declined")
            default:
                Label("Could not sign in", systemImage: "exclamationmark.bubble")
            }
        } description: {
            problem.message
        } actions: {
            Button(again, action: retry)
                .buttonStyle(.borderedProminent)
            Button("Change the address", action: back)
        }
    }

    private var again: LocalizedStringKey {
        switch problem {
        case .joinWaitOver: "Sign in again"
        case .joinDeclined: "Ask to join again"
        default: "Try again"
        }
    }
}
