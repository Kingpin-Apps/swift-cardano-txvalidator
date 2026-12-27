import Foundation
import SwiftCardanoCore

/// Whom a certificate is about, for the chain state it needs.
extension Certificate {
    var stakeCredential: StakeCredential? {
        switch self {
        case .stakeRegistration(let c): c.stakeCredential
        case .stakeDeregistration(let c): c.stakeCredential
        case .stakeDelegation(let c): c.stakeCredential
        case .register(let c): c.stakeCredential
        case .unregister(let c): c.stakeCredential
        case .voteDelegate(let c): c.stakeCredential
        case .stakeVoteDelegate(let c): c.stakeCredential
        case .stakeRegisterDelegate(let c): c.stakeCredential
        case .voteRegisterDelegate(let c): c.stakeCredential
        case .stakeVoteRegisterDelegate(let c): c.stakeCredential
        case .poolRegistration, .poolRetirement, .genesisKeyDelegation, .moveInstantaneousRewards,
            .authCommitteeHot, .resignCommitteeCold, .registerDRep, .unRegisterDRep, .updateDRep:
            nil
        }
    }

    var stakePool: PoolKeyHash? {
        switch self {
        case .stakeDelegation(let c): c.poolKeyHash
        case .stakeVoteDelegate(let c): c.poolKeyHash
        case .stakeRegisterDelegate(let c): c.poolKeyHash
        case .stakeVoteRegisterDelegate(let c): c.poolKeyHash
        case .poolRegistration(let c): c.poolParams.poolOperator
        case .poolRetirement(let c): c.poolKeyHash
        default: nil
        }
    }

    /// The DRep that registers, retires, changes or is delegated to. Abstain
    /// and no confidence are no DReps.
    var drepCredential: DRepCredential? {
        switch self {
        case .registerDRep(let c): c.drepCredential
        case .unRegisterDRep(let c): c.drepCredential
        case .updateDRep(let c): c.drepCredential
        case .voteDelegate(let c): try? c.drep.credential.toDRepCredential()
        case .stakeVoteDelegate(let c): try? c.drep.credential.toDRepCredential()
        case .voteRegisterDelegate(let c): try? c.drep.credential.toDRepCredential()
        case .stakeVoteRegisterDelegate(let c): try? c.drep.credential.toDRepCredential()
        default: nil
        }
    }

    var committeeCold: CommitteeColdCredential? {
        switch self {
        case .authCommitteeHot(let c): c.committeeColdCredential
        case .resignCommitteeCold(let c): c.committeeColdCredential
        default: nil
        }
    }
}

/// Everyone a transaction names whose chain state its validation needs, each
/// once and in the order it names them.
struct TransactionSubjects {
    var accounts: [RewardAccount] = []
    var pools: [PoolKeyHash] = []
    var dreps: [DRepCredential] = []
    var committeeCold: [CommitteeColdCredential] = []
    /// The hot credentials that vote.
    var committeeHotVoters: [CommitteeHotCredential] = []
    /// The actions voted on.
    var votedActions: [GovActionID] = []
    /// The actions that proposals name as the ones before them.
    var previousActions: [GovActionID] = []

