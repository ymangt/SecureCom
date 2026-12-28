import SwiftUI
import XCTest
@testable import SecureComDiagnostics

final class DeviceHubTests: XCTestCase {
  @MainActor
  func testWindowTargetingRequiresUniqueBootedSimulators() {
    let a = UUID().uuidString
    let b = UUID().uuidString
    let first = Device(id: a, name: "iPhone 17 Pro Max A", status: "Booted", os: "27.2")
    let second = Device(id: b, name: "iPhone 17 Pro Max B", status: "Booted", os: "27.2")
    let duplicate = Device(id: b, name: first.name, status: "Booted", os: "27.2")
    XCTAssertEqual(DeviceHub.names(for: [a,b], in: [second,first]), [first.name,second.name])
    let titles = DeviceHub.windowTitles(for: [a,b], in: [first,second])
    XCTAssertEqual(titles?.first, ["iPhone 17 Pro Max A", "iPhone 17 Pro Max A – iOS 27.2"])
    XCTAssertEqual(titles?.first?.contains("iPhone 17 Pro Max B – iOS 27.2"), false)
    XCTAssertEqual(titles?.first?.contains("iPhone 17 Pro Max A – iOS 27.0"), false)
    XCTAssertNil(DeviceHub.names(for: [a,b], in: [first,duplicate]))
    XCTAssertNil(DeviceHub.names(for: [a,a], in: [first,second]))
    XCTAssertNil(DeviceHub.names(for: [a,b], in: [first]))
    XCTAssertNil(DeviceHub.names(for: [b], in: [
      Device(id: b, name: "iPhone", status: "Paired", os: nil)]))
    XCTAssertNil(DeviceHub.names(for: [b], in: [
      Device(id: b, name: "iPhone", status: "Shutdown", os: "27.2")]))
  }

