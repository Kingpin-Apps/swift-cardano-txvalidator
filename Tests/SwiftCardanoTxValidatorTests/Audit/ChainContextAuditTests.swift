import Foundation
@testable import SwiftCardanoChain
import SwiftCardanoCore
import Testing

@testable import SwiftCardanoTxValidator

/// A chain whose answers a test sets. What it does not set, a lookup throws.
struct StubChainContext: ChainContext, @unchecked Sendable {
    struct Unavailable: Error {}

    let parameters: ProtocolParameters
    var timeline: SlotTimeline?
    var genesis: GenesisParameters?
    var currentEpoch = 100
    var utxos: [UTxO] = []
    var accounts: ((Address) throws -> [StakeAddressInfo])?
    var actions: ((GovActionID) throws -> GovActionInfo)?
    var members: ((CommitteeColdCredential) throws -> CommitteeMemberInfo)?
    var dreps: ((DRep) throws -> DRepInfo)?

    init(parameters: ProtocolParameters, timeline: SlotTimeline? = nil) {
        self.parameters = parameters
        self.timeline = timeline
    }

    private func ask<Query, Answer>(_ answer: ((Query) throws -> Answer)?, _ query: Query) throws -> Answer {
        guard let answer else { throw Unavailable() }
        return try answer(query)
    }

    var name: String { "StubChainContext" }
    var type: ContextType { .offline }
    var networkId: NetworkId { .testnet }
    func protocolParameters() async throws -> ProtocolParameters { parameters }
    func genesisParameters() async throws -> GenesisParameters {
        guard let genesis else { throw Unavailable() }
        return genesis
    }
    func slotTimeline() async throws -> SlotTimeline? { timeline }
    func epoch() async throws -> Int { currentEpoch }
    func era() async throws -> Era? { .conway }
    func lastBlockSlot() async throws -> Int { 0 }
    func chainTip() async throws -> ChainTip { throw Unavailable() }
    func utxos(address: Address) async throws -> [UTxO] { throw Unavailable() }
    func utxo(input: TransactionInput) async throws -> (UTxO, isSpent: Bool)? {
        utxos.first { $0.input == input }.map { ($0, false) }
    }
    func submitTxCBOR(cbor: Data) async throws -> String { throw Unavailable() }
    func evaluateTx(tx: Transaction) async throws -> [String: ExecutionUnits] { throw Unavailable() }
    func evaluateTxCBOR(cbor: Data) async throws -> [String: ExecutionUnits] { throw Unavailable() }
    func stakeAddressInfo(address: Address) async throws -> [StakeAddressInfo] { try ask(accounts, address) }
    func stakePools() async throws -> [PoolOperator] { throw Unavailable() }
    func kesPeriodInfo(pool: PoolOperator?, opCert: OperationalCertificate?) async throws -> KESPeriodInfo {
        throw Unavailable()
    }
    func stakePoolInfo(poolId: String) async throws -> StakePoolInfo { throw Unavailable() }
    func treasury() async throws -> Coin { throw Unavailable() }
    func drepInfo(drep: DRep) async throws -> DRepInfo { try ask(dreps, drep) }
    func govActionInfo(govActionID: GovActionID) async throws -> GovActionInfo { try ask(actions, govActionID) }
    func committeeMemberInfo(cold: CommitteeColdCredential) async throws -> CommitteeMemberInfo { try ask(members, cold) }
    func committeeMemberInfo(hot: CommitteeHotCredential) async throws -> CommitteeMemberInfo { throw Unavailable() }
}

@Suite("Audit: chain data")
struct ChainContextAuditTests {
    /// The chain's context for a body, and what the rules make of it.
    private func validate(
        _ chain: StubChainContext, _ rules: [any ValidationRule], _ change: (inout TransactionBody) throws -> Void
    ) async throws -> [ValidationError] {
        let transaction = Make.transaction(try Make.body(change))
        let context = try await ValidationContext.from(transaction: transaction, chainContext: chain)
        return try rules.flatMap {
            try $0.validate(transaction: transaction, context: context, protocolParams: chain.parameters)
        }
    }

    private func chain() throws -> StubChainContext { StubChainContext(parameters: try Make.parameters()) }

    private func account(_ byte: UInt8, isKnown: Bool = true) throws -> StakeAddressInfo {
        StakeAddressInfo(
            address: try Address(from: .bytes(Make.account(byte))).toBech32(), rewardAccountBalance: 5,
            isVoteDelegationKnown: isKnown)
    }

