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
        #expect(project.components(separatedBy: "App/PrivacyInfo.xcprivacy").count == 3)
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

    @Test func installationListKeepsExplicitTrailingRemovalAfterAddingLeadingAction() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        // The list of installations is the 我 tab's (`INV-2697`).
        let app = try String(contentsOf: root.appendingPathComponent("App/MeScreen.swift"), encoding: .utf8)

        #expect(app.contains(".swipeActions(edge: .leading, allowsFullSwipe: false)"))
        #expect(app.contains(".swipeActions(edge: .trailing, allowsFullSwipe: false)"))
        #expect(app.contains("removing = installation"))
        #expect(app.contains(".onDelete { offsets in"))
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
}
