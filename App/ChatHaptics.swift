import SwiftUI
import UIKit

/// The conversation's taps on the wrist (`INV-2281`): a light impact when the agent's first words of
/// a turn arrive or a process capsule opens, and a success or warning notification thump when a
/// decision is taken, a card arrives, or code is copied. Each generator is made once and kept warm.
@MainActor
enum ChatHaptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    private static let notification = UINotificationFeedbackGenerator()

    /// The agent's first words of a turn came up.
    static func firstWord() {
        light.impactOccurred()
    }

    /// A process capsule or timeline opened, a code block copied.
    static func tap() {
        light.impactOccurred()
    }

    /// Something waits on the person: a card, a question, a decision.
    static func needsYou() {
        medium.impactOccurred()
    }

    /// A decision was taken and the server took it.
    static func success() {
        notification.notificationOccurred(.success)
    }

    /// A decision was refused.
    static func failure() {
        notification.notificationOccurred(.error)
    }
}
