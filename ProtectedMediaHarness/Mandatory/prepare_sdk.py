"""Materialize the iOS experiment from the checked Swift SDK, never in Vendor."""
from pathlib import Path
import shutil

root = Path("build/Phase1B/mandatory/work")
project = Path("Vendor/ProtectedSDK/ProtectedSDK.xcodeproj")
for name in ("project.xcproj", "project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
             "xcshareddata/xcschemes/ProtectedSDK.xcscheme"):
    dest = root / project / name
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(project / name, dest)
(root / project.parent / "Sources").mkdir(exist_ok=True)
shutil.copyfile(project.parent / "Sources/Host.swift", root / project.parent / "Sources/Host.swift")
sdk = Path("Vendor/client-sdk-swift")
source = sdk / "Sources/LiveKit"
# All replacements must still match the pinned source exactly once.
def patch(path, before, after):
    file = root / source / path
    data = file.read_text()
    if data.count(before) != 1:
        raise RuntimeError(f"Review SDK source change in {path}")
    file.write_text(data.replace(before, after))

def refuse(path, signature, action=""):
    data = (root / source / path).read_text()
    start = data.index(signature + " {")
    end = data.index("\n    }", start) + len("\n    }")
    patch(path, data[start:end], signature + " {\n        " + action + "throw LiveKitError(.invalidState)\n    }")

if (root / sdk).exists():
    # Avoid stale sources from prior experiments. Only replace our private copy.
    if (root / sdk).resolve() != Path.cwd() / root / sdk:
        raise RuntimeError("Unexpected SDK copy path")
    shutil.rmtree(root / sdk)
shutil.copytree(sdk, root / sdk, ignore=shutil.ignore_patterns(".build", ".swiftpm"))
patch("LiveKit.swift", "var logger: any Logger = OSLogger()", "var logger: any Logger = DisabledLogger()")
patch("Extensions/RTCConfiguration.swift", "result.enableSctpSnap = true", """result.enableSctpSnap = true
        result.cryptoOptions = LKRTCCryptoOptions(srtpEnableGcmCryptoSuites: true,
            srtpPreferGcmCryptoSuites: false, srtpEnableAes128Sha1_32CryptoCipher: false,
            srtpEnableAes128Sha1_80CryptoCipher: true, srtpEnableEncryptedRtpHeaderExtensions: false,
            sframeRequireFrameEncryption: true)
        precondition(result.cryptoOptions?.sframeRequireFrameEncryption == true)""")
patch("Participant/LocalParticipant.swift", "encryption: room.e2eeManager?.frameEncryptionType.toPBType() ?? .none,",
      "encryption: .custom,")
refuse("Participant/LocalParticipant.swift", "func republishAllTracks() async throws",
       "_room?.retireFixture()\n        ")
refuse("Core/Room+Engine.swift",
       "func startReconnect(reason: StartReconnectReason, nextReconnectMode: ReconnectMode? = nil) async throws",
       "retireFixture()\n        ")
patch("Participant/LocalParticipant.swift", "        try checkPermissions(toPublish: track)",
      """        guard track is LocalAudioTrack, track.source == .microphone,
              trackPublications.isEmpty, room.e2eeManager == nil else {
            room.retireFixture()
            throw LiveKitError(.invalidState)
        }
        try checkPermissions(toPublish: track)""")
for signature in ("func publishDtmf(code: UInt32, digit: String) async throws",
                  "func publish(data: Data, options: DataPublishOptions? = nil) async throws",
                  "func publish(videoTrack: LocalVideoTrack, options: VideoPublishOptions? = nil) async throws -> LocalTrackPublication"):
    refuse("Participant/LocalParticipant.swift", "public " + signature)
refuse("Core/Room+DataTrack.swift",
       "func publish(name: String, options: DataTrackPublishOptions? = nil) async throws -> LocalDataTrack")
refuse("Core/Room+Engine.swift", "func send(dataPacket packet: consuming Livekit_DataPacket) async throws")
patch("Core/Room.swift", "        e2eeManager?.enableE2EE(enabled: enabled)", "        retireFixture()")
patch("Core/Room.swift", "set { _state.stage.connection?.e2ee.mutate { $0 = newValue } }",
      "set { retireFixture() }")
