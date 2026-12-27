import Foundation
import SwiftCardanoCore

/// Extra context that validation rules may need beyond the transaction itself.
///
/// Pass this when calling `Phase1Validator.validate` or individual rules.
/// All fields are optional — rules gracefully skip checks they can't perform
/// without the relevant context.
public struct ValidationContext: Sendable {
    /// Resolved UTxOs for the transaction's spending, collateral and reference
    /// inputs, each reference once: of two entries for one, the first counts.
    /// Without these, the balance is not checked.
    public let resolvedInputs: [UTxO]

    /// Inputs that were found on-chain but have already been consumed.
    /// Populated when the chain context returns `isSpent: true` for a UTxO lookup.
    public let spentInputRefs: [TransactionInput]

    /// Inputs that were looked up and are not in the chain's UTxO set. Each is
    /// an error, whatever else was resolved. An input that is in neither this
    /// nor ``resolvedInputs`` was not looked up.
    public let missingInputRefs: [TransactionInput]

    /// Current ledger slot, used by `ValidityIntervalRule`.
    /// If `nil`, the validity interval is not checked.
    public let currentSlot: UInt64?

    /// What tells how far ahead the ledger knows when a slot happens, used by
    /// `ValidityIntervalRule`. On mainnet it is known without being given.
    /// If `nil`, a warning says that the TTL of a transaction that runs a
    /// Plutus script was not checked against it.
    public let forecast: ForecastParameters?

    /// The network the transaction is intended for.
    /// If `nil`, the outputs are only checked against each other.
    public let network: NetworkId?

    // MARK: - Chain-state context (Batch 6)

    /// Stake / reward account state from the ledger.
    public let accountContexts: [AccountInputContext]

    /// Stake pool registration state from the ledger.
    public let poolContexts: [PoolInputContext]

    /// DRep registration state from the ledger.
    public let drepContexts: [DRepInputContext]

    /// Governance action state from the ledger.
    public let govActionContexts: [GovActionInputContext]

    /// Last enacted governance action per type.
    public let lastEnactedGovAction: [GovActionInputContext]

    /// Current constitutional committee members.
    public let currentCommitteeMembers: [CommitteeInputContext]

    /// Potential (proposed) constitutional committee members.
    public let potentialCommitteeMembers: [CommitteeInputContext]

    /// Treasury balance in lovelace, used for treasury value mismatch check.
    public let treasuryValue: UInt64?

    /// Current epoch, used by `RegistrationRule` for pool retirement bounds.
    public let currentEpoch: UInt64?

    /// The guardrails script of the constitution in force, or `nil` when it is
    /// not known. A proposal that has to name it is then not checked, and a
    /// warning says so.
    public let guardrailsScript: GuardrailsScript?

    /// The hashes (hex) of every VRF key a stake pool uses, or is about to use,
    /// or `nil` when they are not known. From protocol version 11 no two pools
    /// may share one.
    public let vrfKeysInUse: Set<String>?

    /// The transaction era. When set, rules skip era-inappropriate checks.
    /// If `nil`, the latest era the transaction's contents allow is used; see
    /// ``SwiftCardanoCore/Transaction/possibleEras``.
    public private(set) var era: Era?

    /// Chain-state lookups that failed while this context was built, each as
    /// what was looked up and why it failed. ``ChainLookupRule`` reports each
    /// failure, and a check that needed one is not made.
    public let lookupFailures: [String]

    /// What could not be looked up, so that its absence from a context says
    /// nothing. See ``isUnavailable(_:_:)``.
    private(set) var unavailable: Set<String> = []

    private let outputs: [InputReference: TransactionOutput]
    let accounts: KeyedContexts<AccountInputContext>
    let pools: KeyedContexts<PoolInputContext>
    let dreps: KeyedContexts<DRepInputContext>
    let currentCommitteeByCold: KeyedContexts<CommitteeInputContext>
    let potentialCommitteeByCold: KeyedContexts<CommitteeInputContext>
    let currentCommitteeByHot: KeyedContexts<CommitteeInputContext>
    let potentialCommitteeByHot: KeyedContexts<CommitteeInputContext>

