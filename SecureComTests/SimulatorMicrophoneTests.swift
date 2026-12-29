#if targetEnvironment(simulator)
import AVFAudio
import Foundation
import XCTest
@testable import SecureCom

/// Opt in with scripts/test-initial-audio.sh. The app has no test command
/// parser. XCTest drives the one model owned by the foreground SwiftUI app.
@MainActor
final class SimulatorMicrophoneTests: XCTestCase {
    private enum Check: Error { case setup, timeout, refused, earlyInput, stale, shutdown }
    private enum Scenario: String { case denied, replacement, cold, warm }

    private func waitFor(_ checkpoint: String, until limit: ContinuousClock.Instant,
                         _ condition: () throws -> Bool) async throws {
        while try !condition() {
            if ContinuousClock.now >= limit {
                XCTFail("Timed out waiting for " + checkpoint)
                throw Check.timeout
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testInitialAudioOnInstalledSimulator() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let run = env["SC_INITIAL_AUDIO"] else { throw XCTSkip("Opt-in two-simulator audio check") }
        guard let name = env["SC_AUDIO_CASE"],
              let label = env["SC_AUDIO_SIDE"], ["A", "B"].contains(label),
              let role = env["SC_ROLE"].flatMap(Person.init(rawValue:)),
              let initiator = env["SC_INITIATOR"].flatMap(Person.init(rawValue:)),
              (role == .john) == (label == "A") else { throw Check.setup }
        let folder = URL(fileURLWithPath: run, isDirectory: true)
        let root = folder.deletingLastPathComponent().lastPathComponent
        guard run == folder.resolvingSymlinksInPath().path, run.contains("/build/AudioSetup."),
              root.range(of: #"^AudioSetup\.[a-zA-Z0-9]{8}$"#, options: .regularExpression) != nil,
              folder.lastPathComponent.hasPrefix(name + "-"),
              env["SIMULATOR_DEVICE_NAME"] == "SecureCom-\(root)-sim\(label)" else { throw Check.setup }
        let other = label == "A" ? "B" : "A"
        let start = ContinuousClock.now
        func elapsed() -> Int {
            let t = start.duration(to: .now).components
            return Int(t.seconds * 1000 + t.attoseconds / 1_000_000_000_000_000)
        }
        func record(_ step: String, _ values: [String: Any] = [:]) throws {
            var fields = values
            fields["ms"] = elapsed()
            let file = folder.appendingPathComponent(label + "-" + step + ".json")
            guard !FileManager.default.fileExists(atPath: file.path) else { throw Check.stale }
            try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys).write(to: file, options: .atomic)
        }
        func peer(_ step: String) -> Bool {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent(other + "-" + step + ".json").path)
        }
        let model = SecureComApp.sharedModel
        guard let enrollment = model.enrollment,
              enrollment.server.absoluteString == "http://127.0.0.1:18787",
              enrollment.person == role else { throw Check.setup }
        if env["SC_MANUAL_AUDIO"] == "yes" {
            guard env["SC_ALLOW_LOCAL_MICROPHONE"] == nil else { throw Check.setup }
            try await exerciseMonitoring(name, role:role, initiator:initiator, enrollment:enrollment, folder:folder,
                                         origin:start, peer:peer, record:record)
            return
        }
        guard let scenario = Scenario(rawValue: name) else { throw Check.setup }
        let releasesInput = scenario == .cold || scenario == .warm
        let permission = AVAudioApplication.shared.recordPermission
        let granted = permission == .granted
        guard permission == (scenario == .denied ? .denied : .granted),
              !granted || env["SC_ALLOW_LOCAL_MICROPHONE"] == "yes" else { throw Check.setup }
        try await waitFor("foreground comparison", until: start + .seconds(15)) {
            model.canStart && model.peerVerified && model.stop == nil && model.audioPhase == .off
        }
        try record("ready", ["permission": granted])
        try await waitFor("both installations", until: start + .seconds(18)) { peer("ready") }
        if role == initiator { await model.start() }
        try await waitFor("incoming call", until: start + .seconds(23)) { model.canApprove }
        guard let id = model.state.callID else { throw Check.setup }
        func verifyShutdown() async throws -> CallEndReason {
            try await waitFor("call and local shutdown", until: .now + .seconds(8)) {
                guard model.stop != .retry else { throw Check.shutdown }
                return model.state.ended && model.stage == .idle && model.stop == nil &&
                    !model.awaitingEndConfirmation && !model.closureUnconfirmed && model.audioPhase == .off &&
                    model.audioProgress.latest == nil && model.monitor == nil
            }
            guard let reason = model.state.termination?.reason, let receipt = model.lastRetirement,
                  !model.audioReadyForPresentation else { throw Check.shutdown }
            try record("closed", ["off": true, "reason": reason.rawValue,
                                  "checkpoint": receipt.checkpoint, "outcome": receipt.outcome,
                                  "generation": receipt.generation, "released": receipt.released,
                                  "sealed": receipt.sealed, "sent": receipt.sent,
                                  "received": receipt.received, "inserted": receipt.inserted])
            return reason
        }
        defer {
            if model.active && model.state.callID == id { model.endCall(id) }
        }
        model.approveIntent(id)
        try await waitFor("peer ACCEPT", until: start + .seconds(30)) {
            guard model.active, model.state.callID == id, model.audioPhase == .off,
                  model.audioProgress.latest == nil else { throw Check.earlyInput }
            return model.stage == .accepted
        }
        try record("accepted", ["off": true])
        try await waitFor("both acceptances", until: start + .seconds(31)) { peer("accepted") }
        guard model.hasCurrentState, model.state.callID == id else { throw Check.stale }
        if scenario == .denied {
            await model.requestMicrophoneAccess(id)
            guard model.audioPhase == .off, model.audioProgress.latest == nil,
                  AVAudioApplication.shared.recordPermission == .denied else { throw Check.earlyInput }
        }
        model.joinAudio(id)
        if scenario == .denied {
            guard model.audioPhase == .off, model.audioProgress.latest == nil,
                  model.message?.contains("Settings") == true else { throw Check.earlyInput }
            try record("denied", ["off": true])
            try await waitFor("both refusals", until: .now + .seconds(3)) { peer("denied") }
            if role == initiator { model.endCall(id) }
        } else {
            guard model.audioPhase == .joining else { throw Check.refused }
            try record("joining")
            var last: InitialAudioSample.Stage?
            var atStart: InitialAudioSample?
            let setup = ContinuousClock.now
            var stopAt: ContinuousClock.Instant?
            func progressed() throws -> Bool {
                guard model.active, model.stage == .accepted, model.stop == nil else {
                    if scenario == .replacement { return true }
                    throw Check.refused
                }
                if let stopAt, ContinuousClock.now >= stopAt { throw Check.timeout }
                let progress = model.audioProgress
                guard let sample = progress.latest else { return false }
                if sample.stage != last {
                    try record("stage-" + String(sample.stage.rawValue), [
                        "capture": sample.capture, "system": sample.systemInput, "render": sample.playout,
                        "sent": sample.sent, "received": sample.received, "inserted": sample.inserted,
                        "probes": sample.probes, "generation": sample.generation
                    ])
                    last = sample.stage
                }
                guard sample.stage == .released else {
                    guard !sample.capture, !sample.systemInput, !sample.playout, sample.inserted == 0 else {
                        throw Check.earlyInput
                    }
                    return false
                }
                guard releasesInput, sample.generation == 1, let cutoff = progress.confirmed,
                      !cutoff.capture, !cutoff.systemInput, !cutoff.playout, cutoff.inserted == 0,
                      cutoff.probes >= 2, cutoff.sent == cutoff.sealed, cutoff.sent >= 2,
                      model.audioPhase == .running, model.hasCurrentState, model.peerVerified,
                      AVAudioApplication.shared.recordPermission == .granted else { throw Check.earlyInput }
                if atStart == nil {
                    atStart = sample
                    stopAt = ContinuousClock.now + .seconds(4)
                    try record("input", [
                        "probeSends": cutoff.sent, "probeReceives": cutoff.probes, "sealed": cutoff.sealed,
                        "cutoffReceived": cutoff.received, "confirmed": cutoff.stage == .confirmed,
                        "beforeCapture": cutoff.capture, "beforeSystem": cutoff.systemInput,
                        "beforeRender": cutoff.playout, "beforeInserted": cutoff.inserted,
                        "sent": sample.sent, "received": sample.received, "inserted": sample.inserted,
                        "permission": true
                    ])
                }
                guard let before = atStart, progress.hasDuplexProgress, model.audioReadyForPresentation,
                      sample.sent >= before.sent + 2, sample.received >= before.received + 2,
                      sample.inserted >= before.inserted + 2 else { return false }
                // Keep only route availability. Device names, port identifiers
                // and audio samples never enter the evidence.
                let audio = AVAudioSession.sharedInstance()
                let route = audio.currentRoute
                guard audio.isInputAvailable, audio.sampleRate > 0,
                      !route.inputs.isEmpty, !route.outputs.isEmpty else { throw Check.refused }
                try record("progress", ["sent": sample.sent, "received": sample.received,
                                        "inserted": sample.inserted, "render": sample.playout,
                                        "inputRoute": true, "outputRoute": true, "monitored": true])
                return true
            }
            do {
                try await waitFor("authenticated post-activation progress", until: setup + .seconds(12), progressed)
                if releasesInput {
                    guard let stopAt else { throw Check.refused }
                    try await waitFor("other receiver", until: stopAt) { peer("progress") }
                    if role == initiator { model.endCall(id) }
                } else {
                    guard atStart == nil else { throw Check.earlyInput }
                    try record("refused")
                }
            } catch {
                // Keep the original failure and obtain both the local drain
                // and the service end before XCTest tears down its host.
                if model.active { model.endCall(id) }
                _ = try await verifyShutdown()
                throw error
            }
        }
        let reason = try await verifyShutdown()
        guard reason == (releasesInput ? .hungUp : .canceled) else { throw Check.shutdown }
    }
}
#endif