def replace_body(name, signature, body):
    text = (root / source / name).read_text()
    start = text.index(signature + " {")
    end = text.index("\n    }", start) + len("\n    }")
    patch(name, text[start:end], signature + " {\n        " + body + "\n    }")

replace_body("E2EE/E2EEManager.swift", "public func setup(room: Room)", "room.retireFixture()")
for direction, kind in (("Sender", "Local"), ("Receiver", "Remote")):
    replace_body("E2EE/E2EEManager.swift",
        f"func addRtp{direction}(publication: {kind}TrackPublication, participantIdentity: Participant.Identity) async",
        "publication.track?.fixtureStop.read { $0 }?()")
tag = "public func startLocalRecording(audioProcessingOptions: AudioProcessingOptions? = nil) throws {"
patch("Audio/Manager/AudioManager.swift", tag, tag + """
        throw LiveKitError(.invalidState)
    }
    internal func fixtureStart(audioProcessingOptions: AudioProcessingOptions?) throws {
        guard isManualRenderingMode, !engineAvailability.isInputAvailable else { throw LiveKitError(.invalidState) }""")
patch("Track/Local/LocalAudioTrack.swift", "try AudioManager.shared.startLocalRecording(",
      "try AudioManager.shared.fixtureStart(")
patch("Track/Local/LocalAudioTrack.swift", "try await LiveKitSDK.ensureMicrophoneAccessForRecording()",
      "throw LiveKitError(.invalidState)")
for side in ("local", "remote"):
    replace_body("Audio/Manager/AudioManager.swift", f"func add({side}AudioRenderer delegate: AudioRenderer)", "return")
refuse("Core/PreConnectAudioBuffer.swift",
       "public func startRecording(timeout: TimeInterval = Constants.timeout, recorder: LocalAudioTrackRecorder? = nil) async throws")
patch("Track/Remote/RemoteAudioTrack.swift", "        _adapter.add(delegate: audioRenderer)",
      """        fixtureStop.read { $0 }?()
    }

    public func fixtureSink(_ audioRenderer: AudioRenderer) {
        guard fixtureStop.read({ $0 }) != nil else { return }
        _adapter.add(delegate: audioRenderer)""")
for signature in [
    "didReceiveRoomMoved response: Livekit_RoomMovedResponse",
    "didUpdateRemoteMute trackSid: Track.Sid, muted: Bool",

]:
    tag = signature + ") async {"
    patch("Core/Room+SignalClientDelegate.swift", tag, tag + "\n        retireFixture()")
# The server refreshes credentials at join. Never adopt a replacement
# token in this single-use fixture. Still retire if already watching a track.
replace_body("Core/Room+SignalClientDelegate.swift",
             "func signalClient(_: SignalClient, didUpdateToken token: String) async",
             "fixtureTokenChanged()")
tag = "didUpdateSubscriptionPermission subscriptionPermission: Livekit_SubscriptionPermissionUpdate) async {"
patch("Core/Room+SignalClientDelegate.swift", tag, tag + """
        if let valid = fixturePermission.read({ $0 }), !valid(subscriptionPermission) {
            retireFixture()
            return
        }""")
tag = "didUpdateTrackStreamStates trackStates: [Livekit_StreamStateInfo]) async {"
patch("Core/Room+SignalClientDelegate.swift", tag, tag + """
        if trackStates.contains(where: { $0.state.toLKType() != .active }) { retireFixture() }""")
patch("Core/Room.swift", "    public var sid: Sid? { _state.sid }", """    public var sid: Sid? { _state.sid }
    private let fixtureStop = StateSync<(@Sendable () -> Void)?>(nil)
    let fixtureUpdate = StateSync<(@Sendable (Livekit_ParticipantInfo) -> Bool)?>(nil)
    let fixtureAwaitingTrack = StateSync<(@Sendable (String, String, [String]) -> Bool)?>(nil)
    let fixtureSeen = StateSync<[String: (String, String?)]>([:])
    let fixtureRemovals = StateSync<Int>(0)
    let fixturePermission = StateSync<(@Sendable (Livekit_SubscriptionPermissionUpdate) -> Bool)?>(nil)
    let fixtureCause = StateSync<String?>(nil)""")
