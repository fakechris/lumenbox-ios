import Foundation
import Testing

@Test func retryOnlyForTransientUploadFailures() {
    #expect(UploadPolicy.canRetry(InstallationProblem.offline))
    #expect(UploadPolicy.canRetry(InstallationProblem.refused(code: "api-rate-limited", message: "", status: 429)))
    #expect(UploadPolicy.canRetry(UploadRefused(reason: .boxNotRunning)))
    #expect(!UploadPolicy.canRetry(UploadRefused(reason: .typeRefused)))
    #expect(!UploadPolicy.canRetry(UploadRefused(reason: .tooLarge(kind: .file, limitBytes: 1))))
    #expect(!UploadPolicy.canRetry(InstallationProblem.accessRemoved))
    #expect(!UploadPolicy.canRetry(CancellationError()))
}
@testable import LumenBoxAuth

/// What may be uploaded, as the contract says of it (`UploadPolicy`, `INV-2666`): an image 10 MB,
/// a voice note or another file 20 MB, told by the type; and the server's own three refusals read
/// back by their codes.
@Suite("What may be uploaded", .timeLimit(.minutes(1)))
struct UploadPolicyTests {
    private static let mb = 1024 * 1024

    @Test("The kind is the type's first part")
    func kindByType() {
        #expect(UploadPolicy.kind(ofMIME: "image/png") == .image)
        #expect(UploadPolicy.kind(ofMIME: "IMAGE/HEIC") == .image, "whatever its case")
        #expect(UploadPolicy.kind(ofMIME: "audio/m4a; charset=binary") == .voiceNote, "parameters are not the type")
        #expect(UploadPolicy.kind(ofMIME: "application/pdf") == .file)
        #expect(UploadPolicy.kind(ofMIME: "") == .file)
    }

    @Test("An image may be 10 MB, a voice note or another file 20 MB, and no byte more")
    func limits() {
        #expect(UploadPolicy.limit(for: .image) == 10 * Self.mb)
        #expect(UploadPolicy.limit(for: .voiceNote) == 20 * Self.mb)
        #expect(UploadPolicy.limit(for: .file) == 20 * Self.mb)

        #expect(UploadPolicy.refusal(bytes: 10 * Self.mb, mimeType: "image/png") == nil, "at the limit is allowed")
        #expect(UploadPolicy.refusal(bytes: 10 * Self.mb + 1, mimeType: "image/png")
            == .tooLarge(kind: .image, limitBytes: 10 * Self.mb))
        #expect(UploadPolicy.refusal(bytes: 20 * Self.mb + 1, mimeType: "audio/m4a")
            == .tooLarge(kind: .voiceNote, limitBytes: 20 * Self.mb))
        #expect(UploadPolicy.refusal(bytes: 20 * Self.mb + 1, mimeType: "video/quicktime")
            == .tooLarge(kind: .file, limitBytes: 20 * Self.mb))
        #expect(UploadPolicy.refusal(bytes: 11 * Self.mb, mimeType: "application/octet-stream") == nil, "not an image: 20 MB")
    }

    @Test("The server's own refusals of an upload are read by their codes, by the type sent; any other stays what it was")
    func refusalsByCode() {
        #expect(UploadRefused.of(.refused(code: "upload-too-large", message: "larger", status: 413), mimeType: "image/jpeg")
            == UploadRefused(reason: .tooLarge(kind: .image, limitBytes: 10 * Self.mb)))
        #expect(UploadRefused.of(.refused(code: "upload-type-refused", message: "not this type", status: 415), mimeType: "image/png")
            == UploadRefused(reason: .typeRefused))
        #expect(UploadRefused.of(.refused(code: "box-not-running", message: "asleep", status: 503), mimeType: "text/plain")
            == UploadRefused(reason: .boxNotRunning))
        #expect(UploadRefused.of(.refused(code: "api-scope-needed", message: "no scope", status: 403), mimeType: "image/png") == nil)
        #expect(UploadRefused.of(.refused(code: "http-413", message: "", status: 413), mimeType: "image/png") == nil, "a 413 that is not the server's own words")
        #expect(UploadRefused.of(.offline, mimeType: "image/png") == nil)
        #expect(UploadRefused.of(.accessRemoved, mimeType: "image/png") == nil)
    }
}
