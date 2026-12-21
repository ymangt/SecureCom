import LiveKit
import SwiftUI

@main
struct SecureComApp: App {
    // All windows share the installation and LiveKit's process-wide audio engine.
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = CallModel()
    @State private var polling: Task<Void, Never>?
    @State private var audio: Task<Void, Never>?

    init() { LiveKitSDK.disableLogging() }

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            model.sceneChanged(phase)
        }
        .onChange(of: model.pollID, initial: true) { _, id in
            polling?.cancel()
            #if DEBUG || SC_CAPTURE
            if polling != nil { Diagnostics.current?.record(.cancel, .poll) }
            #endif
            polling = id.map { id in Task { await model.poll(id) } }
        }
        .onChange(of: model.audioAttempt) { _, attempt in
            audio?.cancel()
            audio = attempt.map { attempt in Task { await model.runAudio(attempt) } }
        }
    }
}
