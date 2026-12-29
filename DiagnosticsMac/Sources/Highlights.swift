import Foundation

enum ReportTime {
  static func duration(_ ms: Double?) -> String {
    guard let ms, ms.isFinite, ms >= 0, ms < 1e13 else { return "Unknown" }
    if ms < 1 && ms > 0 { return "<1 ms" }
    if ms < 1000 { return "\(Int(ms.rounded())) ms" }
    if ms < 59_950 { return String(format: "%.1f s", ms / 1000) }
    let seconds = Int((ms / 1000).rounded())
    return "\(seconds / 60) min \(seconds % 60) s"
  }

  static func clock(_ wall: Double?) -> String {
    guard let wall, wall.isFinite, abs(wall) < 1e14 else { return "Unknown" }
    return Date(ms: wall).formatted(.verbatim(
      "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits).\(secondFraction: .fractional(3))",
      timeZone: .current, calendar: .current))
  }
}

struct Moment: Sendable {
  let text: String
  var warning = false
  var important = false

  static func describe(_ kind: String, _ reason: String?, _ granted: Bool?, _ mark: Int?) -> Moment? {
    func key(_ text: String) -> Moment { Moment(text: text, important: true) }
    func note(_ text: String) -> Moment { Moment(text: text, warning: true) }
    switch (kind, reason) {
    case ("begin", _): return Moment(text: "Logging started")
    case ("end", _): return Moment(text: "Logging stopped")
    case ("marker", _): return key("Marker" + (mark.map { " \($0)" } ?? ""))
    case ("installation", "restored"): return Moment(text: "Recognized the enrolled phone")
    case ("installation", "absent"): return key("Waiting for one-time setup")
    case ("installation", "started"): return nil
    case ("installation", _): return note("Could not confirm enrollment")
    case ("storage", "failure"): return note("Could not read secure storage")
    case ("tap", "register"): return key("Tapped Register")
    case ("tap", "start"): return key("Tapped Start Call")
    case ("tap", "approve"): return key("Tapped Approve")
    case ("tap", "end"): return key("Requested to end the call")
    case ("created", _): return key("Call created")
    case ("approved", _): return key(granted == true ? "Approval accepted · Audio access granted" : "Approval accepted")
    case ("revoked", "hungUp"): return key("Call ended · Hung up")
    case ("revoked", "declined"): return key("Call declined")
    case ("revoked", "canceled"): return key("Call canceled")
    case ("revoked", "withdrew"): return key("Approval withdrawn")
    case ("revoked", "invitationExpired"): return key("Unanswered invitation expired")
    case ("revoked", "reconnectExpired"): return key("Reconnection timed out")
    case ("peerPause", "confirmed"): return key("Microphone paused while waiting for peer")
    case ("peerResume", "confirmed"): return key("Peer audio returned · microphone restored")
    case ("revoked", "approvalExpired"): return key("Approval expired")
    case ("revoked", _): return key("Call access revoked")
    case ("connect", "success"): return Moment(text: "Connected to the audio room")
    case ("publish", "success"): return key("Microphone stream started")
    case ("publish", "failure"): return note("Microphone stream failed to start")
    case ("stopped", "confirmed"): return key("Audio stopped")
    case ("stopped", "unconfirmed"): return note("Audio shutdown could not be confirmed")
    case ("reconnect", "started"): return note("Trying to reconnect audio")
    case ("reconnect", "success"): return key("Audio reconnected")
    case ("disconnected", _): return Moment(text: "Audio connection closed")
    case ("failed", "interrupted"): return note("Audio disconnected while the call was still open")
    case ("firstProgress", "confirmed"): return Moment(text: "Incoming audio packets confirmed")
    case ("readiness", "success"): return Moment(text: "Microphone permission enabled")
    case ("readiness", "denied"): return note("Microphone permission denied")
    case ("permission", "denied"): return note("Microphone permission denied")
    case ("interruption", "began"): return note("Audio interrupted")
    case ("interruption", "ended"): return Moment(text: "Audio interruption ended")
    case ("interruption", _): return Moment(text: "Audio session changed")
    case ("path", "unsatisfied"): return note("Network connection unavailable")
    case ("cleanupResult", "confirmed"): return Moment(text: "Call cleanup confirmed")
    case ("cleanupResult", _): return note("Call cleanup needs checking")
    case ("refused", _): return note("App could not start the requested action")
    case ("reject", _): return note("Backend rejected a request")
    case ("failed", "canceled"): return Moment(text: "Action canceled")
    case ("failed", _): return note("App reported a failed action")
    case ("transport", _): return note("A request did not receive a response")
    case (_, "unconfirmed"): return note("An action could not be confirmed")
    default: return nil
    }
  }
}

