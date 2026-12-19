import SwiftUI
import XCTest

@testable import SecureComDiagnostics

final class LibraryTests: XCTestCase {
  @MainActor
  func testDefaultSimulatorUsesTerminalBackend() {
    let session = Session()
    XCTAssertEqual(session.approval, "http://127.0.0.1:8787")
    XCTAssertEqual(session.backendPort, 8787)
    XCTAssertEqual(session.simulatorPorts.media, 7880)
    XCTAssertEqual(session.simulatorPorts.udp, 7882)
  }

  @MainActor
  func testPairPickerMatchesBackendAndBothSlots() {
    let s = Session()
    let first = SimulatorPair(id: "iphone17", name: "17", john: "J17", mark: "M17")
    let second = SimulatorPair(id: "default", name: "18", john: "J18", mark: "M18")
    s.library.pairs = [first, second]
    s.devices = ["J17","M17","J18","M18","Other"].map {
      Device(id: $0, name: $0, status: "Shutdown", os: "27.2")
    }
    s.chooseInitialPair()
    XCTAssertEqual([s.first, s.second], ["J17","M17"])
    s.library.serviceMode = "simulator"
    s.library.servicePort = 8787
    s.library.serviceEnrollment = "default"
    XCTAssertFalse(s.backendMatches)
    s.selectPair("default")
    XCTAssertEqual([s.first, s.second], ["J18","M18"])
    XCTAssertTrue(s.backendMatches)
    s.selectDevice("M17", firstSlot: true)
    XCTAssertEqual([s.first, s.second], ["M17","J17"])
    XCTAssertEqual(s.enrollment, "iphone17")
    XCTAssertFalse(s.backendMatches)
    s.selectDevice("Other", firstSlot: false)
    XCTAssertEqual([s.first, s.second], ["","Other"])
    XCTAssertEqual(s.enrollment, "default")
    s.profile = "phone"
    XCTAssertTrue(s.pairs.isEmpty)
  }

  @MainActor
  func testHistoricAndCurrentReports() async throws {
    let env = ProcessInfo.processInfo.environment
    guard let lab = env["SC_LIBRARY"], lab.hasPrefix("/private/tmp/"),
      let old = env["SC_OLD_REVIEW"]
    else {
      throw XCTSkip("Enable with an isolated simulator library and old revision")
    }
    let session = Session()
    await session.refresh()
    XCTAssertNil(session.error)
    let historic = try await Evidence.read(URL(fileURLWithPath: old))
    XCTAssertEqual(historic.rows.count, 945)
    XCTAssertEqual(historic.sections.count, 1)
    let latest = try XCTUnwrap(session.library.runs.first { $0.latest?.calls == 1 })
    let revision = try XCTUnwrap(latest.latest)
    let report = try await Evidence.read(
      latest.url.appending(path: revision.out), digest: revision.digest)
    XCTAssertEqual(report.sections.count, 10)
    XCTAssertTrue(report.rows.contains { $0.kind == "approved" })
    XCTAssertEqual(Set(report.rows.map(\.id)).count, report.rows.count)
    XCTAssertEqual(Set(report.rows.map(\.source)), Set(["A", "B", "N"]))
    session.selection = latest.run
    XCTAssertEqual(session.selected?.number, latest.number)
    let view = NSHostingView(rootView: RunView(run: latest).environment(session))
    view.frame = CGRect(x: 0, y: 0, width: 960, height: 750)
    view.layoutSubtreeIfNeeded()
    XCTAssertGreaterThan(view.fittingSize.height, 0)
  }
  @MainActor
  func testBackendButtonsAndTestLifetime() async throws {
    let env = ProcessInfo.processInfo.environment
    guard env["SC_BACKEND_TEST"] == "1", let root = env["SC_LIBRARY"],
      root.hasPrefix("/private/tmp/")
    else {
      throw XCTSkip("Requires a disposable library and free simulator ports")
    }
    let session = Session(simulatorPorts: (18787, 17880, 17882))
    func waitForAction() async throws {
      for _ in 0..<200 where session.busy { try await Task.sleep(for: .milliseconds(100)) }
      XCTAssertFalse(session.busy)
      XCTAssertNil(session.error)
    }
    await session.refresh()
    let view = NSHostingView(rootView: Setup().environment(session))
    view.frame = CGRect(x: 0, y: 0, width: 780, height: 720)
    view.layoutSubtreeIfNeeded()
    let previousCount = session.library.runs.count
    XCTAssertFalse(session.library.ready)
    session.startBackend()
    try await waitForAction()
    let boot = try XCTUnwrap(session.library.serviceBoot)
    XCTAssertTrue(session.backendMatches)
    XCTAssertTrue(session.library.ready)
    XCTAssertEqual(session.library.runs.count, previousCount)
    session.start()
    try await waitForAction()
    XCTAssertEqual(session.library.serviceBoot, boot)
    XCTAssertEqual(session.library.serviceRecording, true)
    XCTAssertEqual(session.selected?.launches.count, 1)
    session.perform("stop")
    try await waitForAction()
    XCTAssertEqual(session.library.serviceRecording, false)
    XCTAssertTrue(session.library.ready)
    XCTAssertEqual(session.selected?.launches.first?.receipt?.clean, true)
    session.stopBackend(boot)
    try await waitForAction()
    XCTAssertFalse(session.library.ready)
    XCTAssertNil(session.library.serviceBoot)
    XCTAssertGreaterThan(view.fittingSize.height, 0)
  }

  @MainActor
  func testUIStartAndStopThroughHelper() async throws {
    let env = ProcessInfo.processInfo.environment
    guard let lab = env["SC_LIBRARY"], lab.hasPrefix("/private/tmp/"), let a = env["SC_TEST_A"],
      let b = env["SC_TEST_B"]
    else {
      throw XCTSkip("Set isolated simulator fixture values")
    }
    let session = Session(simulatorPorts: (18787, 17880, 17882))
    await session.refresh()
    session.first = a
    session.second = b
    session.minutes = 2
    session.together = true
    session.start()
    for _ in 0..<80 where session.busy { try await Task.sleep(for: .milliseconds(300)) }
    XCTAssertNil(session.error)
    for _ in 0..<15 where session.selected?.launches.filter({ $0.build != nil }).count != 3 {
      try await Task.sleep(for: .milliseconds(400))
      await session.refresh()
    }
    let run = try XCTUnwrap(session.selected)
    XCTAssertEqual(run.launches.filter { $0.build != nil }.count, 3)
    session.perform("stop")
    for _ in 0..<40 where session.selected?.latest == nil {
      try await Task.sleep(for: .milliseconds(500))
      await session.refresh()
    }
    XCTAssertEqual(session.selected?.latest?.coverage, "complete")
    XCTAssertEqual(session.selected?.launches.filter { $0.receipt?.clean == true }.count, 3)
    XCTAssertTrue(session.library.ready)
    session.stopBackend(try XCTUnwrap(session.library.serviceBoot))
    for _ in 0..<100 where session.busy { try await Task.sleep(for: .milliseconds(100)) }
    XCTAssertNil(session.error)
    XCTAssertFalse(session.library.ready)
  }
}
