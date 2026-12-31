import Foundation

final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    nonisolated func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// One locally provisioned service. No body, URL, token or header from a
/// reply becomes a destination. Directory traffic never enters diagnostics.
nonisolated final class V3Transport: Sendable {
    enum Watch: Sendable { case changes(String), presence(String) }
    struct Observation: Sendable {
        let reply: V3Reply
        let started: ContinuousClock.Instant
        let version: String?
        #if DEBUG || SC_CAPTURE
        var requestAlias: String?
        var recordingEpoch: String?
        #endif
    }

    private let profile: CallDeployment
    private let origin: URL
    private let control: URLSession
    private let relay: URLSession
    private let bearer: String
    #if DEBUG || SC_CAPTURE
    private let person: Person
    private let enrollmentOrigin: URL
    #endif

    @MainActor init(profile: CallDeployment, enrollment: Enrollment) throws {
        guard profile.matches(approval: enrollment.server.absoluteString, media: profile.media),
              let origin = URL(string: profile.approval, encodingInvalidCharacters: false)
        else { throw V3Error.destination }
        // Preserve both issuance formats byte for byte. The server's original
        // random session used unpadded Base64url. Pending registrations use hex.
        let token = enrollment.session
        switch token.utf8.count {
        case 64 where token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }): break
        case 43 where (try? V3Codec.bytes(token, size: 32...32, url: true)) != nil: break
        default: throw IdentityError.invalidBinding
        }
        self.profile = profile
        self.origin = origin
        bearer = token
        #if DEBUG || SC_CAPTURE
        person = enrollment.person
        enrollmentOrigin = enrollment.server
        #endif
        // A blocked pull and an in-flight push must leave capacity for
        // state, End, presence and change notifications on the same origin.
        control = Self.session(connections: 6)
        relay = Self.session(connections: 2)
    }

    private static func session(connections: Int) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = connections
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    deinit {
        control.invalidateAndCancel()
        relay.invalidateAndCancel()
    }

    private func post(_ path: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: origin.appending(path: path), cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        return request
    }

    static func checkedBody(_ data: Data) throws -> Data {
        guard (1...WireJSON.limit).contains(data.count) else { throw V3Error.size }
        return data
    }

    func request(_ route: V3Request) throws -> URLRequest {
        var request = post(route.path, timeout: 8)
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try Self.checkedBody(route.body())
        return request
    }

    func request(_ watch: Watch) throws -> URLRequest {
        var request: URLRequest
        switch watch {
        case .changes(let cursor):
            request = post("changes", timeout: 9)
            request.setValue(try V3Codec.uuid(cursor), forHTTPHeaderField: "X-SC-Version")
        case .presence(let id):
            request = post("presence", timeout: 29)
            request.setValue(try V3Codec.uuid(id), forHTTPHeaderField: "X-SC-Presence")
        }
        return request
    }

    @concurrent func send(_ route: V3Request) async throws -> Observation {
        try await send(route, admit: nil)
    }

    @concurrent func checkIn(_ route: V3Request, admit: @escaping @MainActor @Sendable () throws -> Void)
        async throws -> Observation {
        try await send(route, admit: admit)
    }

    @concurrent private func send(_ route: V3Request, admit: (@MainActor @Sendable () throws -> Void)?)
        async throws -> Observation {
        try Task.checkCancellation()
        let original = try request(route)
        #if DEBUG || SC_CAPTURE
        let (request, evidence) = try await MainActor.run {
            try admit?()
            return ServiceExchange.begin(original, route: route, origin: enrollmentOrigin)
        }
        #else
        let request = original
        try await admit?()
        #endif
        try Task.checkCancellation()
        let session = switch route {
        case .relayPull, .relayPush: relay
        default: control
        }
        let started = ContinuousClock.now
        do {
            let (data, response) = try await receive(request, on: session, status: 200, route: route)
            let reply = try route.decode(data, profile: profile)
            let version: String?
            if case .view = reply {
                version = try response.value(forHTTPHeaderField: "X-SC-Version").map(V3Codec.uuid)
            } else { version = nil }
            #if DEBUG || SC_CAPTURE
            var observation = Observation(reply: reply, started: started, version: version)
            if let evidence {
                observation.requestAlias = evidence.alias
                observation.recordingEpoch = evidence.log.epoch
                if admit != nil {
                    // A blocked diagnostics UI must not delay a rejection or
                    // a shorter native deadline. Keep the original recorder.
                    let count = data.count
                    Task { @MainActor [person] in evidence.received(reply, bytes: count, person: person) }
                } else {
                    await evidence.received(reply, bytes: data.count, person: person)
                }
            }
            return observation
            #else
            return Observation(reply: reply, started: started, version: version)
            #endif
        } catch {
            #if DEBUG || SC_CAPTURE
            if let evidence {
                if admit != nil || session === relay {
                    Task { @MainActor in evidence.failed(error) }
                } else {
                    await evidence.failed(error)
                }
            }
            #endif
            throw error
        }
    }

    @concurrent func wait(_ watch: Watch) async throws {
        _ = try await receive(request(watch), on: control, status: 204)
    }

    // Consume the stream off the UI actor. A missing Content-Length never
    // permits buffering the entire response. Cancel on the first excess byte.
    private func receive(_ request: URLRequest, on session: URLSession,
                         status: Int, route: V3Request? = nil) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let (stream, response) = try await session.bytes(for: request)
        var conflict: V3Request?
        do {
            guard let http = response as? HTTPURLResponse, http.url == request.url else { throw V3Error.destination }
            if case .relayPull = route, http.statusCode == 409,
               http.value(forHTTPHeaderField: "Retry-After") == "1" {
                conflict = route
            } else if http.statusCode != status {
                // The local service uses canonical delay seconds. Never turn
                // an invalid delay into an immediate or automatically retried POST.
                if [429, 500, 502, 503, 504].contains(http.statusCode),
                   let raw = http.value(forHTTPHeaderField: "Retry-After") {
                    guard let seconds = UInt32(raw), String(seconds) == raw else { throw V3Error.encoding }
                    throw V3Error.response(http.statusCode, retryAfterSeconds: seconds)
                }
                throw V3Error.response(http.statusCode)
            }
            if let encoding = http.value(forHTTPHeaderField: "Content-Encoding"),
               encoding.lowercased() != "identity" { throw V3Error.encoding }
            guard http.value(forHTTPHeaderField: "Cache-Control")?.lowercased()
                .split(separator: ",").contains(where: { $0.trimmingCharacters(in: .whitespaces) == "no-store" }) == true
            else { throw V3Error.encoding }
            let limit = status == 204 ? 0 : WireJSON.limit
            var declaredLength: Int?
            if let length = http.value(forHTTPHeaderField: "Content-Length") {
                guard let n = Int(length), n >= 0, String(n) == length, n <= limit else { throw V3Error.size }
                declaredLength = n
            }
            if conflict != nil {
                // URLSession can finish the byte stream on an early EOF,
                // even without a terminal HTTP chunk. Require a verifiable
                // length for the one response that can reopen a failed read.
                guard declaredLength != nil, http.value(forHTTPHeaderField: "Transfer-Encoding") == nil
                else { throw V3Error.response(409) }
            }
            if status == 200 {
                guard http.mimeType?.lowercased() == "application/json",
                      (http.textEncodingName ?? "utf-8").lowercased() == "utf-8" else { throw V3Error.encoding }
            }
            var data = Data()
            for try await byte in stream {
                guard data.count < limit else { throw V3Error.size }
                data.append(byte)
            }
            try Task.checkCancellation()
            if let declaredLength, data.count != declaredLength { throw V3Error.size }
            if let conflict {
                try conflict.checkPendingPull(data)
                throw V3Error.relayPullPending
            }
            return (data, http)
        } catch {
            stream.task.cancel()
            if conflict != nil {
                // An incomplete or malformed 409 must stay terminal even if
                // reading its body failed with a transient network error.
                try Task.checkCancellation()
                guard case V3Error.relayPullPending = error else { throw V3Error.response(409) }
            }
            throw error
        }
    }
}

