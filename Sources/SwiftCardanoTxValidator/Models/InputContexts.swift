import Foundation
import SwiftCardanoCore

// MARK: - Governance Action Type

/// Type of governance action
public enum GovActionType: String, Sendable, Codable, Equatable, Hashable {
    case parameterChange
    case hardForkInitiation
    case treasuryWithdrawals
    case noConfidence
    case updateCommittee
    case newConstitution
    case info
}

// MARK: - Account Input Context

/// Chain-state context for a stake / reward account.
public struct AccountInputContext: Sendable, Codable, Equatable {
    /// Bech32 reward address (e.g. `stake_test1...`).
    public let rewardAddress: String
    /// Whether the stake credential is currently registered on-chain.
    public let isRegistered: Bool
    /// The deposit originally paid at registration, if known.
    public let payedDeposit: Coin?
    /// Bech32 DRep ID the account is delegated to, or `nil` when it delegates
    /// to none or ``isDRepDelegationKnown`` is `false`.
    public let delegatedToDRep: String?
    /// Whether the source of this context can tell the account's DRep
    /// delegation; `nil` counts as `true`. Where it is `false`, a missing
    /// ``delegatedToDRep`` says nothing, and a check that needs it warns that
    /// it could not be made.
    public let isDRepDelegationKnown: Bool?
    /// Pool ID (hex) the account is delegated to, or `nil`.
    public let delegatedToPool: String?
    /// Current reward balance in lovelace, if known.
    public let balance: Coin?

    public init(
        rewardAddress: String,
        isRegistered: Bool,
        payedDeposit: Coin? = nil,
        delegatedToDRep: String? = nil,
        delegatedToPool: String? = nil,
        balance: Coin? = nil,
        isDRepDelegationKnown: Bool? = nil
    ) {
        self.rewardAddress = rewardAddress
        self.isRegistered = isRegistered
        self.payedDeposit = payedDeposit
        self.delegatedToDRep = delegatedToDRep
        self.delegatedToPool = delegatedToPool
        self.balance = balance
        self.isDRepDelegationKnown = isDRepDelegationKnown
    }
}

// MARK: - Pool Input Context

/// Chain-state context for a stake pool.
public struct PoolInputContext: Sendable, Codable, Equatable {
    /// Pool key hash (hex).
    public let poolId: String
    /// Whether the pool is currently registered on-chain.
    public let isRegistered: Bool
    /// If the pool has a pending retirement, the retirement epoch.
    public let retirementEpoch: UInt64?
    /// The hash of the pool's current VRF key (hex), if known. A pool that
    /// registers again may keep it, though the key is in use.
    public let vrfKeyHash: String?

    public init(
        poolId: String,
        isRegistered: Bool,
        retirementEpoch: UInt64? = nil,
        vrfKeyHash: String? = nil
    ) {
        self.poolId = poolId
        self.isRegistered = isRegistered
        self.retirementEpoch = retirementEpoch
        self.vrfKeyHash = vrfKeyHash
    }
}

// MARK: - DRep Input Context

/// Chain-state context for a DRep.
public struct DRepInputContext: Sendable, Codable, Equatable {
    /// Bech32 DRep ID (e.g. `drep1...`).
    public let drepId: String
    /// Whether the DRep is currently registered on-chain.
    public let isRegistered: Bool
    /// The deposit originally paid at registration, if known.
    public let payedDeposit: Coin?

    public init(
        drepId: String,
        isRegistered: Bool,
        payedDeposit: Coin? = nil
    ) {
        self.drepId = drepId
        self.isRegistered = isRegistered
        self.payedDeposit = payedDeposit
    }
}

// MARK: - Governance Action Input Context

/// Where a governance action is in its life.
public enum GovActionState: String, Sendable, Codable, Equatable, Hashable {
    /// Among the ledger's proposals, ratified or not. A new proposal may name
    /// it as its previous action.
    case pending
    /// Enacted. Only the last one enacted of its purpose may be a previous action.
    case enacted
    /// No longer among the ledger's proposals, and not enacted.
    case removed
}

