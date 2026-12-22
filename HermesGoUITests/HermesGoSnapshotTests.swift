import XCTest

final class HermesGoSnapshotTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    private func capture(_ name: String) {
        RunLoop.current.run(until: Date().addingTimeInterval(0.7))
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testCaptureV030Screens() throws {
        let app = XCUIApplication()

        // 1. Dark Chat bottom: verify exact left/right margins + full-width table + staged image + voice & bookmark controls
        app.launchArguments = ["--uitest-demo", "--uitest-chat", "--uitest-staged-image"]
        app.launch()
        XCTAssertTrue(app.buttons["composer_model_button"].waitForExistence(timeout: 25))
        XCTAssertTrue(app.buttons["composer_voice_button"].exists, "On-device voice button should render in composer")
        XCTAssertTrue(app.buttons["message_branch_m-2"].exists, "Per-message branch button should render in assistant footer")
        XCTAssertTrue(app.buttons["message_bookmark_m-2"].exists, "Message bookmark button should render in assistant footer")
        XCTAssertFalse(app.buttons["scroll_to_bottom_button"].exists)
        capture("01_chat_dark_typography")

        // 2. Scroll up to verify collapsed summary text ("已完成，共12步，用时1分24秒") & ↓ button appears
        let scrollBtn = app.buttons["scroll_to_bottom_button"]
        let toggleBtn = app.buttons["process_group_toggle"]
        for _ in 0..<2 {
            let startCoord = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            let endCoord = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.66))
            startCoord.press(forDuration: 0.05, thenDragTo: endCoord)
            if scrollBtn.waitForExistence(timeout: 3), toggleBtn.exists {
                break
            }
        }
        XCTAssertTrue(scrollBtn.waitForExistence(timeout: 4), "Scroll-to-bottom pill should appear when scrolled up")
        capture("02_chat_dark_process_summary")

        // 3. Tap process group toggle and verify summary bar stays anchored while content expands upward
        if toggleBtn.waitForExistence(timeout: 4) {
            let yBefore = toggleBtn.frame.minY
            toggleBtn.tap()
            capture("03_chat_dark_process_expanded")
            let yAfter = toggleBtn.frame.minY
            print("PROCESS_TOGGLE_Y before=\(yBefore) after=\(yAfter) delta=\(yAfter - yBefore)")
            XCTAssertLessThanOrEqual(abs(yAfter - yBefore), 1.0, "Process group toggle must expand upward without jumping body text")
        }

        // 4. Tap one-tap ↓ button and verify it scrolls back to bottom & hides the button
        if scrollBtn.waitForExistence(timeout: 3) {
            scrollBtn.tap()
            RunLoop.current.run(until: Date().addingTimeInterval(0.8))
            XCTAssertFalse(scrollBtn.exists, "Scroll-to-bottom pill should hide after tapping ↓ to reach bottom")
        }

        // 5. Switch sessions (demo-2 -> demo-1) and verify left margin & layout remain clean
        app.buttons["nav_drawer_button"].tap()
        if app.buttons["session_row_demo-2"].waitForExistence(timeout: 4) {
            app.buttons["session_row_demo-2"].tap()
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            app.buttons["nav_drawer_button"].tap()
            if app.buttons["session_row_demo-1"].waitForExistence(timeout: 4) {
                app.buttons["session_row_demo-1"].tap()
            }
        }
        capture("04_chat_dark_after_switch")
        app.terminate()

        // 6. Light Chat + live running timer + inline queued status + v0.3.0 queued edit/cancel buttons
        app.launchArguments = ["--uitest-demo", "--uitest-light", "--uitest-chat", "--uitest-streaming"]
        app.launch()
        XCTAssertTrue(app.buttons["nav_drawer_button"].waitForExistence(timeout: 12))
        XCTAssertTrue(app.buttons["edit_queued_message_button"].waitForExistence(timeout: 4), "Queued edit button should render")
        XCTAssertTrue(app.buttons["cancel_queued_message_button"].exists, "Queued cancel button should render")
        capture("05_chat_light_streaming_queued")

        // 7. Light Sidebar: verify spinner, green dot, full-width folder header tap + Bookmarks sheet
        app.buttons["nav_drawer_button"].tap()
        capture("06_sidebar_status")

        let bookmarksBtn = app.buttons["sidebar_bookmarks_button"]
        if bookmarksBtn.waitForExistence(timeout: 4) {
            bookmarksBtn.tap()
            let closeBookmarks = app.buttons["bookmarks_close_button"]
            XCTAssertTrue(closeBookmarks.waitForExistence(timeout: 4), "Bookmarks sheet should open")
            capture("11_bookmarks_sheet")
            closeBookmarks.tap()
            RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        }

        let folderBtn = app.buttons["folder_header_ops"]
        if folderBtn.waitForExistence(timeout: 4) {
            folderBtn.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.5)).tap()
            RunLoop.current.run(until: Date().addingTimeInterval(0.35))
            XCTAssertFalse(app.buttons["session_row_demo-1"].exists, "Folder should collapse when tapping empty row area")
            folderBtn.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.5)).tap()
        }

        // 8. Network report bottom (4 probes) + logs version check
        if app.buttons["sidebar_ping_button"].waitForExistence(timeout: 4) {
            app.buttons["sidebar_ping_button"].tap()
            app.swipeUp()
            capture("07_network_report_bottom")
        }
        app.terminate()

        // 9. Failed-message retry/remove controls + multi-select Clarify card
        app.launchArguments = ["--uitest-demo", "--uitest-chat", "--uitest-failed-send"]
        app.launch()
        let retryBtn = app.buttons["retry_failed_message_button"]
        XCTAssertTrue(retryBtn.waitForExistence(timeout: 12), "Retry button should appear for failed user messages")
        XCTAssertTrue(app.buttons["dismiss_failed_message_button"].exists)

        let choice1 = app.buttons["clarify_choice_q-targets_nginx error.log"]
        let choice2 = app.buttons["clarify_choice_q-targets_docker logs"]
        if choice1.waitForExistence(timeout: 4) && choice2.exists {
            choice1.tap()
            choice2.tap()
        }
        capture("08_chat_failed_retry_and_clarify")

        let submitClarify = app.buttons["clarify_submit_button"]
        if submitClarify.waitForExistence(timeout: 3) && submitClarify.isEnabled {
            submitClarify.tap()
            let clarifyGone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: submitClarify)
            wait(for: [clarifyGone], timeout: 4)
        }

        if retryBtn.waitForExistence(timeout: 4) {
            retryBtn.tap()
            let retryGone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: retryBtn)
            wait(for: [retryGone], timeout: 4)
        }

        // 10. Open Settings via mid-screen full-screen swipe right (native UIKit window pan drawer) & verify typography controls
        let startCoord = app.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.50))
        let endCoord = app.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.50))
        startCoord.press(forDuration: 0.02, thenDragTo: endCoord)
        let settingsBtn = app.buttons["sidebar_settings_button"]
        let becameHittable = expectation(for: NSPredicate(format: "isHittable == true"), evaluatedWith: settingsBtn)
        let waitResult = XCTWaiter.wait(for: [becameHittable], timeout: 4)
        XCTAssertEqual(waitResult, .completed, "Mid-screen swipe right should open drawer and make sidebar_settings_button hittable")
        settingsBtn.tap()
        let largeScaleBtn = app.buttons["settings_font_scale_large"]
        XCTAssertTrue(largeScaleBtn.waitForExistence(timeout: 5), "Font scale controls should render in Settings")
        largeScaleBtn.tap()
        capture("09_settings_typography")
        app.terminate()

        // 11. Verify long multiline draft stays strictly clamped & clipped inside composer bounds
        app.launchArguments = ["--uitest-demo", "--uitest-chat", "--uitest-long-draft"]
        app.launch()
        XCTAssertTrue(app.buttons["composer_send_button"].waitForExistence(timeout: 12))
        capture("10_composer_long_draft_clamped")
        app.terminate()

        // 12. Verify 220-message virtualized chat list: instant bottom landing, PROCESS_TOGGLE_Y delta=0.0, smooth scroll & jump-to-bottom
        app.launchArguments = ["--uitest-demo", "--uitest-chat", "--uitest-long-chat"]
        app.launch()
        XCTAssertTrue(app.buttons["composer_model_button"].waitForExistence(timeout: 15))
        let lastBookmark = app.buttons["message_bookmark_m-long-220"]
        XCTAssertTrue(lastBookmark.waitForExistence(timeout: 6), "220-message virtualized chat should land directly on message #220")
        XCTAssertFalse(app.buttons["scroll_to_bottom_button"].exists, "220-message chat should start pinned to bottom")
        capture("12_long_chat_220_virtualized")

        let longToggle = app.buttons["process_group_toggle"]
        if !longToggle.exists || !longToggle.isHittable {
            let dragStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            let dragEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
            dragStart.press(forDuration: 0.02, thenDragTo: dragEnd)
        }
        XCTAssertTrue(longToggle.waitForExistence(timeout: 4), "Process toggle on message #220 should be reachable")
        let longYBefore = longToggle.frame.minY
        longToggle.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        let longYAfter = longToggle.frame.minY
        print("LONG_CHAT_PROCESS_TOGGLE_Y before=\(longYBefore) after=\(longYAfter) delta=\(longYAfter - longYBefore)")
        XCTAssertLessThanOrEqual(abs(longYAfter - longYBefore), 1.0, "220-message virtualized list must preserve PROCESS_TOGGLE_Y delta=0.0")

        app.swipeDown()
        app.swipeDown()
        let longScrollBtn = app.buttons["scroll_to_bottom_button"]
        XCTAssertTrue(longScrollBtn.waitForExistence(timeout: 4), "Scroll-to-bottom pill should appear after scrolling up in 220-message chat")
        longScrollBtn.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        XCTAssertFalse(longScrollBtn.exists, "Scroll-to-bottom pill should hide after jumping back to bottom of 220-message chat")
        XCTAssertTrue(lastBookmark.waitForExistence(timeout: 4), "Message #220 should be visible again after jumping to bottom")

        // Verify tapping per-message branch button in footer branches from node #220 cleanly
        let branchBtn = app.buttons["message_branch_m-long-220"]
        XCTAssertTrue(branchBtn.waitForExistence(timeout: 4), "Per-message branch button should exist on message #220")
        branchBtn.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        XCTAssertTrue(app.buttons["message_bookmark_m-long-220"].waitForExistence(timeout: 4), "Branched session should retain transcript up through message #220")
        app.terminate()
    }
}
