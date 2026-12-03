@preconcurrency import AVFoundation
import LumenBoxAuth
import LumenBoxContract
import LumenBoxRelay
import SwiftUI
import UIKit

/// Pairing a personal Mac by the QR code it shows (`docs/110 §3.1`, `§3.2`): the camera reads it,
/// the `Noise_NK` pairing signs this phone in, and the first `Noise_IK` session follows. Everything
/// it shows is `flow.phase`.
struct PersonalMacPairingScreen: View {
    @Bindable var flow: PersonalMacFlow
    let onPaired: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    /// Why the camera is not reading, when it is not.
    @State private var camera: PairingCamera.Event?
    /// Bumped by “Try again”, so the camera reads the code that failed once more.
    @State private var attempt = 0
    @State private var manualLink = ""
    @FocusState private var manualLinkFocused: Bool

    var body: some View {
        content
            .navigationTitle("Pair a personal Mac")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
        }
        .onChange(of: flow.phase) { _, phase in
            switch phase {
            case .reconnecting, .online, .sleeping:
                // The Mac is in the list; the sheet has nothing more to show.
                onPaired()
                dismiss()
            case .confirming:
                // The link was read; it is not left in the field for the next one.
                manualLink = ""
                manualLinkFocused = false
            case .scanning, .pairing:
                break
            }
        }
            .onDisappear {
                // The problem was for this sheet; the next one starts clean.
                flow.retry()
            }
            .onChange(of: scenePhase) { _, phase in
                // The camera was off, and the person turned it on in Settings and came back.
                if phase == .active, camera == .denied, AVCaptureDevice.authorizationStatus(for: .video) == .authorized {
                    camera = nil
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        switch flow.phase {
        // One branch for both, so the camera is not made again between a code being read and its
        // confirmation being cancelled (`scanning`).
        case .scanning, .confirming:
            scanning
        case .pairing:
            VStack(spacing: 8) {
                ProgressView("Pairing with the Mac…")
                Text("The code is spent on this pairing; it takes a moment.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .reconnecting, .online, .sleeping:
            ContentUnavailableView(
                "Paired",
                systemImage: "checkmark.circle",
                description: Text("The Mac is in your list.")
            )
        }
    }

    // MARK: - Scanning

    /// The camera, with what was wrong about the last code and the field to enter a link; or, once
    /// a code stands to be confirmed, with that code's relay and fingerprint and the way to connect.
    /// The camera is the list's first section either way, and this is one branch of `content` for
    /// both phases, so it is not made again between them: the controller it keeps is what remembers
    /// the last code it handed over, and a cancelled code is not handed over again at once.
    private var scanning: some View {
        List {
            Section {
                cameraView
                    .frame(height: 280)
                    .listRowInsets(EdgeInsets())
            } footer: {
                Text("On the Mac, choose “Connect a phone” and show its QR code here. The code works once, for two minutes.")
            }
            switch flow.phase {
            case .confirming(let confirmation):
                confirmationSection(confirmation)
            case .scanning(let problem):
                problemSection(problem)
                pasteSection
            case .pairing, .reconnecting, .online, .sleeping:
                EmptyView()
            }
        }
    }

    private func confirmationSection(_ confirming: PairingConfirmation) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.format("Through %@", confirming.relay))
                Text("Public key fingerprint (SHA-256)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(confirming.fingerprint)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
            }
            Button("Connect") {
                Task { await flow.confirmPairing() }
            }
            Button("Cancel", role: .cancel) {
                flow.cancelPairing()
            }
        } header: {
            Text("Pair with this Mac?")
        } footer: {
            Text("Nothing is sent until you connect. Connect only with a Mac whose code you showed yourself.")
        }
    }

