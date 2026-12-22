import SwiftUI

extension HistoryEntry {
  func participant(in visits: [Visit]) -> String {
    guard let launch else { return "Mac" }
    return visits.first { $0.id == launch }?.label ?? "Unknown source"
  }

  // Describe the event at the time it happened. A later recovery or deletion
  // must not change the meaning of an earlier entry.
  func explanation(in visits: [Visit]) -> String {
    let backend = visits.contains { $0.id == launch && $0.source == "N" }
    switch event {
    case "reserved": return "Created this test on the Mac."
    case "expected": return "Added to the test. Waiting for a response."
    case "armed": return "Mac prepared an invitation to log app events."
    case "launched": return backend ? "Started logging backend events." : "Opened SecureCom."
    case "attach-offered":
      return backend ? "Started logging on the running backend." : "Offered to join the test in the open app."
    case "recording": return "Confirmed that app event logging started."
    case "withheld": return "The phone cancelled automatic collection. Check for a verified receipt separately."
    case "stop-requested": return "Requested that logging stop and available logs be sent to the Mac."
    case "ack": return "Confirmed the stop request."
    case "sealed": return "Prepared the log for transfer."
    case "received": return "Mac received the log and began checking it."
    case "verified": return "Mac verified the log."
    case "observations-saved": return "Saved Mac performance observations."
    case "published": return "Saved a report on this Mac."
    case "mark": return "Requested a time marker from each participant."
    case "failed": return "Could not finish writing the log."
    case "collector-failed": return "Mac could not accept connections for this test."
    case "retry": return "Mac is ready to receive logs again."
    case "launch-unconfirmed": return "Could not confirm startup."
    case "stop-pending": return "Mac could not confirm that backend logging stopped."
    case "retry-pending": return "Mac could not accept an update. A retry may be needed."
    case "conflict": return "Mac found conflicting copies of this log."
    case "publication-failed": return "Mac could not save the report."
    case "backend-stopped": return "Backend stopped before the test ended."
    case "service-exit": return "Backend exited before its log was verified."
    case "assigned": return "Assigned a phone to the test."
    case "recovery-authorized": return "Mac requested a saved log. Transfer requires approval on the phone."
    case "manual-import": return "Imported a saved log manually."
    case "reviewed-observations": return "Saved reviewed observations."
    case "os-evidence": return "Added operating system evidence."
    case "reviewed-clip": return "Added a reviewed video clip."
    case "operator-reviewed": return "Marked a report as reviewed."
    case "ai-interpretation": return "Imported an AI review."
    case "retention-ended": return "Ended recovery for this test."
    case "deletion": return launch == nil ? "Removed selected Mac files." : "Updated the phone copy’s deletion status."
    default: return "Other event · " + event.replacingOccurrences(of: "-", with: " ")
    }
  }

  var symbol: String {
    switch event {
    case "verified": "checkmark.circle.fill"
    case "published": "doc.text"
    case "withheld": "iphone.slash"
    case "stop-requested", "ack", "backend-stopped": "stop.circle"
    case "recording", "launched": "play.circle"
    case "mark": "flag"
    case "failed", "conflict", "publication-failed", "collector-failed", "launch-unconfirmed",
      "stop-pending", "retry-pending", "service-exit": "exclamationmark.triangle"
    default: "circle"
    }
  }
}

struct ControlHistory: View {
  let run: Run
  @State private var newestFirst = false
  var body: some View {
    Section("Control history") {
      HStack {
        Text("Test setup, logging and transfers").font(.headline)
        Spacer()
        Picker("Order", selection: $newestFirst) {
          Text("Oldest first").tag(false)
          Text("Newest first").tag(true)
        }.labelsHidden().fixedSize()
      }
      if run.history.count == 60 {
        Text("Showing the 60 most recent events.").foregroundStyle(.secondary)
      }
      let rows = Array(run.history.enumerated())
      ForEach(newestFirst ? Array(rows.reversed()) : rows, id: \.offset) { _, entry in
        HStack(alignment: .firstTextBaseline, spacing: 12) {
          Text(Date(ms: entry.at).formatted(date: .omitted, time: .standard))
            .monospacedDigit().foregroundStyle(.secondary).frame(width: 100, alignment: .leading)
          Image(systemName: entry.symbol)
            .foregroundStyle(entry.event == "verified" ? Color.green :
              entry.symbol == "exclamationmark.triangle" || entry.event == "withheld" ? .orange : .secondary)
            .frame(width: 16).accessibilityHidden(true)
          Text(entry.participant(in: run.launches)).bold().frame(width: 108, alignment: .leading)
          Text(entry.explanation(in: run.launches)).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .help("\(Date(ms: entry.at).formatted()) · \(entry.event)")
      }
    }
  }
}
