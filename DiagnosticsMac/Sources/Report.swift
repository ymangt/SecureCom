import AVKit
import CryptoKit
import SwiftUI

struct SectionText: Codable, Identifiable {
  let title: String
  let lines: [String]
  var id: String { title }
}
struct EventRow: Identifiable {
  let id, source, kind, json, call, op, match, local, aligned: String
  let uncertain: Bool
  let ms: Double
  let epoch: String
  let wall: Double?
  var moment: Moment?
  let granted: Bool?
  let ended: Bool
  let route: String?
}
struct Metric: Decodable, Sendable {
  let label: String
  let a, b: String?
  var quality: [String?]? = nil
  var observationNote: String? {
    guard let quality, quality.count == 2 else { return nil }
    let labels = zip(["A","B"], quality).compactMap { phone, grade in
      grade.map { phone + " " + $0.lowercased() }
    }
    return labels.isEmpty ? nil : labels.joined(separator: ", ")
  }
  var value: String {
    if label.hasSuffix("on backend") { return a ?? "—" }
    return "A   " + (a ?? "—") + "     B   " + (b ?? "—")
  }
}
struct Evidence: Sendable {
  var metrics = [Metric]()
  var variant: TestBuild?
  var sections = [SectionText]()
  var rows = [EventRow]()
  var anchors = [Anchor]()
  var identity = ""
  var builds = ""
  var versionLabel = ""
  var settings = ""
  var highlights = Highlights()
  var coverage = "unknown"
  var live = false
  var callCount: Int?
  var timingConflict = false
  struct Anchor: Decodable {
    let epoch: String
    let segment: Int
    let alignment: String?
    let ref: String
    let ptsMs: Double
    let scale, projectedMs: Double?
  }
  struct Metadata: Decodable {
    struct Source: Decodable {
      let source, epoch, sha256: String
      let build, os, mode: String?
    }
    let sources: [Source]
    let run: String
    struct Configuration: Decodable {
      let maximumMs: Int?
      let variant: TestBuild?
      let image: String?
      let probes: Bool?
    }
    let hashes: [String: String]?
    let revision, test, calls: Int?
    let live: Bool?
    let warnings: [String]?
    let analysisVersion, coverage: String?
    let configuration: Configuration?
  }
  struct Index: Decodable {
    struct Position: Decodable {
      struct Interval: Decodable {
        let low, high: Double
        let server: String
      }
      let ref: String
      let ambiguous: Bool
      let aligned: Interval?
    }
    let order: [Position]
    let performance: [Metric]?
    let sections: [SectionText]?
    let offsets: [Anchor]
  }
  static func sha(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
  @concurrent static func read(_ directory: URL, digest: String? = nil) async throws -> Evidence {
    func file(_ name: String, _ sha256: String? = nil) throws -> Data {
      guard !name.contains("/"), !name.hasPrefix(".") else {
        throw CocoaError(.fileReadCorruptFile)
      }
      let path = directory.appending(path: name)
      let info = try path.resourceValues(forKeys: [
        .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
      ])
      guard info.isRegularFile == true, info.isSymbolicLink != true,
        (info.fileSize ?? Int.max) <= 256_000_000
      else { throw CocoaError(.fileReadCorruptFile) }
      let bytes = try Data(contentsOf: path)
      guard sha256 == nil || sha(bytes) == sha256 else { throw CocoaError(.fileReadCorruptFile) }
      return bytes
    }
    var value = Evidence()
    let decoder = JSONDecoder()
    let meta = try decoder.decode(Metadata.self, from: file("manifest.json", digest))
    if let hashes = meta.hashes {
      guard hashes["analysis.json"] != nil, hashes.count <= 80 else {
        throw CocoaError(.fileReadCorruptFile)
      }
      for (name, expected) in hashes {
        try Task.checkCancellation()
        _ = try file(name, expected)
      }
    }
    guard meta.sources.count <= 64 else { throw CocoaError(.fileReadCorruptFile) }
    let analysis = try decoder.decode(
      Index.self, from: file("analysis.json", meta.hashes?["analysis.json"]))
    value.identity = meta.run
    value.metrics = analysis.performance ?? []
    value.variant = meta.configuration?.variant
    let number = meta.test.map { String($0) } ?? "offline"
    let revision = meta.revision.map { String($0) } ?? "legacy"
    value.versionLabel =
      "Test " + number + " · " + String(meta.run.prefix(8)) + " · revision " + revision
    let probes = meta.configuration?.probes.map { $0 ? "on" : "off" } ?? "unknown"
    let limit = meta.configuration?.maximumMs.map { String($0 / 60000) + " min" } ?? "unknown"
    value.settings =
      "Analysis " + (meta.analysisVersion ?? "legacy") + " · probes " + probes + " · limit " + limit
    if let build = value.variant {
      value.settings += " · " + build.label + " · " + String((meta.configuration?.image ?? "unknown").prefix(12))
    }
    value.coverage = meta.coverage ?? "unknown"
    value.live = meta.live == true
    value.callCount = meta.calls
    value.timingConflict = meta.warnings?.contains {
      $0.contains("contradictory ordering") || $0.contains("wall clock discontinuity")
    } == true
    value.builds = meta.sources.map {
      "\($0.source) · \($0.mode ?? "?") \($0.os ?? "?") · \($0.build?.prefix(12) ?? "unavailable")"
    }.sorted().joined(separator: "\n")
    value.anchors = analysis.offsets
    if let sections = analysis.sections {
      value.sections = sections
    } else {
      let summary = String(decoding: try file("summary.md"), as: UTF8.self)
      value.sections = [
        SectionText(title: "Earlier offline export", lines: summary.components(separatedBy: "\n"))
      ]
    }
    var rows = [String: EventRow]()
    var order = [String: Index.Position]()
    for position in analysis.order {
      guard order[position.ref] == nil else { throw CocoaError(.fileReadCorruptFile) }
      order[position.ref] = position
    }
    var total = 0
    for source in meta.sources {
      let data = try file(source.source + "-" + source.epoch + ".ndjson", source.sha256)
      total += data.count
      guard data.count <= 32_000_000, total < 64_000_000 else {
        throw CocoaError(.fileReadCorruptFile)
      }
      for line in data.split(separator: 10) {
        try Task.checkCancellation()
        guard let e = try JSONSerialization.jsonObject(with: line) as? [String: Any],
          let seq = e["seq"] as? Int, let ms = e["ms"] as? Double, let kind = e["kind"] as? String,
          e["source"] as? String == source.source, e["run"] as? String == meta.run,
          e["epoch"] as? String == source.epoch
        else { throw CocoaError(.fileReadCorruptFile) }
        let key = source.source + "/" + source.epoch.prefix(10) + "/" + String(seq)
        guard let position = order[key], rows[key] == nil else {
          throw CocoaError(.fileReadCorruptFile)
        }
        let aligned =
          position.aligned.map { "N/\($0.server.prefix(10)) · [\($0.low), \($0.high)] ms" }
          ?? "Unaligned"
        let req = (e["req"] ?? e["appliedRequest"]) as? String ?? ""
        let op =
          (e["op"] as? Int).map { source.source + "/" + source.epoch.prefix(10) + "/" + String($0) }
          ?? ""
        let reason = (e["termination"] ?? e["reason"]) as? String
        let granted = e["granted"] as? Bool
        rows[key] = EventRow(
          id: key, source: source.source, kind: kind, json: String(decoding: line, as: UTF8.self),
          call: e["call"] as? String ?? "", op: op, match: req, local: "+\(ms) ms",
          aligned: aligned,
          uncertain: position.ambiguous || position.aligned == nil
            || ["discarded", "failed", "transport", "reject", "stale"].contains(kind), ms: ms,
          epoch: source.epoch, wall: e["wall"] as? Double,
          moment: Moment.describe(kind, reason, granted, e["mark"] as? Int),
          granted: granted, ended: e["ended"] as? Bool == true, route: e["route"] as? String)
      }
    }
    value.rows = analysis.order.compactMap { rows[$0.ref] }
    guard value.rows.count == analysis.order.count else { throw CocoaError(.fileReadCorruptFile) }
    value.highlights = Highlights(rows: value.rows)
    return value
  }
}
struct ReportViewer: View {
  let folder: URL
  let run: Run?
  var rev: Revision?
  @Environment(Session.self) private var session
  @State private var report: Evidence?
  @State private var error = false
  @State private var trace = false
  @State private var technical = false
  @State private var showReview = false
  var body: some View {
    VStack {
      HStack {
        Picker("Read", selection: $trace) {
          Text("Summary").tag(false)
          Text("Timeline").tag(true)
        }.pickerStyle(.segmented).frame(width: 220)
        Spacer()
        Button("Show files", systemImage: "folder") { NSWorkspace.shared.open(folder) }
          .help("Open this report and the full event files in Finder.")
        Menu("Advanced") {
          Button("Full technical report…") { technical = true }.disabled(report == nil)
          if let rev {
            if run?.retired != true {
              Menu("Add evidence") {
                Button("Import observations or video timing…") { session.load("annotate") }
                ForEach(["A", "N", "B"], id: \.self) { s in
                  Button("Import \(EventRow.name(s)) crash or memory report…") {
                    session.load("os", ["source": s])
                  }
                }
              }
            }
            Divider()
            if rev.reviewed != true {
              Button("Confirm I checked the files for sharing…") { showReview = true }
            } else {
              Button("Preview files and Codex prompt…") { session.perform("handoff", ["revision": rev.id]) }
            }
          }
        }.fixedSize()
      }
      if let report {
        if trace {
          TimelineViewContent(report: report, run: run, rev: rev)
        } else {
          ReportOverview(report: report, run: run) { trace = true }
        }
      } else if error {
        ContentUnavailableView(
          "Cannot validate this revision", systemImage: "exclamationmark.triangle",
          description: Text("Check the manifest, hashes and event files."))
      } else {
        ProgressView("Checking evidence")
      }
    }
    .sheet(isPresented: $technical) {
      if let report { TechnicalReport(report: report) }
    }
    .alert(
      "Have you checked every file in this report for sharing?", isPresented: $showReview
    ) {
      Button("Cancel", role: .cancel) {}
      Button("Mark as checked") { session.perform("reviewed", ["revision": rev?.id ?? 0]) }
    } message: {
      Text("This saves a local checkmark and enables a preview. No files are sent and no AI analysis runs.")
    }
    .task(id: folder) {
      do { report = try await Evidence.read(folder, digest: rev?.digest) } catch {
        if !Task.isCancelled { self.error = true }
      }
    }
  }
}
struct TechnicalReport: View {
  let report: Evidence
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    VStack {
      HStack {
        Text("Technical report").font(.title2.bold())
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      List(report.sections.indices, id: \.self) { index in
        let section = report.sections[index]
        DisclosureGroup(section.title) {
          Text(section.lines.joined(separator: "\n")).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }.padding().frame(minWidth: 650, idealWidth: 800, minHeight: 450, idealHeight: 600)
  }
}
struct EvidenceTable: View {
  let report: Evidence
  let run: Run?
  let rev: Revision?
  @Environment(Session.self) private var state
  @State private var filter = ""
  @State private var source = ""
  @State private var call = ""
  @State private var operation = ""
  @State private var unresolved = false
  @State private var player: AVPlayer?
  var rows: [EventRow] {
    report.rows.filter { row in
      (source.isEmpty || row.source == source) && (call.isEmpty || row.call == call)
        && (operation.isEmpty || operation == row.op) && (!unresolved || row.uncertain)
        && (filter.isEmpty || row.json.localizedCaseInsensitiveContains(filter)
          || row.id.localizedCaseInsensitiveContains(filter))
    }
  }
  var body: some View {
    VStack {
      HStack {
        TextField("Find reference, request or event", text: $filter)
        Picker("Source", selection: $source) {
          Text("All").tag("")
          ForEach(["A", "N", "B"], id: \.self) { Text($0) }
        }.frame(width: 125)
        Toggle("Uncertain", isOn: $unresolved)
      }
      HStack {
        Picker("Call", selection: $call) {
          Text("All").tag("")
          ForEach(Set(report.rows.map(\.call)).sorted().filter { !$0.isEmpty }, id: \.self) {
            Text($0)
          }
        }
        Picker("Operation", selection: $operation) {
          Text("All").tag("")
          ForEach(Set(report.rows.map(\.op)).sorted().filter { !$0.isEmpty }, id: \.self) {
            Text($0)
          }
        }
      }
      if let run, let clips = run.clips, !clips.isEmpty {
        Menu("Open reviewed recording independently") {
          ForEach(clips, id: \.filename) { clip in
            Button("\(clip.epoch.prefix(10)) · segment \(clip.segment)") {
              player = AVPlayer(
                url: run.url.appending(path: "Reviewed recordings").appending(path: clip.filename))
              player?.isMuted = true
            }
          }
        }
      }
      if let player {
        VideoPlayer(player: player).frame(height: 220)
        Button("Close recording") {
          player.pause()
          self.player = nil
        }
      }
      List(rows) { row in
        DisclosureGroup {
          VStack(alignment: .leading) {
            Text(
              row.local + " · " + row.aligned + (row.uncertain ? " · check order or outcome" : ""))
            Text(row.json).font(.body.monospaced()).textSelection(.enabled)
            HStack {
              if !row.match.isEmpty {
                Button("Follow request") {
                  filter = row.match
                  source = ""
                  operation = ""
                  call = ""
                  unresolved = false
                }
              }
              if rev?.id == run?.latest?.id && run != nil && run?.retired != true {
                Menu("Observation") {
                  ForEach(
                    [
                      "heard", "silent", "micIndicatorOn", "micIndicatorOff", "systemUI", "gap",
                      "wifi", "cellular", "twoMicrophones", "emptyRoom", "accessRejected",
                      "accessAccepted",
                    ], id: \.self
                  ) { code in
                    Button(code) { state.perform("annotate", ["code": code, "ref": row.id]) }
                  }
                  if row.kind == "marker" {
                    Button("Link reviewed clip to segment…") { state.load("clip", ["ref": row.id]) }
                  }
                }
              }
              if let run {
                ForEach(run.clips ?? [], id: \.filename) { clip in
                  let anchors = report.anchors.filter {
                    $0.epoch == clip.epoch && $0.segment == clip.segment
                  }
                  if let a = anchors.first, let last = anchors.last, a.alignment == "supported",
                    let scale = a.scale, let origin = a.projectedMs, let end = last.projectedMs,
                    row.id.hasPrefix(row.source + "/" + clip.epoch.prefix(10) + "/"),
                    row.ms >= origin, row.ms <= end
                  {
                    Button("Inspect frame") {
                      player = AVPlayer(
                        url: run.url.appending(path: "Reviewed recordings").appending(
                          path: clip.filename))
                      player?.isMuted = true
                      player?.seek(
                        to: CMTime(
                          seconds: (a.ptsMs + (row.ms - origin) / scale) / 1000,
                          preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero)
                    }
                  }
                }
              }
            }
          }
        } label: {
          HStack(spacing: 12) {
            Text(ReportTime.clock(row.wall)).monospacedDigit().foregroundStyle(.secondary)
            Text(row.participant).frame(width: 76, alignment: .leading)
            Text(row.kind).fontWeight(.medium)
            if row.uncertain { Image(systemName: "questionmark.circle").help("Check order or outcome") }
            Spacer()
            Text(row.id).monospaced().foregroundStyle(.secondary)
          }.lineLimit(1)
        }
      }
    }
  }
}
