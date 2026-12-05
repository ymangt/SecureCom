import XCTest

final class TwoSimulatorCallTests: XCTestCase {
    @MainActor
    func testJohnStartsAndEndsCall() {
        let app = startApp(as: "John")
        let start = app.buttons["Start call with Mark"]
        XCTAssertTrue(start.waitForExistence(timeout: 12), "Start with no active call")
        start.tap()
        tap("Approve", in: app)

        expect("Granted", in: "room-access", app: app, timeout: 45)
        expect("Live", in: "call-audio-status", app: app, timeout: 20)
        tap("Hang Up", in: app)
        assertRevoked(in: app)
    }

    @MainActor
    func testMarkSeesLockedRoomAndApproves() {
        let app = startApp(as: "Mark")
        expect("ML-DSA-65 · Verified", in: "approval-John", app: app, timeout: 45)
        expect("ML-DSA-65 · Pending", in: "approval-Mark", app: app)
        expect("Locked", in: "room-access", app: app)

        tap("Approve", in: app)
        expect("Granted", in: "room-access", app: app)
        assertRevoked(in: app, timeout: 30)
    }

    @MainActor
    private func startApp(as name: String) -> XCUIApplication {
        continueAfterFailure = false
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
