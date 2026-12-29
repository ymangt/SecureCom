#if !targetEnvironment(simulator) || !SC_SDK_PROBES
#error("SDK probes only run in the separately built synthetic simulator.")
#endif

// Appended to an isolated copy of the actor, scoped to this test build.
// Inject SDK delegate events during setup and after authenticated progress. No test
// method returns a track, room, key, media buffer or other internal object.
extension ProtectedAudioCall {
    public func fixtureStatus() -> Int { Int(session.media?.failure ?? 0) }

    // An ordinary read can narrow the native lease while a renewal is
    // queued. Hold the actor at the preflight boundary without providing
    // another statistics sample. The nearer timer must still win.
    public func fixturePreflight(_ grant: MediaGrant, refresh: Bool) async throws {
        guard session.stage == .released, let gate = session.media,
              gate.permitsCapture(), gate.permitsRender() else { throw Refusal.stage }
        let limit = ContinuousClock.now + .milliseconds(250)
        guard grant.deadline > limit + .milliseconds(600) else { throw Refusal.grant }
        shortenLease(to: limit)
        if refresh {
            guard try await fixtureSDKEvent("token-refresh") else { throw Refusal.track }
        }
        try session.preflight(grant)
        guard gate.permitsCapture() && gate.permitsRender() else { throw Refusal.stage }
        try await Task.sleep(until: limit + .milliseconds(250), clock: .continuous)
        guard ContinuousClock.now < grant.deadline, !gate.permitsCapture(), !gate.permitsRender(),
              gate.failure != 0 else { throw Refusal.grant }
    }

    // Local delegate input only. This altered payload cannot be used to join.
    // The Node issuer omits the ordinary kind. LiveKit's Go issuer writes it
    // explicitly and supplies both iat and nbf when refreshing the grant.
    private static func refreshedToken(_ baseline: String, stamp: Int64, expOffset: Int,
                                       mutate: (inout [String: Any]) -> Void = { _ in }) throws -> String {
        let parts = baseline.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let payload = Data(base64Encoded: String(parts[1])
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            .padding(toLength: ((parts[1].count + 3) / 4) * 4, withPad: "=", startingAt: 0)),
              var claims = try JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let exp = (claims["exp"] as? NSNumber)?.intValue else { throw Refusal.room }
        claims["exp"] = exp + expOffset
        claims["kind"] = "standard"
        claims["iat"] = claims["nbf"]
        claims["identity"] = claims["sub"]
        claims["attributes"] = ["lk.rtc.joinRequestTime":String(stamp)]
        mutate(&claims)
        let encoded = try JSONSerialization.data(withJSONObject: claims)
        let refreshed = encoded.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(parts[0]).\(refreshed).\(parts[2])"
    }

    // Hold the peer's track message. The local publication exists, but no
    // subscription or stop callback has been installed for it yet.
    public func fixtureBeforeWatch() async throws {
        guard session.stage == .tracking, let room, let gate = session.media,
              !gate.permitsCapture(), !gate.permitsRender(), !room.protectedRetirementFailed,
              let baseline = room.token, let stamp = room.protectedRefresh.read({ $0?.stamp })
        else { throw Refusal.stage }
        let changed = try Self.refreshedToken(baseline, stamp: stamp, expOffset: 600) {
            $0["kind"] = "agent"
        }
        await room.signalClient(room.signalClient, didUpdateToken: changed)
        guard room.protectedRetirementFailed, room.protectedCause.read({ $0 }) == "token",
              room.token == baseline, !gate.permitsCapture(), !gate.permitsRender()
        else { throw Refusal.track }
    }

