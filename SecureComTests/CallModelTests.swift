import AVFAudio
import Foundation
import LocalAuthentication
import Security
import SwiftUI
import UIKit
import XCTest
@testable import SecureCom

final class CallModelTests: XCTestCase {
    @MainActor
    func testApplicationRejectsOnlyKeyboardExtensions() throws {
        // Exercise the delegate installed by SwiftUI, including the forwarding path.
        let application = UIApplication.shared
        let delegate = try XCTUnwrap(application.delegate)
        let other = UIApplication.ExtensionPointIdentifier(rawValue: "test.unrelated-extension")
        XCTAssertEqual(delegate.application?(application, shouldAllowExtensionPointIdentifier: .keyboard), false)
        XCTAssertEqual(delegate.application?(application, shouldAllowExtensionPointIdentifier: other), true)
    }

    @MainActor
    func testRecoveryPresentationWaitsForConfirmationWithoutRepeatingPacketUpdates() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        let call = CallPresentation(model: model, person: .john)
        fixture.backend.recovering = true
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        fixture.audio.activity = AudioActivity(attempt: attempt)
        let track = ObjectIdentifier(fixture.audio)
        for count in 0...1 {
            fixture.audio.activity?.sample(microphone: true, track: track, packets: UInt64(count))
        }
        XCTAssertNil(call.liveAttempt)
        XCTAssertEqual(call.subtitle, "Mic on · Confirming recovery")
        XCTAssertTrue(call.audioDescription.contains("Mark may already hear you"))
        let confirming = call.announcements
        XCTAssertEqual(confirming, ["Your mic is on", "Confirming recovery"])
        fixture.audio.activity?.sample(microphone: true, track: track, packets: 2)
        XCTAssertEqual(call.announcements, confirming)
        fixture.backend.awaitingAudio = []
        await model.refresh()
        XCTAssertEqual(call.liveAttempt, attempt)
        XCTAssertEqual(call.newAnnouncements(previous: confirming, next: call.announcements), ["Live with Mark"])
        XCTAssertTrue(call.newAnnouncements(previous: call.announcements, next: call.announcements).isEmpty)
        XCTAssertEqual(fixture.backend.tokenRequests, 0)
    }

    #if targetEnvironment(simulator)
    // Only synthetic session data. Never capture the app window or a real installation.
    @MainActor
    func testCallLayoutSamples() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        func render(_ name: String, width: CGFloat, height: CGFloat, type: DynamicTypeSize, scheme: ColorScheme) {
            let view = ReleaseCallView(model: model, person: .john)
                .environment(\.dynamicTypeSize, type)
                .environment(\.colorScheme, scheme)
                .frame(width: width, height: height)
                .ignoresSafeArea()
            let host = UIHostingController(rootView: view)
            host.safeAreaRegions = []
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: width, height: height)
            window.rootViewController = host
            window.isHidden = false
            defer { window.isHidden = true }
            host.view.layoutIfNeeded()
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(size: host.view.bounds.size, format: format).image { _ in
                XCTAssertTrue(host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true))
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        fixture.backend.initiator = "Mark"
        fixture.backend.localApproved = false
        fixture.backend.remaining = 55_000
        await model.refresh()
        render("Approval", width: 390, height: 760, type: .large, scheme: .light)
        render("Large text", width: 320, height: 568, type: .accessibility3, scheme: .dark)
        fixture.backend.localApproved = true
        fixture.backend.remaining = nil
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        fixture.audio.activity = AudioActivity(attempt: attempt)
        for count in 0...1 {
            fixture.audio.activity?.sample(microphone: true, track: ObjectIdentifier(fixture.audio), packets: UInt64(count))
        }
        XCTAssertTrue(model.callConnected)
        render("Live", width: 320, height: 540, type: .large, scheme: .dark)
        fixture.audio.activity?.pause()
        render("Paused", width: 390, height: 760, type: .large, scheme: .light)
        fixture.backend.ended = true
        fixture.backend.closurePending = true
        fixture.backend.removalPending = true
        await model.refresh()
        fixture.audio.stopState = .unconfirmed
        render("Cleanup", width: 390, height: 760, type: .large, scheme: .dark)
        XCTAssertEqual(fixture.backend.tokenRequests, 0)
        XCTAssertEqual(fixture.backend.approvalRequests, 0)
    }
    #endif

    @MainActor
    func testApprovalPresentationFollowsRequiredEvidenceAndCallRevision() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        let call = CallPresentation(model: model, person: .john)
        fixture.backend.initiator = "Mark"
        fixture.backend.localApproved = false
        await model.refresh()
        XCTAssertEqual(call.heading, "Mark is calling")
        XCTAssertTrue(call.approval(.mark).verified)
        XCTAssertFalse(call.approval(.john).verified)
        XCTAssertEqual(call.primary, .approve)
        XCTAssertEqual(call.endTitle, "Decline")
        fixture.identity.duringAuthentication = {
            XCTAssertEqual(call.heading, "Approving…")
            XCTAssertEqual(call.approval(.john).status, "Checking…")
            fixture.backend.callID = "replacement"
            await model.refresh()
            XCTAssertTrue(model.busy)
            XCTAssertFalse(model.approvalInProgress)
            XCTAssertEqual(call.approval(.john).status, "Pending")
        }
        await model.approve()
        XCTAssertFalse(model.approvalInProgress)
        XCTAssertEqual(fixture.backend.approvalRequests, 0)
        for result in [SignatureResult.invalid, .missing, .expired, .pending, .notChecked, .unavailable] {
            let row = CallPresentation.Approval(owner: .john, result: .init(mlDsa: result, ecdsa: .verified),
                                                current: true, checking: false)
            XCTAssertEqual(row.status, result.title)
            XCTAssertFalse(row.verified)
        }
        let absent = CallPresentation.Approval(owner: .mark, result: nil, current: true, checking: false)
        XCTAssertEqual(absent.status, "Unknown")
        XCTAssertFalse(absent.verified)
    }

    @MainActor
    func testPresentationTracksPublicationProgressAndStaleAudioIndependently() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        let call = CallPresentation(model: model, person: .john)
        await model.refresh()
        XCTAssertEqual(call.primary, .join)
        XCTAssertEqual(call.endTitle, "End Call")
        XCTAssertEqual(call.notices.first, "Joining audio turns on your mic.")
        XCTAssertNil(model.audioAttempt)
        XCTAssertEqual(call.microphone, .off)
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        XCTAssertEqual(call.microphone, .pending("Starting audio…"))
        let track = ObjectIdentifier(fixture.audio)
        let now = ContinuousClock.now
        fixture.audio.activity = AudioActivity(attempt: attempt)
        fixture.audio.activity?.sample(microphone: true, track: track, packets: 0, now: now)
        XCTAssertNil(call.liveAttempt)
        XCTAssertEqual(call.heading, "Your mic is on")
        XCTAssertEqual(call.endTitle, "Hang Up")
        XCTAssertEqual(model.endAction, .canceled)
        fixture.audio.activity?.sample(microphone: true, track: track, packets: 1, now: now)
        XCTAssertEqual(call.liveAttempt, attempt)
        XCTAssertEqual(call.heading, "Live with Mark")
        fixture.audio.activity?.sample(microphone: true, track: track, packets: 1, now: now + .seconds(4))
        XCTAssertNil(call.liveAttempt)
        XCTAssertEqual(call.endTitle, "Hang Up")
        fixture.audio.activity?.reconnect()
        XCTAssertEqual(call.microphone, .pending("Reconnecting audio…"))
        fixture.audio.activity?.sample(microphone: true, track: track, packets: 2)
        fixture.audio.activity?.sample(microphone: true, track: track, packets: 3)
        fixture.backend.offline = true
        await model.refresh()
        XCTAssertNil(call.liveAttempt)
        XCTAssertFalse(call.approval(.john).verified)
        XCTAssertEqual(call.microphone, .published)
        XCTAssertEqual(call.room, "Granted (last known)")
        XCTAssertEqual(call.endTitle, "Hang Up")
        XCTAssertTrue(call.notices.isEmpty)
        await model.endCall()
        XCTAssertEqual(call.endTitle, "Retry Ending Call")
        XCTAssertNil(call.primary)
        XCTAssertFalse(call.approval(.mark).verified)
    }

    @MainActor
    func testPauseExplainsAutomaticRecoveryWithoutChangingIntent() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        let call = CallPresentation(model: model, person: .john)
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        fixture.audio.activity = AudioActivity(attempt: attempt)
        fixture.audio.activity?.pause()
        XCTAssertEqual(call.microphone, .off)
        XCTAssertTrue(call.subtitle.contains("automatically"))
        XCTAssertTrue(call.subtitle.contains("Mark"))
        XCTAssertEqual(call.audioDescription, "Mic off · Waiting for peer audio")
        fixture.audio.activity?.beginPublication()
        XCTAssertNil(call.resumeNotice)
        XCTAssertEqual(call.microphoneAnnouncement, "Restoring microphone…")
        fixture.audio.activity?.resume()
        XCTAssertEqual(call.microphone, .pending("Restoring microphone…"))
        XCTAssertFalse(model.callConnected)
        XCTAssertNil(call.resumeNotice)
        XCTAssertEqual(model.audioAttempt, attempt)
        XCTAssertEqual(fixture.backend.tokenRequests, 0)
    }

    @MainActor
    func testPendingCallActionsFollowRoleAndRequiredApproval() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let call = CallPresentation(model: fixture.model, person: .john)
        fixture.backend.localApproved = false
        fixture.backend.peerApproved = false
        await fixture.model.refresh()
        XCTAssertEqual(call.endTitle, "Cancel")
        XCTAssertEqual(call.primary, .approve)
        XCTAssertEqual(call.subtitle, "Both must approve within one minute of each other.")
        fixture.backend.initiator = "Mark"
        await fixture.model.refresh()
        XCTAssertEqual(call.endTitle, "Decline")
        await fixture.model.approve()
        XCTAssertTrue(call.approval(.john).verified)
        XCTAssertEqual(call.endTitle, "Withdraw")
        XCTAssertNil(call.primary)
        XCTAssertEqual(call.microphone, .off)
        fixture.backend.offline = true
        await fixture.model.refresh()
        XCTAssertFalse(call.approval(.john).verified)
        XCTAssertEqual(call.endTitle, "Withdraw")
        XCTAssertEqual(call.room, "Locked (last known)")
    }

    @MainActor
    func testPublishedBeforePacketsKeepsCancelRequestAndRetryReason() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        let call = CallPresentation(model: model, person: .john)
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        fixture.audio.activity = AudioActivity(attempt: attempt)
        fixture.audio.activity?.sample(microphone: true, track: nil, packets: nil)
        XCTAssertEqual(call.endTitle, "Hang Up")
        await model.endCall()
        XCTAssertEqual(fixture.backend.endActions, ["cancel"])
        XCTAssertEqual(call.endTitle, "Retry Ending Call")
        XCTAssertNil(call.primary)
        XCTAssertFalse(call.approval(.john).verified)
        fixture.backend.confirmHangUp = true
        await model.endCall()
        XCTAssertEqual(fixture.backend.endActions, ["cancel", "cancel"])
        XCTAssertEqual(call.microphone, .off)
        XCTAssertNil(model.audioAttempt)
    }

    @MainActor
    func testEndedPresentationSeparatesRevocationFromAllThreeCleanupWarnings() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let call = CallPresentation(model: fixture.model, person: .john)
        fixture.backend.ended = true
        fixture.backend.closurePending = true
        fixture.backend.removalPending = true
        fixture.audio.stopState = .unconfirmed
        await fixture.model.refresh()
        XCTAssertEqual(call.heading, "Call ended")
        XCTAssertEqual(call.revocation, "Both approvals ended.")
        fixture.backend.termination = ["reason": "canceled", "by": "Mark"]
        await fixture.model.refresh()
        XCTAssertEqual(call.heading, "Mark ended the call")
        XCTAssertEqual(call.microphone, .stopping(.unconfirmed))
        XCTAssertEqual(call.warnings.map(\.id), ["room-closure-warning", "participant-removal-warning"])
        XCTAssertTrue(call.announcements.contains(MicrophoneStop.unconfirmed.rawValue))
        XCTAssertTrue(call.warnings.allSatisfy { call.announcements.contains($0.text) })
        let beforeStop = call.announcements
        fixture.audio.stopState = nil
        XCTAssertEqual(call.newAnnouncements(previous: beforeStop, next: call.announcements), ["Microphone off"])
        fixture.audio.stopState = .unconfirmed
        XCTAssertFalse(call.approval(.mark).verified)
        fixture.backend.peerApproved = false
        await fixture.model.refresh()
        XCTAssertEqual(call.revocation, "Your approval was revoked.")
        XCTAssertEqual(call.heading, "Mark canceled the call")
        fixture.backend.localApproved = false
        await fixture.model.refresh()
        XCTAssertNil(call.revocation)
        fixture.backend.peerApproved = true
        await fixture.model.refresh()
        XCTAssertEqual(call.revocation, "Mark’s approval was revoked.")
    }

    @MainActor
    func testCountdownOnlyForCurrentUnmatchedApprovalAndNeverAuthorizesAudio() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        let call = CallPresentation(model: model, person: .john)
        fixture.backend.localApproved = false
        await model.refresh()
        XCTAssertNil(call.approvalExpiry)
        fixture.backend.remaining = 55_000
        await model.refresh()
        let expiry = try XCTUnwrap(call.approvalExpiry)
        XCTAssertEqual(call.approvalCountdown(until: expiry, now: expiry - .seconds(1)), "You have 1 second left to approve")
        XCTAssertEqual(call.approvalCountdown(until: expiry, now: expiry), "Checking approval status…")
        XCTAssertEqual(CallPresentation.countdown(until: expiry, now: expiry - .milliseconds(1001)), "2 seconds left to approve")
        XCTAssertEqual(CallPresentation.countdown(until: expiry, now: expiry - .milliseconds(1)), "1 second left to approve")
        XCTAssertEqual(CallPresentation.countdown(until: expiry, now: expiry), "Checking approval status…")
        XCTAssertEqual(call.primary, .approve)
        XCTAssertNil(model.audioAttempt)
        fixture.backend.offline = true
        await model.refresh()
        XCTAssertNil(call.approvalExpiry)
        fixture.backend.offline = false
        fixture.backend.remaining = 60_001
        await model.refresh()
        XCTAssertNil(call.approvalExpiry)
        fixture.backend.remaining = 1000
        fixture.backend.peerApproved = false
        await model.refresh()
        XCTAssertNil(call.approvalExpiry)
        fixture.backend.localApproved = true
        await model.refresh()
        XCTAssertNotNil(call.approvalExpiry)
        fixture.backend.peerApproved = true
        await model.refresh()
        XCTAssertNil(call.approvalExpiry)
        XCTAssertNil(model.audioAttempt)
        XCTAssertEqual(fixture.backend.tokenRequests, 0)
    }

    #if DEBUG
    @MainActor
    func testBoundedBurstAndLateOwner() async throws {
        let prior = Diagnostics.current
        defer { Diagnostics.current=prior }
        for capacity in [16,64,128,256] {
            let folder=URL.temporaryDirectory.appending(path:UUID().uuidString)
            let log=try XCTUnwrap(Diagnostics(run:String(repeating:"b",count:32),source:"A",directory:folder,capacity:capacity))
            Diagnostics.current=log
            Diagnostics.$owningEpoch.withValue("old") {
                Diagnostics.current?.record(.tap,.end)
            }
            for _ in 0..<100 { log.nextMarker() }
            log.stop()
            await log.drain()
            XCTAssertEqual(log.mark,100)
            if capacity>=128 { XCTAssertEqual(log.drops,0) }
            else { XCTAssertGreaterThan(log.drops,0) }
            let bytes=try Data(contentsOf:folder.appending(path:"A-\(log.epoch).ndjson"))
            XCTAssertFalse(String(decoding:bytes,as:UTF8.self).contains("\"tap\""))
            try FileManager.default.removeItem(at:folder)
        }
    }

    @MainActor
    func testControllerCosts() async throws {
        guard let folder=ProcessInfo.processInfo.environment["SC_BENCH"] else { throw XCTSkip("Run with the private benchmark collector") }
        let dir=URL(fileURLWithPath:folder)
        let tickets=try JSONDecoder().decode([CollectionTicket].self,from:Data(contentsOf:dir.appending(path:"tickets.json")))
        guard tickets.count == 44 else { return XCTFail("Expected two control tickets in each of 22 blocks") }
        var index=0
        let original=Diagnostics.current
        defer { Diagnostics.current=original }
        var rows=[[String:Double]]()
        func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds)/1e6 }
        func cpu() -> Double { Double(clock())*1000/Double(CLOCKS_PER_SEC) }
        for block in 0..<22 {
            for arm in (block.isMultiple(of:2) ? [0,1,3,2] : [2,3,1,0]) {
                let ticket=tickets[arm >= 2 ? index : 0]
                if arm>=2 { index+=1 }
                let room=AudioRoomStub()
                let audio=CallAudio { room }
                let fixture=try CallFixture(client:audio)
                defer { fixture.clear() }
                fixture.backend.localApproved=false
                let model=fixture.model
                await model.refresh()
                var row=["arm":Double(arm)]
                let log=arm==0 ? nil : Diagnostics(run:arm>=2 ? ticket.run : UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased(),source:"A",server:ticket.approval,epoch:arm>=2 ? ticket.epoch : nil)
                Diagnostics.current=log
                if let log {
                    try await waitUntil { log.ready || log.failed }
                    XCTAssertFalse(log.failed)
                }
                var wire:DiagnosticTransfer?
                if arm>=2, let log {
                    let client=DiagnosticTransfer(ticket)
                    wire=client
                    let start=now()
                    let health=Health(state:"recording",build:log.build,mode:"simulator",seq:log.sequence,drops:log.drops)
                    _ = try await client.control(health)
                    row["control"]=now()-start
                    let beforeProbes = now()
                    log.invitation = ticket
                    log.calibrate()
                    await log.probeTask?.value
                    row["probes"]=now()-beforeProbes
                }
                let active=Diagnostics.current
                let c=cpu(), begin=now()
                await model.approve()
                row["approval"]=now()-begin
                XCTAssertTrue(model.localApprovalVerified)
                let attempt=try XCTUnwrap(model.audioAttempt)
                let worker=Task { await model.runAudio(attempt) }
                try await waitUntil { room.capturing }
                fixture.backend.offline=true
                let end=now()
                await model.endCall()
                while !room.inputBlocked && now()-end<1000 { await Task.yield() }
                row["input"]=now()-end
                XCTAssertTrue(room.inputBlocked)
                await worker.value
                try await waitUntil { audio.stopState==nil }
                let scheduling=now()
                await Task.yield()
                row["yield"]=now()-scheduling
                row["cpu"]=cpu()-c
                let sealing=now()
                active?.stop(.remote)
                await active?.drain()
                row["seal"]=now()-sealing
                row["drainedCPU"]=cpu()-c
                row["drops"]=Double(active?.drops ?? 0)
                if let active {
                    XCTAssertFalse(active.failed)
                    XCTAssertEqual(active.drops,0)
                    let raw = try Data(contentsOf:active.epochFile)
                    row["bytes"]=Double(raw.count)
                    if arm>=2 {
                        let events = try raw.split(separator:10).map { try JSONDecoder().decode(RunEvent.self,from:$0) }
                        XCTAssertEqual(events.filter{$0.kind == .response && $0.route == .calibrate && $0.status == 204}.count,3)
                    }
                    if let wire, arm==3 {
                        let start=now()
                        let status=try await wire.control(Health(state:"recording",build:active.build,mode:"simulator",seq:active.sequence,drops:0))
                        let command=try XCTUnwrap(status.command)
                        _ = try await wire.control(Health(state:"ack",command:command))
                        _ = try await wire.transfer(active.epochFile,command:command,consent:TransferConsent())
                        row["upload"]=now()-start
                    }
                    await active.deleteRun()
                }
                wire?.cancel()
                var usage=rusage()
                getrusage(RUSAGE_SELF,&usage)
                row["peakMB"]=Double(usage.ru_maxrss)/1e6
                if block>=2 { rows.append(row) }
                Diagnostics.current=nil
            }
        }
        try JSONEncoder().encode(rows).write(to:dir.appending(path:"results.json"),options:.atomic)
    }

    @MainActor
    private func captured(_ body: () async throws -> Void) async throws -> [[String: Any]] {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let log = try XCTUnwrap(Diagnostics(run: String(repeating: "a", count: 32), source: "A", directory: dir))
        let prior = Diagnostics.current
        Diagnostics.current = log
        defer {
            log.stop()
            Diagnostics.current = prior
            try? FileManager.default.removeItem(at: dir)
        }
        try await body()
        log.stop()
        await log.drain()
        XCTAssertFalse(log.failed)
        XCTAssertEqual(log.drops, 0)
        let url = dir.appending(path: "A-\(log.epoch).ndjson")
        let data = try Data(contentsOf: url)
        let text = String(decoding: data, as: UTF8.self)
        for secret in ["test-enrollment", "test-room-access", "approved-call", "FAKE-SECRET", "example.test", "127.0.0.1", "test-session"] {
            XCTAssertFalse(text.contains(secret))
        }
        let events = try data.split(separator: 10).map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
        XCTAssertEqual(events.first?["kind"] as? String, "begin")
        XCTAssertEqual(events.last?["kind"] as? String, "end")
        XCTAssertEqual(events.compactMap { $0["seq"] as? Int }, Array(1...events.count))
        return events
    }

    @MainActor
    func testAttemptEvidenceIsTypedAndSetupIsNotAnExchange() async throws {
        let id = String(repeating: "a", count: 32)
        let alias = String(id.prefix(24))
        func decode(_ fields: [String: Any]) -> Bool {
            var object: [String: Any] = ["v": 2, "source": "A", "run": id, "epoch": id,
                "wall": 1, "ms": 1, "seq": 1, "op": 1, "call": alias]
            object.merge(fields) { _, new in new }
            guard let data = try? JSONSerialization.data(withJSONObject: object),
                  let row = try? JSONDecoder().decode(RunEvent.self, from: data) else { return false }
            return row.valid
        }
        let results: [[String: Any]] = [
            ["kind":"approvalSubmission", "reason":"submitted"],
            ["kind":"authorityResult", "reason":"confirmed"],
            ["kind":"recordVerification", "reason":"success", "slot":2],
            ["kind":"handshake", "reason":"started"],
            ["kind":"bilateralAccept", "reason":"success"],
            ["kind":"attemptCanceled", "reason":"expired", "deadline":1000],
            ["kind":"audioOff", "reason":"confirmed", "mic":false, "live":false, "running":false],
        ]
        for row in results {
            XCTAssertTrue(decode(row))
            for change: [String:Any] in [["v":1], ["v":3], ["source":"N"], ["op":0], ["call":id],
                                         ["kind":"relay"], ["kind":"unknownKind"], ["reason":"storage"],
                                         ["req":alias], ["packets":42], ["mic":true]] {
                XCTAssertFalse(decode(row.merging(change) { _, new in new }))
            }
        }
        XCTAssertFalse(decode(["kind":"recordVerification", "reason":"success"]))
        XCTAssertFalse(decode(["kind":"audioOff", "reason":"confirmed"]))
        XCTAssertTrue(decode(["v":1, "kind":"send", "route":"register", "req":alias]))
        XCTAssertFalse(decode(["kind":"send", "route":"register", "req":alias]))
        XCTAssertTrue(decode(["kind":"send", "route":"relayPush", "req":alias]))
        XCTAssertFalse(decode(["v":1, "kind":"send", "route":"relayPush", "req":alias]))
        let events = try await captured {
            let fixture = try CallFixture(enrolled: false)
            defer { fixture.clear() }
            fixture.model.serverAddress = "http://127.0.0.1:8787"
            fixture.model.code = "first"
            await fixture.model.register()
            XCTAssertEqual(fixture.backend.registrations.count, 1)
        }
        XCTAssertTrue(events.allSatisfy { $0["v"] as? Int == 2 && $0["route"] as? String != "register" })
    }

    @MainActor
    func testEvidenceSurvivesLostApprovalAndStalePollWithoutChangingTrace() async throws {
        let events = try await captured {
            let fixture = try CallFixture()
            defer { fixture.clear() }
            let model = fixture.model, backend = fixture.backend
            backend.localApproved = false
            await model.refresh()
            backend.beforeApprovalResponse = { try? await Task.sleep(for: .milliseconds(30)) }
            await model.approve()
            XCTAssertTrue(model.localApprovalVerified)
            backend.confirmHangUp = true
            backend.beforeStateResponse = { await model.endCall() }
            await model.refresh()
            XCTAssertTrue(model.state.ended)
            model.trace.clear()
            XCTAssertTrue(model.trace.entries.isEmpty)
        }
        let approval = events.filter { $0["route"] as? String == "approve" }
        XCTAssertEqual(approval.compactMap { $0["kind"] as? String }, ["send", "transport"])
        XCTAssertEqual(try XCTUnwrap(approval.first?["req"] as? String), approval.last?["req"] as? String)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(approval.last?["ms"] as? Double) - (approval.first?["ms"] as? Double ?? 0), 25)
        XCTAssertTrue(events.contains { $0["reason"] as? String == "generation" })
        XCTAssertTrue(events.contains { $0["kind"] as? String == "applied" && $0["required"] as? String == "verified" })
    }

    @MainActor
    func testCaptureSeesDiscardedAuthenticationAndInterruptedPublish() async throws {
        let events = try await captured {
            let room = AudioRoomStub()
            room.pauseAt = .publish
            let audio = CallAudio { room }
            let fixture = try CallFixture(client: audio)
            defer { fixture.clear() }
            let model = fixture.model, backend = fixture.backend
            backend.localApproved = false
            await model.refresh()
            fixture.identity.duringAuthentication = { backend.ended = true }
            await model.approve()
            XCTAssertEqual(fixture.identity.signatures, 0)
            backend.callID = "FAKE-SECRET"
            backend.ended = false
            backend.localApproved = true
            await model.refresh()
            model.joinAudio()
            let attempt = try XCTUnwrap(model.audioAttempt)
            let join = Task { await model.runAudio(attempt) }
            try await waitUntil { room.paused }
            backend.offline = true
            await model.endCall()
            try await waitUntil { room.inputBlocked }
            room.resume()
            await join.value
            try await waitUntil { audio.stopState == nil }
            let relaunched = CallModel(audio: AudioClientSpy(), defaults: fixture.defaults,
                                       identity: fixture.identity, requestData: backend.response)
            backend.offline = false
            await relaunched.refresh()
            XCTAssertNil(relaunched.audioAttempt)
        }
        let kinds = events.compactMap { $0["kind"] as? String }
        for kind in ["revalidate", "discarded", "cancel", "suspend", "publish", "stopped", "restoredEnd"] {
            XCTAssertTrue(kinds.contains(kind), kind)
        }
        XCTAssertLessThan(try XCTUnwrap(kinds.firstIndex(of: "suspend")), try XCTUnwrap(kinds.lastIndex(of: "publish")))
        let owners = events.filter { ["suspend","publish","stopped"].contains($0["kind"] as? String ?? "") }
        XCTAssertEqual(Set(owners.compactMap { $0["op"] as? Int }).count, 1)
    }

    @MainActor
    func testDiagnosticLaunchRequiresExistingEnrollmentAndExplicitPhoneConsent() async throws {
        let server = try XCTUnwrap(URL(string: "http://127.0.0.1:8787"))
        let run = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let args = ["app", "--sc-run", run, "A", server.absoluteString]
        let setup = CaptureRegistry()
        setup.prepareLaunch(server: nil, args: args)
        setup.prepareLaunch(server: server, args: args)
        XCTAssertNil(setup.active)
        XCTAssertNil(setup.manual)
        let wrong = CaptureRegistry()
        wrong.prepareLaunch(server: URL(string: "http://127.0.0.1:8788"), args: args)
        XCTAssertNil(wrong.active)
        XCTAssertNil(wrong.manual)
        let phone = CaptureRegistry()
        phone.prepareLaunch(server: server, args: args, allowSimulatorAutomation: false)
        XCTAssertNil(phone.active)
        XCTAssertEqual(phone.manual?.run, run)
        XCTAssertFalse(FileManager.default.fileExists(atPath: Diagnostics.folder(for: run).path))
        phone.startManual(server: server)
        XCTAssertNil(phone.manual)
        let log = try XCTUnwrap(phone.active)
        log.stop()
        await log.drain()
        XCTAssertFalse(log.failed)
        await log.deleteRun()
        XCTAssertTrue(log.deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: Diagnostics.folder(for: run).path))
    }

    @MainActor
    func testDiagnosticsObserveBothIOS27AudioNotifications() async throws {
        let run = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let log = try XCTUnwrap(Diagnostics(run: run, source: "A"))
        let center = NotificationCenter.default
        center.post(name: AVAudioSession.didBecomeInactiveNotification, object: nil)
        center.post(name: AVAudioSession.resumptionRecommendationNotification, object: nil)
        // Wait for the two records, independently of concurrent network path events.
        var reasons: [Cause] = []
        let deadline = ContinuousClock.now + .seconds(3)
        while reasons.count < 2, !log.failed, ContinuousClock.now < deadline {
            await Task.yield()
            guard let data = try? Data(contentsOf: log.epochFile) else { continue }
            reasons = data.split(separator: 10).compactMap { line in
                let event = try? JSONDecoder().decode(RunEvent.self, from: Data(line))
                return event?.kind == .interruption ? event?.reason : nil
            }
        }
        log.stop()
        await log.drain()
        await log.deleteRun()
        XCTAssertTrue(log.deleted)
        XCTAssertFalse(log.failed)
        XCTAssertTrue(reasons.contains(.inactive))
        XCTAssertTrue(reasons.contains(.recommendation))
    }

    @MainActor
    func testDiagnosticIDsKeepWireFormatAndStaySeparateFromAuthorization() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = try XCTUnwrap(URL(string: "https://approval.example.test:8788"))
        let run = "00112233445566778899aabbccddeeff"
        let log = try XCTUnwrap(Diagnostics(run: run, source: "A", server: server, directory: directory))
        XCTAssertEqual(log.alias("ffeeddccbbaa99887766554433221100"), "3c0eac5435221c47278d1c3a")
        var first = URLRequest(url: server)
        first.setValue("Bearer test-only", forHTTPHeaderField: "Authorization")
        var second = URLRequest(url: server)
        var unrelated = URLRequest(url: server)
        let firstAlias = log.link(&first, server: server)
        let secondAlias = log.link(&second, server: server)
        _ = log.link(&unrelated, server: URL(string: "https://other.example.test:8788"))
        log.stop()
        await log.drain()

        XCTAssertFalse(log.failed)
        XCTAssertTrue(log.epoch.scHex())
        XCTAssertEqual(first.value(forHTTPHeaderField: "Authorization"), "Bearer test-only")
        XCTAssertNil(second.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(unrelated.value(forHTTPHeaderField: "X-SC-Observation"))
        var ids: Set<String> = [log.epoch]
        for (request, alias) in [(first, firstAlias), (second, secondAlias)] {
            let header = try XCTUnwrap(request.value(forHTTPHeaderField: "X-SC-Observation"))
            let id = String(header.suffix(32))
            XCTAssertTrue(id.scHex())
            XCTAssertEqual(header, "\(run).A.\(id)")
            XCTAssertEqual(alias, log.alias(id))
            XCTAssertTrue(ids.insert(id).inserted)
        }
    }

    @MainActor
    func testDiagnosticSimulatorLaunchAndOfflineStop() async throws {
        #if targetEnvironment(simulator)
        let run = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let registry = CaptureRegistry()
        let server = try XCTUnwrap(URL(string: "http://127.0.0.1:8787"))
        registry.prepareLaunch(server: server, args: ["app", "--sc-run", run, "A"])
        let log = try XCTUnwrap(registry.active)
        log.connection = "Offline · saving locally"
        var request = URLRequest(url: server)
        XCTAssertNotNil(log.link(&request, server: server))
        log.stop()
        log.stop(.remote)
        XCTAssertNil(log.automaticTransfer)
        XCTAssertNil(log.link(&request, server: server))
        await log.drain()
        XCTAssertFalse(log.failed)
        XCTAssertEqual(log.loggingDetail, "Saved on this phone")
        await log.deleteRun()
        XCTAssertTrue(log.deleted)
        #endif
    }

    @MainActor
    func testDiagnosticManagedTicketNeedsConsentAndMatchingServer() throws {
        #if targetEnvironment(simulator)
        let server = try XCTUnwrap(URL(string: "http://127.0.0.1:8787"))
        let id = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let until = Int(Date().timeIntervalSince1970 * 1000) + 60000
        let ticket = CollectionTicket(v: 1, run: id, source: "B", epoch: id, launch: id,
            token: id+id, pin: id+id, destination: URL(string: "https://127.0.0.1:18444")!,
            approval: server, until: until, expires: until+900000, probes: true, recovery: false, command: nil)
        let file = URL.temporaryDirectory.appending(path: "sc-\(id).json")
        try JSONEncoder().encode(ticket).write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        let registry = CaptureRegistry()
        registry.prepareLaunch(server: server, args: ["app", "--sc-managed", id], allowSimulatorAutomation: false)
        XCTAssertNil(registry.active)
        XCTAssertNil(Diagnostics.join(ticket, server: URL(string: "http://127.0.0.1:8788")!, attached: true))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        #endif
    }

    @MainActor
    func testDiagnosticLocalVetoDuringMacDrainAndAfterSend() async throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        for attempted in [false, true] {
            let log = try XCTUnwrap(Diagnostics(run: String(repeating: "d", count: 32), source: "B", directory: dir))
            log.stop(.remote)
            let permit = try XCTUnwrap(log.automaticTransfer)
            if attempted {
                await log.drain()
                try permit.authorizeFile()
            }
            XCTAssertTrue(log.canStop)
            log.stop()
            log.stop()
            XCTAssertThrowsError(try permit.authorizeFile())
            XCTAssertFalse(log.canStop)
            XCTAssertEqual(log.connection, attempted ? "Transfer cancelled" : "Kept locally")
            await log.drain()
            XCTAssertFalse(log.failed)
            let data = try Data(contentsOf: dir.appending(path: "B-\(log.epoch).ndjson"))
            let events = try data.split(separator: 10).map { try JSONDecoder().decode(RunEvent.self, from: Data($0)) }
            XCTAssertEqual(events.filter { $0.kind == .end }.count, 1)
            XCTAssertEqual(events.last?.kind, .end)
        }
        let complete = TransferConsent()
        complete.finish()
        complete.cancel()
        XCTAssertFalse(complete.cancelled)
        XCTAssertThrowsError(try complete.authorizeFile())
    }

    @MainActor
    func testCaptureRefusesBadRunAndSurfacesWriterFailure() async throws {
        XCTAssertNil(Diagnostics(run: "FAKE-SECRET", source: "A"))
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let log = try XCTUnwrap(Diagnostics(run: String(repeating: "a", count: 32), source: "B", directory: file))
        await log.drain()
        XCTAssertTrue(log.failed)
        var request = URLRequest(url: URL(string: "https://example.test")!)
        XCTAssertNil(log.link(&request))
    }
    #endif

    @MainActor
    func testGuidanceTracksWhoseApprovalIsNeededAndSuppressesStaleInstructions() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        let backend = fixture.backend
        backend.idle = true
        await model.refresh()
        XCTAssertEqual(model.callHeading, "No active call")
        XCTAssertEqual(model.audioStatus, "Microphone off")
        XCTAssertNil(model.approvalGuidance)
        backend.idle = false
        backend.localApproved = false
        backend.peerApproved = false
        await model.refresh()
        XCTAssertEqual(model.callHeading, "Approve your call with Mark")
        XCTAssertTrue(try XCTUnwrap(model.approvalGuidance).contains("one minute"))
        backend.initiator = "Mark"
        backend.peerApproved = true
        await model.refresh()
        XCTAssertEqual(model.callHeading, "Incoming call from Mark")
        XCTAssertTrue(try XCTUnwrap(model.approvalGuidance).contains("Mark’s approval"))
        backend.peerApproved = false
        backend.localApproved = true
        await model.refresh()
        XCTAssertEqual(model.callHeading, "Waiting for Mark to approve")
        XCTAssertEqual(model.audioStatus, "Microphone off")
        backend.offline = true
        await model.refresh()
        XCTAssertNil(model.approvalGuidance)
        XCTAssertEqual(model.callHeading, "Checking call status…")
        backend.offline = false
        backend.peerApproved = true
        await model.refresh()
        XCTAssertEqual(model.callHeading, "Join audio with Mark")
        XCTAssertNil(model.approvalGuidance)
        backend.ended = true
        await model.refresh()
        XCTAssertEqual(model.callHeading, "Call ended")
        XCTAssertEqual(model.audioStatus, "Ended")
    }

    @MainActor
    func testEligibilityRequiresEnclaveAndFaceIDAndDistinguishesTemporaryFailures() {
        XCTAssertNoThrow(try DeviceIdentity.requireFaceID(enclave: true, type: .faceID, available: true, error: nil))
        XCTAssertThrowsError(try DeviceIdentity.requireFaceID(enclave: false, type: .faceID, available: true, error: nil)) {
            XCTAssertEqual($0 as? IdentityError, .unsupportedDevice)
        }
        XCTAssertThrowsError(try DeviceIdentity.requireFaceID(enclave: true, type: .touchID, available: true, error: nil)) {
            XCTAssertEqual($0 as? IdentityError, .unsupportedDevice)
        }
        XCTAssertThrowsError(try DeviceIdentity.requireFaceID(enclave: true, type: .faceID, available: false,
                                                            error: .biometryLockout)) {
            XCTAssertEqual($0 as? IdentityError, .lockedOut)
        }
        XCTAssertThrowsError(try DeviceIdentity.requireFaceID(enclave: true, type: .none, available: false,
                                                            error: .biometryNotAvailable)) {
            XCTAssertEqual($0 as? IdentityError, .biometryUnavailable)
        }
    }

    @MainActor
    func testEligibilityRecheckedBeforeConsumingCodeAndDoesNotHideExistingEnrollment() async throws {
        let fixture = try CallFixture(enrolled: false)
        defer { fixture.clear() }
        fixture.identity.eligibilityError = .unsupportedDevice
        let model = CallModel(audio: fixture.audio, defaults: fixture.defaults, identity: fixture.identity,
                              requestData: fixture.backend.response)
        XCTAssertEqual(model.installationIssue, .unsupportedDevice)
        fixture.identity.eligibilityError = nil
        model.checkInstallation()
        model.code = "first"
        fixture.identity.eligibilityError = .lockedOut
        await model.register()
        XCTAssertEqual(model.installationIssue, .lockedOut)
        XCTAssertTrue(fixture.backend.registrations.isEmpty)
        XCTAssertEqual(fixture.identity.keyRequests, 0)
        fixture.identity.eligibilityError = nil
        model.checkInstallation()
        await model.register()
        XCTAssertEqual(fixture.backend.registrations.count, 1)
        fixture.identity.eligibilityError = .biometryUnavailable
        let restored = CallModel(audio: fixture.audio, defaults: fixture.defaults, identity: fixture.identity,
                                 requestData: fixture.backend.response)
        XCTAssertNotNil(restored.enrollment)
        XCTAssertNil(restored.installationIssue)
    }

    @MainActor
    func testLockedInstallationCannotRegisterAndRecoversOnUnlock() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        fixture.identity.readError = .storage
        let model = CallModel(audio: fixture.audio, defaults: fixture.defaults, identity: fixture.identity,
                              requestData: fixture.backend.response)
        XCTAssertEqual(model.installationIssue, .storage)
        XCTAssertNil(model.pollID)
        model.code = "unused"
        await model.register()
        XCTAssertTrue(fixture.backend.registrations.isEmpty)
        model.sceneChanged(.background)
        fixture.identity.readError = nil
        model.sceneChanged(.active)
        XCTAssertNil(model.installationIssue)
        XCTAssertEqual(model.enrollment?.person, .john)
        XCTAssertEqual(model.code, "")
        XCTAssertNotNil(model.pollID)
    }

    @MainActor
    func testPhoneDeploymentRequiresExactOrigins() throws {
        let approval = "https://calls.example.test:8788"
        let media = "wss://media.example.test"
        let policy = try XCTUnwrap(DeploymentPolicy(approval: approval, media: media))
        XCTAssertTrue(policy.matchesApproval(try XCTUnwrap(URL(string: approval))))
        XCTAssertTrue(policy.matchesMedia(media))
        XCTAssertFalse(policy.matchesApproval(try XCTUnwrap(URL(string: "https://calls.example.test:8789"))))
        XCTAssertFalse(policy.matchesMedia(media + ".other.test"))
        XCTAssertFalse(policy.matchesMedia(media + ":9443"))
        XCTAssertNil(DeploymentPolicy(approval: "https://calls.example.test", media: media))
        for suffix in ["/", "/path", "#", "?x", ":00443", "@other.test", "/..", "%2F"] {
            XCTAssertNil(DeploymentPolicy(approval: approval + suffix, media: media))
            XCTAssertNil(DeploymentPolicy(approval: approval, media: media + suffix))
        }
        XCTAssertNil(DeploymentPolicy(approval: "", media: media))
        XCTAssertNil(DeploymentPolicy(approval: approval, media: "ws://media.example.test"))
        XCTAssertNil(DeploymentPolicy(approval: "http://127.0.0.1:8787", media: media))
        XCTAssertTrue(DeploymentPolicy.allowsMedia("ws://127.0.0.1:17880"))
        XCTAssertFalse(DeploymentPolicy.allowsMedia("ws://localhost.example.test"))
        XCTAssertFalse(DeploymentPolicy.allowsMedia("ws://127.0.0.1@other.test"))
    }

    @MainActor
    func testChallengeContextAndExpiry() throws {
        let id = UUID().uuidString.lowercased()
        let call = UUID().uuidString.lowercased()
        let now = Date(timeIntervalSince1970: 100)
        let payload = "SecureCom approval v2\nML-DSA-65 required, P-256 ECDSA optional\n\(call)\nMark\n\(id)\n160000\n" + String(repeating: "_", count: 42) + "8"
        let good = Challenge(challengeID: id, payload: payload, expires: 160000)
        try good.validate(callID: call, person: .mark, now: now)
        XCTAssertThrowsError(try good.validate(callID: call, person: .john, now: now))
        XCTAssertThrowsError(try good.validate(callID: "other", person: .mark, now: now))
        XCTAssertThrowsError(try good.validate(callID: call, person: .mark, now: now.addingTimeInterval(60)))
        XCTAssertThrowsError(try good.validate(callID: call, person: .mark, now: now.addingTimeInterval(-10)))
        for bad in [payload + "\n", String(payload.dropLast()) + "9", payload.replacingOccurrences(of: id, with: call),
                    payload.replacingOccurrences(of: "160000", with: "159999"),
                    payload.replacingOccurrences(of: "required", with: "optional")] {
            XCTAssertThrowsError(try Challenge(challengeID: id, payload: bad, expires: 160000)
                .validate(callID: call, person: .mark, now: now))
        }
    }

    @MainActor
    func testWrongChallengeNeverPromptsAndWrongMediaNeverPublishes() async throws {
        let room = AudioRoomStub()
        let fixture = try CallFixture(client: CallAudio { room })
        defer { fixture.clear() }
        fixture.backend.localApproved = false
        fixture.backend.invalidChallenge = true
        fixture.identity.duringAuthentication = { XCTFail("Unexpected authentication") }
        let model = fixture.model
        await model.refresh()
        await model.approve()
        XCTAssertEqual(fixture.identity.signatures, 0)
        XCTAssertEqual(fixture.backend.approvalRequests, 0)
        fixture.backend.localApproved = true
        fixture.backend.mediaURL = "ws://localhost.invalid:7880"
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        await model.runAudio(attempt)
        XCTAssertEqual(model.audioAuthorizationIssue, .incompatible)
        XCTAssertEqual(room.publications, 0)
        XCTAssertFalse(model.callConnected)
    }

    @MainActor
    func testBoundRetryAfterRestartKeepsKeysAndRequiresOriginalSelection() async throws {
        let fixture = try CallFixture(enrolled: false)
        defer { fixture.clear() }
        let service = "SecureComTests.\(UUID().uuidString)"
        let query = [kSecClass as String: kSecClassGenericPassword as String, kSecAttrService as String: service]
        defer { SecItemDelete(query as CFDictionary) }
        func launch() -> CallModel {
            CallModel(audio: fixture.audio, defaults: fixture.defaults,
                      identity: DeviceIdentity(defaults: fixture.defaults, service: service),
                      requestData: fixture.backend.response)
        }
        let first = launch()
        first.person = .mark
        first.code = "first"
        fixture.backend.loseRegistrationResponse = true
        await first.register()
        XCTAssertNil(first.enrollment)
        let next = launch()
        next.person = .john
        next.code = "corrected"
        fixture.backend.loseRegistrationResponse = false
        await next.register()
        XCTAssertEqual(next.message, IdentityError.pendingMismatch.errorDescription)
        XCTAssertNil(next.installationIssue)
        next.person = .mark
        next.serverAddress = "http://localhost:18787"
        await next.register()
        XCTAssertEqual(fixture.backend.registrations.count, 1)
        next.serverAddress = first.serverAddress
        await next.register()
        let attempts = fixture.backend.registrations
        XCTAssertEqual(attempts.count, 2)
        for field in ["session","mlDsaPublicKey","ecdsaPublicKey"] {
            XCTAssertNotNil(attempts.first?[field])
            XCTAssertEqual(attempts.first?[field], attempts.last?[field])
        }
        XCTAssertEqual(attempts.last?["code"], "corrected")
        let restored = launch()
        XCTAssertEqual(restored.enrollment?.person, .mark)
        XCTAssertEqual(restored.enrollment?.session, attempts.first?["session"])
        XCTAssertEqual(restored.enrollment?.server.absoluteString, first.serverAddress)
    }

    @MainActor
    func testLegacyPendingRequiresRecoveryAndCompletedEnrollmentStillLoads() throws {
        let fixture = try CallFixture(enrolled: false)
        defer { fixture.clear() }
        let service = "SecureComTests.\(UUID().uuidString)"
        let query = [kSecClass as String: kSecClassGenericPassword as String, kSecAttrService as String: service]
        defer { SecItemDelete(query as CFDictionary) }
        let identity = DeviceIdentity(defaults: fixture.defaults, service: service)
        _ = try identity.mlDsaPublicKey()
        let id = try XCTUnwrap(fixture.defaults.string(forKey: "installation.id"))
        let session = String(repeating: "c", count: 64)
        let server = try XCTUnwrap(URL(string: "http://127.0.0.1:8787"))
        var item: [String: Any] = query
        item[kSecAttrAccount as String] = "\(id).approval-v2-registration"
        item[kSecValueData as String] = Data(session.utf8)
        XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
        XCTAssertThrowsError(try identity.enrollment()) { XCTAssertEqual($0 as? IdentityError, .legacyPending) }
        XCTAssertThrowsError(try identity.registrationSession(server: server, person: .john))
        item[kSecAttrAccount as String] = "\(id).approval-v2-session"
        item[kSecValueData as String] = try JSONEncoder().encode(Enrollment(person: .john, server: server, session: session, ecdsaEnrolled: false))
        XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
        XCTAssertEqual(try identity.enrollment()?.person, .john)
    }

    @MainActor
    func testKeychainPreservesPendingBindingAndRejectsOrphanedAndDamagedItems() throws {
        let fixture = try CallFixture(enrolled: false)
        defer { fixture.clear() }
        let service = "SecureComTests.\(UUID().uuidString)"
        let query = [kSecClass as String: kSecClassGenericPassword as String, kSecAttrService as String: service]
        defer { SecItemDelete(query as CFDictionary) }
        let identity = DeviceIdentity(defaults: fixture.defaults, service: service)
        XCTAssertNil(try identity.enrollment())
        let key = try identity.mlDsaPublicKey()
        let server = try XCTUnwrap(URL(string: "http://127.0.0.1:8787"))
        let session = try identity.registrationSession(server: server, person: .john)
        let retry = DeviceIdentity(defaults: fixture.defaults, service: service)
        XCTAssertNil(try retry.enrollment())
        XCTAssertEqual(try retry.mlDsaPublicKey(), key)
        XCTAssertEqual(try retry.registrationSession(server: server, person: .john), session)
        XCTAssertThrowsError(try retry.registrationSession(server: server, person: .mark)) {
            XCTAssertEqual($0 as? IdentityError, .pendingMismatch)
        }
        let other = try XCTUnwrap(URL(string: "http://localhost:18787"))
        XCTAssertThrowsError(try retry.registrationSession(server: other, person: .john)) {
            XCTAssertEqual($0 as? IdentityError, .pendingMismatch)
        }
        XCTAssertThrowsError(try retry.save(Enrollment(person: .mark, server: server, session: session, ecdsaEnrolled: false)))
        let id = try XCTUnwrap(fixture.defaults.string(forKey: "installation.id"))
        fixture.defaults.removeObject(forKey: "installation.id")
        XCTAssertThrowsError(try retry.enrollment()) { XCTAssertEqual($0 as? IdentityError, .invalidBinding) }
        XCTAssertNil(fixture.defaults.string(forKey: "installation.id"))
        fixture.defaults.set(id, forKey: "installation.id")
        var item: [String: Any] = query
        item[kSecAttrAccount as String] = "\(id).approval-v2-session"
        item[kSecValueData as String] = Data("invalid JSON".utf8)
        XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
        XCTAssertThrowsError(try retry.enrollment()) { XCTAssertEqual($0 as? IdentityError, .invalidBinding) }
        XCTAssertEqual(try retry.mlDsaPublicKey(), key)
        XCTAssertEqual(try retry.registrationSession(server: server, person: .john), session)
    }

    @MainActor
    func testMissingRequiredKeyBlocksSetupAndSigningFailureCannotSubmit() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let service = "SecureComTests.\(UUID().uuidString)"
        let query = [kSecClass as String: kSecClassGenericPassword as String, kSecAttrService as String: service]
        defer { SecItemDelete(query as CFDictionary) }
        let identity = DeviceIdentity(defaults: fixture.defaults, service: service)
        let server = try XCTUnwrap(fixture.identity.saved?.server)
        let session = try identity.registrationSession(server: server, person: .john)
        try identity.save(Enrollment(person: .john, server: server, session: session, ecdsaEnrolled: false))
        let blocked = CallModel(audio: fixture.audio, defaults: fixture.defaults, identity: identity,
                                requestData: fixture.backend.response)
        XCTAssertEqual(blocked.installationIssue, .keyUnavailable)
        await blocked.register()
        XCTAssertTrue(fixture.backend.registrations.isEmpty)
        XCTAssertEqual(SecItemDelete(query as CFDictionary), errSecSuccess)
        blocked.checkInstallation()
        XCTAssertEqual(blocked.installationIssue, .invalidBinding)
        fixture.backend.localApproved = false
        fixture.identity.signError = .keyUnavailable
        await fixture.model.refresh()
        await fixture.model.approve()
        XCTAssertEqual(fixture.backend.approvalRequests, 0)
        XCTAssertEqual(fixture.model.message, IdentityError.keyUnavailable.errorDescription)
        XCTAssertNotNil(fixture.model.enrollment)
    }

    @MainActor
    func testFaceIDFailuresGiveDistinctRecoveryInstructions() {
        XCTAssertEqual(IdentityError.authentication(.biometryLockout), .lockedOut)
        XCTAssertEqual(IdentityError.authentication(.biometryNotEnrolled), .faceIDRequired)
        XCTAssertEqual(IdentityError.authentication(.biometryNotAvailable), .biometryUnavailable)
        XCTAssertEqual(IdentityError.authentication(.passcodeNotSet), .passcodeRequired)
        XCTAssertEqual(IdentityError.authentication(.userFallback), .canceled)
    }

    @MainActor
    func testBackgroundDuringConnectionRequiresJoinAndRejectsLatePublication() async throws {
        let room = AudioRoomStub()
        room.pauseAt = .connect
        let audio = CallAudio { room }
        let fixture = try CallFixture(client: audio)
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        let join = Task { await model.runAudio(attempt) }
        try await waitUntil { room.paused }
        model.sceneChanged(.background)
        room.resume()
        await join.value
        try await waitUntil { audio.stopState == nil }
        model.sceneChanged(.active)
        model.joinAudio()
        XCTAssertNil(model.audioAttempt)
        await model.refresh()
        XCTAssertTrue(model.needsAudioJoin)
        XCTAssertNil(model.audioAttempt)
        XCTAssertEqual(room.publications, 0)
        XCTAssertEqual(fixture.backend.tokenRequests, 1)
    }

    @MainActor
    func testDelayedEndAndAudioTraceCannotReplaceNextCall() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        let backend = fixture.backend
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        await model.runAudio(attempt)
        backend.confirmHangUp = true
        backend.beforeHangUpResponse = {
            backend.callID = "next"
            backend.localApproved = false
            model.sceneChanged(.inactive)
            model.sceneChanged(.active)
            await model.refresh()
        }
        await model.endCall()
        XCTAssertTrue(model.active)
        XCTAssertEqual(model.state.callID, "next")
        XCTAssertNil(model.message)
        #if DEBUG || SC_DEVELOPER_UI
        let count = model.trace.entries.count
        fixture.audio.trace?(attempt, "Audio disconnected", .incomingAudio)
        XCTAssertEqual(model.trace.entries.count, count)
        #endif
    }

    @MainActor
    func testInactiveAuthenticationWaitsForFreshStateAndIgnoresSecondTap() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        fixture.backend.localApproved = false
        await model.refresh()
        fixture.identity.duringAuthentication = {
            await model.approve()
            model.sceneChanged(.inactive)
        }
        let approval = Task { await model.approve() }
        try await waitUntil { model.pollID == nil }
        XCTAssertEqual(fixture.identity.signatures, 0)
        model.sceneChanged(.active)
        XCTAssertFalse(model.hasCurrentState)
        let id = try XCTUnwrap(model.pollID)
        let poll = Task { await model.poll(id) }
        defer { poll.cancel() }
        try await waitUntil { !model.busy }
        await approval.value
        XCTAssertEqual(fixture.backend.challengeRequests, 1)
        XCTAssertEqual(fixture.identity.signatures, 1)
        XCTAssertEqual(fixture.backend.approvalRequests, 1)
        XCTAssertNotNil(model.audioAttempt)
    }

    @MainActor
    func testEndOrBackgroundDuringAuthenticationPreventsSigning() async throws {
        for background in [false, true] {
            let fixture = try CallFixture()
            defer { fixture.clear() }
            let model = fixture.model
            let backend = fixture.backend
            backend.localApproved = false
            await model.refresh()
            fixture.identity.duringAuthentication = {
                if background {
                    model.sceneChanged(.background)
                    model.sceneChanged(.active)
                    await model.refresh()
                } else {
                    backend.ended = true
                }
            }
            await model.approve()
            XCTAssertEqual(fixture.identity.signatures, 0)
            XCTAssertEqual(backend.approvalRequests, 0)
            XCTAssertNil(model.audioAttempt)
            XCTAssertNil(model.message)
            XCTAssertEqual(model.state.ended, !background)
        }
    }

    @MainActor
    func testLateApprovalFailureCannotReplaceNewCallOrTrace() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        let backend = fixture.backend
        backend.localApproved = false
        backend.rejectApproval = true
        await model.refresh()
        #if DEBUG || SC_DEVELOPER_UI
        var traceCount = 0
        #endif
        backend.beforeApprovalResponse = {
            backend.callID = "replacement"
            model.sceneChanged(.inactive)
            model.sceneChanged(.active)
            await model.refresh()
            #if DEBUG || SC_DEVELOPER_UI
            traceCount = model.trace.entries.count
            #endif
        }
        await model.approve()
        XCTAssertEqual(backend.approvalRequests, 1)
        XCTAssertEqual(model.state.callID, "replacement")
        XCTAssertNil(model.message)
        XCTAssertNil(model.audioAttempt)
        #if DEBUG || SC_DEVELOPER_UI
        XCTAssertEqual(model.trace.entries.count, traceCount)
        #endif
    }

    @MainActor
    func testRepeatedActivationPreservesLiveOwnerUntilRemoteEnd() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        await model.runAudio(attempt)
        let old = try XCTUnwrap(model.pollID)
        model.sceneChanged(.inactive)
        model.sceneChanged(.background)
        XCTAssertNil(model.pollID)
        model.sceneChanged(.active)
        let current = try XCTUnwrap(model.pollID)
        model.sceneChanged(.active)
        XCTAssertEqual(model.pollID, current)
        XCTAssertNotEqual(current, old)
        await model.poll(old)
        XCTAssertEqual(fixture.backend.stateRequests, 1)
        await model.refresh()
        XCTAssertEqual(model.audioAttempt, attempt)
        XCTAssertTrue(model.callConnected)
        XCTAssertEqual(fixture.backend.tokenRequests, 1)
        model.sceneChanged(.inactive)
        fixture.backend.ended = true
        model.sceneChanged(.active)
        let id = try XCTUnwrap(model.pollID)
        let poll = Task { await model.poll(id) }
        defer { poll.cancel() }
        try await waitUntil { model.state.ended }
        XCTAssertNil(model.audioAttempt)
        XCTAssertNil(fixture.audio.activity)
        XCTAssertEqual(fixture.audio.joinedCalls, [attempt.callID])
    }

    @MainActor
    func testMicrophonePermissionWaitsForActiveSceneAndRemoteEndWins() async throws {
        for ended in [false, true] {
            let room = AudioRoomStub()
            room.pauseAt = .permission
            let audio = CallAudio { room }
            let fixture = try CallFixture(client: audio)
            defer { fixture.clear() }
            let model = fixture.model
            await model.refresh()
            model.joinAudio()
            let attempt = try XCTUnwrap(model.audioAttempt)
            let join = Task { await model.runAudio(attempt) }
            try await waitUntil { room.paused }
            model.sceneChanged(.inactive)
            room.resume()
            await Task.yield()
            XCTAssertEqual(fixture.backend.tokenRequests, 0)
            fixture.backend.ended = ended
            model.sceneChanged(.active)
            await model.refresh()
            if !ended {
                try await waitUntil { room.capturing }
                await model.endCall()
            }
            await join.value
            try await waitUntil { audio.stopState == nil }
            XCTAssertEqual(fixture.backend.tokenRequests, ended ? 0 : 1)
            XCTAssertEqual(room.publications, ended ? 0 : 1)
            XCTAssertFalse(room.capturing)
        }
    }

    @MainActor
    func testRelaunchKeepsApprovalButRequiresDeliberateAudioReturn() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        let old = try XCTUnwrap(model.audioAttempt)
        await model.runAudio(old)
        XCTAssertEqual(fixture.backend.tokenRequests, 1)

        let audio = AudioClientSpy()
        let restored = CallModel(audio: audio, defaults: fixture.defaults, identity: fixture.identity,
                                 requestData: fixture.backend.response)
        await restored.refresh()
        await restored.refresh()
        XCTAssertTrue(restored.needsAudioJoin)
        XCTAssertEqual(restored.roomAccessStatus, "Granted")
        XCTAssertNil(restored.audioAttempt)
        restored.retryAudio()
        await restored.runAudio(old)
        XCTAssertTrue(audio.joinedCalls.isEmpty)
        XCTAssertEqual(fixture.backend.tokenRequests, 1)
        fixture.backend.offline = true
        await restored.refresh()
        restored.joinAudio()
        XCTAssertNil(restored.audioAttempt)
        fixture.backend.offline = false
        await restored.refresh()
        restored.joinAudio()
        let joined = try XCTUnwrap(restored.audioAttempt)
        await restored.runAudio(joined)
        await restored.refresh()
        XCTAssertEqual(restored.audioAttempt, joined)
        XCTAssertEqual(fixture.backend.tokenRequests, 2)
        await restored.endCall()
        restored.joinAudio()
        XCTAssertNil(restored.audioAttempt)
    }

    @MainActor
    func testDelayedPeerApprovalHonorsOnlyThisSessionsApproval() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let backend = fixture.backend
        backend.localApproved = false
        backend.peerApproved = false
        await fixture.model.refresh()
        await fixture.model.approve()
        XCTAssertTrue(fixture.model.localApprovalVerified)
        XCTAssertNil(fixture.model.audioAttempt)
        let restored = CallModel(audio: AudioClientSpy(), defaults: fixture.defaults,
                                 identity: fixture.identity, requestData: backend.response)
        await restored.refresh()
        restored.joinAudio()
        backend.peerApproved = true
        await restored.refresh()
        await fixture.model.refresh()
        XCTAssertNil(restored.audioAttempt)
        XCTAssertTrue(restored.needsAudioJoin)
        XCTAssertNotNil(fixture.model.audioAttempt)
        backend.ended = true
        await restored.refresh()
        restored.joinAudio()
        XCTAssertFalse(restored.needsAudioJoin)
        XCTAssertNil(restored.audioAttempt)
        XCTAssertEqual(backend.tokenRequests, 0)
    }

    @MainActor
    func testMissingOrRepeatedSDKSampleCannotEstablishLive() {
        var activity = AudioActivity(attempt: AudioAttempt(callID: "one", retry: 0))
        let track = ObjectIdentifier(self)
        activity.sample(microphone: true, track: track, packets: nil)
        activity.sample(microphone: true, track: track, packets: 21, stamp: 100)
        XCTAssertFalse(activity.isLive)
        activity.sample(microphone: true, track: track, packets: 22, stamp: 100)
        XCTAssertFalse(activity.isLive)
        activity.sample(microphone: true, track: track, packets: 25, stamp: 101)
        XCTAssertTrue(activity.isLive)
        activity.sample(microphone: true, track: track, packets: nil)
        XCTAssertFalse(activity.isLive)
    }

    @MainActor
    func testLiveRequiresRecentProgressOnTheSameTrackAndLocalPublication() {
        let track = ObjectIdentifier(self)
        let replacement = ObjectIdentifier(AudioClientSpy.self)
        let now = ContinuousClock.now
        var activity = AudioActivity(attempt: AudioAttempt(callID: "one", retry: 0))
        activity.sample(microphone: true, track: track, packets: 30, now: now)
        XCTAssertFalse(activity.isLive)
        activity.sample(microphone: true, track: track, packets: 31, now: now)
        XCTAssertTrue(activity.isLive)
        activity.sample(microphone: true, track: track, packets: 31, now: now + .milliseconds(1900))
        XCTAssertTrue(activity.isLive)
        activity.sample(microphone: true, track: track, packets: 31, now: now + .seconds(2))
        XCTAssertFalse(activity.isLive)
        XCTAssertTrue(activity.microphonePublished)
        XCTAssertFalse(activity.canRetry)
        activity.sample(microphone: true, track: track, packets: 32, now: now + .seconds(5))
        XCTAssertTrue(activity.isLive)
        activity.sample(microphone: true, track: replacement, packets: 120)
        XCTAssertFalse(activity.isLive)
        activity.sample(microphone: true, track: replacement, packets: 121)
        XCTAssertTrue(activity.isLive)
        activity.reconnect()
        XCTAssertFalse(activity.isLive)
        XCTAssertEqual(activity.receivedPackets, 0)
        XCTAssertFalse(activity.microphonePublished)
        activity.sample(microphone: true, track: replacement, packets: 121)
        XCTAssertFalse(activity.isLive)
        activity.sample(microphone: true, track: replacement, packets: 122)
        XCTAssertTrue(activity.isLive)
        activity.sample(microphone: false, track: replacement, packets: 123)
        XCTAssertFalse(activity.isLive)
        XCTAssertFalse(activity.microphonePublished)
        activity.sample(microphone: true, track: replacement, packets: 1)
        XCTAssertFalse(activity.isLive)
    }

    @MainActor
    func testPeerDepartureAndRetryClearCurrentEvidenceButPreserveHangUp() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        let first = try XCTUnwrap(model.audioAttempt)
        await model.runAudio(first)
        XCTAssertEqual(model.audioActionStatus, "Connected")
        fixture.audio.activity?.sample(microphone: true, track: nil, packets: 0)
        XCTAssertFalse(model.callConnected)
        XCTAssertEqual(model.audioActionStatus, "Mic on")
        XCTAssertEqual(model.audioStatus, "Mic on · waiting for peer audio")
        XCTAssertEqual(model.currentAudio?.receivedPackets, 0)
        XCTAssertEqual(model.endAction, .hungUp)
        model.retryAudio()
        XCTAssertNil(model.currentAudio)
        XCTAssertFalse(model.callConnected)
        XCTAssertEqual(model.endAction, .hungUp)
        await model.runAudio(try XCTUnwrap(model.audioAttempt))
        XCTAssertTrue(model.callConnected)
        fixture.backend.callID = "second"
        await model.refresh()
        XCTAssertNil(model.currentAudio)
        XCTAssertEqual(model.endAction, .canceled)
    }

    @MainActor
    func testRegistrationKeepsSubmittedIdentityAfterEditsAndRelaunch() async throws {
        let fixture = try CallFixture(enrolled: false)
        defer { fixture.clear() }
        let model = fixture.model
        let backend = fixture.backend
        model.person = .john
        model.serverAddress = "http://127.0.0.1:8787"
        model.code = " first "
        backend.beforeRegistrationResponse = {
            XCTAssertTrue(model.busy)
            model.person = .mark
            model.serverAddress = "https://other.test"
            model.code = "second"
            await model.register()
        }
        await model.register()
        await model.register() // A queued tap may run just after the first request succeeds.
        XCTAssertEqual(backend.registrations.count, 1)
        XCTAssertEqual(backend.registrations.first?["user"], "John")
        XCTAssertEqual(backend.registrations.first?["code"], "first")
        XCTAssertEqual(model.enrollment?.person, .john)
        XCTAssertEqual(model.code, "")
        let restored = CallModel(defaults: fixture.defaults, identity: fixture.identity,
                                 requestData: backend.response)
        XCTAssertEqual(restored.enrollment?.server.absoluteString, "http://127.0.0.1:8787")
        XCTAssertEqual(restored.enrollment?.person, .john)
        XCTAssertEqual(restored.enrollment?.person.peer, .mark)
        XCTAssertEqual(restored.enrollment?.session, backend.registrations.first?["session"])
    }

    @MainActor
    func testFailedSetupCanBeCorrectedBeforeRegistration() async throws {
        let fixture = try CallFixture(enrolled: false)
        defer { fixture.clear() }
        let model = fixture.model
        model.serverAddress = "bad address"
        model.code = "first"
        await model.register()
        XCTAssertNotNil(model.message)
        XCTAssertTrue(fixture.backend.registrations.isEmpty)
        XCTAssertFalse(model.busy)
        model.person = .mark
        model.serverAddress = "http://127.0.0.1:8787"
        model.code = "corrected"
        await model.register()
        XCTAssertEqual(fixture.backend.registrations.first?["code"], "corrected")
        XCTAssertEqual(model.enrollment?.person, .mark)
        XCTAssertNil(model.message)
    }

    @MainActor
    func testRegistrationCanRetryLostResponseWithSameBinding() async throws {
        let fixture = try CallFixture(enrolled: false)
        defer { fixture.clear() }
        let model = fixture.model
        model.serverAddress = "http://127.0.0.1:8787"
        model.code = "first"
        fixture.backend.loseRegistrationResponse = true
        await model.register()
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.enrollment)
        XCTAssertNil(fixture.identity.saved)
        XCTAssertNotNil(model.message)
        fixture.backend.loseRegistrationResponse = false
        await model.register()
        let requests = fixture.backend.registrations
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first, requests.last)
        XCTAssertEqual(model.enrollment?.person, .john)
        XCTAssertNil(model.message)
    }

    @MainActor
    func testLegacyServerAndFailedWaitBothFallBackToStateReads() async throws {
        for legacy in [true, false] {
            let fixture = try CallFixture()
            defer { fixture.clear() }
            let backend = fixture.backend
            backend.version = legacy ? nil : UUID().uuidString
            backend.failWatch = true
            backend.beforeStateResponse = { backend.ended = true }
            let model = fixture.model
            model.sceneChanged(.active)
            let id = try XCTUnwrap(model.pollID)
            let task = Task { await model.poll(id) }
            defer { task.cancel() }
            try await waitUntil { model.state.ended }
            task.cancel()
            await task.value
            XCTAssertEqual(backend.stateRequests, 2)
            XCTAssertEqual(backend.watches > 0, !legacy)
        }
    }

    @MainActor
    func testChangeNotificationReconcilesAndCancellationStopsWatching() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        fixture.backend.version = UUID().uuidString
        let model = fixture.model
        model.sceneChanged(.active)
        let id = try XCTUnwrap(model.pollID)
        let task = Task { await model.poll(id) }
        defer { task.cancel() }
        try await waitUntil { fixture.backend.watches == 2 }
        XCTAssertEqual(fixture.backend.stateRequests, 2)
        XCTAssertTrue(model.state.ended)
        task.cancel()
        await task.value
        XCTAssertEqual(fixture.backend.watches, 2)
    }

    @MainActor
    func testOlderPollCannotReopenEndedCall() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        fixture.backend.confirmHangUp = true
        fixture.backend.beforeStateResponse = {
            await model.endCall()
            XCTAssertTrue(model.state.ended)
        }
        await model.refresh()
        XCTAssertTrue(model.state.ended)
        XCTAssertNil(model.audioAttempt)
    }

    @MainActor
    func testPendingStopSuppressesDuplicateSubmitAndAudioRetry() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        let original = try XCTUnwrap(model.audioAttempt)
        fixture.backend.beforeHangUpResponse = {
            XCTAssertTrue(model.busy)
            XCTAssertTrue(model.awaitingEndConfirmation)
            await model.endCall()
            model.retryAudio()
            await model.runAudio(original)
            XCTAssertNil(model.audioAttempt)
        }
        await model.endCall()
        XCTAssertEqual(fixture.backend.endRequests, 1)
        XCTAssertEqual(fixture.backend.tokenRequests, 0)
        XCTAssertFalse(model.busy)
        XCTAssertTrue(model.awaitingEndConfirmation)
    }

    @MainActor
    func testDeniedAudioCanRetryOnceWithoutReusingAnOldAttempt() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        let denied = try XCTUnwrap(model.audioAttempt)
        fixture.audio.denyPermission = true
        await model.runAudio(denied)
        XCTAssertTrue(model.currentAudio?.canRetry == true)
        let call = CallPresentation(model: model, person: .john)
        let blocked = CallPresentation(model: model, person: .john, microphoneDenied: true)
        XCTAssertEqual(blocked.primary, .settings)
        XCTAssertEqual(blocked.audioDescription, "Microphone access is off.")
        XCTAssertTrue(blocked.notices.contains(CallPresentation.settingsHelp))
        XCTAssertEqual(blocked.endTitle, "End Call")
        XCTAssertEqual(call.primary, .retry)
        XCTAssertNil(call.liveAttempt)
        XCTAssertEqual(fixture.backend.tokenRequests, 0)

        fixture.audio.denyPermission = false
        model.retryAudio()
        let retry = try XCTUnwrap(model.audioAttempt)
        XCTAssertNotEqual(retry, denied)
        XCTAssertNil(call.primary)
        XCTAssertEqual(call.microphone, .pending("Starting audio…"))
        await model.runAudio(denied)
        await model.runAudio(retry)
        XCTAssertEqual(fixture.backend.tokenRequests, 1)
        XCTAssertTrue(model.callConnected)

        fixture.backend.callID = "next-call"
        await model.refresh()
        await model.runAudio(retry)
        XCTAssertFalse(model.callConnected)
        XCTAssertEqual(fixture.backend.tokenRequests, 1)
        XCTAssertNil(model.audioAttempt)
        model.joinAudio()
        XCTAssertEqual(model.audioAttempt?.callID, "next-call")
    }

    @MainActor
    func testLostHangUpResponseWithLaterServerConfirmation() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        await model.endCall()
        XCTAssertNotNil(model.message)
        fixture.backend.ended = true
        await model.refresh()
        XCTAssertTrue(model.state.ended)
        XCTAssertFalse(model.awaitingEndConfirmation)
        XCTAssertNil(model.message)
    }

    @MainActor
    func testOfflineLaunchHasNoInventedCallOrRoomState() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        XCTAssertFalse(model.hasReceivedState)
        XCTAssertNil(model.connectionIssue)
        fixture.backend.offline = true
        await model.refresh()
        XCTAssertFalse(model.hasReceivedState)
        XCTAssertNotNil(model.connectionIssue)
        XCTAssertEqual(model.roomAccessStatus, "Unknown")
        let call = CallPresentation(model: model, person: .john)
        XCTAssertNil(call.primary)
        XCTAssertNil(call.revocation)
        XCTAssertEqual(call.warnings.map(\.id), ["connection-issue"])
        XCTAssertFalse(call.warnings[0].text.contains("address"))
        await model.start()
        XCTAssertEqual(fixture.backend.startRequests, 0)
        fixture.backend.offline = false
        await model.refresh()
        XCTAssertTrue(model.hasCurrentState)
        XCTAssertEqual(model.roomAccessStatus, "Granted")
    }

    @MainActor
    func testLeaseApprovalStartsAudioWithoutAnAdditionalLookup() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        fixture.backend.localApproved = false
        fixture.backend.returnApproval = true
        let model = fixture.model
        await model.refresh()
        await model.approve()
        let attempt = try XCTUnwrap(model.audioAttempt)
        await model.runAudio(attempt)
        XCTAssertTrue(model.callConnected)
        XCTAssertEqual(fixture.backend.stateRequests, 2) // Initial and pre-signature.
        XCTAssertEqual(fixture.backend.approvalRequests, 1)
        XCTAssertEqual(fixture.backend.tokenRequests, 1)
    }

    @MainActor
    func testLeaseExpiryDuringRestorationPreservesUnconfirmedStop() async throws {
        let room = AudioRoomStub()
        let time = ManualLeaseClock()
        let fixture = try CallFixture(client: CallAudio { room }, leaseClock: time.clock)
        defer { fixture.clear() }
        let model = fixture.model
        let call = CallPresentation(model: model, person: .john)
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        let work = Task { await model.runAudio(attempt) }
        defer { work.cancel(); room.resume() }
        try await waitUntil { model.currentAudio?.receivedPackets == 10 }
        room.peerPresent = false
        room.signals.wake()
        try await waitUntil { model.currentAudio?.paused == true }
        room.pauseAt = .publish
        room.peerPresent = true
        room.signals.wake()
        try await waitUntil { model.currentAudio?.receivedPackets == 10 }
        for count in 11...12 {
            room.packets += 1
            room.signals.wake()
            try await waitUntil { model.currentAudio?.receivedPackets == UInt64(count) }
        }
        try await waitUntil { room.paused }
        XCTAssertEqual(call.microphone, .pending("Restoring microphone…"))
        XCTAssertNil(fixture.backend.lastStateAudioCall)
        room.confirmStop = false
        time.advance(35_000)
        try await waitUntil { room.inputBlocked }
        XCTAssertFalse(room.capturing)
        XCTAssertEqual(call.microphone, .stopping(.stopping))
        room.resume()
        await work.value
        try await waitUntil { model.audio.stopState == .unconfirmed }
        XCTAssertEqual(call.microphoneAnnouncement, "Microphone stop unconfirmed")
        XCTAssertEqual(model.audioStatus, "Microphone stop unconfirmed")
        XCTAssertNil(call.liveAttempt)
        room.confirmStop = true
        model.retryMicrophoneStop()
        try await waitUntil { model.audio.stopState == nil }
        XCTAssertEqual(model.audioAuthorizationIssue, .expired)
        XCTAssertEqual(room.publications, 2)
        XCTAssertEqual(fixture.backend.tokenRequests, 1)
    }

    @MainActor
    func testLeaseRealClockStopsInputWithoutPolling() async throws {
        let room = AudioRoomStub()
        let fixture = try CallFixture(client: CallAudio { room })
        defer { fixture.clear() }
        let model = fixture.model
        fixture.backend.leaseRemaining = 500
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        let work = Task { await model.runAudio(attempt) }
        defer { work.cancel() }
        try await waitUntil { model.currentAudio?.microphonePublished == true }
        fixture.backend.offline = true
        await model.refresh()
        XCTAssertTrue(room.capturing)
        try await waitUntil { room.inputBlocked && model.audio.stopState == nil }
        XCTAssertFalse(room.capturing)
        XCTAssertEqual(model.audioAuthorizationIssue, .expired)
        XCTAssertEqual(model.roomAccessStatus, "Unconfirmed")
        XCTAssertEqual(fixture.backend.stateRequests, 2)
        XCTAssertEqual(fixture.backend.tokenRequests, 1)
    }

    @MainActor
    func testLeaseStopsLiveAudioOfflineAndRequiresDeliberateRejoin() async throws {
        let time = ManualLeaseClock()
        let room = AudioRoomStub()
        let fixture = try CallFixture(client: CallAudio { room }, leaseClock: time.clock)
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        let work = Task { await model.runAudio(attempt) }
        defer { work.cancel() }
        try await waitUntil { model.currentAudio?.microphonePublished == true }
        fixture.backend.offline = true
        await model.refresh()
        time.advance(34_999)
        room.packets += 1
        room.signals.wake()
        try await waitUntil { model.callConnected }
        XCTAssertTrue(room.capturing)
        time.advance(1)
        try await waitUntil { room.inputBlocked && model.audio.stopState == nil }
        XCTAssertFalse(room.capturing)
        XCTAssertNil(model.audioAttempt)
        XCTAssertEqual(model.audioAuthorizationIssue, .expired)
        XCTAssertTrue(CallPresentation(model: model, person: .john).warnings.contains { $0.id == "audio-authorization" })
        XCTAssertEqual(fixture.backend.stateRequests, 2)
        XCTAssertEqual(fixture.backend.endRequests, 0)
        fixture.backend.offline = false
        await model.refresh()
        XCTAssertTrue(model.needsAudioJoin)
        XCTAssertNil(model.audioAttempt)
        model.joinAudio()
        XCTAssertNotNil(model.audioAttempt)
        XCTAssertNotEqual(model.audioAttempt, attempt)
        XCTAssertEqual(fixture.backend.tokenRequests, 1)
    }

    @MainActor
    func testLeaseOnlyConfirmedRenewalExtendsAndCountsResponseTime() async throws {
        let time = ManualLeaseClock()
        let room = AudioRoomStub()
        let fixture = try CallFixture(client: CallAudio { room }, leaseClock: time.clock)
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        let work = Task { await model.runAudio(attempt) }
        defer { work.cancel() }
        try await waitUntil { model.currentAudio?.microphonePublished == true }
        time.advance(30_000)
        fixture.backend.leaseRemaining = 8_000
        fixture.backend.beforeStateResponse = { time.advance(2_000) }
        await model.refresh()
        XCTAssertEqual(fixture.backend.lastStateAudioCall, attempt.callID)
        time.advance(3_000)
        fixture.backend.renew = false
        fixture.backend.leaseRemaining = 35_000
        await model.refresh()
        time.advance(2_999)
        XCTAssertEqual(model.audioAttempt, attempt)
        XCTAssertTrue(room.capturing)
        time.advance(1)
        try await waitUntil { room.inputBlocked }
        XCTAssertNil(model.audioAttempt)
        XCTAssertEqual(model.audioAuthorizationIssue, .expired)
        XCTAssertEqual(room.publications, 1)
    }

    @MainActor
    func testLeaseLateReplyAndSuspendedForegroundCannotRestoreIntent() async throws {
        let time = ManualLeaseClock()
        let fixture = try CallFixture(leaseClock: time.clock)
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        fixture.backend.beforeStateResponse = { time.advance(35_000, wake: false) }
        await model.refresh()
        XCTAssertEqual(model.audioAuthorizationIssue, .expired)
        XCTAssertFalse(model.needsAudioJoin)
        await model.refresh()
        XCTAssertTrue(model.needsAudioJoin)
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        await model.runAudio(attempt)
        model.sceneChanged(.background)
        time.advance(35_000, wake: false)
        model.sceneChanged(.active)
        XCTAssertNil(model.audioAttempt)
        XCTAssertEqual(model.audioAuthorizationIssue, .expired)
        fixture.backend.ended = true
        fixture.backend.termination = ["reason": "reconnectExpired"]
        await model.refresh()
        XCTAssertNil(model.audioAuthorizationIssue)
        XCTAssertFalse(model.needsAudioJoin)
        XCTAssertEqual(model.callHeading, "Call timed out")
    }

    @MainActor
    func testLeaseRejectsMissingEvidenceInvalidBoundsAndDenial() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        for remaining in [nil, -1, 35_001, 0] as [Int?] {
            fixture.backend.leaseRemaining = remaining
            await model.refresh()
            XCTAssertEqual(model.audioAuthorizationIssue, remaining == 0 ? .expired : .incompatible)
            model.joinAudio()
            XCTAssertNil(model.audioAttempt)
        }
        fixture.backend.leaseRemaining = 35_000
        await model.refresh()
        model.joinAudio()
        XCTAssertNotNil(model.audioAttempt)
        fixture.backend.forceGrant = true
        fixture.backend.peerApproved = false
        await model.refresh()
        XCTAssertNil(model.audioAttempt)
        XCTAssertFalse(model.needsAudioJoin)
        XCTAssertTrue(CallPresentation(model: model, person: .john).inconsistentGrant)
        fixture.backend.peerApproved = true
        await model.refresh()
        XCTAssertTrue(model.needsAudioJoin)
        model.joinAudio()
        fixture.backend.denyState = true
        await model.refresh()
        XCTAssertNil(model.audioAttempt)
        XCTAssertEqual(model.audioAuthorizationIssue, .denied)
        XCTAssertEqual(fixture.backend.tokenRequests, 0)
    }

    @MainActor
    func testLeaseExpiryDuringTokenAndPublishUsesExistingStop() async throws {
        for stage in [AudioRoomStub.Stage.token, .publish] {
            let time = ManualLeaseClock()
            let room = AudioRoomStub()
            room.pauseAt = stage
            let fixture = try CallFixture(client: CallAudio { room }, leaseClock: time.clock)
            defer { fixture.clear() }
            let model = fixture.model
            fixture.backend.beforeTokenResponse = { await room.reach(.token) }
            await model.refresh()
            model.joinAudio()
            let attempt = try XCTUnwrap(model.audioAttempt)
            let work = Task { await model.runAudio(attempt) }
            try await waitUntil { room.paused }
            time.advance(35_000)
            try await waitUntil { room.inputBlocked }
            XCTAssertFalse(room.capturing)
            XCTAssertEqual(model.audio.stopState, .stopping)
            XCTAssertEqual(model.audioStatus, "Stopping microphone…")
            XCTAssertNil(model.audioAttempt)
            room.resume()
            await work.value
            try await waitUntil { model.audio.stopState == nil }
            XCTAssertEqual(room.publications, stage == .publish ? 1 : 0)
            XCTAssertEqual(room.disconnects, 1)
            XCTAssertEqual(model.audioAuthorizationIssue, .expired)
        }
    }

    @MainActor
    func testLeaseSessionReplacementAndOldTimerCannotStopNewCall() async throws {
        let time = ManualLeaseClock()
        let room = AudioRoomStub()
        let fixture = try CallFixture(client: CallAudio { room }, leaseClock: time.clock)
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        let work = Task { await model.runAudio(attempt) }
        defer { work.cancel() }
        try await waitUntil { model.currentAudio?.microphonePublished == true }
        fixture.backend.sessionCurrent = false
        await model.refresh()
        try await waitUntil { room.inputBlocked && model.audio.stopState == nil }
        XCTAssertEqual(model.audioAuthorizationIssue, .replaced)
        time.advance(10_000)
        fixture.backend.callID = "new-call"
        await model.refresh()
        model.joinAudio()
        let next = try XCTUnwrap(model.audioAttempt)
        time.advance(25_000)
        await Task.yield()
        XCTAssertEqual(model.audioAttempt, next)
        fixture.backend.confirmHangUp = true
        await model.endCall()
        time.advance(35_000)
        await Task.yield()
        XCTAssertNil(model.audioAuthorizationIssue)
        XCTAssertEqual(model.audioStatus, "Ended")
    }

    @MainActor
    func testOfflineCallRetainsAudioAndCanStillEndLocally() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        await model.runAudio(attempt)
        fixture.backend.offline = true
        await model.refresh()
        XCTAssertFalse(model.hasCurrentState)
        XCTAssertEqual(model.roomAccessStatus, "Granted (last known)")
        XCTAssertEqual(model.audioAttempt, attempt)
        XCTAssertTrue(model.callConnected)
        await model.endCall()
        XCTAssertEqual(fixture.backend.endActions, ["hangup"])
        XCTAssertTrue(model.awaitingEndConfirmation)
        XCTAssertNil(model.audioAttempt)
        XCTAssertNotNil(model.connectionIssue)
        XCTAssertNotNil(model.message)
        fixture.backend.ended = true
        fixture.backend.offline = false
        await model.refresh()
        XCTAssertTrue(model.hasCurrentState)
        XCTAssertEqual(model.roomAccessStatus, "Locked")
        XCTAssertNil(model.message)
        XCTAssertNil(model.audioAttempt)
    }

    @MainActor
    func testPeerEndsDuringOutageAndNextCallStartsWithFreshState() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        let backend = fixture.backend
        await model.refresh()
        model.joinAudio()
        let first = try XCTUnwrap(model.audioAttempt)
        await model.runAudio(first)
        backend.offline = true
        backend.ended = true
        await model.refresh()
        XCTAssertEqual(model.audioAttempt, first)
        XCTAssertFalse(model.hasCurrentState)
        backend.offline = false
        await model.refresh()
        XCTAssertTrue(model.hasCurrentState)
        XCTAssertTrue(model.state.ended)
        XCTAssertNil(model.audioAttempt)
        XCTAssertFalse(model.callConnected)
        backend.callID = "next"
        backend.ended = false
        backend.localApproved = false
        await model.refresh()
        XCTAssertTrue(model.active)
        XCTAssertEqual(model.roomAccessStatus, "Locked")
        XCTAssertNil(model.audioAttempt)
        XCTAssertNil(model.message)
    }

    @MainActor
    func testOlderRefreshCannotReplaceNewerRemoteEnd() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        let backend = fixture.backend
        await model.refresh()
        backend.beforeStateResponse = {
            backend.ended = true
            await model.refresh()
        }
        await model.refresh()
        XCTAssertTrue(model.state.ended)
        XCTAssertNil(model.audioAttempt)
    }

    @MainActor
    func testImmediateConfirmationClearsLostStartApprovalAndEndResponses() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        let backend = fixture.backend
        backend.ended = true
        await model.refresh()
        await model.start()
        XCTAssertEqual(backend.startRequests, 1)
        XCTAssertTrue(model.active)
        XCTAssertNil(model.message)
        XCTAssertNil(model.audioAttempt)
        await model.approve()
        XCTAssertTrue(model.localApprovalVerified)
        XCTAssertNil(model.message)
        XCTAssertNotNil(model.audioAttempt)
        backend.beforeHangUpResponse = { backend.ended = true }
        await model.endCall()
        XCTAssertTrue(model.state.ended)
        XCTAssertNil(model.message)
        XCTAssertNil(model.audioAttempt)
    }

    #if targetEnvironment(simulator)
    @MainActor
    func testSigningIntervalsOnlyCoverAvailableKeys() async throws {
        let fixture = try CallFixture(enrolled: false)
        defer { fixture.clear() }
        let service = "SecureComTests.\(UUID().uuidString)"
        let query = [kSecClass as String: kSecClassGenericPassword as String, kSecAttrService as String: service]
        defer { SecItemDelete(query as CFDictionary) }
        let identity = DeviceIdentity(defaults: fixture.defaults, service: service)
        _ = try identity.mlDsaPublicKey()
        var labels: [String] = []
        let required = try await identity.sign("fixture", includeECDSA: true, beforeSigning: {}) { label, _ in
            labels.append(label)
        }
        XCTAssertFalse(required.mlDsa.isEmpty)
        XCTAssertNil(required.ecdsa)
        XCTAssertEqual(labels, ["ML-DSA-65 key construction + sign"])
        _ = try identity.ecdsaPublicKey()
        labels.removeAll()
        let both = try await identity.sign("fixture", includeECDSA: true, beforeSigning: {}) { label, _ in
            labels.append(label)
        }
        XCTAssertNotNil(both.ecdsa)
        XCTAssertEqual(labels, ["ML-DSA-65 key construction + sign", "ECDSA key construction + sign"])
    }
    #endif

    @MainActor
    func testUnexpectedServiceDetailCannotReachScreenOrTrace() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        let backend = fixture.backend
        backend.localApproved = false
        backend.rejectApproval = true
        await model.refresh()
        await model.approve()
        XCTAssertEqual(model.message, "The server couldn’t verify your required ML-DSA-65 signature.")
        backend.rejectionDetail = "ML-DSA-65 signature rejected\nprivate-fixture-value"
        await model.approve()
        XCTAssertEqual(model.message, "The approval service did not accept the request.")
        #if DEBUG || SC_DEVELOPER_UI
        XCTAssertFalse((model.trace.entries + model.trace.recentEntries).contains {
            $0.detail.contains("private-fixture-value")
        })
        #endif
    }

    #if DEBUG || SC_DEVELOPER_UI
    @MainActor
    func testTraceHistoryBoundRetryRevocationAndNewCall() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        let trace = model.trace
        for number in 0..<45 { trace.record(.device, "Event \(number)") }
        XCTAssertEqual(trace.entries.count, 40)
        XCTAssertEqual(trace.entries.last?.detail, "Event 5")
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        fixture.audio.trace?(attempt, "First microphone", .microphone)
        fixture.audio.trace?(attempt, "First packets", .incomingAudio)
        XCTAssertTrue(trace.recentEntries.contains { $0.step == .microphone })
        model.retryAudio()
        XCTAssertFalse(trace.recentEntries.contains { $0.step == .microphone || $0.step == .incomingAudio })
        XCTAssertTrue(trace.entries.contains { $0.detail == "First microphone" })
        let retry = try XCTUnwrap(model.audioAttempt)
        fixture.audio.trace?(retry, "Second microphone", .microphone)
        fixture.backend.ended = true
        await model.refresh()
        fixture.audio.trace?(retry, "Delayed disconnect", .incomingAudio)
        XCTAssertEqual(trace.recentEntries.map(\.step), [.room])
        XCTAssertTrue(trace.entries.contains { $0.detail == "Second microphone" })
        fixture.backend.ended = false
        fixture.backend.callID = "next-call"
        await model.refresh()
        XCTAssertFalse(trace.recentEntries.contains { $0.detail.contains("revoked") })
        trace.clear()
        XCTAssertTrue(trace.entries.isEmpty)
        XCTAssertTrue(trace.recentEntries.isEmpty)
    }
    #endif

    @MainActor
    func testUnresolvedApprovalFailureSurvivesPollAndOutageButNotAnotherCall() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        let backend = fixture.backend
        backend.localApproved = false
        backend.rejectApproval = true
        await model.refresh()
        await model.approve()
        let failure = try XCTUnwrap(model.message)
        backend.offline = true
        await model.refresh()
        XCTAssertEqual(model.message, failure)
        XCTAssertNotNil(model.connectionIssue)
        backend.offline = false
        await model.refresh()
        XCTAssertNil(model.connectionIssue)
        XCTAssertEqual(model.message, failure)
        backend.callID = "different-call"
        await model.refresh()
        XCTAssertNil(model.message)
    }

    @MainActor
    func testParticipantRemovalCanRemainPendingAfterRoomCloses() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        fixture.backend.ended = true
        fixture.backend.closurePending = false
        fixture.backend.removalPending = true
        await model.refresh()
        XCTAssertTrue(model.state.participantRemovalPending == true)
        XCTAssertFalse(model.closureUnconfirmed)
        XCTAssertEqual(model.roomAccessStatus, "Locked")
        XCTAssertNil(model.audioAttempt)
        fixture.backend.removalPending = nil
        await model.refresh()
        XCTAssertNil(model.state.participantRemovalPending)
        XCTAssertFalse(model.closureUnconfirmed)
    }

    @MainActor
    func testRevocationAloneDoesNotDismissRoomClosureWarning() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        let backend = fixture.backend
        await model.refresh()
        backend.failClosure = true
        await model.endCall()
        XCTAssertTrue(model.state.ended)
        XCTAssertNil(model.audioAttempt)
        XCTAssertTrue(model.closureUnconfirmed)
        XCTAssertNil(model.message)
        await model.refresh() // A legacy server gives no information about cleanup.
        XCTAssertTrue(model.closureUnconfirmed)
        backend.closurePending = false
        await model.refresh()
        XCTAssertFalse(model.closureUnconfirmed)
        backend.callID = "peer-ended"
        backend.closurePending = true
        await model.refresh()
        XCTAssertTrue(model.closureUnconfirmed)
        backend.callID = "new-call"
        backend.ended = false
        backend.closurePending = nil
        await model.refresh()
        XCTAssertFalse(model.closureUnconfirmed)
    }

    @MainActor
    func testEndAtEverySuspensionKeepsLateResponsesFromPublishing() async throws {
        for stage in [AudioRoomStub.Stage.permission, .token, .connect, .publish] {
            let room = AudioRoomStub()
            room.pauseAt = stage
            let audio = CallAudio { room }
            let fixture = try CallFixture(client: audio)
            defer { fixture.clear() }
            let model = fixture.model
            fixture.backend.beforeTokenResponse = { await room.reach(.token) }
            await model.refresh()
            model.joinAudio()
            let attempt = try XCTUnwrap(model.audioAttempt)
            let join = Task { await model.runAudio(attempt) }
            try await waitUntil { room.paused }
            fixture.backend.offline = true
            await model.endCall()
            try await waitUntil { room.inputBlocked }
            XCTAssertNil(model.audioAttempt)
            XCTAssertTrue(model.awaitingEndConfirmation)
            XCTAssertEqual(model.audioStatus, "Stopping microphone…")
            XCTAssertEqual(room.disconnects, 0)
            // Relaunch while the old request is still outstanding.
            let relaunched = CallModel(audio: AudioClientSpy(), defaults: fixture.defaults,
                                       identity: fixture.identity, requestData: fixture.backend.response)
            fixture.backend.offline = false
            await relaunched.refresh()
            XCTAssertNil(relaunched.audioAttempt)
            model.retryAudio()
            await model.runAudio(attempt)
            room.resume()
            await join.value
            try await waitUntil { audio.stopState == nil }
            XCTAssertEqual(model.audioStatus, "Microphone off · end unconfirmed")
            XCTAssertNil(model.currentAudio)
            XCTAssertEqual(fixture.backend.tokenRequests, stage == .permission ? 0 : 1)
            XCTAssertEqual(room.publications, stage == .publish ? 1 : 0)
            XCTAssertFalse(room.capturing)
            XCTAssertEqual(room.disconnects, 1)
            fixture.backend.confirmHangUp = true
            await model.endCall()
            XCTAssertEqual(model.audioStatus, "Ended")
            XCTAssertEqual(room.disconnects, 1)
        }
    }

    @MainActor
    func testAbsentPeerPausesAndOnlyFreshProgressCanRepublish() async throws {
        let room = AudioRoomStub()
        let audio = CallAudio { room }
        let fixture = try CallFixture(client: audio)
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        let join = Task { await model.runAudio(attempt) }
        defer { join.cancel(); room.resume() }
        try await waitUntil { model.currentAudio?.receivedPackets == 10 }
        room.peerPresent = false
        room.signals.wake()
        try await waitUntil { model.currentAudio?.paused == true }
        XCTAssertFalse(room.capturing)
        XCTAssertEqual(CallPresentation(model: model, person: .john).microphone, .off)
        room.peerPresent = true
        room.signals.wake()
        try await waitUntil { model.currentAudio?.receivedPackets == 10 }
        XCTAssertFalse(room.capturing)
        try await waitUntil { room.resumeChecks > 0 }
        room.packets += 1
        room.signals.wake()
        try await waitUntil { model.currentAudio?.receivedPackets == 11 }
        XCTAssertFalse(room.capturing)
        let call = CallPresentation(model: model, person: .john)
        XCTAssertEqual(call.microphone, .off)
        room.pauseAt = .publish
        room.packets += 1
        room.signals.wake()
        try await waitUntil { room.paused }
        XCTAssertTrue(room.capturing)
        XCTAssertEqual(model.currentAudio?.paused, true)
        XCTAssertEqual(model.currentAudio?.microphonePublished, false)
        XCTAssertEqual(call.microphone, .pending("Restoring microphone…"))
        XCTAssertEqual(call.audioDescription, "Restoring microphone…")
        XCTAssertEqual(call.microphoneAnnouncement, call.audioDescription)
        XCTAssertEqual(model.audioActionStatus, "Restoring…")
        XCTAssertNil(call.resumeNotice)
        XCTAssertFalse(call.subtitle.contains("mic is off"))
        XCTAssertNil(call.liveAttempt)
        await model.refresh()
        XCTAssertNil(fixture.backend.lastStateAudioCall, "A pending restore must not renew the audio lease")
        func resume() async throws {
            room.resume()
            try await waitUntil { model.callConnected }
            #if DEBUG
            model.recordAudioRender()
            #endif
        }
        #if DEBUG
        let events = try await captured(resume)
        let resumed = try XCTUnwrap(events.firstIndex { $0["kind"] as? String == "peerResume" })
        let afterResume = events.dropFirst(resumed + 1)
        XCTAssertFalse(afterResume.contains { $0["mic"] as? Bool == false })
        XCTAssertTrue(afterResume.contains { $0["kind"] as? String == "render" && $0["mic"] as? Bool == true })
        #else
        try await resume()
        #endif
        await model.refresh()
        XCTAssertEqual(fixture.backend.lastStateAudioCall, attempt.callID)
        XCTAssertEqual(call.microphone, .published)
        XCTAssertEqual(call.microphoneAnnouncement, "Your mic is on")
        XCTAssertEqual(fixture.backend.tokenRequests, 1)
        XCTAssertEqual(room.publications, 2)
        room.peerPresent = false
        room.signals.wake()
        try await waitUntil { !room.capturing }
        fixture.backend.ended = true
        room.peerPresent = true
        room.signals.wake()
        try await waitUntil { model.currentAudio?.receivedPackets == 12 }
        room.packets += 1
        room.signals.wake()
        try await waitUntil { model.currentAudio?.receivedPackets == 13 }
        room.packets += 1
        room.signals.wake()
        try await waitUntil { !model.active }
        XCTAssertEqual(room.publications, 2)
    }

    @MainActor
    func testHangupDuringAutomaticRestorationOverridesActivation() async throws {
        func exerciseRestoration() async throws {
            let room = AudioRoomStub()
            let audio = CallAudio { room }
            let fixture = try CallFixture(client: audio)
            defer { fixture.clear() }
            let model = fixture.model
            let call = CallPresentation(model: model, person: .john)
            await model.refresh()
            model.joinAudio()
            let attempt = try XCTUnwrap(model.audioAttempt)
            room.pauseAt = .publish
            let work = Task { await model.runAudio(attempt) }
            defer { work.cancel(); room.resume() }
            try await waitUntil { room.paused }
            XCTAssertTrue(room.capturing)
            XCTAssertEqual(call.microphone, .pending("Starting microphone…"))
            XCTAssertEqual(call.microphoneAnnouncement, "Starting microphone…")
            XCTAssertEqual(model.audioActionStatus, "Starting…")
            XCTAssertNil(call.liveAttempt)
            #if DEBUG
            model.recordAudioRender()
            #endif
            room.resume()
            try await waitUntil { model.currentAudio?.receivedPackets == 10 }
            room.peerPresent = false
            room.signals.wake()
            try await waitUntil { model.currentAudio?.paused == true }
            XCTAssertEqual(call.microphone, .off)
            #if DEBUG
            model.recordAudioRender()
            #endif
            room.pauseAt = .publish
            room.peerPresent = true
            room.signals.wake()
            try await waitUntil { model.currentAudio?.receivedPackets == 10 }
            for count in 11...12 {
                room.packets += 1
                room.signals.wake()
                try await waitUntil { model.currentAudio?.receivedPackets == UInt64(count) }
            }
            try await waitUntil { room.paused }
            XCTAssertTrue(room.capturing)
            XCTAssertEqual(call.microphone, .pending("Restoring microphone…"))
            #if DEBUG
            model.recordAudioRender()
            #endif
            await model.endCall()
            try await waitUntil { room.inputBlocked }
            XCTAssertFalse(room.capturing)
            XCTAssertEqual(call.microphone, .stopping(.stopping))
            XCTAssertEqual(call.microphoneAnnouncement, "Stopping microphone…")
            room.resume()
            await work.value
            try await waitUntil { audio.stopState == nil }
            XCTAssertEqual(call.microphone, .off)
            XCTAssertNil(call.liveAttempt)
            XCTAssertEqual(room.publications, 2)
            XCTAssertEqual(fixture.backend.tokenRequests, 1)
        }
        #if DEBUG
        let events = try await captured(exerciseRestoration)
        let renders = events.filter { $0["kind"] as? String == "render" }
        XCTAssertEqual(renders.compactMap { $0["reason"] as? String }, ["started", "automatic"])
        XCTAssertEqual(renders.compactMap { $0["mic"] as? Bool }, [false])
        XCTAssertFalse(events.contains { $0["kind"] as? String == "peerResume" })
        #else
        try await exerciseRestoration()
        #endif
    }

    @MainActor
    func testRecoveryChecksInOnceOnMonitoringAndWaitsForPeer() async throws {
        let room = AudioRoomStub()
        let fixture = try CallFixture(client: CallAudio { room })
        defer { fixture.clear() }
        let model = fixture.model
        fixture.backend.recovering = true
        await model.refresh()
        XCTAssertEqual(fixture.backend.checkIns, 0)
        XCTAssertNil(model.audioAttempt)
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        room.pauseAt = .publish
        let work = Task { await model.runAudio(attempt) }
        defer { work.cancel() }
        try await waitUntil { room.paused }
        XCTAssertEqual(fixture.backend.checkIns, 0)
        room.resume()
        try await waitUntil { fixture.backend.checkIns == 1 }
        room.packets += 1
        room.signals.wake()
        try await waitUntil { model.currentAudio?.isLive == true }
        XCTAssertFalse(model.callConnected)
        XCTAssertFalse(model.audioStatus.hasPrefix("Live"))
        room.signals.wake()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(fixture.backend.checkIns, 1)
        fixture.backend.awaitingAudio = []
        await model.refresh()
        XCTAssertTrue(model.callConnected)
        fixture.backend.ended = true
        await model.refresh()
        XCTAssertFalse(model.callConnected)
        try await waitUntil { !room.capturing }
    }

    @MainActor
    func testExpiredRejoinDuringConnectionCannotPublish() async throws {
        let room = AudioRoomStub()
        let fixture = try CallFixture(client: CallAudio { room })
        defer { fixture.clear() }
        fixture.backend.recovering = true
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        room.pauseAt = .connect
        let work = Task { await model.runAudio(attempt) }
        try await waitUntil { room.paused }
        fixture.backend.ended = true
        room.resume()
        await work.value
        XCTAssertEqual(room.publications, 0)
        XCTAssertEqual(fixture.backend.checkIns, 0)
        XCTAssertNil(model.audioAttempt)
    }

    @MainActor
    func testSilentPeerDeadlineParksInputWithoutPollingOrHangup() async throws {
        let room = AudioRoomStub()
        let audio = CallAudio { room }
        let fixture = try CallFixture(client: audio)
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        let work = Task { await model.runAudio(attempt) }
        defer { work.cancel() }
        try await waitUntil { model.currentAudio?.receivedPackets == 10 }
        room.packets += 1
        room.signals.wake()
        try await waitUntil { model.callConnected }
        let start = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(950))
        room.signals.wake() // Still the same count. This cannot extend the deadline.
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertTrue(room.capturing)
        try await waitUntil { model.currentAudio?.paused == true }
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(2450))
        XCTAssertFalse(room.capturing)
        XCTAssertTrue(model.active)
        XCTAssertEqual(room.publications, 1)
    }

    @MainActor
    func testControlLossBlocksProgressAndControlReturnCannotRestoreMic() async throws {
        let room = AudioRoomStub()
        let audio = CallAudio { room }
        let fixture = try CallFixture(client: audio)
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        let work = Task { await model.runAudio(attempt) }
        defer { work.cancel() }
        try await waitUntil { model.currentAudio?.receivedPackets == 10 }
        audio.peerLinkChanged(down: true, attempt: AudioAttempt(callID: "old", retry: 0))
        XCTAssertFalse(room.signals.peerLinkDown)
        audio.peerLinkChanged(down: true, attempt: attempt)
        try await waitUntil { model.currentAudio?.paused == true }
        for _ in 0..<4 {
            room.packets += 1
            room.signals.wake()
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertFalse(room.capturing)
        audio.peerLinkChanged(down: false, attempt: attempt)
        try await waitUntil { model.currentAudio?.receivedPackets == 14 }
        XCTAssertFalse(room.capturing)
        room.packets += 1
        room.signals.wake()
        try await waitUntil { model.currentAudio?.receivedPackets == 15 }
        XCTAssertFalse(room.capturing)
        room.packets += 1
        room.signals.wake()
        try await waitUntil { model.callConnected }
        XCTAssertEqual(room.publications, 2)
    }

    @MainActor
    func testPauseRequiresNewReadingsOnOneStream() {
        let owner = NSObject()
        let id = ObjectIdentifier(owner)
        var activity = AudioActivity(attempt: AudioAttempt(callID: "call", retry: 0))
        activity.sample(microphone: true, track: id, packets: 10, stamp: 5, stream: "original")
        activity.sample(microphone: true, track: id, packets: 11, stamp: 6, stream: "original")
        XCTAssertTrue(activity.isLive)
        activity.pause()
        activity.sample(microphone: false, track: id, packets: 15, stamp: 6, stream: "original")
        activity.sample(microphone: false, track: id, packets: 16, stamp: 7, stream: "original")
        XCTAssertFalse(activity.progressed)
        activity.sample(microphone: false, track: id, packets: 18, stamp: 8, stream: "original")
        XCTAssertFalse(activity.progressed, "one late burst on a paused track")
        activity.sample(microphone: false, track: id, packets: 24, stamp: 110_000, stream: "replacement")
        XCTAssertFalse(activity.progressed)
        activity.sample(microphone: false, track: id, packets: 25, stamp: 110_000, stream: "replacement")
        XCTAssertFalse(activity.progressed)
        activity.sample(microphone: false, track: id, packets: 26, stamp: 270_000, stream: "replacement")
        XCTAssertFalse(activity.progressed)
        activity.sample(microphone: false, track: id, packets: 27, stamp: 270_001, stream: "replacement")
        XCTAssertFalse(activity.progressed)
        activity.sample(microphone: false, track: id, packets: 28, stamp: 430_000, stream: "replacement")
        XCTAssertTrue(activity.progressed)
        XCTAssertFalse(activity.isLive)
        XCTAssertTrue(activity.paused)
    }

    @MainActor
    func testOlderStreamReadingMustProveForwardProgress() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        await fixture.model.refresh()
        fixture.model.joinAudio()
        let attempt = try XCTUnwrap(fixture.model.audioAttempt)
        for prior in [PacketReading(count: 3, stamp: 20), .init(count: 6, stamp: 19),
                      .init(count: 5, stamp: 19), .init(count: 2, stamp: 19)] {
            var activity = AudioActivity(attempt: attempt)
            activity.sample(microphone: true, track: ObjectIdentifier(fixture.audio), packets: 5,
                            stamp: 20, previous: prior)
            XCTAssertEqual(activity.isLive, prior.count == 2)
        }
    }

    #if DEBUG
    @MainActor
    func testSampleFilterPreservesChangesNewCaptureAndHeartbeats() {
        var filter = SampleFilter<Int>()
        let now = ContinuousClock.now
        XCTAssertTrue(filter.accepts(1, epoch: "first", now: now))
        XCTAssertFalse(filter.accepts(1, epoch: "first", now: now + .seconds(1)))
        XCTAssertTrue(filter.accepts(1, epoch: "first", now: now + .seconds(2)))
        XCTAssertTrue(filter.accepts(2, epoch: "first", now: now + .seconds(2)))
        XCTAssertTrue(filter.accepts(2, epoch: "next", now: now + .seconds(2)))
    }
    #endif

    @MainActor
    func testRoomClosureStopsInputAndOnlyOffersRetryForAnActiveCall() async throws {
        for ended in [true, false] {
            let room = AudioRoomStub()
            let audio = CallAudio { room }
            let fixture = try CallFixture(client: audio)
            defer { fixture.clear() }
            let model = fixture.model
            await model.refresh()
            model.joinAudio()
            let attempt = try XCTUnwrap(model.audioAttempt)
            let join = Task { await model.runAudio(attempt) }
            try await waitUntil { room.capturing }
            fixture.backend.ended = ended
            room.closed = true
            room.signals.wake()
            await join.value
            try await waitUntil { audio.stopState == nil }
            XCTAssertFalse(room.capturing)
            XCTAssertEqual(room.disconnects, 1)
            XCTAssertEqual(model.currentAudio?.canRetry == true, !ended)
            XCTAssertEqual(model.active, !ended)
        }
    }

    @MainActor
    func testMicrophoneStopsBeforeHangUpResponse() async throws {
        let room = AudioRoomStub()
        let audio = CallAudio { room }
        let fixture = try CallFixture(client: audio)
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        let join = Task { await model.runAudio(attempt) }
        try await waitUntil { room.capturing }
        fixture.backend.beforeHangUpResponse = {
            XCTAssertNil(model.audioAttempt)
            XCTAssertEqual(audio.stopState, .stopping)
            await join.value
            do { try await self.waitUntil { audio.stopState == nil } }
            catch { XCTFail("Local cleanup waited for hang-up confirmation") }
            XCTAssertFalse(room.capturing)
            XCTAssertTrue(model.awaitingEndConfirmation)
            XCTAssertEqual(room.muteRequests, 1)
            XCTAssertEqual(room.disconnects, 1)
        }
        await model.endCall()
        XCTAssertEqual(model.audioStatus, "Microphone off · end unconfirmed")
    }

    @MainActor
    func testDelayedDisconnectCannotClearTheNextCall() async throws {
        let first = AudioRoomStub()
        first.pauseAt = .disconnect
        let next = AudioRoomStub()
        var rooms = [first, next]
        let audio = CallAudio { rooms.removeFirst() }
        let fixture = try CallFixture(client: audio)
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        let initial = try XCTUnwrap(model.audioAttempt)
        let join = Task { await model.runAudio(initial) }
        try await waitUntil { first.capturing }
        fixture.backend.confirmHangUp = true
        await model.endCall()
        await join.value
        try await waitUntil { first.paused }
        XCTAssertTrue(model.state.ended)
        XCTAssertEqual(model.audioStatus, "Stopping microphone…")
        fixture.backend.callID = "next"
        fixture.backend.ended = false
        fixture.backend.localApproved = false
        await model.refresh()
        await model.approve()
        let second = try XCTUnwrap(model.audioAttempt)
        let secondJoin = Task { await model.runAudio(second) }
        await Task.yield()
        XCTAssertEqual(next.publications, 0)
        first.resume()
        try await waitUntil { next.capturing }
        XCTAssertEqual(model.currentAudio?.attempt, second)
        XCTAssertEqual(first.disconnects, 1)
        XCTAssertFalse(first.capturing)
        XCTAssertNil(audio.stopState)
        fixture.backend.ended = true
        await model.refresh()
        await secondJoin.value
        try await waitUntil { audio.stopState == nil }
        XCTAssertFalse(next.capturing)
        XCTAssertEqual(next.disconnects, 1)
    }

    @MainActor
    func testRetryingCleanupAfterPublicationFailureDoesNotRestartAudio() async throws {
        let room = AudioRoomStub()
        room.failPublish = true
        room.confirmStop = false
        let audio = CallAudio { room }
        let fixture = try CallFixture(client: audio)
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        await model.runAudio(attempt)
        try await waitUntil { audio.stopState == .unconfirmed }
        let call = CallPresentation(model: model, person: .john)
        XCTAssertEqual(call.microphone, .stopping(.unconfirmed))
        XCTAssertEqual(call.microphoneAnnouncement, MicrophoneStop.unconfirmed.rawValue)
        XCTAssertFalse(room.capturing)
        room.confirmStop = true
        model.retryMicrophoneStop()
        try await waitUntil { audio.stopState == nil }
        XCTAssertEqual(attempt, model.audioAttempt)
        XCTAssertEqual(model.currentAudio?.canRetry, true)
        XCTAssertEqual(room.publications, 1)
        XCTAssertEqual(fixture.backend.tokenRequests, 1)
        XCTAssertEqual(fixture.backend.endRequests, 0)
    }

    @MainActor
    func testUnconfirmedLocalStopCanRetryWithoutAnotherHangUp() async throws {
        let room = AudioRoomStub()
        let audio = CallAudio { room }
        let fixture = try CallFixture(client: audio)
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        model.joinAudio()
        let attempt = try XCTUnwrap(model.audioAttempt)
        let join = Task { await model.runAudio(attempt) }
        try await waitUntil { room.capturing }
        room.confirmStop = false
        fixture.backend.confirmHangUp = true
        await model.endCall()
        await join.value
        try await waitUntil { audio.stopState == .unconfirmed }
        XCTAssertEqual(model.audioStatus, "Microphone stop unconfirmed")
        room.confirmStop = true
        model.retryMicrophoneStop()
        try await waitUntil { audio.stopState == nil }
        XCTAssertEqual(model.audioStatus, "Ended")
        XCTAssertEqual(fixture.backend.endRequests, 1)
        XCTAssertEqual(room.disconnects, 2)
        XCTAssertEqual(room.publications, 1)
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for audio transition", file: file, line: line)
                throw CancellationError()
            }
            await Task.yield()
        }
    }

    @MainActor
    func testMicrophoneStaysOffWhenHangUpIsUnconfirmed() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let (model, backend, audio) = (fixture.model, fixture.backend, fixture.audio)

        await model.refresh()
        model.joinAudio()
        let activeAttempt = try XCTUnwrap(model.audioAttempt)
        await model.runAudio(activeAttempt)
        XCTAssertEqual(audio.joinedCalls, [activeAttempt.callID])

        await model.endCall()
        XCTAssertTrue(model.awaitingEndConfirmation)
        XCTAssertNil(model.audioAttempt)
        await model.runAudio(activeAttempt)
        XCTAssertEqual(audio.joinedCalls, [activeAttempt.callID])
        XCTAssertEqual(backend.tokenRequests, 1)

        let relaunchedAudio = AudioClientSpy()
        let relaunched = CallModel(audio: relaunchedAudio, defaults: fixture.defaults, identity: fixture.identity,
                                   requestData: backend.response)
        await relaunched.refresh()
        XCTAssertNil(relaunched.audioAttempt)
        await relaunched.runAudio(activeAttempt)
        XCTAssertTrue(relaunchedAudio.joinedCalls.isEmpty)
        XCTAssertEqual(backend.tokenRequests, 1)

        backend.confirmHangUp = true
        await relaunched.endCall()
        XCTAssertTrue(relaunched.state.ended)
        XCTAssertNil(relaunched.audioAttempt)
        backend.callID = "new-call"
        backend.ended = false
        await relaunched.refresh()
        XCTAssertNil(relaunched.audioAttempt)
        relaunched.joinAudio()
        XCTAssertEqual(relaunched.audioAttempt?.callID, "new-call")
    }
}

