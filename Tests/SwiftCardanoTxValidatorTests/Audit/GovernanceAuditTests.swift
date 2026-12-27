import Foundation
import SwiftCardanoCore
import Testing

@testable import SwiftCardanoTxValidator

@Suite("Audit: governance")
struct GovernanceAuditTests {
    private func proposals(
        _ proposals: [ProposalProcedure], _ context: ValidationContext = ValidationContext(),
        certificates: [Certificate]? = nil, _ parameters: ProtocolParameters? = nil
    ) throws -> [ValidationError] {
        try GovernanceProposalRule().issues(
            Make.body {
                $0.proposalProcedures = NonEmptyOrderedSet(proposals)
                $0.certificates = certificates.map { .list($0) }
            }, TransactionWitnessSet(), context, parameters)
    }

    private func votes(
        _ voter: VoterType, on action: UInt8 = 0xAB, _ context: ValidationContext, certificates: [Certificate]? = nil,
        _ parameters: ProtocolParameters? = nil
    ) throws -> [ValidationError] {
        var votes = VotingProcedures()
        votes[Voter(credential: voter), Make.action(action)] = VotingProcedure(vote: .yes)
        return try VotingRule().issues(
            Make.body { $0.votingProcedures = votes; $0.certificates = certificates.map { .list($0) } },
            TransactionWitnessSet(), context, parameters)
    }

    // MARK: Previous actions

