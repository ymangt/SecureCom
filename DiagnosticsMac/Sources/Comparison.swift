import SwiftUI

struct Comparison: View {
  let run: Run
  let rev: Revision
  @Environment(Session.self) private var session
  @State private var other = ""
  @State private var loaded: (String, Evidence, Evidence)?
  @State private var failed = false

  var body: some View {
    let choices = session.library.runs.filter { $0.id != run.id && $0.latest != nil }
    let target = choices.first { $0.id == other }
    let key = rev.digest + other + (target?.latest?.digest ?? "")
    VStack(alignment: .leading, spacing: 12) {
      Picker("Compare \(run.numberLabel) with", selection: $other) {
        Text("Choose another test").tag("")
        ForEach(choices) { test in
          Text(test.numberLabel + " · " + (test.description.isEmpty ? Date(ms: test.start).formatted() : test.description))
            .lineLimit(1).tag(test.id)
        }
      }.disabled(choices.isEmpty)
      if let target, let second = target.latest {
        if let loaded, loaded.0 == key {
          ComparisonGrid(left: run, right: target, first: loaded.1, second: loaded.2,
            firstVersion: rev.id, secondVersion: second.id)
        } else if failed {
          ContentUnavailableView("Could not verify both reports", systemImage: "exclamationmark.triangle")
        } else {
          ProgressView("Checking both reports…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      } else {
        ContentUnavailableView(
          choices.isEmpty ? "One more test needed" : "Compare two tests",
          systemImage: "rectangle.split.2x1",
          description: Text(choices.isEmpty ? "Finish another test to compare results."
            : "Choose another test above to see call outcomes and timing side by side."))
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .task(id: key) {
      loaded = nil
      failed = false
      guard let target, let second = target.latest else { return }
      do {
        let a = try await Evidence.read(run.url.appending(path: rev.out), digest: rev.digest)
        let b = try await Evidence.read(target.url.appending(path: second.out), digest: second.digest)
        try Task.checkCancellation()
        loaded = (key, a, b)
      } catch { if !Task.isCancelled { failed = true } }
    }
  }
}

struct ComparisonGrid: View {
  let left, right: Run
  let first, second: Evidence
  let firstVersion, secondVersion: Int

  private func row(_ name: String, _ a: String, _ b: String, header: Bool = false) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 14) {
      Text(name).foregroundStyle(.secondary).frame(width: 140, alignment: .leading)
      ForEach([a, b].indices, id: \.self) { i in
        Text(i == 0 ? a : b)
          .font(header ? .headline : .body).monospacedDigit()
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    }.padding(.horizontal, 14).padding(.vertical, 9)
    .background(header ? Color.accentColor.opacity(0.09) : Color.clear)
  }

  var body: some View {
    let a = first.highlights, b = second.highlights
    let count = max(a.calls.count, b.calls.count)
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        VStack(spacing: 0) {
          row("Test", left.numberLabel, right.numberLabel, header: true)
          if !left.description.isEmpty || !right.description.isEmpty {
            row("Description", left.description.isEmpty ? "—" : left.description,
                right.description.isEmpty ? "—" : right.description)
          }
          row("Started", Date(ms: left.start).formatted(), Date(ms: right.start).formatted())
          Divider()
          row("Test duration", left.duration, right.duration)
          row("Log coverage", first.coverage.capitalized, second.coverage.capitalized)
          if !a.missing.isEmpty || !b.missing.isEmpty {
            row("Missing logs", a.missing.isEmpty ? "None" : a.missing.joined(separator: ", "),
                b.missing.isEmpty ? "None" : b.missing.joined(separator: ", "))
          }
          row("Calls", "\(first.count)", "\(second.count)")
          row("Warning events", "\(a.warnings)", "\(b.warnings)")
        }.reportPanel()
        if first.coverage != "complete" || second.coverage != "complete" {
          Label("Missing activity can affect the comparison.", systemImage: "exclamationmark.triangle")
            .foregroundStyle(.orange)
        }
        if first.builds != second.builds || first.settings != second.settings || left.mode != right.mode {
          Label("Builds, settings or available device information differ.", systemImage: "info.circle")
        }
        if first.countMatches && second.countMatches {
          if count > 1 { Text("Calls are paired by position in each test.").foregroundStyle(.secondary) }
          ForEach(0..<count, id: \.self) { index in
            let x = index < a.calls.count ? a.calls[index] : nil
            let y = index < b.calls.count ? b.calls[index] : nil
            VStack(spacing: 0) {
              row("Call \(index + 1)", x?.outcome ?? "No call recorded", y?.outcome ?? "No call recorded", header: true)
              row("Wait for access", x.map { ReportTime.duration($0.wait) } ?? "—", y.map { ReportTime.duration($0.wait) } ?? "—")
              row("Access duration", x.map { ReportTime.duration($0.access) } ?? "—", y.map { ReportTime.duration($0.access) } ?? "—")
            }.reportPanel()
          }
          if count > 0 {
            Text("Waiting includes time to approve. Access duration measures how long audio was allowed, even if nobody spoke.")
              .foregroundStyle(.secondary)
          }
        } else {
          Text("The recorded call counts disagree with the logs. Call timing is unavailable.")
        }
        DisclosureGroup("Technical details") {
          VStack(spacing: 0) {
            row("Report version", "\(firstVersion)", "\(secondVersion)")
            row("Builds", first.builds, second.builds)
            row("Settings", first.settings, second.settings)
          }.textSelection(.enabled)
        }
      }.frame(maxWidth: 900, alignment: .leading).padding(2).frame(maxWidth: .infinity)
    }
  }
}