@MainActor
private final class ManualLeaseClock {
    private var instant = ContinuousClock.now
    private var waits: [UUID: (ContinuousClock.Instant, AsyncStream<Void>.Continuation)] = [:]

    var clock: AudioLeaseClock {
        AudioLeaseClock(now: { self.instant }, sleepUntil: { deadline in
            guard deadline > self.instant else { return }
            let id = UUID()
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            self.waits[id] = (deadline, continuation)
            defer { self.waits[id] = nil }
            for await _ in stream {}
            try Task.checkCancellation()
        })
    }

    func advance(_ milliseconds: Int, wake: Bool = true) {
        instant += .milliseconds(milliseconds)
        if wake {
            for (deadline, continuation) in waits.values where instant >= deadline { continuation.finish() }
        }
    }
}

@MainActor
private final class CallFixture {
    private let suite: String
    let defaults: UserDefaults
    let backend = ApprovalServiceStub()
    let audio = AudioClientSpy()
    let identity = IdentityStub()
    let model: CallModel

    init(enrolled: Bool = true, client: (any CallAudioClient)? = nil,
         leaseClock: AudioLeaseClock? = nil) throws {
        let suite = "SecureComTests.\(UUID().uuidString)"
        self.suite = suite
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        if enrolled {
            identity.saved = Enrollment(person: .john, server: URL(string: "http://127.0.0.1:8787")!,
                                        session: "test-enrollment", ecdsaEnrolled: false)
        }
        model = CallModel(audio: client ?? audio, defaults: defaults, leaseClock: leaseClock ?? AudioLeaseClock(),
                          identity: identity, requestData: backend.response)
    }

