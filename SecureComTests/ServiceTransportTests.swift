import Foundation
import Network
import XCTest
@testable import SecureCom

#if targetEnvironment(simulator)
@MainActor
final class ServiceTransportTests: XCTestCase {
    private let idle = Data(#"{"protocol":"sc3","suite":"0002","ended":false,"roomAccess":false,"results":{}}"#.utf8)
    private let id = "78392a80-27fe-460f-a9dc-74266ca11dc8"
    private let token = String(repeating: "a", count: 64)

    func testLocalSelectionAndRequestBounds() throws {
        let profile = CallDeployment.standard
        func make(_ origin: String, _ session: String) throws -> V3Transport {
            try V3Transport(profile: profile, enrollment: Enrollment(person: .john,
                server: XCTUnwrap(URL(string: origin)), session: session, ecdsaEnrolled: false))
        }
        let client = try make("http://localhost:8787", token)
        for route: V3Request in [.directory, .relayPull(callID: id, after: 0),
                                .relayPush(callID: id, seq: 1, data: Data([0]))] {
            let request = try client.request(route)
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.absoluteString, profile.approval + "/" + route.path)
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
            XCTAssertNil(request.value(forHTTPHeaderField: "X-SC-Observation"))
            XCTAssertTrue(try request.httpBody == route.body())
        }
        for watch: V3Transport.Watch in [.changes(id), .presence(id)] {
            let request = try client.request(watch)
            XCTAssertNil(request.httpBody)
            XCTAssertTrue(request.allHTTPHeaderFields?.values.contains(id) == true)
        }
        XCTAssertThrowsError(try client.request(V3Transport.Watch.presence("not-an-id")))
        XCTAssertThrowsError(try make("http://127.0.0.1:8788", token))
        XCTAssertThrowsError(try make("http://localhost:8787", token + "\n"))
        for malformed in [String(repeating: "_", count: 43), String(repeating: "/", count: 42) + "8",
                          String(repeating: "A", count: 43) + "=", String(repeating: "a", count: 63),
                          token.uppercased(), "Bearer " + token] {
            XCTAssertThrowsError(try make(profile.approval, malformed))
        }
        for count in [16383,16384,16385] {
            let bytes = idle + Data(repeating: 32, count: count - idle.count)
            if count == 16385 { XCTAssertThrowsError(try V3Transport.checkedBody(bytes)) }
            else { XCTAssertEqual(try V3Transport.checkedBody(bytes).count, count) }
        }
    }

    // The relay worker must be able to encode without entering the UI actor.
    @concurrent private static func push(_ client: V3Transport, callID: String) async throws -> URLRequest {
        try client.request(.relayPush(callID: callID, seq: 1, data: Data(repeating: 0xff, count: 8192)))
    }

    func testConcurrentEncodersKeepEachEnrollmentAndDestinationSeparate() async throws {
        func make(_ profile: CallDeployment, session: String) throws -> V3Transport {
            let origin = try XCTUnwrap(URL(string: profile.approval))
            return try V3Transport(profile: profile, enrollment: .init(person: .john, server: origin,
                                                                     session: session, ecdsaEnrolled: false))
        }
        let other = try XCTUnwrap(CallDeployment(approvalPort: 18787, mediaPort: 17880))
        let secondary = String(repeating: "b", count: 64)
        let a = try make(.standard, session: token), b = try make(other, session: secondary)
        let call = id
        async let first = Self.push(a, callID: call)
        async let second = Self.push(b, callID: call)
        let (one, two) = try await (first, second)
        XCTAssertEqual(one.url?.absoluteString, CallDeployment.standard.approval + "/relayPush")
        XCTAssertEqual(two.url?.absoluteString, other.approval + "/relayPush")
        XCTAssertTrue(one.value(forHTTPHeaderField: "Authorization") == "Bearer " + token)
        XCTAssertTrue(two.value(forHTTPHeaderField: "Authorization") == "Bearer " + secondary)
        XCTAssertTrue(one.httpBody == two.httpBody)
        XCTAssertLessThan(try XCTUnwrap(one.httpBody).count, WireJSON.limit)
    }

