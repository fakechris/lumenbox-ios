import CoreGraphics
import Foundation
import LumenBoxAuth
import Testing

struct ImageThumbnailTests {
    @Test func decodesImageAndRejectsInvalidOrOversizedBytes() throws {
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="))
        let thumbnail = try #require(ImageThumbnail.make(from: png))
        #expect(thumbnail.width == 1)
        #expect(thumbnail.height == 1)
        #expect(ImageThumbnail.make(from: Data("not an image".utf8)) == nil)
        let oversized = png + Data(count: Int(AgentWork.inlineImageAtMostBytes))
        #expect(ImageThumbnail.make(from: oversized) == nil)
    }
}
