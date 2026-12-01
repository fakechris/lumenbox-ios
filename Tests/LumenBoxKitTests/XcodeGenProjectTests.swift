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
}
