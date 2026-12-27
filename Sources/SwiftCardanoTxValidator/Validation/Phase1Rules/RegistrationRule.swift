import Foundation
import SwiftCardanoCore

/// Validates certificates against the state they are applied to.
///
/// The ledger applies certificates one after another, so each is judged by the
/// chain state in the context as the certificates before it leave it. Rewards
/// that the transaction withdraws are gone before the first.
///
/// What needs only the transaction and the parameters — a pool's cost, the length
/// of its metadata hash, the epoch it retires in — is checked always. The rest needs
/// `accountContexts`, `poolContexts`, `drepContexts` and the committee members on
/// `ValidationContext`, and is skipped when it holds none of them.
public struct RegistrationRule: ValidationRule {
    public let name = "registration"

    public init() {}

    public func validate(
        transaction: Transaction,
        context: ValidationContext,
        protocolParams: ProtocolParameters
    ) throws -> [ValidationError] {
        let body = transaction.transactionBody
        guard let certificates = body.certificates?.asList else { return [] }

        let era = context.era ?? .conway
        var state = CertificateState(
            context: context, protocolParams: protocolParams, withdrawals: body.withdrawals)
        var issues: [ValidationError] = []
        for (i, certificate) in certificates.enumerated() {
            var check = CertificateCheck(
                state: state, context: context, protocolParams: protocolParams, era: era,
                fieldPath: "transaction_body.certificates[\(i)]")
            check.run(certificate)
            issues += check.issues
            state.apply(certificate)
        }
        return issues
    }
}

// MARK: - One certificate

private struct CertificateCheck {
    let state: CertificateState
    let context: ValidationContext
    let protocolParams: ProtocolParameters
    let era: Era
    let fieldPath: String
    var issues: [ValidationError] = []

    mutating func run(_ certificate: Certificate) {
        switch certificate {
        case .stakeRegistration(let c):
            registerAccount(c.stakeCredential)
        case .stakeDeregistration(let c):
            deregisterAccount(c.stakeCredential)
        case .stakeDelegation(let c):
            requireAccount(c.stakeCredential)
            requirePool(c.poolKeyHash)
        case .poolRegistration(let c):
            registerPool(c.poolParams)
        case .poolRetirement(let c):
            retirePool(c.poolKeyHash, at: UInt64(c.epoch))
        case .genesisKeyDelegation, .moveInstantaneousRewards:
            break
        default:
            // The rest came with Conway.
            if era >= .conway { runConway(certificate) }
        }
    }

    private mutating func runConway(_ certificate: Certificate) {
        switch certificate {
        case .register(let c):
            registerAccount(c.stakeCredential)
        case .unregister(let c):
            deregisterAccount(c.stakeCredential)
        case .voteDelegate(let c):
            requireAccount(c.stakeCredential)
            requireDelegatee(c.drep)
        case .stakeVoteDelegate(let c):
            requireAccount(c.stakeCredential)
            requirePool(c.poolKeyHash)
            requireDelegatee(c.drep)
        case .stakeRegisterDelegate(let c):
            registerAccount(c.stakeCredential)
            requirePool(c.poolKeyHash)
        case .voteRegisterDelegate(let c):
            registerAccount(c.stakeCredential)
            requireDelegatee(c.drep)
        case .stakeVoteRegisterDelegate(let c):
            registerAccount(c.stakeCredential)
            requirePool(c.poolKeyHash)
            requireDelegatee(c.drep)
        case .registerDRep(let c):
            registerDRep(c.drepCredential)
        case .unRegisterDRep(let c):
            requireDRep(RegistrationKey.of(c.drepCredential), to: "be deregistered")
        case .updateDRep(let c):
            requireDRep(RegistrationKey.of(c.drepCredential), to: "be updated")
        case .authCommitteeHot(let c):
            authorizeHot(c.committeeHotCredential, cold: c.committeeColdCredential)
        case .resignCommitteeCold(let c):
            resign(c.committeeColdCredential)
        case .stakeRegistration, .stakeDeregistration, .stakeDelegation, .poolRegistration, .poolRetirement,
            .genesisKeyDelegation, .moveInstantaneousRewards:
            break
        }
    }

    private mutating func report(
        _ kind: ValidationError.Kind, _ message: String, hint: String? = nil, isWarning: Bool = false
    ) {
        issues.append(ValidationError(
            kind: kind, fieldPath: fieldPath, message: message, hint: hint, isWarning: isWarning))
    }

