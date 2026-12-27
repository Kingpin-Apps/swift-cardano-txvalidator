import Foundation
import SwiftCardanoCore

/// Who is registered, and with what, as the ledger has it while it applies a
/// transaction's certificates one after another.
///
/// It starts as the chain state the context holds. Rules that judge a
/// certificate read it before that certificate is applied; those that judge
/// votes and proposals read it after all of them, as the ledger does.
struct CertificateState {
    /// What is known of a credential's registration.
    enum Status {
        case registered, unregistered
        /// The context holds this kind of thing, and not this one.
        case absent
        /// The context holds nothing of this kind, or the lookup failed.
        case unknown
    }

    /// A deposit held by an account or a DRep.
    enum Deposit: Equatable {
        case paid(Coin)
        /// The chain state does not say what was paid.
        case unknown
    }

    private let context: ValidationContext
    private let accountDeposit: Coin
    private let drepDeposit: Coin

    /// What certificates applied so far have changed. A deposit is there for
    /// something registered, and `nil` for something deregistered.
    private var accounts: [String: Coin?] = [:]
    private var dreps: [String: Coin?] = [:]
    private(set) var registeredPools = Set<String>()
    private(set) var retiredPools = Set<String>()
    /// The hot key (or `nil` once resigned) by cold key.
    private var committee: [String: String?] = [:]

    /// Accounts whose rewards the transaction withdraws, which happens before
    /// its certificates.
    private let drained: Set<String>

    /// VRF keys: who uses which now, and from the next epoch.
    private var currentVRFKeys: [String: String] = [:]
    private var futureVRFKeys: [String: String] = [:]
    private var addedVRFKeys = Set<String>()

    init(context: ValidationContext, protocolParams: ProtocolParameters, withdrawals: Withdrawals? = nil) {
        self.context = context
        accountDeposit = Coin(protocolParams.stakeAddressDeposit)
        drepDeposit = Coin(protocolParams.dRepDeposit)
        drained = Set((withdrawals.map { Array($0.data.keys) } ?? []).compactMap { RegistrationKey.of(rewardAccount: $0) })
    }

    /// The state after all of a transaction's certificates.
    static func after(
        _ body: TransactionBody, context: ValidationContext, protocolParams: ProtocolParameters
    ) -> CertificateState {
        var state = CertificateState(context: context, protocolParams: protocolParams, withdrawals: body.withdrawals)
        for certificate in body.certificates?.asList ?? [] { state.apply(certificate) }
        return state
    }

    // MARK: - Reading

    func account(_ key: String) -> Status {
        if let changed = accounts[key] { return changed == nil ? .unregistered : .registered }
        return status(
            context.accounts[key].map(\.isRegistered), .account, key, isSupplied: !context.accountContexts.isEmpty)
    }

    func pool(_ key: String) -> Status {
        // A retirement only takes effect in a later epoch.
        if registeredPools.contains(key) { return .registered }
        return status(context.pools[key].map(\.isRegistered), .pool, key, isSupplied: !context.poolContexts.isEmpty)
    }

    func drep(_ key: String) -> Status {
        if let changed = dreps[key] { return changed == nil ? .unregistered : .registered }
        return status(context.dreps[key].map(\.isRegistered), .drep, key, isSupplied: !context.drepContexts.isEmpty)
    }

    /// Whether a hot key is authorized by a member who has not resigned.
    func committeeHot(_ key: String) -> Status {
        if members(withHot: key).isEmpty == false { return .registered }
        if committee.values.contains(key) { return .registered }
        let isSupplied = !context.currentCommitteeMembers.isEmpty || !context.potentialCommitteeMembers.isEmpty
        return status(nil, .committeeHot, key, isSupplied: isSupplied)
    }

    /// Whether a hot key is of a member of the committee in force, or `nil`
    /// when the context does not hold that committee.
    func isElected(hot key: String) -> Bool? {
        let holders = members(withHot: key)
        let authorizedHere = committee.filter { $0.value == key }.keys
        if holders.contains(where: \.isCurrent)
            || authorizedHere.contains(where: { context.currentCommitteeByCold[$0] != nil }) { return true }
        if !holders.isEmpty || !context.currentCommitteeMembers.isEmpty
            || authorizedHere.contains(where: { context.potentialCommitteeByCold[$0] != nil }) { return false }
        return nil
    }

    /// Whether a member with this cold key resigned in this transaction.
    func hasResigned(cold key: String) -> Bool {
        if let changed = committee[key] { return changed == nil }
        return false
    }

    func hasAuthorized(cold key: String) -> Bool { (committee[key] ?? nil) != nil }

    /// What the registered account paid.
    func accountDeposit(_ key: String) -> Deposit {
        if let changed = accounts[key] { return changed.map(Deposit.paid) ?? .unknown }
        return context.accounts[key]?.payedDeposit.map(Deposit.paid) ?? .unknown
    }

    /// What the registered DRep paid.
    func drepDeposit(_ key: String) -> Deposit {
        if let changed = dreps[key] { return changed.map(Deposit.paid) ?? .unknown }
        return context.dreps[key]?.payedDeposit.map(Deposit.paid) ?? .unknown
    }

