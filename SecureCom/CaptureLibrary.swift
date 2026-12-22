#if DEBUG || SC_CAPTURE
  import SwiftUI

  extension Diagnostics {
    var loggingTitle: String {
      if failed { return "Log could not be saved" }
      if closing || finished { return "Logging stopped" }
      return ready ? "Logging app events · \(source)" : "Starting log · \(source)"
    }

    var loggingDetail: String {
      if failed { return "The phone copy may be incomplete." }
      if !finished {
        if closing { return "Saving on this phone…" }
        if connection.hasPrefix("Offline") { return "Mac offline · Saving on this phone" }
        return "No audio or video"
      }
      if invitation == nil { return "Saved on this phone" }
      switch connection {
      case "Kept locally": return "Saved on this phone only"
      case "Transfer cancelled": return "Transfer cancelled · Some data may have reached the Mac"
      case "Transferring": return "Sending log to Mac…"
      case "Recovery pending": return "Saved here · Mac transfer unconfirmed"
      default:
        return connection.hasPrefix("Verified") ? "Verified on Mac" : "Waiting to send to Mac…"
      }
    }
  }

  struct CaptureStatus: View {
    let log: Diagnostics
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
      let layout = size >= .xxLarge
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
        : AnyLayout(HStackLayout(spacing: 12))
      layout {
        VStack(alignment: .leading, spacing: 2) {
          Text(log.loggingTitle).font(.headline).accessibilityAddTraits(.isHeader)
          Text(log.loggingDetail).font(.subheadline).foregroundStyle(.secondary)
            .accessibilityIdentifier("capture-result")
          if log.mark > 0 && !log.closing && !log.finished {
            Text("Last marker \(log.source)\(log.mark)").font(.subheadline.monospacedDigit())
          }
          if log.drops > 0 {
            Label("\(log.drops) events lost", systemImage: "exclamationmark.triangle").foregroundStyle(CallStyle.destructive)
          }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        if !log.finished && !log.closing {
          Button { log.nextMarker() } label: {
            Text("Add marker").fixedSize(horizontal: false, vertical: true)
          }
          .buttonStyle(.bordered).controlSize(.large)
          .accessibilityHint("Adds a timestamp to this phone’s log.")
          .accessibilityIdentifier("capture-mark")
        }
      }
    }
  }

  struct CaptureLibrary: View {
    let enrolledServer: URL?
    @Environment(\.dismiss) private var dismiss
    @State private var invitations = [CollectionTicket]()
    @State private var runs = [String]()
    @State private var message = ""
    @State private var deletion: String?
    @State private var stopping: Diagnostics?
    private let registry = Diagnostics.registry

    var body: some View {
      NavigationStack {
        List {
          if let log = registry.active {
            Section {
              VStack(alignment: .leading, spacing: 4) {
                Text(log.loggingTitle).font(.headline)
                Text(log.loggingDetail)
                Text("iPhone \(log.source) · Test ID \(log.run.prefix(8))").foregroundStyle(.secondary)
              }
              if log.drops > 0 { Label("\(log.drops) events lost", systemImage: "exclamationmark.triangle").foregroundStyle(CallStyle.destructive) }
              if log.canStop {
                if log.invitation != nil {
                  Text("Stop here to cancel automatic transfer. Data already sent to the Mac cannot be recalled.")
                }
                Button(log.closing ? "Cancel log transfer" : "Stop logging on this phone…", role: .destructive) {
                  if log.closing { log.stop() } else { stopping = log }
                }
                  .accessibilityIdentifier("capture-stop")
              }
              DisclosureGroup("Log details") {
                if let ticket = log.invitation {
                  Text(ticket.destination.absoluteString)
                  if !log.finished { Text("Time limit: \(ticket.deadline.formatted())") }
                  Text(log.connection)
                }
                Text("\(log.sequence) events at last update")
                if !log.finished {
                  Text("\(max(0, 30000-log.sequence)) events remaining at last update")
                }
              }
            }
          }
          if let enrolledServer, let manual = registry.manual {
            Section("Local recording · \(manual.source) · \(manual.run.prefix(8))") {
              Text("Log call timing, approval outcomes, device and network events on this phone until you stop or quit. No automatic transfer, audio or video.")
              Button("Allow local logging for this run") { registry.startManual(server: enrolledServer) }
                .disabled(registry.active?.finished == false || !registry.recovering.isEmpty)
            }
          }
          Section("Private Mac invitations") {
            if enrolledServer == nil {
              Text("Logging is off during setup. Finish enrollment before joining a test.")
                .accessibilityIdentifier("capture-setup-off")
            } else {
              VStack(alignment: .leading, spacing: 8) {
                Text("Joining records call timing, approval outcomes, device and network events. No audio or video.")
                Text("Stop Test on the Mac sends this log to the Mac and keeps a phone copy.")
                Text("To keep the log here, stop logging on this phone before the Mac stops the test. Your call continues.")
                Text("Screenshots, video and profiling require separate permission.").font(.subheadline)
              }.fixedSize(horizontal: false, vertical: true)
            }
            ForEach(registry.recoveryTransfers.keys.sorted(), id: \.self) { run in
              Button("Cancel transfer · \(run.prefix(8))") { registry.recoveryTransfers[run]?.cancel() }
                .disabled(registry.recoveryTransfers[run]?.isPending != true)
            }
            ForEach(invitations, id: \.launch) { t in
              VStack(alignment: .leading) {
                Text("\(t.source) · \(t.run.prefix(8)) · \(t.epoch.prefix(8))")
                Text(t.destination.absoluteString)
                  .fixedSize(horizontal: false, vertical: true)
                  .accessibilityLabel("Mac destination")
                  .accessibilityValue(t.destination.absoluteString)
                if t.approval != enrolledServer {
                  Text("Requires enrollment with the matching approval server.")
                } else if t.recovery {
                  Button("Allow transfer of this file") { recover(t) }
                    .accessibilityHint("Sends this saved phone log to the Mac shown above.")
                    .disabled(
                      registry.recovering.contains(t.run)
                        || (registry.active?.run == t.run && registry.active?.finished != true))
                } else {
                  Text("Until \(t.deadline.formatted())")
                  if t.probes { Text("Includes extra timing requests to your approval server.") }
                  Button(t.probes ? "Join test with timing probes" : "Join test now") {
                    guard let enrolledServer, registry.active?.finished != false,
                          registry.recovering.isEmpty,
                          let log = Diagnostics.join(t, server: enrolledServer, attached: true)
                    else { message = "Invitation unavailable. Request a fresh invitation."; refresh(); return }
                    registry.active = log
                    message = ""
                    refresh()
                  }
                  .accessibilityIdentifier("capture-join")
                  .disabled(registry.active?.finished == false || !registry.recovering.isEmpty)
                }
              }
            }
            Button("Check for invitations") { refresh() }
            if !message.isEmpty {
              Label(message, systemImage: "info.circle").fixedSize(horizontal: false, vertical: true)
            }
          }
          Section("Saved on this phone") {
            Text("Review phone copies 7 days after verified collection. Keep interrupted and uncollected logs until recovery or explicit deletion. Check each phone separately.")
            if runs.isEmpty { Text("No phone copies") }
            ForEach(runs, id: \.self) { run in
              VStack(alignment: .leading, spacing: 6) {
                Text("Test ID \(run.prefix(8))").font(.headline)
                if registry.active?.run == run { Text("Current test").foregroundStyle(.secondary) }
                if let date = try? Diagnostics.folder(for: run)
                  .resourceValues(forKeys: [.creationDateKey]).creationDate {
                  Text(date.formatted()).foregroundStyle(.secondary)
                }
                Button("Delete phone copy…", role: .destructive) { deletion = run }
                  .frame(minHeight: 44)
                  .accessibilityIdentifier("delete-phone-\(run)")
                  .disabled(!canDelete(run))
              }
              .buttonStyle(.borderless)
            }
          }
        }
        .navigationTitle("Diagnostic logs")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("Done") { dismiss() } }
        .onAppear { refresh() }
        .onChange(of: registry.active?.finished) { refresh() }
        .alert(
          "Stop logging on this phone?", isPresented: Binding(
            get: { stopping != nil }, set: { if !$0 { stopping = nil } }),
          presenting: stopping
        ) { log in
          Button("Cancel", role: .cancel) {}
          Button("Stop and keep on this phone", role: .destructive) {
            guard registry.active === log else { return }
            log.stop()
          }
        } message: { log in
          Text(log.invitation == nil
            ? "The log stays on this phone. Your call continues."
            : "Cancels pending transfer. Data already sent cannot be recalled. Your call and the rest of the test will continue.")
        }
        .alert(
          "Delete the phone copy of test \(deletion?.prefix(8) ?? "")?",
          isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
          presenting: deletion
        ) { run in
          Button("Cancel", role: .cancel) {}
          Button("Delete from this phone", role: .destructive) {
            guard canDelete(run) else { return }
            registry.recovering.insert(run)
            Task {
              defer { registry.recovering.remove(run) }
              do {
                try await Diagnostics.erase(Diagnostics.folder(for: run))
                if registry.active?.run == run { registry.active = nil }
                message = "Deleted from this phone."
                refresh()
              } catch { message = "Could not delete this copy." }
            }
          }
        } message: { _ in
          Text("This permanently removes all logs for this test on this phone. This may be the only copy. Files on the Mac and the other phone are unaffected.")
        }
      }
    }

    private func canDelete(_ run: String) -> Bool {
      !registry.recovering.contains(run)
        && (registry.active?.run != run || registry.active?.finished == true)
    }

    private func refresh() {
      invitations = CollectionTicket.pending()
      runs =
        (try? FileManager.default.contentsOfDirectory(
          atPath: URL.applicationSupportDirectory.appending(path: "Diagnostics").path))?
        .filter { $0.scHex() }.sorted() ?? []
      if let current = registry.active?.run, let index = runs.firstIndex(of: current) {
        runs.insert(runs.remove(at: index), at: 0)
      }
    }

    private func recover(_ t: CollectionTicket) {
      guard t.recovery, t.valid, t.approval == enrolledServer, !registry.recovering.contains(t.run),
            registry.active?.run != t.run || registry.active?.finished == true,
            let command = t.command, (try? t.consume()) != nil
      else { return }
      registry.recovering.insert(t.run)
      if registry.active?.epoch == t.epoch { registry.active?.connection = "Transferring" }
      message = "Transferring retained file"
      let consent = TransferConsent()
      registry.recoveryTransfers[t.run] = consent
      consent.recoveryTask = Task {
        message = await Diagnostics.upload(t, command: command, consent: consent)
        registry.recoveryTransfers[t.run] = nil
        if registry.active?.epoch == t.epoch { registry.active?.connection = message }
        registry.recovering.remove(t.run)
        refresh()
      }
    }
  }
#endif