    public init(
        resolvedInputs: [UTxO] = [],
        spentInputRefs: [TransactionInput] = [],
        currentSlot: UInt64? = nil,
        network: NetworkId? = nil,
        accountContexts: [AccountInputContext] = [],
        poolContexts: [PoolInputContext] = [],
        drepContexts: [DRepInputContext] = [],
        govActionContexts: [GovActionInputContext] = [],
        lastEnactedGovAction: [GovActionInputContext] = [],
        currentCommitteeMembers: [CommitteeInputContext] = [],
        potentialCommitteeMembers: [CommitteeInputContext] = [],
        treasuryValue: UInt64? = nil,
        currentEpoch: UInt64? = nil,
        era: Era? = nil,
        lookupFailures: [String] = [],
        missingInputRefs: [TransactionInput] = [],
        guardrailsScript: GuardrailsScript? = nil,
        vrfKeysInUse: Set<String>? = nil,
        forecast: ForecastParameters? = nil
    ) {
        var outputs: [InputReference: TransactionOutput] = [:]
        self.resolvedInputs = resolvedInputs.filter { utxo in
            let reference = InputReference(utxo.input)
            guard outputs[reference] == nil else { return false }
            outputs[reference] = utxo.output
            return true
        }
        self.outputs = outputs
        self.spentInputRefs = spentInputRefs
        self.missingInputRefs = missingInputRefs
        self.currentSlot = currentSlot
        self.forecast = forecast ?? (network == .mainnet ? .mainnet : nil)
        self.network = network
        self.accountContexts = accountContexts
        self.poolContexts = poolContexts
        self.drepContexts = drepContexts
        self.govActionContexts = govActionContexts
        self.lastEnactedGovAction = lastEnactedGovAction
        self.currentCommitteeMembers = currentCommitteeMembers
        self.potentialCommitteeMembers = potentialCommitteeMembers
        self.treasuryValue = treasuryValue
        self.currentEpoch = currentEpoch
        self.guardrailsScript = guardrailsScript
        self.vrfKeysInUse = vrfKeysInUse
        self.era = era
        self.lookupFailures = lookupFailures
        accounts = KeyedContexts(accountContexts) { $0.rewardAddress }
        pools = KeyedContexts(poolContexts) { $0.poolId }
        dreps = KeyedContexts(drepContexts) { $0.drepId }
        currentCommitteeByCold = KeyedContexts(currentCommitteeMembers) { $0.committeeColdCredential }
        potentialCommitteeByCold = KeyedContexts(potentialCommitteeMembers) { $0.committeeColdCredential }
        currentCommitteeByHot = KeyedContexts(currentCommitteeMembers) { $0.committeeHotCredential }
        potentialCommitteeByHot = KeyedContexts(potentialCommitteeMembers) { $0.committeeHotCredential }
    }

    /// This context with `era` in place of its era.
    public func with(era: Era?) -> ValidationContext {
        var context = self
        context.era = era
        return context
    }

    // MARK: - Resolved inputs

    /// The output an input refers to, when it was resolved.
    public func output(of input: TransactionInput) -> TransactionOutput? {
        outputs[InputReference(input)]
    }

    /// The inputs whose UTxO is not known.
    func unresolved(_ inputs: [TransactionInput]) -> [TransactionInput] {
        inputs.filter { output(of: $0) == nil }
    }

    // MARK: - What could not be looked up

    /// The kinds of thing a context is built from.
    enum Subject: String {
        case account, pool, drep, committeeCold, committeeHot, govAction
    }

    /// Whether looking up `key` failed. What it names may or may not exist.
    func isUnavailable(_ subject: Subject, _ key: String) -> Bool {
        unavailable.contains("\(subject.rawValue) \(key)")
    }

    /// This context with the things in `unavailable` marked as not looked up.
    func with(unavailable: [(subject: Subject, key: String)]) -> ValidationContext {
        var context = self
        for entry in unavailable { context.unavailable.insert("\(entry.subject.rawValue) \(entry.key)") }
        return context
    }

    // MARK: - Finder methods

