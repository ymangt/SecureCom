#if !targetEnvironment(simulator)
#error("This client has no device build.")
#endif
import Foundation
import SecureMedia
#if !SC_PACKAGE
import AVFoundation
import LiveKit
import Synchronization
#endif

private enum Stop: Error {
    case input, phase, engine, delay, retainedCall, noEngine, stillRunning, stillEnabled
    case missingEvidence, preRelease, noCapture, noRender, earlyCapture, earlyRender, admission
}

#if SC_SDK_PROBES
@_silgen_name("sc_fixture_release_ticket") private func releaseTicket() -> UInt64
@_silgen_name("sc_fixture_permissions") private func permissions(_ ticket: UInt64) -> UInt32
#endif
#if SC_SDK_PROBES || SC_OBSERVER
@_silgen_name("sc_fixture_begin_restart_transport") private func beginRestartTransport() -> UnsafeMutableRawPointer?
@_silgen_name("sc_fixture_end_restart_transport") private func endRestartTransport(_ handle: UnsafeMutableRawPointer) -> Int32
@_silgen_name("sc_fixture_restart_renderer") private func scheduleRenderer() -> Int32
#endif

#if !SC_PACKAGE
// Only the no-device fixture can observe synthetic mixed PCM. No real audio,
// provisioned credentials, TLS secrets or exported media material enter this process.
private final class Probe: NSObject, AudioCustomProcessingDelegate, Sendable {
    struct Reading {
        var count = 0, width = 0, early = 0
        var measure = false
        var samples: [Float] = []
        var times: [UInt64] = []
        var recording = false
        #if SC_SDK_PROBES || SC_OBSERVER
        enum Scheduling { case ordinary, requested, ready, failed }
        var scheduling = Scheduling.ordinary
        #endif
        #if SC_SDK_PROBES
        var ticket: UInt64 = 0
        // Permission at the start of the previous callback. Zero is unknown.
        var last: UInt32 = 0
        var permitted = 0
        var firstExcursion, firstPermitted: (UInt32,UInt32,UInt32)?
        #endif
    }
    private let state = Mutex(Reading())
    #if SC_SDK_PROBES
    // An observed reading in which this probe's own direction was open.
    private let capturing: Bool
    private var open: UInt32 { capturing ? 0b011 : 0b101 }
    init(capturing: Bool) { self.capturing = capturing }
    #endif
    #if SC_SDK_PROBES || SC_OBSERVER
    func requestRestartScheduling() { state.withLock { $0.scheduling = .requested } }
    #endif
    #if SC_SDK_PROBES
    func observeRelease(_ ticket: UInt64) { state.withLock { $0.ticket = ticket } }
    var firstExcursion: [UInt32]? {
        state.withLock { $0.firstExcursion }.map { [$0.0,$0.1,$0.2] }
    }
    func permittedSound(_ side: String) -> Client.Sound? {
        state.withLock { value in
            value.firstPermitted.map { .init(side:side,count:value.permitted,permissions:[$0.0,$0.1,$0.2]) }
        }
    }
    #endif
    func audioProcessingInitialize(sampleRate: Int, channels: Int) {}
    func audioProcessingRelease() {}
    func audioProcessingProcess(audioBuffer: LKAudioBuffer) {
        let samples = UnsafeBufferPointer(start:audioBuffer.rawBuffer(forChannel:0),count:audioBuffer.frames)
        state.withLock { value in
            #if SC_SDK_PROBES || SC_OBSERVER
            if value.scheduling == .requested {
                value.scheduling = scheduleRenderer() == 1 ? .ready : .failed
            }
            #endif
            value.count += 1
            if !value.measure {
                #if SC_SDK_PROBES
                let before = permissions(value.ticket)
                #endif
                if samples.contains(where:{ !$0.isFinite || abs($0) > 0.005 }) {
                    #if SC_SDK_PROBES
                    // A capture buffer was filled after the previous callback, so
                    // capture has to be open there too. Incoming audio is muted in
                    // each callback until playout opens and cannot be older.
                    let readings = (value.last, before, permissions(value.ticket))
                    let earlier = capturing ? readings.0 : open
                    if earlier & readings.1 & readings.2 & open == open && samples.allSatisfy(\.isFinite) {
                        if value.permitted == 0 { value.firstPermitted = readings }
                        value.permitted += 1
                    } else {
                        if value.early == 0 { value.firstExcursion = readings }
                        value.early += 1
                    }
                    #else
                    value.early += 1
                    #endif
                }
                #if SC_SDK_PROBES
                value.last = before
                #endif
            }
            if value.recording && value.times.count < 1500 {
                value.width = audioBuffer.frames
                value.times.append(DispatchTime.now().uptimeNanoseconds / 1000)
                value.samples.append(contentsOf:samples)
            }
        }
    }
    var early: Int { state.withLock { $0.early } }
    func measure(refusing violation: Stop) throws {
        try state.withLock { value in
            // A callback can arrive while release is in flight. Check the
            // silent interval and start measuring under the same lock.
            guard value.early == 0 else { throw violation }
            value.times.reserveCapacity(1500)
            value.samples.reserveCapacity(480 * 1500)
            value.count = 0
            value.measure = true
            value.recording = true
        }
    }
    func finish() -> Reading {
        state.withLock { value in
            value.recording = false
            return value
        }
    }
    func reset() { state.withLock { $0 = Reading() } }
    var count: Int { state.withLock { $0.count } }
}

