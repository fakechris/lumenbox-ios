import XCTest

@MainActor
final class CoreFlowsTests: XCTestCase {
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    /// Swipes a sheet away, and once more if it is still there: on a slow simulator a swipe that
    /// takes long to play can leave the sheet where it was.
    private func dismissSheet(in app: XCUIApplication, showing element: XCUIElement) {
        for _ in 0..<2 {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.135))
            start.press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)))
            if element.waitForNonExistence(timeout: 3) { return }
        }
    }

    func testApprovalFromAnotherMac() {
        let app = launch("switch")
        let menu = element("roster.installation", in: app)
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Office Mac")).firstMatch.tap()
        XCTAssertTrue(menu.wait(for: \.label, toEqual: "Office Mac", timeout: 5))
        let home = element("roster.needs-you.personal-mac/approval:publish", in: app)
        XCTAssertTrue(home.waitForExistence(timeout: 5))
        // Some iOS versions expose a section header as one combined accessibility label.
        func assertHeadingContains(_ text: String) {
            let heading = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS[c] %@", text)).firstMatch
            XCTAssertTrue(heading.waitForExistence(timeout: 10), app.debugDescription)
        }
        assertHeadingContains("All connections")
        assertHeadingContains("Needs you · 4")
        capture("all-connections")
        home.tap()
        assertHeadingContains("All connections")
        let source = app.staticTexts["Home Mac"]
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        source.tap()
        let allow = app.buttons["conversation.dock.allow:once"]
        XCTAssertTrue(allow.waitForExistence(timeout: 10))
        XCTAssertEqual(element("conversation.connection", in: app).label, "Home Mac")
        capture("cross-source-approval")
        allow.tap()
        XCTAssertTrue(allow.waitForNonExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        let office = element("roster.needs-you.personal-mac-office/approval:publish", in: app)
        XCTAssertTrue(office.waitForExistence(timeout: 5))
        XCTAssertFalse(home.exists)
        capture("office-still-pending")
    }

    func testSwitchInstallations() {
        let app = launch("switch")
        let menu = element("roster.installation", in: app)
        func choose(_ name: String) {
            XCTAssertTrue(menu.waitForExistence(timeout: 5))
            menu.tap()
            let option = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
            XCTAssertTrue(option.waitForExistence(timeout: 5), app.debugDescription)
            option.tap()
            XCTAssertTrue(menu.wait(for: \.label, toEqual: name, timeout: 5))
        }
        let input = element("conversation.input", in: app)
        func open(_ name: String) {
            let agent = element("roster.agent.studio-agent", in: app)
            XCTAssertTrue(agent.waitForExistence(timeout: 10))
            agent.tap()
            XCTAssertTrue(input.waitForExistence(timeout: 10))
            XCTAssertEqual(element("conversation.connection", in: app).label, name, app.debugDescription)
        }
        open("Home Mac")
        input.tap()
        input.typeText("Home draft")
        capture("home-draft")
        app.navigationBars.buttons.firstMatch.tap()
        choose("Office Mac")
        open("Office Mac")
        XCTAssertNotEqual(input.value as? String, "Home draft")
        let title = app.staticTexts["Publish release notes"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        title.tap()
        let allow = app.buttons["conversation.dock.allow:once"]
        XCTAssertTrue(allow.waitForExistence(timeout: 5))
        capture("office-same-agent")
        allow.tap()
        XCTAssertTrue(allow.waitForNonExistence(timeout: 5))
        input.tap()
        input.typeText("Office draft")
        app.navigationBars.buttons.firstMatch.tap()
        choose("Team")
        choose("Studio Fixture")
        choose("Home Mac")
        open("Home Mac")
        XCTAssertEqual(input.value as? String, "Home draft")
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        choose("Office Mac")
        open("Office Mac")
        XCTAssertEqual(input.value as? String, "Office draft")
        app.terminate()
        app.launchEnvironment["LUMENBOX_CORE_UI_FIXTURE"] = "switch-restored"
        app.launch()
        XCTAssertTrue(menu.wait(for: \.label, toEqual: "Office Mac", timeout: 10))
        capture("restored-selection")
        app.tabBars.buttons["Me"].tap()
        // A tap on an account switches to it, and its own page is behind the button at its end.
        let home = element("me.account.personal-mac", in: app)
        XCTAssertTrue(home.waitForExistence(timeout: 5))
        XCTAssertFalse(home.isSelected)
        home.tap()
        XCTAssertTrue(home.wait(for: \.isSelected, toEqual: true, timeout: 5))
        element("me.account.personal-mac-office", in: app).tap()
        XCTAssertTrue(element("me.account.personal-mac-office", in: app).wait(for: \.isSelected, toEqual: true, timeout: 5))
        capture("accounts")
        element("me.account.about.personal-mac-office", in: app).tap()
        app.buttons["Disconnect Office Mac"].tap()
        XCTAssertTrue(app.alerts["Disconnect Office Mac?"].waitForExistence(timeout: 5))
        capture("disconnect-mac")
        app.alerts.buttons["Disconnect"].tap()
        closePushWarning(in: app)
        // It is gone, its page with it, and the first of those left is the one shown.
        let first = element("me.account.core-ui-fixture", in: app)
        XCTAssertTrue(first.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(first.wait(for: \.isSelected, toEqual: true, timeout: 5))
        XCTAssertFalse(home.isSelected)
        app.tabBars.buttons.firstMatch.tap()
        menu.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Home Mac")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Office Mac")).firstMatch.exists)
        XCTAssertTrue(app.buttons["Scan a QR code"].exists)
        XCTAssertTrue(app.buttons["Use an organisation's address"].exists)
        capture("remaining-connections")
    }

    func testCancelSignOutKeepsInstallation() {
        let app = launch()
        app.tabBars.buttons["Me"].tap()
        let about = element("me.account.about.core-ui-fixture", in: app)
        XCTAssertTrue(about.waitForExistence(timeout: 5))
        about.tap()
        let signOut = app.buttons["installation.sign-out"]
        XCTAssertTrue(signOut.waitForExistence(timeout: 5))
        signOut.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.buttons["Cancel"].waitForExistence(timeout: 5))
        XCTAssertTrue(alert.buttons["Sign out"].exists)
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        XCTAssertTrue(signOut.isHittable)
        app.tabBars.buttons.firstMatch.tap()
        XCTAssertTrue(element("roster.agent.studio-agent", in: app).waitForExistence(timeout: 5))
    }

    /// At the foot of 我, for the account shown: asked once, with what was written and not sent counted.
    func testSignOutCountsUnsentWords() {
        let app = launch("switch")
        let menu = element("roster.installation", in: app)
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Studio Fixture")).firstMatch.tap()
        XCTAssertTrue(menu.wait(for: \.label, toEqual: "Studio Fixture", timeout: 5))
        element("roster.agent.studio-agent", in: app).tap()
        let input = element("conversation.input", in: app)
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText("Half a sentence")
        app.navigationBars.buttons.firstMatch.tap()
        app.tabBars.buttons["Me"].tap()
        let signOut = element("me.sign-out", in: app)
        for _ in 0..<8 where !(signOut.exists && signOut.isHittable) { app.swipeUp() }
        XCTAssertEqual(signOut.label, "Sign out of Studio Fixture")
        capture("account-foot")
        signOut.tap()
        let alert = app.alerts["Sign out of Studio Fixture?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "you will lose: 1")).firstMatch.exists, app.debugDescription)
        capture("sign-out-unsent")
        alert.buttons["Sign out"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        closePushWarning(in: app)
        // The first of those left is the one shown, on the same page.
        let next = element("me.account.org-team", in: app)
        for _ in 0..<8 where !(next.exists && next.isHittable) { app.swipeDown() }
        XCTAssertTrue(next.wait(for: \.isSelected, toEqual: true, timeout: 15), app.debugDescription)
        XCTAssertFalse(element("me.account.core-ui-fixture", in: app).exists)
        capture("signed-out")
    }

    func testReceivedHistory() {
        let app = launch("received")
        element("roster.agent.studio-agent", in: app).tap()
        let picture = app.buttons["截图.png"]
        XCTAssertTrue(picture.waitForExistence(timeout: 10))
        app.terminate()
        app.launch()
        element("roster.agent.studio-agent", in: app).tap()
        XCTAssertTrue(picture.waitForExistence(timeout: 10))
        XCTAssertTrue(picture.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(app.staticTexts["System context"].exists)
        XCTAssertFalse(app.staticTexts["TEXT"].exists)
        XCTAssertGreaterThan(picture.frame.height, 120)
        XCTAssertTrue(app.staticTexts["已核对截图"].exists)
        capture("received-history")
        picture.tap()
        let share = app.buttons["deliverable.saveOrShare"]
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["截图.png"].waitForExistence(timeout: 5))
        capture("received-image")
        dismissSheet(in: app, showing: share)
        XCTAssertTrue(share.waitForNonExistence(timeout: 5))
        element("下载《Noop 与 Noob 对比研究》", in: app).tap()
        XCTAssertTrue(app.staticTexts["示例报告"].waitForExistence(timeout: 10))
        XCTAssertTrue(element("deliverable.saveOrShare", in: app).isHittable)
        capture("received-report")
        saveToFiles(share, in: app)
        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        files.terminate()
        files.activate()
        let close = files.buttons["QLOverlayDoneButtonAccessibilityIdentifier"]
        if close.waitForExistence(timeout: 2) { close.tap() }
        let saved = files.cells.containing(.staticText, identifier: "对比研究").firstMatch
        if !saved.wait(for: \.isHittable, toEqual: true, timeout: 5) {
            // Recents may not have indexed the new document on a fresh simulator.
            files.buttons["Browse"].firstMatch.tap()
            let local = files.staticTexts["On My iPhone"].firstMatch
            if local.waitForExistence(timeout: 3), local.isHittable { local.tap() }
        }
        XCTAssertTrue(saved.wait(for: \.isHittable, toEqual: true, timeout: 10), files.debugDescription)
        capture("files-saved")
        saved.tap()
        let content = files.textViews.matching(NSPredicate(format: "value BEGINSWITH %@", "# 示例报告")).firstMatch
        XCTAssertTrue(content.waitForExistence(timeout: 10))
        XCTAssertTrue((content.value as? String)?.contains("本次只做了静态核查。") == true)
        capture("files-open")
        close.tap()
        files.terminate()
    }

    func testBlockedWorkIsNotInProgress() {
        let app = launch("blocked", chinese: true)
        let matters = app.tabBars.buttons["事"]
        matters.tap()
        let pending = app.staticTexts["确认周报日期"]
        XCTAssertTrue(pending.waitForExistence(timeout: 10))
        capture("needs-you-before")
        app.tabBars.buttons.firstMatch.tap()
        element("roster.agent.studio-agent", in: app).tap()
        let bar = element("conversation.work", in: app)
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        XCTAssertTrue(bar.label.contains("受阻 2"))
        XCTAssertTrue(bar.label.contains("等你 1"))
        XCTAssertFalse(bar.label.contains("进行中"))
        XCTAssertTrue(app.staticTexts["周报还缺一份数据，需要等周五的统计吗？"].waitForExistence(timeout: 5))
        capture("blocked-summary")
        bar.tap()
        XCTAssertTrue(app.navigationBars["未结束的任务"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "卡住了")).firstMatch.exists)
        XCTAssertTrue(app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "等待回答")).firstMatch.exists)
        capture("blocked-tasks")
        app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "等待回答")).firstMatch.tap()
        XCTAssertTrue(app.navigationBars["准备周报"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "等待回答")).firstMatch.waitForExistence(timeout: 3))
        capture("waiting-detail")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "已完成")).firstMatch.waitForExistence(timeout: 12))
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "等待回答")).firstMatch.exists)
        capture("resolved-detail")
        app.navigationBars["准备周报"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["未结束的任务"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "等待回答")).firstMatch.exists)
        dismissSheet(in: app, showing: app.navigationBars["未结束的任务"])
        XCTAssertTrue(app.navigationBars["未结束的任务"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(bar.waitForExistence(timeout: 5))
        XCTAssertTrue(bar.label.contains("受阻 1"))
        XCTAssertFalse(bar.label.contains("等你 1"))
        app.navigationBars.buttons.firstMatch.tap()
        matters.tap()
        XCTAssertTrue(app.staticTexts["没有事等你。"].waitForExistence(timeout: 5))
        XCTAssertFalse(pending.exists)
        capture("needs-you-after")
    }

    func testCardFormAndApproval() {
        let app = launch("cards")
        element("roster.agent.studio-agent", in: app).tap()
        XCTAssertTrue(app.staticTexts["Release review"].waitForExistence(timeout: 10))
        app.swipeDown()
        XCTAssertTrue(app.staticTexts["Build health"].isHittable)
        XCTAssertTrue(app.staticTexts["On track"].exists)
        capture("build-health")
        let beta = app.buttons["Beta"]
        if !beta.isHittable { app.swipeUp() }
        beta.tap()
        let owner = app.textFields["Owner"]
        owner.tap()
        owner.typeText("Mina\n")
        app.switches["Notify team"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        let send = app.buttons["Send review"]
        if !send.isHittable { app.swipeUp() }
        capture("release-review")
        send.tap()
        XCTAssertTrue(element("card.sent./send", in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["Owner"].exists)
        XCTAssertFalse(app.buttons["Beta"].exists)
        XCTAssertFalse(app.switches["Notify team"].firstMatch.exists)
        let publish = app.buttons["Publish"]
        for _ in 0..<4 where !publish.isHittable { app.swipeUp() }
        XCTAssertTrue(publish.isHittable)
        publish.tap()
        let receipt = element("card.sent./root", in: app)
        XCTAssertTrue(receipt.waitForExistence(timeout: 5))
        XCTAssertEqual(receipt.label, "Host received your choice: “Publish”")
        XCTAssertFalse(app.buttons["Hold"].exists)
        for _ in 0..<4 where !receipt.isHittable { app.swipeUp() }
        XCTAssertTrue(receipt.isHittable)
        capture("published")
    }

    func testCardHold() {
        let app = launch("cards-hold")
        element("roster.agent.studio-agent", in: app).tap()
        let hold = app.buttons["Hold"]
        XCTAssertTrue(hold.waitForExistence(timeout: 10))
        hold.tap()
        XCTAssertTrue(element("card.sent./root", in: app).waitForExistence(timeout: 5))
        XCTAssertEqual(element("card.sent./root", in: app).label, "Host received your choice: “Hold”")
        XCTAssertFalse(app.buttons["Publish"].exists)
        capture("held")
    }

    func testSidechatExpiredSource() {
        let app = launch("sidechat", chinese: true)
        element("roster.agent.studio-agent", in: app).tap()
        let source = app.staticTexts["Plan B"]
        XCTAssertTrue(source.waitForExistence(timeout: 10))
        source.press(forDuration: 1)
        element("从这里开旁聊", in: app).tap()
        let question = element("sidechat.input", in: app)
        question.tap()
        question.typeText("How long?")
        app.buttons["发送到旁聊"].tap()
        let refresh = app.buttons["刷新并重选"]
        XCTAssertTrue(refresh.waitForExistence(timeout: 5))
        capture("sidechat-recovery")
        refresh.tap()
        app.staticTexts["Plan A"].press(forDuration: 1)
        element("从这里开旁聊", in: app).tap()
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        XCTAssertEqual(question.value as? String, "How long?")
        capture("sidechat-reselected")
    }

    func testSidechatDraftConflict() {
        let app = launch("sidechat")
        element("roster.agent.studio-agent", in: app).tap()
        let question = element("sidechat.input", in: app)
        func open(_ name: String) {
            let source = app.staticTexts[name]
            XCTAssertTrue(source.wait(for: \.isHittable, toEqual: true, timeout: 10))
            source.press(forDuration: 1)
            element("Start side chat here", in: app).tap()
            XCTAssertTrue(question.waitForExistence(timeout: 5))
        }
        open("Plan A")
        question.tap()
        question.typeText("Original draft")
        app.buttons["Back to chat"].tap()
        open("Plan B")
        question.tap()
        question.typeText("Recovered question")
        app.buttons["Send to side chat"].tap()
        app.buttons["Refresh and choose again"].tap()
        open("Plan A")
        XCTAssertEqual(question.value as? String, "Recovered question")
        capture("recovered-on-A")
        app.buttons["Back to chat"].tap()
        open("Plan C")
        XCTAssertFalse(app.buttons["Send to side chat"].isEnabled)
        XCTAssertNotEqual(question.value as? String, "Recovered question")
        capture("unrelated-empty")
        app.buttons["Back to chat"].tap()
        open("Plan A")
        app.buttons["Switch draft"].tap()
        XCTAssertEqual(question.value as? String, "Original draft")
        capture("original-on-A")
    }

    /// Left unsent, a side chat's question is still there on the way back, and signing out counts it.
    func testSidechatQuestionIsCountedAtSignOut() {
        let app = launch("sidechat")
        element("roster.agent.studio-agent", in: app).tap()
        let question = element("sidechat.input", in: app)
        func open(_ name: String) {
            let source = app.staticTexts[name]
            XCTAssertTrue(source.wait(for: \.isHittable, toEqual: true, timeout: 10))
            source.press(forDuration: 1)
            element("Start side chat here", in: app).tap()
            XCTAssertTrue(question.waitForExistence(timeout: 5))
        }
        open("Plan A")
        question.tap()
        question.typeText("How long?")
        app.buttons["Back to chat"].tap()
        XCTAssertTrue(question.waitForNonExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        app.tabBars.buttons["Me"].tap()
        let signOut = element("me.sign-out", in: app)
        for _ in 0..<8 where !(signOut.exists && signOut.isHittable) { app.swipeUp() }
        signOut.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "you will lose: 1")).firstMatch.exists, app.debugDescription)
        capture("sign-out-sidechat")
        alert.buttons["Cancel"].tap()
        app.tabBars.buttons.firstMatch.tap()
        element("roster.agent.studio-agent", in: app).tap()
        open("Plan A")
        XCTAssertEqual(question.value as? String, "How long?")
    }

    func testSidechatMidHistory() throws {
        let app = launch("sidechat-long")
        element("roster.agent.studio-agent", in: app).tap()
        let input = element("conversation.input", in: app)
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText("Continue here")
        app.buttons["conversation.questions"].tap()
        element("question.msg:middle", in: app).tap()
        app.buttons["Jump to question"].tap()
        let source = app.staticTexts["Plan A"]
        XCTAssertTrue(source.wait(for: \.isHittable, toEqual: true, timeout: 10))
        let latest = app.buttons["Back to bottom"]
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
        XCTAssertTrue((latest.value as? String ?? "").isEmpty)
        capture("middle-before")
        let position = source.frame.minY
        source.press(forDuration: 1)
        element("Start side chat here", in: app).tap()
        let question = element("sidechat.input", in: app)
        question.tap()
        question.typeText("How long?")
        app.buttons["Send to side chat"].tap()
        XCTAssertTrue(app.staticTexts["Plan A takes two days."].waitForExistence(timeout: 10))
        app.buttons["Back to chat"].tap()
        XCTAssertTrue(latest.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(latest.value as? String, "1 new message")
        XCTAssertTrue(source.isHittable)
        XCTAssertEqual(source.frame.minY, position, accuracy: 3)
        XCTAssertEqual(input.value as? String, "Continue here")
        capture("middle-after")
        latest.tap()
        XCTAssertTrue(app.staticTexts["The main schedule changed."].wait(for: \.isHittable, toEqual: true, timeout: 5))
        app.buttons["conversation.send"].tap()
        XCTAssertTrue(app.staticTexts["Continue here"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        element("roster.agent.studio-agent", in: app).tap()
        if latest.waitForExistence(timeout: 2) { latest.tap() }
        XCTAssertTrue(app.staticTexts["Schedule confirmed."].wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertTrue(app.staticTexts["Continue here"].isHittable)
        capture("main-continued")
    }

    func testSidechat() {
        let app = launch("sidechat")
        element("roster.agent.studio-agent", in: app).tap()
        let source = app.staticTexts["Plan A"]
        XCTAssertTrue(source.waitForExistence(timeout: 10))
        let input = element("conversation.input", in: app)
        input.tap()
        input.typeText("Main draft")
        source.press(forDuration: 1)
        element("Start side chat here", in: app).tap()
        let question = element("sidechat.input", in: app)
        question.tap()
        question.typeText("How long?")
        capture("sidechat-source")
        app.buttons["Send to side chat"].tap()
        let reply = app.staticTexts["Plan A takes two days."]
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        capture("sidechat-answer")
        app.buttons["Back to chat"].tap()
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "Main draft")
        XCTAssertFalse(reply.exists)
        capture("sidechat-return")
        source.press(forDuration: 1)
        element("How long?", in: app).tap()
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        let follow = element("sidechat.follow", in: app)
        follow.tap()
        follow.typeText("When can we start?")
        app.buttons["sidechat.send"].tap()
        XCTAssertTrue(app.staticTexts["When can we start?"].waitForExistence(timeout: 5))
        app.buttons["Back to chat"].tap()
        source.press(forDuration: 1)
        element("How long?", in: app).tap()
        XCTAssertTrue(app.staticTexts["Monday."].waitForExistence(timeout: 5))
        capture("sidechat-follow")
    }

    func testMessageExport() throws {
        let app = launch("export")
        element("roster.agent.studio-agent", in: app).tap()
        let share = app.buttons["conversation.export"]
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        share.tap()
        let answer = app.buttons["export.m_answer"]
        XCTAssertTrue(answer.waitForExistence(timeout: 5))
        answer.tap()
        app.buttons["export.m_question"].tap()
        capture("selected-messages")
        let preview = app.buttons["Preview image"]
        preview.tap()
        let image = element("export.preview", in: app)
        XCTAssertTrue(image.waitForExistence(timeout: 5))
        XCTAssertEqual(image.label, "Send to [hidden]?\nReady for Sam.")
        app.buttons["Share image"].tap()
        XCTAssertTrue(app.staticTexts["Messages changed. Review the selection and preview again."].waitForExistence(timeout: 5))
        XCTAssertFalse(image.exists)
        preview.tap()
        let field = app.secureTextFields["Text to hide"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Sam")
        app.buttons["Hide"].tap()
        XCTAssertEqual(image.label, "Send to [hidden]?\nReady for •••.")
        capture("masked-preview")
        app.buttons["Share image"].tap()
        XCTAssertTrue(app.otherElements["ActivityListView"].waitForExistence(timeout: 10))
        capture("native-image-share")
    }

    func testLongMessageExport() {
        let app = launch("export-long", chinese: true)
        element("roster.agent.studio-agent", in: app).tap()
        let share = app.buttons["conversation.export"]
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        share.tap()
        let answer = app.buttons["export.m_answer"]
        XCTAssertTrue(answer.waitForExistence(timeout: 5))
        answer.tap()
        app.buttons["export.m_question"].tap()
        app.buttons["预览长图"].tap()
        let image = element("export.preview", in: app)
        XCTAssertTrue(image.waitForExistence(timeout: 5))
        XCTAssertTrue(image.label.hasSuffix("已完成 · End of report"))
        let action = app.buttons["分享长图"]
        let position = action.frame
        let scroll = app.scrollViews["export.scroll"]
        XCTAssertGreaterThan(image.frame.height, scroll.frame.height)
        capture("long-preview-start")
        scroll.swipeUp()
        scroll.swipeUp()
        XCTAssertEqual(action.frame, position)
        XCTAssertTrue(action.isHittable)
        capture("long-preview-end")
    }

    func testQuestionHistory() throws {
        let app = launch("history")
        element("roster.agent.studio-agent", in: app).tap()
        // The first delta creates a message; only later deltas should leave the count unchanged.
        let answer = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Checking…")).firstMatch
        XCTAssertTrue(answer.wait(for: \.isHittable, toEqual: true, timeout: 10))
        let history = app.buttons["conversation.questions"]
        XCTAssertTrue(history.waitForExistence(timeout: 10))
        history.tap()
        let question = element("question.msg:ask-4", in: app)
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        try app.performAccessibilityAudit(for: .sufficientElementDescription)
        capture("loaded-questions")
        question.tap()
        capture("question-preview")
        app.buttons["Jump to question"].tap()
        let reply = app.staticTexts["Review number 4"]
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        XCTAssertTrue(reply.wait(for: \.isHittable, toEqual: true, timeout: 10))
        let latest = app.buttons["Back to bottom"]
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
        XCTAssertTrue((latest.value as? String ?? "").isEmpty)
        XCTAssertTrue(reply.wait(for: \.isHittable, toEqual: true, timeout: 10))
        capture("ten-turns-back")
        let position = reply.frame.minY
        element("conversation.input", in: app).tap()
        XCTAssertTrue(reply.wait(for: \.isHittable, toEqual: true, timeout: 10))
        history.tap()
        question.tap()
        app.buttons["Cancel"].tap()
        XCTAssertTrue(reply.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertEqual(reply.frame.minY, position, accuracy: 2)
        XCTAssertTrue((latest.value as? String ?? "").isEmpty)
        app.swipeDown()
        app.buttons["Load earlier messages"].tap()
        history.tap()
        XCTAssertTrue(element("question.msg:ask-1", in: app).waitForExistence(timeout: 5))
        question.tap()
        app.buttons["Jump to question"].tap()
        XCTAssertTrue(reply.wait(for: \.isHittable, toEqual: true, timeout: 10))
        latest.tap()
        XCTAssertTrue(latest.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Review number 14"].wait(for: \.isHittable, toEqual: true, timeout: 10))
        capture("latest")
    }

    func testColdLaunchRecovery() {
        let app = launch("sign-in")
        let signIn = app.buttons["first.scan"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 10))
        capture("normal-launch")
        app.launchArguments.append("--simulate-storage-failure")
        for _ in 0..<2 {
            app.terminate()
            app.launch()
            XCTAssertTrue(app.staticTexts["LumenBox cannot open its storage"].waitForExistence(timeout: 10))
        }
        app.terminate()
        app.launchArguments.removeLast()
        app.launch()
        let retry = app.buttons["Try normal launch"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        XCTAssertFalse(signIn.exists)
        capture("safe-mode")
        retry.tap()
        XCTAssertTrue(signIn.waitForExistence(timeout: 10))
        app.terminate()
        app.launch()
        XCTAssertTrue(signIn.waitForExistence(timeout: 10))
        XCTAssertFalse(retry.exists)
        capture("recovered-launch")
    }

    func testFirstOpenOffersOneWayIn() {
        let chinese = launch("sign-in", chinese: true)
        XCTAssertTrue(chinese.buttons["first.scan"].waitForExistence(timeout: 10))
        capture("scan-first-open-zh")
        chinese.terminate()

        let app = launch("sign-in")
        XCTAssertTrue(app.buttons["first.scan"].waitForExistence(timeout: 10))
        capture("scan-first-open")
        app.buttons["Use an organisation's address"].tap()

        XCTAssertTrue(app.textFields["box.example.com"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Continue"].isEnabled)
        capture("01-sign-in")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["first.scan"].waitForExistence(timeout: 10))
        app.buttons["first.scan"].tap()
        // A simulator has no camera: the scanner says so, and the ways around it stay.
        XCTAssertTrue(app.staticTexts["No camera"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.buttons["scan.enter"].isHittable)
        app.buttons["scan.close"].tap()
        XCTAssertTrue(app.buttons["first.scan"].waitForExistence(timeout: 10))
    }

    /// Opens the scanner from the home screen and enters a code's link, as a phone with no camera does.
    private func scan(_ code: String, in app: XCUIApplication) {
        let text = element("scan.text", in: app)
        XCTAssertTrue(app.buttons["scan.enter"].waitForExistence(timeout: 10))
        app.buttons["scan.enter"].tap()
        XCTAssertTrue(text.waitForExistence(timeout: 10))
        text.tap()
        text.typeText("lumenbox://pair#server=https%3A%2F%2Fstudio.example.test&code=\(code)")
        app.buttons["scan.continue"].tap()
    }

    /// A page after the scanner: its title whole and above its buttons, which run the page's width at
    /// the bottom, within reach.
    private func assertPage(title: XCUIElement, primary: String, in app: XCUIApplication) {
        let window = app.windows.firstMatch.frame
        let button = app.buttons[primary]
        let cancel = app.buttons["scan.cancel"]
        XCTAssertTrue(title.isHittable)
        XCTAssertTrue(button.isHittable && cancel.isHittable)
        XCTAssertGreaterThan(button.frame.width, window.width * 0.8)
        XCTAssertGreaterThan(button.frame.minY, window.height * 0.6)
        XCTAssertLessThanOrEqual(title.frame.maxY, button.frame.minY)
        XCTAssertLessThanOrEqual(button.frame.maxY, cancel.frame.minY + 1)
        XCTAssertLessThanOrEqual(cancel.frame.maxY, window.maxY)
    }

    func testScanSignsInWithOneConfirmation() {
        let app = launch("scan")
        let home = element("roster.installation", in: app)
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        XCTAssertEqual(home.label, "Studio Fixture")
        XCTAssertTrue(app.buttons["roster.scan"].isHittable)
        capture("scan-home")
        app.buttons["roster.scan"].tap()
        XCTAssertTrue(app.buttons["scan.enter"].waitForExistence(timeout: 10))
        capture("scan-scanner-without-camera")

        // A code that was used says so, and the scanner is one tap away.
        scan("used", in: app)
        XCTAssertTrue(app.staticTexts["This code was already used"].waitForExistence(timeout: 10), app.debugDescription)
        assertPage(title: element("scan.problem", in: app), primary: "scan.again", in: app)
        capture("scan-used")
        app.buttons["scan.again"].tap()

        scan("working", in: app)
        XCTAssertTrue(app.staticTexts["Sign in to Acme Studio"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(element("scan.account", in: app).label, "Lin Xia")
        XCTAssertEqual(element("scan.server", in: app).label, "studio.example.test")
        assertPage(title: element("scan.title", in: app), primary: "scan.confirm", in: app)
        capture("scan-confirm")
        app.buttons["scan.confirm"].tap()

        // Straight home, at the organisation that was scanned.
        XCTAssertTrue(home.wait(for: \.label, toEqual: "Acme Studio", timeout: 15), app.debugDescription)
        XCTAssertTrue(app.buttons["roster.scan"].isHittable)
        capture("scan-signed-in")
    }

    func testScannedNamesGoWhenTheCodeExpires() {
        let app = launch("scan", chinese: true)
        XCTAssertTrue(app.buttons["roster.scan"].waitForExistence(timeout: 10))
        capture("scan-home-zh")
        app.buttons["roster.scan"].tap()
        scan("short", in: app)
        let account = element("scan.account", in: app)
        XCTAssertTrue(account.waitForExistence(timeout: 7), app.debugDescription)
        capture("scan-confirm-zh")
        XCTAssertTrue(element("scan.problem", in: app).waitForExistence(timeout: 15), app.debugDescription)
        for name in ["Acme", "Lin Xia", "studio.example.test"] {
            let shown = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", name))
            XCTAssertEqual(shown.count, 0, "\(name) is still on screen")
        }
        XCTAssertFalse(app.buttons["scan.confirm"].exists)
        capture("scan-expired-zh")
        app.buttons["scan.again"].tap()
        XCTAssertTrue(app.buttons["scan.enter"].waitForExistence(timeout: 10))
        capture("scan-scanner-without-camera-zh")
        app.buttons["scan.close"].tap()
        XCTAssertTrue(app.buttons["roster.scan"].waitForExistence(timeout: 10))
    }

    func testCodeReadByTheSystemCameraOpensTheSamePage() throws {
        let app = launch("scan")
        XCTAssertTrue(app.buttons["roster.scan"].waitForExistence(timeout: 10))
        // What the system's camera does with a code of ours: it opens the link.
        let link = try XCTUnwrap(URL(string: "lumenbox://pair#server=https%3A%2F%2Fstudio.example.test&code=working"))
        XCUIDevice.shared.system.open(link)
        let open = springboard.alerts.buttons["Open"]
        if open.waitForExistence(timeout: 3) { open.tap() }
        XCTAssertTrue(app.staticTexts["Sign in to Acme Studio"].waitForExistence(timeout: 15), app.debugDescription)
        app.buttons["scan.cancel"].tap()
        XCTAssertTrue(app.buttons["roster.scan"].waitForExistence(timeout: 10))
        XCTAssertEqual(element("roster.installation", in: app).label, "Studio Fixture")

        // Read with a conversation open, and confirmed: the home screen, not that conversation.
        element("roster.agent.studio-agent", in: app).tap()
        XCTAssertTrue(app.buttons["roster.scan"].waitForNonExistence(timeout: 10))
        XCUIDevice.shared.system.open(link)
        if open.waitForExistence(timeout: 3) { open.tap() }
        XCTAssertTrue(app.buttons["scan.confirm"].waitForExistence(timeout: 15), app.debugDescription)
        app.buttons["scan.confirm"].tap()
        XCTAssertTrue(app.buttons["roster.scan"].waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertEqual(element("roster.installation", in: app).label, "Acme Studio")
    }

    func testWaitingPhoneSignsInOnceApproved() {
        let app = launch("join")
        XCTAssertTrue(element("join.waiting", in: app).waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.buttons["Close"].exists, "nothing is behind it on a phone with no account")
        capture("join-waiting")
        // Nobody touches it: an Admin approves, and the home screen is there.
        let home = element("roster.installation", in: app)
        XCTAssertTrue(home.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertEqual(home.label, "Acme Studio")
        capture("join-signed-in")
    }

    func testWaitThatIsOverSaysSo() {
        let app = launch("join-over", chinese: true)
        XCTAssertTrue(element("join.waiting", in: app).waitForExistence(timeout: 10), app.debugDescription)
        capture("join-waiting-zh")
        XCTAssertTrue(element("join.over", in: app).waitForExistence(timeout: 30), app.debugDescription)
        capture("join-over-zh")
        app.buttons["取消"].tap()
        XCTAssertTrue(app.buttons["first.scan"].waitForExistence(timeout: 10))
    }

    func testDeclinedRequestSaysSo() {
        for chinese in [false, true] {
            let app = launch("join-declined", chinese: chinese)
            XCTAssertTrue(element("join.declined", in: app).waitForExistence(timeout: 30), app.debugDescription)
            capture(chinese ? "join-declined-zh" : "join-declined")
            app.buttons[chinese ? "再次申请" : "Ask to join again"].tap()
            let channel = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Acme DingTalk")).firstMatch
            XCTAssertTrue(channel.waitForExistence(timeout: 10), app.debugDescription)
            app.terminate()
        }
    }

    func testWaitBesideAnotherAccount() {
        // Still waiting: a row under Accounts, and its page from there; giving it up takes the row away.
        let app = launch("join-beside")
        app.tabBars.buttons["Me"].tap()
        let row = element("me.joining", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
        capture("join-row")
        row.tap()
        XCTAssertTrue(app.buttons["join.stop"].waitForExistence(timeout: 10))
        app.buttons["join.stop"].tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 10))
        app.terminate()

        // Approved meanwhile: asked before the account in use is left.
        let approved = launch("join-approved")
        let asks = approved.alerts["You can use Acme Studio now"]
        XCTAssertTrue(asks.waitForExistence(timeout: 20), approved.debugDescription)
        XCTAssertEqual(element("roster.installation", in: approved).label, "Studio Fixture")
        capture("join-approved")
        asks.buttons["Switch to it"].tap()
        XCTAssertTrue(
            element("roster.installation", in: approved).wait(for: \.label, toEqual: "Acme Studio", timeout: 15),
            approved.debugDescription
        )
    }

    func testPersonalMacConfirmationNamesTheMac() {
        let app = launch("scan-mac", chinese: true)
        XCTAssertTrue(app.buttons["roster.scan"].waitForExistence(timeout: 10))
        app.buttons["roster.scan"].tap()
        XCTAssertTrue(app.staticTexts["Studio Mac"].waitForExistence(timeout: 10), app.debugDescription)
        // The fingerprint is there for who looks for it, and not in the way.
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "AE216C2E")).count, 0)
        assertPage(title: element("scan.title", in: app), primary: "scan.confirm", in: app)
        capture("scan-mac-zh")
        app.buttons["scan.cancel"].tap()
        XCTAssertTrue(app.buttons["roster.scan"].waitForExistence(timeout: 10))
    }

    func testEmptyRosterStartsConversationAndOpensAttachmentByID() {
        let app = launch()
        let agent = element("roster.agent.studio-agent", in: app)
        XCTAssertTrue(agent.waitForExistence(timeout: 10))
        XCTAssertEqual(agent.value as? String, "No conversation yet")
        capture("02-empty-roster")
        agent.tap()

        let input = element("startConversation.input", in: app)
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        capture("03-new-conversation")
        input.tap()
        input.typeText("Please check the studio notes.")
        app.buttons["startConversation.send"].tap()

        XCTAssertTrue(app.staticTexts["I’m checking the studio notes."].waitForExistence(timeout: 10))
        capture("04-live-conversation")
        let attachment = app.buttons["conversation.file.studio-attachment"]
        if !attachment.isHittable { app.swipeDown() }
        XCTAssertTrue(attachment.waitForExistence(timeout: 10))
        attachment.tap()
        XCTAssertTrue(app.staticTexts["Session notes.txt"].waitForExistence(timeout: 10))
        capture("05-message-attachment")
    }

    func testCheckDeliveryAndEditRefusal() {
        let app = launch("delivery")
        element("roster.agent.studio-agent", in: app).tap()
        let start = element("startConversation.input", in: app)
        start.tap()
        start.typeText("Start")
        app.buttons["startConversation.send"].tap()
        let input = element("conversation.input", in: app)
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText("Review my notes")
        app.buttons["Send"].tap()
        let check = app.buttons["Check delivery"]
        revealDeliveryAction(check, in: app)
        capture("confirming")
        check.tap()
        XCTAssertTrue(check.waitForNonExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts.matching(identifier: "Review my notes").count, 1)
        capture("confirmed")
        input.tap()
        input.typeText("Please publish")
        app.buttons["Send"].tap()
        let edit = app.buttons["Put the words back"]
        revealDeliveryAction(edit, in: app)
        capture("refused")
        edit.tap()
        XCTAssertEqual(input.value as? String, "Please publish")
        capture("editing")
    }

    private func revealDeliveryAction(_ action: XCUIElement, in app: XCUIApplication) {
        // A single swipe can leave the action behind the composer on compact phones.
        if !action.waitForExistence(timeout: 5) || !action.isHittable {
            let latest = app.buttons["Back to bottom"]
            if latest.wait(for: \.isHittable, toEqual: true, timeout: 5) { latest.tap() }
            XCTAssertTrue(action.waitForExistence(timeout: 5))
        }
        XCTAssertTrue(action.wait(for: \.isHittable, toEqual: true, timeout: 5), app.debugDescription)
    }

    func testReviewResumeAndPauseAutomation() {
        let app = launch()
        app.tabBars.buttons["Matters"].tap()
        app.segmentedControls["matters.segments"].buttons["Automations"].tap()
        app.staticTexts["Weekly digest"].tap()
        let reason = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", "Three runs failed.", "Three runs failed."
        )).firstMatch
        XCTAssertTrue(reason.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Missing report"].waitForExistence(timeout: 8), app.debugDescription)
        capture("automation-held")
        app.buttons["Resume automation"].tap()
        XCTAssertTrue(app.buttons["Pause automation"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(reason.exists)
        capture("automation-resumed")
        app.buttons["Pause automation"].tap()
        XCTAssertTrue(app.buttons["Resume automation"].waitForExistence(timeout: 8))
        capture("automation-paused")
    }

    func testViewerCanInspectButNotChangeAutomation() {
        let app = launch("viewer")
        app.tabBars.buttons["Matters"].tap()
        app.segmentedControls["matters.segments"].buttons["Automations"].tap()
        app.staticTexts["Weekly digest"].tap()
        XCTAssertTrue(app.staticTexts["Missing report"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["Resume automation"].exists)
        XCTAssertFalse(app.buttons["Pause automation"].exists)
    }

    func testStarterEditsWithoutSending() {
        let app = launch()
        element("roster.agent.studio-agent", in: app).tap()
        let input = element("startConversation.input", in: app)
        XCTAssertTrue(app.buttons["Daily brief"].waitForExistence(timeout: 8), app.debugDescription)
        app.buttons["Daily brief"].tap()
        XCTAssertTrue((input.value as? String)?.contains("priorities") == true)
        capture("starter-prompt")
    }

    func testComposerSuggestionsEditWithoutSending() {
        let app = launch()
        element("roster.agent.studio-agent", in: app).tap()
        let input = element("startConversation.input", in: app)
        input.tap()
        input.typeText("/dig")
        XCTAssertTrue(app.buttons["Digest"].waitForExistence(timeout: 5))
        app.buttons["Digest"].tap()
        XCTAssertEqual(input.value as? String, "Use the Digest skill.")
        input.typeText(" @Stu")
        app.buttons["@Studio Assistant"].tap()
        XCTAssertEqual(input.value as? String, "Use the Digest skill. @Studio_Assistant ")
        capture("composer-options")
    }

    func testMarkdownMath() {
        let app = launch("math", chinese: true)
        element("roster.agent.studio-agent", in: app).tap()
        let equation = element("markdown.equation", in: app)
        XCTAssertTrue(equation.waitForExistence(timeout: 10))
        XCTAssertTrue(equation.isHittable)
        let inline = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "个特征")).firstMatch
        XCTAssertTrue(inline.exists)
        XCTAssertFalse(inline.label.contains(#"\("#))
        let weights = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "权重矩阵")).firstMatch
        XCTAssertTrue(weights.exists)
        XCTAssertFalse(weights.label.contains("$"))
        capture("chat-math")
    }

    func testMarkdownReport() {
        let app = launch("report", chinese: true)
        element("roster.agent.studio-agent", in: app).tap()
        let attachment = app.buttons["conversation.file.studio-attachment"]
        XCTAssertTrue(attachment.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Aurora"].exists)
        XCTAssertFalse(app.staticTexts["---"].exists)
        let mixed = app.staticTexts["支持中文和 English 混排"]
        let second = app.staticTexts["长文本表格中的换行和阅读体验"]
        XCTAssertLessThan(mixed.frame.maxY, second.frame.minY)
        capture("report-chat")
        let share = element("deliverable.saveOrShare", in: app)
        XCTAssertTrue(app.staticTexts["检查范围：源码分别固定在 Noop 和 Noob。"].exists)
        XCTAssertTrue(app.staticTexts["结论不变：Noop 更强调多角色团队。本次只做了静态核查。"].exists)
        element("下载《Noop 与 Noob 对比研究》", in: app).tap()
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["示例报告"].exists)
        capture("report-link")
        app.buttons["deliverable.done"].tap()
        XCTAssertTrue(share.waitForNonExistence(timeout: 5))
        attachment.tap()
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["示例报告"].exists)
        capture("report-card")
    }

    func testLongMarkdownReportKeepsActionsVisible() {
        let app = launch("report-long", chinese: true)
        element("roster.agent.studio-agent", in: app).tap()
        app.buttons["conversation.file.studio-attachment"].tap()
        let done = app.buttons["deliverable.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        let end = app.staticTexts["报告结束"]
        XCTAssertFalse(end.isHittable)
        for _ in 0..<8 where !end.isHittable { app.swipeUp() }
        XCTAssertTrue(end.isHittable)
        XCTAssertTrue(element("deliverable.saveOrShare", in: app).isHittable)
        capture("report-end")
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
    }

    func testStreamedAnswerHandoff() {
        let app = launch("answer-replay")
        element("roster.agent.studio-agent", in: app).tap()
        let stop = app.buttons["Stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 10))
        let end = app.staticTexts["第20节 部署说明"]
        XCTAssertTrue(end.wait(for: \.isHittable, toEqual: true, timeout: 30))
        XCTAssertTrue(stop.waitForNonExistence(timeout: 15))
        XCTAssertTrue(app.collectionViews["conversation.timeline.msg:answer"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Back to bottom"].exists)
        XCTAssertTrue(end.isHittable)
    }

    func testReadDuringStreamedAnswer() {
        let app = launch("answer-replay")
        element("roster.agent.studio-agent", in: app).tap()
        let section = app.staticTexts["第8节 部署说明"]
        XCTAssertTrue(section.wait(for: \.isHittable, toEqual: true, timeout: 20))
        let start = app.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.35))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(.init(dx: 0, dy: 240)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        let latest = app.buttons["Back to bottom"]
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
        XCTAssertTrue((latest.value as? String ?? "").isEmpty)
        let position = section.frame.minY
        XCTAssertTrue(app.buttons["Stop"].waitForNonExistence(timeout: 30))
        XCTAssertTrue(app.collectionViews["conversation.timeline.msg:answer"].waitForExistence(timeout: 10))
        XCTAssertTrue(latest.exists)
        XCTAssertTrue((latest.value as? String ?? "").isEmpty)
        XCTAssertEqual(section.frame.minY, position, accuracy: 2)
        latest.tap()
        XCTAssertTrue(app.staticTexts["第20节 部署说明"].wait(for: \.isHittable, toEqual: true, timeout: 5))
    }

    func testTypingDuringMarkdownStream() {
        let app = launch("markdown")
        app.tabBars.buttons["Matters"].tap()
        let title = app.staticTexts["Publish release notes"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.tap()
        let allow = app.buttons["conversation.dock.allow:once"]
        XCTAssertTrue(allow.waitForExistence(timeout: 10))

        let input = element("conversation.input", in: app)
        input.tap()
        let composed = NSPredicate(format: "value == %@", "你好")
        let draft = XCTNSPredicateExpectation(predicate: composed, object: input)
        XCTAssertEqual(XCTWaiter.wait(for: [draft], timeout: 10), .completed)
        capture("composed-during-stream")
        title.tap()
        XCTAssertTrue(allow.waitForExistence(timeout: 5))
        XCTAssertTrue(allow.isHittable)
        capture("approval-during-stream")
        let turn = app.buttons["conversation.turn.first"]
        let list = app.collectionViews.firstMatch
        for _ in 0..<8 where !turn.isHittable { list.swipeDown(velocity: .fast) }
        XCTAssertTrue(turn.isHittable)
        turn.tap()
        XCTAssertEqual(turn.label, "Show this turn’s steps")
        XCTAssertFalse(app.staticTexts["Reading notes"].exists)
        XCTAssertEqual(input.value as? String, "你好")
        capture("collapsed-during-stream")
        turn.tap()
        XCTAssertEqual(turn.label, "Hide this turn’s steps")
        XCTAssertTrue(app.staticTexts["Reading notes"].exists)
        XCTAssertEqual(input.value as? String, "你好")
        capture("expanded-during-stream")
        app.buttons["Back to bottom"].tap()
        allow.tap()
        XCTAssertTrue(allow.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["approval.receipt"].label.contains("Allowed"))
        XCTAssertEqual(input.value as? String, "你好")
        capture("allowed-during-stream")
        XCTAssertTrue(app.buttons["Send"].isEnabled)
        app.buttons["Stop"].tap()
        XCTAssertTrue(app.buttons["Stop"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "你好")
        XCTAssertTrue(app.staticTexts["本轮已停止"].waitForExistence(timeout: 5))
        capture("stopped-with-draft")

        input.tap()
        let marked = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "你好ma"), object: input)
        XCTAssertEqual(XCTWaiter.wait(for: [marked], timeout: 5), .completed)
        app.buttons["Send"].tap()
        XCTAssertEqual(input.value as? String, "你好ma")
        capture("unconfirmed-pinyin")
    }

    func testSendWhileAgentWorks() {
        let app = launch("markdown")
        app.tabBars.buttons["Matters"].tap()
        let title = app.staticTexts["Publish release notes"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.tap()
        let stop = app.buttons["Stop"]
        let send = app.buttons["Send"]
        XCTAssertTrue(stop.waitForExistence(timeout: 10))
        XCTAssertFalse(send.isEnabled)

        let input = element("conversation.input", in: app)
        input.tap()
        let composed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "你好"), object: input)
        XCTAssertEqual(XCTWaiter.wait(for: [composed], timeout: 10), .completed)
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        XCTAssertTrue(stop.exists)
        capture("send-while-working")
        send.tap()
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: false, timeout: 5))
        // Sending did not stop the turn, which this fixture ends only on a stop.
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["本轮已停止"].exists)
        // A message that did not go through puts its words back in the composer. (Its row is above
        // the answer still being written, out of view, so it is not looked for here.)
        let returned = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "你好"), object: input)
        returned.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [returned], timeout: 3), .completed)
        XCTAssertTrue(stop.exists)
        capture("sent-while-working")
    }

    func testApprovalOpensInDock() {
        let app = launch("approval")
        let matters = app.tabBars.buttons["Matters"]
        matters.tap()
        let title = app.staticTexts["Publish release notes"]
        XCTAssertTrue(title.waitForExistence(timeout: 10), app.debugDescription)
        capture("approval-matters")
        title.tap()
        let allow = app.buttons["conversation.dock.allow:once"]
        XCTAssertTrue(allow.waitForExistence(timeout: 10), app.debugDescription)
        capture("approval-dock")
    }

    func testTurnDisclosureKeepsFilesErrorsAndApproval() {
        let app = launch("turns")
        app.tabBars.buttons["Matters"].tap()
        let title = app.staticTexts["Publish release notes"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.tap()
        let first = app.buttons["conversation.turn.first"]
        XCTAssertTrue(app.buttons["conversation.turn.second"].waitForExistence(timeout: 10))
        app.collectionViews.firstMatch.swipeDown()
        XCTAssertTrue(first.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Reading notes"].exists)
        XCTAssertTrue(app.staticTexts["Checking links"].exists)
        app.buttons.matching(NSPredicate(format: "value == %@", "Reading notes")).firstMatch.tap()
        XCTAssertTrue(app.buttons["Hide the steps"].exists)
        capture("turns-before")
        first.tap()
        XCTAssertEqual(first.label, "Show this turn’s steps")
        XCTAssertFalse(app.staticTexts["Reading notes"].exists)
        XCTAssertFalse(app.staticTexts["Checking links"].exists)
        XCTAssertTrue(app.staticTexts["Upload failed"].exists)
        XCTAssertTrue(app.staticTexts["Draft ready."].exists)
        capture("turns-folded")
        let y = first.frame.minY
        first.tap()
        XCTAssertEqual(first.label, "Hide this turn’s steps")
        XCTAssertEqual(first.frame.minY, y, accuracy: 5)
        XCTAssertTrue(app.buttons["Hide the steps"].exists)
        capture("turns-restored")
        first.tap()
        app.buttons["conversation.dock.allow:once"].tap()
        XCTAssertTrue(app.buttons["conversation.dock.allow:once"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["approval.receipt"].label.contains("Allowed"))
        XCTAssertEqual(first.label, "Show this turn’s steps")
        capture("turns-allowed")
        let list = app.collectionViews.firstMatch
        let retry = app.staticTexts["Retrying upload"]
        if !retry.exists { list.swipeUp() }
        XCTAssertTrue(retry.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["conversation.turn.second"].label, "Hide this turn’s steps")
        if !app.buttons["conversation.file.studio-attachment"].isHittable { list.swipeDown() }
        app.buttons["conversation.file.studio-attachment"].tap()
        XCTAssertTrue(app.staticTexts["Session notes.txt"].waitForExistence(timeout: 10))
        capture("turns-preview")
    }

    func testLongRepliesStayClearOfBackToBottom() {
        for chinese in [false, true] {
            let mode = chinese ? "turns-zh" : "turns-en"
            let app = launch(mode, chinese: chinese)
            element("roster.agent.studio-agent", in: app).tap()
            let list = app.collectionViews.firstMatch
            XCTAssertTrue(app.buttons["conversation.turn.second"].waitForExistence(timeout: 10))
            list.swipeDown()
            let first = app.buttons["conversation.turn.first"]
            for _ in 0..<4 where !first.isHittable { list.swipeDown() }
            first.tap()
            XCTAssertEqual(first.label, chinese ? "展开本轮过程" : "Show this turn’s steps")
            let jump = app.buttons[chinese ? "回到最新" : "Back to bottom"]
            XCTAssertTrue(jump.waitForExistence(timeout: 5), app.debugDescription)
            let reply = app.staticTexts.matching(NSPredicate(
                format: "label BEGINSWITH %@", chinese ? "会议纪要" : "The meeting notes"
            )).firstMatch
            XCTAssertTrue(reply.exists)
            XCTAssertGreaterThan(reply.frame.height, 40)
            XCTAssertLessThanOrEqual(list.frame.maxY, jump.frame.minY + 1)
            capture(mode)
            jump.tap()
            XCTAssertTrue(jump.waitForNonExistence(timeout: 5))
            app.terminate()
        }
    }

    func testRemoteApprovalOverridesStalePage() {
        let app = launch("remote")
        let matters = app.tabBars.buttons["Matters"]
        matters.tap()
        let title = app.staticTexts["Publish release notes"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.tap()
        let receipt = app.staticTexts["approval.receipt"]
        XCTAssertTrue(receipt.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.buttons["conversation.dock.allow:once"].exists)
        capture("approval-dock-receipt")
        app.navigationBars.buttons.firstMatch.tap()
        matters.tap()
        XCTAssertTrue(receipt.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(receipt.label.contains("Refused") && receipt.label.contains("Alex"), receipt.label)
        XCTAssertFalse(title.exists)
        capture("approval-remote")
    }

    func testNeedsYouAnswerProducesHandledReceipt() {
        let app = launch()
        app.tabBars.buttons["Matters"].tap()
        let title = app.staticTexts["Choose a review day"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.tap()
        let answer = app.buttons["Friday"]
        XCTAssertTrue(answer.waitForExistence(timeout: 10))
        capture("06-needs-you")
        answer.tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 10))

        app.buttons["needsyou.handled"].tap()
        XCTAssertTrue(app.navigationBars["Handled"].waitForExistence(timeout: 10))
        let receipt = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ AND label CONTAINS %@", "Choose a review day", "Friday"
        )).firstMatch
        XCTAssertTrue(receipt.waitForExistence(timeout: 10))
        capture("07-handled-receipt")
    }

    func testScheduledWaitInChinese() {
        let app = launch("scheduled", chinese: true)
        app.tabBars.buttons["事"].tap()
        app.segmentedControls["matters.segments"].buttons["任务"].tap()
        let switcher = app.segmentedControls["tasks.shown"]
        XCTAssertTrue(switcher.waitForExistence(timeout: 5))
        capture("task-switcher")
        XCTAssertGreaterThan(switcher.frame.width, 88)
        switcher.buttons["看板"].tap()
        app.staticTexts["Publish the release brief"].tap()
        for phrase in ["等到指定日期", "到达指定日期"] {
            let label = app.descendants(matching: .any).matching(NSPredicate(
                format: "label CONTAINS %@ OR value CONTAINS %@", phrase, phrase
            )).firstMatch
            XCTAssertTrue(label.waitForExistence(timeout: 8), app.debugDescription)
        }
        capture("scheduled-wait")
    }

    func testBoardDeliverableCanBePreviewedAndSaved() {
        let app = launch()
        app.tabBars.buttons["Matters"].tap()
        app.segmentedControls["matters.segments"].buttons["Tasks"].tap()
        app.segmentedControls["tasks.shown"].buttons["Board"].tap()

        let task = app.staticTexts["Publish the release brief"]
        XCTAssertTrue(task.waitForExistence(timeout: 10))
        capture("08-board")
        task.tap()
        let deliverable = app.buttons["Release brief.txt"]
        XCTAssertTrue(deliverable.waitForExistence(timeout: 10))
        deliverable.tap()
        let share = element("deliverable.saveOrShare", in: app)
        XCTAssertTrue(share.waitForExistence(timeout: 10), app.debugDescription)
        capture("09-deliverable-preview")
        saveToFiles(share, in: app)
    }

    private func saveToFiles(_ share: XCUIElement, in app: XCUIApplication) {
        share.tap()
        let saveToFiles = app.descendants(matching: .any).matching(NSPredicate(
            format: "label == %@ AND (elementType == %d OR elementType == %d)",
            "Save to Files", XCUIElement.ElementType.cell.rawValue, XCUIElement.ElementType.button.rawValue
        )).firstMatch
        XCTAssertTrue(saveToFiles.waitForExistence(timeout: 10), app.debugDescription)
        saveToFiles.tap()
        let save = app.buttons["Save"]
        // Files can expose the folder title before its toolbar finishes loading.
        guard save.waitForExistence(timeout: 30) else {
            XCTFail(app.debugDescription)
            return
        }
        let localStorage = app.cells.containing(.staticText, identifier: "On My iPhone").firstMatch
        if localStorage.isHittable {
            localStorage.tap()
        } else if !save.isEnabled && !app.navigationBars.staticTexts["On My iPhone"].exists {
            let location = app.staticTexts["On My iPhone"].firstMatch
            XCTAssertTrue(location.waitForExistence(timeout: 10), app.debugDescription)
            location.tap()
        }
        let saveReady = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in save.isEnabled && save.isHittable }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [saveReady], timeout: 15), .completed, app.debugDescription)
        capture("10-deliverable-save")
        save.tap()
        let replace = app.buttons["Replace"]
        let saveOrReplace = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in !save.exists || replace.isHittable }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [saveOrReplace], timeout: 30), .completed, app.debugDescription)
        if replace.isHittable { replace.tap() }
        XCTAssertTrue(save.waitForNonExistence(timeout: 30), app.debugDescription)
        XCTAssertTrue(share.isHittable, app.debugDescription)
    }

    func testCompletedTaskNotificationOpensTheTask() {
        let app = launch("notification")
        let banner = springboard.staticTexts["Studio task completed"]
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        capture("11-completion-notification")
        banner.tap()

        XCTAssertTrue(app.staticTexts["Release brief.txt"].waitForExistence(timeout: 10))
        capture("12-notification-opened-task")
    }

    private func launch(_ mode: String = "studio", chinese: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", chinese ? "(zh-Hans)" : "(en)", "-AppleLocale", chinese ? "zh_CN" : "en_US"]
        if mode == "turns-zh" {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]
        }
        app.launchEnvironment["LUMENBOX_CORE_UI_FIXTURE"] = mode
        app.launch()
        let allow = springboard.alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }
        return app
    }

    /// No server answers here, so leaving an account says that it could not be told to stop waking this phone.
    private func closePushWarning(in app: XCUIApplication) {
        let warning = app.alerts["Notifications may still arrive"]
        XCTAssertTrue(warning.waitForExistence(timeout: 15), app.debugDescription)
        warning.buttons["OK"].tap()
        XCTAssertTrue(warning.waitForNonExistence(timeout: 5))
    }

    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func capture(_ name: String) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
