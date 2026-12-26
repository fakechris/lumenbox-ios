import LumenBoxHealth
import SwiftUI

@MainActor
enum LaunchHealth {
    static let enabledKey = "health.enabled"
    static let shareKey = "health.share"

    static var managed: [String: Any] {
        UserDefaults.standard.dictionary(forKey: "com.apple.configuration.managed") ?? [:]
    }

    static var policy: HealthPolicy {
        HealthPolicy(enabled: UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true,
                     share: UserDefaults.standard.bool(forKey: shareKey), managed: managed)
    }

    static let shared: ReleaseHealth = {
        let info = Bundle.main.infoDictionary
        #if DEBUG
        let channel = "dev"
        #else
        let channel = info?["ReleaseChannel"] as? String ?? "dev"
        #endif
        return ReleaseHealth(directory: URL.applicationSupportDirectory.appending(path: "LaunchHealth"),
                             version: info?["CFBundleShortVersionString"] as? String ?? "",
                             build: info?["CFBundleVersion"] as? String ?? "",
                             channel: channel, policy: { policy })
    }()
}

struct HealthControls: View {
    @AppStorage(LaunchHealth.enabledKey) private var enabled = true
    @AppStorage(LaunchHealth.shareKey) private var share = false

    var body: some View {
        if LaunchHealth.managed["HealthEnabled"] as? Bool == false {
            Text("Your administrator disabled launch diagnostics.")
        } else {
            Toggle("Keep launch diagnostics", isOn: $enabled)
                .onChange(of: enabled) { _, value in
                    if !value { share = false }
                    LaunchHealth.shared.reconcile()
                }
            if enabled {
                if case .managed = HealthPolicy(enabled: true, share: true, managed: LaunchHealth.managed) {
                    Toggle("Send future launch diagnostics to your organisation", isOn: $share)
                        .onChange(of: share) { LaunchHealth.shared.reconcile() }
                }
                Text("Includes build, system version, startup and crash status, and a crash fingerprint. No messages or screenshots.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}