    func testThrottlingPreservesServiceDelayWithoutAcceptingInvalidHints() async throws {
        for status in [429, 500, 502, 503, 504] {
            let line = "\(status) unavailable"
            try await exercise(idle, status: line, expected: .response(status))
            try await exercise(idle, extra: "Retry-After: 2\r\n", status: line, expected: .response(status, retryAfterSeconds: 2))
            try await exercise(idle, extra: "Retry-After: -2\r\n", status: line, expected: .encoding)
        }
        try await exercise(idle, extra: "Retry-After: 10\r\n", status: "429 Too Many Requests",
                           expected: .response(429, retryAfterSeconds: 10))
        try await exercise(idle, chunked: true, extra: "Retry-After: 1\r\n", status: "503 Service Unavailable",
                           expected: .response(503, retryAfterSeconds: 1))
        try await exercise(idle, status: "429 Too Many Requests", expected: .response(429))
        try await exercise(idle, extra: "Retry-After: 10\r\n", status: "409 Conflict", expected: .response(409))
        for value in ["-1", "+1", "0.5", "0002", "1, 2", "4294967296"] {
            try await exercise(idle, extra: "Retry-After: \(value)\r\n", status: "429 Too Many Requests",
                               expected: .encoding)
        }
    }

    func testOnlyAnExactPendingPullCanMakeAConflictRetryable() async throws {
        let body = #"{"protocol":"sc3","suite":"0002","callID":"\#(id)","after":2,"code":"RELAY_PULL_PENDING"}"#
        let pull = V3Request.relayPull(callID: id, after: 2)
        let hint = "Retry-After: 1\r\n"
        for chunked in [true, false] {
            try await exercise(Data(body.utf8), route: pull, chunked: chunked, extra: hint,
                               status: "409 Conflict", expected: chunked ? .response(409) : .relayPullPending)
            // Valid JSON alone cannot authorize a retry if the HTTP
            // response ends before its framing is complete.
            try await exercise(Data(body.utf8), route: pull, chunked: chunked, extra: hint,
                               status: "409 Conflict", interrupted: true, expected: .response(409))
        }
        for route: V3Request in [.state(), .approvalRecord(callID: id, slot: 1),
            .relayPush(callID: id, seq: 1, data: Data([1])), .relayPull(callID: id, after: 1),
            .relayPull(callID: UUID().uuidString.lowercased(), after: 2)] {
            try await exercise(Data(body.utf8), route: route, extra: hint,
                               status: "409 Conflict", expected: .response(409))
        }
        for (key, value) in [("sc3","sc2"), ("0002","0001"), ("PENDING","INVALID"),
                             (#""after":2"#, #""after":2,"after":2"#),
                             (#""after":2"#, #""after":"2""#), ("}", #","idle":true}"#)] {
            let bad = body.replacingOccurrences(of: key, with: value)
            try await exercise(Data(bad.utf8), route: pull, extra: hint,
                               status: "409 Conflict", expected: .response(409))
        }
        for header in ["", "Retry-After: 0\r\n", "Retry-After: 01\r\n", "Retry-After: 10\r\n", hint + hint] {
            try await exercise(Data(body.utf8), route: pull, extra: header,
                               status: "409 Conflict", expected: .response(409))
        }
        try await exercise(Data(body.utf8), route: pull, extra: hint, status: "409 Conflict",
                           cache: "no-cache", expected: .response(409))
        try await exercise(Data(body.utf8), route: pull, extra: hint, status: "403 Forbidden",
                           expected: .response(403))
        try await exercise(Data(body.utf8), route: pull, extra: hint, expected: .invalid)
    }

    func testStreamLimitsOverLoopbackAndUntrustedHeaders() async throws {
        try await exercise(idle, interrupted: true, expected: .size)
        for count in [16383,16384,16385] {
            let body = idle + Data(repeating: 32, count: count - idle.count)
            for chunked in [true, false] {
                let expected: V3Error? = count == 16385 ? .size : nil
                try await exercise(body, chunked: chunked, expected: expected)
            }
        }
        try await exercise(Data([0xff]), expected: .encoding)
        try await exercise(Data(#"{"suite":"0002","suit\u0065":"0002"}"#.utf8), expected: .invalid)
        try await exercise(idle, extra: "Content-Encoding: br-custom\r\n", expected: .encoding)
        // A real gzip of the otherwise valid idle reply, produced with gzip -nc.
        let compressed = try XCTUnwrap(Data(base64Encoded:
            "H4sIAAAAAAAAA6tWKijKL8lPzs9RslIqTjZW0lEqLs0sSQXyDAwMjIDc1LyU1BQlq7TEnOJUHaWi/Pxcx+Tk1OJihFBqcWlOCZBfXVsLAOXFEHlPAAAA"))
        try await exercise(compressed, extra: "Content-Encoding: gzip\r\n", expected: .encoding)
        try await exercise(idle, extra: "Location: /state\r\n", status: "307 Temporary Redirect", expected: .response(307))
        try await exercise(idle, extra: "X-SC-Version: bad\r\n", expected: .invalid)
        try await exercise(idle, status: "409 Conflict", expected: .response(409))
        try await exercise(idle, cache: "no-cache", expected: .encoding)
        try await exercise(idle, type: "text/plain", expected: .encoding)
        try await exercise(idle, type: "application/json; charset=utf-16", expected: .encoding)
    }

    func testBodylessWatchesAndReplyVersion() async throws {
        let headers = "Cache-Control: no-store\r\nConnection: close\r\n"
        let empty = try LoopbackReply(Data("HTTP/1.1 204 No Content\r\n\(headers)\r\n".utf8))
        defer { empty.listener.cancel() }
        let client = try await connect(empty)
        try await client.wait(.changes(id))
        try await client.wait(.presence(id))
        let reply = "HTTP/1.1 200 OK\r\n\(headers)X-SC-Version: \(id)\r\nContent-Type: application/json\r\n"
        let server = try LoopbackReply(Data((reply + "Content-Length: \(idle.count)\r\n\r\n").utf8) + idle)
        defer { server.listener.cancel() }
        let observation = try await connect(server).send(.state())
        XCTAssertEqual(observation.version, id)
    }

    func testUnfinishedChunkedRepliesStopOnLimitOrTaskCancellation() async throws {
        for oversize in [false, true] {
            let sent = expectation(description: "server sent first chunk")
            let closed = expectation(description: "client closed without waiting for the last chunk")
            let reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\n" +
                        "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            let count = oversize ? 16_385 : 1
            let chunk = String(count, radix: 16) + "\r\n" + String(repeating: " ", count: count) + "\r\n"
            let server = try LoopbackReply(Data((reply + chunk).utf8), hold: true,
                                           sent: { sent.fulfill() }, closed: { closed.fulfill() })
            defer { server.listener.cancel() }
            let client = try await connect(server)
            let task = Task { try await client.send(.state()) }
            await fulfillment(of: [sent], timeout: 3)
            if !oversize { task.cancel() }
            do {
                _ = try await task.value
                XCTFail("Incomplete reply accepted")
            } catch {
                if oversize { XCTAssertEqual(error as? V3Error, .size) }
                else { XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled) }
            }
            await fulfillment(of: [closed], timeout: 3)
        }
    }

    private func connect(_ server: LoopbackReply) async throws -> V3Transport {
        let port = try await server.start()
        let profile = try XCTUnwrap(CallDeployment(approvalPort: Int(port), mediaPort: 7880))
        let enrollment = Enrollment(person: .john, server: try XCTUnwrap(URL(string: profile.approval)),
                                    session: token, ecdsaEnrolled: false)
        return try V3Transport(profile: profile, enrollment: enrollment)
    }

    private func exercise(_ data: Data, route: V3Request = .state(), chunked: Bool = false, extra: String = "",
                          status: String = "200 OK", cache: String = "no-store",
                          type mime: String = "application/json; charset=utf-8", interrupted: Bool = false,
                          expected: V3Error? = nil) async throws {
        let length = data.count + (interrupted ? 1 : 0)
        let framing = chunked ? "Transfer-Encoding: chunked" : "Content-Length: \(length)"
        var wire = Data("HTTP/1.1 \(status)\r\nContent-Type: \(mime)\r\nCache-Control: \(cache)\r\n\(extra)\(framing)\r\nConnection: close\r\n\r\n".utf8)
        if chunked {
            for offset in stride(from: 0, to: data.count, by: 311) {
                let end = min(data.count, offset + 311)
                wire += Data((String(end - offset, radix: 16) + "\r\n").utf8)
                wire += data[offset..<end] + Data("\r\n".utf8)
            }
            if !interrupted { wire += Data("0\r\n\r\n".utf8) }
        } else { wire += data }
        let server = try LoopbackReply(wire)
        defer { server.listener.cancel() }
        let client = try await connect(server)
        do {
            let result = try await client.send(route)
            guard case .view(let view) = result.reply else { return XCTFail() }
            XCTAssertNil(view.state.callID)
            XCTAssertNil(expected)
            XCTAssertLessThanOrEqual(result.started, ContinuousClock.now)
        } catch let network as URLError where interrupted && status == "200 OK" {
            // For a broken success response URLSession can report the lost
            // connection itself. A 409 must always retain its terminal status.
            XCTAssertEqual(network.code, .networkConnectionLost)
        } catch {
            let context = "bytes \(data.count), chunked \(chunked), error \(type(of: error))"
            XCTAssertNotNil(expected, context)
            XCTAssertEqual(error as? V3Error, expected, context)
        }
    }
}

/// Bind only to ephemeral loopback. No installed service or key material is used.
private nonisolated final class LoopbackReply {
    let listener: NWListener
    private let queue = DispatchQueue(label: "test.peer-reply")

    init(_ data: Data, hold: Bool = false, sent: @escaping @Sendable () -> Void = {},
         closed: @escaping @Sendable () -> Void = {}) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let queue = self.queue
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            Self.read(connection, previous: Data()) {
                connection.send(content: data, contentContext: hold ? .defaultMessage : .finalMessage,
                                isComplete: true, completion: .contentProcessed { error in
                    if error != nil { connection.cancel(); return }
                    sent()
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, done, error in
                        if done || error != nil { closed() }
                        connection.cancel()
                    }
                })
            }
        }
    }

