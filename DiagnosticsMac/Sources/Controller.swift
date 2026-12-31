import SwiftUI

@main struct DiagnosticsApp: App {
  @State private var session = Session()
  var body: some Scene {
    Window("SecureCom Diagnostics", id: "diagnostics") {
      Workspace().environment(session)
        .frame(minWidth: 910, minHeight: 620)
    }.defaultSize(width: 1180, height: 800)
  }
}

struct Workspace: View {
  @Environment(Session.self) private var state
  @State private var query = ""
  var body: some View {
    @Bindable var state = state
    NavigationSplitView {
      List(selection: $state.selection) {
        Section("Test history") {
          ForEach(
            state.library.runs.filter {
              query.isEmpty
                || "\($0.number) \($0.description) \($0.variant?.label ?? "") \($0.run)".localizedCaseInsensitiveContains(
                  query)
            }
          ) { run in
            VStack(alignment: .leading, spacing: 4) {
              Text(run.label).bold()
              if let build = run.variant { Text(build.label).foregroundStyle(.secondary) }
              Text(run.description.isEmpty ? run.mode.capitalized : run.description).lineLimit(2)
              Text("\(run.status) · \(Date(ms:run.start).formatted())")
              if let rev = run.latest { Text("\(rev.calls) \(rev.calls == 1 ? "call" : "calls") · revision \(rev.id)") }
            }.font(.callout).padding(.vertical, 4).tag(run.id)
          }
        }
      }
      .searchable(text: $query, prompt: "Test number or note")
      .navigationSplitViewColumnWidth(min: 225, ideal: 255)
      .safeAreaInset(edge: .bottom) {
        VStack {
          Button("New Test", systemImage: "plus") {
            state.selection = nil
            state.external = nil
          }.keyboardShortcut("n")
          Button("Open Offline Revision…") {
            if let url = state.selectFile(folder: true) {
              state.selection = nil
              state.external = url
            }
          }
        }.padding()
      }
    } detail: {
      if let run = state.selected {
        RunView(run: run).id(run.run)
      } else if let url = state.external {
        ReportViewer(folder: url, run: nil).id(url)
      } else {
        Setup()
      }
    }
    .task {
      while !Task.isCancelled {
        if !state.busy { await state.refresh() }
        try? await Task.sleep(for: .seconds(3))
      }
    }
    .safeAreaInset(edge: .bottom) {
      if let message = state.error {
        HStack {
          Label(message, systemImage: "exclamationmark.triangle")
          Spacer()
          Button("Dismiss") { state.error = nil }
        }.padding()
      }
    }
    .sheet(
      isPresented: Binding(get: { state.preview != nil }, set: { if !$0 { state.preview = nil } })
    ) {
      if let info = state.preview { Handoff(info: info) }
    }
  }
}

struct BackendButton: View {
  @Environment(Session.self) private var session
  @State private var requestedBoot: String?

  var body: some View {
    let library = session.library
    Group {
      if let progress = session.backendProgress {
        HStack {
          ProgressView().controlSize(.small)
          Text(progress)
        }
      } else if library.serviceMode != nil {
        Button("Stop Backend", systemImage: "stop.circle") {
          requestedBoot = library.serviceBoot
        }
        .disabled(!library.ready || library.serviceBoot == nil)
        .accessibilityIdentifier("stop-backend")
        .help("Shut down the call service started by Diagnostics.")
      } else {
        Button("Start Backend", systemImage: "play.circle") { session.startBackend() }
          .disabled(session.backendSelectionIssue != nil)
          .accessibilityIdentifier("start-backend")
          .help("Start call services without starting a test or opening either phone.")
      }
    }
    .buttonStyle(.bordered)
    .disabled(session.busy || library.pairs == nil)
    .confirmationDialog(
      library.serviceMode == "phone" ? "Stop the iPhone backend?" : "Stop the simulator backend?",
      isPresented: Binding(get: { requestedBoot != nil }, set: { if !$0 { requestedBoot = nil } }),
      titleVisibility: .visible, presenting: requestedBoot
    ) { boot in
      Button("Stop Backend", role: .destructive) { session.stopBackend(boot) }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text(
        "This can interrupt calls. Hang up first. An open test continues with its backend recording ended early."
      )
    }
  }
}

