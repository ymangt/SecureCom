#if DEBUG || SC_CAPTURE
import CryptoKit
import MachO
import Foundation
import SwiftUI
import AVFAudio
import Network

// Only typed, bounded observations enter the queue. All capture state is main-actor owned.
nonisolated enum RunEventKind: String, Codable {
    case begin, end, onset, cutoff, marker, challenge, signatureBytes, scene, unlock, installation, eligibility, storage, binding, restoredEnd
    case tap, intent, refused, operation, completed, failed, discarded, cancel, wait, resume, skipped
    case send, response, transport, decoded, applied, stale, render, face, key, signature, revalidate
    case callReady, pauseTrigger, watch, readiness, prepare, roomInit, firstProgress, stopInput, peerPause, peerResume, engineWait, engineSwitch, firstPackets, transmitCutoff
    case audioIntent, permission, connect, input, publish, sample, incoming, outgoing, reconnect, disconnected
    case suspend, worker, disconnect, engine, stopped, routeChange, interruption, path
    case approvalSubmission, authorityResult, recordVerification, handshake, bilateralAccept, attemptCanceled, audioOff
}

nonisolated enum Cause: String, Codable {
    case attached, remote, expired, privacy, change, heartbeat, interrupted
    case register, start, approve, end, retry, retryStop, join, poll, foreground, background, inactive, active
    case invalidBinding, storage, keyUnavailable, unsupportedDevice, faceIDRequired, lockedOut, passcodeRequired
    case biometryUnavailable, canceled, generation, revision, busy, unavailable, denied, stale, timeout, offline
    case decode, unknown, started, success, failure, missing, restored, pending, saved, absent, simulator, required, optional
    case session, registration, submitted, automatic, explicit, cleared, connected, unconfirmed, confirmed
    case completedSuspension, recommendation, speaker, builtIn, bluetooth, wired, other, wifi, cellular, unsatisfied, began, ended, waiting
}

nonisolated enum Endpoint: String, Codable {
    case calibrate, register, call, challenge, approve, approvalRecord, relayPush, relayPull, token, hangup, state, other
}

nonisolated struct RunEvent: Codable, Sendable {
    var v = 2
    let run, source, epoch: String
    let seq, wall: Int
    let ms: Double
    let kind: RunEventKind
    let reason: Cause?
    var op: Int?
    var deadline: Int?
    var call, req, challenge, appliedRequest: String? // only aliases generated below
    var route: Endpoint?
    var status, bytes, count, generation, revision, attempt, drops, mark, track, streams: Int?
    var packets: UInt64?
    var sampleUs, durationMs: Double?
    var mic, live, granted, ended, removal, closure, fresh, intent, running, input, local, peer: Bool?
    var slot: Int?
    var required, optional, peerRequired, peerOptional: SignatureResult?
    var termination: CallEndReason?
    var build, os, mode, imageUUID, version: String?
}