    func clear() { defaults.removePersistentDomain(forName: suite) }
}

@MainActor
private final class IdentityStub: CallIdentity {
    var duringAuthentication: (() async -> Void)?
    private(set) var signatures = 0
    var saved: Enrollment?
    var readError: IdentityError?
    var signError: IdentityError?
    var eligibilityError: IdentityError?
    private(set) var keyRequests = 0
    func checkEligibility() throws {
        if let eligibilityError { throw eligibilityError }
    }
    func enrollment() throws -> Enrollment? {
        if let readError { throw readError }
        return saved
    }
    func save(_ enrollment: Enrollment) { saved = enrollment }
    func registrationSession(server: URL, person: Person) -> String { "test-session" }
    func mlDsaPublicKey() -> Data {
        keyRequests += 1
        return Data([1])
    }
    func ecdsaPublicKey() -> Data { Data([2]) }
    func signingFingerprint() -> String? { nil }
    func sign(_ payload: String, includeECDSA: Bool,
              beforeSigning: @MainActor () async throws -> Void, record: (String, Duration) -> Void) async throws -> ApprovalSignatures {
        await duringAuthentication?()
        try await beforeSigning()
        if let signError { throw signError }
        signatures += 1
        return ApprovalSignatures(mlDsa: Data([3]), ecdsa: nil)
    }
}