    @ViewBuilder
    private func problemSection(_ problem: PersonalMacFlow.Problem?) -> some View {
        if let problem {
            Section {
                Label(problem.message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                Button("Try again") {
                    attempt += 1
                    flow.retry()
                }
            }
        }
    }

    private var pasteSection: some View {
        Section {
            DisclosureGroup("No camera? Enter the link") {
                TextField("lumenbox://pair#…", text: $manualLink)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .focused($manualLinkFocused)
                Button("Pair") {
                    manualLinkFocused = false
                    Task { await flow.scan(manualLink) }
                }
                .disabled(manualLink.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    @ViewBuilder
    private var cameraView: some View {
        switch camera {
        case nil:
            PairingCamera(attempt: attempt) { event in
                switch event {
                case .code(let code):
                    Task { await flow.scan(code) }
                case .unavailable, .denied:
                    camera = event
                }
            }
        case .denied:
            ContentUnavailableView {
                Label("The camera is off for LumenBox", systemImage: "video.slash")
            } description: {
                Text("Allow it in Settings, or enter the link below.")
            } actions: {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            }
        case .unavailable(let reason):
            ContentUnavailableView("No camera", systemImage: "video.slash", description: Text(reason.message))
        case .code:
            EmptyView()
        }
    }
}

/// The personal Mac on this phone (`docs/110 §3`): whether it is awake, with when it was last seen
/// if it is not; what it has waiting — read from the encrypted cache while it sleeps (`§3.3`) —
/// and forgetting it. Only the count of what waits ever reaches the list of installations.
struct PersonalMacScreen: View {
    let pushDelegate: PushNotificationDelegate
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingForget = false

    private var flow: PersonalMacFlow { model.personal }
    /// The Mac's name as the list shows it, when it is paired; the app's words otherwise.
    private var macName: String { flow.displayName ?? String(localized: "Personal Mac") }

    var body: some View {
        List {
            Section {
                status
            }
            if flow.isAsleepOrAway {
                // Nothing can be asked of the Mac: what it had waiting is read from the cache.
                Section {
                    let items = flow.cachedInbox()
                    if items.isEmpty {
                        Text(flow.isAsleep ? "Nothing was waiting when the Mac was last seen." : "Nothing is waiting.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                            Text(item.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityValue(item.decision ? "Needs your decision" : "To know")
                    }
                } header: {
                    Text(L10n.format("Needs you · %lld", flow.needsYouCount))
                } footer: {
                    Text("What was waiting when the Mac was last seen, from this phone's own encrypted copy.")
                }
            } else {
                Section {
                    NavigationLink {
                        NeedsYouScreen(flow: model.personalInbox())
                    } label: {
                        HStack {
                            Text("Needs you")
                            Spacer()
                            if flow.needsYouCount > 0 {
                                Text(flow.needsYouCount.formatted())
                                    .font(.caption.weight(.semibold))
                                    .monospacedDigit()
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(.fill.tertiary, in: Capsule())
                                    .accessibilityLabel(L10n.format("%lld waiting", flow.needsYouCount))
                            }
                        }
                    }
                } header: {
                    Text(L10n.format("Needs you · %lld", flow.needsYouCount))
                } footer: {
                    Text("Approve, answer and decide from here; a high-risk answer asks for Face ID first.")
                }
            }
            Section {
                NavigationLink("Conversations") {
                    ConversationsScreen(flow: model.personalConversations())
                }
                NavigationLink("Board") {
                    BoardScreen(flow: model.personalBoard(), conversations: model.personalConversations())
                }
            }
            Section {
                NavigationLink("Read-only desktop") {
                    DesktopScreen(
                        flow: model.makePersonalDesktopsFlow(),
                        installationId: PersonalRelaySession.installationId
                    )
                }
                .disabled(flow.isAsleepOrAway)
            } footer: {
                Text(flow.isAsleepOrAway
                    ? "Read-only desktop is available while the Mac is connected."
                    : "Watch an agent's desktop in read-only mode without sending clicks or keystrokes.")
            }
            Section {
                Button("Forget this Mac", role: .destructive) {
                    confirmingForget = true
                }
            } footer: {
                Text("The Mac stays as it is; this phone pairs again to reach it.")
            }
        }
        .navigationTitle(flow.displayName ?? String(localized: "Personal Mac"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await flow.refresh() }
        // What waits is kept current from the Mac's changes while it is entered, whichever screen is
        // shown (`INV-2664`); the stream is let go on leaving, so nothing is asked of a Mac left.
        .task { await model.watchPersonalChanges() }
        .onDisappear { model.unwatchPersonalChanges() }
        .refreshable { await flow.refresh() }
        .onChange(of: model.installations, initial: false) { _, installations in
            if !installations.contains(where: { $0.kind == .personalMac }) { dismiss() }
        }
        // Names the Mac, and says what goes (`INV-2666`).
        .confirmationDialog(
            L10n.format("Forget %@?", macName),
            isPresented: Binding(get: { confirmingForget }, set: { if !$0 { confirmingForget = false } }),
            titleVisibility: .visible
        ) {
            Button("Forget", role: .destructive) {
                Task {
                    if let connection = model.installations.first(where: { $0.kind == .personalMac }) {
                        await pushDelegate.prepareForRemoval(connection)
                    }
                    await model.forgetPersonalMac()
                }
            }
            Button("Cancel", role: .cancel) { confirmingForget = false }
        } message: {
            Text(RemovalCopy.personalMac(named: macName))
        }
    }

    /// The banner (`docs/110 §3.3`): asleep since it was last seen, reaching it again, or connected.
    @ViewBuilder
    private var status: some View {
        switch flow.phase {
        case .sleeping(let lastSeenAt, _):
            Label {
                LabeledContent("The Mac is asleep") {
                    Text(L10n.format("last seen %@", Self.when(lastSeenAt)))
                }
            } icon: {
                Image(systemName: "moon.zzz")
            }
            reconnect
        case .reconnecting(let lastSeenAt):
            Label {
                LabeledContent("Reaching the Mac…") {
                    if let lastSeenAt {
                        Text(L10n.format("last seen %@", Self.when(lastSeenAt)))
                    }
                }
            } icon: {
                Image(systemName: "arrow.triangle.2.circlepath")
            }
            reconnect
        case .online(let path):
            Label {
                LabeledContent("Connected") {
                    Text(path == .direct ? "on its network" : "through the relay")
                }
            } icon: {
                Image(systemName: "checkmark.circle")
            }
        case .scanning(let problem):
            Label(problem?.message ?? "Not paired", systemImage: "questionmark.circle")
        case .confirming:
            Label("Not paired", systemImage: "questionmark.circle")
        case .pairing:
            Label("Pairing…", systemImage: "person.crop.rectangle.badge.plus")
        }
    }

    /// Asks for the Mac now, not when the backoff says (`PersonalMacFlow.reconnectNow`, `INV-2666`),
    /// while it is out of reach or asleep.
    private var reconnect: some View {
        Button("Reconnect") { Task { await flow.reconnectNow() } }
            // Held only while the ask is still reaching, so a second one cannot cut across the
            // first's handshake; not through a backoff, which this is here to bypass.
            .disabled(flow.reachingNow)
    }

    private static func when(_ iso: String) -> String {
        guard let date = APITime.parse(iso) else { return iso }
        return date.formatted(.relative(presentation: .named))
    }
}

extension PersonalMacFlow {
    /// The Mac said it is going to sleep, as against merely being out of reach.
    var isAsleep: Bool {
        if case .sleeping = phase { return true }
        return false
    }

    /// Nothing can be asked of the Mac right now, so what it had is read from the cache.
    var isAsleepOrAway: Bool {
        switch phase {
        case .sleeping, .reconnecting: true
        case .scanning, .confirming, .pairing, .online: false
        }
    }
}
