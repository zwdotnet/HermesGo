import XCTest

final class HermesGoSnapshotTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    private func capture(_ name: String) {
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testCaptureAllPrimaryScreens() throws {
        // 1. Empty Home Screen (Dark)
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["nav_drawer_button"].waitForExistence(timeout: 10))
        capture("01_home_empty")

        // 2. Open Sidebar Drawer
        app.buttons["nav_drawer_button"].tap()
        capture("03_sidebar_drawer")

        // 3. Open Demo Chat Session
        let demoRow = app.buttons["session_row_demo-1"]
        if demoRow.waitForExistence(timeout: 5) {
            demoRow.tap()
        } else {
            // Relaunch directly into chat mode if drawer tap missed
            app.terminate()
            app.launchArguments = ["--uitest-demo", "--uitest-chat"]
            app.launch()
            XCTAssertTrue(app.buttons["composer_model_button"].waitForExistence(timeout: 10))
        }
        capture("02_chat_dark")

        // 4. Model Picker Popover
        if app.buttons["composer_model_button"].waitForExistence(timeout: 5) {
            app.buttons["composer_model_button"].tap()
            capture("04_model_picker")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.2)).tap()
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }

        // 5. Plus Actions & Slash Commands Popover
        if app.buttons["composer_plus_button"].waitForExistence(timeout: 5) {
            app.buttons["composer_plus_button"].tap()
            capture("05_actions_menu")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.2)).tap()
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }

        // 6. Permission Shield Popover
        if app.buttons["composer_shield_button"].waitForExistence(timeout: 5) {
            app.buttons["composer_shield_button"].tap()
            capture("06_permissions_menu")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.2)).tap()
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }

        // 7. Settings Screen
        if app.buttons["nav_drawer_button"].waitForExistence(timeout: 5) {
            app.buttons["nav_drawer_button"].tap()
            if app.buttons["sidebar_settings_button"].waitForExistence(timeout: 5) {
                app.buttons["sidebar_settings_button"].tap()
                capture("07_settings")
            }
        }
    }

    func testCaptureApprovalAndLightMode() throws {
        // 8. Chat with inline Approval Card
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-demo", "--uitest-chat", "--uitest-approval"]
        app.launch()
        XCTAssertTrue(app.buttons["nav_drawer_button"].waitForExistence(timeout: 10))
        // Scroll down to show approval card
        app.swipeUp()
        capture("08_chat_approval")

        // 9. Switch to Light Theme
        app.buttons["nav_drawer_button"].tap()
        if app.buttons["sidebar_theme_toggle"].waitForExistence(timeout: 5) {
            app.buttons["sidebar_theme_toggle"].tap()
            // Close drawer by tapping right edge
            let coord = app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5))
            coord.tap()
            capture("09_chat_light")
        }
    }
}