    // Read the full request before replying. Closing a socket with unread
    // request bytes can reset the connection halfway through a streamed reply.
    private static func read(_ connection: NWConnection, previous: Data, respond: @escaping @Sendable () -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { bytes, _, done, error in
            guard let bytes, error == nil, previous.count < 8192 else { connection.cancel(); return }
            let request = previous + bytes
            if let split = request.range(of: Data("\r\n\r\n".utf8)),
               let headers = String(data: request[..<split.lowerBound], encoding: .utf8)?.lowercased() {
                let length = headers.components(separatedBy: "\r\n")
                    .first(where: { $0.hasPrefix("content-length: ") }).flatMap({ Int($0.dropFirst(16)) }) ?? 0
                if request.count - split.upperBound == length { return respond() }
            }
            if done { connection.cancel() }
            else { read(connection, previous: request, respond: respond) }
        }
    }

    func start() async throws -> UInt16 {
        let (ports, writer) = AsyncStream<UInt16>.makeStream()
        listener.stateUpdateHandler = { [weak listener] state in
            switch state {
            case .ready:
                if let port = listener?.port?.rawValue { writer.yield(port) }
                writer.finish()
            case .failed, .cancelled, .waiting: writer.finish()
            default: break
            }
        }
        listener.start(queue: queue)
        for await value in ports { return value }
        throw URLError(.cannotConnectToHost)
    }
}
#endif
