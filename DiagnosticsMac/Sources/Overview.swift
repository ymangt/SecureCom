import SwiftUI

extension Evidence {
  var count: Int { callCount ?? highlights.calls.count }
  var countMatches: Bool { count == highlights.calls.count }
  var coverageNote: String? {
    if highlights.sources.isEmpty { return "No logs could be verified. Check Participants for recovery options." }
    if coverage == "external" { return "Standard Release · Backend and Mac observations only. Phone logs are off by design." }
    if !highlights.missing.isEmpty { return "Missing logs from " + highlights.missing.joined(separator: " and ") + ". Some events may be missing." }
    if coverage != "complete" { return "Some activity may be missing. Check Participants for log details." }
    return nil
  }
  var clockNote: String {
    timingConflict ? "Clock changes detected. Times across devices may disagree."
      : "Times use each device’s clock. Events close together may overlap."
  }
}

extension Run {
  var numberLabel: String { String(format: "Test %04d", number) }
  var duration: String { ReportTime.duration(stop.map { $0 - start }) }
}

struct ReportOverview: View {
  let report: Evidence
  let run: Run?
  let timeline: () -> Void

  var body: some View {
    let highlights = report.highlights
    let important = highlights.moments.filter { $0.moment?.important == true }
    let firstWarning = highlights.moments.first { $0.moment?.warning == true }
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        HStack(spacing: 16) {
          if let run {
            metric("Test duration", run.duration)
            Divider()
          }
          metric("Calls", "\(report.count)")
          Divider()
          metric("Logs available", "\(highlights.sources.count) of 3")
        }.fixedSize(horizontal: false, vertical: true).padding(14).reportPanel()

        if let build = report.variant { Text(build.label).font(.headline) }
        if let note = report.coverageNote {
          Label(note, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        }
        if report.live && run == nil {
          Label("Call or microphone activity may have continued after the test.", systemImage: "mic")
        }
        if !report.countMatches {
          Text("The call count could not be reconciled. Check the full technical report.")
        } else if report.count == 0 && !highlights.sources.isEmpty {
          Label("No call found in the available logs.", systemImage: "phone")
        } else if report.count > 0 {
          VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(highlights.calls.prefix(5).enumerated()), id: \.element.id) { i, call in
              if i != 0 { Divider() }
              HStack {
                Image(systemName: "phone").foregroundStyle(.secondary)
                Text("Call \(i + 1)").bold()
                Text(call.outcome)
                Spacer()
                if let start = call.start {
                  Text(ReportTime.clock(start)).monospacedDigit().foregroundStyle(.secondary)
                }
              }
              HStack(spacing: 24) {
                Text("Wait for access  **\(ReportTime.duration(call.wait))**")
                  .help("From call creation until the backend granted access, including time to approve.")
                Text("Access duration  **\(ReportTime.duration(call.access))**")
                  .help("From the access grant until revocation. This does not measure audible speech.")
              }.monospacedDigit()
            }
            if report.count > 5 { Text("Showing the first five calls. See Timeline for the rest.") }
            Text("Waiting includes time to approve. Access duration is how long the call was allowed.")
              .font(.callout).foregroundStyle(.secondary)
          }.padding(14).reportPanel()
        }
        if let row = firstWarning {
          Button(action: timeline) {
            HStack(spacing: 8) {
              Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
              Text(ReportTime.clock(row.wall)).monospacedDigit()
              Text(row.participant).bold()
              Text(row.moment?.text ?? "")
              if highlights.warnings > 1 { Text("+\(highlights.warnings - 1) more") }
              Spacer()
              Image(systemName: "chevron.right")
            }.contentShape(Rectangle())
          }.buttonStyle(.plain).help("Open Timeline to see these events in context.")
        }
        if !important.isEmpty {
          HStack {
            Text("Key moments").font(.headline)
            Spacer()
            Button("See timeline", action: timeline).buttonStyle(.link)
          }
          VStack(spacing: 0) {
            ForEach(important.prefix(10)) { row in
              MomentRow(row: row).padding(.horizontal, 12)
              if row.id != important.prefix(10).last?.id { Divider() }
            }
          }.reportPanel()
          Text(report.clockNote).font(.callout).foregroundStyle(.secondary)
        }
      }.frame(maxWidth: 900, alignment: .leading).padding(.vertical, 4).padding(.horizontal, 2)
        .frame(maxWidth: .infinity)
    }
  }

  private func metric(_ title: String, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title).foregroundStyle(.secondary)
      Text(value).font(.title2.weight(.semibold)).monospacedDigit()
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
}

extension View {
  func reportPanel() -> some View {
    background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
      .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator.opacity(0.5)))
  }
}

struct MomentRow: View {
  let row: EventRow

  var body: some View {
    HStack(spacing: 10) {
      Text(ReportTime.clock(row.wall)).monospacedDigit().foregroundStyle(.secondary)
        .frame(width: 106, alignment: .leading)
      Image(systemName: row.source == "N" ? "server.rack" : "iphone")
        .foregroundStyle(row.source == "N" ? Color.secondary : row.source == "A" ? .blue : .purple)
        .frame(width: 16).accessibilityHidden(true)
      Text(row.participant).fontWeight(.medium).frame(width: 75, alignment: .leading)
      if row.moment?.warning == true {
        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
      }
      Text(row.moment?.text ?? row.kind).frame(maxWidth: .infinity, alignment: .leading)
    }.frame(minHeight: 32).accessibilityElement(children: .combine)
      .help("\(row.participant) · \(ReportTime.duration(row.ms)) after this log began")
  }
}

struct TimelineViewContent: View {
  let report: Evidence
  let run: Run?
  let rev: Revision?
  @State private var technical = false
  @State private var source = ""
  @State private var warningsOnly = false
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        if !technical {
          Picker("Show", selection: $source) {
            Text("All participants").tag("")
            ForEach(["A", "N", "B"], id: \.self) { Text(EventRow.name($0)).tag($0) }
          }.labelsHidden().frame(width: 165)
          Toggle("Warnings only", isOn: $warningsOnly)
        }
        Spacer()
        Toggle("Technical details", isOn: $technical).toggleStyle(.switch)
      }
      if technical {
        EvidenceTable(report: report, run: run, rev: rev)
      } else {
        let visible = report.highlights.moments.filter {
          (source.isEmpty || $0.source == source) && (!warningsOnly || $0.moment?.warning == true)
        }
        Text(report.clockNote).foregroundStyle(.secondary).font(.callout)
        List(visible) { row in
          MomentRow(row: row).listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10))
        }.listStyle(.plain).reportPanel()
          .overlay {
            if visible.isEmpty {
              ContentUnavailableView("No matching events", systemImage: "clock")
            }
          }
      }
    }
  }
}