struct SimulatorBuildControls: View {
  @Environment(Session.self) private var session

  var body: some View {
    @Bindable var s = session
    if s.debugMode == .off {
      Picker("App on both phones", selection: $s.productionBuild) {
        ForEach(ProductionBuild.allCases, id: \.self) { build in
          Text(build.variant.label).tag(build)
        }
      }
      .pickerStyle(.segmented)
      .accessibilityIdentifier("test-build")
    } else {
      LabeledContent("App on both phones") {
        Text(TestBuild.developer.label)
        Button("Use \(s.productionBuild.variant.label)") { s.debugMode = .off }
          .accessibilityIdentifier("leave-debug")
      }
    }
    Text(detail).foregroundStyle(.secondary)
    if s.managesBuild {
      Text("Start Test closes any open SecureCom session and updates both apps in place. Enrollment stays on each simulator.")
        .font(.callout).foregroundStyle(.secondary)
    }
    DisclosureGroup("Advanced tools") {
      Picker("Developer Debug", selection: $s.debugMode) {
        ForEach(DebugMode.allCases, id: \.self) { mode in
          Text(mode.rawValue).tag(mode)
        }
      }
      .accessibilityIdentifier("developer-debug")
    }
  }

  private var detail: String {
    switch session.debugMode {
    case .off:
      session.externalOnly
        ? "Mac observations and backend events only. The app collects no phone logs or internal timings."
        : "Production interface with phone and backend logs during the test. Recording can affect timing."
    case .build:
      "Build Developer Debug for the on-device Logs screen, call trace and Mac performance samples."
    case .installed:
      "Use the installed Developer Debug apps without rebuilding or restarting them. Join open apps from Logs. Mac performance samples are off."
    }
  }
}

