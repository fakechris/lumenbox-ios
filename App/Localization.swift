import LumenBoxAuth
import LumenBoxDesktop
import LumenBoxStorage
import SwiftUI

/// The app's words in the person's language (`App/Localizable.xcstrings`: English is the source,
/// Simplified Chinese the first translation).
///
/// A string literal handed to SwiftUI (`Text("…")`, `Button("…")`, `Label("…", systemImage:)`, a
/// navigation title, …) is looked up in the catalog as it is; so is one written as
/// `String(localized: "…")`. Anything with a variable in it goes through `L10n.format`, with a key
/// that holds `%@` / `%lld` where the variable goes — never Swift interpolation, which would make a
/// different key for every value. `LocalizationTests` reads the sources and the catalog and fails
/// when a sentence is missing from either side or has no Chinese.
enum L10n {
    /// A sentence from the catalog with its variables filled in.
    static func format(_ key: String.LocalizationValue, _ arguments: CVarArg...) -> String {
        String(format: String(localized: key), arguments: arguments)
    }
}

/// Leaving an account on this phone, said the same wherever it is asked for (`INV-2666`): an
/// organisation is signed out of, a Mac is disconnected. The account is named in the question, and what
/// goes with it is said under it: what this phone kept, and the words written here that were not sent.
enum LeavingCopy {
    /// The button that asks, where the account is named beside it, and the one that answers.
    static func action(_ kind: InstallationConnection.Kind) -> String {
        kind == .personalMac ? String(localized: "Disconnect") : String(localized: "Sign out")
    }

    /// The question; the button at the foot of the page says it too, without asking.
    static func question(_ installation: InstallationConnection) -> String {
        installation.kind == .personalMac
            ? L10n.format("Disconnect %@?", installation.displayName)
            : L10n.format("Sign out of %@?", installation.displayName)
    }

    static func button(_ installation: InstallationConnection) -> String {
        installation.kind == .personalMac
            ? L10n.format("Disconnect %@", installation.displayName)
            : L10n.format("Sign out of %@", installation.displayName)
    }

    static func message(for installation: InstallationConnection, unsent: Int) -> String {
        let goes = installation.kind == .personalMac
            ? String(localized: "This phone no longer reaches it, and what it kept here is deleted. The Mac itself stays as it is.")
            : String(localized: "This phone no longer gets its messages, and what it kept here is deleted. Nothing in the organisation changes.")
        guard unsent > 0 else { return goes }
        return goes + "\n\n" + L10n.format("Unsent messages and drafts you will lose: %lld", unsent)
    }
}

/// What became of the shares the sheet put in, when the app came to the front (`INV-3048`).
enum ShareReportCopy {
    static func title(_ report: ShareOutboxReport) -> String {
        report.undelivered.isEmpty ? String(localized: "Shares sent") : String(localized: "Some shares were not sent")
    }

    static func message(_ report: ShareOutboxReport) -> String {
        var lines: [String] = []
        if report.sent > 0 {
            lines.append(L10n.format("Sent from the queue: %lld.", report.sent))
        }
        for one in report.undelivered {
            lines.append(L10n.format("%@: %@", one.target, reason(one.reason)))
        }
        return lines.joined(separator: "\n")
    }

    static func reason(_ reason: ShareOutboxReport.Reason) -> String {
        switch reason {
        case .gone:
            String(localized: "This agent or conversation is no longer there.")
        case .refused(let code):
            L10n.format("The server refused it (%@).", code)
        case .typeRefused:
            String(localized: "The server takes no file of this kind.")
        // The kind — a file, or an image — says the same here.
        case .tooLarge:
            String(localized: "A file is larger than the server takes.")
        case .filesMissing:
            String(localized: "Its files were no longer on this phone.")
        }
    }
}

