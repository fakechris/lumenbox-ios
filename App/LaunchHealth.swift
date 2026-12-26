import LumenBoxHealth
import SwiftUI

@MainActor
enum LaunchHealth {
    static let enabledKey = "health.enabled"
    static let traceKey = "health.traceSends"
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
        channel: channel, traceSends: { UserDefaults.standard.bool(forKey: traceKey) }, policy: { policy }
    )

    static let shared: ReleaseHealth = {
        let info = Bundle.main.infoDictionary
        return ReleaseHealth(directory: URL.applicationSupportDirectory.appending(path: "LaunchHealth"),
                             version: info?["CFBundleShortVersionString"] as? String ?? "",
                             build: info?["CFBundleVersion"] as? String ?? "",
                             channel: channel, policy: { policy })
    }()
}

struct HealthButton: View {
    @State private var presented = false

    var body: some View {
        Button("Launch and activity diagnostics") { presented = true }
            .sheet(isPresented: $presented) {
                NavigationStack {
                    Form { HealthControls() }
                        .navigationTitle("Launch and activity diagnostics")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { presented = false }
                            }
                        }
                }
            }
    }
}

struct HealthControls: View {
    @AppStorage(LaunchHealth.enabledKey) private var enabled = true
    @AppStorage(LaunchHealth.traceKey) private var trace = false
    @AppStorage(LaunchHealth.shareKey) private var share = false
    @State private var managed = LaunchHealth.managed

    var body: some View {
        let available = HealthPolicy(enabled: true, share: true, managed: managed)
        let current = HealthPolicy(enabled: enabled, share: share, managed: managed)
        Group {
            if available != .off {
                Toggle("Keep launch and activity diagnostics", isOn: $enabled)
                    .onChange(of: enabled) { _, value in
                        if !value {
                            share = false
                            trace = false
                        }
                        LaunchHealth.reconcile()
                    }
            }
            switch current {
            case .off:
                if available == .off {
                    Text("Your administrator disabled launch and activity diagnostics.")
                } else {
                    Text("Off. Nothing is recorded or sent. Turn on to keep diagnostics on this device only.")
                }
            case .local:
                if trace {
                    Label("Launch and activity reports stay on this device. Send tracing is on.", systemImage: "iphone")
                } else {
                    Label("On this device only. Nothing is sent.", systemImage: "iphone")
                }
            case .managed(let collector):
                Label(L10n.format("New diagnostics are sent to your organisation at %@", collector.destination), systemImage: "building.2")
            }
            if current != .off {
                Toggle("Trace future sends on each host", isOn: $trace)
                    .onChange(of: trace) { LaunchHealth.reconcile() }
                Text("Each host receives a random ID and submission time with each message. Retries reuse them for up to 15 minutes. No message text is added to diagnostics.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if enabled, case .managed(let collector) = available {
                Toggle("Send future launch and activity diagnostics to your organisation", isOn: $share)
                    .onChange(of: share) { LaunchHealth.reconcile() }
                if !share {
                    Text(L10n.format("If you share, new diagnostics will go to %@", collector.destination))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("What gets recorded").font(.headline)
                Text("App version, build, channel, system version, launch and crash status, safe mode and crash fingerprints.")
                Text("Sign-in, first replies, notification wakes and sharing: outcomes, time ranges and error categories. No messages or screenshots.")
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("When you turn diagnostics off").font(.headline)
                Text("This clears local launch, crash and activity records and cancels pending uploads. It does not delete reports already sent to your organisation.")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            managed = LaunchHealth.managed
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            managed = LaunchHealth.managed
        }
    }
}
