@preconcurrency import AVFoundation
import CoreImage
import LumenBoxAuth
import LumenBoxStorage
import PhotosUI
import SwiftUI
import UIKit

/// A scan as it is presented, over whatever is on screen.
struct ScanSheet: Identifiable {
    let id = UUID()
    let flow: ScanFlow
}

/// The one way in by QR code: the scanner, and the page the code it read leads to. Everything it
/// shows is `flow.phase`.
struct ScanScreen: View {
    @Bindable var flow: ScanFlow
    let close: () -> Void

    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            switch flow.phase {
            case .scanning:
                ScannerView(flow: flow, close: close)
            case .checking:
                ScanWaitingView(words: "Checking the code…", cancel: close)
            case .confirming(let confirmation):
                ScanConfirmView(flow: flow, confirmation: confirmation, cancel: close)
            case .connecting, .arrived:
                ScanWaitingView(words: "Connecting…", cancel: nil)
            case .signingIn:
                if let signIn = flow.signIn {
                    NavigationStack {
                        OrganisationSignInScreen(flow: signIn, cancel: close) {
                            if case .signedIn(let id, _) = signIn.phase { flow.signedIn(installationId: id) }
                        }
                    }
                }
            case .problem(let problem):
                ScanProblemView(problem: problem, again: flow.scanAgain, cancel: close)
            }
        }
        // A timer does not run while the app is away: what ran out meanwhile goes as it comes back.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { flow.checkTime() }
        }
    }
}

// MARK: - The scanner

private struct ScannerView: View {
    let flow: ScanFlow
    let close: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    /// Why the camera is not reading, when it is not.
    @State private var camera: PairingCamera.Event?
    @State private var picked: PhotosPickerItem?
    @State private var typing = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if camera == nil {
                PairingCamera { event in
                    switch event {
                    case .code(let code): flow.seen(code)
                    case .unavailable, .denied: camera = event
                    }
                }
                .ignoresSafeArea()
                .accessibilityHidden(true)
                ScannerFrame()
            }
            VStack(spacing: 0) {
                HStack {
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.title3.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .background(.black.opacity(0.35), in: Circle())
                    }
                    .accessibilityLabel("Close")
                    .accessibilityIdentifier("scan.close")
                    Spacer()
                }
                Spacer()
                if camera == nil {
                    Text("Point at the QR code LumenBox shows on your computer")
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.35), in: Capsule())
                } else {
                    withoutCamera
                }
                Spacer().frame(height: 36)
                HStack {
                    Spacer()
                    PhotosPicker(selection: $picked, matching: .images) {
                        ScannerAction(words: "Choose a photo", image: "photo.on.rectangle")
                    }
                    .accessibilityIdentifier("scan.photos")
                    Spacer()
                    Button { typing = true } label: {
                        ScannerAction(words: "Enter manually", image: "keyboard")
                    }
                    .accessibilityIdentifier("scan.enter")
                    Spacer()
                }
            }
            .padding()
        }
        .foregroundStyle(.white)
        .statusBarHidden()
        .onChange(of: picked) { _, item in
            guard let item else { return }
            picked = nil
            Task { await read(item) }
        }
        .onChange(of: scenePhase) { _, phase in
            // The camera was off, and the person turned it on in Settings and came back.
            if phase == .active, camera == .denied, AVCaptureDevice.authorizationStatus(for: .video) == .authorized {
                camera = nil
            }
        }
        .sheet(isPresented: $typing) {
            ScanEntryView { text in
                typing = false
                Task { await flow.enter(text) }
            }
            .presentationDetents([.medium])
        }
    }

    @ViewBuilder
    private var withoutCamera: some View {
        VStack(spacing: 12) {
            Image(systemName: "video.slash")
                .font(.largeTitle)
            switch camera {
            case .denied:
                Text("The camera is off for LumenBox")
                    .font(.headline)
                Text("Allow it in Settings, or choose another way below.")
                    .font(.callout)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(.bordered)
            case .unavailable(let reason):
                Text("No camera")
                    .font(.headline)
                Text(reason.message)
                    .font(.callout)
            case .code, nil:
                EmptyView()
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 24)
    }

    /// The QR code in a picture the person chose; one of LumenBox's first, where there are more.
    private func read(_ item: PhotosPickerItem) async {
        guard let data = try? await item.loadTransferable(type: Data.self) else { return flow.pictureHadNoCode() }
        let codes = await Task.detached { Self.codes(in: data) }.value
        if let code = codes.first(where: { InstallationLinkRoute.parse($0) != nil }) ?? codes.first {
            flow.open(code)
        } else {
            flow.pictureHadNoCode()
        }
    }

    private nonisolated static func codes(in picture: Data) -> [String] {
        guard let image = CIImage(data: picture),
              let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        else { return [] }
        return detector.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    }
}

