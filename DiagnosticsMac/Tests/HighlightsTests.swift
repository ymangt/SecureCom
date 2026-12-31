import XCTest
@testable import SecureComDiagnostics

@MainActor
final class HighlightsTests: XCTestCase {
  private func row(_ kind: String, ms: Double, epoch: String = "one", call: String = "first",
                   granted: Bool? = nil, ended: Bool = false, source: String = "N",
                   op: String = "", reason: String? = nil) -> EventRow {
    EventRow(id: "\(epoch)/\(kind)/\(ms)", source: source, kind: kind, json: "", call: call, op: op,
      match: "", local: "", aligned: "", uncertain: false, ms: ms, epoch: epoch, wall: 1000 + ms,
      moment: Moment.describe(kind, reason, granted, nil), granted: granted, ended: ended, route: nil)
  }

  func testUnansweredInvitationIsDistinctFromAnExpiredApproval() {
    let invitation = Moment.describe("revoked", "invitationExpired", nil, nil)
    XCTAssertEqual(invitation?.text, "Unanswered invitation expired")
    XCTAssertEqual(invitation?.important, true)
    XCTAssertEqual(Moment.describe("revoked", "approvalExpired", nil, nil)?.text, "Approval expired")
  }

  func testTimingAndRestoredCall() {
    let result = Highlights(rows: [
      row("snapshot", ms: 1, call: "previous", ended: true), row("created", ms: 50),
      row("approved", ms: 100, granted: false), row("approved", ms: 200, granted: true),
      row("revoked", ms: 840), row("created", ms: 900, call: "second")
    ])
    XCTAssertEqual(result.calls.count, 2)
    XCTAssertEqual(result.calls[0].wait, 150)
    XCTAssertEqual(result.calls[0].access, 640)
    XCTAssertNil(result.calls[1].access)
    XCTAssertEqual(result.missing, ["iPhone A", "iPhone B"])
  }

  func testNoInventedIntervals() {
    let start = row("created", ms: 10)
    let grant = row("approved", ms: 20, granted: true)
    for rows in [[start, grant, grant], [grant, start], [start, grant, row("revoked", ms: 30, epoch: "new")]] {
      let caseResult = Highlights(rows: rows).calls[0]
      XCTAssertNil(caseResult.access)
      if rows.last?.kind != "revoked" { XCTAssertNil(caseResult.wait) }
    }
    XCTAssertEqual(ReportTime.duration(nil), "Unknown")
    XCTAssertEqual(ReportTime.duration(34400), "34.4 s")
    XCTAssertEqual(ReportTime.duration(167500), "2 min 48 s")
    XCTAssertTrue(ReportTime.clock(1_797_652_398_901).hasSuffix(".901"))
  }

  func testRoutineReadsStayInFilesAndFailuresSurface() {
    XCTAssertNil(Moment.describe("storage", "required", nil, nil))
    XCTAssertNil(Moment.describe("storage", "success", nil, nil))
    XCTAssertTrue(Moment.describe("storage", "failure", nil, nil)?.warning == true)
    XCTAssertTrue(Moment.describe("failed", "unknown", nil, nil)?.warning == true)
    XCTAssertNil(Moment.describe("send", nil, nil, nil))
  }

  func testDisconnectContextRequiresMatchingCallAndOperation() {
    let disconnect = row("disconnected", ms: 20, source: "B", op: "B/one/1")
    let failure = row("failed", ms: 21, source: "B", op: "B/one/1")
    let stop = row("stopped", ms: 38, source: "B", op: "B/one/1", reason: "confirmed")
    let matched = Highlights(rows: [disconnect, failure, stop])
    XCTAssertEqual(matched.warnings, 1)
    XCTAssertTrue(matched.moments[1].moment?.text.contains("confirmed afterward") == true)
    XCTAssertFalse(failure.moment?.text.contains("confirmed") == true)
    for other in [
      row("stopped", ms: 40, call: "other", source: "B", op: "B/one/1", reason: "confirmed"),
      row("stopped", ms: 40, source: "B", op: "B/one/2", reason: "confirmed"),
      row("stopped", ms: 40, source: "B", op: "B/one/1", reason: "unconfirmed")
    ] {
      let result = Highlights(rows: [disconnect, failure, other])
      XCTAssertFalse(result.moments[1].moment?.text.contains("confirmed afterward") == true)
    }
  }

  func testBundledExample() async throws {
    let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let evidence = try await Evidence.read(project.appending(path: "docs/diagnostic-report-example"))
    XCTAssertTrue(evidence.countMatches)
    XCTAssertEqual(evidence.highlights.calls.count, 1)
    XCTAssertNil(evidence.highlights.calls.first?.access)
    XCTAssertFalse(evidence.highlights.moments.isEmpty)
    XCTAssertEqual(evidence.sections.count, 10)
    XCTAssertGreaterThan(evidence.rows.count, evidence.highlights.moments.count)
  }

  func testSelectedLocalReportsReadOnly() async throws {
    guard let path = ProcessInfo.processInfo.environment["SC_VALIDATE_REPORTS"] else {
      throw XCTSkip("Set SC_VALIDATE_REPORTS to opt in to reading local reports.")
    }
    struct Record: Decodable {
      let number: Int
      let revisions: [Revision]
    }
    let root = URL(fileURLWithPath: path)
    let directories = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    var checked = 0
    for folder in directories where folder.lastPathComponent.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil {
      let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: folder.appending(path: "run.json")))
      for rev in record.revisions where rev.deleted != true {
        let evidence = try await Evidence.read(folder.appending(path: rev.out), digest: rev.digest)
        XCTAssertEqual(evidence.coverage, rev.coverage)
        XCTAssertEqual(evidence.highlights.calls.count, rev.calls)
        XCTAssertEqual(Set(evidence.rows.map(\.id)).count, evidence.rows.count)
        XCTAssertTrue(evidence.highlights.moments.allSatisfy { $0.wall != nil })
        let single = evidence.highlights.calls.first
        print("Test \(record.number) · \(evidence.rows.count) rows · \(evidence.highlights.moments.count) shown · \(ReportTime.duration(single?.wait)) until access · \(ReportTime.duration(single?.access)) access")
        checked += 1
      }
    }
    XCTAssertGreaterThan(checked, 0)
  }
}
