import LumenBoxSecurity
import UIKit

/// The challenge for a phone with no screen lock (`INV-2287`, `INV-2589`): two digits are shown and
/// the person types them, so nothing high-risk is done by a mis-tap. Asked for only on the way to a
/// step-up proof for a personal Mac, and presented over the top-most view controller so it still
/// appears when a draft or secret editor sheet is open.
@MainActor
final class StepUpChallengePrompt: ExplicitStepUpChallengePrompting {
    private struct Pending {
        let id: UUID
        let alert: UIAlertController
        let continuation: CheckedContinuation<String, any Error>
    }

    private let presenter: @MainActor () -> UIViewController?
    private var pending: Pending?

    init(presenter: @escaping @MainActor () -> UIViewController? = { StepUpChallengePrompt.topViewController() }) {
        self.presenter = presenter
    }

    func confirmExplicitChallenge(expectedCode: String, summary: String) async throws -> String {
        guard pending == nil, !Task.isCancelled else { throw StepUpError.cancelled }
        guard let host = presenter() else { throw StepUpError.cancelled }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: StepUpError.cancelled)
                    return
                }
                let alert = UIAlertController(
                    title: String(localized: "Confirm it is you"),
                    message: L10n.format("%@\nType the two digits: %@", summary, expectedCode),
                    preferredStyle: .alert
                )
                alert.addTextField { field in
                    field.placeholder = String(localized: "Two digits")
                    field.keyboardType = .numberPad
                    field.autocorrectionType = .no
                    field.spellCheckingType = .no
                    field.addAction(UIAction { [weak field] _ in
                        guard let field, let text = field.text else { return }
                        let digits = String(text.filter(\.isNumber).prefix(2))
                        if digits != text { field.text = digits }
                    }, for: .editingChanged)
                }
                alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { [weak self] _ in
                    self?.cancel(id: id)
                })
                alert.addAction(UIAlertAction(title: String(localized: "Confirm"), style: .default) { [weak self, weak alert] _ in
                    let entered = alert?.textFields?.first?.text ?? ""
                    self?.confirm(id: id, entered: entered)
                })
                pending = Pending(id: id, alert: alert, continuation: continuation)
                host.present(alert, animated: true)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel(id: id)
            }
        }
    }

    private func confirm(id: UUID, entered: String) {
        guard let current = pending, current.id == id else { return }
        pending = nil
        let digits = String(entered.filter(\.isNumber).prefix(2))
        current.continuation.resume(returning: digits)
    }

    private func cancel(id: UUID) {
        guard let current = pending, current.id == id else { return }
        pending = nil
        if current.alert.presentingViewController != nil, !current.alert.isBeingDismissed {
            current.alert.dismiss(animated: true)
        }
        current.continuation.resume(throwing: StepUpError.cancelled)
    }

    /// The top-most presenter on the active window, so sheets (`DraftEditor`, `SecretEditor`) do not
    /// swallow the challenge alert. Returns `nil` if another alert is already up or dismissing.
    private static func topViewController() -> UIViewController? {
        let root = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }?
            .rootViewController
        var current = root
        while let next = current?.presentedViewController, !next.isBeingDismissed {
            current = next
        }
        guard let host = current, !(host is UIAlertController), !host.isBeingDismissed else {
            return nil
        }
        return host
    }
}