  // Run only on an explicitly selected, enrolled pair. A separate UI driver or
  // operator makes the call and signals completion after both endpoints hang up.
  @MainActor
  func testEnrolledPairThroughDiagnostics() async throws {
    let env = ProcessInfo.processInfo.environment
    guard let folder = env["SC_HUB_TEST"], folder.hasPrefix("/private/tmp/"),
      let a = env["SC_TEST_A"], let b = env["SC_TEST_B"], a != b
    else { throw XCTSkip("Requires an opt-in local call test") }
    let session = Session(presentSimulatorWindows: env["SC_HUB_WINDOWS"] != "0")
    func waitForAction() async throws {
      for _ in 0..<7200 where session.busy { try await Task.sleep(for: .milliseconds(100)) }
      XCTAssertFalse(session.busy)
      XCTAssertNil(session.error)
    }
    await session.refresh()
    try XCTSkipIf(session.library.ready || session.library.runs.contains { $0.stop == nil })
    await session.discover()
    let ids = session.devices.map(\.id)
    XCTAssertTrue(ids.contains(a) && ids.contains(b))
    session.first = a
    session.second = b
    if env["SC_RELEASE_BENCHMARK"] == "1" {
      let pair = try XCTUnwrap(session.chosenPair)
      guard pair.john == a, pair.mark == b, pair.id == "iphone17",
        ["standard", "instrumented"].contains(env["SC_HUB_VARIANT"] ?? "")
      else { throw CocoaError(.fileReadCorruptFile) }
    }
    if let pair = session.chosenPair {
      XCTAssertEqual(pair.john, a)
      XCTAssertEqual(pair.mark, b)
      session.selectPair(pair.id)
      session.note = pair.name + " • enrollment verification"
    } else {
      session.note = "In-place update • simulator call verification"
    }
    if let note = env["SC_HUB_NOTE"] { session.note = note }
    if let selected = env["SC_HUB_VARIANT"] {
      if selected == "developer" {
        session.debugMode = .build
      } else {
        session.productionBuild = try XCTUnwrap(ProductionBuild(rawValue: selected))
      }
    }
    XCTAssertEqual(session.variant?.rawValue, env["SC_HUB_VARIANT"] ?? "instrumented")
    let returning = env["SC_HUB_REOPEN"] ?? ""
    guard ["", "A", "B"].contains(returning) else { throw CocoaError(.fileReadCorruptFile) }
    let forceQuit = !returning.isEmpty
    let external = session.externalOnly
    session.minutes = 10
    let setup = NSHostingView(rootView: Setup().environment(session))
    setup.frame = CGRect(x: 0, y: 0, width: 950, height: 820)
    setup.layoutSubtreeIfNeeded()
    session.start()
    try await waitForAction()
    let run = try XCTUnwrap(session.selected)
    XCTAssertEqual(run.variant, session.variant)
    XCTAssertEqual(run.simulators, [a,b])
    XCTAssertEqual(run.launches.first?.source, "N")
    XCTAssertEqual(session.library.servicePort, 8787)
    XCTAssertEqual(session.library.serviceEnrollment, session.enrollment)
    XCTAssertEqual(run.enrollment, session.enrollment)
    let boot = try XCTUnwrap(session.library.serviceBoot)
    let detail = NSHostingView(rootView: RunView(run: run).environment(session))
    detail.frame = CGRect(x: 0, y: 0, width: 950, height: 820)
    detail.layoutSubtreeIfNeeded()
    for _ in 0..<50 where session.selected?.launches.filter({ $0.build != nil }).count != 3 {
      try await Task.sleep(for: .milliseconds(300))
      await session.refresh()
    }
    let marker = URL(fileURLWithPath: folder)
    if session.selected?.launches.filter({ $0.build != nil }).count == 3 {
      try Data(run.run.utf8).write(to: marker.appending(path: "started"))
      var reopened = false
      for _ in 0..<1080 {
        if forceQuit && !reopened && FileManager.default.fileExists(atPath: marker.appending(path: "reopen").path) {
          session.perform("launch", ["source":returning, "recoverInterrupted":true])
          try await waitForAction()
          for _ in 0..<50 where session.selected?.launches.last?.build == nil {
            try await Task.sleep(for: .milliseconds(300))
            await session.refresh()
          }
          XCTAssertNotNil(session.selected?.launches.last?.build)
          XCTAssertEqual(session.selected?.launches.last?.source, returning)
          try Data().write(to: marker.appending(path: "reopened"))
          reopened = true
        }
        if FileManager.default.fileExists(atPath: marker.appending(path: "ended").path) { break }
        try await Task.sleep(for: .milliseconds(500))
      }
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: marker.appending(path: "ended").path))
    session.perform("stop")
    try await waitForAction()
    for _ in 0..<40 where session.selected?.latest == nil {
      try await Task.sleep(for: .milliseconds(500))
      await session.refresh()
    }
    XCTAssertEqual(session.selected?.latest?.coverage, external ? "external" : (forceQuit ? "partial" : "complete"))
    XCTAssertEqual(session.selected?.launches.count, forceQuit ? 4 : 3)
    if forceQuit && !external {
      XCTAssertTrue(session.selected?.launches.contains { $0.interrupted == true && $0.receipt?.clean == false } == true)
    }
    XCTAssertEqual(session.selected?.latest?.calls, 1)
    XCTAssertEqual(session.selected?.launches.filter { $0.receipt?.clean == true }.count, external ? 1 : 3)
    XCTAssertTrue(session.library.ready)
    session.stopBackend(boot)
    try await waitForAction()
    XCTAssertFalse(session.library.ready)
    let rev = try XCTUnwrap(session.selected?.latest)
    let report = try await Evidence.read(run.url.appending(path: rev.out), digest: rev.digest)
    XCTAssertEqual(report.variant, session.variant)
    XCTAssertFalse(report.metrics.isEmpty)
    XCTAssertTrue(report.countMatches)
    XCTAssertFalse(report.live)
  }
}
