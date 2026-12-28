import XCTest
@testable import SecureComDiagnostics

final class ControlHistoryTests: XCTestCase {
  private func visit(_ fields: String) throws -> Visit {
    let json = #"{"launch":"a","source":"A","at":1,"# + fields + "}"
    return try JSONDecoder().decode(Visit.self, from: Data(json.utf8))
  }

  func testJoinGuidanceRequiresAnIssuedInvitation() throws {
    let rejected = try visit(#""collection":"recovery pending","attach":true,"error":"install-debug""#)
    XCTAssertEqual(rejected.state(false), "App logging did not start")
    XCTAssertEqual(rejected.state(true), rejected.state(false))
    XCTAssertTrue(rejected.needsDebugInstallation)
    XCTAssertFalse(rejected.awaitingJoin)
    let pending = try visit(#""collection":"waiting","attach":true"#)
    XCTAssertFalse(pending.awaitingJoin)
    let expired = try visit(#""collection":"waiting","attach":true,"expires":10"#)
    XCTAssertFalse(expired.awaitingJoin)
    let expiry = Date.now.addingTimeInterval(600).timeIntervalSince1970 * 1000
    let offered = try visit(#""collection":"waiting","attach":true,"expires":\#(expiry)"#)
    XCTAssertTrue(offered.awaitingJoin)
    XCTAssertFalse(offered.needsDebugInstallation)
    let failed = try visit(
      #""collection":"recovery pending","attach":true,"expires":\#(expiry),"error":"launch-unconfirmed""#)
    XCTAssertFalse(failed.awaitingJoin)
    let joined = try visit(#""collection":"waiting","attach":true,"expires":\#(expiry),"contact":3"#)
    XCTAssertFalse(joined.awaitingJoin)
  }

  func testLocalStopIsSeparateFromRecoveryAndVerification() throws {
    let held = try visit(#""collection":"withheld","withheld":true"#)
    let recovered = try visit(#""collection":"verified","withheld":true,"receipt":{"clean":true,"loss":false,"bytes":1,"count":1,"seq":1}"#)
    XCTAssertTrue(held.state(false).contains("not sent"))
    XCTAssertEqual(held.state(true), held.state(false))
    XCTAssertEqual(recovered.state(true), "Log verified on Mac")
    let row = HistoryEntry(event: "withheld", at: 2, launch: "a")
    XCTAssertEqual(row.explanation(in: [held]), row.explanation(in: [recovered]))
    XCTAssertEqual(row.participant(in: [held]), "iPhone A")
    XCTAssertEqual(row.participant(in: []), "Unknown source")
  }

  func testRetentionRemindersAndLateVeto() throws {
    let start = Date(ms: 1000)
    XCTAssertTrue(RetentionReminder.due(1000, now: start).hasPrefix("Review by"))
    XCTAssertEqual(RetentionReminder.due(1000, now: start.addingTimeInterval(7 * 86400)), "Review due")
    let late = try visit(#""collection":"withheld","withheld":true,"ack":2"#)
    XCTAssertEqual(late.state(true), "Transfer cancelled · No verified Mac copy")
  }

  @MainActor
  func testSignedSessionNeedsExplicitConsent() {
    let session = Session()
    session.profile = "phone"
    session.start()
    XCTAssertTrue(session.error?.contains("consent") == true)
    XCTAssertFalse(session.busy)
  }

  func testRequestIsNotAReceipt() throws {
    let pending = try visit(#""collection":"waiting""#)
    XCTAssertEqual(pending.state(true), "Stop requested · Logging status unknown")
    let receiving = try visit(#""collection":"transferring","ack":2"#)
    XCTAssertTrue(receiving.state(true).contains("Waiting"))
    let changed = try visit(#""collection":"altered","receipt":{"clean":true,"loss":false,"bytes":1,"count":1,"seq":1}"#)
    XCTAssertEqual(changed.state(true), "Mac copy missing or changed")
    let lost = try visit(#""collection":"verified","receipt":{"clean":true,"loss":true,"bytes":1,"count":1,"seq":1}"#)
    XCTAssertTrue(lost.state(true).contains("missing"))
  }

  func testDescriptionsDistinguishLocalPublicationAndLogging() {
    let saved = HistoryEntry(event: "published", at: 0, launch: nil)
    XCTAssertEqual(saved.participant(in: []), "Mac")
    XCTAssertEqual(saved.explanation(in: []), "Saved a report on this Mac.")
    let start = HistoryEntry(event: "recording", at: 0, launch: "a")
    XCTAssertTrue(start.explanation(in: []).contains("app event logging"))
    let unknown = HistoryEntry(event: "future-event", at: 0, launch: "a")
    XCTAssertTrue(unknown.explanation(in: []).contains("future event"))
  }
}