    /// Whether this transaction registered the account and has not
    /// deregistered it since.
    func registeredAccountHere(_ key: String) -> Bool { (accounts[key] ?? nil) != nil }
    func registeredDRepHere(_ key: String) -> Bool { (dreps[key] ?? nil) != nil }

    /// The rewards left on an account, if known.
    func balance(_ key: String) -> Coin? {
        if accounts[key] != nil || drained.contains(key) { return 0 }
        return context.accounts[key]?.balance
    }

    // MARK: VRF keys

    enum VRFUse {
        case free, own, taken
        /// Not used in this transaction; the context does not say whether it
        /// is on the chain.
        case unknown
    }

    func use(ofVRFKey vrf: String, by pool: String) -> VRFUse {
        if self.pool(pool) == .registered, currentVRFKey(of: pool) == vrf { return .own }
        if addedVRFKeys.contains(vrf) { return .taken }
        guard let inUse = context.vrfKeysInUse else { return .unknown }
        return inUse.contains(where: { $0.lowercased() == vrf }) ? .taken : .free
    }

    private func currentVRFKey(of pool: String) -> String? {
        currentVRFKeys[pool] ?? context.pools[pool]?.vrfKeyHash?.lowercased()
    }

    // MARK: - Applying

    mutating func apply(_ certificate: Certificate) {
        switch certificate {
        case .stakeRegistration(let c): accounts[RegistrationKey.of(c.stakeCredential)] = .some(accountDeposit)
        case .register(let c): accounts[RegistrationKey.of(c.stakeCredential)] = .some(accountDeposit)
        case .stakeRegisterDelegate(let c): accounts[RegistrationKey.of(c.stakeCredential)] = .some(accountDeposit)
        case .voteRegisterDelegate(let c): accounts[RegistrationKey.of(c.stakeCredential)] = .some(accountDeposit)
        case .stakeVoteRegisterDelegate(let c): accounts[RegistrationKey.of(c.stakeCredential)] = .some(accountDeposit)
        case .stakeDeregistration(let c): accounts[RegistrationKey.of(c.stakeCredential)] = .some(nil)
        case .unregister(let c): accounts[RegistrationKey.of(c.stakeCredential)] = .some(nil)

        case .poolRegistration(let c):
            let pool = RegistrationKey.of(c.poolParams.poolOperator)
            let vrf = c.poolParams.vrfKeyHash.payload.toHex
            if self.pool(pool) == .registered {
                // An update takes effect next epoch. One before it that was
                // still to take effect gives up its key.
                if futureVRFKeys[pool] != vrf {
                    futureVRFKeys[pool].map { _ = addedVRFKeys.remove($0) }
                    addedVRFKeys.insert(vrf)
                }
                futureVRFKeys[pool] = vrf
            } else {
                currentVRFKeys[pool] = vrf
                addedVRFKeys.insert(vrf)
            }
            registeredPools.insert(pool)
            retiredPools.remove(pool)
        case .poolRetirement(let c):
            retiredPools.insert(RegistrationKey.of(c.poolKeyHash))

        case .registerDRep(let c): dreps[RegistrationKey.of(c.drepCredential)] = .some(drepDeposit)
        case .unRegisterDRep(let c): dreps[RegistrationKey.of(c.drepCredential)] = .some(nil)

        case .authCommitteeHot(let c):
            committee[RegistrationKey.of(c.committeeColdCredential)] = .some(RegistrationKey.of(c.committeeHotCredential))
        case .resignCommitteeCold(let c):
            committee[RegistrationKey.of(c.committeeColdCredential)] = .some(nil)

        case .stakeDelegation, .voteDelegate, .stakeVoteDelegate, .updateDRep, .genesisKeyDelegation,
            .moveInstantaneousRewards:
            break
        }
    }

    // MARK: - Helpers

    private func status(
        _ isRegistered: Bool?, _ subject: ValidationContext.Subject, _ key: String, isSupplied: Bool
    ) -> Status {
        if let isRegistered { return isRegistered ? .registered : .unregistered }
        if context.isUnavailable(subject, key) || !isSupplied { return .unknown }
        return .absent
    }

    /// The members of the context that this hot key still stands for.
    private func members(withHot key: String) -> [(member: CommitteeInputContext, isCurrent: Bool)] {
        let all = context.currentCommitteeMembers.map { ($0, true) }
            + context.potentialCommitteeMembers.map { ($0, false) }
        return all.filter { member, _ in
            guard !member.isResigned, let hot = member.committeeHotCredential,
                RegistrationKey.keys(hot).contains(key)
            else { return false }
            return !RegistrationKey.keys(member.committeeColdCredential).contains { committee[$0] != nil }
        }
    }
}

extension ValidationContext {
    /// Whether the context holds anything about accounts, pools, DReps or the
    /// committee.
    var hasRegistrations: Bool {
        !accountContexts.isEmpty || !poolContexts.isEmpty || !drepContexts.isEmpty
            || !currentCommitteeMembers.isEmpty || !potentialCommitteeMembers.isEmpty || !unavailable.isEmpty
    }
}
