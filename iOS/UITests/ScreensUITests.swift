import XCTest

/// The replay source plays the fixture through every screen.
final class ScreensUITests: XCTestCase {
    @MainActor private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    @MainActor private func text(_ element: XCUIElement) -> String {
        guard element.exists else { return "" }
        return "\(element.label) \(element.value as? String ?? "")"
    }

    @MainActor private func wait(_ seconds: TimeInterval = 15, _ what: String, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertTrue(condition(), what)
    }

    /// Scrolls until the element is on screen.
    @MainActor private func reveal(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        let found = element(app, id)
        for _ in 0..<4 where !(found.exists && found.isHittable) { app.swipeUp() }
        XCTAssertTrue(found.waitForExistence(timeout: 5), "\(id) should be on screen.")
        return found
    }

    @MainActor func testReplayPlaysThroughEveryScreen() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-replay", "-reset", "-countdown", "1"]
        app.launch()

        // First run: what is recorded, the privacy note and the capability list.
        XCTAssertTrue(app.staticTexts["Privacy"].waitForExistence(timeout: 20) || app.staticTexts["PRIVACY"].exists)
        XCTAssertTrue(element(app, "capability-bodytracking").exists)
        XCTAssertTrue(element(app, "capability-lidar").exists)
        element(app, "first-run-continue").tap()

        // Capture: the replay is tracked, a take is recorded with a clap marker.
        let source = element(app, "source-name")
        XCTAssertTrue(source.waitForExistence(timeout: 10))
        wait(15, "The replay should show a whole body.") { self.text(self.element(app, "body-note")).contains("Whole body in view") }
        XCTAssertTrue(text(source).contains("ARKit body tracking · Replay"))
        XCTAssertFalse(element(app, "source-message").exists)
        let record = element(app, "record")
        record.tap()
        wait(10, "The take should start after the countdown.") { record.label == "Stop" }
        let marker = element(app, "marker")
        marker.tap()
        wait(5, "The clap marker should be counted.") { self.text(marker).contains("1") }
        wait(10, "The take length should advance.") {
            let length = self.text(self.element(app, "take-length"))
            return length.contains(":") && !length.contains("0:00")
        }
        record.tap()

        // Review: three stick figures, scrub, filter, label, save.
        XCTAssertTrue(element(app, "stick-front").waitForExistence(timeout: 20))
        XCTAssertTrue(element(app, "stick-side").exists && element(app, "stick-top").exists)
        let number = element(app, "frame-number")
        XCTAssertTrue(text(number).hasPrefix("1/"))
        let whole = number.label
        element(app, "trim-start").adjust(toNormalizedSliderPosition: 0.35)
        wait(10, "The preview should restart at the beginning of the shorter take.") {
            number.exists && number.label.hasPrefix("1/") && number.label != whole
        }
        let trimmed = number.label
        let wholeCount = try XCTUnwrap(Int(whole.dropFirst(2)))
        let trimmedCount = try XCTUnwrap(Int(trimmed.dropFirst(2)))
        XCTAssertLessThan(trimmedCount, wholeCount)
        element(app, "scrub").adjust(toNormalizedSliderPosition: 0.6)
        XCTAssertFalse(text(number).hasPrefix("1/"))
        element(app, "play").tap()
        app.swipeUp()
        let performer = element(app, "performer")
        XCTAssertTrue(performer.waitForExistence(timeout: 5))
        performer.tap()
        performer.typeText("walk 1")
        app.keyboards.buttons["Return"].firstMatch.tap()
        app.swipeUp()
        let filter = app.switches["filter"]
        XCTAssertTrue(filter.waitForExistence(timeout: 5))
        filter.switches.firstMatch.exists ? filter.switches.firstMatch.tap() : filter.tap()
        let save = element(app, "save-take")
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        wait(10, "The filtered preview should be ready before saving.") { save.isEnabled }
        save.tap()
        wait(15, "The label should be saved.") { app.navigationBars["walk 1"].exists }
        XCTAssertFalse(element(app, "review-failure").exists)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(source.waitForExistence(timeout: 10))

