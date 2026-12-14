import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxStorage

/// What becomes of what the other app handed over (`INV-3048`): the page's title, its address and
/// the text told apart; the files kept one at a time under the server's own limits; everything cut
/// to what the contract takes; and where it goes in what is sent.
@Suite("Share intake") struct ShareIntakeTests {
    private let researcher = ShareTarget.agent(id: "agent-1", name: "Researcher")
    private let thread = ShareTarget.conversation(id: "c-7", title: "Tuesday's launch")
    private let address = "https://example.net/a"

    private func file(_ name: String = "photo.png", _ mimeType: String = "image/png", _ bytes: Int, slot: Int = 0) -> SharedItem {
        .file(ShareFile(name: name, mimeType: mimeType, byteCount: bytes, slot: slot))
    }

    private var megabyte: Int { 1024 * 1024 }

    private func record(_ plan: SharePlan, _ target: ShareTarget) -> ShareRecord {
        ShareRecord(
            id: "s-1", target: target, words: plan.words, material: plan.material, files: plan.files,
            notices: plan.notices, clientMessageId: "c-1", fileMessageId: "c-2", sessionID: nil,
            at: Date(timeIntervalSince1970: 0)
        )
    }

    // MARK: - The page and the text

    @Test("A page from a browser: the address is the page's and the title the page's; the person's words are their own")
    func page() {
        let plan = ShareIntake.plan(
            [.link(url: address, title: "A page"), .text(address)], sourceApp: "Safari", note: "  帮我总结 \n", for: researcher
        )
        #expect(plan.words == "帮我总结")
        #expect(plan.material == ShareMaterial(sourceApp: "Safari", title: "A page", url: address, text: nil))
        #expect(plan.files.isEmpty)
        #expect(plan.notices.isEmpty)
        #expect(ShareComposition.opening(record(plan, researcher)) == StartConversation(
            clientMessageId: "c-1", agentId: "agent-1", text: "帮我总结", attachmentIds: nil,
            forwardedContext: ForwardedContext(sourceApp: "Safari", title: "A page", url: address, records: nil)
        ))
    }

    @Test("An address alone is a page without a title; nothing of it is repeated as text")
    func addressAlone() {
        let plan = ShareIntake.plan([.link(url: address, title: nil), .text(address)], sourceApp: "Safari", note: "", for: researcher)
        #expect(plan.material == ShareMaterial(sourceApp: "Safari", title: nil, url: address, text: nil))
    }

    @Test("A title handed over as the title and again as the text is said once")
    func titleSaidOnce() {
        let plan = ShareIntake.plan([.link(url: address, title: "A page"), .text("A page")], sourceApp: "Safari", note: "", for: researcher)
        #expect(plan.material == ShareMaterial(sourceApp: "Safari", title: "A page", url: address, text: nil))
    }

    @Test("A title with the address under it, handed over as one text, is the page")
    func titleAndAddressAsText() {
        let plan = ShareIntake.plan(
            [.link(url: address, title: nil), .text("A page\n\(address)")], sourceApp: "Notes", note: "", for: researcher
        )
        #expect(plan.material == ShareMaterial(sourceApp: "Notes", title: "A page", url: address, text: nil))
    }

    @Test("Text is the other app's words, kept whole")
    func textAlone() {
        let plan = ShareIntake.plan([.text(" 张三 10:02\n下午三点开会\n\n李四 10:03\n收到 ")], sourceApp: nil, note: "", for: researcher)
        #expect(plan.material == ShareMaterial(sourceApp: nil, title: nil, url: nil, text: "张三 10:02\n下午三点开会\n\n李四 10:03\n收到"))
        #expect(ShareComposition.forwarded(plan.material) == ForwardedContext(
            sourceApp: nil, title: nil, url: nil, records: [ForwardedRecord(text: "张三 10:02\n下午三点开会\n\n李四 10:03\n收到")]
        ))
    }

    @Test("A second address is no page of its own: it goes as a line of the text")
    func secondAddress() {
        let plan = ShareIntake.plan(
            [.link(url: address, title: nil), .link(url: "https://example.net/b", title: nil), .text(address)],
            sourceApp: "Safari", note: "", for: researcher
        )
        #expect(plan.material == ShareMaterial(sourceApp: "Safari", title: nil, url: address, text: "https://example.net/b"))
    }

    @Test("Nothing handed over and nothing said is nothing to share")
    func nothing() {
        let plan = ShareIntake.plan([.text("  \n")], sourceApp: "Notes", note: " ", for: researcher)
        #expect(plan.isEmpty)
        #expect(ShareIntake.plan([file("empty.txt", "text/plain", 0)], sourceApp: nil, note: "", for: researcher).isEmpty)
        #expect(!ShareIntake.plan([file("a.txt", "text/plain", 3)], sourceApp: nil, note: "", for: researcher).isEmpty)
    }

    // MARK: - Cut to what the contract takes

    @Test("Words past what a message may hold are cut, and it is said; the page still goes whole")
    func wordsCut() {
        let plan = ShareIntake.plan(
            [.link(url: address, title: "A page"), .text(String(repeating: "字", count: 25_000))],
            sourceApp: "Safari", note: String(repeating: "a", count: 20_001), for: researcher
        )
        #expect(plan.words.count == 20_000)
        #expect(plan.material.text?.count == 20_000)
        #expect(plan.notices == [.cutWords, .cutText])
        #expect(ShareComposition.records(plan.material.text ?? "", limits: ShareLimits()).allSatisfy { $0.text.count <= 4_000 })
    }

    @Test("To a conversation the person picked it is all one text: the words first, then the page, then what was shared")
    func oneTextToAConversation() {
        let plan = ShareIntake.plan(
            [.link(url: address, title: "A page"), .text("First line.\nSecond line.")],
            sourceApp: "Safari", note: "帮我总结", for: thread
        )
        #expect(ShareComposition.message(record(plan, thread)) == "帮我总结\n\nA page\nFirst line.\nSecond line.\n\(address)")
        #expect(ShareComposition.opening(record(plan, thread)) == nil)
    }

    @Test("An address the text already says is not written twice, nor a title it starts with")
    func notSaidTwice() {
        let material = ShareMaterial(sourceApp: nil, title: "See \(address)", url: address, text: nil)
        #expect(ShareComposition.message(record(SharePlan(words: "", material: material, files: [], notices: []), thread))
            == "See \(address)")
    }

    @Test("A title the text already has is not written twice above it")
    func titleInsideTheText() {
        let material = ShareMaterial(sourceApp: nil, title: "A page", url: nil, text: "A page\n\nThe first paragraph.")
        #expect(ShareComposition.message(record(SharePlan(words: "", material: material, files: [], notices: []), thread))
            == "A page\n\nThe first paragraph.")
    }

    @Test("To a conversation, the text gets what the words, the title and the address leave of one message")
    func textRoomToAConversation() {
        let long = String(repeating: "b", count: 30_000)
        let plan = ShareIntake.plan(
            [.link(url: address, title: "A page"), .text(long)], sourceApp: "Safari", note: "帮我总结", for: thread
        )
        let room = 20_000 - 4 - 2 - 6 - 1 - address.count - 1
        #expect(plan.material.text?.count == room)
        #expect(plan.notices == [.cutText])
        #expect(ShareComposition.message(record(plan, thread)).count <= 20_000)
    }

    @Test("A note that would fill a message leaves room for the page it shares: the words give way, and it is said")
    func noteGivesWayToThePage() {
        let plan = ShareIntake.plan([.link(url: address, title: "A page")], sourceApp: "Safari", note: String(repeating: "a", count: 20_000), for: thread)
        #expect(plan.words.count == 19_970)
        #expect(plan.notices == [.cutWords])
        #expect(plan.material.url == address)
        #expect(ShareComposition.message(record(plan, thread)).count == 20_000)
    }

    @Test("A note of 19,970 characters goes whole with its page: exactly one message, nothing cut")
    func noteExactlyFitting() {
        let plan = ShareIntake.plan([.link(url: address, title: "A page")], sourceApp: "Safari", note: String(repeating: "a", count: 19_970), for: thread)
        #expect(plan.words.count == 19_970)
        #expect(plan.notices.isEmpty)
        #expect(ShareComposition.message(record(plan, thread)).count == 20_000)
    }

    @Test("With no page and no text, the words may have the whole message")
    func wordsAloneMayFillIt() {
        let plan = ShareIntake.plan([], sourceApp: nil, note: String(repeating: "a", count: 20_000), for: thread)
        #expect(plan.words.count == 20_000)
        #expect(plan.notices.isEmpty)
    }

    @Test("An address the text has only the start of is still written")
    func addressOnlyBegunInTheText() {
        let material = ShareMaterial(sourceApp: nil, title: nil, url: address, text: "Related: https://example.net/another")
        #expect(ShareComposition.message(record(SharePlan(words: "", material: material, files: [], notices: []), thread))
            == "Related: https://example.net/another\n\(address)")
    }

    @Test("Whether text says an address whole, and not only the start of a longer one")
    func saysAnAddress() {
        for text in ["See \(address).", "(\(address))", "看\(address)这个", address, "\(address)\nnext"] {
            #expect(ShareComposition.says(address, in: text), "\(text)")
        }
        for text in ["https://example.net/a.html", "https://example.net/a2", "x\(address)", "Related: https://example.net/another"] {
            #expect(!ShareComposition.says(address, in: text), "\(text)")
        }
        // A closing bracket is the address's own where the address opened one: the address goes on to it.
        let opened = "https://en.wikipedia.org/wiki/Foo_(bar"
        #expect(!ShareComposition.says(opened, in: "(\(opened))"))
        #expect(ShareComposition.says(opened, in: "\(opened)"))
    }

    @Test("Many short lines: the line breaks count, and no record holds past what one may")
    func manyShortLines() {
        let text = Array(repeating: "a", count: 3_000).joined(separator: "\n")
        let records = ShareComposition.records(text, limits: ShareLimits())
        #expect(records.count == 2)
        #expect(records.allSatisfy { $0.text.count <= 4_000 })
        #expect(records.map(\.text).joined(separator: "\n") == text)
    }

    @Test("The title, the address and the app are each cut to what the contract takes")
    func fieldsCut() {
        let plan = ShareIntake.plan(
            [.link(url: "https://example.net/" + String(repeating: "x", count: 3_000), title: String(repeating: "t", count: 600))],
            sourceApp: String(repeating: "s", count: 300), note: "", for: researcher
        )
        #expect(plan.material.title?.count == 500)
        #expect(plan.material.url?.count == 2_000)
        #expect(plan.material.sourceApp?.count == 200)
        #expect(plan.notices == [.cutApp, .cutTitle, .cutAddress])
    }

    // MARK: - Records

    @Test("A text is records of whole lines, each within what one may hold")
    func recordsOfWholeLines() {
        let line = String(repeating: "x", count: 990)
        let text = (1...9).map { "\($0)" + line }.joined(separator: "\n")
        let records = ShareComposition.records(text, limits: ShareLimits())
        #expect(records.count == 3)
        #expect(records.allSatisfy { $0.text.count <= 4_000 })
        #expect(records.flatMap { $0.text.components(separatedBy: "\n") } == text.components(separatedBy: "\n"))
    }

    @Test("An empty line at the edge of a record is kept, with the line after it")
    func emptyLineAtTheEdge() {
        let full = String(repeating: "a", count: 4_000)
        #expect(ShareComposition.records(full + "\n\nb", limits: ShareLimits()) == [ForwardedRecord(text: full), ForwardedRecord(text: "\nb")])
        let nearly = String(repeating: "a", count: 3_999)
        #expect(ShareComposition.records(nearly + "\n\nb", limits: ShareLimits()) == [ForwardedRecord(text: nearly + "\n"), ForwardedRecord(text: "b")])
    }

    @Test("A line longer than one record is cut at the limit and goes on in the next")
    func lineLongerThanARecord() {
        let records = ShareComposition.records(String(repeating: "长", count: 9_500), limits: ShareLimits())
        #expect(records.map(\.text.count) == [4_000, 4_000, 1_500])
        #expect(records.map(\.text).joined() == String(repeating: "长", count: 9_500))
    }

    @Test("No more records than the contract takes")
    func recordsCapped() {
        var limits = ShareLimits()
        limits.records = 2
        limits.recordCharacters = 5
        #expect(ShareComposition.records("abcdefghij\nklmnop\nqr", limits: limits) == [ForwardedRecord(text: "abcde"), ForwardedRecord(text: "fghij")])
        #expect(ShareComposition.records("abcdefghijklmno", limits: limits) == [ForwardedRecord(text: "abcde"), ForwardedRecord(text: "fghij")])
    }

    // MARK: - Files

    @Test("Images are held to 10 MB and other files to 20: what is over is left out and said, by itself; the rest goes")
    func fileLimits() {
        let plan = ShareIntake.plan([
            file("small.png", "image/png", 10 * megabyte, slot: 0),
            file("big.png", "image/png", 10 * megabyte + 1, slot: 1),
            file("big.pdf", "application/pdf", 20 * megabyte + 1, slot: 2),
            file("manual.pdf", "application/pdf", 20 * megabyte, slot: 3),
        ], sourceApp: "Files", note: "", for: researcher)
        #expect(plan.files.map(\.name) == ["small.png", "manual.pdf"])
        #expect(plan.files.map(\.slot) == [0, 3])
        #expect(plan.notices == [.tooLargeImage(item: "big.png"), .tooLarge(item: "big.pdf")])
    }

    @Test("Past ten attachments no more goes, whatever it is")
    func tenAttachments() {
        let items = (0..<13).map { file("file\($0).pdf", "application/pdf", 10, slot: $0) }
        let plan = ShareIntake.plan(items, sourceApp: "Files", note: "", for: researcher)
        #expect(plan.files.count == 10)
        #expect(plan.notices == (10..<13).map { .tooMany(item: "file\($0).pdf") })
    }

    @Test("An empty file is left out and said")
    func emptyFile() {
        let plan = ShareIntake.plan([file("nothing.txt", "text/plain", 0)], sourceApp: "Files", note: "", for: researcher)
        #expect(plan.files.isEmpty)
        #expect(plan.notices == [.empty(item: "nothing.txt")])
    }

    @Test("What an upload is called: the other app's name with what a name may not hold taken out, at most 120 characters")
    func fileNames() {
        #expect(ShareIntake.fileName("Report final.pdf") == "Report final.pdf")
        #expect(ShareIntake.fileName("../../etc/passwd") == ".._.._etc_passwd")
        #expect(ShareIntake.fileName("a\\b\nc\u{0}d") == "a_b_c_d")
        #expect(ShareIntake.fileName("   ") == "attachment")
        #expect(ShareIntake.fileName("!!!") == "attachment")
        #expect(ShareIntake.fileName(String(repeating: "名", count: 300)).count == 120)
        #expect(ShareIntake.fileName("图像.png") == "图像.png")
    }
}
