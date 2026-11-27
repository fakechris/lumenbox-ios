import SwiftUI
import LumenBoxStorage

@main
struct LumenBoxApp: App {
    var body: some Scene {
        WindowGroup {
            InstallationsRootView()
        }
    }
}

struct InstallationsRootView: View {
    var body: some View {
        NavigationStack {
            ContentUnavailableView(
                "Connect an Installation",
                systemImage: "qrcode.viewfinder",
                description: Text("Scan a personal Mac pairing QR code or sign in to an organisation server.")
            )
            .navigationTitle("LumenBox")
        }
    }
}
