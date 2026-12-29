#if !targetEnvironment(simulator) || !SC_SDK_PROBES
#error("SDK probes only run in the separately built synthetic simulator.")
#endif

// Appended to an isolated copy of the actor, scoped to this test build.
// Inject actual SDK delegate events after authenticated progress. No test
// method returns a track, room, key, media buffer or other internal object.
extension ProtectedAudioCall {
    public func fixtureStatus() -> Int { Int(session.media?.failure ?? 0) }

    // An ordinary read can narrow the native lease while a renewal is
    // queued. Hold the actor at the preflight boundary without providing
    // another statistics sample. The nearer timer must still win.
    public func fixturePreflight(_ grant: MediaGrant) async throws {
        guard session.stage == .released, let gate = session.media,
              gate.permitsCapture(), gate.permitsRender() else { throw Refusal.stage }
        let limit = ContinuousClock.now + .milliseconds(250)
        guard grant.deadline > limit + .milliseconds(600) else { throw Refusal.grant }
        shortenLease(to: limit)
        try session.preflight(grant)
        guard gate.permitsCapture() && gate.permitsRender() else { throw Refusal.stage }
        try await Task.sleep(until: limit + .milliseconds(250), clock: .continuous)
        guard ContinuousClock.now < grant.deadline, !gate.permitsCapture(), !gate.permitsRender(),
              gate.failure != 0 else { throw Refusal.grant }
    }

    public func fixtureSDKEvent(_ event: String) async throws {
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
        case "token-change": room.protectedTokenChanged()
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
    }
}
