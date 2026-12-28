import XCTest

final class TwoSimulatorCallTests: XCTestCase {
    private var requiresFreshSetup: Bool {
        ProcessInfo.processInfo.environment["SC_EXPECT_FRESH_SETUP"] == "1"
    }

    // Disposable fixtures only. The setup code stays in the private fixture and never enters launch arguments.
    @MainActor
    func testEnrollDisposable() throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["SC_FIXTURE"], let role = env["SC_ROLE"] else { throw XCTSkip("Disposable enrollment only") }
        try enroll(directory: dir, role: role, port: 18787)
    }

    @MainActor
    func testIncompatibleServiceKeepsAudioOff() throws {
        #if targetEnvironment(simulator)
        let env = ProcessInfo.processInfo.environment
        guard env["SC_EXPECT_UPGRADE"] == "1", let role = env["SC_ROLE"],
              ["John", "Mark"].contains(role) else { throw XCTSkip("Disposable version mismatch only") }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let warning = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label CONTAINS %@",
                        "connection-issue", "Update both apps and the approval server.")
        ).firstMatch
        XCTAssertTrue(warning.waitForExistence(timeout: 12))
        // Neither layout shows actions before the first valid state.
        let peer = role == "John" ? "Mark" : "John"
        XCTAssertFalse(app.buttons["start-call"].exists)
        XCTAssertFalse(app.buttons["Start call with \(peer)"].exists)
        for title in ["Approve", "Join Audio", "Retry Audio", "End call"] {
            XCTAssertFalse(app.buttons[title].exists)
        }
        #else
        throw XCTSkip("Simulator only")
        #endif
    }

    // Explicit opt-in only. Read the selected simulator profile's setup code
    // locally and enter it in the real secure field, outside a diagnostic run.
    @MainActor
    func testEnrollSimulatorProfile() throws {
        #if targetEnvironment(simulator)
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["SC_ENROLL_PROFILE"], let role = env["SC_ROLE"],
              ["John", "Mark"].contains(role), dir.contains("/Backend/private/profiles/"),
              env["SC_MANAGED"] == nil else { throw XCTSkip("Requires a simulator enrollment profile") }
        try enroll(directory: dir, role: role, port: 8787)
        #else
        throw XCTSkip("Simulator only")
        #endif
    }

    @MainActor
    private func enroll(directory dir: String, role: String, port: Int) throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let field = app.secureTextFields["setup-code"]
        guard field.waitForExistence(timeout:6) else {
            XCTAssertFalse(app.textFields["setup-code"].exists)
            guard !requiresFreshSetup else { return XCTFail("Fresh enrollment needs a secure setup field") }
            expect(role,in:"enrolled-installation",app:app)
            return
        }
        XCTAssertFalse(app.textFields["setup-code"].exists)
        if role == "Mark" { app.buttons["Mark"].tap() }
        let url = app.textFields["Approval server"]
        let origin = "http://127.0.0.1:\(port)"
        if url.value as? String != origin {
            setOrigin(origin, in: app, field: url)
        }
        XCTAssertEqual(url.value as? String, origin)
        let bytes = try Data(contentsOf:URL(fileURLWithPath:dir).appending(path:"approval-v2/setup-codes.json"))
        let codes = try JSONDecoder().decode([String:String].self,from:bytes)
        field.tap()
        field.typeText(try XCTUnwrap(codes[role]))
        tap("Complete Setup",in:app)
        expect(role,in:"enrolled-installation",app:app)
    }

    @MainActor
    private func setOrigin(_ origin: String, in app: XCUIApplication, field url: XCUIElement) {
        url.tap()
        url.press(forDuration:1)
        if app.menuItems["Select All"].waitForExistence(timeout:2) { app.menuItems["Select All"].tap() }
        else {
            url.tap()
            url.typeText(String(repeating:XCUIKeyboardKey.delete.rawValue,count:32))
        }
        url.typeText(origin)
    }

    @MainActor
    func testSetupControlsOnFreshSimulator() throws {
        #if DEBUG && targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let field = app.secureTextFields["setup-code"]
        guard field.waitForExistence(timeout: 5) else {
            XCTAssertFalse(app.textFields["setup-code"].exists)
            let enrolled = app.descendants(matching: .any)["enrolled-installation"].firstMatch
            if !requiresFreshSetup, enrolled.exists,
               ["John", "Mark"].contains(where: { enrolled.label.contains($0) }) {
                throw XCTSkip("Shared simulator already enrolled")
            }
            return XCTFail("Expected secure setup input on an unenrolled simulator")
        }
        if requiresFreshSetup { print("Running designated fresh setup checks") }
        XCTAssertFalse(app.textFields["setup-code"].exists)
        XCTAssertTrue(app.buttons["Mark"].exists)
        XCTAssertTrue(app.textFields["Approval server"].exists)
        XCTAssertFalse(app.buttons["Complete Setup"].isEnabled)
        // Use a synthetic value and leave setup without contacting the service.
        field.tap()
        let sample = "TestCode42"
        field.typeText(sample)
        XCTAssertTrue(app.buttons["Complete Setup"].isEnabled)
        let displayed = try XCTUnwrap(field.value as? String)
        XCTAssertFalse(displayed.contains(sample))
        XCTAssertFalse(app.textFields["setup-code"].exists)
        app.terminate()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        XCTAssertTrue(app.staticTexts["signing-requirements"].waitForExistence(timeout: 5))
        let complete = app.buttons["Complete Setup"]
        for control in [app.textFields["Approval server"], field, complete] {
            for _ in 0..<12 {
                if control.exists, app.frame.intersection(control.frame).height >= 44,
                   !control.isEnabled || control.isHittable { break }
                let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
                let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.36))
                from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.15)
            }
            XCTAssertTrue(control.exists)
            let visible = app.frame.intersection(control.frame)
            XCTAssertGreaterThanOrEqual(visible.height, 44)
            XCTAssertGreaterThanOrEqual(visible.width, 44)
            if control.isEnabled { XCTAssertTrue(control.isHittable) }
        }
        XCTAssertTrue(field.isEnabled)
        XCTAssertTrue(app.textFields["Approval server"].isEnabled)
        XCTAssertFalse(complete.isEnabled)
        XCTAssertFalse(app.textFields["setup-code"].exists)
        #else
        throw XCTSkip("Debug simulator setup only")
        #endif
    }

    @MainActor
    func testPhoneLogControls() throws {
        #if DEBUG && targetEnvironment(simulator)
        continueAfterFailure = false
        let run = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let app = XCUIApplication()
        app.launchArguments += ["--sc-run", run, "A"]
        app.launch()
        if app.secureTextFields["setup-code"].waitForExistence(timeout: 2) {
            XCTAssertFalse(app.buttons["capture-mark"].exists)
            XCTAssertFalse(app.buttons["capture-stop-now"].exists)
            tap("diagnostic-library", in: app)
            XCTAssertTrue(app.staticTexts["capture-setup-off"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["capture-join"].exists)
            XCTAssertFalse(app.buttons["delete-phone-\(run)"].exists)
            return
        }
        XCTAssertTrue(app.staticTexts["Logging app events · A"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["capture-stop-now"].isHittable)
        tap("capture-mark", in: app)
        XCTAssertTrue(app.staticTexts["Last marker A1"].waitForExistence(timeout: 3))
        tap("diagnostic-library", in: app)
        tap("capture-stop", in: app)
        tap("Cancel", in: app)
        tap("Done", in: app)
        XCTAssertTrue(app.buttons["capture-mark"].waitForExistence(timeout: 3))
        stopPhoneLog(in: app)
        expect("Saved on this phone", in: "capture-result", app: app)
        tap("diagnostic-library", in: app)
        let copy = "delete-phone-\(run)"
        tap(copy, in: app)
        tap("Cancel", in: app)
        tap(copy, in: app)
        tap("Delete from this phone", in: app)
        XCTAssertTrue(app.buttons[copy].waitForNonExistence(timeout: 5))
        tap("Done", in: app)
        XCTAssertFalse(app.buttons["capture-mark"].exists)
        #else
        throw XCTSkip("Debug simulator controls only")
        #endif
    }

    @MainActor
    func testManagedRecovery() throws {
        guard let action=ProcessInfo.processInfo.environment["SC_RECOVERY"] else { throw XCTSkip("Requires an isolated controller") }
        continueAfterFailure=false
        let app=XCUIApplication()
        app.activate()
        if action=="withhold" {
            stopPhoneLog(in: app)
            expect("Saved on this phone only",in:"capture-result",app:app)
            return
        }
        XCTAssertFalse(app.buttons["capture-mark"].exists)
        tap("diagnostic-library",in:app)
        if action=="attach" {
            tap("capture-join",in:app)
            tap("Done",in:app)
            XCTAssertTrue(app.buttons["capture-mark"].waitForExistence(timeout:6))
        } else {
            tap("Allow transfer of this file",in:app)
            let verified=app.staticTexts.matching(NSPredicate(format:"label BEGINSWITH 'Verified'")).firstMatch
            XCTAssertTrue(verified.waitForExistence(timeout:20))
            tap("Done",in:app)
            XCTAssertFalse(app.buttons["capture-mark"].exists)
        }
    }

    private var managed: Bool { ProcessInfo.processInfo.environment["SC_MANAGED"] != nil }

    @MainActor
    func testJohnStartsAndEndsCall() throws {
        let original = XCUIDevice.shared.orientation
        defer { if original.isLandscape { XCUIDevice.shared.orientation = original } }
        let app = startApp(as: "John")
        let rounds = managed && ProcessInfo.processInfo.environment["SC_REPEAT"] == "1" ? 2 : 1
        for round in 0..<rounds {
            let marker = try markReadyFile().appendingPathExtension(String(round))
            #if DEBUG
            let start = app.buttons["start-call"]
            #else
            let start = app.buttons["Start call with Mark"]
            #endif
            XCTAssertTrue(start.waitForExistence(timeout: 12), "Start with no active call")
            // Release replaces the idle identity label with the incoming countdown.
            // Wait for Mark's identity check, even when his runner launches later.
            let ready = marker.appendingPathExtension("ready")
            let peerReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                FileManager.default.fileExists(atPath: ready.path)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [peerReady], timeout: 35), .completed,
                           "Mark did not confirm his idle installation")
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
            if round == 0 { tap("Hang Up", in: app) }
            else { try Data().write(to:marker.appendingPathExtension("both"),options:.atomic) }
            assertRevoked(in: app, final:round==rounds-1)
        }
    }

    @MainActor
    func testMarkSeesLockedRoomAndApproves() throws {
        let original = XCUIDevice.shared.orientation
        defer { if original.isLandscape { XCUIDevice.shared.orientation = original } }
        let app = startApp(as: "Mark")
        let rounds = managed && ProcessInfo.processInfo.environment["SC_REPEAT"] == "1" ? 2 : 1
        for round in 0..<rounds {
            let marker = try markReadyFile().appendingPathExtension(String(round))
            #if DEBUG
            let start = app.buttons["start-call"]
            #else
            let start = app.buttons["Start call with John"]
            #endif
            XCTAssertTrue(start.waitForExistence(timeout: 12), "Mark must be idle before John calls")
            try Data().write(to: marker.appendingPathExtension("ready"), options: .atomic)
            expect("Required ML-DSA-65 · Verified", in: "approval-John", app: app, timeout: 45)
            expect("Required ML-DSA-65 · Pending", in: "approval-Mark", app: app)
            expect("Optional ECDSA", in: "approval-Mark", app: app)
            expect("Microphone off", in: "call-audio-status", app: app)
            expect("Locked", in: "room-access", app: app)

            tap("Approve", in: app)
            expect("Granted", in: "room-access", app: app)
            expectIncomingPackets(in: app, role: "Mark")
            try Data().write(to: marker, options: .atomic)
            if round == 1 {
                let ready = XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in
                    FileManager.default.fileExists(atPath:marker.appendingPathExtension("both").path)
                },object:nil)
                XCTAssertEqual(XCTWaiter.wait(for:[ready],timeout:35),.completed)
                tap("Hang Up",in:app)
            }
            assertRevoked(in: app, timeout: 45, final:round==rounds-1)
        }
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
            #if DEBUG
            let trace = app.buttons["full-trace"]
            let controls = [app.buttons["start-call"], trace]
            #else
            let controls = [app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Start call with'")).firstMatch]
            #endif
            for control in controls {
                // At accessibility sizes, use short swipes to keep each control in view.
                for _ in 0..<14 {
                    if control.exists && control.isHittable { break }
                    let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
                    let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.36))
                    from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.15)
                }
                XCTAssertTrue(control.isHittable)
                XCTAssertGreaterThanOrEqual(control.frame.height, 44)
            }
            #if DEBUG
            trace.tap()
            tap("Done", in: app)
            #endif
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
            XCTAssertLessThan(app.frame.width, app.frame.height, "SecureCom must stay in portrait when the phone rotates")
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
        #if !DEBUG
        XCTAssertFalse(app.buttons["capture-mark"].exists)
        XCTAssertFalse(app.buttons["diagnostic-library"].exists)
        XCTAssertFalse(app.buttons["full-trace"].exists)
        let summary = app.buttons["room-access"]
        expect("Collapsed", in: "room-access", app: app)
        for _ in 0..<2 {
            summary.tap()
            expect("Expanded", in: "room-access", app: app)
            XCTAssertTrue(app.staticTexts["ML-DSA-65 · Required"].exists)
            XCTAssertTrue(app.staticTexts["P-256 ECDSA · Optional"].exists)
            XCTAssertTrue(app.buttons["Hang Up"].isHittable)
            summary.tap()
            expect("Collapsed", in: "room-access", app: app)
        }
        expect("Live", in: "call-audio-status", app: app)
        #else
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
        #endif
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
        if managed {
            app.activate()
            expect(name,in:"enrolled-installation",app:app,timeout:15)
            tap("capture-mark",in:app)
            return app
        }
        if let run = ProcessInfo.processInfo.environment["SECURECOM_SMOKE_RUN"] {
            app.launchArguments += ["--sc-run", run, name == "John" ? "A" : "B"]
        }
        app.launch()
        expect(name, in: "enrolled-installation", app: app, timeout: 15)
        if ProcessInfo.processInfo.environment["SECURECOM_SMOKE_RUN"] != nil {
            tap("capture-mark", in: app)
        }
        return app
    }

    @MainActor
    private func assertRevoked(in app: XCUIApplication, timeout: TimeInterval = 12, final: Bool = true) {
        let revoked = app.descendants(matching: .any)["call-approvals-revoked"].firstMatch
        XCTAssertTrue(revoked.waitForExistence(timeout: timeout))
        expect("Locked", in: "room-access", app: app)
        expect("Ended", in: "call-audio-status", app: app)
        guard final else { return }
        if managed {
            tap("capture-mark",in:app)
            let env = ProcessInfo.processInfo.environment
            let file = URL(fileURLWithPath:env["SECURECOM_SMOKE_DIR"]!).appending(path:env["SC_ROLE"]!+"-ended")
            try? Data().write(to:file)
            expect("Verified",in:"capture-result",app:app,timeout:45)
        } else if ProcessInfo.processInfo.environment["SECURECOM_SMOKE_RUN"] != nil {
            tap("capture-mark", in: app)
            stopPhoneLog(in: app)
            expect("Saved", in: "capture-result", app: app)
        }
    }

    @MainActor
    private func stopPhoneLog(in app: XCUIApplication) {
        tap("diagnostic-library", in: app)
        tap("capture-stop", in: app)
        tap("Stop and keep on this phone", in: app)
        tap("Done", in: app)
        XCTAssertFalse(app.buttons["capture-mark"].exists)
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
