import XCTest

final class HermesGoSnapshotTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    private func capture(_ name: String) {
        RunLoop.current.run(until: Date().addingTimeInterval(0.65))
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testCaptureV011Screens() throws {
        // 1. Clean Empty Home Screen
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["nav_drawer_button"].waitForExistence(timeout: 10))
        capture("01_home_empty")

        // 2. Sidebar Drawer (5-item folder cap + live 3ms + no dead stubs)
        app.buttons["nav_drawer_button"].tap()
        capture("06_sidebar_5cap")

        // 3. Cron Jobs full-width sheet via Settings
        if app.buttons["sidebar_settings_button"].waitForExistence(timeout: 5) {
            app.buttons["sidebar_settings_button"].tap()
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            if app.staticTexts["定时任务"].waitForExistence(timeout: 5) {
                app.staticTexts["定时任务"].tap()
                capture("07_cron_jobs")
            }
        }
        app.terminate()

        // 4. Chat with 12-step process collapsed + staged image thumbnail inside composer
        app.launchArguments = ["--uitest-demo", "--uitest-chat", "--uitest-staged-image"]
        app.launch()
        XCTAssertTrue(app.buttons["composer_model_button"].waitForExistence(timeout: 10))
        capture("02_chat_collapsed_process")

        // 5. Expand unified process container (bounded scrollable list)
        if app.buttons["process_group_toggle"].waitForExistence(timeout: 5) {
            app.buttons["process_group_toggle"].tap()
            capture("03_chat_expanded_process")
            app.buttons["process_group_toggle"].tap()
        }

        // 6. Stage 1: Reasoning Effort Slider popover (High purple particle gradient)
        app.buttons["composer_model_button"].tap()
        capture("04_reasoning_slider")

        // 7. Stage 2: Full Model Picker (Nous hidden, duplicate model checked only once)
        if app.buttons["model_settings_open_picker"].waitForExistence(timeout: 5) {
            app.buttons["model_settings_open_picker"].tap()
            capture("05_model_picker_dedup")
        }
    }
}
