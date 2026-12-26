import LumenBoxStorage
import SwiftUI

/// The share sheet's entry (`INV-3048`): what the other app handed over goes to `ShareSheetView`.
/// Nothing is asked of a server from here; the share is put in the installation's own queue and the
/// app sends it when it is next in front.
final class ShareViewController: UIViewController {
    private var model: ShareSheetModel?

    override func viewDidLoad() {
        super.viewDidLoad()
        let providers = (extensionContext?.inputItems as? [NSExtensionItem])?.flatMap { $0.attachments ?? [] } ?? []
        // Which app shared this is said by no public API of iOS: what goes to the agent is the
        // title, the link and the words, and no source app.
        let model = ShareSheetModel(providers: providers, store: Self.openStore())
        self.model = model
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

    /// Gone without Cancel or Send — the host, or the system, put the sheet away: what was staged
    /// and not put in is taken back. Best effort — the process may end first, and what it leaves
    /// the next share in that installation sweeps away.
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        model?.endImport(.abandoned)
        model?.discardStaged()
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