struct Setup: View {
  @State private var consent = false
  @Environment(Session.self) private var session
  var body: some View {
    @Bindable var s = session
    Form {
      Section("New test") {
        Picker("Environment", selection: $s.profile) {
          Text("Simulators").tag("simulator")
          Text("Signed iPhones").tag("phone")
        }.pickerStyle(.segmented)
        Text(
          s.profile == "simulator"
            ? "Choose two simulators. Start Test boots them if needed and opens each in Device Hub."
            : "Choose two physical iPhones paired with Xcode, each with the signed Debug app installed."
        )
        .foregroundStyle(.secondary)
        if s.supportsBuilds { SimulatorBuildControls() }
        if !s.pairs.isEmpty {
          Picker("Enrollment profile", selection: Binding(
            get: { s.chosenPair?.id ?? "" }, set: { s.selectPair($0) }
          )) {
            ForEach(s.pairs) { pair in Text(pair.name).tag(pair.id) }
            Text("Other simulators · default backend").tag("")
          }
          .accessibilityIdentifier("enrollment-profile")
          if let pair = s.chosenPair {
            if !s.pairAvailable {
              Text("A saved simulator is unavailable. Refresh devices before starting.")
                .foregroundStyle(.orange)
            } else if !s.first.isEmpty && !s.second.isEmpty {
              Text(s.first == pair.john ? "iPhone A · John     iPhone B · Mark" : "iPhone A · Mark     iPhone B · John")
                .foregroundStyle(.secondary)
            }
          }
        }
        TextField("Private description", text: $s.note, prompt: Text("Optional, kept on this Mac"))
        ForEach(["A", "B"], id: \.self) { label in
          let key = label == "A" ? s.first : s.second
          HStack {
            Picker("iPhone " + label, selection: Binding(
              get: { label == "A" ? s.first : s.second },
              set: { s.selectDevice($0, firstSlot: label == "A") }
            )) {
              Text("Unavailable · expect later").tag("")
              ForEach(s.devices) { d in
                Text("\(d.label) · \(d.id.prefix(6))").tag(d.id)
              }
            }
            if !key.isEmpty { Button("Check build") { s.check(key) } }
          }
          if let status = s.installationStatus(key) { Text(status).font(.caption) }
        }
        Button("Refresh devices") { Task { await s.discover() } }
        if s.profile == "simulator" && !s.arrangingAllowed {
          Button("Allow window placement and closing…") { DeviceHub.requestAccess() }
          Text("Windows open without permission. Allow SecureCom Diagnostics in Accessibility to arrange them side by side and close just this pair.").foregroundStyle(.secondary)
        }
      }
      Section("Call backend") {
        LabeledContent("Status", value: s.library.backendLabel)
        if s.library.ready && !s.backendMatches {
          Text("Hang up and click Stop Backend before starting the selected profile.")
        }
        if s.profile == "simulator" {
          LabeledContent("Local audio server") {
            Button(s.executable.isEmpty ? "Choose livekit-server…" : "Change livekit-server…") {
              if let url = s.selectFile() { s.executable = url.path }
            }
          }
          if !s.executable.isEmpty {
            Text(s.executable).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
          }
          LabeledContent("Approval address", value: s.approval)
          Text(
            "One local backend serves the selected pair. Switching profiles keeps both pairs enrolled. Stop any Terminal instance first."
          )
          .foregroundStyle(.secondary)
        } else {
          Picker("Mac interface", selection: $s.host) {
            Text("Select trusted network").tag("")
            ForEach(s.addresses.filter { $0 != "127.0.0.1" }, id: \.self) { Text($0).tag($0) }
          }
          .help("Choose the private interface used by this Mac for approvals and log collection.")
          TextField(
            "HTTPS approval address", text: $s.approval,
            prompt: Text("https://your-test-host:8788"))
          if let issue = s.backendSelectionIssue {
            Label(issue, systemImage: "info.circle")
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("phone-backend-guidance")
          } else {
            Text("Check this address against both phone builds. This Mac runs approvals and collects logs on the selected network.")
          }
          Text("Audio uses the provider in your private phones configuration.")
            .foregroundStyle(.secondary)
        }
        if let build = s.library.serviceBuild {
          LabeledContent("Backend build", value: String(build.prefix(16)))
            .help("Identifies the version of the backend code.")
        }
        Button("Show private configuration folder") {
          NSWorkspace.shared.open(URL(fileURLWithPath: s.library.root))
        }.disabled(s.library.root.isEmpty)
      }
      Section("Private collection") {
        if s.profile == "phone" {
          Text("Use Start Backend alone for enrollment. For a test, get both participants’ permission for backend logs first. Each phone must also approve its own log in SecureCom → Logs. Screenshots, video and profiling each require separate permission.")
        }
        LabeledContent(
          "Log destination",
          value: s.host.isEmpty ? "Choose a Mac address" : "https://\(s.host):18444")
        LabeledContent(
          "Free space on Mac",
          value: ByteCountFormatter.string(
            fromByteCount: Int64(s.library.available), countStyle: .file))
        Stepper("Maximum recording \(s.minutes) min", value: $s.minutes, in: 1...240)
        Toggle("Launch together", isOn: $s.together)
        Text(launchHelp).foregroundStyle(.secondary)
        if !s.externalOnly {
          Toggle("Include isolated timing probes", isOn: $s.probes)
          Text("Optional extra requests help compare clocks. Leave off for an ordinary call.")
            .foregroundStyle(.secondary)
        }
        Text(
          s.externalOnly ? "The Mac samples app resource use and known interface states. No phone log, audio, video or screen text is saved." :
          "During this test the Mac exchanges controls, health and timing data. Stop Test collects diagnostic logs here. Copies remain on the phones. No audio, video, credentials or automatic sharing."
        )
        if s.library.damaged > 0 { Text("\(s.library.damaged) library entries need recovery.") }
      }
    }
    .formStyle(.grouped).navigationTitle("New test")
    .safeAreaInset(edge: .bottom) {
      HStack(spacing: 12) {
        Text(s.library.backendLabel).foregroundStyle(.secondary)
        Spacer()
        BackendButton()
        Button("Start Test", systemImage: "record.circle") {
          if s.profile == "phone" { consent = true } else { s.start() }
        }
          .alert("Start a signed iPhone test?", isPresented: $consent) {
            Button("Cancel", role: .cancel) {}
            Button("Both participants consent") {
              if s.profile == "phone" { s.start(phoneConsent: true) }
            }
          } message: {
            Text("Confirm both phones are enrolled and both participants agree to backend event logging for this test. Keep the library on encrypted storage outside synced folders. Each phone approves transfer to https://\(s.host):18444 separately.")
          }
          .buttonStyle(.borderedProminent).accessibilityIdentifier("start-test")
          .disabled(
            s.busy || s.library.pairs == nil || (s.managesBuild && (s.first.isEmpty || s.second.isEmpty || s.library.variants != true)) || !s.pairAvailable || s.host.isEmpty || s.backendSelectionIssue != nil
              || (!s.first.isEmpty && s.first == s.second) || s.library.available < 256_000_000
              || (s.together && s.library.ready
                && (!s.backendMatches || s.library.serviceRecording == true))
          )
      }.controlSize(.large).padding().background(.bar)
    }
    .onChange(of: s.profile) { _, mode in
      s.first = ""
      s.second = ""
      s.devices = []
      s.host = mode == "phone" ? "" : "127.0.0.1"
      s.approval = mode == "phone" ? "" : s.simulatorAddress
    }
    .onChange(of: s.library.pairs) { _, _ in s.chooseInitialPair() }
    .task(id: s.profile) { await s.discover() }
  }

