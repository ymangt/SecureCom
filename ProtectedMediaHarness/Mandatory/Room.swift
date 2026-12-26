// Synthetic two-endpoint test only. The framed stdin/stdout channel is private.
// No physical device, enrolled identity or shipped test source.
import AVFoundation
import CryptoKit
import Foundation
import LiveKit
import Synchronization

private enum Failure: Error { case input, state, deadline, binding, closed }
private struct Command: Decodable {
    let step: String
    var port: UInt16?
    var slot, token, name, sid, mode, fault: String?
    var samples, send, receive, iv: Data?
    var last: UInt64?
}

private func get(_ step: String) async throws -> Command {
    let line: String? = await withCheckedContinuation { continuation in
        DispatchQueue.global().async { continuation.resume(returning: readLine()) }
    }
    guard let line, line.utf8.count < 200000,
          let command = try? JSONDecoder().decode(Command.self, from: Data(line.utf8)),
          command.step == step else { throw Failure.input }
    return command
}

private func emit(_ step: String, _ payload: [String: Any] = [:]) throws {
    var message = payload
    message["step"] = step
    var data = try JSONSerialization.data(withJSONObject: message)
    data.append(10)
    try FileHandle.standardOutput.write(contentsOf: data)
}

private final class Sink: NSObject, AudioRenderer, Sendable {
    let gate: SCNativeGate
    let counts = Mutex((total: 0, present: 0))
    let raw = Mutex((total: 0, present: 0))
    init(_ gate: SCNativeGate) { self.gate = gate }

    func render(pcmBuffer: AVAudioPCMBuffer) {
        guard gate.permitsRender() else {
            raw.withLock { $0.total += 1 }
            return
        }
        let n = Int(pcmBuffer.frameLength)
        let present: Bool
        if let data = pcmBuffer.floatChannelData?[0] {
            present = UnsafeBufferPointer(start: data, count: n).contains { abs($0) > 0.015 }
        } else if let data = pcmBuffer.int16ChannelData?[0] {
            present = UnsafeBufferPointer(start: data, count: n).contains { abs(Int($0)) > 500 }
        } else { present = false }
        raw.withLock { $0.total += 1; if present { $0.present += 1 } }
        counts.withLock {
            guard gate.permitsRender() else { return }
            $0.total += 1
            if present { $0.present += 1 }
        }
    }
}

// In-place processing at the microphone postprocessor and mixed playout
// preprocessor. The separate track renderer only observes delayed callbacks.
private final class AudioFence: NSObject, AudioCustomProcessingDelegate, Sendable {
    private let gate: SCNativeGate
    private let input: Bool
    let counts = Mutex((allowed: 0, muted: 0, residual: 0, nonzero: 0))
    init(_ gate: SCNativeGate, input: Bool) {
        self.gate = gate
        self.input = input
    }
    func audioProcessingInitialize(sampleRate: Int, channels: Int) {}
    func audioProcessingRelease() {}
    func audioProcessingProcess(audioBuffer: LKAudioBuffer) {
        if input ? gate.permitsCapture() : gate.permitsRender() {
            counts.withLock { $0.allowed += 1 }
            return
        }
        var residual = false, nonzero = false
        for channel in 0..<audioBuffer.channels {
            let ptr = audioBuffer.rawBuffer(forChannel: channel)
            let samples = UnsafeMutableBufferPointer(start: ptr, count: audioBuffer.frames)
            residual = residual || samples.contains(where: { $0 != 0 })
            samples.update(repeating: 0)
            nonzero = nonzero || samples.contains(where: { $0 != 0 })
        }
        counts.withLock {
            $0.muted += 1
            if residual { $0.residual += 1 }
            if nonzero { $0.nonzero += 1 }
        }
    }
}

@main private struct Experiment {
    @MainActor static var stage = "init"