    /// - Parameter network: The network of the accounts that certificates name
    ///   by credential alone.
    init(_ body: TransactionBody, network: NetworkId) {
        var seen = Set<String>()
        func isNew(_ kind: String, _ key: String) -> Bool { seen.insert("\(kind) \(key)").inserted }

        func add(account: RewardAccount) {
            // SignatureRule reports what is no reward account.
            guard let key = RegistrationKey.of(rewardAccount: account), isNew("account", key) else { return }
            accounts.append(account)
        }
        func add(pool: PoolKeyHash) {
            if isNew("pool", RegistrationKey.of(pool)) { pools.append(pool) }
        }
        func add(drep: DRepCredential) {
            if isNew("drep", RegistrationKey.of(drep)) { dreps.append(drep) }
        }

        for account in DetailViews.orderedAccounts(body.withdrawals) { add(account: account) }
        for certificate in body.certificates?.asList ?? [] {
            if let credential = certificate.stakeCredential {
                add(account: Self.account(of: credential, network: network))
            }
            certificate.stakePool.map(add(pool:))
            certificate.drepCredential.map(add(drep:))
            if let cold = certificate.committeeCold, isNew("cold", RegistrationKey.of(cold)) {
                committeeCold.append(cold)
            }
        }

        for (voter, action, _) in body.votingProcedures?.allVotes ?? [] {
            switch voter.credential {
            case .constitutionalCommitteeHotKeyhash(let hash):
                let hot = CommitteeHotCredential(credential: .verificationKeyHash(VerificationKeyHash(payload: hash.payload)))
                if isNew("hot", RegistrationKey.of(hot)) { committeeHotVoters.append(hot) }
            case .constitutionalCommitteeHotScriptHash(let hash):
                let hot = CommitteeHotCredential(credential: .scriptHash(ScriptHash(payload: hash.payload)))
                if isNew("hot", RegistrationKey.of(hot)) { committeeHotVoters.append(hot) }
            case .drepKeyhash(let hash):
                add(drep: DRepCredential(credential: .verificationKeyHash(VerificationKeyHash(payload: hash.payload))))
            case .drepScriptHash(let hash):
                add(drep: DRepCredential(credential: .scriptHash(ScriptHash(payload: hash.payload))))
            case .stakePoolKeyhash(let hash):
                add(pool: PoolKeyHash(payload: hash.payload))
            }
            if isNew("vote", RegistrationKey.of(action)) { votedActions.append(action) }
        }

        for proposal in body.proposalProcedures?.elementsOrdered ?? [] {
            add(account: proposal.rewardAccount)
            if case .treasuryWithdrawalsAction(let action) = proposal.govAction {
                for account in action.withdrawals.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                    add(account: account)
                }
            }
            if let previous = proposal.govAction.previousAction, isNew("previous", RegistrationKey.of(previous)) {
                previousActions.append(previous)
            }
        }
    }

    /// The reward account of a stake credential.
    static func account(of credential: StakeCredential, network: NetworkId) -> RewardAccount {
        let header: UInt8
        let hash: Data
        switch credential.credential {
        case .verificationKeyHash(let key): (header, hash) = (0xe0, key.payload)
        case .scriptHash(let script): (header, hash) = (0xf0, script.payload)
        }
        return Data([header | (network == .mainnet ? 1 : 0)]) + hash
    }

    /// The network a transaction is written for, as far as it says: its own
    /// `network_id`, an account it withdraws from, or its first output.
    static func network(of body: TransactionBody) -> NetworkId {
        if let id = body.networkId { return id == 1 ? .mainnet : .testnet }
        if let account = body.withdrawals?.data.keys.first(where: Utils.isRewardAccount) {
            return account[account.startIndex] & 1 == 1 ? .mainnet : .testnet
        }
        return body.outputs.first?.address.network ?? .mainnet
    }
}

extension RegistrationKey {
    static func of(_ action: GovActionID) -> String {
        "\(action.transactionID.payload.toHex)#\(action.govActionIndex)"
    }
}

extension GovAction {
    var type: GovActionType {
        switch self {
        case .parameterChangeAction: .parameterChange
        case .hardForkInitiationAction: .hardForkInitiation
        case .treasuryWithdrawalsAction: .treasuryWithdrawals
        case .noConfidence: .noConfidence
        case .updateCommittee: .updateCommittee
        case .newConstitution: .newConstitution
        case .infoAction: .info
        }
    }

    /// The action this one says it follows.
    var previousAction: GovActionID? {
        switch self {
        case .parameterChangeAction(let a): a.id
        case .hardForkInitiationAction(let a): a.id
        case .noConfidence(let a): a.id
        case .updateCommittee(let a): a.id
        case .newConstitution(let a): a.id
        case .treasuryWithdrawalsAction, .infoAction: nil
        }
    }

    /// Whether a parameter change sets a parameter of the ledger's security
    /// group, or `nil` for another action.
    var changesSecurityParameters: Bool? {
        guard case .parameterChangeAction(let action) = self else { return nil }
        let update = action.protocolParamUpdate
        return update.maxBlockBodySize != nil || update.maxTransactionSize != nil || update.maxBlockHeaderSize != nil
            || update.maxValueSize != nil || update.maxBlockExUnits != nil || update.minFeeA != nil
            || update.minFeeB != nil || update.adaPerUtxoByte != nil || update.governanceActionDeposit != nil
            || update.minFeeRefScriptCoinsPerByte != nil
    }
}

extension ProtocolVersionNumber {
    /// `nil` when a part is missing or negative.
    init?(_ version: ProtocolVersion) {
        guard let major = version.major.flatMap({ UInt64(exactly: $0) }),
            let minor = version.minor.flatMap({ UInt64(exactly: $0) })
        else { return nil }
        self.init(major: major, minor: minor)
    }
}
