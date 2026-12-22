import SwiftUI

extension Evidence {
  // Compare uses the current measurement rules for older reports. Verify
  // the selected digest on both sides, and leave the original report intact.
  @MainActor static func comparison(_ run: Run, _ revision: Revision, session: Session) async throws -> Evidence {
    struct Reply: Decodable { let metrics: [Metric] }
    var report = try await read(run.url.appending(path: revision.out), digest: revision.digest)
    if !report.metrics.isEmpty {
      let reply = try await session.invoke(
        ["action": "metrics", "run": run.id, "revision": revision.id, "digest": revision.digest],
        as: Reply.self)
      report.metrics = reply.metrics
    }
    return report
  }
}

struct Comparison: View {
  let run: Run
  let rev: Revision
  @Environment(Session.self) private var session
  @State private var other = ""
  @State private var third = ""
  @State private var loaded: (String, Evidence, Evidence, Evidence?)?
  @State private var failed = false

  var body: some View {
    let choices = session.library.runs.filter { $0.id != run.id && $0.latest != nil }
    let target = choices.first { $0.id == other }
    let extra = choices.first { $0.id == third && $0.id != other }
    let key = rev.digest + (target?.latest?.digest ?? "") + (extra?.latest?.digest ?? "")
    VStack(alignment: .leading, spacing: 12) {
      Picker("Compare \(run.numberLabel) with", selection: $other) {
        Text("Choose another test").tag("")
        ForEach(choices) { test in
          Text(test.numberLabel + " · " + (test.variant.map { $0.label + " · " } ?? "") + (test.description.isEmpty ? Date(ms: test.start).formatted() : test.description))
            .lineLimit(1).tag(test.id)
        }
      }.disabled(choices.isEmpty)
      if let target, let second = target.latest {
        if choices.count > 1 {
          Picker("Third test", selection: $third) {
            Text("None").tag("")
            ForEach(choices.filter { $0.id != other }) { test in
              Text([test.numberLabel, test.variant?.label, test.description].compactMap { $0 }.joined(separator: " · "))
                .lineLimit(1).tag(test.id)
            }
          }
        }
        if let loaded, loaded.0 == key, let extra, let c = loaded.3 {
          ScrollView {
            MetricComparison(reports: [loaded.1, loaded.2, c],
              titles: [run.numberLabel, target.numberLabel, extra.numberLabel])
              .padding(2)
          }
        } else if let loaded, loaded.0 == key {
          ComparisonGrid(left: run, right: target, first: loaded.1, second: loaded.2,
            firstVersion: rev.id, secondVersion: second.id)
        } else if failed {
          ContentUnavailableView("Could not verify the selected reports", systemImage: "exclamationmark.triangle")
        } else {
          ProgressView("Checking reports…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      } else {
        ContentUnavailableView(
          choices.isEmpty ? "One more test needed" : "Compare two tests",
          systemImage: "rectangle.split.2x1",
          description: Text(choices.isEmpty ? "Finish another test to compare results."
            : "Choose a test for call outcomes and timings. Add a third to see all three builds side by side."))
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .onChange(of: other) { third = "" }
    .task(id: key) {
      loaded = nil
      failed = false
      guard let target, let second = target.latest else { return }
      do {
        let a = try await Evidence.comparison(run, rev, session: session)
        let b = try await Evidence.comparison(target, second, session: session)
        var c: Evidence?
        if let extra, let latest = extra.latest {
          c = try await Evidence.comparison(extra, latest, session: session)
        }
        try Task.checkCancellation()
        loaded = (key, a, b, c)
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
          row("App on both phones", first.variant?.label ?? "Unspecified", second.variant?.label ?? "Unspecified")
          if !left.description.isEmpty || !right.description.isEmpty {
            row("Description", left.description.isEmpty ? "—" : left.description,
                right.description.isEmpty ? "—" : right.description)
          }
          row("Started", Date(ms: left.start).formatted(), Date(ms: right.start).formatted())
          Divider()
          row("Test duration", left.duration, right.duration)
          row("Log coverage", first.coverage.capitalized, second.coverage.capitalized)
          if first.variant == .standard || second.variant == .standard {
            row("Phone logs", first.variant == .standard ? "Off by design" : first.coverage.capitalized,
                second.variant == .standard ? "Off by design" : second.coverage.capitalized)
          } else if !a.missing.isEmpty || !b.missing.isEmpty {
            row("Missing logs", a.missing.isEmpty ? "None" : a.missing.joined(separator: ", "),
                b.missing.isEmpty ? "None" : b.missing.joined(separator: ", "))
          }
          row("Calls", "\(first.count)", "\(second.count)")
          row("Warning events", "\(a.warnings)", "\(b.warnings)")
        }.reportPanel()
        if [first, second].contains(where: { !["complete", "external"].contains($0.coverage) }) {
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
        if !first.metrics.isEmpty || !second.metrics.isEmpty {
          MetricComparison(reports: [first, second], titles: [left.numberLabel, right.numberLabel])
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

struct MetricComparison: View {
  let reports: [Evidence]
  let titles: [String]

  private func displayLabel(_ label: String) -> String {
    if label == "CPU time observed" { return "Whole-test CPU time" }
    return label
      .replacingOccurrences(of: "revocation to app state", with: "Revoked → app updated")
      .replacingOccurrences(of: "revocation to ended UI update", with: "Revoked → ended UI")
      .replacingOccurrences(of: "revocation to mic stopped", with: "Revoked → mic stopped")
      .replacingOccurrences(of: "revocation to enabled call control", with: "Revoked → app enabled call")
      .replacingOccurrences(of: "revocation to observed idle", with: "Revoked → Mac saw ready")
  }

  var body: some View {
    let labels = reports.flatMap(\.metrics).filter { $0.a != nil || $0.b != nil || $0.quality != nil }.map(\.label).reduce(into: [String]()) {
      if !$0.contains($1) { $0.append($1) }
    }
    VStack(alignment: .leading, spacing: 10) {
      Text("Performance").font(.headline)
      Text("A and B refer to the selected phones. A dash means the measurement is unavailable. Standard Release has no internal app events.")
      Text("Screen timing is bounded by two checks or the start of the phase. Delayed means a read took over 1 s or the window exceeded 1.5 s. Unavailable means no qualifying result.")
        .font(.callout).foregroundStyle(.secondary)
      Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
        GridRow {
          Text("Test")
          ForEach(reports.indices, id: \.self) { index in
            VStack(alignment: .leading) {
              Text(titles[index]).bold()
              Text(reports[index].variant?.label ?? "Unspecified")
              Text(reports[index].coverage.capitalized).foregroundStyle(.secondary)
            }
          }
        }
        Divider()
        ForEach(labels, id: \.self) { label in
          GridRow {
            Text(displayLabel(label)).foregroundStyle(.secondary).frame(width: 155, alignment: .leading)
            ForEach(reports.indices, id: \.self) { index in
              let report = reports[index]
              let metric = report.metrics.first { $0.label == label }
              VStack(alignment: .leading, spacing: 3) {
                Text(metric?.value ?? "—").monospacedDigit()
                if let note = metric?.observationNote {
                  Text(note).font(.caption)
                    .foregroundStyle(note.contains("delayed") ? Color.orange : Color.secondary)
                }
              }.frame(maxWidth: .infinity, alignment: .leading)
            }
          }
        }
      }.padding(14).reportPanel()
      if labels.isEmpty { Text("These revisions have no performance observations.") }
      Text("Hangup times start at backend revocation. The app can show the call ended before the mic stops. Ready means the Mac saw an enabled call button. A window bounds the transition between screen checks. CPU windows overlap. Rejoin starts at the backend request after tapping Join Audio.")
        .font(.callout).foregroundStyle(.secondary)
    }
  }
}