/// Where the code goes: the corners of a square, with the camera all around it.
private struct ScannerFrame: View {
    var body: some View {
        Corners()
            .stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
            .frame(width: 250, height: 250)
            .accessibilityHidden(true)
    }

    private struct Corners: Shape {
        func path(in rect: CGRect) -> Path {
            let radius: CGFloat = 22
            let arm: CGFloat = 20
            var path = Path()
            // One corner, drawn at the top left and turned about the middle for the other three.
            path.move(to: CGPoint(x: rect.minX, y: rect.minY + radius + arm))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
            path.addQuadCurve(
                to: CGPoint(x: rect.minX + radius, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY)
            )
            path.addLine(to: CGPoint(x: rect.minX + radius + arm, y: rect.minY))
            var corners = Path()
            for quarter in 0..<4 {
                let turned = CGAffineTransform(translationX: rect.midX, y: rect.midY)
                    .rotated(by: CGFloat(quarter) * .pi / 2)
                    .translatedBy(x: -rect.midX, y: -rect.midY)
                corners.addPath(path, transform: turned)
            }
            return corners
        }
    }
}

private struct ScannerAction: View {
    let words: LocalizedStringKey
    let image: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: image)
                .font(.title2)
                .frame(width: 56, height: 56)
                .background(.black.opacity(0.35), in: Circle())
            Text(words)
                .font(.footnote)
        }
    }
}

/// For a phone whose camera cannot be used: the link, or the organisation's address.
private struct ScanEntryView: View {
    let go: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @FocusState private var focused: Bool

    private var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("box.example.com", text: $text)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .focused($focused)
                        .onSubmit { if !empty { go(text) } }
                        .accessibilityIdentifier("scan.text")
                } footer: {
                    Text("A link from LumenBox, or your organisation's address.")
                }
            }
            .navigationTitle("Enter manually")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Continue") { go(text) }
                        .disabled(empty)
                        .accessibilityIdentifier("scan.continue")
                }
            }
            .onAppear { focused = true }
        }
    }
}

// MARK: - The pages

/// What the pages after the scanner share: a mark, a title and what belongs under it, and the
/// buttons at the bottom, within a thumb's reach.
private struct ScanPage<Mark: View, Content: View, Actions: View>: View {
    @ViewBuilder let mark: Mark
    @ViewBuilder let content: Content
    @ViewBuilder let actions: Actions

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                mark
                    .accessibilityHidden(true)
                content
            }
            .frame(maxWidth: 480)
            .frame(maxWidth: .infinity)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
            .padding(.top, 72)
            .padding(.bottom, 24)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 6) { actions }
                .frame(maxWidth: 480)
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .background(.background)
        }
        .background(Color(uiColor: .systemBackground))
    }
}

private struct ScanPrimaryButton: View {
    let words: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(words)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }
}

private struct ScanCancelButton: View {
    let action: () -> Void

    var body: some View {
        Button(role: .cancel, action: action) {
            Text("Cancel")
                .frame(maxWidth: .infinity)
        }
        .controlSize(.large)
        .accessibilityIdentifier("scan.cancel")
    }
}

private struct ScanWaitingView: View {
    let words: LocalizedStringKey
    let cancel: (() -> Void)?

    var body: some View {
        ProgressView(words)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .systemBackground))
            .safeAreaInset(edge: .bottom) {
                if let cancel {
                    ScanCancelButton(action: cancel)
                        .padding(24)
                }
            }
    }
}

/// The one confirmation: which organisation as whom, or which Mac.
private struct ScanConfirmView: View {
    let flow: ScanFlow
    let confirmation: ScanFlow.Confirmation
    let cancel: () -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var nickname = ""

    var body: some View {
        switch confirmation.target {
        case .organisation(let server):
            organisation(server)
        case .personalMac(let relay, let fingerprint):
            personalMac(relay: relay, fingerprint: fingerprint)
        }
    }

