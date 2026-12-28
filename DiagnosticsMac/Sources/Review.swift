import SwiftUI
struct Handoff: View {
  let info: ResultMessage
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("Local preview for Codex").font(.title2.bold())
      Text(
        "Local handoff only. No files have been sent. Give the reviewer just this revision after approving the destination. Clips and private notes are excluded."
      )
      Text(info.path ?? "").textSelection(.enabled)
      ScrollView { Text((info.names ?? []).joined(separator: "\n")).font(.body.monospaced()) }
      Text(info.prompt ?? "").textSelection(.enabled)
      HStack {
        Button("Reveal selected revision") {
          if let path = info.path { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
        }
        Button("Copy review prompt") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(info.prompt ?? "", forType: .string)
        }
        Spacer()
        Button("Done") { dismiss() }
      }
    }.padding(24).frame(width: 640, height: 550)
  }
}

// Review dates only. No timer, automatic deletion or inference of phone cleanup.
enum RetentionReminder {
  static func due(_ milliseconds: Double, now: Date = .now) -> String {
    let date = Date(ms: milliseconds).addingTimeInterval(7 * 86400)
    return date <= now ? "Review due" : "Review by " + date.formatted(date: .abbreviated, time: .omitted)
  }
}

struct Retention: View {
  let run: Run
  @Environment(Session.self) private var session
  @State private var confirm = ""
  @State private var version = ""
  @State private var action: [String: Any]?

  private var confirmationTitle: String {
    switch action?["choice"] as? String {
    case "phone": return "Update this checklist?"
    case "revision": return "Permanently delete report \(action?["revision"] as? Int ?? 0)?"
    case "staging": return "Delete original logs and end recovery?"
    case "Reviewed recordings": return "Delete all saved recordings for this test?"
    default: return "Delete all imported AI reviews for this test?"
    }
  }

  private func reveal(_ folder: URL) {
    NSWorkspace.shared.open(folder)
  }

