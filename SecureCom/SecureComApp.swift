import LiveKit
import SwiftUI
import UIKit

final class SecureComAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        shouldAllowExtensionPointIdentifier extensionPointIdentifier: UIApplication.ExtensionPointIdentifier
    ) -> Bool {
        // Keep text entry on the system keyboard, including any future setup fields.
        if extensionPointIdentifier == .keyboard { return false }
        return true
    }
}

@main
struct SecureComApp: App {
    @UIApplicationDelegateAdaptor(SecureComAppDelegate.self) private var appDelegate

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