    public func fixtureSDKEvent(_ event: String) async throws -> Bool {
        let paused=session.stage == .pausing
        if !paused { try await validateBinding() }
        guard paused || session.stage == .released, let gate=session.media,
              paused ? gate.stopped() : (gate.permitsCapture() && gate.permitsRender()),
              let room, !room.protectedRetirementFailed,
              let peer=room.remoteParticipants.values.first,
              let identity=peer.identity?.stringValue, let owner=participants?.remote,
              let track=session.remoteSID else { throw Refusal.stage }
        let published=Livekit_TrackInfo.with {
            $0.sid=track
            $0.type = .audio
            $0.source = .microphone
            $0.encryption = .custom
        }
        let valid=Livekit_ParticipantInfo.with {
            $0.identity=identity
            $0.sid=owner
            $0.state = .active
            $0.tracks=[published]
        }
        guard room.protectedUpdate.read({ $0?(valid) == true }) else { throw Refusal.track }
        switch event {
        case "quick-reconnect", "full-reconnect", "republish":
            do {
                if event == "republish" { try await room.localParticipant.republishAllTracks() }
                else { try await room.debug_simulate(scenario:event == "quick-reconnect" ? .quickReconnect : .fullReconnect) }
                throw Refusal.room
            } catch is LiveKitError {}
        case "wrong-removal":
            guard let subscriber=room._state.transport?.subscriber else { throw Refusal.room }
            room.transport(subscriber,didRemoveTrackWithId:"unrelated-track")
        case "room-moved":
            guard let baseline = room.token, !baseline.isEmpty, let name = room.name else { throw Refusal.room }
            let moved = Livekit_RoomMovedResponse.with {
                $0.room = Livekit_Room.with { $0.name = "unrelated-room" }
                $0.token = "unused"
            }
            await room.signalClient(room.signalClient, didReceiveRoomMoved: moved)
            guard room.token == baseline, room.name == name,
                  room.protectedCause.read({ $0 }) == "moved" else { throw Refusal.track }
        case "token-refresh", "token-refresh-repeated":
            guard let baseline = room.token, !baseline.isEmpty,
                  let stamp = room.protectedRefresh.read({ $0?.stamp }) else { throw Refusal.room }
            for offset in event == "token-refresh" ? [600] : [600, 600, 1200] {
                let offered = try Self.refreshedToken(baseline, stamp: stamp, expOffset: offset)
                await room.signalClient(room.signalClient, didUpdateToken: offered)
                guard room.token == baseline, !room.protectedRetirementFailed,
                      room.protectedCause.read({ $0 }) == nil,
                      paused ? gate.stopped() : (gate.permitsCapture() && gate.permitsRender()) else {
                    throw Refusal.track
                }
            }
            return true
        case "token-change", "token-grant-change", "token-kind-change", "token-room-change",
             "token-identity-change", "token-join-change", "token-extra-attribute", "token-issuer-change",
             "token-source-change", "token-missing-expiry", "token-rollback",
             "token-shortened", "token-invalid-time", "token-extra-claim":
            guard let baseline = room.token, !baseline.isEmpty,
                  let stamp = room.protectedRefresh.read({ $0?.stamp }) else { throw Refusal.room }
            if event == "token-rollback" {
                let first = try Self.refreshedToken(baseline, stamp: stamp, expOffset: 1200)
                await room.signalClient(room.signalClient, didUpdateToken: first)
                guard !room.protectedRetirementFailed, room.token == baseline else { throw Refusal.track }
            }
            let offset = event == "token-shortened" ? -1 : 600
            let offered = try Self.refreshedToken(baseline, stamp: stamp, expOffset: offset) { claims in
                switch event {
                case "token-change":
                    claims["sub"] = "unexpected"
                    claims["identity"] = "unexpected"
                case "token-identity-change": claims["identity"] = "unexpected"
                case "token-issuer-change": claims["iss"] = "other"
                case "token-join-change": claims["attributes"] = ["lk.rtc.joinRequestTime":String(stamp + 1)]
                case "token-extra-attribute":
                    claims["attributes"] = ["lk.rtc.joinRequestTime":String(stamp), "extra":"changed"]
                case "token-kind-change": claims["kind"] = "agent"
                case "token-grant-change", "token-room-change", "token-source-change":
                    var video = claims["video"] as? [String: Any] ?? [:]
                    if event == "token-room-change" { video["room"] = "other" }
                    else if event == "token-source-change" { video["canPublishSources"] = ["camera"] }
                    else { video["canPublish"] = false }
                    claims["video"] = video
                case "token-invalid-time": claims["iat"] = true
                case "token-missing-expiry": claims["exp"] = nil
                case "token-extra-claim": claims["metadata"] = "changed"
                default: break
                }
            }
            await room.signalClient(room.signalClient, didUpdateToken: offered)
            guard room.token == baseline, room.protectedCause.read({ $0 }) == "token" else { throw Refusal.track }
        case "token-malformed":
            guard let baseline = room.token, !baseline.isEmpty else { throw Refusal.room }
            await room.signalClient(room.signalClient, didUpdateToken: "not-a-jwt")
            guard room.token == baseline, room.protectedCause.read({ $0 }) == "token" else { throw Refusal.track }
        case "permission-denial":
            let denial=Livekit_SubscriptionPermissionUpdate.with {
                $0.participantSid=owner
                $0.trackSid=track
                $0.allowed=false
            }
            await room.signalClient(room.signalClient,didUpdateSubscriptionPermission:denial)
        default:
            let bad=try valid.modifying { participant in
                switch event {
                case "participant": participant.identity="unexpected"
                case "new-owner": participant.sid += "_replacement"
                case "second-track": participant.tracks.append(published)
                case "lost-track": participant.tracks=[]
                default:
                    participant.tracks=[try published.modifying { item in
                        switch event {
                        case "none-track": item.encryption = .none
                        case "gcm-track": item.encryption = .gcm
                        case "new-track": item.sid += "_replacement"
                        case "wrong-source": item.source = .screenShareAudio
                        default: throw Refusal.stage
                        }
                    }]
                }
            }
            await room.signalClient(room.signalClient,didUpdateParticipants:[bad])
        }
        guard gate.failure != 0, !gate.permitsCapture(), !gate.permitsRender(),
              room.protectedRetirementFailed, room.protectedCause.read({ $0 != nil }) else { throw Refusal.track }
        return false
    }
}
