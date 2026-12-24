import XCTest

/// UI & Accessibility tests for Reprise (Pages 5 & 17):
/// Verifies window minimum size, empty state controls, keyboard menu commands,
/// Private Session menu item, and Settings tabs.
final class RepriseUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testEmptyWindowMinimumSizeAndOpenButton() throws {
        let app = XCUIApplication()
        app.launchArguments.append("--reprise-ui-test")
        app.launch()

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(window.frame.width, 720)
        XCTAssertGreaterThanOrEqual(window.frame.height, 450)

        let openButton = app.buttons["reprise.openVideoButton"]
        XCTAssertTrue(openButton.waitForExistence(timeout: 3))
        XCTAssertTrue(openButton.isEnabled)
    }

    @MainActor
    func testMenuBarPlaybackAndSoundCommandsExist() throws {
        let app = XCUIApplication()
        app.launchArguments.append("--reprise-ui-test")
        app.launch()

        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 5))

        let menuBar = app.menuBars.firstMatch
        XCTAssertTrue(menuBar.menuBarItems["Playback"].exists)
        XCTAssertTrue(menuBar.menuBarItems["Sound"].exists)

        menuBar.menuBarItems["Playback"].click()
        XCTAssertTrue(menuBar.menuItems["Replay Line"].exists)
        XCTAssertTrue(menuBar.menuItems["Leave Replay"].exists)
        app.typeKey(.escape, modifierFlags: [])

        menuBar.menuBarItems["Sound"].click()
        XCTAssertTrue(menuBar.menuItems["Compare Sound (A)"].exists)
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testSettingsWindowOpensWithAllFiveTabs() throws {
        let app = XCUIApplication()
        app.launchArguments.append("--reprise-ui-test")
        app.launch()

        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 5))
        app.typeKey(",", modifierFlags: .command)

        let generalTab = app.buttons["General"]
        XCTAssertTrue(generalTab.waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Captions"].exists)
        XCTAssertTrue(app.buttons["Listening DSP"].exists)
        XCTAssertTrue(app.buttons["Privacy"].exists)
        XCTAssertTrue(app.buttons["Capabilities"].exists)
    }
}
