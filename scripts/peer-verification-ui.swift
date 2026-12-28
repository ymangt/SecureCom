import XCTest

final class PeerVerificationUITests: XCTestCase {
    // Independent public vector for the disposable fixture's two device keys.
    private let groups = "AD67 14C1 1AAE 5614 FC23 D8C6 3B6D 5AF2 665C 599E 66DE 28C9 73D4 065B 1B40 ABA9"
        .split(separator: " ")

    @MainActor
    func testExplicitComparisonAndCorrection() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let first = app.buttons["pair-group-1"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertEqual(groups.count, 16)
        let confirm = app.buttons["pair-confirm"]
        XCTAssertFalse(confirm.isEnabled)
        let start = ContinuousClock.now
        for i in 1...16 {
            let group = app.buttons["pair-group-\(i)"]
            reveal(group, app)
            let spoken = groups[i - 1].map(String.init).joined(separator: " ")
            XCTAssertEqual(group.label, "Group \(i) of 16, \(spoken)")
            XCTAssertFalse(group.isSelected)
            group.tap()
            XCTAssertTrue(group.isSelected)
            if i == 8 { group.tap(); XCTAssertFalse(group.isSelected); group.tap() }
        }
        reveal(confirm, app)
        XCTAssertTrue(confirm.isEnabled)
        confirm.tap()
        XCTAssertTrue(app.staticTexts["pair-verified"].waitForExistence(timeout: 5))
        print("Synthetic comparison completed, one corrected selection, elapsed \(start.duration(to: .now))")
    }

    @MainActor
    func testLeavingTheAppDiscardsTheComparison() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let first = app.buttons["pair-group-1"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        try audit(app)
        reveal(first, app)
        first.tap()
        XCTAssertTrue(first.isSelected)
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5) || app.state == .runningBackgroundSuspended)
        app.activate()
        let restart = app.buttons["pair-retry"]
        XCTAssertTrue(restart.waitForExistence(timeout: 5))
        XCTAssertFalse(first.exists)
        XCTAssertFalse(app.buttons["pair-confirm"].exists)
        restart.tap()
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertFalse(first.isSelected)
        XCTAssertFalse(app.buttons["pair-confirm"].isEnabled)
    }

    @MainActor
    func testLargeTypeAndMismatch() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let first = app.buttons["pair-group-1"]
        XCTAssertTrue(first.waitForExistence(timeout: 6))
        try audit(app)
        reveal(first, app)
        XCTAssertGreaterThan(first.frame.height, 52, "The large-text row must grow past its minimum height")
        first.tap()
        XCTAssertTrue(first.isSelected)
        // A free swipe can leave half a number under the navigation bar.
        // Audit the final four together, with every digit in the visible area.
        let finalRows = (13...16).map { app.buttons["pair-group-\($0)"] }
        reveal(finalRows[0], app, atTop: true)
        let visible = viewport(in: app)
        for (i, group) in zip(13...16, finalRows) {
            checkVisible(group, in: visible)
            let spoken = groups[i - 1].map(String.init).joined(separator: " ")
            XCTAssertEqual(group.label, "Group \(i) of 16, \(spoken)")
        }
        try audit(app, keepingVisible: finalRows)
        XCTAssertTrue(first.isSelected)
        let mismatch = app.buttons["pair-different"]
        reveal(mismatch, app)
        XCTAssertFalse(app.buttons["pair-confirm"].isEnabled)
        mismatch.tap()
        XCTAssertTrue(app.staticTexts["pair-warning"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["pair-group-1"].exists)
        let cancel = app.buttons["pair-close"]
        // Cancel is outside the scroll view and must remain available
        // without scrolling back through the comparison.
        checkVisible(cancel, in: app.frame)
        cancel.tap()
        XCTAssertTrue(app.staticTexts["Closed"].waitForExistence(timeout: 4))
    }

    @MainActor
    private func audit(_ app: XCUIApplication, keepingVisible rows: [XCUIElement] = []) throws {
        // The clipping audit changes Dynamic Type and can reset the scroll
        // position. Finish the visual checks on the requested rows first.
        try app.performAccessibilityAudit(for: [.contrast, .hitRegion])
        if !rows.isEmpty {
            let visible = viewport(in: app)
            for row in rows { checkVisible(row, in: visible) }
        }
        try app.performAccessibilityAudit(for: .textClipped)
    }

    @MainActor
    private func viewport(in app: XCUIApplication) -> CGRect {
        let scroll = app.scrollViews.firstMatch.frame.intersection(app.frame)
        let top = max(scroll.minY, app.navigationBars.firstMatch.frame.maxY)
        return CGRect(x: scroll.minX, y: top, width: scroll.width, height: scroll.maxY - top)
    }

    @MainActor
    private func reveal(_ control: XCUIElement, _ app: XCUIApplication, atTop: Bool = false) {
        let viewport = viewport(in: app)
        let center = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: viewport.midX, dy: viewport.midY))
        for _ in 0..<18 {
            let frame = control.frame
            let inset = frame.minY - viewport.minY
            if viewport.contains(frame), control.isHittable, !atTop || inset <= 8 { break }
            let delta = atTop ? inset - 4 : frame.midY - viewport.midY
            // Allow for the initial drag threshold, then hold to avoid coasting.
            let distance = min(abs(delta) + 10, viewport.height * 0.6)
            let half = CGVector(dx: 0, dy: delta.sign == .minus ? -distance / 2 : distance / 2)
            let from = center.withOffset(half)
            let to = center.withOffset(CGVector(dx: 0, dy: -half.dy))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.15)
        }
        checkVisible(control, in: viewport)
        if atTop { XCTAssertLessThanOrEqual(control.frame.minY - viewport.minY, 8) }
    }

    @MainActor
    private func checkVisible(_ control: XCUIElement, in viewport: CGRect) {
        XCTAssertTrue(control.isHittable)
        XCTAssertTrue(viewport.contains(control.frame))
        XCTAssertGreaterThanOrEqual(control.frame.width, 44)
        XCTAssertGreaterThanOrEqual(control.frame.height, 44)
    }
}