extension RunEvent {
    nonisolated var valid: Bool {
        guard (v == 1 || v == 2), seq > 0, seq <= 9007199254740991, wall > 0, wall <= 9007199254740991,
              ms.isFinite, ms >= 0, ms <= 9007199254740991, run.scHex(), epoch.scHex(),
              ["A","B"].contains(source), [call,req,challenge,appliedRequest].allSatisfy({ $0?.scHex(24) != false }),
              [op, deadline, status, bytes, count, generation, revision, attempt, drops, mark, track, streams, slot]
                .allSatisfy({ ($0 ?? 0) >= 0 && ($0 ?? 0) <= 9007199254740991 }),
              (packets ?? 0) <= 9007199254740991,
              [sampleUs,durationMs].allSatisfy({ ($0 ?? 0).isFinite && ($0 ?? 0) >= 0 && ($0 ?? 0) <= 9007199254740991 }),
              status.map({ (100...599).contains($0) }) != false, slot.map({ [1,2].contains($0) }) != false
        else { return false }
        if v == 1, route == .approvalRecord || route == .relayPush || route == .relayPull { return false }
        if v == 1, termination == .invitationExpired { return false }
        if v == 2, route == .register { return false }
        if let verdict = validAttempt { return verdict }
        if kind == .begin {
            return build?.scHex(64) == true && imageUUID?.scHex() != false
                && (version == nil || version?.range(of:#"^[0-9]{1,5}(\.[0-9]{1,5}){0,3}$"#, options:.regularExpression) != nil) && ["simulator","phone"].contains(mode ?? "")
                && os?.range(of: #"^[0-9]{1,3}(\.[0-9]{1,3}){1,3}$"#, options:.regularExpression) != nil
        }
        return imageUUID == nil && version == nil && build == nil && os == nil && mode == nil && (kind != .end || drops != nil)
            && (kind != .send || (req != nil && route != nil)) && (kind != .marker || (mark ?? 0) > 0)
    }

    // New attempt observations have a narrower vocabulary than the older UI
    // events. A successful handshake does not imply bilateral acceptance.
    private nonisolated var validAttempt: Bool? {
        let permitted: [Cause]
        switch kind {
        case .approvalSubmission: permitted = [.submitted, .failure]
        case .authorityResult: permitted = [.confirmed, .denied, .unknown, .expired]
        case .recordVerification: permitted = [.success, .failure]
        case .handshake: permitted = [.started, .confirmed, .failure]
        case .bilateralAccept: permitted = [.success]
        case .attemptCanceled: permitted = [.canceled, .expired, .timeout, .failure]
        case .audioOff: permitted = [.confirmed]
        default: return nil
        }
        guard v == 2, let reason, permitted.contains(reason), (op ?? 0) > 0, call != nil,
              route == nil, req == nil, challenge == nil, appliedRequest == nil, status == nil,
              bytes == nil, count == nil, generation == nil, revision == nil, attempt == nil,
              drops == nil, mark == nil, track == nil, streams == nil, packets == nil, sampleUs == nil,
              durationMs == nil, granted == nil, ended == nil, removal == nil, closure == nil,
              fresh == nil, intent == nil, input == nil, local == nil, peer == nil,
              required == nil, optional == nil, peerRequired == nil, peerOptional == nil, termination == nil,
              build == nil, os == nil, mode == nil, imageUUID == nil, version == nil,
              (kind == .recordVerification) == (slot != nil),
              deadline == nil || kind == .attemptCanceled else { return false }
        if kind == .audioOff { return mic == false && live == false && running == false }
        return mic == nil && live == nil && running == nil
    }

    mutating func state(_ value: CallState, person: Person?) {
        ended = value.ended
        granted = value.roomAccess
        removal = value.participantRemovalPending
        closure = value.roomClosurePending
        termination = value.termination?.reason
        guard let person else { return }
        local = value.initiator == person
        peer = value.termination?.by == person.peer
        required = value.results[person.rawValue]?.mlDsa
        optional = value.results[person.rawValue]?.ecdsa
        peerRequired = value.results[person.peer.rawValue]?.mlDsa
        peerOptional = value.results[person.peer.rawValue]?.ecdsa
    }
}

@Observable
final class Diagnostics {
    static let registry = CaptureRegistry()
    static var current: Diagnostics? {
        get {
            let active = registry.active
            return owningEpoch == nil || active?.epoch == owningEpoch ? active : nil
        }
        set { registry.active = newValue }
    }
    @TaskLocal static var owningEpoch: String?
    @ObservationIgnored var controlTask: Task<Void,Never>?
    @ObservationIgnored var limitTask: Task<Void,Never>?
    @ObservationIgnored var probeTask: Task<Void,Never>?
    var invitation: CollectionTicket?
    private(set) var automaticTransfer: TransferConsent?
    var canStop: Bool {
        (!closing && !finished) || automaticTransfer?.isPending == true
    }
    var connection = "Waiting for Mac"
    var build: String?
    var remoteMark = 0
    @TaskLocal static var operation: Int?
    let source: String
    let run: String
    let epoch: String
    private let approvedServer: URL?
    private let origin = ContinuousClock.now
    @ObservationIgnored var sequence = 0
    @ObservationIgnored private var operationNumber = 0
    private(set) var mark = 0
    private(set) var drops = 0
    private(set) var ready = false
    private(set) var closing = false
    private(set) var finished = false
    private(set) var failed = false
    private(set) var deletionFailed = false
    private(set) var deleted = false
    private let pipe: AsyncStream<RunEvent>.Continuation
    private let path = NWPathMonitor()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var writer: Task<Void, Never>?

    static func join(_ ticket: CollectionTicket, server: URL, attached: Bool) -> Diagnostics? {
        guard ticket.valid, ticket.approval == server, !ticket.recovery, (try? ticket.consume()) != nil,
              let log = Diagnostics(run:ticket.run,source:ticket.source,server:ticket.approval,epoch:ticket.epoch)
        else { return nil }
        log.participate(ticket,attached:attached)
        return log
    }

    init?(run: String, source: String, server: URL? = nil, directory: URL? = nil, epoch: String? = nil, capacity: Int = 128) {
        guard ["A","B"].contains(source), run.utf8.count == 32,
              run.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        self.epoch = epoch ?? Self.makeDiagnosticID()
        self.run = run
        approvedServer = server
        self.source = source
        let (events, continuation) = AsyncStream.makeStream(of: RunEvent.self, bufferingPolicy: .bufferingOldest(capacity))
        pipe = continuation
        let name = "\(source)-\(self.epoch).ndjson"
        let destination = directory ?? Self.folder(for: run)
        writer = Task { @concurrent [weak self] in
            do {
                try await Self.write(events, directory: destination, name: name) { [weak self] value in self?.build = value; self?.ready = true }
                await self?.didFinish(true)
            } catch {
                continuation.finish()
                await self?.didFinish(false)
            }
        }
        record(.begin) { event in
            let version = ProcessInfo.processInfo.operatingSystemVersion
            event.os = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
            #if targetEnvironment(simulator)
            event.mode = "simulator"
            #else
            event.mode = "phone"
            #endif
        }
        if directory == nil { observeSystem() }
    }

    static func folder(for run: String) -> URL {
        URL.applicationSupportDirectory.appending(path: "Diagnostics").appending(path: run)
    }

    func deleteRun() async {
        guard finished, !deleted, !Self.registry.recovering.contains(run) else { return }
        do {
            try await Self.erase(Self.folder(for: run))
            deleted = true
        } catch {
            deletionFailed = true
        }
    }

    @concurrent
    static func erase(_ directory: URL) async throws {
        try FileManager.default.removeItem(at: directory)
        if FileManager.default.fileExists(atPath: directory.path) { throw CocoaError(.fileWriteUnknown) }
    }

    // Mach-O UUID of the app executable, never a device or installation identifier.
    nonisolated static func executableUUID() -> String? {
        guard let header = _dyld_get_image_header(0), header.pointee.magic == MH_MAGIC_64 else { return nil }
        var pointer = UnsafeRawPointer(header).advanced(by:MemoryLayout<mach_header_64>.size)
        for _ in 0..<header.pointee.ncmds {
            let command = pointer.loadUnaligned(as:load_command.self)
            if command.cmd == LC_UUID {
                let value = pointer.loadUnaligned(as:uuid_command.self)
                return UUID(uuid:value.uuid).uuidString.lowercased().replacingOccurrences(of:"-",with:"")
            }
            pointer = pointer.advanced(by:Int(command.cmdsize))
        }
        return nil
    }

    @concurrent
    private static func write(_ events: AsyncStream<RunEvent>, directory: URL, name: String,
                              ready: @MainActor @Sendable (String) -> Void) async throws {
        var folder = directory
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        let url = folder.appending(path: name)
        try Data().write(to: url, options: [.withoutOverwriting, .completeFileProtectionUnlessOpen])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        let encoder = JSONEncoder()
        for await var event in events {
            if event.kind == .begin {
                guard let executable = Bundle.main.executableURL else { throw CocoaError(.fileNoSuchFile) }
                event.imageUUID = executableUUID()
                event.version = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String
                let debug = executable.appendingPathExtension("debug.dylib")
                let data = try Data(contentsOf: fm.fileExists(atPath: debug.path) ? debug : executable, options: .mappedIfSafe)
                event.build = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
            guard event.valid else { throw CocoaError(.fileWriteUnknown) }
            var data = try encoder.encode(event)
            data.append(10)
            try file.write(contentsOf: data)
            if event.kind == .begin { await ready(event.build!) }
        }
        try file.synchronize()
    }

    private func didFinish(_ ok: Bool) {
        failed = !ok
        finished = true
        path.cancel()
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers.removeAll()
    }

    func stop(_ reason: Cause = .privacy) {
        if reason == .privacy, let transfer = automaticTransfer {
            guard transfer.isPending else { return }
            transfer.cancel()
            connection = transfer.cancellationStatus
            withhold()
            return
        }
        guard !closing, !finished else { return }
        if reason == .remote {
            automaticTransfer = TransferConsent()
            record(.cutoff,reason)
        }
        record(.end,reason) { $0.drops = drops }
        limitTask?.cancel()
        probeTask?.cancel()
        closing = true
        pipe.finish()
        if reason != .remote {
            connection = "Kept locally"
            withhold()
        }
    }

    private func withhold() {
        controlTask?.cancel()
        guard let invitation else { return }
        Task {
            let wire = DiagnosticTransfer(invitation)
            defer { wire.cancel() }
            _ = try? await wire.control(Health(state:"withheld"))
        }
    }

    func drain() async { await writer?.value }

    func nextMarker() {
        mark += 1
        record(.marker) { $0.mark = mark }
    }

    // Log epochs and request labels share a 32-character lowercase hex format.
    private static func makeDiagnosticID() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    func alias(_ value: String) -> String {
        SHA256.hash(data: Data((run + ":" + value).utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    func link(_ request: inout URLRequest, server: URL? = nil) -> String? {
        guard !closing, !finished, let path = request.url?.lastPathComponent,
              path != "register", path != "directory" else { return nil }
        let observationID = Self.makeDiagnosticID()
        var allowed = approvedServer != nil && approvedServer == server
        #if targetEnvironment(simulator)
        if approvedServer == nil && ["127.0.0.1", "localhost"].contains(server?.host ?? "") { allowed = true }
        #endif
        if allowed {
            request.setValue("\(run).\(source).\(observationID)", forHTTPHeaderField: "X-SC-Observation")
        }
        return alias(observationID)
    }

    func withOperation(_ body: @MainActor () async -> Void) async {
        await Self.$owningEpoch.withValue(epoch) {
            await Self.$operation.withValue(nextOperation()) { await body() }
        }
    }

    func nextOperation() -> Int {
        operationNumber += 1
        return operationNumber
    }

    func record(_ kind: RunEventKind, _ reason: Cause? = nil, call: String? = nil,
                _ fields: (inout RunEvent) -> Void = { _ in }) {
        guard !closing, !finished, Self.owningEpoch == nil || Self.owningEpoch == epoch else { return }
        if let invitation, kind != .end && kind != .cutoff && Date() >= invitation.deadline { stop(.expired); return }
        sequence += 1
        if sequence > 30000 && kind != .end { drops += 1; return }
        let elapsed = origin.duration(to: .now).components
        var event = RunEvent(run: run, source: source, epoch: epoch, seq: sequence,
                                wall: Int(Date().timeIntervalSince1970 * 1000),
                                ms: Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15,
                                kind: kind, reason: reason, op: Self.operation, call: call.map(alias))
        fields(&event)
        if case .dropped = pipe.yield(event) { drops += 1 }
    }

    static func error(_ error: Error) -> Cause {
        if error is CancellationError { return .canceled }
        if let url = error as? URLError {
            return url.code == .timedOut ? .timeout : url.code == .notConnectedToInternet ? .offline : .unknown
        }
        guard let issue = error as? IdentityError else { return .unknown }
        switch issue {
        case .invalidBinding, .pendingMismatch, .legacyPending: return .invalidBinding
        case .storage: return .storage
        case .keyUnavailable: return .keyUnavailable
        case .unsupportedDevice: return .unsupportedDevice
        case .faceIDRequired: return .faceIDRequired
        case .lockedOut: return .lockedOut
        case .passcodeRequired: return .passcodeRequired
        case .biometryUnavailable: return .biometryUnavailable
        case .canceled: return .canceled
        }
    }

    private func observeSystem() {
        path.pathUpdateHandler = { [weak self] path in
            let cause: Cause = path.status != .satisfied ? .unsatisfied : path.usesInterfaceType(.wifi) ? .wifi :
                path.usesInterfaceType(.cellular) ? .cellular : .other
            Task { @MainActor [weak self] in self?.record(.path, cause) }
        }
        path.start(queue: DispatchQueue(label: "SecureCom.diagnostic.path"))
        let center = NotificationCenter.default
        var notifications: [(Notification.Name, Cause)] = []
        // The iOS 26 SDK used for Swift analysis has neither notification.
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            notifications.append((AVAudioSession.didBecomeInactiveNotification, .inactive))
            notifications.append((AVAudioSession.resumptionRecommendationNotification, .recommendation))
        }
        #endif
        notifications.append((AVAudioSession.routeChangeNotification, .other))
        for (name, reason) in notifications {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                Task { @MainActor [weak self] in
                    if reason == .other { self?.route() }
                    else { self?.record(.interruption, reason); if reason == .recommendation { self?.calibrate() } }
                }
            })
        }
    }

    func route() {
        switch AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType {
        case .builtInSpeaker: record(.routeChange, .speaker)
        case .builtInReceiver: record(.routeChange, .builtIn)
        case .bluetoothHFP, .bluetoothLE, .bluetoothA2DP: record(.routeChange, .bluetooth)
        case .headphones, .usbAudio: record(.routeChange, .wired)
        default: record(.routeChange, .other)
        }
    }
}

@Observable
final class CaptureRegistry {
    var active: Diagnostics?
    var recovering = Set<String>()
    var recoveryTransfers = [String: TransferConsent]()
    private(set) var manual: (run: String, source: String, server: URL)?
    private var launchChecked = false

    func prepareLaunch(server: URL?, args: [String] = ProcessInfo.processInfo.arguments,
                       allowSimulatorAutomation: Bool = true) {
        let simulator = Self.isSimulator && allowSimulatorAutomation
        guard !launchChecked else { return }
        launchChecked = true
        guard let server, active == nil else { return }
        if let i = args.firstIndex(of: "--sc-managed") {
            // On hardware, keep the invitation unconsumed for explicit approval in Logs.
            if simulator, i+1 < args.count,
               let ticket = CollectionTicket.pending().first(where: { $0.launch == args[i+1] }) {
                active = Diagnostics.join(ticket, server: server, attached: false)
            }
            return
        }
        guard let i = args.firstIndex(of: "--sc-run"), i+2 < args.count,
              args[i+1].scHex(), ["A","B"].contains(args[i+2]) else { return }
        if i+3 < args.count {
            guard URL(string: args[i+3]) == server else { return }
        } else if !simulator { return }
        manual = (args[i+1], args[i+2], server)
        if simulator { startManual(server: server) }
    }

    private nonisolated static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }

    func startManual(server: URL) {
        guard let manual, manual.server == server, active?.finished != false,
              recovering.isEmpty else { return }
        self.manual = nil
        active = Diagnostics(run: manual.run, source: manual.source, server: server)
    }
}
#endif
