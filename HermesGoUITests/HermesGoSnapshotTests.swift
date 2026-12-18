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

    func testCaptureV013Screens() throws {
        let app = XCUIApplication()

        // 1. Dark Chat bottom: DSH typography + full-width table + staged image
        app.launchArguments = ["--uitest-demo", "--uitest-chat", "--uitest-staged-image"]
        app.launch()
        XCTAssertTrue(app.buttons["composer_model_button"].waitForExistence(timeout: 12))
        capture("01_chat_dark_typography")

        // 2. Scroll up to verify collapsed summary text ("已完成，共12步，用时1分24秒")
        app.swipeDown()
        capture("02_chat_dark_process_summary")

        // 3. Dark Reasoning Slider & Stage 2 Model Picker regression check
        app.buttons["composer_model_button"].tap()
        capture("08_reasoning_slider")
        if app.buttons["model_settings_open_picker"].waitForExistence(timeout: 5) {
            app.buttons["model_settings_open_picker"].tap()
            capture("09_model_picker_dedup")
        }
        app.terminate()

        // 4. Light Chat: DSH light theme + 3-line wrapped composer
        app.launchArguments = ["--uitest-demo", "--uitest-light", "--uitest-chat", "--uitest-long-draft"]
        app.launch()
        XCTAssertTrue(app.buttons["nav_drawer_button"].waitForExistence(timeout: 12))
        capture("03_chat_light_typography")

        // 5. Open Sidebar: verify spinner (running demo-2), green dot (unread demo-3), raw 3 ms badge, 5-item cap
        app.buttons["nav_drawer_button"].tap()
        capture("04_sidebar_status")

        // 6. Tap ping badge -> Light Network Report (P50 / P95) -> scroll down (Wi-Fi · VPN, 蜂窝 VPN, 4 probes) -> logs
        if app.buttons["sidebar_ping_button"].waitForExistence(timeout: 5) {
            app.buttons["sidebar_ping_button"].tap()
            capture("05_network_report_top")

            app.swipeUp()
            capture("06_network_report_bottom")
            if app.buttons["network_open_logs_button"].waitForExistence(timeout: 5) {
                app.buttons["network_open_logs_button"].tap()
                capture("07_diagnostic_logs")
            }
        }
        app.terminate()
    }
}
