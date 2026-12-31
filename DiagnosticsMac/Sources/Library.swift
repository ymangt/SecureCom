import AppKit
import SwiftUI

// Saved runs and reports keep their original wire identifiers, including retired builds.
// Only ProductionBuild and DebugMode can be selected for a new simulator test.
enum TestBuild: String, Codable {
  case developer, instrumented, standard, optimizedDeveloper
  var label: String {
    switch self {
    case .developer: "Developer Debug"
    case .instrumented: "Production with Diagnostics"
    case .standard: "Production"
    case .optimizedDeveloper: "Optimized Developer (retired)"
    }
  }
}

enum ProductionBuild: String, CaseIterable {
  case standard, instrumented
  var variant: TestBuild { self == .standard ? .standard : .instrumented }
}

enum DebugMode: String, CaseIterable {
  case off = "Off"
  case build = "Build and install"
  case installed = "Use installed apps"
}

struct Device: Decodable, Identifiable {
  let id, name, status: String
  let os: String?
  var label: String { name + (os.map { " · iOS " + $0 } ?? "") + " · " + status }
}
struct SimulatorPair: Decodable, Identifiable, Equatable {
  let id, name, john, mark: String
  func contains(_ key: String) -> Bool { key == john || key == mark }
}
struct Discovery: Decodable {
  let devices: [Device]
  let addresses: [String]
}
struct Visit: Decodable, Identifiable {
  let launch, source, collection: String
  let epoch, build, error, deletion: String?
  let at: Double
  let ack, contact, exit, expires: Double?
  let drops, seq: Int?
  let receipt: Receipt?
  let failed, withheld, attach: Bool?
  let external, interrupted: Bool?
  var id: String { launch }
  var label: String { source == "N" ? "Backend" : "iPhone " + source }
  var needsDebugInstallation: Bool { error == "install-debug" && contact == nil && receipt == nil }
  var awaitingJoin: Bool {
    // A reserved attachment can fail the build check before the Mac issues an invitation.
    guard let expires, Date(ms: expires) > .now else { return false }
    return source != "N" && attach == true && contact == nil && error == nil && collection == "waiting"
  }
  struct Receipt: Decodable {
    let bytes, count, seq: Int
    let clean, loss: Bool
    let at: Double?
  }
  func state(_ stopped: Bool) -> String {
    if external == true { return "Production · Mac observations only" }
    if needsDebugInstallation { return "App logging did not start" }
    if interrupted == true { return "Interrupted · Partial log recovered on Mac" }
    if collection == "conflict" { return "Conflicting log copies · Review needed" }
    if collection == "altered" { return "Mac copy missing or changed" }
    if failed == true { return "Could not finish writing the log" }
    if let receipt {
      if !receipt.clean { return "Verified on Mac · Log ended unexpectedly" }
      if receipt.loss { return "Verified on Mac · Some events are missing" }
      return "Log verified on Mac"
    }
    if collection == "transferring" { return "Transfer started · Waiting for verification" }
    if collection == "withheld" && ack != nil {
      return "Transfer cancelled · No verified Mac copy"
    }
    if collection == "withheld" || (withheld == true && collection == "waiting") {
      return "Logging stopped on the phone · Log not sent to Mac"
    }
    if exit != nil { return label + " stopped · Log not verified" }
    if collection == "recovery pending" { return "Log not verified · Recovery may be needed" }
    if ack != nil { return "Stop confirmed · Waiting for the log" }
    if stopped { return "Stop requested · Logging status unknown" }
    guard let contact else { return "Waiting for logging to start" }
    if Date.now.timeIntervalSince(Date(ms: contact)) > 20 {
      return "Lost contact · Logging status unknown"
    }
    return source == "N" ? "Logging backend events" : "Logging app events"
  }
}
extension Date {
  init(ms: Double) { self.init(timeIntervalSince1970: ms / 1000) }
}
struct Revision: Decodable, Identifiable {
  let revision, calls: Int
  let out, coverage, digest: String
  let live: Bool
  let reviewed, deleted, ai: Bool?
  let at: Double?
  var id: Int { revision }
}
struct Clip: Decodable {
  let filename, epoch: String
  let reviewedAt: Double?
  let segment: Int
}
struct HistoryEntry: Decodable {
  let event: String
  let at: Double
  let launch: String?
}
struct Run: Decodable, Identifiable {
  let run, description, mode, destination, path: String
  let start, until: Double
  let stop: Double?
  let number, bytes: Int
  let launches: [Visit]
  let unassigned, simulators: [String]?
  let enrollment: String?
  let variant: TestBuild?
  let revisions: [Revision]
  let history: [HistoryEntry]
  let collectorError: String?
  let publishError, retired, deletionPending: Bool?
  let clips: [Clip]?
  var id: String { run }
  var label: String { "Test " + String(format: "%04d", number) + " · " + run.prefix(8) }
  var url: URL { URL(fileURLWithPath: path) }
  var canLaunch: Bool { stop == nil && retired != true && variant != .optimizedDeveloper }
  var latest: Revision? { revisions.last { $0.deleted != true } }
  var status: String {
    latest?.coverage.capitalized ?? (stop == nil ? "Test in progress" : "Collecting logs")
  }
}
struct Library: Decodable {
  var runs = [Run]()
  var available = 0
  var ready = false
  var serviceBuild, serviceBoot, serviceMode, serviceHost, serviceApproval, serviceMedia: String?
  var pairs: [SimulatorPair]?
  var serviceEnrollment: String?
  var servicePort: Int?
  var terminalBackend, serviceRecording, deviceHub, variants: Bool?
  var backendLabel: String {
    guard let serviceMode else { return "Backend stopped" }
    let pair = pairs?.first { $0.id == serviceEnrollment }
    let name = serviceMode == "phone" ? "iPhone" : (pair?.name ?? "Simulator")
    return name + (ready ? " backend running" : " backend unavailable")
  }
  var damaged = 0
  var root = ""
}
struct ResultMessage: Decodable {
  let run, error, build, version, prompt, path: String?
  let names: [String]?
  let running, debug: Bool?
}
enum InstallationCheck {
  case installed(ResultMessage)
  case unavailable
}
enum Bridge {
  static let helper =
    Bundle.main.url(
      forResource: "controller", withExtension: "mjs", subdirectory: "DiagnosticsCollector")
    ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appending(path: "DiagnosticsCollector/controller.mjs")
  @concurrent static func request(_ data: Data) async throws -> Data {
    let task = Process()
    let input = Pipe()
    let output = Pipe()
    // The packaged launcher and the development checkout use the same pinned runtime.
    let root = helper.deletingLastPathComponent().deletingLastPathComponent()
    let executable: URL
    if let path = Bundle.main.url(forResource: "node-path", withExtension: "txt") {
      executable = URL(fileURLWithPath: try String(contentsOf: path, encoding: .utf8))
    } else {
      let version = try String(contentsOf: root.appending(path: ".node-version"), encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      executable = root.appending(path: "build/Toolchain/node-\(version)/bin/node")
    }
    task.executableURL = executable
    task.arguments = [helper.path]
    task.standardInput = input
    task.standardOutput = output
    task.standardError = FileHandle.nullDevice
    try task.run()
    try input.fileHandleForWriting.write(contentsOf: data)
    try input.fileHandleForWriting.close()
    let result = try output.fileHandleForReading.readToEnd()
    task.waitUntilExit()
    guard task.terminationStatus == 0, let result else {
      throw CocoaError(.executableRuntimeMismatch)
    }
    return result
  }
}

@MainActor @Observable final class Session {
  var library = Library()
  var selection: String?
  var devices = [Device]()
  var addresses = [String]()
  var error: String?
  var busy = false
  var arrangingAllowed = DeviceHub.permitted
  var preview: ResultMessage?
  var previous: URL?
  var external: URL?
  var comparison: URL?
  var selected: Run? { library.runs.first { $0.id == selection } }
  var profile = "simulator"
  var host = "127.0.0.1"
  var first = ""
  var second = ""
  var note = ""
  var productionBuild = ProductionBuild.instrumented
  var debugMode = DebugMode.off
  var supportsBuilds: Bool { profile == "simulator" && simulatorPorts.approval == 8787 }
  var variant: TestBuild? {
    guard supportsBuilds else { return nil }
    switch debugMode {
    case .off: return productionBuild.variant
    case .build: return .developer
    case .installed: return nil
    }
  }
  var managesBuild: Bool { variant != nil }
  var externalOnly: Bool { variant == .standard }
  var pairs: [SimulatorPair] {
    profile == "simulator" && simulatorPorts.approval == 8787 ? (library.pairs ?? []) : []
  }
  var chosenPair: SimulatorPair? {
    pairs.first { $0.contains(first) || $0.contains(second) }
  }
  var enrollment: String { chosenPair?.id ?? "default" }
  var pairAvailable: Bool {
    guard let pair = chosenPair else { return true }
    return [first, second].allSatisfy { key in
      key.isEmpty || (pair.contains(key) && devices.contains { $0.id == key })
    }
  }
  func selectPair(_ id: String) {
    let pair = pairs.first { $0.id == id }
    first = pair?.john ?? ""
    second = pair?.mark ?? ""
  }
  func selectDevice(_ key: String, firstSlot: Bool) {
    if let pair = pairs.first(where: { $0.contains(key) }), chosenPair != pair {
      // Preserve the chosen slot when switching via an individual picker.
      let peer = key == pair.john ? pair.mark : pair.john
      first = firstSlot ? key : peer
      second = firstSlot ? peer : key
    } else {
      if !key.isEmpty && chosenPair?.contains(key) == false { selectPair("") }
      if firstSlot { first = key } else { second = key }
    }
  }
  func chooseInitialPair() {
    guard first.isEmpty, second.isEmpty, !devices.isEmpty,
      let pair = pairs.first(where: { $0.id == library.serviceEnrollment }) ?? pairs.first,
      [pair.john, pair.mark].allSatisfy({ id in devices.contains { $0.id == id } })
    else { return }
    selectPair(pair.id)
  }
  let simulatorPorts: (approval: Int, media: Int, udp: Int)
  private let presentSimulatorWindows: Bool
  var simulatorAddress: String { "http://127.0.0.1:\(simulatorPorts.approval)" }
  var approval: String

