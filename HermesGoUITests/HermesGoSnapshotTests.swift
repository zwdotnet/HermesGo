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

    func testCaptureV012Screens() throws {
        let app = XCUIApplication()

        // 1. Dark Chat: DSH typography + bold CJK + full-width table + staged image
        app.launchArguments = ["--uitest-demo", "--uitest-chat", "--uitest-staged-image"]
        app.launch()
        XCTAssertTrue(app.buttons["composer_model_button"].waitForExistence(timeout: 12))
        capture("01_chat_dark_typography")

        // 2. Dark Reasoning Slider & Stage 2 Model Picker regression check
        app.buttons["composer_model_button"].tap()
        capture("06_reasoning_slider")
        if app.buttons["model_settings_open_picker"].waitForExistence(timeout: 5) {
            app.buttons["model_settings_open_picker"].tap()
            capture("07_model_picker_dedup")
        }
        app.terminate()

        // 3. Light Chat: DSH light theme (pure white bg, grey bubble, typography) + 3-line wrapped composer
        app.launchArguments = ["--uitest-demo", "--uitest-light", "--uitest-chat", "--uitest-long-draft"]
        app.launch()
        XCTAssertTrue(app.buttons["nav_drawer_button"].waitForExistence(timeout: 12))
        capture("02_chat_light_typography")

        // 4. Open Sidebar -> tap ping badge -> Light Network Report (matching DSH screenshot 4)
        app.buttons["nav_drawer_button"].tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.45))
        if app.buttons["sidebar_ping_button"].waitForExistence(timeout: 5) {
            app.buttons["sidebar_ping_button"].tap()
            capture("03_network_report_light")

            // 5. Scroll down to reveal channels & live diagnostics card, then open Diagnostic Log viewer
            app.swipeUp()
            capture("04_network_report_bottom")
            if app.buttons["network_open_logs_button"].waitForExistence(timeout: 5) {
                app.buttons["network_open_logs_button"].tap()
                capture("05_diagnostic_logs")
            }
        }
        app.terminate()
    }
}
