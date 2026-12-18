import XCTest

final class TwoSimulatorCallTests: XCTestCase {
    @MainActor
    func testJohnStartsAndEndsCall() throws {
        let original = XCUIDevice.shared.orientation
        defer { if original.isLandscape { XCUIDevice.shared.orientation = original } }
        let app = startApp(as: "John")
        let marker = try markReadyFile()
        let start = app.buttons["Start call with Mark"]
        XCTAssertTrue(start.waitForExistence(timeout: 12), "Start with no active call")
        start.tap()
        tap("Approve", in: app)

        expect("Granted", in: "room-access", app: app, timeout: 45)
        expectIncomingPackets(in: app, role: "John")
        // Mark may subscribe later. Keep both clients live until he sees progress too.
        let received = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: marker.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [received], timeout: 35), .completed,
                       "Mark did not confirm incoming packet progress")
        tap("Hang Up", in: app)
        assertRevoked(in: app)
    }

    @MainActor
    func testMarkSeesLockedRoomAndApproves() throws {
        let original = XCUIDevice.shared.orientation
        defer { if original.isLandscape { XCUIDevice.shared.orientation = original } }
        let app = startApp(as: "Mark")
        let marker = try markReadyFile()
        expect("Required ML-DSA-65 · Verified", in: "approval-John", app: app, timeout: 45)
        expect("Required ML-DSA-65 · Pending", in: "approval-Mark", app: app)
        expect("Optional ECDSA", in: "approval-Mark", app: app)
        expect("Microphone off", in: "call-audio-status", app: app)
        expect("Locked", in: "room-access", app: app)

        tap("Approve", in: app)
        expect("Granted", in: "room-access", app: app)
        expectIncomingPackets(in: app, role: "Mark")
        try Data().write(to: marker, options: .atomic)
        assertRevoked(in: app, timeout: 45)
    }

    // Run independently on an enrolled, idle simulator.
    @MainActor
    func testLargeTextCallControlsAndTrace() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original.isLandscape ? original : .portrait }
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            device.orientation = orientation
            app.launch()
            let heading = app.descendants(matching: .any)["call-heading"].firstMatch
            XCTAssertTrue(heading.waitForExistence(timeout: 15))
            let start = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Start call with'")).firstMatch
            let trace = app.buttons["full-trace"]
            for control in [start, trace] {
                for _ in 0..<6 {
                    if control.exists && control.isHittable { break }
                    app.swipeUp(velocity: .slow)
                }
                XCTAssertTrue(control.isHittable)
                XCTAssertGreaterThanOrEqual(control.frame.height, 44)
            }
            trace.tap()
            tap("Done", in: app)
            app.terminate()
        }
    }

    // Use the simulator's actual text size. The audit changes layout and scroll
    // position when the launch argument overrides the system preference.
    @MainActor
    func testCallScreenAccessibility() throws {
        let app = XCUIApplication()
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original.isLandscape ? original : .portrait }
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            device.orientation = orientation
            app.launch()
            let heading = app.descendants(matching: .any)["call-heading"].firstMatch
            XCTAssertTrue(heading.waitForExistence(timeout: 15))
            try app.performAccessibilityAudit(for: [.textClipped, .contrast, .hitRegion])
            app.terminate()
        }
    }

    private func markReadyFile() throws -> URL {
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["SECURECOM_SMOKE_DIR"],
                                 "Run both roles using scripts/simulator-smoke.sh")
        return URL(fileURLWithPath: path).appendingPathComponent("mark-receiving")
    }

    @MainActor
    private func expectIncomingPackets(in app: XCUIApplication, role: String) {
        expect("Live", in: "call-audio-status", app: app, timeout: 20)
        let counter = app.descendants(matching: .any)["incoming-packets"].firstMatch
        let needsScroll = !counter.exists
        if needsScroll { app.swipeUp(velocity: .slow) }
        defer { if needsScroll { app.swipeDown(velocity: .fast) } }
        XCTAssertTrue(counter.waitForExistence(timeout: 5), "Missing \(role) packet counter")
        let baseline = packetCount(counter)
        XCTAssertGreaterThan(baseline, 0, "\(role) reported Live without incoming packets")
        let increased = XCTNSPredicateExpectation(predicate: NSPredicate { element, _ in
            guard let element = element as? XCUIElement, element.exists else { return false }
            return self.packetCount(element) > baseline
        }, object: counter)
        XCTAssertEqual(XCTWaiter.wait(for: [increased], timeout: 12), .completed,
                       "\(role) incoming packets did not advance beyond \(baseline)")
    }

    private func packetCount(_ element: XCUIElement) -> Int {
        Int(element.value as? String ?? "") ?? 0
    }

    @MainActor
    private func startApp(as name: String) -> XCUIApplication {
        continueAfterFailure = false
        // Keep the paired packet checks in a consistent viewport after rotation tests.
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launch()
        expect(name, in: "enrolled-installation", app: app, timeout: 15)
        return app
    }

    @MainActor
    private func assertRevoked(in app: XCUIApplication, timeout: TimeInterval = 12) {
        let revoked = app.descendants(matching: .any)["call-approvals-revoked"].firstMatch
        XCTAssertTrue(revoked.waitForExistence(timeout: timeout))
        expect("Locked", in: "room-access", app: app)
        expect("Ended", in: "call-audio-status", app: app)
    }

    @MainActor
    private func tap(_ title: String, in app: XCUIApplication) {
        let button = app.buttons[title]
        XCTAssertTrue(button.waitForExistence(timeout: 12), "Expected the \(title) button")
        button.tap()
    }

    @MainActor
    private func expect(_ text: String, in identifier: String, app: XCUIApplication, timeout: TimeInterval = 12) {
        let element = app.descendants(matching: .any)[identifier].firstMatch
        let predicate = NSPredicate(format: "exists == true AND (label CONTAINS %@ OR value CONTAINS %@)", text, text)
        let observation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [observation], timeout: timeout), .completed,
                       "Expected \(identifier) to show \(text)")
    }
}