  init(simulatorPorts: (Int, Int, Int) = (8787, 7880, 7882), presentSimulatorWindows: Bool = true) {
    self.simulatorPorts = simulatorPorts
    self.presentSimulatorWindows = presentSimulatorWindows
    self.approval = "http://127.0.0.1:\(simulatorPorts.0)"
  }
  // A local development build can use the existing server without copying any service state.
  var executable: String = {
    let build = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
    let root = build.deletingLastPathComponent()
    let path = root.appending(path: "Backend/private/bin/livekit-server").path
    guard build.lastPathComponent == "build",
      FileManager.default.fileExists(atPath: root.appending(path: "SecureCom.xcodeproj").path),
      FileManager.default.isExecutableFile(atPath: path)
    else { return "" }
    return path
  }()
  var backendProgress: String?
  private var refreshID = 0
  var minutes = 30
  var together = true
  var probes = false
  var checked = [String: InstallationCheck]()

  func invoke<T: Decodable>(_ input: [String: Any], as type: T.Type) async throws -> T {
    let bytes = try await Bridge.request(JSONSerialization.data(withJSONObject: input))
    if let issue = try JSONDecoder().decode(ResultMessage.self, from: bytes).error {
      error =
        switch issue {
        case "observer-policy":
          "Rebuild Diagnostics to disable the screen observer or verify its current executable."
        case "backend-build-mismatch":
          "Backend versions differ. Finish any active call, stop the old backend and rebuild Diagnostics."
        case "controller-build-mismatch":
          "An older Diagnostics helper is running. Finish active tests, then restart the helper before starting a new test."
        case "invalid-variant": "This app build is unavailable. Choose a supported build for a new test."
        case "install-debug": "Install Developer Debug from Xcode on the selected device."
        case "variant-build": "Xcode could not build the selected app. Check build/SimulatorBuild in your project."
        case "install-first": "Both simulators need an existing SecureCom installation. Check your selected pair."
        case "install-mismatch": "Could not verify both installations. Retry before starting."
        case "finish-call": "Finish the current call and test before changing apps. Restart an older backend first."
        case "port-busy":
          "A backend port is busy. If you started SecureCom in Terminal, hang up and press Control-C there before starting it here."
        case "project-backend-missing":
          "Cannot find the project backend or its dependencies. Run npm ci --prefix Backend and rebuild Diagnostics from your SecureCom checkout."
        case "select-livekit-server": "Choose the livekit-server executable under Call backend."
        case "private-phone-address":
          "Choose an assigned private IPv4 address for this Mac."
        case "configure-phone-service":
          "Check deployment.json, livekit.json, HTTPS files and owner-only permissions in the private phones folder. Match the Mac address and approval origin."
        case "approval-origin":
          "Enter the HTTPS approval address with its port and no trailing slash."
        case "backend-changed": "The backend changed. Check its current status before stopping it."
        case "backend-already-recording":
          "The backend is recording another test. Stop that test first."
        case "wrong-enrollment", "invalid-enrollment":
          "Choose two simulators that belong to the same enrollment profile."
        case "different-backend-running":
          "Hang up and stop the current backend before switching profiles or environments."
        case "shutdown-unconfirmed":
          "Backend shutdown could not be confirmed. Check service status and room cleanup."
        case "backend-unavailable":
          "The backend could not start. Check the service configuration and available ports."
        default: issue.replacingOccurrences(of: "-", with: " ")
        }
      throw CancellationError()
    }
    return try JSONDecoder().decode(type, from: bytes)
  }
  func refresh() async {
    refreshID += 1
    let requested = refreshID
    do {
      let updated = try await invoke(["action": "status"], as: Library.self)
      guard requested == refreshID else { return }
      library = updated
      arrangingAllowed = DeviceHub.permitted
      if updated.pairs == nil {
        error =
          "An older Diagnostics helper is active. Finish any tests, quit Diagnostics and restart the Mac to update the helper."
      }
    } catch is CancellationError {} catch {
      self.error =
        "Cannot reach the local helper. Run bash scripts/install-node.sh in the project and check the private library."
    }
  }
  func discover() async {
    do {
      let mode = profile
      let discovery = try await invoke(["action": "devices", "mode": mode], as: Discovery.self)
      guard profile == mode else { return }
      devices = discovery.devices
      addresses = discovery.addresses
      chooseInitialPair()
    } catch { self.error = "Xcode discovery unavailable. Check the selected toolchain." }
  }
  func check(_ key: String) {
    let mode = profile
    Task {
      do {
        let result = try await invoke(
          ["action": "check", "mode": mode, "key": key], as: ResultMessage.self)
        checked[key] = .installed(result)
      } catch { checked[key] = .unavailable }
    }
  }