@MainActor
private final class ApprovalServiceStub {
    var version: String?
    var watches = 0
    var failWatch = false
    var beforeRegistrationResponse: (() async -> Void)?
    var invalidChallenge = false
    var mediaURL = "ws://127.0.0.1:7880"
    var loseRegistrationResponse = false
    private(set) var registrations: [[String: String]] = []
    var idle = false
    var initiator = "John"
    var callID = "approved-call"
    var offline = false
    var localApproved = true
    var peerApproved = true
    var remaining: Int?
    var leaseRemaining: Int? = 35_000
    var sessionCurrent = true
    var renew = true
    var forceGrant = false
    var denyState = false
    var termination: [String: String]?
    var rejectApproval = false
    var returnApproval = false
    var rejectionDetail = "ML-DSA-65 signature rejected"
    var failClosure = false
    var closurePending: Bool?
    var removalPending: Bool?
    private(set) var startRequests = 0
    var ended = false
    var confirmHangUp = false
    // One-shot hooks allow an intervening action while the captured response is pending.
    var recovering = false
    var awaitingAudio = ["John", "Mark"]
    var checkIns = 0
    private(set) var lastStateAudioCall: String?
    var beforeTokenResponse: (() async -> Void)?
    var beforeApprovalResponse: (() async -> Void)?
    private(set) var approvalRequests = 0
    private(set) var stateRequests = 0
    private(set) var challengeRequests = 0
    var beforeStateResponse: (() async -> Void)?
    var beforeHangUpResponse: (() async -> Void)?
    private(set) var endRequests = 0
    private(set) var endActions: [String] = []
    private(set) var tokenRequests = 0