#endif

@main private enum Client {
    #if SC_SDK_PROBES
    // Keep the first excursion available even when the final silence check throws.
    private static let capture = Probe(capturing:true), render = Probe(capturing:false)
    #endif
    struct Request: Decodable {
        let cmd: String
        var data: Data?
        var token, session, recovery: String?
        var lifetime: Int?
        var deny, stale: Bool?
        var foreground, intent, presence: Bool?
        var blocks: Int?
        var race: String?
        #if SC_SDK_PROBES || SC_OBSERVER
        var restartClock: Bool?
        #endif
    }
    struct Reply: Encodable {
        let phase: String
        var generation: UInt32 = 0
        var wire: [Data] = []
        var encoded, submitted, droppedBeforePacer: UInt64?
        var sealed, sent, received, probes, inserted, ignored: UInt64?
        var capture, render: Bool?
        var early, width, blocks, frames: Int?
        var times: [UInt64]?
        var end: String?
        var evidence: Int?
        var retired: [StopSample]?
        #if SC_SDK_PROBES
        var checkpoint: String?
        #endif
        #if SC_SDK_PROBES || SC_OBSERVER
        var restartClock: Bool?
        #endif
        #if SC_SDK_PROBES
        var permissions: [UInt32]?
        var permitted: [Sound]?
        #endif
    }
    #if SC_SDK_PROBES
    // Sound heard before measurement started, with its direction already open.
    struct Sound: Encodable { let side: String; let count: Int; let permissions: [UInt32] }
    #endif
    struct StopSample: Encodable {
        let generation: UInt32
        let captureCallbacks, renderCallbacks: Int
    }
    static func emit(_ reply: Reply) throws {
        ApprovalFixture.send(String(decoding:try JSONEncoder().encode(reply),as:UTF8.self))
    }
    static func send(_ output: ProtectedAudioCall.Output, retired: [StopSample]? = nil) throws {
        #if SC_OBSERVER
        let records = output.phase == .closed ? finishEvidence() : nil
        if output.phase == .closed && records == nil { throw Stop.missingEvidence }
        #else
        let records: Data? = nil
        #endif
        var reply = Reply(phase:output.phase.rawValue, generation:output.generation, wire:output.wire,
                          encoded:output.encoded, submitted:output.submitted, droppedBeforePacer:output.droppedBeforePacer,
                          sealed:output.sealed, sent:output.sent, received:output.received,
                          probes:output.probes, inserted:output.inserted, ignored:output.discarded,
                          capture:output.inputAdmitted, render:output.playoutAdmitted,end:output.end?.rawValue,
                          evidence:records?.count,retired:retired)
        #if SC_SDK_PROBES
        reply.permitted = [capture.permittedSound("capture"),render.permittedSound("render")].compactMap(\.self)
        #endif
        try emit(reply)
        if let records {
            for i in stride(from:0,to:records.count,by:8192) {
                ApprovalFixture.send(records.subdata(in:i..<min(i+8192,records.count)).base64EncodedString())
            }
        }
    }
    static func main() async {
        do { try await run() }
        catch let failure as Stop {
            let phase = "invalid-" + String(describing:failure)
            #if SC_SDK_PROBES
            var refusal = Reply(phase:phase)
            switch failure {
            case .earlyCapture: refusal.permissions = capture.firstExcursion
            case .earlyRender: refusal.permissions = render.firstExcursion
            default: break
            }
            #else
            let refusal = Reply(phase:phase)
            #endif
            try? emit(refusal)
            exit(1)
        }
        catch { try? emit(Reply(phase:"invalid")); exit(1) }
    }