  func installationStatus(_ key: String) -> String? {
    guard let result = checked[key] else { return nil }
    guard case .installed(let app) = result else { return "Check installation and trust" }
    if profile == "simulator", !managesBuild, app.debug != true {
      return supportsBuilds
        ? "Developer Debug required. Choose Build and install in Advanced tools."
        : "Install Developer Debug from Xcode on this simulator."
    }
    let action = app.running == true ? (managesBuild ? "Open · will restart" : "Open · use attach") : "Ready to launch"
    return action + " · " + (app.build.map { String($0.prefix(12)) } ?? app.version ?? "verify at join")
  }
  var backendPort: Int { profile == "phone" ? (URL(string: approval)?.port ?? 8788) : simulatorPorts.approval }
  // Form guidance only. The backend still validates the private deployment.
  var backendSelectionIssue: String? {
    if profile == "phone" {
      guard !host.isEmpty, host != "127.0.0.1", addresses.contains(host) else {
        return "Select the Mac’s private address from deployment.json. Refresh devices if the address is missing."
      }
      guard let url = URLComponents(string: approval), url.scheme == "https",
            url.host?.isEmpty == false, url.user == nil, url.password == nil,
            url.query == nil, url.fragment == nil, url.path.isEmpty || url.path == "/" else {
        return "Enter the HTTPS approval address configured in both phone builds, including the port if required."
      }
    }
    return approval.isEmpty ? "Choose an approval address." : nil
  }

