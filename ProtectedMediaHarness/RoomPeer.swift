// Disposable simulator process. No AVAudioSession setup or hardware I/O.
import AVFoundation
import LiveKit
import Synchronization

private struct Counts: Sendable {
    var local = 0, remote = 0, error = 0, buffers = 0, signal = 0
}
private final class Events: NSObject, RoomDelegate, AudioRenderer, Sendable {
    let counts = Mutex(Counts())
    func room(_ room: Room, trackPublication publication: TrackPublication, didUpdateE2EEState state: E2EEState) {
        counts.withLock {
            if state == .ok {
                if publication is LocalTrackPublication { $0.local += 1 } else { $0.remote += 1 }
            } else if state != .new { $0.error += 1 }
        }
    }
    func render(pcmBuffer: AVAudioPCMBuffer) {
        let n = Int(pcmBuffer.frameLength)
        let present: Bool
        if let data = pcmBuffer.floatChannelData?[0] {
            present = UnsafeBufferPointer(start: data, count: n).contains { abs($0) > 0.015 }
        } else if let data = pcmBuffer.int16ChannelData?[0] {
            present = UnsafeBufferPointer(start: data, count: n).contains { abs(Int($0)) > 500 }
        } else { present = false }
        counts.withLock { $0.buffers += 1; if present { $0.signal += 1 } }
    }
}

private struct Input: Decodable {
    let port: UInt16, token: String, keyA: Data, keyB: Data, samples: Data
    let slot: String, parked: Bool
}
private enum Failure: Error { case config, state, timeout }
@main struct RoomPeer {
    static func main() async {
        var step = "input"
        do {
            let config = try JSONDecoder().decode(Input.self, from: FileHandle.standardInput.readDataToEndOfFile())
            guard config.samples.count == 96000, ["A","B"].contains(config.slot), config.port > 1024,
                  config.keyA.count == 32, config.keyB.count == 32, config.keyA != config.keyB
            else { throw Failure.config }
            step = "manual"
            let audio = AudioManager.shared
            try audio.setEngineAvailability(.none)
            try audio.setManualRenderingMode(true)
            guard audio.isManualRenderingMode && !audio.engineAvailability.isInputAvailable else { throw Failure.state }
            let events = Events()
            let keys = BaseKeyProvider(options: KeyProviderOptions(sharedKey: false,
                ratchetSalt: Data("LKFrameEncryptionKey".utf8), ratchetWindowSize: 0,
                uncryptedMagicBytes: Data(), failureTolerance: 0, keyRingSize: 1,
                discardFrameWhenCryptorNotReady: true, keyDerivationAlgorithm: .hkdf, keySize: .bits256))
            keys.setKey(keyData: config.keyA, participantId: "A", index: 0)
            keys.setKey(keyData: config.keyB, participantId: "B", index: 0)
            keys.setCurrentKeyIndex(0)
            let room = Room(delegate: events, roomOptions: RoomOptions(encryptionOptions: EncryptionOptions(keyProvider: keys)))
            step = "connect"
            try await room.connect(url: "ws://127.0.0.1:\(config.port)", token: config.token,
                                   connectOptions: ConnectOptions(autoSubscribe: false, reconnectAttempts: 0))
            guard room.e2eeManager != nil, audio.isManualRenderingMode,
                  room.localParticipant.identity?.stringValue == config.slot else { throw Failure.state }
            step = "publish"
            if !config.parked { try audio.setEngineAvailability(.default) }
            let started = ContinuousClock.now
            // Disable speech enhancement for these synthetic marker blocks.
            let capture = AudioCaptureOptions(echoCancellation: false, autoGainControl: false, noiseSuppression: false)
            let local = try await room.localParticipant.publish(audioTrack: LocalAudioTrack.createTrack(options: capture),
                options: AudioPublishOptions(encoding: AudioEncoding(maxBitrate: 64000), dtx: false, red: false))
            let elapsed = started.duration(to: .now)
            let initial = events.counts.withLock { $0 }
            guard local.encryptionType == .gcm, audio.isManualRenderingMode else { throw Failure.state }
            step = "peer"
            let other = config.slot == "A" ? "B" : "A"
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            var remote: RemoteAudioTrack?
            var requested = false
            while ContinuousClock.now < deadline {
                try Task.checkCancellation()
                guard room.remoteParticipants.count <= 1 else { throw Failure.state }
                if let peer = room.remoteParticipants.values.first {
                    guard peer.identity?.stringValue == other && peer.audioTracks.count <= 1 else { throw Failure.state }
                    if let pub = peer.audioTracks.first as? RemoteTrackPublication {
                        guard pub.encryptionType == .gcm else { throw Failure.state }
                        if !requested { try await pub.set(subscribed: true); requested = true }
                        if let track = pub.track as? RemoteAudioTrack { remote = track; break }
                    }
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            guard let remote else { throw Failure.timeout }
            remote.add(audioRenderer: events)
            step = "feed"
            guard audio.isManualRenderingMode else { throw Failure.state }
            if config.parked {
                guard !audio.engineAvailability.isInputAvailable else { throw Failure.state }
                try audio.setEngineAvailability(.default)
            }
            let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
            let samples = config.samples.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
            for i in 0..<100 {
                try Task.checkCancellation()
                guard audio.isManualRenderingMode, room.connectionState == .connected else { throw Failure.state }
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960)!
                buffer.frameLength = 960
                for j in 0..<960 { buffer.floatChannelData![0][j] = Float(samples[(i%50)*960+j])/32768 }
                audio.mixer.capture(appAudio: buffer)
                try await Task.sleep(for: .milliseconds(20))
            }
            step = "stop"
            try audio.setEngineAvailability(.none)
            remote.remove(audioRenderer: events)
            try await room.localParticipant.unpublish(publication: local)
            await room.disconnect()
            guard audio.isManualRenderingMode, !audio.engineAvailability.isInputAvailable, !audio.isEngineRunning else {
                throw Failure.state
            }
            let result = events.counts.withLock { $0 }
            let ms = elapsed.components.seconds*1000 + elapsed.components.attoseconds/1_000_000_000_000_000
            print("RESULT publishMs=\(ms) localOKAtPublish=\(initial.local) localOK=\(result.local) remoteOK=\(result.remote) errors=\(result.error) buffers=\(result.buffers) signal=\(result.signal) stopped=true")
        } catch {
            print("STOP stage=\(step)")
            exit(1)
        }
    }
}