  private var launchHelp: String {
    if session.managesBuild {
      return session.together
        ? "Start the backend and open both apps in Device Hub. The Mac samples CPU, memory and known screen states."
        : "Prepare both apps now, then launch each participant separately."
    }
    if !session.together {
      return "Start Test opens a session. Choose when to launch or attach each participant."
    }
    if session.library.serviceRecording == true {
      return "The backend is already logging events for a test. Stop that test first or launch separately."
    }
    if session.library.ready && session.backendMatches {
      return
        "Start Test launches the selected apps and joins the running backend. Earlier activity is unavailable, so coverage will be partial."
    }
    return
      "Start Test starts the backend and opens the selected apps. On signed iPhones or already open apps, join from Logs on each phone."
  }
}

struct RunView: View {
  @Environment(Session.self) private var state
  let run: Run
  @State private var revision = 0
  @State private var tab = 0
  var body: some View {
    let selected =
      run.revisions.first { $0.revision == revision && $0.deleted != true } ?? run.latest
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        VStack(alignment: .leading) {
          Text(run.numberLabel).font(.title2.bold()).help(run.label)
          if let build = run.variant { Text(build.label).font(.headline) }
          Text(run.status + " · " + (run.mode == "simulator" ? "Simulators" : "Signed iPhones")
            + " · " + Date(ms: run.start).formatted()).foregroundStyle(.secondary)
            .help(run.destination)
        }
        Spacer()
        if state.busy { ProgressView().controlSize(.small) }
        if state.library.serviceMode == run.mode {
          BackendButton()
        }
        if run.stop == nil {
          Button("Mark", systemImage: "flag") { state.perform("mark") }
          Button("Stop Test", systemImage: "stop.fill") { state.perform("stop") }
            .buttonStyle(.borderedProminent).accessibilityIdentifier("stop-test")
        }
      }
      if run.stop == nil, run.simulators?.count == 2 {
        HStack {
          Text("Hang up first. Closing windows leaves simulators and the backend running.")
            .font(.caption).foregroundStyle(.secondary)
          Spacer()
          Button("Stop Test and Close Both Phones", systemImage: "macwindow.badge.minus") {
            state.perform("stop", ["closeWindows": true])
          }.accessibilityIdentifier("stop-close-phones")
        }
      }
      if let ids = run.simulators, ids.count == 2 {
        HStack {
          Button("Show Both Phones") { Task { await state.manageWindows(ids, close: false) } }
            .help("Reopen the two running simulators in Device Hub without starting a test.")
          if !state.arrangingAllowed {
            Button("Allow window placement and closing…") { DeviceHub.requestAccess() }
              .help("Optional macOS Accessibility access to arrange and close this pair of Device Hub windows.")
          } else if run.stop != nil && !state.library.runs.contains(where: {
            $0.stop == nil && !Set($0.simulators ?? []).isDisjoint(with: ids)
          }) {
            Button("Close Both Phones") { Task { await state.manageWindows(ids, close: true) } }
          }
        }
      }
      if selected?.live == true {
        Label("Call may still be active. Stop Test does not hang up.", systemImage: "mic.fill")
          .bold()
      }
      if let error = run.collectorError {
        Button("Collector \(error) · Retry") { state.perform("retry") }
      }
      if run.publishError == true {
        Text("Report unavailable. Check storage, retained inputs and annotations.")
      }
      Picker("View", selection: $tab) {
        Text("Participants").tag(0)
        if selected != nil {
          Text("Report").tag(1)
          Text("Compare").tag(2)
        }
        Text("Saved files").tag(3)
      }.pickerStyle(.segmented)
      if tab == 0 {
        Participants(run: run)
      } else if tab == 3 {
        Retention(run: run)
      } else if let selected {
        let revisions = run.revisions.filter { $0.deleted != true }
        if revisions.count > 1 {
          Picker("Report version", selection: $revision) {
            ForEach(revisions) { rev in
              Text("Version \(rev.id) · \(rev.coverage.capitalized)").tag(rev.id)
            }
          }
        }
        if tab == 1 {
          ReportViewer(folder: run.url.appending(path: selected.out), run: run, rev: selected).id(
            selected.id)
        } else {
          Comparison(run: run, rev: selected)
        }
      }
    }.padding().disabled(state.busy)
      .onAppear {
        revision = run.latest?.revision ?? 0
        tab = revision > 0 ? 1 : 0
      }
      .onChange(of: run.latest?.revision) { _, n in
        revision = n ?? 0
        tab = n == nil ? 0 : 1
      }
  }
}

