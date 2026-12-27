import Foundation
import SwiftCardanoCore

// MARK: - NecessaryData

/// The complete set of chain state that a caller must fetch before running full validation.
///
/// Call `TxValidator.necessaryData(cborHex:)` to obtain this from a raw transaction.
/// Use the returned values to populate `ValidationContext` fields before calling `validate()`.
public struct NecessaryData: Sendable, Codable {

    /// All UTxOs the transaction references (spending inputs + collateral + reference inputs).
    /// Fetch these from the ledger before validation.
    public let inputs: [TransactionInputRef]

    /// Reward addresses, in bech32, of the accounts the transaction withdraws from, names in
    /// certificates, returns proposal deposits to or pays from the treasury, each once.
    /// Fetch registration, deposit, balance and DRep delegation for each.
    public let rewardAccounts: [String]

    /// Pool key hashes (hex) named in certificates or voting.
    /// Fetch pool registration state for each.
    public let stakePools: [String]

    /// DRep ids, in bech32, of the DReps named in certificates or voting.
    /// Fetch DRep registration state for each.
    public let dReps: [String]

    /// Governance action IDs that this transaction votes on or references as previous actions.
    /// Fetch governance action state for each.
    public let govActionIds: [GovActionIdRef]

    /// Governance action types for which the last enacted action must be fetched.
    /// Populate `ValidationContext.lastEnactedGovAction` with one entry per type. No confidence and
    /// committee update share one: the last enacted of either.
    public let lastEnactedGovActionTypes: [GovActionType]

    public init(
        inputs: [TransactionInputRef],
        rewardAccounts: [String],
        stakePools: [String],
        dReps: [String],
        govActionIds: [GovActionIdRef],
        lastEnactedGovActionTypes: [GovActionType] = [],
        committeeMembersCold: [String],
        committeeMembersHot: [String]
    ) {
        self.inputs = inputs
        self.rewardAccounts = rewardAccounts
        self.stakePools = stakePools
        self.dReps = dReps
        self.govActionIds = govActionIds
        self.lastEnactedGovActionTypes = lastEnactedGovActionTypes
        self.committeeMembersCold = committeeMembersCold
        self.committeeMembersHot = committeeMembersHot
    }

    /// Committee cold credentials referenced by `authCommitteeHot` / `resignCommitteeCold` certs.
    /// Fetch committee member state for each.
    public let committeeMembersCold: [String]

    /// Committee hot credentials authorized by `authCommitteeHot` certs or voting.
    /// Fetch committee member state for each.
    public let committeeMembersHot: [String]
}

// MARK: - TransactionInputRef

/// A lightweight, serialisable reference to a UTxO.
public struct TransactionInputRef: Sendable, Codable, Equatable, Hashable {
    /// Transaction hash (hex).
    public let transactionId: String
    /// Output index within the transaction.
    public let index: UInt16

    public init(transactionId: String, index: UInt16) {
        self.transactionId = transactionId
        self.index = index
    }
}

// MARK: - GovActionIdRef

/// A lightweight, serialisable governance action identifier.
public struct GovActionIdRef: Sendable, Codable, Equatable, Hashable {
    /// Transaction hash of the proposal (hex).
    public let transactionId: String
    /// Index within that transaction.
    public let govActionIndex: UInt16

    public init(transactionId: String, govActionIndex: UInt16) {
        self.transactionId = transactionId
        self.govActionIndex = govActionIndex
    }
}

// MARK: - NecessaryData builder

extension NecessaryData {
    /// Build `NecessaryData` by inspecting the transaction body.
    ///
    /// No chain state is required; the data is derived purely from the tx structure.
    ///
    /// - Parameter network: The network of the stake addresses that certificates
    ///   name by credential alone. Without one it is read off the transaction.
    static func from(_ transaction: Transaction, network: NetworkId? = nil) -> NecessaryData {
        let body = transaction.transactionBody
        let subjects = TransactionSubjects(body, network: network ?? TransactionSubjects.network(of: body))

        func unique<T: Hashable>(_ values: [T]) -> [T] {
            var seen = Set<T>()
            return values.filter { seen.insert($0).inserted }
        }
        func reference(_ id: GovActionID) -> GovActionIdRef {
            GovActionIdRef(transactionId: id.transactionID.payload.toHex, govActionIndex: id.govActionIndex)
        }

        let inputs = body.inputs.asArray + (body.collateral?.asList ?? []) + (body.referenceInputs?.asList ?? [])
        let hotCredentials = (body.certificates?.asList ?? []).compactMap { certificate -> CommitteeHotCredential? in
            if case .authCommitteeHot(let c) = certificate { return c.committeeHotCredential }
            return nil
        } + subjects.committeeHotVoters

        return NecessaryData(
            inputs: unique(inputs.map {
                TransactionInputRef(transactionId: $0.transactionId.payload.toHex, index: $0.index)
            }),
            rewardAccounts: subjects.accounts.map {
                (try? Address(from: .bytes($0)).toBech32()) ?? $0.toHex
            },
            stakePools: subjects.pools.map(\.payload.toHex),
            dReps: subjects.dreps.map {
                (try? DRep(credential: DRepType(from: $0)).id()) ?? RegistrationKey.of($0)
            },
            govActionIds: unique((subjects.votedActions + subjects.previousActions).map(reference)),
            lastEnactedGovActionTypes: unique(
                (body.proposalProcedures?.elementsOrdered ?? []).map(\.govAction.type)),
            committeeMembersCold: subjects.committeeCold.map { "\($0)" },
            committeeMembersHot: unique(hotCredentials.map { "\($0)" })
        )
    }
}
