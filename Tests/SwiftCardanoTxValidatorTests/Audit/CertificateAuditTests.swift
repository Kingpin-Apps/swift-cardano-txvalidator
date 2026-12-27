import Foundation
import SwiftCardanoCore
import Testing

@testable import SwiftCardanoTxValidator

/// Certificates are judged one after another, each by the state the ones before
/// it leave, as the ledger's CERTS rule does.
@Suite("Audit: certificates")
struct CertificateAuditTests {
    private let rule = RegistrationRule()

    private func issues(
        _ certificates: [Certificate], _ context: ValidationContext = ValidationContext(),
        withdrawals: Withdrawals? = nil, _ parameters: ProtocolParameters? = nil
    ) throws -> [ValidationError] {
        try rule.issues(
            Make.body { $0.certificates = .list(certificates); $0.withdrawals = withdrawals },
            TransactionWitnessSet(), context, parameters)
    }

    private func register(_ credential: StakeCredential) throws -> Certificate {
        .register(try Register(stakeCredential: credential, coin: 2_000_000))
    }
    private func unregister(_ credential: StakeCredential) throws -> Certificate {
        .unregister(try Unregister(stakeCredential: credential, coin: 2_000_000))
    }
    private func delegate(_ credential: StakeCredential, _ pool: UInt8) throws -> Certificate {
        .stakeDelegation(try StakeDelegation(stakeCredential: credential, poolKeyHash: Make.pool(pool)))
    }
    private let pools = [PoolInputContext(poolId: String(repeating: "20", count: 28), isRegistered: true)]

    @Test("A credential of a key and one of a script with the same hash are two (46)")
    func credentialKinds() throws {
        let context = ValidationContext(accountContexts: [Make.registered(Make.account(1))])
        #expect(try issues([register(Make.stake(1))], context).errors == [.stakeAlreadyRegistered])
        #expect(try issues([register(Make.stakeScript(1))], context).errors == [])
        #expect(try issues([register(Make.stake(2)), register(Make.stakeScript(2))], context).errors == [])
    }

