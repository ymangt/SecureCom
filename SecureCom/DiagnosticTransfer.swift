#if DEBUG || SC_CAPTURE
  import Foundation
  import CryptoKit
  import Observation
  import Security

  nonisolated extension String {
    func scHex(_ length: Int = 32) -> Bool {
      utf8.count == length && utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
  }

  nonisolated struct CollectionTicket: Codable, Sendable {
    let v: Int
    let run, source, epoch, launch, token, pin: String
    let destination, approval: URL
    let until, expires: Int
    let probes, recovery: Bool
    let command: String?

    var deadline: Date { Date(timeIntervalSince1970: Double(until) / 1000) }
    var valid: Bool {
      guard v == 1, ["A", "B"].contains(source), run.scHex(), epoch.scHex(), launch.scHex(),
        pin.scHex(64), token.scHex(64), destination.scheme == "https",
        let host = destination.host, let port = destination.port, port > 1023, port <= 65535,
        destination.absoluteString == "https://\(host):\(port)",
        approval.user == nil, approval.password == nil, approval.query == nil,
        approval.fragment == nil,
        approval.host != nil, approval.path.isEmpty,
        Double(expires) > Date.now.timeIntervalSince1970 * 1000,
        recovery
          ? command?.scHex() == true : (deadline > Date() && deadline.timeIntervalSinceNow <= 14460)
      else { return false }
      #if targetEnvironment(simulator)
        return host == "127.0.0.1" && approval.host == host && approval.scheme == "http"
      #else
        return host != "127.0.0.1" && approval.scheme == "https"
      #endif
    }

    // tmp is outside backups. Only the Xcode-paired development channel writes invitations.
    static func pending() -> [CollectionTicket] {
      let urls = try? FileManager.default.contentsOfDirectory(
        at: .temporaryDirectory, includingPropertiesForKeys: nil)
      return (urls ?? []).compactMap { url in
        guard url.lastPathComponent.hasPrefix("sc-"), url.pathExtension == "json",
          let info = try? url.resourceValues(forKeys: [
            .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey,
          ]),
          info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? 8193) <= 8192,
          let data = try? Data(contentsOf: url),
          let ticket = try? JSONDecoder().decode(Self.self, from: data),
          url.lastPathComponent == "sc-\(ticket.launch).json", ticket.valid
        else { return nil }
        return ticket
      }
    }

    func consume() throws {
      try FileManager.default.removeItem(
        at: URL.temporaryDirectory.appending(path: "sc-\(launch).json"))
    }
  }

  nonisolated private func scDigest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  nonisolated private final class CollectorTrust: NSObject, URLSessionTaskDelegate {
    let ticket: CollectionTicket
    init(_ ticket: CollectionTicket) { self.ticket = ticket }

    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) { completionHandler(nil) }

    func urlSession(
      _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
      completionHandler:
        @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
      let space = challenge.protectionSpace
      guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
        space.host == ticket.destination.host, space.port == ticket.destination.port,
        let trust = space.serverTrust,
        let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
        scDigest(SecCertificateCopyData(leaf) as Data) == ticket.pin,
        SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
        SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
        SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
        SecTrustEvaluateWithError(trust, nil)
      else { return completionHandler(.cancelAuthenticationChallenge, nil) }
      completionHandler(.useCredential, URLCredential(trust: trust))
    }
  }

  nonisolated struct CollectorReply: Decodable, Sendable {
    let run, epoch: String
    let launch, source, command, sha256: String?
    let mark, bytes, seq: Int?
  }

  nonisolated struct Health: Encodable, Sendable {
    let v = 1
    var state: String
    var build, mode, command, sha256: String?
    var bytes, seq, drops, mark: Int?
  }

  // UI-owned, single-use permission. A Mac stop closes the writer but does
  // not take away the phone's right to veto the pending upload.
  @Observable
  final class TransferConsent {
    private(set) var isPending = true
    private(set) var cancelled = false
    private var attempted = false
    @ObservationIgnored var recoveryTask: Task<Void, Never>?
    @ObservationIgnored private var wire: DiagnosticTransfer?

    func attach(_ wire: DiagnosticTransfer) throws {
      guard isPending else { throw CancellationError() }
      self.wire = wire
    }

    func authorizeFile() throws {
      guard isPending else { throw CancellationError() }
      attempted = true
    }

    func cancel() {
      guard isPending else { return }
      cancelled = true
      recoveryTask?.cancel()
      wire?.cancel()
      finish()
    }

    func finish() {
      isPending = false
      recoveryTask = nil
      wire = nil
    }

    var cancellationStatus: String { attempted ? "Transfer cancelled" : "Kept locally" }
  }

  nonisolated final class DiagnosticTransfer: Sendable {
    let ticket: CollectionTicket
    private let session: URLSession
    init(_ ticket: CollectionTicket) {
      self.ticket = ticket
      let config = URLSessionConfiguration.ephemeral
      config.httpCookieStorage = nil
      config.urlCredentialStorage = nil
      config.urlCache = nil
      config.timeoutIntervalForRequest = 20
      config.timeoutIntervalForResource = 35
      config.tlsMinimumSupportedProtocolVersion = .TLSv12
      config.httpMaximumConnectionsPerHost = 1
      session = URLSession(
        configuration: config, delegate: CollectorTrust(ticket), delegateQueue: nil)
    }
    func cancel() { session.invalidateAndCancel() }

    private func post(_ payload: Data, command: String? = nil, digest: String? = nil) async throws
      -> CollectorReply
    {
      guard Double(ticket.expires) > Date.now.timeIntervalSince1970 * 1000 else {
        throw URLError(.userAuthenticationRequired)
      }
      var req = URLRequest(
        url: ticket.destination.appending(path: command == nil ? "control" : "file"))
      req.httpMethod = "POST"
      req.allHTTPHeaderFields = [
        "Authorization": ticket.token, "X-Run": ticket.run, "X-Launch": ticket.launch,
        "X-Source": ticket.source, "X-Epoch": ticket.epoch,
        "Content-Type": "application/octet-stream",
      ]
      req.setValue(command, forHTTPHeaderField: "X-Command")
      req.setValue(digest, forHTTPHeaderField: "X-Digest")
      try Task.checkCancellation()
      let (data, response) = try await session.upload(for: req, from: payload)
      guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 2048 else {
        throw URLError(.badServerResponse)
      }
      let result = try JSONDecoder().decode(CollectorReply.self, from: data)
      guard result.run == ticket.run, result.epoch == ticket.epoch else {
        throw URLError(.badServerResponse)
      }
      return result
    }

    @concurrent func control(_ health: Health) async throws -> CollectorReply {
      let result = try await post(JSONEncoder().encode(health))
      guard result.launch == ticket.launch, result.command?.scHex() != false else {
        throw URLError(.badServerResponse)
      }
      return result
    }

    // Revalidate the entire file before transmission, including after process death.
    // Equality with the typed re-encoding rejects extra keys, trailing fragments and duplicate keys.
    @concurrent func transfer(_ file: URL, command: String, consent: TransferConsent) async throws -> Int {
      let info = try file.resourceValues(forKeys: [
        .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
      ])
      guard info.isRegularFile == true, info.isSymbolicLink != true,
        (info.fileSize ?? Int.max) <= 32_000_000
      else { throw URLError(.fileIsDirectory) }
      let raw = try Data(contentsOf: file)
      guard let newline = raw.lastIndex(of: 10), raw.count <= 32_000_000 else {
        throw URLError(.cannotDecodeRawData)
      }
      let data = Data(raw[...newline])
      let decoder = JSONDecoder()
      var last: RunEvent?
      for line in data.split(separator: 10, omittingEmptySubsequences: false).dropLast() {
        try Task.checkCancellation()
        let row = try decoder.decode(RunEvent.self, from: line)
        guard row.run == ticket.run, row.epoch == ticket.epoch, row.source == ticket.source,
          row.v == (last?.v ?? row.v), row.seq > (last?.seq ?? 0), row.ms >= (last?.ms ?? 0), last?.kind != .end,
          row.valid, line.count < 2048, !line.contains(92), row.kind != .begin || last == nil,
          let object = try JSONSerialization.jsonObject(with: line) as? NSDictionary,
          object.isEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(row))),
          line.filter({ $0 == 58 }).count == object.count
        else { throw URLError(.cannotDecodeRawData) }
        last = row
      }
      guard let last,
        ticket.recovery || (last.kind == .end && last.reason == .remote && raw.count == data.count)
      else { throw URLError(.cannotDecodeRawData) }
      let sha = scDigest(data)
      let sealed = try await control(
        Health(state: "sealed", command: command, sha256: sha, bytes: data.count))
      guard sealed.command == command else { throw URLError(.badServerResponse) }
      try await consent.authorizeFile()
      let received = try await post(data, command: command, digest: sha)
      guard received.source == ticket.source, received.bytes == data.count, received.sha256 == sha,
        received.seq == last.seq
      else { throw URLError(.badServerResponse) }
      return data.count
    }
  }

  extension Diagnostics {
    var epochFile: URL { Self.folder(for: run).appending(path: "\(source)-\(epoch).ndjson") }

    func participate(_ ticket: CollectionTicket, attached: Bool) {
      invitation = ticket
      record(.onset, attached ? .attached : .started)
      let cap = max(0, ticket.deadline.timeIntervalSinceNow)
      limitTask = Task { [weak self] in
        try? await Task.sleep(for: .seconds(cap))
        guard !Task.isCancelled else { return }
        self?.stop(.expired)
      }
      controlTask = Task { [weak self] in await self?.listen(ticket) }
      if ticket.probes { calibrate() }
    }

    func calibrate() {
      guard let ticket = invitation, ticket.probes, !closing, probeTask == nil else { return }
      probeTask = Task {
        defer { probeTask = nil }
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        for _ in 0..<3 where !closing && !Task.isCancelled {
          var request = URLRequest(
            url: ticket.approval.appending(path: "calibrate"), timeoutInterval: 2)
          request.httpMethod = "POST"
          guard let link = link(&request, server: ticket.approval) else { return }
          record(.send) {
            $0.route = .calibrate
            $0.req = link
          }
          do {
            let (_, response) = try await session.data(for: request)
            record(.response) {
              $0.route = .calibrate
              $0.req = link
              $0.status = (response as? HTTPURLResponse)?.statusCode
            }
          } catch {
            record(.transport, Self.error(error)) {
              $0.route = .calibrate
              $0.req = link
            }
          }
        }
      }
    }

    private func listen(_ ticket: CollectionTicket) async {
      let wire = DiagnosticTransfer(ticket)
      defer { wire.cancel() }
      var retries = 0
      while !closing && !finished && !Task.isCancelled {
        guard let build else {
          try? await Task.sleep(for: .milliseconds(100))
          continue
        }
        #if targetEnvironment(simulator)
          let mode = "simulator"
        #else
          let mode = "phone"
        #endif
        do {
          let result = try await wire.control(
            Health(
              state: "recording", build: build, mode: mode, seq: sequence,
              drops: drops, mark: remoteMark))
          guard !closing, !finished else { return }
          retries = 0
          connection = "Mac connected"
          if let count = result.mark, count > remoteMark {
            remoteMark = count
            nextMarker()
            if result.command == nil { calibrate() }
          }
          if let stopID = result.command {
            Self.registry.recovering.insert(run)
            defer { Self.registry.recovering.remove(run) }
            guard Date() < ticket.deadline else { stop(.expired); return }
            stop(.remote)
            guard let consent = automaticTransfer else { return }
            defer { consent.finish() }
            async let acknowledged = try? wire.control(Health(state: "ack", command: stopID))
            await drain()
            _ = await acknowledged
            guard consent.isPending, !Task.isCancelled else { return }
            if failed {
              _ = try? await wire.control(Health(state: "failed"))
              return
            }
            connection = "Transferring"
            let result = await Self.upload(ticket, command: stopID, consent: consent)
            connection = result
            return
          }
        } catch {
          guard !closing else { return }
          connection = "Offline · saving locally"
          retries = min(5, retries + 1)
          try? await Task.sleep(for: .seconds(1 << (retries - 1)))
        }
      }
      if failed { _ = try? await wire.control(Health(state: "failed")) }
    }

    static func upload(_ ticket: CollectionTicket, command: String, consent: TransferConsent) async -> String {
      let wire = DiagnosticTransfer(ticket)
      defer { wire.cancel(); consent.finish() }
      do { try consent.attach(wire) } catch { return consent.cancellationStatus }
      let path = folder(for: ticket.run).appending(path: "\(ticket.source)-\(ticket.epoch).ndjson")
      for delay in [0, 1, 2, 4, 8, 16, 30, 60] {
        do {
          try await Task.sleep(for: .seconds(delay))
          guard consent.isPending else { return consent.cancellationStatus }
          if !ticket.recovery {
            let reply = try await wire.control(Health(state: "ack", command: command))
            guard reply.command == command else { return "Recovery pending" }
          }
          guard consent.isPending else { return consent.cancellationStatus }
          let count = try await wire.transfer(path, command: command, consent: consent)
          return "Verified · \(count) bytes"
        } catch {
          if consent.cancelled { return consent.cancellationStatus }
          if Task.isCancelled || Double(ticket.expires) <= Date.now.timeIntervalSince1970 * 1000 {
            break
          }
        }
      }
      return "Recovery pending"
    }
  }

  nonisolated private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) { completionHandler(nil) }
  }
#endif
