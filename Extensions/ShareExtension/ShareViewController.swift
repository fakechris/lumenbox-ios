import LumenBoxStorage
import SwiftUI

/// The share sheet's entry (`INV-3048`): what the other app handed over goes to `ShareSheetView`.
/// Nothing is asked of a server from here; the share is put in the installation's own queue and the
/// app sends it when it is next in front.
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let providers = (extensionContext?.inputItems as? [NSExtensionItem])?.flatMap { $0.attachments ?? [] } ?? []
        // Which app shared this is said by no public API of iOS: what goes to the agent is the
        // title, the link and the words, and no source app.
        let model = ShareSheetModel(providers: providers, store: Self.openStore())
        let sheet = ShareSheetView(
            model: model,
            cancel: { [extensionContext] in
                extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            },
            sent: { [extensionContext] in extensionContext?.completeRequest(returningItems: nil) }
        )
        let host = UIHostingController(rootView: NavigationStack { sheet })
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        host.didMove(toParent: self)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }

    /// The installations' store as the app opens it: the App Group's directory, and the keychain
    /// group the app and its extensions share.
    private static func openStore() -> InstallationStore? {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.com.lumenopen.lumenbox"
        ), let keychainGroup = Bundle.main.object(
            forInfoDictionaryKey: "LumenBoxSharedKeychainAccessGroup"
        ) as? String, !keychainGroup.isEmpty else { return nil }
        return try? InstallationStore(
            keychain: SystemKeychainStore(accessGroup: keychainGroup),
            rootDirectory: container.appendingPathComponent("installations", isDirectory: true)
        )
    }
}
