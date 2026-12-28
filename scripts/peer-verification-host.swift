// Synthetic simulator entry point compiled only by test-pairing-ui.sh.
#if !targetEnvironment(simulator)
#error("Pairing fixtures require the simulator")
#endif
import Foundation
import SwiftUI

@main
struct VerificationFixture: App {
    @State private var review: PeerVerification
    @State private var finished = false

    init() {
        let profile = CallDeployment.iphone17
        let scope = "test.peer-verification." + UUID().uuidString
        let store = VerifiedPeerStore(profile: profile, storage: KeychainPeers(service: scope), invalidate: {})
        let john = Data(repeating: 17, count: 1952)
        let local = PeerIdentity(installation: UUID().uuidString, person: .john, origin: profile.approval, publicKey: john)
        let directory = PeerDirectory(approvalOrigin: profile.approval, mediaOrigin: profile.media, entries: [
            .init(slot: 1, mlDsaPublicKey: john), .init(slot: 2, mlDsaPublicKey: Data(repeating: 34, count: 1952))
        ])
        _review = State(initialValue: PeerVerification(store: store, identity: { local },
                                                      directory: { directory }, idle: { true }))
    }

    var body: some Scene {
        WindowGroup {
            if finished { Text("Closed") }
            else { PeerVerificationView(model: review) { finished = true } }
        }
    }
}