    func response(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let body: [String: Any]
        var status = 200
        switch url.lastPathComponent {
        case "changes":
            watches += 1
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-SC-Version"), version)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-enrollment")
            if failWatch { throw URLError(.cannotConnectToHost) }
            if watches > 1 { try await Task.sleep(for: .seconds(30)) }
            version = UUID().uuidString
            ended = true
            body = [:]
            status = 204
        case "call":
            startRequests += 1
            callID = "started-call"
            ended = false
            localApproved = false
            throw URLError(.timedOut)
        case "challenge":
            challengeRequests += 1
            let id = UUID().uuidString.lowercased()
            let expires = Int64(Date().timeIntervalSince1970 * 1000) + 60_000
            let participant = invalidChallenge ? "Mark" : "John"
            let payload = "SecureCom approval v2\nML-DSA-65 required, P-256 ECDSA optional\n\(callID)\n\(participant)\n\(id)\n\(expires)\n" + String(repeating: "A", count: 43)
            body = ["challengeID": id, "payload": payload, "expires": expires]
        case "approve":
            XCTAssertEqual(try JSONDecoder().decode([String:String].self, from: XCTUnwrap(request.httpBody))["audioLease"], "v2")
            approvalRequests += 1
            await beforeApprovalResponse?()
            if rejectApproval {
                status = 403
                body = ["error": rejectionDetail]
            } else {
                localApproved = true
                guard returnApproval else { throw URLError(.timedOut) }
                body = state
            }
        case "register":
            XCTAssertNil(request.value(forHTTPHeaderField: "X-SC-Observation"))
            let registration = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
            registrations.append(registration)
            let pending = beforeRegistrationResponse
            beforeRegistrationResponse = nil
            await pending?()
            if loseRegistrationResponse { throw URLError(.timedOut) }
            body = ["session": try XCTUnwrap(registration["session"]), "ecdsaEnrolled": true]
        case "hangup":
            endRequests += 1
            let submission = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
            endActions.append(try XCTUnwrap(submission["action"]))
            let pending = beforeHangUpResponse
            beforeHangUpResponse = nil
            await pending?()
            if failClosure {
                ended = true
                status = 502
                body = ["error": "Call ended. Audio server did not confirm room closure."]
                break
            }
            guard confirmHangUp else { throw URLError(.notConnectedToInternet) }
            ended = true
            body = state
        case "presence":
            try await Task.sleep(for: .seconds(20))
            throw URLError(.timedOut)
        case "state":
            let fields = try JSONDecoder().decode([String:String].self, from: XCTUnwrap(request.httpBody))
            lastStateAudioCall = fields["audioCall"]
            if recovering, lastStateAudioCall == callID && fields["recoveryID"] == "recovery" && fields["audioSession"] != nil {
                checkIns += 1
                awaitingAudio.removeAll { $0 == "John" }
            }
            stateRequests += 1
            if offline { throw URLError(.notConnectedToInternet) }
            if denyState {
                status = 401
                body = ["error": "Installation not registered"]
                break
            }
            var snapshot = state
            if fields["audioSession"] != nil {
                snapshot["audioSessionCurrent"] = sessionCurrent
                snapshot["audioLeaseRenewed"] = renew && sessionCurrent && lastStateAudioCall == callID
                    && (!recovering || fields["recoveryID"] == "recovery")
            }
            body = snapshot
            let pending = beforeStateResponse
            beforeStateResponse = nil
            await pending?()
        case "token":
            tokenRequests += 1
            await beforeTokenResponse?()
            var access = ["url": mediaURL, "token": "test-room-access"]
            XCTAssertEqual(try JSONDecoder().decode([String:String].self, from: XCTUnwrap(request.httpBody))["audioLease"], "v2")
            access["presenceID"] = UUID().uuidString
            if recovering {
                access["recoveryID"] = "recovery"
            }
            body = access
        default:
            XCTFail("Unexpected approval service request")
            throw URLError(.unsupportedURL)
        }
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: version.map { ["X-SC-Version": $0] }))
        return (try JSONSerialization.data(withJSONObject: body), response)
    }

    private var state: [String: Any] {
        if idle { return ["results": [:], "roomAccess": false, "ended": false] }
        let verified = ["mlDsa": "verified", "ecdsa": "unavailable"]
        let pending = ["mlDsa": "pending", "ecdsa": "pending"]
        var snapshot: [String: Any] = [
            "callID": callID, "initiator": initiator, "ended": ended,
            "roomAccess": forceGrant || (!ended && localApproved && peerApproved),
            "results": ["John": localApproved ? verified : pending, "Mark": peerApproved ? verified : pending]
        ]
        if recovering {
            snapshot["recoveryID"] = "recovery"
            snapshot["awaitingAudio"] = awaitingAudio
        }
        if !ended && localApproved && peerApproved { snapshot["audioLeaseRemainingMs"] = leaseRemaining }
        snapshot["approvalRemainingMs"] = remaining
        snapshot["termination"] = termination
        snapshot["roomClosurePending"] = closurePending
        snapshot["participantRemovalPending"] = removalPending
        return snapshot
    }
}

