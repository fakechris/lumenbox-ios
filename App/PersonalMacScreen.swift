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
    @State private var nickname = ""
    @Environment(AppModel.self) private var model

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
        .interactiveDismissDisabled(flow.isBusy)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }.disabled(flow.isBusy)
            }
        }
        .onChange(of: flow.phase) { _, phase in
            switch phase {
            case .reconnecting, .online, .sleeping:
                // The Mac is in the list; the sheet has nothing more to show.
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
                flow.cancelPairing()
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
            TextField("Mac name (optional)", text: $nickname)
            Button("Connect") {
                let trimmed = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = trimmed.isEmpty ? String(localized: "Personal Mac") : String(trimmed.prefix(40))
                let duplicate = model.installations.contains { $0.displayName == name }
                let suffix = String(confirming.fingerprint.prefix(8))
                let label = duplicate || trimmed.isEmpty ? [name, suffix].joined(separator: " · ") : name
                Task { await flow.confirmPairing(name: label) }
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
