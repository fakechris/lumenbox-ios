import Foundation
import Testing

struct OrganisationSignInScreenTests {
    @Test func signedInStateHasACompletionActionAndOtherStatesCanCancel() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("App/OrganisationSignInScreen.swift"), encoding: .utf8)
        let toolbar = try #require(source.components(separatedBy: ".toolbar {").last)
        let toolbarContent = try #require(toolbar.components(separatedBy: ".task(id: pairing)").first)

        #expect(toolbarContent.contains("if case .signedIn = flow.phase"))
        #expect(toolbarContent.contains("Image(systemName: \"checkmark\")"))
        #expect(toolbarContent.contains(".accessibilityLabel(Text(\"Signed in\"))"))
        #expect(toolbarContent.contains("Button(\"Cancel\")"))
    }
}