    /// Look up account context by reward address, in bech32 or as the address
    /// bytes in hex. Either form finds a context stored in either form.
    public func findAccountContext(rewardAddress: String) -> AccountInputContext? {
        accountContexts.first { $0.rewardAddress == rewardAddress } ?? accounts.find(rewardAddress)
    }

    /// Look up the account a stake credential controls: the reward address
    /// whose staking part is that credential, in any network or form.
    public func findAccountContext(stakeCredential: StakeCredential) -> AccountInputContext? {
        accounts[RegistrationKey.of(stakeCredential)]
    }

    /// Look up pool context by pool key hash (hex) or bech32 pool id.
    public func findPoolContext(poolId: String) -> PoolInputContext? {
        poolContexts.first { $0.poolId == poolId } ?? pools.find(poolId)
    }

    /// Look up DRep context by DRep id: a CIP-105 or CIP-129 id, or the hash in
    /// hex. Any form finds a context stored in any form.
    public func findDRepContext(drepId: String) -> DRepInputContext? {
        drepContexts.first { $0.drepId == drepId } ?? dreps.find(drepId)
    }

    /// Look up DRep context by the DRep's credential.
    public func findDRepContext(credential: DRepCredential) -> DRepInputContext? {
        dreps[RegistrationKey.of(credential)]
    }

    /// Look up governance action context by tx hash + index.
    public func findGovActionContext(
        transactionId: String,
        govActionIndex: UInt16
    ) -> GovActionInputContext? {
        let id = transactionId.lowercased()
        return govActionContexts.first {
            $0.govActionIndex == govActionIndex && $0.transactionId.lowercased() == id
        }
    }

    /// Look up last enacted governance action by action type. The two actions
    /// that change the committee, no confidence and committee update, follow
    /// one another, so either finds the last one enacted of the two.
    public func findLastEnactedGovAction(
        actionType: GovActionType
    ) -> GovActionInputContext? {
        lastEnactedGovAction.first { $0.actionType == actionType }
            ?? lastEnactedGovAction.first {
                actionType.purpose != nil && $0.actionType?.purpose == actionType.purpose
            }
    }

    /// Look up current committee member by cold credential, in any form.
    public func findCurrentCommitteeMember(
        coldCredential: String
    ) -> CommitteeInputContext? {
        currentCommitteeMembers.first { $0.committeeColdCredential == coldCredential }
            ?? currentCommitteeByCold.find(coldCredential)
    }

    /// Look up potential committee member by cold credential, in any form.
    public func findPotentialCommitteeMember(
        coldCredential: String
    ) -> CommitteeInputContext? {
        potentialCommitteeMembers.first { $0.committeeColdCredential == coldCredential }
            ?? potentialCommitteeByCold.find(coldCredential)
    }

    /// Look up current committee member by hot credential, in any form.
    public func findCurrentCommitteeMemberByHot(
        hotCredential: String
    ) -> CommitteeInputContext? {
        currentCommitteeMembers.first { $0.committeeHotCredential == hotCredential }
            ?? currentCommitteeByHot.find(hotCredential)
    }

    /// Look up potential committee member by hot credential, in any form.
    public func findPotentialCommitteeMemberByHot(
        hotCredential: String
    ) -> CommitteeInputContext? {
        potentialCommitteeMembers.first { $0.committeeHotCredential == hotCredential }
            ?? potentialCommitteeByHot.find(hotCredential)
    }
}

/// An input by what identifies it.
struct InputReference: Hashable, Sendable {
    let transactionId: Data
    let index: UInt16

    init(_ input: TransactionInput) {
        transactionId = input.transactionId.payload
        index = input.index
    }
}

/// What an action changes, for the actions that name the one before them.
enum GovActionPurpose: Hashable, Sendable {
    case parameters, hardFork, committee, constitution
}

extension GovActionType {
    /// The purpose whose last enacted action this one follows, or `nil` for an
    /// action that names no previous one. No confidence and committee update
    /// share one.
    var purpose: GovActionPurpose? {
        switch self {
        case .parameterChange: .parameters
        case .hardForkInitiation: .hardFork
        case .noConfidence, .updateCommittee: .committee
        case .newConstitution: .constitution
        case .treasuryWithdrawals, .info: nil
        }
    }
}