@MainActor
private final class AudioClientSpy: CallAudioClient {
    var stopState: MicrophoneStop?
    func stop() { activity = nil }
    var activity: AudioActivity?
    var denyPermission = false
    var trace: ((AudioAttempt, String, CallActivityStep?) -> Void)?
    private(set) var establishedCallID: String?
    private(set) var joinedCalls: [String] = []

    func join(attempt: AudioAttempt, beforePublish: @escaping @MainActor () async throws -> Void,
              access: @escaping @MainActor () async throws -> AudioAccess) async {
        let callID = attempt.callID
        activity = AudioActivity(attempt: attempt, canRetry: denyPermission)
        guard !denyPermission else { return }
        joinedCalls.append(callID)
        do {
            _ = try await access()
            try await beforePublish()
            activity?.sample(microphone: true, track: ObjectIdentifier(self), packets: 0)
            activity?.sample(microphone: true, track: ObjectIdentifier(self), packets: 12)
            establishedCallID = callID
        } catch {
            XCTFail("Unexpected audio access failure: \(error)")
        }
    }
}

@MainActor
private final class AudioRoomStub: AudioRoom {
    enum Stage { case permission, token, connect, publish, disconnect }
    var pauseAt: Stage?
    var confirmStop = true
    var failPublish = false
    private var continuation: CheckedContinuation<Void, Never>?
    var paused: Bool { continuation != nil }
    private(set) var publications = 0
    private(set) var disconnects = 0
    private(set) var inputBlocked = false
    private(set) var capturing = false