    @concurrent static func run() async throws {
        guard isatty(STDIN_FILENO) == 0, isatty(STDOUT_FILENO) == 0, CommandLine.arguments.count == 5,
              let slot = UInt8(CommandLine.arguments[1]), let initiator = UInt8(CommandLine.arguments[2]),
              let port = UInt16(CommandLine.arguments[3]), port >= 1024, String(port) == CommandLine.arguments[3],
              let approvalPort = UInt16(CommandLine.arguments[4]), approvalPort >= 1024,
              String(approvalPort) == CommandLine.arguments[4] else { throw Stop.input }
        #if !SC_PACKAGE
        // Test-only second session using the same synthetic identity. Join
        // without subscribing, publishing, starting an engine or deriving keys.
        if slot == 3 {
            guard (1...2).contains(initiator), let line=readLine(),
                  let token=try JSONDecoder().decode(Request.self,from:Data(line.utf8)).token else { throw Stop.input }
            let audio=AudioManager.shared
            try audio.setEngineAvailability(.none)
            try audio.setManualRenderingMode(true)
            let room=Room()
            let prefix="00000000-0000-4000-8000-00000000000"
            let me=prefix+String(initiator)
            try room.protectedBegin(me:me,other:prefix+String(3-initiator))
            try await room.connect(url:"ws://127.0.0.1:\(port)",token:token,
                                   connectOptions:ConnectOptions(autoSubscribe:false,reconnectAttempts:0))
            guard room.localParticipant.identity?.stringValue == me,
                  room.localParticipant.trackPublications.isEmpty else { throw Stop.input }
            try confirmStop()
            try emit(Reply(phase:"joined"))
            guard let end=readLine(),try JSONDecoder().decode(Request.self,from:Data(end.utf8)).cmd == "close"
            else { throw Stop.input }
            room.protectedFinish()
            await room.disconnect()
            try confirmStop()
            try emit(Reply(phase:"closed"))
            return
        }
        #endif
        var owner: ProtectedAudioCall? = try ProtectedAudioCall()
        guard let spki = owner?.publicKey else { throw Stop.input }
        let approval = "http://127.0.0.1:\(approvalPort)", media = "ws://127.0.0.1:\(port)"
        func describe(_ call: ApprovalV3.Call, _ compared: Data) throws -> CallDescriptor {
            try CallDescriptor(expectedApproval:approval,expectedMedia:media,
                approvalOrigin:call.approvalOrigin,mediaOrigin:call.mediaOrigin,
                id:call.id,initiator:call.initiator,participants:call.participants,
                devices:call.devices,ownSlot:slot,ownKey:call.devices[Int(slot)-1],compared:compared)
        }
        let signed = try await ApprovalFixture.exchange(slot:slot,initiator:initiator,spki:spki,
                                                        approval:approval,origin:media) { [weak owner] call,pair,c,payload,now in
            guard let owner else { throw Stop.input }
            return try await owner.approval(for:describe(call,pair),challengeID:c.challenge,issuedAt:c.issued,
                                            expires:c.expiry,nonce:c.nonce,payload:payload,now:now)
        }
        let consent = try CallConsent(descriptor:describe(signed.call,signed.compared),acceptedSlots:[1,2],
            records:signed.records,submitted:signed.submitted,now:1_800_000_000_000,waitRemaining:50000,
            leaseRemaining:34900,observedAt:signed.observedAt)
        #if !SC_PACKAGE
        #if !SC_SDK_PROBES
        let capture = Probe(), render = Probe()
        #endif
        let audio = AudioManager.shared
        try audio.setEngineAvailability(.none)
        try audio.setManualRenderingMode(true)
        guard audio.isManualRenderingMode else { throw Stop.engine }
        audio.capturePostProcessingDelegate = capture
        audio.renderPreProcessingDelegate = render
        func checkSilence() throws {
            guard capture.early == 0 else { throw Stop.earlyCapture }
            guard render.early == 0 else { throw Stop.earlyRender }
        }
        #endif
        // A peer can leave before release without rejecting a command.
        // Its clean exit must still account for the silent interval.
        func confirmExit() throws {
            try confirmStop()
            #if !SC_PACKAGE
            try checkSilence()
            #endif
        }
        var generation: UInt32 = 1
        var revision: UInt64 = 0
        var session = UUID().uuidString.lowercased()
        var recovery: String?
        var state = ProtectedStage.fresh
        var previous: ProtectedAudioCall.Output?
        #if SC_OBSERVER
        var retired = [StopSample]()
        func sampleStop() async throws -> StopSample {
            try confirmExit()
            let counts = (capture.count, render.count)
            try await Task.sleep(for:.milliseconds(60))
            try confirmExit()
            guard counts == (capture.count, render.count), counts.0 > 0, counts.1 > 0
            else { throw Stop.stillRunning }
            return StopSample(generation:generation, captureCallbacks:counts.0, renderCallbacks:counts.1)
        }
        #endif
        for _ in 0..<3000 {
            guard let line = readLine(), line.utf8.count <= 145000 else { throw Stop.input }
            let request = try JSONDecoder().decode(Request.self,from:Data(line.utf8))
            #if !SC_PACKAGE
            if request.cmd == "drop" {
                weak let releasedOwner = owner
                let baseline = capture.count
                try await Task.sleep(for:.milliseconds(80))
                guard state == .released, audio.engineAvailability.isInputAvailable, capture.count > baseline
                else { throw Stop.noEngine }
                let active = audio.isEngineRunning
                owner = nil
                try await Task.sleep(for:.milliseconds(500))
                guard releasedOwner == nil else { throw Stop.retainedCall }
                guard !audio.isEngineRunning else { throw Stop.stillRunning }
                guard !audio.engineAvailability.isInputAvailable, !audio.engineAvailability.isOutputAvailable
                else { throw Stop.stillEnabled }
                let stopped = (capture.count,render.count)
                try await Task.sleep(for:.milliseconds(60))
                guard stopped == (capture.count,render.count) else { throw Stop.stillRunning }
                try checkSilence()
                try emit(Reply(phase:"dropped",capture:active))
                return
            }
            #endif
            guard let call=owner else { throw Stop.input }
            func grant() -> MediaGrant {
                if request.stale != true { revision += 1 }
                return MediaGrant(callID:signed.call.id,slot:slot,sessionID:request.session ?? session,
                    recoveryID:request.recovery ?? recovery,generation:generation,revision:revision,
                    deadline:ContinuousClock.now.advanced(by:.milliseconds(request.lifetime ?? 34000)),
                    foreground:request.foreground ?? true,intent:request.intent ?? true,
                    permission:request.deny != true,presence:request.presence ?? true)
            }
            do {
                let event: ProtectedAudioCall.Event
                switch request.cmd {
                case "start": event = .start(consent)
                case "wire":
                    guard let bytes = request.data else { throw Stop.input }
                    event = .wire(bytes)
                case "grant":
                    guard let token = request.token else { throw Stop.input }
                    event = .begin(grant(),token:token)
                case "activate": event = .activate(grant())
                case "early-release": event = .release(grant())
                case "release":
                    #if !SC_PACKAGE
                    // Validate the complete silent interval again after release returns.
                    guard state == .confirmed, previous?.inputAdmitted == false,
                          previous?.playoutAdmitted == false else { throw Stop.preRelease }
                    guard capture.count > 0 else { throw Stop.noCapture }
                    guard render.count > 0 else { throw Stop.noRender }
                    try checkSilence()
                    #if SC_SDK_PROBES
                    let ticket = releaseTicket()
                    guard ticket != 0 else { throw Stop.missingEvidence }
                    capture.observeRelease(ticket)
                    render.observeRelease(ticket)
                    #endif
                    #endif
                    event = .release(grant())
                case "poll": event = .poll
                case "renew": event = .renew(grant())
                case "finish": event = .finish
                case "eof": event = .endOfStream
                #if !SC_PACKAGE
                #if SC_SDK_PROBES
                case "shorter-preflight", "token-refresh-expiry":
                    guard state == .released else { throw Stop.phase }
                    try await call.fixturePreflight(grant(), refresh:request.cmd == "token-refresh-expiry")
                    try emit(Reply(phase:"expired"))
                    continue
                case "sdk-before-watch":
                    guard state == .tracking else { throw Stop.phase }
                    try await call.fixtureBeforeWatch()
                    try emit(Reply(phase:"retired"))
                    continue
                case "sdk-event":
                    guard let fault=request.race, state == .released || state == .pausing else { throw Stop.phase }
                    let survived = try await call.fixtureSDKEvent(fault)
                    try emit(Reply(phase: survived ? "alive" : "retired"))
                    continue
                #endif
                case "interrupt":
                    guard state == .released else { throw Stop.phase }
                    call.revoke()
                    try emit(Reply(phase:"revoking"))
                    continue
                case "block":
                    guard state == .released else { throw Stop.phase }
                    try audio.setEngineAvailability(.none)
                    try emit(Reply(phase:"blocked"))
                    continue
                case "block-main-lease", "block-main-progress":
                    guard state == .released, let progress = previous?.duplexProgress?.at else { throw Stop.phase }
                    try await blockMain(lease:request.cmd == "block-main-lease", progress:progress,
                                        capture:capture, render:render)
                    try emit(Reply(phase:"quiet"))
                    continue
                case "quiet":
                    // Observe the engine before re-entering the call actor.
                    guard !audio.isEngineRunning, !audio.engineAvailability.isInputAvailable,
                          !audio.engineAvailability.isOutputAvailable else { throw Stop.engine }
                    let stopped = (capture.count,render.count)
                    try await Task.sleep(for:.milliseconds(60))
                    guard stopped == (capture.count,render.count) else { throw Stop.stillRunning }
                    try emit(Reply(phase:"quiet"))
                    continue
                #endif
                case "pause": event = .pause
                case "replace":
                    guard let token = request.token else { throw Stop.input }
                    #if SC_OBSERVER
                    guard state == (slot == initiator ? .parked : .replacing) else { throw Stop.phase }
                    retired.append(try await sampleStop())
                    #endif
                    generation += 1
                    let next = UUID().uuidString.lowercased()
                    guard next != session, request.session == nil else { throw Stop.input }
                    session = next
                    #if !SC_PACKAGE
                    try checkSilence()
                    capture.reset()
                    render.reset()
                    #endif
                    event = .replaced(grant(),token:token)
                case "available":
                    recovery = request.recovery
                    event = .available(grant())
                case "resume": event = .resume(grant())
                #if !SC_PACKAGE
                #if SC_OBSERVER
                case "drain":
                    guard state == .released, endInput(generation) else { throw Stop.phase }
                    event = .poll
                #endif
                case "feed":
                    guard state == .released, previous?.inputAdmitted == true else { throw Stop.phase }
                    guard audio.isManualRenderingMode else { throw Stop.engine }
                    guard let sample = request.data, sample.count == 96000 else { throw Stop.input }
                    try checkSilence()
                    let blocks = request.blocks ?? 362
                    #if SC_OBSERVER
                    // An older controller must not silently run the observer
                    // without scheduling its measured synthetic feeds.
                    guard request.restartClock == true else { throw Stop.missingEvidence }
                    #endif
                    #if SC_SDK_PROBES || SC_OBSERVER
                    var transport: UnsafeMutableRawPointer?
                    if request.restartClock == true {
                        transport = beginRestartTransport()
                        guard transport != nil else { throw Stop.missingEvidence }
                        capture.requestRestartScheduling()
                    }
                    defer { if let transport { _ = endRestartTransport(transport) } }
                    #endif
                    try await feed(sample,blocks:blocks,capture:capture,call:call)
                    let input = capture.finish()
                    let readings = [("input",input), ("samples",render.finish())]
                    #if SC_SDK_PROBES || SC_OBSERVER
                    if let active = transport {
                        transport = nil
                        guard endRestartTransport(active) == 1, input.scheduling == .ready else { throw Stop.missingEvidence }
                    }
                    #endif
                    for (side,reading) in readings {
                        let bytes = reading.samples.withUnsafeBytes { Data($0) }
                        var reply = Reply(phase:side,early:reading.early,width:reading.width,
                                          blocks:reading.count,frames:reading.samples.count)
                        reply.times = reading.times
                        #if SC_SDK_PROBES || SC_OBSERVER
                        reply.restartClock = request.restartClock
                        #endif
                        try emit(reply)
                        for i in stride(from:0,to:bytes.count,by:8192) {
                            ApprovalFixture.send(bytes.subdata(in:i..<min(i+8192,bytes.count)).base64EncodedString())
                        }
                    }
                    event = .poll
                #endif
                case "revoke": call.revoke(); event = .poll
                case "close":
                    guard await call.close() else { throw Stop.engine }
                    try confirmExit()
                    try emit(Reply(phase:"closed"))
                    return
                default: throw Stop.input
                }
                if let race=request.race {
                    guard case .wire = event, state == .matching else { throw Stop.phase }
                    let task = Task { try await call.advance(event) }
                    // The loopback server has to acknowledge a pending
                    // request. Fixed sleeps can cancel before connect begins.
                    guard readLine() == "request-observed" else { throw Stop.input }
                    let start = ContinuousClock.now
                    switch race {
                    case "cancel": task.cancel()
                    case "close": guard await call.close() else { throw Stop.engine }
                    case "overlap":
                        if (try? await call.advance(.poll)) != nil { throw Stop.phase }
                    default: throw Stop.input
                    }
                    guard (try? await task.value) == nil, await call.close() else { throw Stop.engine }
                    try confirmExit()
                    let d=start.duration(to:.now).components
                    try emit(Reply(phase:"interrupted",blocks:Int(d.seconds*1000+d.attoseconds/1_000_000_000_000_000)))
                    return
                }
                let result = try await call.advance(event)
                // The synthetic runner always uses manual rendering, including
                // after RECEIPT. Real input belongs to the app only.
                guard !result.systemInputRunning else { throw Stop.engine }
                #if !SC_PACKAGE
                if case .release = event {
                    guard result.phase == .released, result.inputAdmitted else { throw Stop.admission }
                    try checkSilence()
                    try capture.measure(refusing: .earlyCapture)
                    try render.measure(refusing: .earlyRender)
                }
                #endif
                previous = result
                state = result.phase
                guard state == .released || (!result.inputAdmitted && !result.playoutAdmitted) else { throw Stop.phase }
                if state == .closed {
                    guard result.end != nil, !result.wire.isEmpty, await call.close(), await call.close(),
                          let stop = await call.retirement, stop.generation == result.generation,
                          stop.sealed == result.sealed, stop.sent == result.sent,
                          stop.received == result.received, stop.inserted == result.inserted
                    else { throw Stop.engine }
                    try confirmExit()
                    #if SC_OBSERVER
                    guard stop.released else { throw Stop.phase }
                    retired.append(try await sampleStop())
                    try send(result,retired:retired)
                    #else
                    try send(result)
                    #endif
                    return
                }
                try send(result)
            } catch {
                guard await call.close() else { throw Stop.engine }
                try confirmExit()
                if error is Stop { throw error }
                let label = String(describing:error)
                let safe = label.utf8.count <= 18 && label.allSatisfy(\.isLetter) ? label : "sdk"
                #if SC_SDK_PROBES
                try emit(Reply(phase:"refused-" + safe,blocks:await call.fixtureStatus(),
                               checkpoint:await call.retirement?.checkpoint))
                #else
                try emit(Reply(phase:"refused-" + safe))
                #endif
                return
            }
        }
        throw Stop.input
    }