    @Test("No confidence and committee updates follow one another (3)")
    func committeePurpose() throws {
        let context = ValidationContext(lastEnactedGovAction: [Make.known(0xAB, .updateCommittee)])
        #expect(try proposals([Make.proposal(.noConfidence(NoConfidence(id: Make.action(0xAB))))], context).isEmpty)
        let other = ValidationContext(lastEnactedGovAction: [Make.known(0xAB, .newConstitution)])
        #expect(try proposals([Make.proposal(.noConfidence(NoConfidence(id: Make.action(0xAB))))], other).errors
            == [.invalidPrevGovActionId])
    }

    @Test("A previous action must be the last enacted one or still proposed (4)")
    func lineage() throws {
        func issues(_ previous: UInt8?, _ context: ValidationContext) throws -> [ValidationError] {
            try proposals([Make.proposal(.newConstitution(NewConstitution(
                id: previous.map { Make.action($0) },
                constitution: Constitution(anchor: Make.anchor(), scriptHash: nil))))], context)
        }
        let root = Make.known(0xAA, .newConstitution)
        func context(_ known: GovActionInputContext) -> ValidationContext {
            ValidationContext(govActionContexts: [known], lastEnactedGovAction: [root])
        }
        #expect(try issues(0xAA, context(Make.known(0xAB, .newConstitution))).isEmpty)
        #expect(try issues(0xAB, context(Make.known(0xAB, .newConstitution, state: .pending))).isEmpty)
        #expect(try issues(0xAB, context(Make.known(0xAB, .newConstitution, isActive: false, state: .removed))).errors
            == [.invalidPrevGovActionId])
        #expect(try issues(0xAB, context(Make.known(0xAB, .newConstitution, isActive: false, state: .enacted))).errors
            == [.invalidPrevGovActionId])
        #expect(try issues(nil, context(Make.known(0xAB, .newConstitution))).errors == [.invalidPrevGovActionId])
        // An inactive action of an unknown fate is not judged.
        #expect(try issues(0xAB, context(Make.known(0xAB, .newConstitution, isActive: false))).warnings
            == [.cannotCheckProposal])
    }

    @Test("A hard fork goes to the next major or minor version (6)")
    func hardFork() throws {
        func issues(_ major: Int, _ minor: Int, id: GovActionID? = nil, _ context: ValidationContext = .init()) throws
            -> [ValidationError.Kind] {
            try proposals([Make.proposal(.hardForkInitiationAction(HardForkInitiationAction(
                id: id, protocolVersion: ProtocolVersion(major: major, minor: minor))))], context).errors
        }
        #expect(try issues(11, 0) == [])
        #expect(try issues(10, 1) == [])
        for (major, minor) in [(10, 0), (9, 0), (12, 0), (11, 1), (10, 2)] {
            #expect(try issues(major, minor) == [.proposalCantFollow])
        }
        // One that follows a proposed fork follows its version.
        let pending = ValidationContext(govActionContexts: [Make.known(
            0xAB, .hardForkInitiation, state: .pending, version: ProtocolVersionNumber(major: 11, minor: 0))])
        #expect(try issues(11, 1, id: Make.action(0xAB), pending) == [])
        #expect(try issues(11, 0, id: Make.action(0xAB), pending) == [.proposalCantFollow])
    }

    // MARK: Accounts

    private func treasury(_ account: RewardAccount) -> GovAction {
        .treasuryWithdrawalsAction(TreasuryWithdrawalsAction(withdrawals: [account: 5], policyHash: nil))
    }

    @Test("A treasury recipient and return account must be registered (5, 22)")
    func accounts() throws {
        let context = ValidationContext(
            accountContexts: [
                Make.registered(Make.account(9)),
                AccountInputContext(rewardAddress: Make.account(8).toHex, isRegistered: false),
            ], guardrailsScript: GuardrailsScript.none)
        #expect(try proposals([Make.proposal(treasury(Make.account(9)))], context).isEmpty)
        #expect(try proposals([Make.proposal(treasury(Make.account(8)))], context).errors
            == [.treasuryWithdrawalReturnAccountDoesNotExist])
        #expect(try proposals([Make.proposal(.infoAction(InfoAction()), account: Make.account(7))], context).errors
            == [.proposalReturnAccountDoesNotExist])
    }

    @Test("The transaction's own certificates count for them (76)")
    func accountsAfterCertificates() throws {
        let context = ValidationContext(accountContexts: [
            Make.registered(Make.account(9)),
            AccountInputContext(rewardAddress: Make.account(8).toHex, isRegistered: false),
        ])
        let info = GovAction.infoAction(InfoAction())
        let open = Certificate.register(try Register(stakeCredential: Make.stake(8), coin: 2_000_000))
        let close = Certificate.unregister(try Unregister(stakeCredential: Make.stake(9), coin: 2_000_000))
        #expect(try proposals([Make.proposal(info, account: Make.account(8))], context, certificates: [open]).isEmpty)
        #expect(try proposals([Make.proposal(info)], context, certificates: [close]).errors
            == [.proposalReturnAccountDoesNotExist])
    }

    // MARK: Content

    @Test("A malformed parameter update is refused (70)")
    func malformedUpdate() throws {
        func issues(_ update: ProtocolParamUpdate, major: Int = 10) throws -> [ValidationError.Kind] {
            try proposals([Make.proposal(.parameterChangeAction(ParameterChangeAction(
                id: Make.action(0xAB), protocolParamUpdate: update, policyHash: nil)))],
                ValidationContext(guardrailsScript: GuardrailsScript.none), Make.parameters(major: major)).errors
        }
        #expect(try issues(ProtocolParamUpdate(minFeeA: 44)) == [])
        #expect(try issues(ProtocolParamUpdate()) == [.malformedProposal])
        #expect(try issues(ProtocolParamUpdate(maxTransactionSize: 0)) == [.malformedProposal])
        #expect(try issues(ProtocolParamUpdate(adaPerUtxoByte: 0)) == [.malformedProposal])
        #expect(try issues(ProtocolParamUpdate(adaPerUtxoByte: 0), major: 9) == [])
        #expect(try issues(ProtocolParamUpdate(nOpt: 0)) == [])
        #expect(try issues(ProtocolParamUpdate(nOpt: 0), major: 11) == [.malformedProposal])
    }

    @Test("The guardrails script must be the constitution's (71)")
    func guardrails() throws {
        func proposal(_ policy: UInt8?) throws -> ProposalProcedure {
            try Make.proposal(.treasuryWithdrawalsAction(TreasuryWithdrawalsAction(
                withdrawals: [Make.account(9): 5], policyHash: policy.map { PolicyHash(payload: Make.hash($0)) })))
        }
        let context = ValidationContext(guardrailsScript: .hash(String(repeating: "fa", count: 28)))
        #expect(try proposals([proposal(0xFA)], context).isEmpty)
        #expect(try proposals([proposal(0xFB)], context).errors == [.invalidConstitutionPolicyHash])
        #expect(try proposals([proposal(nil)], context).errors == [.invalidConstitutionPolicyHash])
        #expect(try proposals([proposal(0xFA)]).warnings == [.cannotCheckProposal])
        #expect(try proposals([proposal(0xFA), proposal(0xFB)]).errors == [.invalidConstitutionPolicyHash])
    }

    // MARK: Votes

    @Test("Pools vote on a parameter change when it is security relevant (23)")
    func poolVotes() throws {
        func issues(_ security: Bool?) throws -> [ValidationError] {
            try votes(.stakePoolKeyhash(Make.key(1)), ValidationContext(
                govActionContexts: [Make.known(0xAB, .parameterChange, security: security)]))
        }
        #expect(try issues(true).isEmpty)
        #expect(try issues(false).errors == [.disallowedVoter])
        #expect(try issues(nil).warnings == [.cannotCheckVote])
    }

    @Test("Voters that the transaction registers or removes (24)")
    func votersAfterCertificates() throws {
        let context = ValidationContext(
            drepContexts: [DRepInputContext(drepId: String(repeating: "02", count: 28), isRegistered: true)],
            govActionContexts: [Make.known(0xAB, .info)],
            currentCommitteeMembers: [CommitteeInputContext(committeeColdCredential: String(repeating: "30", count: 28))])
        let register = Certificate.registerDRep(try RegisterDRep(drepCredential: Make.drep(1), coin: 500_000_000))
        #expect(try votes(.drepKeyhash(Make.key(1)), context).errors == [.voterDoesNotExist])
        #expect(try votes(.drepKeyhash(Make.key(1)), context, certificates: [register]).isEmpty)
        let remove = Certificate.unRegisterDRep(try UnregisterDRep(drepCredential: Make.drep(2), coin: 500_000_000))
        #expect(try votes(.drepKeyhash(Make.key(2)), context).isEmpty)
        #expect(try votes(.drepKeyhash(Make.key(2)), context, certificates: [remove]).errors == [.voterDoesNotExist])
        let authorize = Certificate.authCommitteeHot(try AuthCommitteeHot(
            committeeColdCredential: Make.cold(0x30), committeeHotCredential: Make.hot(0x31)))
        #expect(try votes(.constitutionalCommitteeHotKeyhash(Make.key(0x31)), context).errors == [.voterDoesNotExist])
        #expect(try votes(.constitutionalCommitteeHotKeyhash(Make.key(0x31)), context, certificates: [authorize]).isEmpty)
    }

    @Test("A voter is found by any form of its id (25)")
    func voterForms() throws {
        let drep = DRep(credential: .verificationKeyHash(Make.key(1)))
        for id in [String(repeating: "01", count: 28), try drep.id(), "22" + String(repeating: "01", count: 28), "\(drep)"] {
            let context = ValidationContext(
                drepContexts: [DRepInputContext(drepId: id, isRegistered: true)],
                govActionContexts: [Make.known(0xAB, .info)])
            #expect(try votes(.drepKeyhash(Make.key(1)), context).isEmpty, "\(id)")
        }
    }

    // MARK: Protocol versions

    @Test("The bootstrap phase has its own rules (64)")
    func bootstrap() throws {
        let nine = try Make.parameters(major: 9)
        let context = ValidationContext(
            accountContexts: [Make.registered(Make.account(1))], govActionContexts: [Make.known(0xAB, .hardForkInitiation)],
            guardrailsScript: GuardrailsScript.none)
        #expect(try proposals([Make.proposal(treasury(Make.account(1)))], context, nine).errors == [.disallowedProposal])
        // Its accounts are not looked at.
        #expect(try proposals([Make.proposal(.infoAction(InfoAction()), account: Make.account(7))], context, nine).isEmpty)
        #expect(try votes(.drepKeyhash(Make.key(1)), context, nine).errors == [.disallowedVoter])
        #expect(try votes(.drepKeyhash(Make.key(1)), context).errors == [])
    }

    @Test("From protocol version 11 only an elected member's hot credential votes (64)")
    func unelected() throws {
        func member(_ byte: String) -> CommitteeInputContext {
            CommitteeInputContext(
                committeeColdCredential: String(repeating: "30", count: 28),
                committeeHotCredential: String(repeating: byte, count: 28))
        }
        let voter = VoterType.constitutionalCommitteeHotKeyhash(Make.key(0x31))
        let action = [Make.known(0xAB, .info)]
        let potential = ValidationContext(
            govActionContexts: action, currentCommitteeMembers: [
                CommitteeInputContext(committeeColdCredential: String(repeating: "40", count: 28))],
            potentialCommitteeMembers: [member("31")])
        let eleven = try Make.parameters(major: 11)
        #expect(try votes(voter, potential).isEmpty)
        #expect(try votes(voter, potential, eleven).errors == [.unelectedCommitteeVoter])
        let current = ValidationContext(govActionContexts: action, currentCommitteeMembers: [member("31")])
        #expect(try votes(voter, current, eleven).isEmpty)
    }
}