    @Test("Withdrawing all rewards lets the account close in the same transaction (47)")
    func withdrawAndClose() throws {
        let context = ValidationContext(accountContexts: [Make.registered(Make.account(1), balance: 5)])
        let close = [try unregister(Make.stake(1))]
        #expect(try issues(close, context).errors == [.stakeNonZeroAccountBalance])
        #expect(try issues(close, context, withdrawals: Withdrawals([Make.account(1): 5])).errors == [])
        #expect(try issues(close, context, withdrawals: Withdrawals([Make.account(2): 5])).errors
            == [.stakeNonZeroAccountBalance])
    }

    @Test("A pool that retires is registered until its retirement epoch (48)")
    func retiringPool() throws {
        let context = ValidationContext(
            accountContexts: [Make.registered(Make.account(1))], poolContexts: pools, currentEpoch: 100)
        let retire = Certificate.poolRetirement(try PoolRetirement(poolKeyHash: Make.pool(0x20), epoch: 101))
        #expect(try issues([retire, delegate(Make.stake(1), 0x20), retire], context).errors == [])
    }

    @Test("What the ledger refuses is an error (49)")
    func refusals() throws {
        let cold = String(repeating: "30", count: 28)
        let context = ValidationContext(
            accountContexts: [Make.registered(Make.account(1))],
            drepContexts: [DRepInputContext(drepId: String(repeating: "0a", count: 28), isRegistered: true)],
            currentCommitteeMembers: [CommitteeInputContext(committeeColdCredential: cold)])
        let known = Certificate.registerDRep(try RegisterDRep(drepCredential: Make.drep(0x0A), coin: 500_000_000))
        let unknown = Make.drep(0x0B)
        #expect(try issues([known], context).errors == [.drepAlreadyRegistered])
        #expect(try issues([.updateDRep(try UpdateDRep(drepCredential: unknown))], context).errors == [.drepNotRegistered])
        #expect(try issues(
            [.unRegisterDRep(try UnregisterDRep(drepCredential: unknown, coin: 1))], context).errors == [.drepNotRegistered])
        let vote = Certificate.voteDelegate(try VoteDelegate(
            stakeCredential: Make.stake(1), drep: DRep(credential: .verificationKeyHash(Make.key(0x0B)))))
        #expect(try issues([vote], context).errors == [.drepNotRegistered])
        // The bootstrap phase allows it (64).
        #expect(try issues([vote], context, Make.parameters(major: 9)).warnings == [.drepNotRegistered])
        let resign = Certificate.resignCommitteeCold(try ResignCommitteeCold(committeeColdCredential: Make.cold(0x30)))
        #expect(try issues([resign], context).errors == [])
        #expect(try issues([resign, resign], context).errors == [.duplicateCommitteeColdResignationInTx])
    }

    @Test("Pool cost, epoch and metadata need no state (50, 74)")
    func poolWithoutState() throws {
        let cheap = Certificate.poolRegistration(try PoolRegistration(poolParams: Make.poolParams(0x21, cost: 1)))
        #expect(try issues([cheap]).errors == [.stakePoolCostTooLow])
        let late = Certificate.poolRetirement(try PoolRetirement(poolKeyHash: Make.pool(0x20), epoch: 500))
        #expect(try issues([late], ValidationContext(currentEpoch: 100)).errors == [.wrongRetirementEpoch])
        // An epoch at the end of the range must not overflow (57).
        #expect(try issues([late], ValidationContext(currentEpoch: .max)).errors == [.wrongRetirementEpoch])
        for (count, expected) in [(32, []), (33, [ValidationError.Kind.poolMetadataHashTooBig])] {
            let pool = try Make.poolParams(0x21, metadataHash: Data(count: count))
            #expect(try issues([.poolRegistration(PoolRegistration(poolParams: pool))]).errors == expected)
        }
    }

    @Test("Registration counts from its certificate on (51)")
    func order() throws {
        let context = ValidationContext(
            accountContexts: [AccountInputContext(rewardAddress: Make.account(1).toHex, isRegistered: false)],
            poolContexts: pools)
        let (register, delegate) = (try register(Make.stake(1)), try delegate(Make.stake(1), 0x20))
        #expect(try issues([register, delegate], context).errors == [])
        #expect(try issues([delegate, register], context).errors == [.stakeNotRegistered])
        let close = try unregister(Make.stake(1))
        #expect(try issues([register, close, delegate], context).errors == [.stakeNotRegistered])
        #expect(try issues([register, close, register, delegate], context).errors == [])
        #expect(try issues([register, register], context).errors == [.duplicateRegistrationInTx])
    }

    @Test("An account named in hex is the one its certificate names (69)")
    func hexAccount() throws {
        let bech32 = try Address(from: .bytes(Make.account(1))).toBech32()
        for name in [Make.account(1).toHex, Make.account(1).toHex.uppercased(), bech32] {
            let context = ValidationContext(accountContexts: [AccountInputContext(rewardAddress: name, isRegistered: true)])
            #expect(try issues([register(Make.stake(1))], context).errors == [.stakeAlreadyRegistered])
            #expect(try issues([unregister(Make.stake(1))], context).errors == [])
        }
    }

    @Test("From protocol version 11 two pools cannot share a VRF key (75)")
    func sharedVRFKey() throws {
        let used = ValidationContext(vrfKeysInUse: [String(repeating: "77", count: 32)])
        let first = Certificate.poolRegistration(try PoolRegistration(poolParams: Make.poolParams(0x21)))
        let second = Certificate.poolRegistration(try PoolRegistration(poolParams: Make.poolParams(0x22)))
        let new = try Make.parameters(major: 11)
        #expect(try issues([first], used).errors == [])
        #expect(try issues([first], used, new).errors == [.vrfKeyAlreadyRegistered])
        #expect(try issues([first, second], ValidationContext(vrfKeysInUse: []), new).errors == [.vrfKeyAlreadyRegistered])
        #expect(try issues([first], ValidationContext(), new).warnings == [.cannotCheckCertificate])
        // A pool keeps its own.
        let own = ValidationContext(
            poolContexts: [PoolInputContext(
                poolId: String(repeating: "21", count: 28), isRegistered: true, vrfKeyHash: String(repeating: "77", count: 32))],
            vrfKeysInUse: [String(repeating: "77", count: 32)])
        #expect(try issues([first], own, new).errors == [])
    }

    @Test("A member whose resignation is not known is not called resigned, nor clean (63)")
    func resignationNotKnown() throws {
        let authorize = Certificate.authCommitteeHot(try AuthCommitteeHot(
            committeeColdCredential: Make.cold(0x30), committeeHotCredential: Make.hot(0x31)))
        func context(_ isResigned: Bool, _ isKnown: Bool?) -> ValidationContext {
            ValidationContext(currentCommitteeMembers: [CommitteeInputContext(
                committeeColdCredential: String(repeating: "30", count: 28), isResigned: isResigned,
                isResignationKnown: isKnown)])
        }
        #expect(try issues([authorize], context(true, true)).errors == [.committeeHasPreviouslyResigned])
        #expect(try issues([authorize], context(false, true)).isEmpty)
        #expect(try issues([authorize], context(false, false)).warnings == [.cannotCheckCertificate])
    }

    @Test("A genesis key delegation needs the genesis key (13)")
    func genesisDelegation() throws {
        let (key, hash) = try Make.signer()
        let body = try Make.body {
            $0.certificates = .list([.genesisKeyDelegation(try GenesisKeyDelegation(
                genesisHash: GenesisHash(payload: hash), genesisDelegateHash: GenesisDelegateHash(payload: Make.hash(2)),
                vrfKeyHash: VrfKeyHash(payload: Data(repeating: 3, count: 32))))])
        }
        let context = ValidationContext(era: .babbage)
        #expect(try SignatureRule().issues(body, TransactionWitnessSet(), context).errors.contains(.missingVKeyWitness))
        let signed = TransactionWitnessSet(vkeyWitnesses: .list([try Make.witness(key, body)]))
        #expect(try SignatureRule().issues(body, signed, context).errors == [])
    }
}
