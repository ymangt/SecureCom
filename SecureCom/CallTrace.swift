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

#if DEBUG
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

    func clear() {
        entries.removeAll()
        recentEntries.removeAll()
    }
}
#endif