patch("Track/Track.swift", "    let _state: StateSync<State>", """    let _state: StateSync<State>
    let fixtureStop = StateSync<(@Sendable () -> Void)?>(nil)""")
for endpoint in ["Sender", "Receiver"]:
    signature = f"func set(transport: Transport?, rtp{endpoint}: RTC{endpoint}?) async {{"
    patch("Track/Track.swift", signature, signature + "\n        fixtureStop.read { $0 }?()")
for participant, signature in [
    ("LocalParticipant", "func _unpublish(publication: LocalTrackPublication, notify _notify: Bool, stopTrack: Bool) async throws {"),
    ("RemoteParticipant", "func unpublish(publication: RemoteTrackPublication, notify _notify: Bool = true) async throws {"),
]:
    patch("Participant/" + participant + ".swift", signature,
          signature + "\n        publication.track?.fixtureStop.read { $0 }?()")
for signature in ["public func disconnect() async {", "isFullReconnect: Bool = false) async\n    {"]:
    patch("Core/Room.swift", signature, signature + "\n        retireFixture()")
for delegate, reason in [("SignalClient", "websocket"), ("Transport", "transport")]:
    task = "Task {\n                do {\n                    try await startReconnect(reason: ." + reason + ")"
    patch("Core/Room+" + delegate + "Delegate.swift", task, "retireFixture()\n            " + task)
for delegate, signature in [
    ("SignalClient", "didReceiveLeave action: Livekit_LeaveRequest_Action, reason: Livekit_DisconnectReason, regions: Livekit_RegionSettings?) async {"),
    ("SignalClient", "didUnpublishLocalTrack localTrack: Livekit_TrackUnpublishedResponse) async {"),
    ("Transport", "didRemoveTrackWithId trackId: String) {"),
]:
    patch("Core/Room+" + delegate + "Delegate.swift", signature, signature + "\n        retireFixture()")
tag = "            await engine(self, didRemoveTrackWithId: trackId)"
patch("Core/Room+TransportDelegate.swift", tag, tag + """
            self.fixtureRemovals.mutate { $0 += 1 }""")
tag = "didAddTrack track: RTCMediaTrack, rtpReceiver: RTCReceiver, streamIds: [String]) {"
patch("Core/Room+TransportDelegate.swift", tag, tag + """
        guard transport.target == _state.transport?.subscriber.target,
              fixtureAcceptsTrack(track.trackId, kind: track.kind, streams: streamIds)
        else { retireFixture(); return }""")
patch("Core/Room+SignalClientDelegate.swift", "        var disconnectedParticipantIdentities = [Participant.Identity]()",
      """        if !fixtureUpdate.read({ check in check.map { participants.allSatisfy($0) } ?? true }) {
            retireFixture()
            return
        }
        var disconnectedParticipantIdentities = [Participant.Identity]()""")
# A fresh Room starts with cleanUp before opening its first signaling socket.
tag = "        let preparedRegion = consumePreparedRegion(for: providedUrl)\n\n        await cleanUp()"
patch("Core/Room.swift", tag, tag + "\n        fixtureCause.mutate { $0 = nil }")
patch("Core/Room.swift", "        var sid: Sid?", "        var fixtureTrailer = Data()\n        var sid: Sid?")
tag = "        if case let .join(joinResponse) = connectResponse {"
patch("Core/Room+SignalClientDelegate.swift",tag,tag+"""
            guard joinResponse.otherParticipants.count <= 1,
                  fixtureUpdate.read({ check in
                      guard let check else { return false }
                      return check(joinResponse.participant) && joinResponse.otherParticipants.allSatisfy(check)
                  }) else { retireFixture("participants"); return }""")
