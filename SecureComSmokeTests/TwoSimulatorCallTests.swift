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
        // The saved copies section starts below the SE viewport. SwiftUI
        // creates the current run's row only when the list scrolls to it.
        func selectSavedCopy() {
            let target = app.buttons[copy]
            for _ in 0..<4 {
                if target.exists && target.isHittable { break }
                let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.75))
                let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.40))
                from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .default, thenHoldForDuration: 0.12)
            }
            XCTAssertTrue(target.waitForExistence(timeout: 5))
            XCTAssertTrue(target.isHittable)
            target.tap()
        }
        selectSavedCopy()
        tap("Cancel", in: app)
        selectSavedCopy()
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

    // Device Hub launches the app. Both Release layouts omit the phone
    // logging controls. DeviceHubTests checks the expected receipts on Mac.
    private var managedRelease: Bool { ProcessInfo.processInfo.environment["SC_MANAGED"] == "release" }

    @MainActor
    func testCompareDisposableInstallations() throws {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["SC_FIXTURE"], let role = env["SC_ROLE"] else { throw XCTSkip("Disposable pair only") }
        continueAfterFailure = false
        let expected = try Data(contentsOf: URL(fileURLWithPath: folder).appending(path: "comparison"))
        XCTAssertEqual(expected.count, 32)
        let app = XCUIApplication()
        app.launch()
        expect(role, in: "enrolled-installation", app: app)
        tap("verify-peer", in: app)
        XCTAssertTrue(app.buttons["pair-group-1"].waitForExistence(timeout: 8))
        let confirm = app.buttons["pair-confirm"]
        XCTAssertFalse(confirm.isEnabled)
        for i in 1...16 {
            let button = app.buttons["pair-group-\(i)"]
            reveal(button, app)
            let word = expected[(i - 1) * 2 ..< i * 2].map { String(format: "%02X", $0) }.joined()
            let spoken = word.map(String.init).joined(separator: " ")
            XCTAssertTrue(button.label == "Group \(i) of 16, \(spoken)", "Local comparison mismatch")
            button.tap()
            XCTAssertTrue(button.isSelected)
        }
        reveal(confirm, app)
        XCTAssertTrue(confirm.isEnabled)
        confirm.tap()
        XCTAssertTrue(app.staticTexts["pair-verified"].waitForExistence(timeout: 8))
        tap("pair-close", in: app)
        XCTAssertTrue(app.buttons["start-call"].waitForExistence(timeout: 8))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["start-call"].waitForExistence(timeout: 12))
        XCTAssertFalse(app.buttons["verify-peer"].exists)
    }

    @MainActor
    private func viewport(in app: XCUIApplication) -> CGRect {
        // Standard can expose the call screen's scroll view behind the sheet.
        // Only the comparison scroll view defines the buttons' visible area.
        let comparison = app.scrollViews.containing(.button, identifier: "pair-confirm")
        XCTAssertEqual(comparison.count, 1)
        let scroll = comparison.firstMatch.frame.intersection(app.frame)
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

    @MainActor
    func testJohnStartsAndEndsCall() throws { try attempt(as: "John") }

    @MainActor
    func testMarkSeesLockedRoomAndApproves() throws { try attempt(as: "Mark") }

    @MainActor
    private func attempt(as name: String) throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["SECURECOM_SMOKE_DIR"], env["SC_ROLE"] == name else {
            throw XCTSkip("Run both roles with the paired simulator check")
        }
        let other = name == "John" ? "Mark" : "John"
        let original = XCUIDevice.shared.orientation
        defer { if original.isLandscape { XCUIDevice.shared.orientation = original } }
        let app = startApp(as: name)
        let first = env["SC_INITIATOR"] ?? "John"
        let approvingFirst = env["SC_FIRST"] ?? first
        let scenario = env["SC_CALL_CASE"] ?? "end"
        let rounds = managed && env["SC_REPEAT"] == "1" ? 2 : 1
        for round in 0..<rounds {
            func marker(_ role: String, _ stage: String) -> URL {
                URL(fileURLWithPath: path).appending(path: "\(role)-\(round)-\(stage)")
            }
            func ready(_ stage: String) throws {
                try Data().write(to: marker(name, stage), options: .atomic)
            }
            func waitForPeer(_ stage: String) {
                let url = marker(other, stage)
                let check = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    FileManager.default.fileExists(atPath: url.path)
                }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [check], timeout: 24), .completed, "Peer did not reach \(stage)")
            }
            reveal(app.buttons["start-call"], in: app)
            XCTAssertTrue(app.buttons["start-call"].waitForExistence(timeout: 15))
            try ready("ready")
            if name == first {
                waitForPeer("ready")
                tap("start-call", in: app)
            }
            let approve = app.buttons["approve-call"]
            if scenario == "large-end" {
                // At AX5 the incoming heading can push the whole actions
                // row outside the SE's lazy form. Synchronize on leaving
                // the idle state, then scroll to the new controls.
                XCTAssertTrue(app.buttons["start-call"].waitForNonExistence(timeout: 12))
                reveal(approve, in: app)
            } else {
                XCTAssertTrue(approve.waitForExistence(timeout: 25))
            }
            assertOff(app)
            reveal(app.buttons["end-call"], in: app)
            XCTAssertTrue(app.buttons["end-call"].exists)
            if ["hold-challenge", "hold-submit"].contains(scenario) {
                // The service has the request but has withheld the response.
                if name == approvingFirst {
                    tap("approve-call", in: app)
                    waitForHold(marker(name, "held"))
                    XCTAssertTrue(app.buttons["end-call"].isEnabled)
                    tap("end-call", in: app)
                }
                assertRevoked(in: app, timeout: 20)
                try ready("off")
                continue
            }
            if name != approvingFirst {
                waitForPeer("approved")
                if scenario != "pending-end" { tap("approve-call", in: app) }
            } else {
                tap("approve-call", in: app)
                expect("Waiting for", in: "call-heading", app: app)
                try ready("approved")
            }
            if scenario == "pending-end" {
                if name != approvingFirst { tap("end-call", in: app) }
            } else {
                expect("Both approved", in: "room-access", app: app, timeout: 18)
                if scenario == "hold-relay" {
                    expect("Securing call", in: "call-heading", app: app)
                } else if scenario == "withhold" && name != first {
                    waitForPeer("checked")
                    expect("Securing call", in: "call-heading", app: app)
                } else {
                    expect("Peer acceptance verified", in: "call-heading", app: app, timeout: 16)
                }
                assertOff(app)
                reveal(app.buttons["end-call"], in: app, towardTop: true)
                XCTAssertTrue(app.buttons["end-call"].isEnabled)
                let screen = XCTAttachment(screenshot: app.screenshot())
                screen.name = "Call checkpoint"
                screen.lifetime = .keepAlways
                add(screen)
                try ready("checked")
                let endingRole = round == 0 ? first : (first == "John" ? "Mark" : "John")
                let shouldEnd = scenario != "expire" && name == endingRole
                // At AX5 one phone can still be scrolling to End while its
                // peer searches for a revocation that cannot exist yet.
                if shouldEnd || scenario == "large-end" { waitForPeer("checked") }
                if shouldEnd {
                    if scenario == "hold-relay" {
                        waitForHold(marker(name, "held"))
                        expect("Securing call", in: "call-heading", app: app)
                    }
                    tap("end-call", in: app)
                    if scenario == "offline-end" {
                        expect("Retry Ending Call", in: "end-call", app: app)
                        app.terminate()
                        app.launch()
                        expect("Retry Ending Call", in: "end-call", app: app)
                        XCTAssertFalse(app.buttons["approve-call"].exists)
                        XCTAssertFalse(app.buttons["start-call"].exists)
                        assertOff(app)
                        try ready("restored")
                    }
                }
            }
            let timeout: TimeInterval = scenario == "expire" ? 46 : scenario == "offline-end" ? 40 : 16
            assertRevoked(in: app, timeout: timeout, final: round == rounds - 1)
            try ready("off")
            if scenario == "collected" {
                let receipt = URL(fileURLWithPath: path).appending(path: "transferred")
                let verified = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    FileManager.default.fileExists(atPath: receipt.path)
                }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [verified], timeout: 24), .completed)
            }
        }
    }

    @MainActor
    private func waitForHold(_ flag: URL) {
        let pending = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: flag.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [pending], timeout: 6), .completed)
    }

    @MainActor
    private func assertOff(_ app: XCUIApplication) {
        expect("Microphone off", in: "call-audio-status", app: app)
        XCTAssertFalse(app.buttons["prepare-microphone"].exists)
        XCTAssertFalse(app.buttons["Join Audio"].exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Live'")).firstMatch.exists)
        XCTAssertFalse(XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch.exists)
    }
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

    @MainActor
    private func startApp(as name: String) -> XCUIApplication {
        continueAfterFailure = false
        // Keep the paired packet checks in a consistent viewport after rotation tests.
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        if managed {
            app.activate()
            expect(name,in:"enrolled-installation",app:app,timeout:15)
            if managedRelease {
                XCTAssertFalse(app.buttons["capture-mark"].exists)
                XCTAssertFalse(app.buttons["diagnostic-library"].exists)
            } else {
                tap("capture-mark", in: app)
            }
            return app
        }
        if let launch = ProcessInfo.processInfo.environment["SC_TICKET_LAUNCH"] {
            app.launchArguments += ["--sc-managed", launch]
        }
        if ProcessInfo.processInfo.environment["SC_CALL_CASE"] == "large-end" {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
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
        // Reacquire the lazy row if the layout changes as the call ends.
        expect("Approvals revoked", in: "call-approvals-revoked", app: app, timeout: timeout)
        expect("Locked", in: "room-access", app: app)
        assertOff(app)
        guard final else { return }
        if managed {
            if !managedRelease { tap("capture-mark", in: app) }
            let env = ProcessInfo.processInfo.environment
            let file = URL(fileURLWithPath:env["SECURECOM_SMOKE_DIR"]!).appending(path:env["SC_ROLE"]!+"-ended")
            XCTAssertNoThrow(try Data().write(to: file, options: .atomic))
            if managedRelease {
                XCTAssertFalse(app.staticTexts["capture-result"].exists)
            } else {
                expect("Verified", in: "capture-result", app: app, timeout: 45)
            }
        } else if ProcessInfo.processInfo.environment["SECURECOM_SMOKE_RUN"] != nil {
            tap("capture-mark", in: app)
            if ProcessInfo.processInfo.environment["SC_CALL_CASE"] == "large-end" {
                // The system toolbar exposes the glyph background as its
                // accessibility frame. Exercise both edges of its tap target.
                let stop = app.buttons["capture-stop-now"]
                XCTAssertTrue(stop.isHittable)
                XCTAssertNoThrow(try app.performAccessibilityAudit(for: [.hitRegion]))
                let offset: CGFloat = ProcessInfo.processInfo.environment["SC_ROLE"] == "John" ? -21 : 21
                stop.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                    .withOffset(CGVector(dx: 0, dy: offset)).tap()
            } else {
                tap("capture-stop-now", in: app)
            }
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
    private func reveal(_ element: XCUIElement, in app: XCUIApplication,
                        towardTop: Bool = false, button: Bool = true, deadline: TimeInterval = .infinity) {
        guard ProcessInfo.processInfo.environment["SC_CALL_CASE"] == "large-end" else { return }
        // The developer form creates distant rows lazily at AX5. Move by
        // less than a viewport to exercise the real scrolling path.
        var up = towardTop
        for step in 0..<12 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            if element.exists {
                if !button || element.isHittable { break }
                up = element.frame.midY < app.frame.midY
            } else if step == 5 { up.toggle() }
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: up ? 0.30 : 0.75))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: up ? 0.75 : 0.30))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .default, thenHoldForDuration: 0.12)
        }
        if button {
            XCTAssertTrue(element.isHittable)
            XCTAssertGreaterThanOrEqual(element.frame.height, 44, element.identifier)
        }
    }

    @MainActor
    private func tap(_ title: String, in app: XCUIApplication) {
        let button = app.buttons[title]
        reveal(button, in: app, towardTop: title == "capture-mark" || title == "end-call")
        XCTAssertTrue(button.waitForExistence(timeout: 12), "Expected the \(title) button")
        button.tap()
    }

    @MainActor
    private func expect(_ text: String, in identifier: String, app: XCUIApplication, timeout: TimeInterval = 12) {
        let element = app.descendants(matching: .any)[identifier].firstMatch
        let predicate = NSPredicate(format: "exists == true AND (label CONTAINS %@ OR value CONTAINS %@)", text, text)
        let large = ProcessInfo.processInfo.environment["SC_CALL_CASE"] == "large-end"
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        repeat {
            // The new heading can grow after approval and move a previously
            // loaded status row out of the lazy form. Find it again within
            // the same deadline while waiting for the actual value.
            if large {
                reveal(element, in: app, towardTop: identifier != "room-access", button: false, deadline: deadline)
            }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            let observation = XCTNSPredicateExpectation(predicate: predicate, object: element)
            let result = XCTWaiter.wait(for: [observation], timeout: large ? min(1.5, remaining) : remaining)
            if result == .completed { return }
            if result != .timedOut { break }
        } while large
        XCTFail("Expected \(identifier) to show \(text)")
    }
}
