import Foundation

// Match the deployment's canonical ASCII origins before accepting the signed
// descriptor. The caller still has to supply the locally provisioned pair.
enum Deployment {
    static func canonical(_ origin: String, scheme: String) -> Bool {
        guard origin.utf8.count <= 270, let url = URL(string:origin,encodingInvalidCharacters:false),
              url.scheme == scheme, let host = url.host, host.utf8.count <= 253,
              !host.isEmpty, host == host.lowercased(),
              host.split(separator:".",omittingEmptySubsequences:false).allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                  label.utf8.allSatisfy { $0 == 45 || (48...57).contains($0) || (97...122).contains($0) }
              }) else { return false }
        if let port = url.port, !(1...65535).contains(port) || port == 443 { return false }
        return origin == scheme + "://" + host + (url.port.map { ":\($0)" } ?? "")
    }

    static func accepts(approval: String, media: String) -> Bool {
        guard canonical(approval,scheme:"https") else { return false }
        #if targetEnvironment(simulator)
        guard let port = URL(string:media)?.port, (1024...65535).contains(port) else { return false }
        return media == "ws://127.0.0.1:\(port)"
        #else
        return canonical(media,scheme:"wss")
        #endif
    }
}
