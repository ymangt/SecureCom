import Foundation

/// Supply the locally frozen origins separately from the directory values.
/// The comparison and local device key come from the verified installation.
public struct CallDescriptor: Sendable {
    private let call: ApprovalV3.Call
    private let directoryApproval, directoryMedia: String
    private let ownKey, compared: Data
    let ownSlot: UInt8

    public init(expectedApproval: String, expectedMedia: String, approvalOrigin: String, mediaOrigin: String,
                id: String, initiator: UInt8, participants: [String], devices: [Data],
                ownSlot: UInt8, ownKey: Data, compared: Data) throws {
        self.call = ApprovalV3.Call(approvalOrigin:expectedApproval, mediaOrigin:expectedMedia,
                                    id:id, initiator:initiator, participants:participants, devices:devices)
        directoryApproval = approvalOrigin
        directoryMedia = mediaOrigin
        self.ownSlot = ownSlot
        self.ownKey = ownKey
        self.compared = compared
        _ = try checked()
    }

    func checked() throws -> ApprovalV3.Call {
        guard Deployment.accepts(approval:call.approvalOrigin, media:call.mediaOrigin),
              Deployment.matches(directoryApproval, expected:call.approvalOrigin),
              Deployment.matches(directoryMedia, expected:call.mediaOrigin)
        else { throw ApprovalV3.Rejection.identity }
        try ApprovalV3.checkPair(call, compared:compared, ownSlot:ownSlot, ownKey:ownKey)
        return call
    }
}

// The verifier consumes the two immutable /approvalRecord bodies in slot
// order and the locally retained submission. Only the resulting capability
// can start the peer. The device key and comparison come from local storage.
public struct CallConsent: Sendable {
    let verified: ApprovalV3.Verified
    let localMessage: Data

    public init(descriptor: CallDescriptor, acceptedSlots: [UInt8], records: [Data], submitted: Data,
                now: UInt64, waitRemaining: UInt64, leaseRemaining: UInt64,
                observedAt: ContinuousClock.Instant) throws {
        let call = try descriptor.checked()
        let ownSlot = descriptor.ownSlot
        guard acceptedSlots == [1,2], records.count == 2, observedAt <= .now,
              waitRemaining <= 60_000, leaseRemaining <= 35_000,
              observedAt.advanced(by: .milliseconds(Int64(waitRemaining))) > .now
        else { throw ApprovalV3.Rejection.timing }
        let accepted = try records.enumerated().map { index, data in
            try ApprovalV3.record(data,for:call,expectedSlot:UInt8(index+1))
        }
        verified = try ApprovalV3.verify(call,accepted,ownSlot:ownSlot,submitted:submitted,
                                         now:now,waitRemaining:waitRemaining,
                                         leaseRemaining:leaseRemaining,observedAt:observedAt)
        localMessage = try ApprovalV3.message(call,accepted[Int(ownSlot)-1].consent)
        guard verified.deadline > .now else { throw ApprovalV3.Rejection.timing }
    }
}