  var body: some View {
    let reports = run.revisions.filter { $0.deleted != true }
    let imported = run.revisions.filter { $0.ai == true }
    let clips = !(run.clips ?? []).isEmpty
    let code = "\(run.number) \(run.run.prefix(8))"
    Form {
      if run.stop != nil {
        Section("Retention reminders") {
          Text("Keep interrupted or uncollected evidence until recovered or explicitly deleted. Nothing is deleted automatically.")
          if run.retired != true {
            if let processed = reports.last?.at, reports.last?.coverage == "complete",
               run.launches.allSatisfy({ $0.external == true || ($0.receipt?.clean == true && $0.receipt?.loss == false && $0.collection == "verified") }) {
              Text("Original Mac logs · " + RetentionReminder.due(processed))
            } else {
              Text("Review original Mac logs 7 days after successful processing. Check missing or incomplete copies first.")
            }
          }
          if !reports.isEmpty || !imported.isEmpty { Text("Review reports and imported reviews 30 days after release.") }
          if clips {
            if let oldest = run.clips?.compactMap(\.reviewedAt).min() {
              Text("Oldest dated recording · " + RetentionReminder.due(oldest))
            }
            Text("Review each recording 7 days after review, including undated copies and originals outside this library.")
          }
        }
      }
      Section("On this Mac") {
        Text("Stop Test saves logs and builds a local report. Nothing is sent to AI. You can ask Codex about \(run.numberLabel) later.")
        Button("Show test folder", systemImage: "folder") { reveal(run.url) }
        ForEach(reports) { rev in
          HStack {
            Text("Report \(rev.id) · \(rev.coverage.capitalized)")
            Spacer()
            Button("Show files") { reveal(run.url.appending(path: rev.out)) }
          }
        }
        if run.deletionPending == true {
          Text("Removal incomplete. Retry deleting original logs under Manage storage.").foregroundStyle(.orange)
        } else if run.retired == true { Text("Original inputs were removed. Recovery has ended.") }
        if clips {
          Button("Show saved recordings") { reveal(run.url.appending(path: "Reviewed recordings")) }
        }
        if !imported.isEmpty {
          ForEach(imported) { rev in
            Button("Show imported AI review · Report \(rev.id)" + (rev.id == run.latest?.id ? "" : " (older version)")) {
              reveal(run.url.appending(path: "AI reviews").appending(path: rev.out))
            }
          }
        }
      }
      Section("On the phones") {
        if run.variant == .standard {
          Text("Production did not create a log on either phone.")
        } else if run.variant == .instrumented {
          Text("Production with Diagnostics keeps logs in the same installation. To manage them, choose Developer Debug in Advanced tools, build on the same simulators and open Logs.")
        } else {
          Text("Each phone keeps its own logs. To check them, open Logs on the phone and look for test ID \(run.run.prefix(8)).")
        }
        if run.stop != nil && run.variant != .standard {
          DisclosureGroup("Phone cleanup checklist") {
            Text("Review each phone copy 7 days after verified collection. Verify deletion in Logs on each phone. These notes cannot delete or verify a phone copy.")
            ForEach(run.launches.filter { $0.source != "N" }) { l in
              if let verified = l.receipt?.at, l.collection == "verified", l.interrupted != true,
                 l.receipt?.loss == false, l.receipt?.clean == true {
                Text(l.label + " · " + RetentionReminder.due(verified))
              }
              HStack {
                Text(l.label + " · " + (l.deletion ?? "Not checked"))
                Spacer()
                Button("Mark pending") { action = ["choice": "phone", "launch": l.id] }
                Button("I deleted it") { action = ["choice": "phone", "launch": l.id, "confirmed": true] }
              }
            }
          }
        }
      }
      if reports.contains(where: { $0.reviewed == true && $0.ai != true }) {
        DisclosureGroup("Import an outside review") {
          Text("Only use this to save a separate, written analysis with event references. Chat replies are never imported automatically.")
          TextField("Reviewer version", text: $version)
          ForEach(reports.filter { $0.reviewed == true && $0.ai != true }) { rev in
            Button("Import analysis for report \(rev.id)…") {
              session.load("ai", ["revision": rev.id, "version": version])
            }.disabled(version.isEmpty)
          }
        }
      }
      if run.stop != nil {
        Section {
          DisclosureGroup("Manage storage") {
            Text("Optional permanent cleanup. Removing original logs ends recovery and clears private test notes. Report files are kept separately.")
            ForEach(reports) { rev in
              Button("Delete report \(rev.id)…", role: .destructive) {
                action = ["choice": "revision", "revision": rev.id]
              }
            }
            if run.retired != true || run.deletionPending == true {
              Button("Delete original logs and end recovery…", role: .destructive) { action = ["choice": "staging"] }
            }
            if clips {
              Button("Delete saved recordings…", role: .destructive) { action = ["choice": "Reviewed recordings"] }
            }
            if !imported.isEmpty {
              Button("Delete imported AI reviews…", role: .destructive) { action = ["choice": "AI reviews"] }
            }
          }
        }
      }
    }.formStyle(.grouped)
    .alert(confirmationTitle,
      isPresented: Binding(get: { action != nil }, set: { if !$0 { action = nil } }), presenting: action
    ) { a in
      let note = a["choice"] as? String == "phone"
      if !note { TextField("Confirmation", text: $confirm) }
      Button("Cancel", role: .cancel) { confirm = "" }
      Button(note ? "Update" : "Delete", role: note ? nil : .destructive) {
        session.perform("delete", a.merging(["confirm": note ? code : confirm]) { $1 })
        confirm = ""
      }.disabled(!note && confirm != code)
    } message: { a in
      if a["choice"] as? String == "phone" {
        Text("This saves a note on this Mac. No phone files will change.")
      } else {
        Text("Enter \(code) to confirm this change to \(run.numberLabel). This cannot be undone.")
      }
    }
  }
}