    /// The names are shown while the app is in front only: the system's picture of an app that is
    /// behind would keep them past the code's time.
    private var hidden: RedactionReasons { scenePhase == .active ? [] : .placeholder }

    private func organisation(_ server: String) -> some View {
        let name = confirmation.name ?? server
        return ScanPage {
            ScanInitial(name: name, size: 72, shape: RoundedRectangle(cornerRadius: 18))
                .redacted(reason: hidden)
        } content: {
            Group {
                Text(L10n.format("Sign in to %@", name))
                    .font(.title2.bold())
                    .accessibilityIdentifier("scan.title")
                if name != server {
                    Text(server)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("scan.server")
                }
                if let account = confirmation.account {
                    HStack(spacing: 12) {
                        ScanInitial(name: account, size: 40, shape: Circle())
                            .accessibilityHidden(true)
                        Text(account)
                            .accessibilityIdentifier("scan.account")
                        Spacer(minLength: 0)
                    }
                    .padding(14)
                    .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 14))
                    .padding(.top, 8)
                }
            }
            .redacted(reason: hidden)
            Text("Continue only if you opened this code yourself.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.top, 8)
        } actions: {
            ScanPrimaryButton(words: confirmation.account.map { L10n.format("Sign in as %@", $0) } ?? String(localized: "Sign in")) {
                Task { await flow.confirm() }
            }
            .redacted(reason: hidden)
            .accessibilityIdentifier("scan.confirm")
            ScanCancelButton(action: cancel)
        }
    }

    private func personalMac(relay: String, fingerprint: String) -> some View {
        ScanPage {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 52))
                .foregroundStyle(.tint)
                .frame(height: 72)
        } content: {
            Text("Connect to this Mac?")
                .font(.title2.bold())
                .accessibilityIdentifier("scan.title")
            if let name = confirmation.name {
                Text(name)
                    .foregroundStyle(.secondary)
                    .redacted(reason: hidden)
                    .accessibilityIdentifier("scan.mac")
            } else {
                // A Mac from before it could say its name: the person may give it one.
                TextField("Mac name (optional)", text: $nickname)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .opacity(scenePhase == .active ? 1 : 0)
            }
            Text("Once connected, this phone can see and control LumenBox on this Mac. You can disconnect from either one at any time.")
                .font(.callout)
                .padding(14)
                .frame(maxWidth: .infinity)
                .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 14))
                .padding(.top, 8)
            Text("Continue only if you opened this code yourself.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            DisclosureGroup("Connection details") {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.format("Through %@", relay))
                    Text("Public key fingerprint (SHA-256)")
                        .foregroundStyle(.secondary)
                    Text(fingerprint)
                        .monospaced()
                        .textSelection(.enabled)
                }
                .font(.footnote)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            }
            .font(.footnote)
            .padding(.top, 8)
        } actions: {
            ScanPrimaryButton(words: String(localized: "Connect")) {
                let name = ScanFlow.macName(
                    typed: nickname, told: confirmation.name, fallback: String(localized: "Personal Mac"),
                    fingerprint: fingerprint, taken: model.installations.map(\.displayName)
                )
                Task { await flow.confirm(macName: name) }
            }
            .accessibilityIdentifier("scan.confirm")
            ScanCancelButton(action: cancel)
        }
    }
}

/// A name's first letter, where there is no picture of whom or what it names.
private struct ScanInitial<Outline: Shape>: View {
    let name: String
    let size: CGFloat
    let shape: Outline

    var body: some View {
        Text(name.prefix(1).uppercased())
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(.tint, in: shape)
    }
}

private struct ScanProblemView: View {
    let problem: ScanFlow.Problem
    let again: () -> Void
    let cancel: () -> Void

    var body: some View {
        ScanPage {
            Image(systemName: problem.image)
                .font(.system(size: 52))
                .foregroundStyle(.secondary)
                .frame(height: 72)
        } content: {
            Text(problem.title)
                .font(.title2.bold())
                .accessibilityIdentifier("scan.problem")
            problem.message
                .foregroundStyle(.secondary)
        } actions: {
            ScanPrimaryButton(words: String(localized: "Keep scanning"), action: again)
                .accessibilityIdentifier("scan.again")
            ScanCancelButton(action: cancel)
        }
    }
}