struct Participants: View {
  let run: Run
  @Environment(Session.self) private var state
  var body: some View {
    Form {
      if run.stop == nil {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
          Text(
            "Elapsed \(Int(ctx.date.timeIntervalSince(Date(ms:run.start)))) s · maximum until \(Date(ms:run.until).formatted())"
          )
        }
      }
      Section("What gets logged") {
        Text(run.label + " · " + run.destination).textSelection(.enabled).foregroundStyle(.secondary)
        Text("Enroll before starting a test. On signed iPhones, open Logs and approve this test on each phone. Logs exclude setup codes, audio and video.")
        if run.stop == nil && run.variant == .optimizedDeveloper {
          Text("This build is retired. Stop the test to collect existing logs, then select a supported build for a new test.")
        } else if run.stop == nil {
          Text("Use Stop Test on the Mac to collect logs automatically. Calls and the backend keep running.")
        } else if run.retired == true {
          Text(run.deletionPending == true ? "Original log deletion is unconfirmed. Retry in storage management." : "Private inputs were removed. Verification below refers to the original collection.")
        } else if run.launches.contains(where: { $0.withheld == true && $0.receipt == nil && $0.failed != true }) {
          Text("Stopping on a phone or reaching its time limit can keep its log local. To collect a saved copy, authorize recovery below, then approve the transfer in Logs on that phone.")
        }
      }
      ForEach(["A", "N", "B"], id: \.self) { source in
        Section(source == "N" ? "Backend" : "iPhone " + source) {
          let visits = run.launches.filter { $0.source == source }
          if visits.isEmpty { Text("No startup recorded") }
          ForEach(visits) { l in
            Text(l.state(run.stop != nil)).font(.headline)
            if visits.count > 1 { Text("Requested \(Date(ms: l.at).formatted())") }
            if let error = l.error {
              let message = error == "install-debug"
                ? "Install Developer Debug from Xcode on this device."
                : error.replacingOccurrences(of: "-", with: " ").capitalized
              Label(message, systemImage: "exclamationmark.triangle")
            }
            if run.canLaunch, l.awaitingJoin {
              Text("In SecureCom, review the invitation in Logs and join the test.")
                .foregroundStyle(.orange)
            }
            if let n = l.drops, n > 0 { Text("\(n) events lost") }
            if let n = l.seq, n >= 27000, l.receipt == nil, run.stop == nil {
              Text("\(max(0,30000-n)) events remaining at last contact").foregroundStyle(.orange)
            }
            DisclosureGroup("Technical details") {
              Text("Log ID \(l.epoch?.prefix(10) ?? "unknown") · Build \(l.build?.prefix(12) ?? "unknown")")
              Text("Last contact \(l.contact.map { Date(ms: $0).formatted() } ?? "unknown")")
              if let r = l.receipt {
                Text("\(r.count) events · \(r.bytes) bytes · Last sequence \(r.seq)"
                     + (r.loss ? " · Loss detected" : ""))
              } else if let n = l.seq {
                Text("\(max(0,30000-n)) events remaining at last contact")
              }
            }
            if !l.needsDebugInstallation, l.external != true, l.receipt == nil, run.stop != nil, run.retired != true {
              HStack {
                Button("Authorize recovery") { state.perform("recover", ["launch": l.launch]) }
                Button("Import saved log…") { state.load("import", ["launch": l.launch]) }
              }
            }
          }
          if run.canLaunch, run.unassigned?.contains(source) == true {
            Menu("Assign " + source) {
              ForEach(state.devices) { device in
                Button(device.name + " · " + device.status) {
                  state.perform("assign", ["key": device.id, "source": source])
                }
              }
            }
            Button("Refresh devices") {
              state.profile = run.mode
              Task { await state.discover() }
            }
          } else if run.canLaunch && source == "N" {
            if !state.library.ready {
              Button("Start Backend and Log Events") { state.perform("launch", ["source": "N"]) }
            } else if state.library.serviceMode != run.mode
              || (run.mode == "simulator" && (run.enrollment ?? "default") != (state.library.serviceEnrollment ?? "default")) {
              Text("A different profile is running. Stop its backend before attaching.")
            } else if state.library.serviceRecording != true {
              Button("Attach Backend") { state.perform("launch", ["source": "N", "attach": true]) }
            }
          } else if run.canLaunch {
            HStack {
              Button("Launch " + source) { state.perform("launch", ["source": source]) }
              if run.variant == nil {
                Button("Attach " + source) {
                  state.perform("launch", ["source": source, "attach": true])
                }
              } else if run.variant != .standard, visits.last?.build != nil {
                Button("Reopen and recover interrupted log") {
                  state.perform("launch", ["source": source, "recoverInterrupted": true])
                }
              }
            }
          }
        }
      }
      ControlHistory(run: run)
      DisclosureGroup("Test capacity") {
        Text("\(64_000_000-run.bytes-1) input bytes remaining · \(64-run.launches.count) launch slots")
      }
    }.formStyle(.grouped)
  }
}
#Preview("New test") { Setup().environment(Session()).frame(width: 780, height: 760) }