  var backendMatches: Bool {
    library.serviceMode == profile
      && library.servicePort == backendPort && library.serviceApproval == approval
      && (profile != "phone" || library.serviceHost == host)
      && (profile != "simulator" || ((library.serviceEnrollment ?? "default") == enrollment
        && library.serviceMedia == "ws://127.0.0.1:\(simulatorPorts.media)"))
  }
  private var configuration: [String: Any] {
    [
      "mode": profile, "host": host, "port": 18444, "approval": approval,
      "enrollment": enrollment, "A": first, "B": second,
      "ports": [backendPort, simulatorPorts.media, simulatorPorts.udp], "executable": executable,
    ]
  }
  func startBackend() {
    perform("startBackend", configuration)
  }
  func stopBackend(_ boot: String) {
    perform("stopBackend", ["boot": boot])
  }
  var testConfiguration: [String: Any] {
    var input = configuration
    input["minutes"] = minutes
    input["description"] = note
    input["together"] = together
    input["deviceHub"] = profile == "simulator"
    if let variant { input["variant"] = variant.rawValue }
    input["probes"] = probes && !externalOnly
    return input
  }
  func start(phoneConsent: Bool = false) {
    guard profile != "phone" || phoneConsent else {
      error = "Confirm enrollment and both participants’ consent before starting a phone test."
      return
    }
    guard !managesBuild || library.variants == true else {
      error = "The active helper is out of date. Restart Diagnostics and its helper before testing."
      return
    }
    var input = testConfiguration
    if profile == "phone" { input["phoneConsent"] = true }
    perform("start", input)
  }
  func perform(_ action: String, _ values: [String: Any] = [:]) {
    guard !busy else { return }
    if ["start", "startBackend", "launch"].contains(action), library.pairs == nil {
      error = "The updated Diagnostics helper must be running before launching a test."
      return
    }
    var input = values
    input["action"] = action
    if let selection { input["run"] = selection }
    busy = true
    error = nil
    if action == "start" {
      checked.removeAll()
      backendProgress = managesBuild ? "Preparing both apps…" : "Starting test…"
    }
    if action == "startBackend" { backendProgress = "Starting backend…" }
    if action == "stopBackend" { backendProgress = "Stopping backend…" }
    Task {
      defer {
        busy = false
        backendProgress = nil
      }
      do {
        let reply = try await invoke(input, as: ResultMessage.self)
        if let run = reply.run {
          selection = run
          note = ""
        }
        if reply.prompt != nil { preview = reply }
        await refresh()
        guard let id = (reply.run ?? input["run"] as? String),
          let run = library.runs.first(where: { $0.run == id }),
          let ids = run.simulators, !ids.isEmpty else { return }
        if action == "stop" && (input["closeWindows"] as? Bool) == true {
          await manageWindows(ids, close: true)
        } else if (action == "start" && input["together"] as? Bool == true
          && run.launches.contains(where: { $0.source != "N" }))
          || (action == "launch" && input["source"] as? String != "N") {
          if presentSimulatorWindows { await manageWindows(ids, close: false) }
        }
      } catch is CancellationError {
        await refresh()
      } catch {
        self.error = "Action failed. Check Saved files for this test."
        await refresh()
      }
    }
  }
  func manageWindows(_ ids: [String], close: Bool) async {
    do {
      let result = try await invoke(["action": "devices", "mode": "simulator"], as: Discovery.self)
      if profile == "simulator" { devices = result.devices }
      if close {
        if library.runs.contains(where: { $0.stop == nil && !Set($0.simulators ?? []).isDisjoint(with: ids) }) {
          error = "An active test still uses these phones. Their windows were left open."
          return
        }
        error = await DeviceHub.close(ids, devices: result.devices)
      } else {
        error = await DeviceHub.show(ids, devices: result.devices)
      }
    } catch { self.error = "Device Hub windows could not be checked. Verify them manually." }
  }
  func selectFile(folder: Bool = false) -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = folder
    panel.canChooseFiles = !folder
    return panel.runModal() == .OK ? panel.url : nil
  }
  func load(_ action: String, _ fields: [String: Any] = [:]) {
    var args = fields
    if action == "clip" || action == "import" {
      let alert = NSAlert()
      alert.messageText = action == "clip" ? "Permission for this recording?" : "Permission for this log?"
      alert.informativeText = action == "clip"
        ? "Confirm separate permission to record and import this reviewed clip. Logging permission alone does not cover video."
        : "Confirm the participant explicitly approved importing this saved log, including any copy previously withheld."
      alert.addButton(withTitle: "Cancel")
      alert.addButton(withTitle: "Permission confirmed")
      guard alert.runModal() == .alertSecondButtonReturn else { return }
      args["authorized"] = true
    }
    guard let file = selectFile() else { return }
    args["path"] = file.path
    perform(action, args)
  }
}