    @MainActor static func main() async {
        do {
            guard isatty(STDIN_FILENO) == 0, isatty(STDOUT_FILENO) == 0 else { throw Failure.input }
            let config = try await get("init")
            guard let slot = config.slot, ["A","B"].contains(slot), let port = config.port, port > 1024,
                  let name = config.name, let samples = config.samples, samples.count == 96000 else { throw Failure.input }
            let pcm = samples.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
            let audio = AudioManager.shared
            try audio.setEngineAvailability(.none)
            try audio.setManualRenderingMode(true)
            // Never keep retired raw keys to perform the test's non-reuse check.
            var previous: Set<SHA256.Digest> = []
            guard let scenario = config.mode,
                  ["duplex","negative","sender","receiver","expiry","disconnect","loss","markers","impaired","changed",
                   "shortened","blank","duplicate","serverBlank","serverMute","earlyMute","obsolete",
                   "encoderJob","workerJob","networkJob","nack","reorder","blackout","signal","revoke","beforeArm","beforeFreeze","beforeActive",
                   "beforeCommit","identity","sid","source","none","muted","extra","manager","probeLoss","earlyNone","token","permission","ivMissing","ivSource","ivCounter",
                   "ivSourceErased","ivCounterErased","ivMissingErased",
                   "hold0","hold1","hold2","hold3","hold4","hold5","hold6","hold7","hold8","hold9","hold10","hold11","hold12"].contains(scenario)
            else { throw Failure.input }
            #if SC_CLEAR_CONTROL
            guard scenario == "markers" || scenario == "impaired" else { throw Failure.input }
            #endif
            let recover = ["signal", "blackout"].contains(scenario) || scenario.hasSuffix("Job")
            let sessions = scenario == "duplex" ? [2, 1] : recover ? [1, 1] : [1]
            for (session, generations) in sessions.enumerated() {
                stage = "join"
                let join = try await get("join")
                guard let token = join.token, !token.isEmpty,
                      previous.insert(SHA256.hash(data: Data(token.utf8))).inserted else { throw Failure.input }
                // Distinguish residual mixer data from the replacement's band.
                let input: [Int16]
                if recover && session == 0 {
                    guard let retired = join.samples, retired.count == samples.count, retired != samples
                    else { throw Failure.input }
                    input = retired.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
                } else {
                    guard join.samples == nil else { throw Failure.input }
                    input = pcm
                }
                let room = Room()
                let other = slot == "A" ? "B" : "A"
                guard !(await room.fixtureAllowsRepublish()) else { throw Failure.binding }
                room.fixtureBegin(me: slot, other: other)
                try await room.connect(url: "ws://127.0.0.1:\(port)", token: token,
                                       connectOptions: ConnectOptions(autoSubscribe: false, reconnectAttempts: 0))
                guard room.name == name, room.localParticipant.identity?.stringValue == slot,
                      room.e2eeManager == nil, !room.fixtureTrailer.isEmpty,
                      audio.isManualRenderingMode, !audio.engineAvailability.isInputAvailable else { throw Failure.binding }
                let blank = Data([0xf8, 0xff, 0xfe]) + Data(repeating: 0, count: 77) + room.fixtureTrailer
                try emit("joined", ["blank": Data(SHA256.hash(data: blank)).base64EncodedString()])
                for index in 0..<generations {
                    if index > 0 { room.fixtureBegin(me: slot, other: other) }
                    stage = "keys"
                    let keys = try await get("keys")
                    guard let send = keys.send, let receive = keys.receive,
                          previous.insert(SHA256.hash(data: send)).inserted,
                          previous.insert(SHA256.hash(data: receive)).inserted,
                          let gate = SCNativeGate(send: send, receive: receive, slot: slot == "A" ? 1 : 2,
                                                  trailer: room.fixtureTrailer, lifetimeMs: scenario == "expiry" ? 3500 : 12000)
                    else { throw Failure.input }
                    defer { gate.stop() }
                    try await generation(room: room, audio: audio, gate: gate, other: other,
                                         pcm: input, faultHere: slot == config.fault, scenario: session == 1 && recover ? "markers" : scenario)
                }
                stage = "disconnect"
                await room.disconnect()
                guard !audio.engineAvailability.isInputAvailable, !audio.isEngineRunning else { throw Failure.state }
                try emit("disconnected")
            }
        } catch {
            try? emit("failed", ["stage": stage])
            exit(1)
        }
    }

