import Foundation

/// Only public origins belong in the application. Never learn a destination from a token response.
nonisolated struct DeploymentPolicy {
    let approval: String
    let media: String

    static let phone = DeploymentPolicy(
        approval: Bundle.main.object(forInfoDictionaryKey: "SecureComApprovalOrigin") as? String ?? "",
        media: Bundle.main.object(forInfoDictionaryKey: "SecureComMediaOrigin") as? String ?? ""
    )

    init?(approval: String, media: String) {
        guard Self.host(approval, scheme: "https") != nil,
              let port = URLComponents(string: approval)?.port, port > 1023,
              Self.host(media, scheme: "wss") != nil else { return nil }
        self.approval = approval
        self.media = media
    }

    // Compare the original string, before a URL parser can normalize a path or escape.
    private static func host(_ raw: String, scheme: String) -> String? {
        guard raw.utf8.count <= 270, let url = URLComponents(string: raw),
              let host = url.host, !host.isEmpty, host.utf8.count <= 253,
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                  label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
        var expected = "\(scheme)://\(host)"
        if let port = url.port {
            guard (1...65535).contains(port), port != 443 || scheme == "ws" || scheme == "http" else { return nil }
            expected += ":\(port)"
        }
        return raw.utf8.elementsEqual(expected.utf8) ? host : nil
    }

    func matchesApproval(_ url: URL) -> Bool { approval.utf8.elementsEqual(url.absoluteString.utf8) }
    func matchesMedia(_ raw: String) -> Bool { media.utf8.elementsEqual(raw.utf8) }

    static func allowsApproval(_ url: URL) -> Bool {
        #if targetEnvironment(simulator)
        guard let name = host(url.absoluteString, scheme: "http") else { return false }
        return name == "127.0.0.1" || name == "localhost"
        #else
        return phone?.matchesApproval(url) == true
        #endif
    }

    static func allowsMedia(_ raw: String) -> Bool {
        #if targetEnvironment(simulator)
        guard let name = host(raw, scheme: "ws") else { return false }
        return name == "127.0.0.1" || name == "localhost"
        #else
        return phone?.matchesMedia(raw) == true
        #endif
    }
}
