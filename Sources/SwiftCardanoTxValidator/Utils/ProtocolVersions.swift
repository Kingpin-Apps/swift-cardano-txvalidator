import SwiftCardanoCore

/// What the ledger does differently from one protocol version to another.
extension ProtocolParameters {
    /// The Conway bootstrap phase, protocol version 9: before there were DReps
    /// to govern, so proposals and votes are limited and some conditions on
    /// accounts and DReps are not asked.
    var isBootstrapPhase: Bool { protocolVersion.major == 9 }

    /// From protocol version 11 no two pools may share a VRF key.
    var refusesSharedVRFKeys: Bool { protocolVersion.major >= 11 }

    /// From protocol version 11 a committee voter has to be an elected member.
    var refusesUnelectedCommittee: Bool { protocolVersion.major >= 11 }

    /// The version in force.
    var version: ProtocolVersionNumber {
        ProtocolVersionNumber(major: UInt64(protocolVersion.major), minor: UInt64(protocolVersion.minor))
    }
}