    /// Says that a registration is not known, unless it is known why: a failed
    /// lookup has its own report, and a context with no registrations at all
    /// asks for none of these checks.
    private mutating func reportUnknown(_ what: String, _ subject: ValidationContext.Subject, _ key: String) {
        guard context.hasRegistrations, !context.isUnavailable(subject, key) else { return }
        report(
            .cannotCheckCertificate,
            "Whether \(what) is registered was not checked: the context does not say.",
            hint: "Supply its chain state in the validation context.", isWarning: true)
    }

    // MARK: Accounts

    private mutating func registerAccount(_ credential: StakeCredential) {
        let id = RegistrationKey.of(credential)
        switch state.account(id) {
        case .registered where state.registeredAccountHere(id):
            report(.duplicateRegistrationInTx, "Stake credential \(id) registered more than once in this transaction.")
        case .registered:
            report(.stakeAlreadyRegistered, "Stake credential \(id) is already registered.")
        case .unregistered, .absent:
            break
        case .unknown:
            reportUnknown("stake credential \(id)", .account, id)
        }
    }

    private mutating func deregisterAccount(_ credential: StakeCredential) {
        let id = RegistrationKey.of(credential)
        requireAccount(credential)
        if state.account(id) == .registered, let balance = state.balance(id), balance > 0 {
            report(
                .stakeNonZeroAccountBalance,
                "Cannot deregister stake credential \(id): reward account has \(balance) lovelace remaining.",
                hint: "Withdraw all rewards in this transaction or before it.")
        }
    }

    private mutating func requireAccount(_ credential: StakeCredential) {
        let id = RegistrationKey.of(credential)
        switch state.account(id) {
        case .registered: break
        case .unregistered, .absent:
            report(
                .stakeNotRegistered, "Stake credential \(id) is not registered.",
                hint: "It has to be registered on-chain, or by a certificate before this one.")
        case .unknown:
            reportUnknown("stake credential \(id)", .account, id)
        }
    }

    // MARK: Pools

    private mutating func requirePool(_ pool: PoolKeyHash) {
        let id = RegistrationKey.of(pool)
        switch state.pool(id) {
        case .registered: break
        case .unregistered, .absent:
            report(.stakePoolNotRegistered, "Pool \(pool.payload.toHex) is not registered.")
        case .unknown:
            reportUnknown("pool \(pool.payload.toHex)", .pool, id)
        }
    }

    private mutating func registerPool(_ pool: PoolParams) {
        let id = RegistrationKey.of(pool.poolOperator)
        let name = pool.poolOperator.payload.toHex

        // minPoolCost came with Alonzo
        if era >= .alonzo && pool.cost < protocolParams.minPoolCost {
            report(
                .stakePoolCostTooLow, "Pool cost \(pool.cost) is below minimum \(protocolParams.minPoolCost).",
                hint: "Set pool cost to at least \(protocolParams.minPoolCost) lovelace.")
        }
        if protocolParams.protocolVersion.major > 4,
            let hash = pool.poolMetadata?.poolMetadataHash?.payload, hash.count > PoolMetadataHash.maxSize {
            report(
                .poolMetadataHashTooBig,
                "The metadata hash of pool \(name) is \(hash.count) bytes, over the \(PoolMetadataHash.maxSize) allowed.",
                hint: "Use the Blake2b-256 hash of the metadata file.")
        }
        if protocolParams.refusesSharedVRFKeys {
            let vrf = pool.vrfKeyHash.payload.toHex
            switch state.use(ofVRFKey: vrf, by: id) {
            case .free, .own: break
            case .taken:
                report(
                    .vrfKeyAlreadyRegistered, "VRF key \(vrf) of pool \(name) is already in use.",
                    hint: "Generate a VRF key for this pool alone.")
            case .unknown:
                report(
                    .cannotCheckCertificate,
                    "Whether VRF key \(vrf) of pool \(name) is already in use was not checked: "
                        + "the keys in use are not known.",
                    hint: "Supply vrfKeysInUse in the validation context.", isWarning: true)
            }
        }

        // The ledger takes a second registration as an update of the first.
        if state.registeredPools.contains(id) {
            report(
                .duplicateRegistrationInTx, "Pool \(name) registered more than once in this transaction.",
                isWarning: true)
        }
        if context.pools[id]?.isRegistered == true, !state.retiredPools.contains(id) {
            report(
                .poolAlreadyRegistered,
                "Pool \(name) is already registered (this is a re-registration/update).", isWarning: true)
        }
    }