extension PersonalMacFlow.Problem {
    /// A sentence for the person.
    var message: LocalizedStringKey {
        switch self {
        case .notAPairingCode:
            "That isn't a code from your Mac. Show the code on the Mac and try again."
        case .leakedInQuery:
            "This link can't be used. Scan the code on the Mac instead."
        case .expiredCode:
            "This code has expired. Scan the one showing on the Mac now."
        case .alreadyPaired:
            "This Mac is already connected. Choose it in Conversations."
        case .macRefused:
            "This code no longer works. Show a new one on the Mac."
        case .couldNotReach:
            "The Mac could not be reached. Check that it is awake and on the same Wi-Fi as this phone, or set up to be used away from it."
        case .unexpected:
            "Could not connect. Try again."
        }
    }
}

extension OrganisationSignInFlow.AddressProblem {
    var message: LocalizedStringKey {
        switch self {
        case .notAnAddress:
            "Enter your organisation's address, like box.example.com."
        }
    }
}

extension OrganisationSignInFlow.Problem {
    /// A sentence for the person. A refusal's own message is the server's, in the person's language.
    var message: Text {
        switch self {
        case .notAnOrganisation:
            Text("This is someone's personal LumenBox, not an organisation. To connect to a Mac, scan the code it shows.")
        case .noSignInChannel:
            Text("This organisation hasn't turned on sign-in for phones yet. Ask its admins.")
        case .accessRemoved:
            Text("This device no longer has access to the organisation.")
        case .pairingCodeForAnotherServer:
            Text("This code is for another organisation.")
        case .refused(let code, let message):
            if message.isEmpty {
                Text(L10n.format("The organisation refused the sign-in (%@).", code))
            } else {
                Text(verbatim: message)
            }
        case .couldNotReach:
            Text("The organisation could not be reached. Check the address and your connection.")
        case .joinWaitOver:
            Text("Sign in again. If you were approved you go straight in, and if not your request is sent again.")
        case .joinDeclined:
            Text("If you think it should be approved, talk to one of your organisation's admins, then ask again.")
        case .unexpected:
            Text("The sign-in could not be finished. Try again.")
        }
    }
}

extension DeviceSessionError {
    /// A sentence for the person. A refusal's own message is the server's.
    var sentence: String {
        switch self {
        case .signInRequired:
            String(localized: "Sign in to the organisation again.")
        case .accessRemoved:
            String(localized: "This device no longer has access to the organisation.")
        case .pairingOfferForAnotherServer:
            String(localized: "This code is for another organisation.")
        case .refused(let code, let message), .temporarilyUnavailable(_, let code, let message):
            message.isEmpty ? L10n.format("The organisation refused the request (%@).", code) : message
        case .unexpectedResponse:
            String(localized: "The organisation answered in a way this app does not understand. Update the app.")
        }
    }
}

extension ScanFlow.Problem {
    var title: LocalizedStringKey {
        switch self {
        case .notOurs:
            "This isn't a LumenBox code"
        case .nothingInPicture:
            "There's no QR code in this photo"
        case .expired:
            "This code has expired"
        case .used:
            "This code was already used"
        case .unknown:
            "This code doesn't work"
        case .waitingForAdmins:
            "Waiting for the Admins"
        case .organisation:
            "Could not sign in"
        case .personalMac(.alreadyPaired):
            "This Mac is already connected"
        case .personalMac:
            "Could not connect to the Mac"
        }
    }

    /// One sentence on what to do. Nothing here names what the code was for.
    var message: Text {
        switch self {
        case .notOurs, .nothingInPicture:
            Text("Open LumenBox on your computer, choose the QR code icon, then scan the code it shows.")
        case .expired:
            Text("The code changes every two minutes. Scan the one showing now.")
        case .used:
            Text("Each code works once. Show a new one and scan that.")
        case .unknown:
            Text("It may have been replaced. Scan the one showing now.")
        case .waitingForAdmins(let message):
            Text(verbatim: message)
        case .organisation(let problem):
            problem.message
        case .personalMac(let problem):
            Text(problem.message)
        }
    }

    var image: String {
        switch self {
        case .expired: "clock"
        case .notOurs, .nothingInPicture, .used, .unknown: "qrcode"
        case .waitingForAdmins: "person.crop.circle.badge.clock"
        case .organisation: "exclamationmark.bubble"
        case .personalMac: "desktopcomputer.trianglebadge.exclamationmark"
        }
    }
}

