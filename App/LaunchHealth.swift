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

    static func reconcile() {
        shared.reconcile()
        journeys.reconcile()
    }

    static var channel: String {
        #if DEBUG
        let channel = "dev"
        #else
        let channel = Bundle.main.infoDictionary?["ReleaseChannel"] as? String ?? "dev"
        #endif
        return channel
    }

    static let journeys = JourneyUploader(
        version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
        build: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "",
        channel: channel, policy: { policy }
    )

    static let shared: ReleaseHealth = {
        let info = Bundle.main.infoDictionary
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
            Text("Your administrator disabled launch and activity diagnostics.")
        } else {
            Toggle("Keep launch and activity diagnostics", isOn: $enabled)
                .onChange(of: enabled) { _, value in
                    if !value { share = false }
                    LaunchHealth.reconcile()
                }
            if enabled {
                if case .managed = HealthPolicy(enabled: true, share: true, managed: LaunchHealth.managed) {
                    Toggle("Send future launch and activity diagnostics to your organisation", isOn: $share)
                        .onChange(of: share) { LaunchHealth.reconcile() }
                }
                Text("Includes build, system version, startup and crash status, and a crash fingerprint. Also includes outcomes, time ranges and error categories for sign-in, first replies, notifications and sharing. No messages or screenshots.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}