    static func confirmStop() throws {
        #if !SC_PACKAGE
        let audio=AudioManager.shared
        guard !audio.isEngineRunning, !audio.engineAvailability.isInputAvailable,
              !audio.engineAvailability.isOutputAvailable else { throw Stop.engine }
        #endif
    }

    #if !SC_PACKAGE
    // Keep the simulator main actor occupied through both observations.
    // Neither test endpoint supplies a poll, revoke or End to cause the stop.
    @MainActor static func blockMain(lease: Bool, progress: ContinuousClock.Instant,
                                     capture: Probe, render: Probe) throws {
        MainActor.preconditionIsolated()
        guard ContinuousClock.now < progress + .milliseconds(350), AudioManager.shared.engineAvailability.isInputAvailable,
              capture.count > 0, render.count > 0 else { throw Stop.noEngine }
        Thread.sleep(forTimeInterval:lease ? 0.90 : 2.25)
        try confirmStop()
        let counts = (capture.count,render.count)
        Thread.sleep(forTimeInterval:0.06)
        try confirmStop()
        guard counts == (capture.count,render.count),
              ContinuousClock.now < progress + .milliseconds(lease ? 1900 : 3200)
        else { throw Stop.stillRunning }
    }

    static func feed(_ data: Data, blocks: Int, capture: Probe, call: ProtectedAudioCall) async throws {
        guard (1...362).contains(blocks), let format = AVAudioFormat(standardFormatWithSampleRate:48000,channels:1)
        else { throw Stop.input }
        let pcm = data.withUnsafeBytes { Array($0.bindMemory(to:Int16.self)) }
        let baseline = capture.count
        let deadline = ContinuousClock.now.advanced(by:.seconds(12))
        // The mixer starts its player on the first capture. Prepare the
        // complete finite reference before starting it. Each call schedules
        // at most 9,600 of the converter's 10,240 frames at 48 kHz.
        let buffers = try stride(from:0,to:blocks,by:10).map { first in
            let count = min(10, blocks-first)
            let length = AVAudioFrameCount(count*960)
            guard let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:length),
                  let channel = buffer.floatChannelData?[0] else { throw Stop.input }
            buffer.frameLength = length
            for offset in 0..<count {
                let block = (first+offset)/7
                for j in 0..<960 {
                    channel[offset*960+j] = block < 50 ? Float(pcm[block*960+j])/32768 : 0
                }
            }
            return buffer
        }
        for buffer in buffers { AudioManager.shared.mixer.capture(appAudio:buffer) }
        // Measure all input and output, including scheduling delays.
        var next = ContinuousClock.now
        while capture.count < baseline + 2 * blocks {
            guard ContinuousClock.now < deadline else { throw Stop.delay }
            if ContinuousClock.now >= next {
                let sample = try await call.advance(.poll)
                guard sample.phase == .released, sample.wire.isEmpty, sample.inputAdmitted,
                      !sample.systemInputRunning else { throw Stop.phase }
                next = .now + .milliseconds(120)
            }
            try await Task.sleep(for:.milliseconds(4))
        }
        try await Task.sleep(for:.milliseconds(250))
    }
    #endif
}