extension PairingCamera.Event.Unavailable {
    /// A sentence for the person, with what to do instead.
    var message: LocalizedStringKey {
        switch self {
        case .none:
            "This device has no camera the app can use. Choose another way below."
        case .cannotRead:
            "This device's camera cannot read QR codes. Choose another way below."
        }
    }
}

extension InboxFlow.Problem {
    /// A sentence for the person. A refusal's own message is the server's, in the person's language.
    var message: Text {
        switch self {
        case .offline:
            Text("Could not reach the server. What you answered is kept to be sent later, unless it was a secret.")
        case .accessRemoved:
            Text("This device no longer has access to the organisation.")
        case .refused(let code, let message, _):
            if message.isEmpty {
                Text(L10n.format("The server refused it (%@).", code))
            } else {
                Text(verbatim: message)
            }
        case .notSignedIn:
            Text("Sign in again to answer from here.")
        case .stepUpUnavailable:
            Text("This phone has no key for confirming high-risk answers. Sign out and in again to get one.")
        case .stepUpCancelled:
            Text("Cancelled. Nothing was sent.")
        case .screenLockRequired(let hint):
            Text(L10n.format("This phone has no screen lock, which the organisation requires. Set one in %@, then try again.", hint))
        case .keyChanged:
            Text("Face ID or Touch ID changed since you signed in. Sign out and in again to answer high-risk requests.")
        case .stepUpRejected:
            Text("The server did not accept this phone's confirmation key. Sign out and in again to register it.")
        case .challengeMismatch:
            Text("The digits did not match. Try again.")
        case .wordsMissing:
            Text("Write something first.")
        case .notAllowedHere:
            Text("This cannot be done here: the item no longer offers it, or it is a kind this app was not built with. Nothing was changed.")
        case .busy:
            Text("Another answer is still on its way. Wait for it, then try again.")
        case .notWritable:
            Text("This sign-in can read the conversation but not write in it.")
        case .unexpected:
            Text("That did not go through. Try again.")
        }
    }
}

extension ReadOnlyDesktopAgentsFlow.Problem {
    /// A sentence for the person. A refusal's own message is the server's, in the person's language.
    var message: Text {
        switch self {
        case .accessRemoved:
            Text("This device no longer has access to the organisation.")
        case .notSignedIn:
            Text("Sign in again to see the desktops here.")
        case .disconnected:
            Text("The Mac is not connected right now. Wait for it to reconnect, then try again.")
        case .refused(let code, let message):
            if message.isEmpty {
                Text(L10n.format("The server refused it (%@).", code))
            } else {
                Text(verbatim: message)
            }
        case .offline:
            Text("Could not reach the server. Check your connection and try again.")
        case .unexpected:
            Text("Could not load the list of desktops. Try again.")
        }
    }
}

