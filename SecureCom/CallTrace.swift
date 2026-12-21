import Foundation
import Observation

enum TraceSource: String {
    case device = "Device"
    case backend = "Backend"
    case audio = "Audio"
}

enum CallActivityStep: Equatable {
    case approval, verification, room, microphone, incomingAudio
}

#if DEBUG || SC_DEVELOPER_UI
extension Duration {
    var traceMilliseconds: String {
        let parts = components
        let milliseconds = Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
        return String(format: "%.3f", milliseconds)
    }
}

@Observable
final class CallTrace {
    struct Entry: Identifiable {
        let id = UUID()
        let timestamp = Date()
        let source: TraceSource
        let detail: String
        let step: CallActivityStep?
    }

    private(set) var entries: [Entry] = []
    private(set) var recentEntries: [Entry] = []
    var fingerprint: String?

    func record(_ source: TraceSource, _ detail: String, step: CallActivityStep? = nil) {
        let entry = Entry(source: source, detail: detail, step: step)
        entries.insert(entry, at: 0)
        if entries.count > 40 { entries.removeLast() }
        if let step {
            recentEntries.removeAll { $0.step == step }
            recentEntries.append(entry)
        }
    }

    func beginCall() {
        recentEntries.removeAll()
    }

    func resetAudio() {
        recentEntries.removeAll { $0.step == .microphone || $0.step == .incomingAudio }
    }

    func revokeApprovals(outcome: String) {
        // Prior milestones remain in the timestamped history only.
        recentEntries.removeAll()
        record(.backend, outcome)
        record(.backend, "Call approvals revoked · room locked", step: .room)
    }

    func clear() {
        entries.removeAll()
        recentEntries.removeAll()
    }
}
#endif