    func reach(_ stage: Stage) async {
        guard stage == pauseAt else { return }
        pauseAt = nil
        await withCheckedContinuation { continuation = $0 }
    }

    func resume() {
        let pending = continuation
        continuation = nil
        pending?.resume()
    }

    func permission() async -> Bool {
        await reach(.permission)
        return true
    }

    func connect(_ credentials: AudioAccess) async throws { await reach(.connect) }

    func publish() async throws {
        publications += 1
        capturing = true
        await reach(.publish)
        if failPublish { throw AudioFailure(message: "Publication failed") }
    }

    let signals = RoomSignals()
    var closed = false
    var peerPresent = true
    var packets: UInt64 = 10
    private var sampleTime: Double = 0
    private(set) var resumeChecks = 0
    private(set) var muteRequests = 0
    func pauseInput() async throws { capturing = false }
    func prepareResume() async throws { resumeChecks += 1 }
    func blockTransmission() async -> Bool { muteRequests += 1; return true }
    var sample: AudioRoomSample {
        if closed { return .disconnected }
        sampleTime += 160_000
        return .connected(microphone: capturing, track: ObjectIdentifier(self), packets: packets, stamp: sampleTime)
    }

    func suspendCapture() async {
        inputBlocked = true
        capturing = false
    }

    func disconnect() async -> Bool {
        disconnects += 1
        await reach(.disconnect)
        return confirmStop
    }
}
