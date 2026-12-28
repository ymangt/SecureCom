import Foundation

/// Local selection, frozen before reading a directory or token. Enrollment
/// retains its original URL even when a loopback alias compares equal.
nonisolated struct CallDeployment: Equatable, Sendable {
    let approval: String
    let media: String
    let label: String

    #if targetEnvironment(simulator)
    static let standard = CallDeployment(approvalPort: 8787, mediaPort: 7880, label: "Default simulator")
    static let iphone17 = CallDeployment(approvalPort: 8787, mediaPort: 7880, label: "iPhone 17 simulator")

    private init(approvalPort: Int, mediaPort: Int, label: String) {
        approval = "http://127.0.0.1:\(approvalPort)"
        media = "ws://127.0.0.1:\(mediaPort)"
        self.label = label
    }

    init?(approvalPort: Int, mediaPort: Int) {
        guard (1024...65535).contains(approvalPort), (1024...65535).contains(mediaPort) else { return nil }
        self.init(approvalPort: approvalPort, mediaPort: mediaPort, label: "Test simulator")
    }
    #else
    init?() {
        guard let provisioned = DeploymentPolicy.phone else { return nil }
        approval = provisioned.approval
        media = provisioned.media
        label = provisioned.approval
    }
    #endif

    func matches(approval: String, media: String) -> Bool {
        matches(approval, expected: self.approval) && matches(media, expected: self.media)
    }

    private func matches(_ value: String, expected: String) -> Bool {
        if value.utf8.elementsEqual(expected.utf8) { return true }
        #if targetEnvironment(simulator)
        return value.utf8.elementsEqual(expected.replacingOccurrences(of: "127.0.0.1", with: "localhost").utf8)
        #else
        return false
        #endif
    }
}

extension CallDeployment {
    /// The two installed simulator pairs share origins. Their separate
    /// installations and stores, never the display label, determine the pair.
    /// The isolated lab has a second, explicitly pinned pair of ports.
    nonisolated static func selected(for server: URL) -> CallDeployment? {
        #if targetEnvironment(simulator)
        let installed = [standard, CallDeployment(approvalPort: 18787, mediaPort: 17880)].compactMap { $0 }
        return installed.first { $0.matches(approval: server.absoluteString, media: $0.media) }
        #else
        guard let profile = CallDeployment(),
              profile.matches(approval: server.absoluteString, media: profile.media) else { return nil }
        return profile
        #endif
    }
}
