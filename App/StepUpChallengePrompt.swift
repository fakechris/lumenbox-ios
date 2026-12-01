import LumenBoxSecurity
import SwiftUI

/// The challenge for a phone with no screen lock (`INV-2287`, `INV-2589`): two digits are shown and
/// the person types them, so nothing high-risk is done by a mis-tap. Asked for only on the way to a
/// step-up proof for a personal Mac, and shown from the root view, over whatever is on screen.
@MainActor
@Observable
final class StepUpChallengePrompt: ExplicitStepUpChallengePrompting {
    struct Pending: Identifiable {
        let id = UUID()
        /// What is to be typed.
        let code: String
        /// What it is for.
        let summary: String
        var entered = ""
        let continuation: CheckedContinuation<String, any Error>
    }

    /// The challenge waiting for the person's digits.
    private(set) var pending: Pending?

    func confirmExplicitChallenge(expectedCode: String, summary: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            pending = Pending(code: expectedCode, summary: summary, continuation: continuation)
        }
    }

    /// What the person typed: digits only, two at most.
    func enter(_ text: String) {
        let digits = text.filter(\.isNumber).prefix(2)
        pending?.entered = String(digits)
    }

    func confirm() {
        guard let pending else { return }
        self.pending = nil
        pending.continuation.resume(returning: pending.entered)
    }

    func cancel() {
        guard let pending else { return }
        self.pending = nil
        pending.continuation.resume(throwing: StepUpError.cancelled)
    }
}

extension View {
    /// Shows the step-up challenge while one waits (`StepUpChallengePrompt`).
    func stepUpChallenge(_ prompt: StepUpChallengePrompt) -> some View {
        modifier(StepUpChallengeModifier(prompt: prompt))
    }
}

private struct StepUpChallengeModifier: ViewModifier {
    let prompt: StepUpChallengePrompt

    func body(content: Content) -> some View {
        content.alert(
            "Confirm it is you",
            isPresented: Binding(get: { prompt.pending != nil }, set: { if !$0 { prompt.cancel() } }),
            presenting: prompt.pending
        ) { _ in
            TextField("Two digits", text: Binding(get: { prompt.pending?.entered ?? "" }, set: { prompt.enter($0) }))
                .keyboardType(.numberPad)
            Button("Confirm") { prompt.confirm() }
            Button("Cancel", role: .cancel) { prompt.cancel() }
        } message: { pending in
            Text(L10n.format("%@\nType the two digits: %@", pending.summary, pending.code))
        }
    }
}
