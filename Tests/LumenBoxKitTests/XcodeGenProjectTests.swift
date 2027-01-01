import Foundation
import Testing

struct XcodeGenProjectTests {
    @Test func notificationServiceBundleIdentifierIsNestedUnderTheApp() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let project = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        let extensionTarget = try #require(project.components(separatedBy: "  LumenBoxNotificationService:").last)
        let extensionSettings = try #require(extensionTarget.components(separatedBy: "    sources:").first)
        let appBundleIdentifier = "com.lumenopen.LumenBox"
        let extensionBundleIdentifier = "com.lumenopen.LumenBox.LumenBoxNotificationService"

        #expect(extensionSettings.contains("PRODUCT_BUNDLE_IDENTIFIER: \(extensionBundleIdentifier)"))
        #expect(extensionBundleIdentifier.hasPrefix("\(appBundleIdentifier)."))
    }

    @Test func notificationTargetsShareAppKeychainAndDeclareRequiredReasonAPIs() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let project = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        let extensionTarget = try #require(project.components(separatedBy: "  LumenBoxNotificationService:").last)
        let sharedAccessGroup = "$(AppIdentifierPrefix)com.lumenopen.LumenBox"

        #expect(extensionTarget.contains("keychain-access-groups:"))
        #expect(extensionTarget.contains(sharedAccessGroup))
        #expect(extensionTarget.contains("LumenBoxSharedKeychainAccessGroup: \"\(sharedAccessGroup)\""))
        // Once by each target: the app, the notification extension and the share extension.
        #expect(project.components(separatedBy: "App/PrivacyInfo.xcprivacy").count == 4)
        #expect(project.contains("App/PushPreferences.xcstrings"))

        let manifestURL = root.appendingPathComponent("App/PrivacyInfo.xcprivacy")
        let manifestData = try Data(contentsOf: manifestURL)
        let manifest = try #require(
            PropertyListSerialization.propertyList(from: manifestData, options: [], format: nil) as? [String: Any]
        )
        let accessedAPIs = try #require(manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        #expect(accessedAPIs.contains { api in
            api["NSPrivacyAccessedAPIType"] as? String == "NSPrivacyAccessedAPICategoryUserDefaults"
                && (api["NSPrivacyAccessedAPITypeReasons"] as? [String])?.contains("CA92.1") == true
        })
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Scripts/validate-ios-push-build.sh").path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("App/PushPreferences.xcstrings").path))
    }

    @Test func shareExtensionIsNestedUnderTheAppAndSharesItsKeychainAndGroup() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let project = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        // The share extension's own lines of the spec: up to the target written after it.
        let afterShare = try #require(project.components(separatedBy: "  LumenBoxShareExtension:").last)
        let shareTarget = try #require(afterShare.components(separatedBy: "  LumenBoxNotificationService:").first)
        let app = try #require(project.components(separatedBy: "  LumenBoxShareExtension:").first)
        let sharedAccessGroup = "$(AppIdentifierPrefix)com.lumenopen.LumenBox"

        // Embedded in the app, so the app's build builds it (`ci.yml` builds the app's scheme).
        #expect(app.contains("- target: LumenBoxShareExtension\n        embed: true"))
        #expect(shareTarget.contains("PRODUCT_BUNDLE_IDENTIFIER: com.lumenopen.LumenBox.LumenBoxShareExtension"))
        #expect(shareTarget.contains("keychain-access-groups:"))
        #expect(shareTarget.contains(sharedAccessGroup))
        #expect(shareTarget.contains("LumenBoxSharedKeychainAccessGroup: \"\(sharedAccessGroup)\""))
        #expect(shareTarget.contains("- group.com.lumenopen.lumenbox"))
        #expect(shareTarget.contains("com.apple.share-services"))
        #expect(shareTarget.contains("NSExtensionPrincipalClass: $(PRODUCT_MODULE_NAME).ShareViewController"))
        // Offered for text, one address, images and files; the counts together may not pass sixteen.
        #expect(shareTarget.contains("NSExtensionActivationSupportsText: true"))
        let counted = try NSRegularExpression(pattern: "WithMaxCount: (\\d+)").matches(
            in: shareTarget, range: NSRange(shareTarget.startIndex..., in: shareTarget)
        ).compactMap { match -> Int? in
            Range(match.range(at: 1), in: shareTarget).flatMap { Int(shareTarget[$0]) }
        }
        // An address, images and files.
        #expect(counted.count == 3)
        #expect(counted.reduce(0, +) <= 16)
        #expect(shareTarget.contains("path: App/Localizable.xcstrings"))
    }

    @Test func installationListKeepsExplicitTrailingRemovalAfterAddingLeadingAction() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        // The list of installations is the 我 tab's (`INV-2697`).
        let app = try String(contentsOf: root.appendingPathComponent("App/MeScreen.swift"), encoding: .utf8)

        #expect(app.contains(".swipeActions(edge: .leading, allowsFullSwipe: false)"))
        #expect(app.contains(".swipeActions(edge: .trailing, allowsFullSwipe: false)"))
        #expect(app.contains("Button(LeavingCopy.action(installation.kind), role: .destructive) {"))
        #expect(app.contains("leaving = installation"), "a swipe asks; it does not leave by itself")
    }

    @Test func pushPreferencesLoadCurrentRedactionAndSaveExplicitUserEdits() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let screen = try String(contentsOf: root.appendingPathComponent("App/PushPreferencesScreen.swift"), encoding: .utf8)

        #expect(screen.contains("let reloaded = store.reloadConnectionsFromDisk()"))
        #expect(screen.contains("store.connection(byId: connection.id)?.redactLockScreenNotifications ?? true"))
        #expect(screen.contains(": true"))
        #expect(screen.contains("private var quietFromBinding"))
        #expect(screen.contains("private var quietUntilBinding"))
        #expect(screen.contains("selection: quietFromBinding"))
        #expect(screen.contains("selection: quietUntilBinding"))
        #expect(!screen.contains(".onChange(of: quietHoursEnabled)"))
    }

    @Test func theComposerOpensAScrollableFailedUploadsSheet() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let screen = try String(contentsOf: root.appendingPathComponent("App/ConversationScreen.swift"), encoding: .utf8)
        let sheet = try #require(screen.range(of: ".sheet(isPresented: $showingFailedUploads)"))
        #expect(screen[sheet.upperBound...].contains("List(failedUploads)"))
        #expect(!screen[..<sheet.lowerBound].contains("ForEach(failedUploads)"))
    }

    @Test func boardUsesSharedPreviewWithSaveOrShare() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let board = try String(contentsOf: root.appendingPathComponent("App/BoardScreen.swift"), encoding: .utf8)
        let preview = try String(contentsOf: root.appendingPathComponent("App/NeedDockView.swift"), encoding: .utf8)
        #expect(board.contains("DeliverablePreviewSheet(file: file)"))
        #expect(preview.contains("ShareLink(item: file.url)"))
        #expect(preview.contains("Label(\"Save or share…\""))
    }
}