    @Test("A backend that does not tell the DRep delegation leaves it open (19)")
    func delegation() async throws {
        var chain = try chain()
        for (isKnown, errors, warnings) in [
            (true, [ValidationError.Kind.withdrawalNotDelegatedToDRep], []),
            (false, [], [ValidationError.Kind.cannotCheckWithdrawal]),
        ] {
            let info = try account(1, isKnown: isKnown)
            chain.accounts = { _ in [info] }
            let issues = try await validate(chain, [BalanceRule()]) { $0.withdrawals = Withdrawals([Make.account(1): 5]) }
            #expect(issues.errors.filter { $0 != .valueNotConserved } == errors)
            #expect(issues.warnings.filter { $0 == .cannotCheckWithdrawal } == warnings)
        }
    }

    @Test("Inputs and accounts the chain does not have are refused (20)")
    func nothingFound() async throws {
        var chain = try chain()
        chain.accounts = { _ in [] }
        let issues = try await validate(chain, [TransactionLimitsRule(), BalanceRule(), RegistrationRule()]) {
            $0.withdrawals = Withdrawals([Make.account(1): 5])
            $0.certificates = .list([.unregister(try Unregister(stakeCredential: Make.stake(2), coin: 1))])
        }
        for kind in [ValidationError.Kind.badInput, .rewardAccountNotExisting, .stakeNotRegistered] {
            #expect(issues.errors.contains(kind), "\(kind)")
        }
    }

    @Test("An action takes votes to the end of its last epoch, whatever else is known (21)")
    func expiry() async throws {
        var votes = VotingProcedures()
        votes[Voter(credential: .drepKeyhash(Make.key(1))), Make.action(0xAB)] = VotingProcedure(vote: .yes)
        var chain = try chain()
        func isExpired(_ after: UInt64?, ratified: UInt64? = nil, enacted: UInt64? = nil) async throws -> Bool {
            chain.actions = {
                GovActionInfo(
                    govActionId: $0, govAction: .infoAction(InfoAction()), proposedIn: 90, expiresAfter: after,
                    ratifiedEpoch: ratified, enactedEpoch: enacted, droppedEpoch: nil, expiredEpoch: nil)
            }
            return try await validate(chain, [VotingRule()]) { $0.votingProcedures = votes }.errors
                .contains(.votingOnExpiredGovAction)
        }
        #expect(try await !isExpired(100))
        #expect(try await isExpired(99))
        #expect(try await !isExpired(100, ratified: 100))
        #expect(try await isExpired(100, enacted: 99))
        #expect(try await !isExpired(nil))
    }

    @Test("Voters and return accounts are looked up (22)")
    func voters() async throws {
        var votes = VotingProcedures()
        votes[Voter(credential: .drepKeyhash(Make.key(1))), Make.action(0xAB)] = VotingProcedure(vote: .yes)
        var chain = try chain()
        chain.accounts = { _ in [] }
        chain.dreps = { DRepInfo(active: false, drep: $0, stake: 0, status: .notRegistered) }
        let rules: [any ValidationRule] = [VotingRule(), GovernanceProposalRule(), ChainLookupRule()]
        let change: (inout TransactionBody) throws -> Void = {
            $0.votingProcedures = votes
            $0.proposalProcedures = NonEmptyOrderedSet([try Make.proposal(.infoAction(InfoAction()))])
        }
        let issues = try await validate(chain, rules, change)
        #expect(issues.errors.contains(.voterDoesNotExist) && issues.errors.contains(.proposalReturnAccountDoesNotExist))
        // When neither can be looked up, that is said.
        let silent = try await validate(self.chain(), rules, change)
        #expect(silent.errors.isEmpty)
        #expect(silent.warnings.filter { $0 == .chainLookupFailed }.count == 3)
    }

    @Test("A member whose term is over has not resigned (63)")
    func resignation() async throws {
        let authorize = Certificate.authCommitteeHot(try AuthCommitteeHot(
            committeeColdCredential: Make.cold(0x30), committeeHotCredential: Make.hot(0x31)))
        var chain = try chain()
        for (isResigned, errors, warnings) in [
            (true, [ValidationError.Kind.committeeHasPreviouslyResigned], []), (false, [], []),
            (nil, [], [ValidationError.Kind.cannotCheckCertificate]),
        ] as [(Bool?, [ValidationError.Kind], [ValidationError.Kind])] {
            chain.members = {
                CommitteeMemberInfo(
                    coldCredential: $0, hotCredential: nil, expiration: 1, status: .expired, isResigned: isResigned)
            }
            let issues = try await validate(chain, [RegistrationRule()]) { $0.certificates = .list([authorize]) }
            #expect(issues.errors == errors)
            #expect(issues.warnings == warnings)
        }
    }
}