/// A protocol version, for comparing one with the next.
public struct ProtocolVersionNumber: Sendable, Codable, Equatable, Hashable, CustomStringConvertible {
    public let major: UInt64
    public let minor: UInt64

    public init(major: UInt64, minor: UInt64) {
        self.major = major
        self.minor = minor
    }

    /// Whether a hard fork may take the chain from `self` to `next`: the next
    /// major version at minor 0, or the next minor version of this major.
    public func canBeFollowed(by next: ProtocolVersionNumber) -> Bool {
        let (nextMajor, majorOverflow) = major.addingReportingOverflow(1)
        let (nextMinor, minorOverflow) = minor.addingReportingOverflow(1)
        return (!majorOverflow && next.major == nextMajor && next.minor == 0)
            || (!minorOverflow && next.major == major && next.minor == nextMinor)
    }

    public var description: String { "\(major).\(minor)" }
}

/// The hash a proposal that changes parameters or spends the treasury must
/// name: the constitution's guardrails script.
public enum GuardrailsScript: Sendable, Codable, Equatable, Hashable {
    /// The constitution in force has no guardrails script.
    case none
    /// The hash of the constitution's guardrails script, in hex.
    case hash(String)
}

/// Chain-state context for a governance action.
public struct GovActionInputContext: Sendable, Codable, Equatable {
    /// Transaction hash (hex) of the proposal.
    public let transactionId: String
    /// Index within that transaction.
    public let govActionIndex: UInt16
    /// The type of governance action, or `nil` when the chain no longer holds
    /// the action's body — as for one enacted long ago — so its type is unknown.
    public let actionType: GovActionType?
    /// Whether the action can still be voted on: it is among the ledger's
    /// proposals, ratified or not, and its last epoch is not over.
    public let isActive: Bool
    /// Where the action is in its life, or `nil` when that is not known.
    public let state: GovActionState?
    /// Whether a parameter change sets a parameter of the security group, the
    /// ones stake pools vote on. `nil` for another action, or when the
    /// parameters it sets are not known.
    public let changesSecurityParameters: Bool?
    /// The protocol version a hard fork initiation proposes, if known.
    public let proposedProtocolVersion: ProtocolVersionNumber?

    public init(
        transactionId: String,
        govActionIndex: UInt16,
        actionType: GovActionType?,
        isActive: Bool,
        state: GovActionState? = nil,
        changesSecurityParameters: Bool? = nil,
        proposedProtocolVersion: ProtocolVersionNumber? = nil
    ) {
        self.transactionId = transactionId
        self.govActionIndex = govActionIndex
        self.actionType = actionType
        self.isActive = isActive
        self.state = state
        self.changesSecurityParameters = changesSecurityParameters
        self.proposedProtocolVersion = proposedProtocolVersion
    }
}

// MARK: - Committee Input Context

/// Chain-state context for a constitutional committee member.
public struct CommitteeInputContext: Sendable, Codable, Equatable {
    /// String representation of the committee member's cold credential.
    public let committeeColdCredential: String
    /// String representation of the authorized hot credential, or `nil`.
    public let committeeHotCredential: String?
    /// Whether the member has resigned.
    public let isResigned: Bool
    /// Whether the source of this context can tell a resignation; `nil` counts
    /// as `true`. Where it is `false`, ``isResigned`` says nothing.
    public let isResignationKnown: Bool?

    public init(
        committeeColdCredential: String,
        committeeHotCredential: String? = nil,
        isResigned: Bool = false,
        isResignationKnown: Bool? = nil
    ) {
        self.committeeColdCredential = committeeColdCredential
        self.committeeHotCredential = committeeHotCredential
        self.isResigned = isResigned
        self.isResignationKnown = isResignationKnown
    }
}
