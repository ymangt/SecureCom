// SecureCom addition to LiveKit 2.20.1, distributed under Apache-2.0.
// The ordinary one-second statistics timer is left alone.
internal import LiveKitWebRTC

extension RemoteAudioTrack {
    /// A single receiver-scoped read, with no audio buffer or WebRTC handle
    /// leaving the RTC executor. A transport change invalidates the reading.
    @nonobjc public func currentInboundStatistics() async -> TrackStatistics? {
        await readReceiver()
    }

    @RTC private func readReceiver() async -> TrackStatistics? {
        let (connection, handle) = _state.read { ($0.transport, $0.rtpReceiver) }
        guard !Task.isCancelled, let connection, let handle else { return nil }
        let report = await connection.statistics(for: handle)
        let (current, receiver) = _state.read { ($0.transport, $0.rtpReceiver) }
        guard !Task.isCancelled, current === connection, receiver?.raw === handle.raw else { return nil }
        let inbound = report.statistics.values.filter { $0.type == "inbound-rtp" }
        return TrackStatistics(from: inbound, prevStatistics: nil)
    }
}
