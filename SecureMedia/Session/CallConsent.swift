import Foundation

// The verifier consumes the two immutable /approvalRecord bodies in slot
// order and the locally retained submission. Only the resulting capability
// can start the peer. The device key and comparison come from local storage.
public struct CallConsent: Sendable {
    let verified: ApprovalV3.Verified

    public init(approvalOrigin: String, mediaOrigin: String, id: String, initiator: UInt8,
                participants: [String], devices: [Data], ownSlot: UInt8, ownKey: Data,
                compared: Data, acceptedSlots: [UInt8], records: [Data], submitted: Data,
                now: UInt64, waitRemaining: UInt64, leaseRemaining: UInt64,
                observedAt: ContinuousClock.Instant) throws {
        guard Deployment.accepts(approval:approvalOrigin,media:mediaOrigin) else { throw ApprovalV3.Rejection.identity }
        let call = ApprovalV3.Call(approvalOrigin: approvalOrigin, mediaOrigin: mediaOrigin,
                                   id: id, initiator: initiator, participants: participants, devices: devices)
        guard acceptedSlots == [1,2], records.count == 2, observedAt <= .now,
              waitRemaining <= 60_000, leaseRemaining <= 35_000,
              observedAt.advanced(by: .milliseconds(Int64(waitRemaining))) > .now
        else { throw ApprovalV3.Rejection.timing }
        try ApprovalV3.checkPair(call, compared: compared, ownSlot: ownSlot, ownKey: ownKey)
        let accepted = try records.enumerated().map { index, data in
            try ApprovalV3.record(data,for:call,expectedSlot:UInt8(index+1))
        }
        verified = try ApprovalV3.verify(call,accepted,ownSlot:ownSlot,submitted:submitted,
                                         now:now,waitRemaining:waitRemaining,
                                         leaseRemaining:leaseRemaining,observedAt:observedAt)
        guard verified.deadline > .now else { throw ApprovalV3.Rejection.timing }
    }
}
