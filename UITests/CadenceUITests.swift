import XCTest

@MainActor
final class CadenceUITests: XCTestCase {
    private func resize(_ window: XCUIElement, to width: CGFloat) {
        guard abs(window.frame.width - width) > 1 else { return }
        let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.6)).withOffset(CGVector(dx: -1, dy: 0))
        let destination = edge.withOffset(CGVector(dx: width - window.frame.width, dy: 0))
        edge.click(forDuration: 0.15, thenDragTo: destination)
        if window.frame.width + 1 < width {
            let left = window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.6)).withOffset(CGVector(dx: 1, dy: 0))
            left.click(forDuration: 0.15, thenDragTo: left.withOffset(CGVector(dx: window.frame.width - width, dy: 0)))
        }
    }

    private func capture(_ window: XCUIElement, name: String) {
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testFreshLibraryAndKeyboardEditing() throws {
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let app = XCUIApplication()
        app.launchEnvironment["CADENCE_TEST_ROOT"] = root.path
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES"]
        app.launch()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: root)
        }
        let window = app.windows.firstMatch
        XCTAssertTrue(window.buttons["Connect Spotify…"].waitForExistence(timeout: 10))
        XCTAssertFalse(window.links["Explore Demo Library"].exists)
        resize(window, to: 1120)
        capture(window, name: "First launch")
        app.terminate()
        app.launchEnvironment["CADENCE_TEST_LIBRARY"] = "1"
        app.launch()
        let track = window.staticTexts["Glass Harbor"].firstMatch
        XCTAssertTrue(track.waitForExistence(timeout: 8))
        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(window.tables.firstMatch.waitForExistence(timeout: 4))
        track.click()
        XCTAssertTrue(window.buttons["Tag"].wait(for: \.isEnabled, toEqual: true, timeout: 3))
        app.typeKey(.downArrow, modifierFlags: .shift)
        app.typeKey(.downArrow, modifierFlags: .shift)
        app.typeKey("t", modifierFlags: [])
        XCTAssertTrue(app.staticTexts["Tag 3 Tracks"].waitForExistence(timeout: 5))
        app.typeText("Focus")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(window.staticTexts["Focus"].firstMatch.waitForExistence(timeout: 5))
        func tag(_ name: String, count: Int) {
            app.typeKey("t", modifierFlags: [])
            XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 4))
            XCTAssertTrue(app.staticTexts[count == 1 ? "Tag Track" : "Tag \(count) Tracks"].firstMatch.exists)
            app.typeText(name)
            app.typeKey(.return, modifierFlags: [])
            XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 5))
            XCTAssertTrue(window.staticTexts[name].firstMatch.waitForExistence(timeout: 4))
        }
        app.typeKey(.upArrow, modifierFlags: .shift)
        tag("Instrumental", count: 2)
        let second = window.staticTexts["Daylight Signal"].firstMatch
        app.typeKey(.upArrow, modifierFlags: [])
        app.typeKey(.downArrow, modifierFlags: [])
        tag("Intense", count: 1)
        app.typeKey("n", modifierFlags: [.command, .shift])
        let presets = app.menuButtons["Presets"].firstMatch
        XCTAssertTrue(presets.waitForExistence(timeout: 4))
        presets.click()
        app.menuItems["Deep work"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["1 match"].firstMatch.waitForExistence(timeout: 5))
        app.checkBoxes["Pin to sidebar"].firstMatch.click()
        capture(window, name: "Deep work")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 4))
        XCTAssertTrue(window.buttons["Edit Rules"].firstMatch.waitForExistence(timeout: 4))
        XCTAssertTrue(second.exists)
        XCTAssertFalse(track.exists)
        second.click()
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(window.buttons["Pause"].firstMatch.waitForExistence(timeout: 4))
        capture(window, name: "Playing")
        app.typeKey("s", modifierFlags: [])
        let snooze = app.buttons["Hide for 30 days"].firstMatch
        XCTAssertTrue(snooze.waitForExistence(timeout: 5))
        snooze.click()
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 4))
        XCTAssertTrue(window.staticTexts["No matches"].firstMatch.waitForExistence(timeout: 4))
        XCTAssertTrue(window.buttons["Pause"].firstMatch.exists)
        app.typeKey("z", modifierFlags: .command)
        XCTAssertTrue(window.staticTexts["No matches"].firstMatch.waitForNonExistence(timeout: 4))
        app.typeKey("k", modifierFlags: .command)
        let command = window.buttons["command-suggestion-0"]
        XCTAssertTrue(command.waitForExistence(timeout: 4))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(command.waitForNonExistence(timeout: 4))
        window.staticTexts["All Tracks"].firstMatch.click()
        XCTAssertTrue(track.waitForExistence(timeout: 5))
        track.click()
        window.buttons["Toggle Inspector"].firstMatch.click()
        let remove = window.buttons["Remove Intense"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 4))
        remove.click()
        window.staticTexts["Deep work"].firstMatch.click()
        XCTAssertTrue(window.buttons["Edit Rules"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(track.exists)
        track.click()
        XCTAssertTrue(window.staticTexts["Why this matches"].firstMatch.waitForExistence(timeout: 5))
        capture(window, name: "Inspector")
        app.typeKey("m", modifierFlags: [.command, .shift])
        let mini = app.windows["Mini-Player"].firstMatch
        XCTAssertTrue(mini.waitForExistence(timeout: 5))
        XCTAssertTrue(mini.buttons["Pause"].firstMatch.exists)
        capture(mini, name: "Mini")
        mini.buttons[XCUIIdentifierCloseWindow].click()
        app.typeKey("f", modifierFlags: .command)
        app.typeText("ts")
        XCTAssertFalse(app.sheets.firstMatch.exists)
        XCTAssertTrue(
            window.textFields.matching(NSPredicate(format: "value == 'ts'")).firstMatch.waitForExistence(timeout: 4))
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey("n", modifierFlags: [.command, .shift])
        XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 4))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 4))
        app.terminate()
        app.launch()
        XCTAssertTrue(window.buttons["Edit Rules"].firstMatch.waitForExistence(timeout: 6))
        XCTAssertTrue(track.exists && second.exists)
    }

    func testPersonalImportAndSettings() {
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let app = XCUIApplication()
        app.launchEnvironment["CADENCE_TEST_ROOT"] = root.path
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES"]
        app.launch()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: root)
        }
        let window = app.windows.firstMatch
        XCTAssertTrue(window.buttons["Import Tracks…"].waitForExistence(timeout: 10))
        window.buttons["Import Tracks…"].click()
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.typeText("spotify:track:" + String(repeating: "X", count: 22) + " First light")
        let apply = app.buttons["Import 1"].firstMatch
        XCTAssertTrue(apply.waitForExistence(timeout: 4))
        capture(window, name: "Import")
        apply.click()
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 4))
        XCTAssertTrue(window.staticTexts["First light"].firstMatch.waitForExistence(timeout: 4))
        app.typeKey(",", modifierFlags: .command)
        let connect = app.buttons["Connect"].firstMatch
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        XCTAssertFalse(connect.isEnabled)
        capture(app.windows.containing(.button, identifier: "Connect").firstMatch, name: "Settings")
        app.terminate()
        app.launchArguments.append("--connect")
        app.launch()
        XCTAssertTrue(app.staticTexts["First light"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        XCTAssertFalse(connect.isEnabled)
    }

    func testAdaptiveLayout() {
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let app = XCUIApplication()
        app.launchEnvironment["CADENCE_TEST_ROOT"] = root.path
        app.launchEnvironment["CADENCE_TEST_LIBRARY"] = "1"
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES", "--dark"]
        app.launch()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: root)
        }
        let window = app.windows.firstMatch
        let track = window.staticTexts["Glass Harbor"].firstMatch
        XCTAssertTrue(track.waitForExistence(timeout: 8))
        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(window.tables.firstMatch.waitForExistence(timeout: 4))
        app.typeKey("k", modifierFlags: .command)
        app.typeText("Untagged")
        app.typeKey(.return, modifierFlags: [])
        let tagged = window.staticTexts["Fault Lines"].firstMatch
        XCTAssertTrue(tagged.waitForNonExistence(timeout: 4))
        window.staticTexts["All Tracks"].firstMatch.click()
        XCTAssertTrue(tagged.waitForExistence(timeout: 4))
        resize(window, to: 1120)
        track.click()
        window.buttons["Toggle Inspector"].firstMatch.click()
        XCTAssertTrue(window.textFields["Personal label"].firstMatch.waitForExistence(timeout: 4))
        for width in [1440, 1024, 720] {
            resize(window, to: CGFloat(width))
            XCTAssertTrue(track.exists)
            if width <= 1024 {
                XCTAssertTrue(window.textFields["Personal label"].firstMatch.waitForNonExistence(timeout: 4))
            }
            capture(window, name: "Layout \(width)")
        }
        resize(window, to: 1120)
    }
}