#if DEBUG || SC_CAPTURE
/// Link only call traffic, never a setup code, bearer, directory or reply
/// body. Hold the original recorder across the await, even if the run changes.
@MainActor
private struct ServiceExchange {
    let log: Diagnostics
    let alias: String
    let endpoint: Endpoint
    let call: String?

    static func begin(_ original: URLRequest, route: V3Request, origin: URL) -> (URLRequest, Self?) {
        guard let log = Diagnostics.current, let endpoint = Endpoint(rawValue: route.path),
              route.path != "directory" else { return (original, nil) }
        var request = original
        guard let alias = log.link(&request, server: origin) else { return (original, nil) }
        let evidence = Self(log: log, alias: alias, endpoint: endpoint, call: route.callID)
        log.record(.send, call: route.callID) {
            $0.req = alias
            $0.route = endpoint
            $0.bytes = request.httpBody?.count
        }
        return (request, evidence)
    }

    func received(_ reply: V3Reply, bytes: Int, person: Person) {
        guard Diagnostics.current === log else { return }
        let view: V3View? = if case .view(let view) = reply { view } else { nil }
        log.record(.response, .success, call: view?.state.callID ?? call) {
            $0.req = alias
            $0.route = endpoint
            $0.status = 200
            $0.bytes = bytes
        }
        if let view {
            log.record(.decoded, call: view.state.callID) {
                $0.req = alias
                $0.route = endpoint
                $0.state(view.state, person: person)
            }
        }
    }

    func failed(_ error: Error) {
        guard Diagnostics.current === log else { return }
        log.record(.transport, Diagnostics.error(error), call: call) {
            $0.req = alias
            $0.route = endpoint
            if case V3Error.response(let status, _) = error, (100...599).contains(status) { $0.status = status }
            if case V3Error.relayPullPending = error { $0.status = 409 }
        }
    }
}
#endif