extension ReadOnlyDesktopViewerCopy {
    /// Localised copy backed by `App/Localizable.xcstrings` (`INV-2614`).
    static var localized: ReadOnlyDesktopViewerCopy {
        ReadOnlyDesktopViewerCopy(
            simulatedTitle: String(localized: "Simulated desktop fixture"),
            liveTitle: String(localized: "Live desktop"),
            agentPickerLabel: String(localized: "Agent"),
            watchButton: String(localized: "Watch"),
            connectingButton: String(localized: "Connecting…"),
            refreshButton: String(localized: "Refresh"),
            disconnectButton: String(localized: "Disconnect"),
            resetViewButton: String(localized: "Reset view"),
            canvasAccessibilityLabel: String(localized: "Read-only desktop image. Gestures only pan and zoom this image."),
            frameCaption: { desktopName, width, height in
                L10n.format("%@ · %lld×%lld", desktopName, width, height)
            },
            statusText: { status in
                switch status {
                case .chooseDesktop:
                    String(localized: "Choose a desktop to watch.")
                case .noDesktopAvailable:
                    String(localized: "No desktop available.")
                case .simulatedPreview:
                    String(localized: "Simulated preview · view only")
                case .requestingTicket:
                    String(localized: "Requesting a 60-second view ticket…")
                case .connecting:
                    String(localized: "Connecting to the read-only desktop…")
                case .watching(let desktopName, let frameNumber):
                    L10n.format("Watching · %@ · frame %llu", desktopName, frameNumber)
                case .streamEnded:
                    String(localized: "Desktop stream ended. Select Watch to reconnect.")
                case .streamFailed:
                    String(localized: "Could not read the desktop stream. Select Watch to reconnect.")
                case .ticketFailed:
                    String(localized: "Could not request a desktop view ticket. Confirm the agent is available, then try again.")
                case .refreshFailed:
                    String(localized: "Could not refresh the read-only desktop.")
                case .reconnecting(let attempt, let tries):
                    L10n.format("Desktop stream dropped. Connecting again · try %lld of %lld.", attempt, tries)
                case .disconnected:
                    String(localized: "Desktop disconnected. Select Watch to reconnect.")
                }
            },
            emptyStateTitle: { state in
                switch state {
                case .noAgents:
                    String(localized: "No agents available")
                case .noDesktop:
                    String(localized: "No desktop available")
                case .readyToWatch:
                    String(localized: "No desktop frame")
                }
            },
            emptyStateGuidance: { state in
                switch state {
                case .noAgents:
                    String(localized: "Connect an agent with a desktop to start a read-only session.")
                case .noDesktop:
                    String(localized: "None of the available agents currently has a desktop. Connect a desktop-capable agent to start a read-only session.")
                case .readyToWatch:
                    String(localized: "Choose a desktop and select Watch. Disconnect is available while connecting.")
                }
            }
        )
    }
}

extension DesktopClipboardCopy {
    /// Localised copy backed by `App/Localizable.xcstrings` (`INV-2668`).
    static var localized: DesktopClipboardCopy {
        DesktopClipboardCopy(
            pasteButton: String(localized: "Paste to desktop"),
            copyButton: String(localized: "Copy from desktop"),
            working: String(localized: "Using the desktop clipboard…"),
            needsDriveRole: String(localized: "Using the desktop clipboard takes a driver or an Admin."),
            needsScope: String(localized: "This sign-in does not include the desktop clipboard. Ask your admin to update LumenBox, then sign in again."),
            outcome: { outcome in
                switch outcome {
                case .pasted:
                    String(localized: "Pasted into the desktop.")
                case .copiedToDesktop:
                    String(localized: "Text is on the desktop's clipboard. Update the sandbox there for it to paste directly.")
                case .desktopClipboardEmpty:
                    String(localized: "The desktop clipboard is empty.")
                case .copiedToPhone:
                    String(localized: "Copied to this phone.")
                }
            },
            problem: { problem in
                switch problem {
                case .emptyClipboard:
                    String(localized: "The phone's clipboard is empty. Copy text first.")
                case .scopeNeeded:
                    String(localized: "This sign-in does not include the desktop clipboard. Ask your admin to update LumenBox, then sign in again.")
                case .driveRoleRequired:
                    String(localized: "Using the desktop clipboard takes a driver or an Admin.")
                case .desktopUnavailable:
                    String(localized: "The desktop is unavailable. Start the sandbox or reconnect, then try again.")
                case .serverTooOld:
                    String(localized: "Update the LumenBox server to use the desktop clipboard.")
                case .desktopNotFound:
                    String(localized: "This desktop can no longer be reached. Choose another, or ask your admin for access.")
                case .desktopFailed:
                    String(localized: "The desktop clipboard could not be used. Check the connection and try again.")
                case .accessRemoved:
                    String(localized: "This device no longer has access to the organisation.")
                case .notSignedIn:
                    String(localized: "Sign in again to use the desktop clipboard.")
                case .offline:
                    String(localized: "Could not reach the server. Check your connection and try again.")
                case .disconnected:
                    String(localized: "The Mac is not connected right now. Wait for it to reconnect, then try again.")
                case .unexpected:
                    String(localized: "The desktop clipboard could not be used. Try again.")
                }
            }
        )
    }
}