    private mutating func retirePool(_ pool: PoolKeyHash, at epoch: UInt64) {
        requirePool(pool)
        guard let current = context.currentEpoch else { return }
        let (sum, overflow) = current.addingReportingOverflow(UInt64(protocolParams.poolRetireMaxEpoch))
        let last = overflow ? UInt64.max : sum
        if epoch <= current || epoch > last {
            report(
                .wrongRetirementEpoch,
                "Pool retirement epoch \(epoch) is outside the valid range: after the current epoch "
                    + "\(current) and at most \(last).",
                hint: "Set a retirement epoch after \(current) and at most \(last).")
        }
    }

    // MARK: DReps

    private mutating func registerDRep(_ credential: DRepCredential) {
        let id = RegistrationKey.of(credential)
        switch state.drep(id) {
        case .registered where state.registeredDRepHere(id):
            report(.duplicateRegistrationInTx, "DRep \(id) registered more than once in this transaction.")
        case .registered:
            report(.drepAlreadyRegistered, "DRep \(id) is already registered.")
        case .unregistered, .absent:
            break
        case .unknown:
            reportUnknown("DRep \(id)", .drep, id)
        }
    }

    private mutating func requireDRep(_ id: String, to purpose: String, isWarning: Bool = false) {
        switch state.drep(id) {
        case .registered: break
        case .unregistered, .absent:
            report(.drepNotRegistered, "DRep \(id) is not registered, so it cannot \(purpose).", isWarning: isWarning)
        case .unknown:
            reportUnknown("DRep \(id)", .drep, id)
        }
    }

    /// Votes can be delegated to anyone in the bootstrap phase.
    private mutating func requireDelegatee(_ drep: DRep) {
        guard let id = RegistrationKey.of(drep) else { return }
        requireDRep(id, to: "be delegated to", isWarning: protocolParams.isBootstrapPhase)
    }

    // MARK: Committee

    private mutating func authorizeHot(_ hot: CommitteeHotCredential, cold: CommitteeColdCredential) {
        let id = RegistrationKey.of(cold)
        if state.hasAuthorized(cold: id) {
            report(
                .duplicateCommitteeHotRegistrationInTx,
                "Committee member \(cold) authorized a hot credential more than once in this transaction; "
                    + "\(hot) replaces the one before.",
                isWarning: true)
        } else if let member = member(id), member.committeeHotCredential != nil, !member.isResigned {
            report(
                .committeeAlreadyAuthorized,
                "Committee member \(cold) already has an authorized hot credential on-chain.", isWarning: true)
        }
        if state.hasResigned(cold: id) {
            report(.committeeHasPreviouslyResigned, "Committee member \(cold) has resigned in this transaction.")
        }
        requireMember(cold)
    }

    private mutating func resign(_ cold: CommitteeColdCredential) {
        if state.hasResigned(cold: RegistrationKey.of(cold)) {
            report(
                .duplicateCommitteeColdResignationInTx,
                "Committee cold credential \(cold) resigned more than once in this transaction.")
        }
        requireMember(cold)
    }

    private func member(_ id: String) -> CommitteeInputContext? {
        context.currentCommitteeByCold[id] ?? context.potentialCommitteeByCold[id]
    }

    private mutating func requireMember(_ cold: CommitteeColdCredential) {
        let id = RegistrationKey.of(cold)
        let member = member(id)
        if member?.isResigned == true {
            report(.committeeHasPreviouslyResigned, "Committee member \(cold) has previously resigned.")
        } else if member != nil, member?.isResignationKnown == false {
            report(
                .cannotCheckCertificate,
                "Whether committee member \(cold) has resigned was not checked: the chain backend does not tell.",
                isWarning: true)
        }
        if context.isUnavailable(.committeeCold, id) {
            // Its lookup failed, or did not tell whether it is a member.
            if member != nil {
                report(
                    .cannotCheckCertificate,
                    "Whether \(cold) is a member of the committee, or proposed as one, was not checked: "
                        + "the chain backend does not tell.",
                    isWarning: true)
            }
        } else if member == nil, context.hasRegistrations {
            if context.currentCommitteeMembers.isEmpty && context.potentialCommitteeMembers.isEmpty {
                report(
                    .cannotCheckCertificate,
                    "Whether \(cold) is a member of the committee was not checked: the context names no members.",
                    hint: "Supply the committee members in the validation context.", isWarning: true)
            } else {
                report(.committeeIsUnknown, "Unknown committee cold credential: \(cold).")
            }
        }
    }
}
