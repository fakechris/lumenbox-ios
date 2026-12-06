import LumenBoxAuth
import SwiftUI
import UIKit

/// The app's lock before the person's eyes (`AppLock`, `INV-2701`). A window of its own over
/// everything the app shows — a sheet, the keyboard, what the switcher snapshots — so nothing of
/// the app is seen while it is covered. It is put up when the app is covered, and whenever, with
/// the lock on, the app is not in front; taken down when the app is open and in front.
struct AppLockWindowKeeper: View {
    let appLock: AppLock

    @Environment(\.scenePhase) private var scenePhase
    @State private var window = AppLockWindow()

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: appLock.state, initial: true) { _, _ in update() }
            .onChange(of: appLock.enabled) { _, _ in update() }
            .onChange(of: scenePhase) { _, _ in update() }
    }

    private func update() {
        if appLock.state != .open || (appLock.enabled && scenePhase != .active) {
            window.show { await appLock.unlock(reason: AppLock.reason) }
        } else {
            window.hide()
        }
    }
}

@MainActor
private final class AppLockWindow {
    /// One for each scene the app is in: on an iPad it can be in more than one window.
    private var windows: [ObjectIdentifier: UIWindow] = [:]

    func show(unlock: @escaping @MainActor () async -> Void) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            let key = ObjectIdentifier(scene)
            guard windows[key] == nil else { continue }
            let window = UIWindow(windowScene: scene)
            window.windowLevel = .alert + 1
            window.rootViewController = UIHostingController(rootView: AppLockCover(unlock: unlock))
            window.isHidden = false
            windows[key] = window
        }
    }

    func hide() {
        for window in windows.values {
            window.isHidden = true
        }
        windows = [:]
    }
}

/// What the covered app shows: that it is covered, and the way to be recognised.
private struct AppLockCover: View {
    let unlock: @MainActor () async -> Void

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
                Text("LumenBox is locked")
                    .font(.title2.weight(.semibold))
                Button("Unlock") { Task { await unlock() } }
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}
