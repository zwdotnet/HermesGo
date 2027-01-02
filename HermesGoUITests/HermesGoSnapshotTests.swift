import UIKit
import XCTest

final class HermesGoSnapshotTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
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
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        let app = XCUIApplication()

        // 1. Dark Chat bottom: verify exact left/right margins + full-width table + staged image + voice & bookmark controls
        app.launchArguments = ["--uitest-demo", "--uitest-chat", "--uitest-staged-image"]
        app.launch()
        XCTAssertTrue(app.buttons["composer_model_button"].waitForExistence(timeout: 25))
        XCTAssertTrue(app.buttons["composer_voice_button"].exists, "On-device voice button should render in composer")
        XCTAssertTrue(app.buttons["message_branch_m-2"].exists, "Per-message branch button should render in assistant footer")
        XCTAssertTrue(app.buttons["message_bookmark_m-2"].exists, "Message bookmark button should render in assistant footer")
        XCTAssertTrue(app.buttons["message_select_text_m-2"].exists, "Free text selection ('字') button should render in assistant footer")
        XCTAssertFalse(app.buttons["scroll_to_bottom_button"].exists)
        capture("01_chat_dark_typography")

        // 2. Scroll up to verify collapsed summary text ("已完成，共12步，用时1分24秒") & ↓ button appears
        let scrollBtn = app.buttons["scroll_to_bottom_button"]
        let toggleBtn = app.buttons["process_group_toggle"]
        for _ in 0..<3 {
            let startCoord = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            let endCoord = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.68))
            startCoord.press(forDuration: 0.05, thenDragTo: endCoord)
            if scrollBtn.waitForExistence(timeout: 3), toggleBtn.exists, toggleBtn.isHittable {
                break
            }
        }
        XCTAssertTrue(scrollBtn.waitForExistence(timeout: 4), "Scroll-to-bottom pill should appear when scrolled up")
        XCTAssertTrue(toggleBtn.waitForExistence(timeout: 4), "Process toggle button MUST exist in standard conversation")
        XCTAssertTrue(toggleBtn.isHittable, "Process toggle button MUST be hittable before measuring anchor")
        capture("02_chat_dark_process_summary")

        // 3. Tap process group toggle to EXPAND and COLLAPSE, asserting zero Y-drift on both toggle bar and body start
        let stdBodyView = app.textViews.matching(
            NSPredicate(format: "value CONTAINS '你抓得很准' OR label CONTAINS '你抓得很准'")
        ).firstMatch
        XCTAssertTrue(stdBodyView.waitForExistence(timeout: 4), "Standard assistant body text view must be visible below toggle")
        let yBefore = toggleBtn.frame.minY
        let bodyYBefore = stdBodyView.frame.minY

        toggleBtn.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.45))
        capture("03_chat_dark_process_expanded")
        let yExpanded = toggleBtn.frame.minY
        let bodyYExpanded = stdBodyView.frame.minY
        let expandDelta = yExpanded - yBefore
        let bodyExpandDelta = bodyYExpanded - bodyYBefore
        print("PROCESS_TOGGLE_Y before=\(yBefore) after=\(yExpanded) delta=\(expandDelta) bodyDelta=\(bodyExpandDelta)")
        XCTAssertLessThanOrEqual(abs(expandDelta), 0.5, "Process group expand must keep toggle bar anchored upward with zero jump")
        XCTAssertLessThanOrEqual(abs(bodyExpandDelta), 0.5, "Process group expand must keep assistant body start at zero jump")

        toggleBtn.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        let yCollapsed = toggleBtn.frame.minY
        let bodyYCollapsed = stdBodyView.frame.minY
        let collapseDelta = yCollapsed - yBefore
        let bodyCollapseDelta = bodyYCollapsed - bodyYBefore
        print("PROCESS_COLLAPSE_Y before=\(yBefore) after=\(yCollapsed) delta=\(collapseDelta) bodyDelta=\(bodyCollapseDelta)")
        XCTAssertLessThanOrEqual(abs(collapseDelta), 0.5, "Process group collapse must keep toggle bar anchored with zero jump")
        XCTAssertLessThanOrEqual(abs(bodyCollapseDelta), 0.5, "Process group collapse must keep assistant body start at zero jump")

        // 4. Tap one-tap ↓ button and verify it scrolls back to bottom & hides the button
        XCTAssertTrue(scrollBtn.waitForExistence(timeout: 3))
        scrollBtn.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        XCTAssertFalse(scrollBtn.exists, "Scroll-to-bottom pill should hide after tapping ↓ to reach bottom")

        // 5. Switch sessions (demo-2 -> demo-1) and verify left margin & layout remain clean
        app.buttons["nav_drawer_button"].tap()
        XCTAssertTrue(app.buttons["session_row_demo-2"].waitForExistence(timeout: 4))
        app.buttons["session_row_demo-2"].tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        app.buttons["nav_drawer_button"].tap()
        XCTAssertTrue(app.buttons["session_row_demo-1"].waitForExistence(timeout: 4))
        app.buttons["session_row_demo-1"].tap()
        capture("04_chat_dark_after_switch")
        app.terminate()

        // 6. Light Chat + live running timer + inline queued status + queued edit/cancel execution
        app.launchArguments = ["--uitest-demo", "--uitest-light", "--uitest-chat", "--uitest-streaming"]
        app.launch()
        XCTAssertTrue(app.buttons["nav_drawer_button"].waitForExistence(timeout: 12))
        let editQueuedBtn = app.buttons["edit_queued_message_button"]
        let cancelQueuedBtn = app.buttons["cancel_queued_message_button"]
        XCTAssertTrue(editQueuedBtn.waitForExistence(timeout: 4), "Queued edit button should render")
        XCTAssertTrue(cancelQueuedBtn.exists, "Queued cancel button should render")
        capture("05_chat_light_streaming_queued")

        // Exercise queued prompt cancellation and assert the queued item is actually removed
        cancelQueuedBtn.tap()
        let queuedGone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: cancelQueuedBtn)
        wait(for: [queuedGone], timeout: 4)

        // 7. Light Sidebar: verify followed sessions, spinner, green dot, full-width folder header tap, subagent filtering + Sheets
        app.buttons["nav_drawer_button"].tap()
        XCTAssertTrue(app.buttons["session_row_demo-1"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["followed_session_row_demo-1"].exists, "Running/selected session should appear in followed sessions section")
        XCTAssertTrue(app.buttons["followed_session_row_demo-2"].exists, "Background running session should appear in followed sessions section")
        XCTAssertTrue(app.buttons["followed_session_row_demo-3"].exists, "Unread session should appear in followed sessions section")
        XCTAssertTrue(app.buttons["followed_session_row_demo-8"].exists, "Pinned cross-workspace session should appear in followed sessions section")
        XCTAssertFalse(app.buttons["followed_session_row_demo-subagent-1"].exists, "Subagent session must never appear in followed sessions section")
        XCTAssertFalse(app.buttons["followed_session_row_demo-subagent-2"].exists, "Subagent session must never appear in followed sessions section")
        XCTAssertFalse(app.buttons["session_row_demo-subagent-1"].exists, "Subagent session (source=subagent) must never appear in sidebar")
        XCTAssertFalse(app.buttons["session_row_demo-subagent-2"].exists, "Subagent session (created_source=subagent) must never appear in sidebar")
        capture("06_sidebar_status")

        // Verify collapse & expand of the top followed sessions section
        let followedCollapseBtn = app.buttons["sidebar_followed_collapse_button"]
        XCTAssertTrue(followedCollapseBtn.waitForExistence(timeout: 4))
        followedCollapseBtn.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        XCTAssertFalse(app.buttons["followed_session_row_demo-1"].exists, "Followed sessions list should collapse when chevron is tapped")
        followedCollapseBtn.tap()
        XCTAssertTrue(app.buttons["followed_session_row_demo-1"].waitForExistence(timeout: 4), "Followed sessions list should expand again")

        // Verify Followed Sessions management sheet & mark-all-read flow
        let followedHeaderBtn = app.buttons["sidebar_followed_header_button"]
        XCTAssertTrue(followedHeaderBtn.waitForExistence(timeout: 4))
        followedHeaderBtn.tap()
        let closeFollowedBtn = app.buttons["followed_sheet_close_button"]
        XCTAssertTrue(closeFollowedBtn.waitForExistence(timeout: 4), "Followed sessions sheet should open")
        XCTAssertTrue(app.buttons["followed_sheet_row_demo-8"].exists, "Cross-workspace pinned session should appear in followed sheet")
        capture("14_followed_sessions_sheet")
        let markAllReadBtn = app.buttons["followed_sheet_mark_all_read_button"]
        XCTAssertTrue(markAllReadBtn.exists, "Mark all read button should appear while unread followed sessions exist")
        markAllReadBtn.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        closeFollowedBtn.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.55))
        XCTAssertFalse(app.buttons["followed_session_row_demo-3"].exists, "Unread-only session should leave followed section after mark-all-read")

        let bookmarksBtn = app.buttons["sidebar_bookmarks_button"]
        XCTAssertTrue(bookmarksBtn.waitForExistence(timeout: 4))
        bookmarksBtn.tap()
        let closeBookmarks = app.buttons["bookmarks_close_button"]
        XCTAssertTrue(closeBookmarks.waitForExistence(timeout: 4), "Bookmarks sheet should open")
        capture("11_bookmarks_sheet")
        closeBookmarks.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))

        let folderBtn = app.buttons["folder_header_ops"]
        XCTAssertTrue(folderBtn.waitForExistence(timeout: 4))
        folderBtn.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.5)).tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        XCTAssertFalse(app.buttons["session_row_demo-1"].exists, "Folder should collapse when tapping empty row area")
        folderBtn.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.5)).tap()

        // 8. Network report bottom (4 probes) + logs version check
        // Use normalized coordinate drag rather than `app.swipeUp()` so active `--uitest-streaming` spinners
        // never stall XCTest's full-hierarchy idle query detector on loaded CI runners.
        let pingBtn = app.buttons["sidebar_ping_button"]
        XCTAssertTrue(pingBtn.waitForExistence(timeout: 4))
        pingBtn.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.7))
        let reportDragStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78))
        let reportDragEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.22))
        reportDragStart.press(forDuration: 0.05, thenDragTo: reportDragEnd)
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        capture("07_network_report_bottom")
        app.terminate()

        // 9. Failed-message retry/remove controls + multi-select Clarify card
        app.launchArguments = ["--uitest-demo", "--uitest-chat", "--uitest-failed-send"]
        app.launch()
        let retryBtn = app.buttons["retry_failed_message_button"]
        XCTAssertTrue(retryBtn.waitForExistence(timeout: 12), "Retry button should appear for failed user messages")
        XCTAssertTrue(app.buttons["dismiss_failed_message_button"].exists)

        let choice1 = app.buttons["clarify_choice_q-targets_nginx error.log"]
        let choice2 = app.buttons["clarify_choice_q-targets_docker logs"]
        XCTAssertTrue(choice1.waitForExistence(timeout: 4))
        XCTAssertTrue(choice2.exists)
        choice1.tap()
        choice2.tap()
        capture("08_chat_failed_retry_and_clarify")

        let submitClarify = app.buttons["clarify_submit_button"]
        XCTAssertTrue(submitClarify.waitForExistence(timeout: 3))
        XCTAssertTrue(submitClarify.isEnabled)
        submitClarify.tap()
        let clarifyGone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: submitClarify)
        wait(for: [clarifyGone], timeout: 4)

        XCTAssertTrue(retryBtn.waitForExistence(timeout: 4))
        retryBtn.tap()
        let retryGone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: retryBtn)
        wait(for: [retryGone], timeout: 4)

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

        // Scroll to bottom of Settings and verify dev build displays build number in About section
        for _ in 0..<3 {
            let dragUpStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.80))
            let dragUpEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.20))
            dragUpStart.press(forDuration: 0.02, thenDragTo: dragUpEnd)
        }
        let versionTitle = app.staticTexts["settings_version_title"]
        XCTAssertTrue(versionTitle.waitForExistence(timeout: 4), "About version row should be visible at bottom of Settings")
        XCTAssertTrue(
            versionTitle.label.contains("(") && versionTitle.label.contains(")"),
            "Dev build Settings row should include build number, got: \(versionTitle.label)"
        )
        capture("15_settings_about_version")
        app.terminate()

        // 11. Verify long multiline draft stays strictly clamped & clipped inside composer bounds
        app.launchArguments = ["--uitest-demo", "--uitest-chat", "--uitest-long-draft"]
        app.launch()
        XCTAssertTrue(app.buttons["composer_send_button"].waitForExistence(timeout: 12))
        capture("10_composer_long_draft_clamped")
        app.terminate()

        // 12. Verify 220-message virtualized chat list: instant bottom landing, bidirectional PROCESS_TOGGLE_Y delta=0.0,
        //     scroll-to-bottom jump, and intermediate node (#218) branching with suffix truncation
        app.launchArguments = ["--uitest-demo", "--uitest-chat", "--uitest-long-chat"]
        app.launch()
        XCTAssertTrue(app.buttons["composer_model_button"].waitForExistence(timeout: 15))
        let lastBookmark = app.buttons["message_bookmark_m-long-220"]
        XCTAssertTrue(lastBookmark.waitForExistence(timeout: 6), "220-message virtualized chat should land directly on message #220")
        XCTAssertFalse(app.buttons["scroll_to_bottom_button"].exists, "220-message chat should start pinned to bottom")
        capture("12_long_chat_220_virtualized")

        let longToggle = app.buttons["process_group_toggle"]
        for _ in 0..<2 where (!longToggle.exists || !longToggle.isHittable) {
            let dragStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            let dragEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
            dragStart.press(forDuration: 0.02, thenDragTo: dragEnd)
        }
        XCTAssertTrue(longToggle.waitForExistence(timeout: 4), "Process toggle on message #220 should be reachable")
        let longBodyView = app.textViews.matching(
            NSPredicate(format: "value CONTAINS '虚拟化列表验证' OR label CONTAINS '虚拟化列表验证'")
        ).firstMatch
        XCTAssertTrue(longBodyView.waitForExistence(timeout: 4), "Message #220 body text view must be visible below toggle")

        let longYBefore = longToggle.frame.minY
        let longBodyBefore = longBodyView.frame.minY
        longToggle.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        let longYExpanded = longToggle.frame.minY
        let longBodyExpanded = longBodyView.frame.minY
        let longExpandDelta = longYExpanded - longYBefore
        let longBodyExpandDelta = longBodyExpanded - longBodyBefore
        print("LONG_CHAT_PROCESS_TOGGLE_Y before=\(longYBefore) after=\(longYExpanded) delta=\(longExpandDelta) bodyDelta=\(longBodyExpandDelta)")
        XCTAssertLessThanOrEqual(abs(longExpandDelta), 0.5, "220-message virtualized list must preserve PROCESS_TOGGLE_Y delta=0.0 on expand")
        XCTAssertLessThanOrEqual(abs(longBodyExpandDelta), 0.5, "220-message body start must preserve delta=0.0 on expand")

        longToggle.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        let longYCollapsed = longToggle.frame.minY
        let longBodyCollapsed = longBodyView.frame.minY
        let longCollapseDelta = longYCollapsed - longYBefore
        let longBodyCollapseDelta = longBodyCollapsed - longBodyBefore
        print("LONG_CHAT_PROCESS_COLLAPSE_Y before=\(longYBefore) after=\(longYCollapsed) delta=\(longCollapseDelta) bodyDelta=\(longBodyCollapseDelta)")
        XCTAssertLessThanOrEqual(abs(longCollapseDelta), 0.5, "220-message virtualized list must preserve delta=0.0 on collapse")
        XCTAssertLessThanOrEqual(abs(longBodyCollapseDelta), 0.5, "220-message body start must preserve delta=0.0 on collapse")

        let flingStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.24))
        let flingEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.80))
        flingStart.press(forDuration: 0.04, thenDragTo: flingEnd)
        flingStart.press(forDuration: 0.04, thenDragTo: flingEnd)
        let longScrollBtn = app.buttons["scroll_to_bottom_button"]
        XCTAssertTrue(longScrollBtn.waitForExistence(timeout: 4), "Scroll-to-bottom pill should appear after scrolling up in 220-message chat")
        longScrollBtn.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        XCTAssertFalse(longScrollBtn.exists, "Scroll-to-bottom pill should hide after jumping back to bottom of 220-message chat")
        XCTAssertTrue(lastBookmark.waitForExistence(timeout: 4), "Message #220 should be visible again after jumping to bottom")

        // Scroll slightly upward to intermediate node #218, branch from #218, and verify new identity + retained prefix + truncated suffix (#220 absent)
        let midBranchBtn = app.buttons["message_branch_m-long-218"]
        for _ in 0..<6 where (!midBranchBtn.exists || !midBranchBtn.isHittable) {
            let dragStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.36))
            let dragEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.58))
            dragStart.press(forDuration: 0.08, thenDragTo: dragEnd)
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTAssertTrue(midBranchBtn.waitForExistence(timeout: 4), "Intermediate node #218 branch button must be reachable")
        midBranchBtn.tap()

        let branchedTitle = app.staticTexts["chat_top_bar_title"]
        let switchedTitle = expectation(
            for: NSPredicate(format: "label CONTAINS '(分支)'"),
            evaluatedWith: branchedTitle
        )
        wait(for: [switchedTitle], timeout: 4)
        XCTAssertTrue(app.buttons["message_bookmark_m-long-218"].waitForExistence(timeout: 4), "Branched session must retain prefix through intermediate node #218")
        XCTAssertFalse(app.buttons["message_bookmark_m-long-220"].exists, "Branched session from #218 must NOT retain truncated suffix #220")
        app.terminate()
    }

    func testIPadLandscapeSplitLayout() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }
        defer { XCUIDevice.shared.orientation = .portrait }

        let app = XCUIApplication()
        app.launchArguments = ["--uitest-demo", "--uitest-chat"]
        app.launch()

        let modelBtn = app.buttons["composer_model_button"]
        XCTAssertTrue(modelBtn.waitForExistence(timeout: 20), "Chat composer must render on iPad launch")

        XCUIDevice.shared.orientation = .landscapeLeft
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))

        // In iPad landscape regular width (>= 768pt), permanent two-column split layout renders sidebar & chat simultaneously
        let settingsBtn = app.buttons["sidebar_settings_button"]
        XCTAssertTrue(settingsBtn.waitForExistence(timeout: 8), "Permanent sidebar must render alongside chat in iPad landscape")
        XCTAssertTrue(settingsBtn.isHittable)
        XCTAssertTrue(modelBtn.isHittable)
        XCTAssertTrue(app.buttons["followed_session_row_demo-1"].exists, "Followed sessions section should render in iPad permanent sidebar")
        XCTAssertTrue(app.buttons["followed_session_row_demo-8"].exists, "Cross-workspace pinned session should render in iPad permanent sidebar")
        XCTAssertFalse(app.buttons["followed_session_row_demo-subagent-1"].exists, "Subagent sessions must never appear in iPad followed section")
        XCTAssertFalse(app.buttons["session_row_demo-subagent-1"].exists, "Subagent sessions must never appear in iPad permanent sidebar")
        XCTAssertFalse(app.buttons["session_row_demo-subagent-2"].exists, "Subagent sessions must never appear in iPad permanent sidebar")
        capture("13_ipad_landscape_split")
        app.terminate()
    }
}
