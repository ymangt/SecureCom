import LiveKit
import SwiftUI

@main
struct SecureComApp: App {
    init() { LiveKitSDK.disableLogging() }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