    @MainActor static func generation(room: Room, audio: AudioManager, gate: SCNativeGate,
                                      other: String, pcm: [Int16], faultHere: Bool, scenario: String) async throws {
        stage = "publish"
        guard !audio.engineAvailability.isInputAvailable, room.localParticipant.trackPublications.isEmpty,
              audio.isManualRenderingMode else { throw Failure.state }
        let capture = AudioCaptureOptions(echoCancellation: false, autoGainControl: false, noiseSuppression: false)
        let source = await LocalAudioTrack.createTrack(options: capture)
        let local = try await room.localParticipant.publish(audioTrack: source,
            options: AudioPublishOptions(encoding: AudioEncoding(maxBitrate: 64000), dtx: false, red: false))
        guard local.source == .microphone, local.encryptionType == .custom else { throw Failure.binding }
        guard let owner = room.localParticipant.sid?.stringValue else { throw Failure.binding }
        try emit("track", ["sid": local.sid.stringValue, "owner": owner])
        stage = "subscribe"
        let binding = try await get("subscribe")
        guard let sid = binding.sid, let expectedPeer = binding.name else { throw Failure.input }
        room.fixtureWatch(local: source, owner: owner, other: other, peerSID: expectedPeer,
                          trackSID: sid, localSID: local.sid.stringValue) { gate.stop() }
        if scenario == "obsolete" { room.fixtureRejectObsoleteTrack() }
        if scenario == "earlyMute" || scenario == "obsolete" {
            stage = room.fixtureStopCategory
            guard (scenario == "obsolete" ? stage == "addtrack" : ["mute","participants"].contains(stage)),
                  gate.counts()["reason"]?.intValue == 1, !gate.arm() else { throw Failure.state }
            try emit("revoked", ["counts": gate.counts(), "records": gate.takeRecords()])
            _ = try await get("finish")
            return
        }
        if scenario == "earlyNone" {
            guard await room.fixtureUpdateTrial("none", identity: other, participant: expectedPeer, sid: sid),
                  gate.counts()["reason"]?.intValue == 1, !gate.arm() else { throw Failure.state }
            try emit("revoked", ["counts": gate.counts(), "records": gate.takeRecords()])
            _ = try await get("finish")
            return
        }
        if gate.counts()["reason"]?.intValue != 0 {
            stage = room.fixtureStopCategory
            throw Failure.closed
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        var requested = false
        var subscription: RemoteAudioTrack?
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard room.remoteParticipants.count <= 1 else { throw Failure.binding }
            if let peer = room.remoteParticipants.values.first {
                guard peer.identity?.stringValue == other, peer.sid?.stringValue == expectedPeer,
                      peer.trackPublications.count <= 1 else { throw Failure.binding }
                if let pub = peer.audioTracks.first as? RemoteTrackPublication {
                    guard pub.sid.stringValue == sid, pub.source == .microphone,
                          pub.encryptionType == .custom else { throw Failure.binding }
                    if !requested { try await pub.set(subscribed: true); requested = true }
                    if let track = pub.track as? RemoteAudioTrack, track.fixtureReceiverInstalled {
                        subscription = track
                        break
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        guard let remote = subscription else { throw Failure.deadline }
        func check() throws {
            guard room.connectionState == .connected, room.localParticipant.trackPublications.count == 1,
                  room.localParticipant.sid?.stringValue == owner, local.encryptionType == .custom,
                  local.track === source, local.fixtureVerified, room.remoteParticipants.count == 1, let peer = room.remoteParticipants.values.first,
                  peer.identity?.stringValue == other, peer.sid?.stringValue == expectedPeer, peer.trackPublications.count == 1,
                  let pub = peer.audioTracks.first, pub.sid.stringValue == sid, pub.track === remote,
                  pub.encryptionType == .custom, pub.fixtureVerified, audio.isManualRenderingMode else {
                gate.stop()
                throw Failure.binding
            }
        }
        stage = "attach"
        if gate.counts()["reason"]?.intValue != 0 {
            stage = room.fixtureStopCategory
            throw Failure.closed
        }
        try check()
        room.fixtureWatchReceiver(remote)
        let captureFence = AudioFence(gate, input: true)
        let renderFence = AudioFence(gate, input: false)
        audio.capturePostProcessingDelegate = captureFence
        audio.renderPreProcessingDelegate = renderFence
        defer {
            gate.stop()
            // Keep the closed processors installed if engine shutdown fails.
            if (try? audio.setEngineAvailability(.none)) != nil && !audio.isEngineRunning {
                audio.capturePostProcessingDelegate = nil
                audio.renderPreProcessingDelegate = nil
            }
        }
        let damage = scenario == "changed" || scenario == "shortened"
        if !damage || faultHere { gate.setTestMode(scenario) }
        let sink = Sink(gate)
        remote.fixtureSink(sink)
        defer { remote.remove(audioRenderer: sink) }
        guard !audio.engineAvailability.isInputAvailable,
              await source.fixtureBind(remote: remote, { gate.attachSender($0, receiver: $1) }),
              !gate.permitsCapture(), !gate.permitsRender() else { throw Failure.state }
        guard gate.configureTrial(scenario) else { throw Failure.state }
        // A denied render and its zero-buffer readback are separate callbacks.
        // Join native I/O and park the engine before exporting a final ledger.
        // Keep the earlier cutoff check, including any late successful return.
        func terminal(_ event: String, since cutoff: [String: NSNumber]) async throws {
            guard cutoff["reason"]?.intValue != 0 else { throw Failure.state }
            gate.stop()
            try audio.setEngineAvailability(.none)
            guard !audio.isEngineRunning, !gate.permitsRender(), !gate.permitsCapture() else { throw Failure.closed }
            let settled = gate.counts()
            for key in ["reason","sealed","delivered","capture","render","network","neteq","sent","inserted","repeats"] {
                guard cutoff[key] == settled[key] else { throw Failure.closed }
            }
            try emit(event, ["counts": settled, "records": gate.takeRecords()])
            // The partner may still be transmitting. The controller requests
            // observations only after both endpoints have reported a cutoff.
            _ = try await get("receipts")
            let final = gate.counts()
            for key in ["sealed","opened","delivered","capture","render","sent","inserted","late","reason"] {
                guard final[key] == settled[key] else { throw Failure.closed }
            }
            var report: [String: Any] = ["observations": gate.takeReceipts(), "counts": final]
            if scenario == "receiver", faultHere, final["instrumented"]?.boolValue == false {
                guard let streams = await remote.currentInboundStatistics()?.inboundRtpStream,
                      streams.count == 1, let stats = streams.first,
                      let packets = stats.packetsReceived, let bytes = stats.bytesReceived,
                      let source = stats.ssrc, let lost = stats.packetsLost else { throw Failure.binding }
                report["inbound"] = ["packets": packets, "bytes": bytes, "source": source, "lost": lost] as [String: Any]
            }
            try emit("receipts", report)
        }
        func revoke(at barrier: String) async throws -> Bool {
            let update = ["identity","sid","source","none","muted","extra","manager","token","permission"].contains(scenario)
            guard scenario == barrier || (update && barrier == "beforeCommit") else { return false }
            _ = try await get("withdraw")
            if scenario == "manager" {
                room.e2eeManager = nil
            } else if update {
                guard await room.fixtureUpdateTrial(scenario, identity: other, participant: expectedPeer, sid: sid)
                else { throw Failure.state }
            } else { gate.stop() }
            try await Task.sleep(for: .milliseconds(90))
            let stats = gate.counts()
            guard stats["reason"]?.intValue == 1, !gate.arm(), gate.freeze() == nil,
                  !gate.activate(1, iv: Data()), !gate.commitReceive(), !gate.releaseInput(withLoss: false),
                  !gate.permitsCapture(), !gate.permitsRender(),
                  sink.counts.withLock({ $0.total }) == 0 else { throw Failure.state }
            try await terminal("revoked", since: stats)
            _ = try await get("finish")
            return true
        }
        try emit("attached")
        if try await revoke(at: "beforeArm") { return }
        stage = "arm"
        let arm = try await get("arm")
        let missing = scenario == "sender" || scenario == "receiver"
        if missing && faultHere {
            guard await source.fixtureBind(remote: remote, { _, _ in gate.detach(forTest: scenario == "sender") })
            else { throw Failure.binding }
        }
        guard gate.arm(), !gate.arm(), !gate.permitsCapture() else { throw Failure.state }
        if arm.slot == "late" { try await Task.sleep(for: .milliseconds(60)) }
        try audio.setEngineAvailability(.default)
        guard await source.fixtureBind(remote: remote, { gate.matchesSender($0, receiver: $1) }) else { throw Failure.binding }
        if missing || scenario == "negative" {
            stage = scenario
            let end = ContinuousClock.now.advanced(by: .seconds(3))
            if missing {
                try await Task.sleep(for: .milliseconds(550))
                gate.stop()
            } else if !faultHere {
                _ = try await get("abort")
                gate.stop()
            } else {
                while gate.counts()["reason"]?.intValue == 0 && ContinuousClock.now < end {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            let status = gate.counts()
            guard (missing || !faultHere ? status["reason"]?.intValue == 1 :
                    status["reason"]?.intValue == 4 && status["opened"]?.intValue == 0 &&
                    (status["received"]?.intValue ?? 0) > 0),
                  !gate.permitsCapture(), !gate.permitsRender(),
                  sink.counts.withLock({ $0.total }) == 0 else { throw Failure.state }
            room.fixtureFinish()
            try await terminal("refused", since: status)
            _ = try await get("unpublish")
            try await room.localParticipant.unpublish(publication: local)
            try emit("unpublished")
            return
        }
        stage = "probes"
        let timeout = ContinuousClock.now.advanced(by: .seconds(4))
        // Only zeros from manual rendering. No synthetic samples admitted until both peers activate.
        let probeLoss = scenario == "probeLoss" || scenario.hasSuffix("Erased")
        while (gate.counts()["probes"]?.intValue ?? 0) < 5 || (gate.counts()["sealed"]?.intValue ?? 0) < 5 ||
                (probeLoss && gate.counts()["postLoss"]?.intValue == 0) {
            try check()
            guard ContinuousClock.now < timeout, !gate.permitsRender(),
                  gate.counts()["reason"]?.intValue == 0 else { throw Failure.deadline }
            try await Task.sleep(for: .milliseconds(15))
        }
        // Keep sending zero probes until both sides have announced readiness.
        try emit("ready")
        if try await revoke(at: "beforeFreeze") { return }
        _ = try await get("freeze")
        guard let last = gate.freeze() else { throw Failure.state }
        try emit("frozen", ["last": last, "iv": gate.probeIV().base64EncodedString()])
        if try await revoke(at: "beforeActive") { return }
        stage = "activate"
        let activation = try await get("activate")
        guard let finalProbe = activation.last, let iv = activation.iv else { throw Failure.input }
        if !probeLoss { try await observe(gate, through: finalProbe + 1) }
        let activated = gate.activate(finalProbe, iv: iv)
        if scenario.hasPrefix("iv") {
            guard !activated, gate.counts()["reason"]?.intValue == 3,
                  !gate.permitsCapture(), !gate.permitsRender() else { throw Failure.state }
            try await terminal("revoked", since: gate.counts())
            _ = try await get("finish")
            return
        }
        guard activated, !gate.permitsCapture() else { throw Failure.state }
        try emit("active")
        if try await revoke(at: "beforeCommit") { return }
        _ = try await get("commit")
        try check()
        guard gate.commitReceive(), !gate.permitsCapture() else { throw Failure.state }
        try emit("committed")
        let requestFeed = try await get("feed")
        if requestFeed.mode == "revoke" {
            gate.stop()
            guard !gate.releaseInput(withLoss: false), !gate.permitsRender(),
                  gate.counts()["delivered"]?.intValue == 0 else { throw Failure.state }
            try await terminal("revoked", since: gate.counts())
            _ = try await get("finish")
            return
        }
        let abrupt = requestFeed.mode == "abrupt"
        try check()
        guard gate.releaseInput(withLoss: scenario == "loss") else { throw Failure.state }
        stage = "feed"
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        let measure = ["markers", "impaired", "nack", "reorder"].contains(scenario)
        let short = ["expiry", "disconnect", "signal", "blackout", "serverMute"].contains(scenario)
            || scenario.hasSuffix("Job")
        let pause = scenario.hasPrefix("hold") ? UInt32(scenario.dropFirst(4)) : nil
        let blocks = measure ? 362 : (short || pause != nil ? 25 : 75)
        let feedDeadline = ContinuousClock.now.advanced(by: .seconds(9))
        for i in 0..<blocks {
            if damage && faultHere && i >= 8 {
                let cutoff = ContinuousClock.now.advanced(by: .seconds(1))
                while gate.counts()["reason"]?.intValue == 0 && ContinuousClock.now < cutoff {
                    try await Task.sleep(for: .milliseconds(5))
                }
                break
            }
            if damage && gate.counts()["reason"]?.intValue != 0 { break }
            try Task.checkCancellation()
            try check()
            guard gate.permitsCapture(), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960)
            else { throw Failure.closed }
            buffer.frameLength = 960
            // Seven repetitions per marker. Twelve final zero blocks drain the playout pipeline.
            let block = measure ? i / 7 : i % 50
            for j in 0..<960 {
                buffer.floatChannelData![0][j] = block < 50 ? Float(pcm[block*960+j])/32768 : 0
            }
            guard gate.permitsCapture() else { throw Failure.closed }
            audio.mixer.capture(appAudio: buffer)
            if measure {
                // Manual render consumes 10 ms at a time. Keep at most four
                // 20 ms buffers scheduled, only after the grant. Wait for the
                // final zero tail as well. Wall time alone can starve the mixer.
                let consumed = 2 * (i + 1 == blocks ? blocks : max(0, i - 2))
                while (gate.counts()["capture"]?.intValue ?? 0) < consumed {
                    guard gate.permitsCapture(), ContinuousClock.now < feedDeadline else {
                        throw Failure.deadline
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
            } else {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        if let site = pause {
            stage = "pause"
            guard site == 0 || gate.pauseNext(site) else { throw Failure.state }
            stage = "awaitcallback"
            let end = ContinuousClock.now.advanced(by: .seconds(1))
            while gate.counts()["paused"]?.uint32Value != site {
                guard ContinuousClock.now < end else { throw Failure.deadline }
                try await Task.sleep(for: .milliseconds(2))
            }
            stage = "retirement"
            try emit("paused")
            _ = try await get("retire")
            gate.stop()
            let closed = gate.counts()
            stage = "resume"
            try await Task.sleep(for: .milliseconds(120))
            let after = gate.counts()
            guard !gate.permitsCapture(), !gate.permitsRender(), after["reason"]?.intValue == 1,
                  after["resumedClosed"]?.uint32Value == site else { throw Failure.state }
            for key in ["sealed","delivered","sent","inserted","render","capture"] {
                guard closed[key] == after[key] else { throw Failure.closed }
            }
            try await terminal("retired", since: after)
            _ = try await get("finish")
            return
        }
        if damage {
            let a = gate.counts()
            guard (a["delivered"]?.intValue ?? 0) >= 10 else { throw Failure.state }
            if faultHere {
                guard a["reason"]?.intValue == 4, !gate.permitsCapture(), !gate.permitsRender() else { throw Failure.state }
                try await Task.sleep(for: .milliseconds(150))
                let b = gate.counts()
                for key in ["sealed","delivered","sent","inserted","render","capture"] {
                    guard a[key] == b[key] else { throw Failure.closed }
                }
                guard (b["zero"]?.intValue ?? 0) > (a["zero"]?.intValue ?? 0) else { throw Failure.closed }
            } else { gate.stop() }
            try await terminal("stopped", since: gate.counts())
            _ = try await get("finish")
            return
        }
        try check()
        guard await source.fixtureBind(remote: remote, { gate.matchesSender($0, receiver: $1) }) else { throw Failure.binding }
        if short {
            stage = scenario
            guard gate.permitsCapture(), gate.permitsRender(), (gate.counts()["delivered"]?.intValue ?? 0) >= 10
            else { throw Failure.state }
            try emit("streaming")
            // Both controllers stay blocked while the native deadline or SFU
            // disconnect must independently cut off active traffic.
            _ = try await get("inspect")
            let status = gate.counts()
            if scenario == "serverMute" {
                guard ["mute","participants"].contains(room.fixtureStopCategory) else { throw Failure.state }
            }
            guard status["reason"]?.intValue == (scenario == "expiry" ? 2 : scenario == "blackout" ? 8 : 1),
                  !gate.permitsCapture(), !gate.permitsRender(), !gate.arm() else { throw Failure.state }
            try await Task.sleep(for: .milliseconds(160))
            let after = gate.counts()
            for name in ["sealed","delivered","capture","render","network","neteq","sent","inserted","repeats"] {
                guard status[name] == after[name] else { throw Failure.closed }
            }
            if (scenario == "expiry" || scenario == "blackout") && status["instrumented"]?.boolValue == true {
                for name in ["zero","captureMute","encoderDrops"] {
                    guard let a = status[name], let b = after[name], b.uint64Value > a.uint64Value
                    else { throw Failure.closed }
                }
            }
            guard captureFence.counts.withLock({ $0.nonzero }) == 0,
                  renderFence.counts.withLock({ $0.nonzero }) == 0 else { throw Failure.closed }
            try await terminal("retired", since: after)
            _ = try await get("finish")
            return
        }
        if abrupt {
            guard gate.permitsCapture(), gate.permitsRender() else { throw Failure.state }
            try emit("fed")
        } else {
            guard gate.drain(), !gate.permitsCapture(), let count = gate.counts()["sealed"] else { throw Failure.state }
            try emit("fed", ["count": count])
            guard let peerCount = try await get("drain").last else { throw Failure.input }
            let missingProbes = probeLoss ? gate.counts()["postLoss"]?.uint64Value ?? 0 : 0
            guard peerCount > missingProbes else { throw Failure.state }
            try await observe(gate, through: peerCount - missingProbes)
            if scenario == "serverBlank" {
                stage = "silence"
                let before = gate.counts()
                guard let pub = room.remoteParticipants.values.first?.audioTracks.first as? RemoteTrackPublication,
                      pub.track === remote else { throw Failure.binding }
                try await pub.set(enabled: false)
                try await Task.sleep(for: .milliseconds(1350))
                try check()
                let after = gate.counts()
                guard (after["blanks"]?.intValue ?? 0) > (before["blanks"]?.intValue ?? 0),
                      after["silence"] == after["blanks"], after["reason"]?.intValue == 0,
                      ["delivered","opened","neteq","inserted"].allSatisfy({ before[$0] == after[$0] })
                else { throw Failure.state }
            }
            try emit("drained")
        }
        let request = try await get("stop")
        stage = "stop"
        let stop = ContinuousClock.now
        switch request.mode {
        case "quick", "full":
            guard !(await room.fixtureAllowsReconnect(full: request.mode == "full")) else { throw Failure.state }
        case "republish":
            guard !(await room.fixtureAllowsRepublish()) else { throw Failure.state }
        default: throw Failure.input
        }
        let cutoff = stop.duration(to: .now)
        let snapshot = gate.counts()
        let before = sink.counts.withLock { $0 }
        let rawBefore = sink.raw.withLock { $0 }
        let captureBefore = captureFence.counts.withLock { $0 }
        let renderBefore = renderFence.counts.withLock { $0 }
        // Leave callbacks running against the retired generation to check the fence.
        try await Task.sleep(for: .milliseconds(160))
        try audio.setEngineAvailability(.none)
        let counts = gate.counts()
        let rawAfter = sink.raw.withLock { $0 }
        let captureAfter = captureFence.counts.withLock { $0 }
        let renderAfter = renderFence.counts.withLock { $0 }
        guard !gate.permitsCapture(), !gate.permitsRender(), !gate.arm(),
              counts["sealed"] == snapshot["sealed"], counts["delivered"] == snapshot["delivered"],
              before == sink.counts.withLock({ $0 }), counts["reason"]?.intValue == 1 else { throw Failure.state }
        let strict = counts["instrumented"]?.boolValue == true
        func advanced(_ name: String) -> Bool {
            guard let a = snapshot[name], let b = counts[name] else { return false }
            return b.uint64Value > a.uint64Value
        }
        if strict {
            guard advanced("captureMute"), advanced("renderMute"), advanced("zero"),
                  counts["sent"] == snapshot["sent"], counts["inserted"] == snapshot["inserted"],
                  counts["repeats"] == snapshot["repeats"],
                  counts["network"] == snapshot["network"], counts["neteq"] == snapshot["neteq"],
                  counts["capture"] == snapshot["capture"], counts["render"] == snapshot["render"],
                  counts["encoded"] == snapshot["encoded"] else { throw Failure.closed }
        }
        guard captureAfter.allowed == captureBefore.allowed, renderAfter.allowed == renderBefore.allowed,
              captureAfter.nonzero == 0, renderAfter.nonzero == 0,
              captureAfter.allowed > 0, renderAfter.allowed > 0,
              captureAfter.muted > captureBefore.muted, renderAfter.muted > renderBefore.muted,
              advanced(strict ? "encoderDrops" : "blocked")
        else { throw Failure.closed }
        let removed = room.fixtureRemovalCount
        room.fixtureFinish()
        try emit("closed", ["counts": counts, "buffers": before.total, "signal": before.present,
                            "observations": abrupt ? gate.takeReceipts() : [:],
                            "lateCallbacks": rawAfter.total - rawBefore.total,
                            "lateSignal": rawAfter.present - rawBefore.present,
                            "capture": captureAfter.allowed, "mixed": renderAfter.allowed,
                            "captureMute": captureAfter.muted - captureBefore.muted,
                            "renderMute": renderAfter.muted - renderBefore.muted,
                            "residual": renderAfter.residual - renderBefore.residual,
                            "stopUs": cutoff.components.seconds*1_000_000 + cutoff.components.attoseconds/1_000_000_000_000,
                            "measures": gate.takeMeasurements(), "records": gate.takeRecords()])
        _ = try await get("unpublish")
        stage = "unpublish"
        try await room.localParticipant.unpublish(publication: local)
        let until = ContinuousClock.now.advanced(by: .seconds(3))
        // For in-place republish, wait for the native remove task as well
        // as the server publication update. The two can arrive in either order.
        while room.remoteParticipants.values.contains(where: { !$0.trackPublications.isEmpty }) ||
                (request.mode == "quick" && scenario == "duplex" && room.fixtureRemovalCount == removed) {
            guard ContinuousClock.now < until else { throw Failure.deadline }
            try await Task.sleep(for: .milliseconds(25))
        }
        try emit("unpublished")
    }

    // Exact loopback accounting only. A missing packet fails this lossless trial.
    private static func observe(_ gate: SCNativeGate, through count: UInt64) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while (gate.counts()["opened"]?.uint64Value ?? 0) < count {
            guard ContinuousClock.now < deadline, gate.counts()["reason"]?.intValue == 0
            else { throw Failure.deadline }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