patch("Core/Room+SignalClientDelegate.swift", "$0.apply(roomInfo: joinResponse.room)",
      "$0.fixtureTrailer = joinResponse.sifTrailer\n                $0.apply(roomInfo: joinResponse.room)")
with (root / source / "Core/Room.swift").open("a") as file:
    file.write("""
extension Room {
    // Only fixed, short test fields. Use the pinned generated nanopb reader
    // and the live participant delegate, including before subscription.
    public func fixtureUpdateTrial(_ mode: String, identity: String, participant: String, sid: String) async -> Bool {
        guard let accept = fixtureUpdate.read({ $0 }),
              [identity,participant,sid].allSatisfy({ $0.utf8.count < 64 }) else { return false }
        func field(_ tag: UInt8, _ value: [UInt8]) -> [UInt8] {
            [tag,UInt8(value.count)] + value
        }
        if mode == "token" {
            await signalClient(signalClient, didUpdateToken: "unused")
            return true
        }
        if mode == "permission" {
            let ids = field(10,Array(participant.utf8)) + field(18,Array(sid.utf8))
            guard let validate = fixturePermission.read({ $0 }),
                  let valid = try? Livekit_SubscriptionPermissionUpdate(serializedBytes: ids + [24,1]),
                  let revoked = try? Livekit_SubscriptionPermissionUpdate(serializedBytes: ids + [24,0]),
                  validate(valid), !validate(revoked) else { return false }
            await signalClient(signalClient, didUpdateSubscriptionPermission: revoked)
            return true
        }
        func make(_ change: String) throws -> Livekit_ParticipantInfo {
            var bytes = field(10,Array((change == "sid" ? "other" : participant).utf8))
            bytes += field(18,Array((change == "identity" ? "unexpected" : identity).utf8))
            bytes += [24,2] // active
            var track = field(10,Array(sid.utf8))
            track += [16,0,32,change == "muted" ? 1 : 0] // audio, muted
            track += [72,change == "source" ? 1 : 2] // source
            track += [128,1,change == "none" ? 0 : 2] // encryption
            bytes += field(34,track)
            if change == "extra" { bytes += field(34,track) }
            return try Livekit_ParticipantInfo(serializedBytes: bytes)
        }
        guard let valid = try? make(""), accept(valid),
              let invalid = try? make(mode), !accept(invalid) else { return false }
        await signalClient(signalClient, didUpdateParticipants: [invalid])
        return true
    }
    func fixtureTokenChanged() {
        if fixtureStop.read({ $0 }) != nil { retireFixture("token") }
    }
    public var fixtureTrailer: Data { _state.fixtureTrailer }
    public func fixtureBegin(me: String, other: String) {
        fixtureStop.mutate { $0 = nil }
        fixtureCause.mutate { $0 = nil }
        fixtureSeen.mutate { $0.removeAll() }
        fixturePermission.mutate { $0 = { _ in false } }
        fixtureUpdate.mutate { check in
            check = { [fixtureSeen] info in
                guard info.identity == me || info.identity == other, !info.sid.isEmpty,
                      info.state == .joining || info.state == .joined || info.state == .active,
                      info.tracks.count <= 1 else { return false }
                if let track = info.tracks.first {
                    guard !track.sid.isEmpty, track.type == .audio, track.source == .microphone,
                          !track.muted, track.encryption == .custom else { return false }
                }
                return fixtureSeen.mutate { seen in
                    let sid = info.tracks.first?.sid
                    if let old = seen[info.identity], old.0 != info.sid || (old.1 != nil && old.1 != sid) {
                        return false
                    }
                    seen[info.identity] = (info.sid, sid)
                    return true
                }
            }
        }
    }
    func fixtureAcceptsTrack(_ id: String, kind: String, streams: [String]) -> Bool {
        fixtureAwaitingTrack.mutate { waiting in
            defer { waiting = nil }
            return waiting?(id, kind, streams) == true
        }
    }
    public func fixtureRejectObsoleteTrack() {
        if !fixtureAcceptsTrack("obsolete", kind: "audio", streams: ["obsolete"]) {
            retireFixture("addtrack")
        }
    }
    public func fixtureWatch(local: Track, owner: String, other: String,
                             peerSID: String, trackSID: String, localSID: String,
                             retire: @escaping @Sendable () -> Void) {
        fixtureStop.mutate { $0 = retire }
        if fixtureCause.read({ $0 }) != nil { retire(); return }
        local.fixtureStop.mutate { $0 = retire }
        fixtureAwaitingTrack.mutate { waiting in
            waiting = { id, kind, streams in
                guard kind == "audio", streams.count == 1, let stream = streams.first,
                      !stream.isEmpty, !stream.hasPrefix("|"), stream.split(separator: "|").count <= 2
                else { return false }
                let ids = parse(streamId: stream)
                return ids.participantSid.stringValue == peerSID && (ids.trackId?.stringValue ?? id) == trackSID
            }
        }
        fixturePermission.mutate { validate in
            validate = { value in
                value.allowed && value.participantSid == peerSID && value.trackSid == trackSID
            }
        }
        let me = localParticipant.identity?.stringValue
        fixtureUpdate.mutate { check in
            check = { info in
                let mine = info.identity == me
                guard info.state == .active, mine || info.identity == other,
                      info.sid == (mine ? owner : peerSID), info.tracks.count == 1,
                      let track = info.tracks.first else { return false }
                return track.sid == (mine ? localSID : trackSID) && track.type == .audio &&
                    !track.muted && track.source == .microphone && track.encryption == .custom
            }
        }
        if !fixtureSeen.read({ seen in
            seen.allSatisfy { name, pair in
                let mine = name == me
                return pair.0 == (mine ? owner : peerSID) && (pair.1 == nil || pair.1 == (mine ? localSID : trackSID))
            }
        }) { retireFixture("participants") }
    }
    public func fixtureWatchReceiver(_ remote: Track) {
        fixtureAwaitingTrack.mutate { $0 = nil }
        remote.fixtureStop.mutate { $0 = fixtureStop.read { $0 } }
    }
    // Both peers close their gates before the driver permits unpublish.
    // Allow removal updates to reach the SDK after retirement. A fresh
    // publication installs its own expectations before subscribing.
    public var fixtureRemovalCount: Int { fixtureRemovals.read { $0 } }
    public func fixtureFinish() {
        retireFixture()
        fixtureAwaitingTrack.mutate { $0 = nil }
        fixturePermission.mutate { $0 = nil }
        fixtureUpdate.mutate { $0 = nil }
    }
    public var fixtureStopCategory: String { fixtureCause.read { $0 } ?? "endpoint" }
    func retireFixture(_ source: String = #function) {
        fixtureCause.mutate { reason in
            guard reason == nil else { return }
            let kinds = ["permission","token","mute","stream","participants","addtrack","removetrack",
                         "reconnect","disconnect","unpublish","moved","leave"]
            reason = kinds.first(where: { source.lowercased().contains($0) }) ?? "other"
        }
        fixtureStop.read { $0 }?()
    }
    public func fixtureAllowsReconnect(full: Bool) async -> Bool {
        do {
            try await startReconnect(reason: .debug, nextReconnectMode: full ? .full : .quick)
            return true
        } catch { return false }
    }
    public func fixtureAllowsRepublish() async -> Bool {
        do { try await localParticipant.republishAllTracks(); return true } catch { return false }
    }
}

extension TrackPublication {
    public var fixtureVerified: Bool {
        guard let info = _state.latestInfo else { return false }
        return info.sid == sid.stringValue && info.type == .audio && !info.muted &&
            info.source == .microphone && info.encryption == .custom
    }
}

extension Track {
    public var fixtureReceiverInstalled: Bool { _state.rtpReceiver != nil }
    // The raw proxies remain on LiveKit's RTC executor for the whole call.
    public func fixtureBind(remote: Track, _ install: @escaping @Sendable (AnyObject, AnyObject) -> Bool) async -> Bool {
        guard let tx = _state.rtpSender, let rx = remote._state.rtpReceiver else { return false }
        return await RTC.run { install(tx.raw, rx.raw) }
    }
}
""")