        // Library: the take is listed and opens.
        app.tabBars.buttons["Library"].tap()
        let row = element(app, "take-row")
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["walk 1"].exists)
        row.tap()
        XCTAssertTrue(element(app, "stick-front").waitForExistence(timeout: 20))
        XCTAssertEqual(element(app, "frame-number").label, trimmed)
        app.navigationBars.buttons.firstMatch.tap()

        // Macs: nothing paired, and a bad code is refused.
        app.tabBars.buttons["Macs"].tap()
        XCTAssertTrue(element(app, "no-macs").waitForExistence(timeout: 10))
        let code = element(app, "pairing-text")
        code.tap()
        code.typeText("not a pairing code")
        element(app, "pairing-use").tap()
        XCTAssertTrue(element(app, "link-failure").waitForExistence(timeout: 5))
        XCTAssertTrue(element(app, "no-macs").exists)

        // Settings: storage, the camera pose switch, delete all.
        app.tabBars.buttons["Settings"].tap()
        let force = app.switches["force-vision"]
        XCTAssertTrue(force.waitForExistence(timeout: 10))
        force.switches.firstMatch.exists ? force.switches.firstMatch.tap() : force.tap()
        XCTAssertTrue(text(reveal(app, "take-count")).contains("1"))
        app.tabBars.buttons["Capture"].tap()
        wait(15, "Settings should change the source.") { self.text(self.element(app, "source-name")).contains("Camera pose (Vision) · Replay") }
        wait(15, "The camera pose replay should show a whole body.") { self.text(self.element(app, "body-note")).contains("Whole body in view") }
        app.tabBars.buttons["Settings"].tap()
        reveal(app, "delete-all").tap()
        let confirm = element(app, "delete-all-confirm")
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        wait(10, "Every take should be deleted.") { self.text(self.element(app, "take-count")).contains("0") }
        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(app.staticTexts["No takes yet"].waitForExistence(timeout: 10))
    }

    @MainActor private func startRecording(session: String? = nil, extra: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        let storage = session.map { ["-replay-session", $0] } ?? ["-reset"]
        app.launchArguments = ["-replay", "-countdown", "0"] + storage + extra
        app.launch()
        let firstRun = element(app, "first-run-continue")
        XCTAssertTrue(firstRun.waitForExistence(timeout: 20))
        firstRun.tap()
        wait(15, "A tracked body should be ready to record.") {
            self.text(self.element(app, "body-note")).contains("Whole body in view")
        }
        element(app, "record").tap()
        wait(10, "The take should contain at least one second of motion.") {
            let length = self.text(self.element(app, "take-length"))
            return length.contains(":") && !length.contains("0:00")
        }
        return app
    }

    #if targetEnvironment(simulator)
    @MainActor func testFailedWriteSurvivesTerminationAndSavesExactlyOnce() {
        let session = UUID().uuidString
        let app = startRecording(session: session, extra: ["-simulate-write-failure"])
        element(app, "record").tap()
        let notice = element(app, "recovery-status")
        XCTAssertTrue(notice.waitForExistence(timeout: 15))
        XCTAssertTrue(notice.label.contains("protected copy"))
        let first = XCTAttachment(screenshot: app.screenshot())
        first.name = "Failed library write"
        first.lifetime = .keepAlways
        add(first)
        app.terminate()

        app.launchArguments = ["-replay", "-countdown", "0", "-replay-session", session]
        app.launch()
        let retry = element(app, "retry-save")
        XCTAssertTrue(retry.waitForExistence(timeout: 20))
        XCTAssertTrue(element(app, "recovery-poses").exists)
        XCTAssertFalse(element(app, "body-note").exists)
        XCTAssertFalse(element(app, "record").exists)
        let second = XCTAttachment(screenshot: app.screenshot())
        second.name = "Recovered after relaunch"
        second.lifetime = .keepAlways
        add(second)
        retry.tap()
        XCTAssertTrue(element(app, "stick-front").waitForExistence(timeout: 15))
        app.terminate()

        app.launch()
        XCTAssertTrue(element(app, "record").waitForExistence(timeout: 15))
        XCTAssertFalse(element(app, "recovery-status").exists)
        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(element(app, "take-row").waitForExistence(timeout: 10))
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "take-row").count, 1)
    }
    #endif

    @MainActor func testLeavingCaptureKeepsTheTake() {
        let app = startRecording()
        // Switch tabs without pressing Stop. The Library should show the take
        // even if it was already visible when the write finished.
        app.tabBars.buttons["Library"].tap()
        let row = element(app, "take-row")
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        XCTAssertTrue(element(app, "stick-front").waitForExistence(timeout: 15))
        XCTAssertFalse(element(app, "review-failure").exists)
    }

    @MainActor func testBackgroundingKeepsTheTake() {
        let app = startRecording()
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.activate()
        XCTAssertTrue(element(app, "stick-front").waitForExistence(timeout: 15))
        XCTAssertFalse(element(app, "review-failure").exists)
        app.navigationBars.buttons.firstMatch.tap()
        wait(10, "Capture should be ready for another take.") {
            self.element(app, "record").label == "Record"
        }
    }

    @MainActor func testEmptyBodyTrackingSwitchesToCameraPose() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-replay-empty", "-reset", "-countdown", "0"]
        app.launch()
        XCTAssertTrue(element(app, "first-run-continue").waitForExistence(timeout: 20))
        element(app, "first-run-continue").tap()
        let message = element(app, "source-message")
        XCTAssertTrue(message.waitForExistence(timeout: 15))
        XCTAssertEqual(message.label, "Body tracking returns no joints on this iOS build; switching to camera pose")
        wait(10, "The source should be the camera pose path.") { self.text(self.element(app, "source-name")).contains("Camera pose (Vision) · Replay") }
        wait(15, "The camera pose replay should show a whole body.") { self.text(self.element(app, "body-note")).contains("Whole body in view") }
    }
}