extension EventRow {
  var participant: String { Self.name(source) }
  static func name(_ source: String) -> String {
    switch source {
    case "A", "B": "iPhone " + source
    case "N": "Backend"
    default: "Unknown"
    }
  }
}

struct CallSummary: Identifiable, Sendable {
  let id: String
  let outcome: String
  let start: Double?
  let wait, access: Double?

  init(id: String, events: [EventRow]) {
    self.id = id
    let server = events.filter { $0.source == "N" }
    let created = server.filter { $0.kind == "created" }
    let granted = server.filter { $0.kind == "approved" && $0.granted == true }
    let ended = server.filter { $0.kind == "revoked" }
    // Only compare unique decisions on the same monotonic clock for this call.
    func interval(_ from: [EventRow], _ to: [EventRow]) -> Double? {
      guard from.count == 1, to.count == 1, from[0].epoch == to[0].epoch,
        let startIndex = server.firstIndex(where: { $0.id == from[0].id }),
        let endIndex = server.firstIndex(where: { $0.id == to[0].id }),
        startIndex < endIndex, from[0].ms <= to[0].ms else { return nil }
      return to[0].ms - from[0].ms
    }
    start = created.count == 1 ? created[0].wall : nil
    wait = interval(created, granted)
    access = interval(granted, ended)
    if created.count > 1 || granted.count > 1 || ended.count > 1 {
      outcome = "Conflicting call records"
    } else if let last = ended.first {
      outcome = last.moment?.text ?? "Call ended"
    } else {
      outcome = granted.isEmpty ? "Approval and end unconfirmed" : "Access granted · End unconfirmed"
    }
  }
}

struct Highlights: Sendable {
  var moments: [EventRow] = []
  var calls: [CallSummary] = []
  var sources: Set<String> = []
  var warnings = 0
  var missing: [String] { ["A", "N", "B"].filter { !sources.contains($0) }.map(EventRow.name) }

  init(rows: [EventRow] = []) {
    var groups = [String: [EventRow]]()
    var order = [String]()
    let relevant: Set<String> = ["created","send","applied","approved","revoked","snapshot","cleanupStart","permission","decision"]
    // Keep the original event rows intact. Only connect a failure to a disconnect
    // when the same phone, log, call and operation identify both events.
    var lastByEpoch = [String: EventRow]()
    var disconnects = [String: Int]()
    for row in rows {
      sources.insert(row.source)
      let previous = lastByEpoch.updateValue(row, forKey: row.epoch)
      if let moment = row.moment {
        var visible = row
        if !row.op.isEmpty, !row.call.isEmpty, row.source != "N" {
          if row.kind == "failed", moment.warning, let previous,
            previous.kind == "disconnected", previous.source == row.source,
            previous.op == row.op, previous.call == row.call {
            visible.moment = Moment(text: "The app flagged an audio disconnect", warning: true)
            disconnects[row.op] = moments.count
          } else if row.kind == "stopped", !moment.warning,
            let index = disconnects.removeValue(forKey: row.op),
            moments[index].call == row.call, moments[index].epoch == row.epoch,
            moments[index].source == row.source, moments[index].ms <= row.ms {
            moments[index].moment = Moment(
              text: "Audio disconnect reported · Audio stop confirmed afterward", warning: true)
          }
        }
        moments.append(visible)
        if moment.warning { warnings += 1 }
      }
      guard !row.call.isEmpty else { continue }
      if groups[row.call] == nil { order.append(row.call) }
      groups[row.call, default: []].append(row)
    }
    for id in order {
      guard let group = groups[id], group.contains(where: { relevant.contains($0.kind) }) else { continue }
      // A previously ended call restored at launch is not a call made in this test.
      let activity = group.contains {
        ["created", "approved", "revoked"].contains($0.kind) || ($0.kind == "send" && $0.route != "state")
      }
      if !activity && group.contains(where: { $0.ended }) { continue }
      calls.append(CallSummary(id: id, events: group))
    }
  }
}
