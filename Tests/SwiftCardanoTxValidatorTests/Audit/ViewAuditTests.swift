import Foundation
import SwiftCardanoCore
import Testing

@testable import SwiftCardanoTxValidator

@Suite("Audit: views and parsing")
struct ViewAuditTests {
    private let validator = TxValidator()

    @Test("A datum is shown as written, under the hash the ledger knows it by (1)")
    func datums() throws {
        for (written, hash) in [
            ("1801", "e0b9497efda8f3be37d689581cbeb26a8626ad8eec42c21df783f79770b77853"), ("01", nil),
        ] {
            let witnesses = try TransactionWitnessSet.fromCBOR(data: #require(Data(hexString: "a10481" + written)))
            let view = try validator.inspect(transaction: Make.transaction(Make.body(), witnesses))
            #expect(view.datums.map(\.cborHex) == [written])
            if let hash { #expect(view.datums.map(\.hash) == [hash]) }
        }
    }

    @Test("The view shows who is paid and what is changed (2)")
    func contents() throws {
        let recipient = try Address(from: .bytes(Make.account(8))).toBech32()
        let rewards = try Address(from: .bytes(Make.account(7))).toBech32()
        let proposals = [
            try Make.proposal(.treasuryWithdrawalsAction(TreasuryWithdrawalsAction(
                withdrawals: [Make.account(8): 123_456], policyHash: PolicyHash(payload: Make.hash(0xFA))))),
            try Make.proposal(.parameterChangeAction(ParameterChangeAction(
                id: Make.action(0xAB), protocolParamUpdate: ProtocolParamUpdate(minFeeA: 4_321), policyHash: nil))),
            try Make.proposal(.hardForkInitiationAction(HardForkInitiationAction(
                id: nil, protocolVersion: ProtocolVersion(major: 11, minor: 0)))),
            try Make.proposal(.updateCommittee(UpdateCommittee(
                id: nil, coldCredentials: [Make.cold(0x41)], credentialEpochs: [Make.cold(0x42): 777],
                interval: UnitInterval(numerator: 2, denominator: 3)))),
        ]
        let pool = try Make.poolParams(0x21, account: Make.account(7), metadataHash: Data(repeating: 0xEE, count: 32))
        let transaction = Make.transaction(try Make.body {
            $0.proposalProcedures = NonEmptyOrderedSet(proposals)
            $0.certificates = .list([.poolRegistration(try PoolRegistration(poolParams: pool))])
        })
        let view = try validator.inspect(transaction: transaction)
        #expect(view.proposals[0].treasuryWithdrawals?.map(\.rewardAddress) == [recipient])
        #expect(view.proposals[0].treasuryWithdrawals?.map(\.lovelace) == [123_456])
        #expect(view.proposals[1].details?.contains { $0.path == "parameters.minFeeA" && $0.value == "4321" } == true)
        #expect(view.proposals[2].details?.map(\.value) == ["11.0"])
        let committee = try #require(view.proposals[3].details)
        #expect(committee.contains { $0.path == "remove" && $0.value.contains("414141") })
        #expect(committee.contains { $0.path == "add" && $0.value.contains("424242") && $0.value.contains("777") })
        #expect(committee.contains { $0.path == "quorum" && $0.value == "2/3" })
        let details = try #require(view.certificates[0].details)
        #expect(details.first { $0.path == "rewardAccount" }?.value == rewards)
        for path in ["pledge", "cost", "margin", "vrfKeyHash", "owners[0]", "metadata.url", "metadata.hash"] {
            #expect(details.contains { $0.path == path }, "\(path)")
        }
        let json = try JSONExport.encode(view)
        for text in [recipient, rewards, "4321", "777"] { #expect(json.contains(text)) }

        // And so do the fields (16).
        let fields = try validator.fields(cborHex: transaction.toCBORHex())
        #expect(fields.contains { $0.value.contains(recipient) } && fields.contains { $0.value.contains(rewards) })
    }

    @Test("An update proposal of an earlier era is shown (2)")
    func update() throws {
        let body = try Make.body {
            $0.update = Update(
                proposedprotocolParamUpdates: ProposedProtocolParamUpdates([
                    GenesisHash(payload: Make.hash(3)): ProtocolParamUpdate(minFeeA: 4_321)]),
                epoch: 300)
        }
        let update = try #require(validator.inspect(transaction: Make.transaction(body)).protocolUpdate)
        #expect(update.map(\.value) == ["300", "4321"])
    }

    @Test("Every field of a transaction is listed (16)")
    func fields() throws {
        var votes = VotingProcedures()
        votes[Voter(credential: .drepKeyhash(Make.key(4))), Make.action(0xAB)] = VotingProcedure(vote: .yes)
        let body = try Make.body {
            $0.outputs = [Make.output(try Make.address(), 9_800_000, assets: Make.assets(1, 5))]
            $0.mint = Make.assets(1, 5)
            $0.withdrawals = Withdrawals([Make.account(2): 3])
            $0.certificates = .list([.stakeRegistration(try StakeRegistration(stakeCredential: Make.stake(3)))])
            $0.votingProcedures = votes
            $0.proposalProcedures = NonEmptyOrderedSet([try Make.proposal(.infoAction(InfoAction()))])
            $0.collateral = .list([Make.input(0xA2)])
            $0.collateralReturn = Make.output(try Make.address(), 1_000_000)
            $0.referenceInputs = .list([Make.input(0xA3)])
            $0.requiredSigners = .list([Make.key(5)])
            $0.currentTreasuryAmount = 1
            $0.treasuryDonation = try PositiveCoin(2)
        }
        let witnesses = TransactionWitnessSet(
            vkeyWitnesses: .list([try SignedSize.placeholder(1)]), plutusData: .list([.bigInt(.int(1))]),
            redeemers: .list([Redeemer(tag: .spend, data: .bigInt(.int(0)), exUnits: ExecutionUnits(mem: 1, steps: 1))]))
        let paths = try validator.fields(cborHex: Make.transaction(body, witnesses).toCBORHex()).map(\.path)
        for field in [
            "outputs[0].assets", "mint", "withdrawals", "certificates", "voting_procedures", "proposal_procedures",
            "collateral[0]", "collateral_return.address", "reference_inputs", "required_signers",
            "current_treasury_amount", "treasury_donation",
        ] {
            #expect(paths.contains { $0.hasPrefix("transaction_body.\(field)") }, "\(field)")
        }
        for field in ["vkey_witnesses", "plutus_data", "redeemers"] {
            #expect(paths.contains { $0.hasPrefix("transaction_witness_set.\(field)") }, "\(field)")
        }
    }

    @Test("Accounts to fetch are named by address, each once (7)")
    func necessaryData() throws {
        let transaction = Make.transaction(try Make.body {
            $0.withdrawals = Withdrawals([Make.account(1): 1, Make.account(2): 1])
            $0.proposalProcedures = NonEmptyOrderedSet([try Make.proposal(.infoAction(InfoAction()), account: Make.account(3))])
        })
        let accounts = validator.necessaryData(transaction: transaction).rewardAccounts
        #expect(Set(accounts) == Set(try [1, 2, 3].map { try Address(from: .bytes(Make.account($0))).toBech32() }))
        #expect(accounts.count == 3)
    }

    @Test("A deposit no certificate can have is an error, not a crash (55)")
    func hugeDeposit() async throws {
        for coin in [Coin(Int64.max), Coin(Int64.max) + 1, .max] {
            let certificates: [Certificate] = [
                .register(try Register(stakeCredential: Make.stake(1), coin: coin)),
                .unregister(try Unregister(stakeCredential: Make.stake(1), coin: coin)),
                .registerDRep(try RegisterDRep(drepCredential: Make.drep(1), coin: coin)),
                .unRegisterDRep(try UnregisterDRep(drepCredential: Make.drep(1), coin: coin)),
            ]
            for certificate in certificates {
                let transaction = Make.transaction(try Make.body { $0.certificates = .list([certificate]) })
                if coin == Coin(Int64.max) {
                    #expect(throws: Never.self) { try validator.inspect(transaction: transaction) }
                } else {
                    #expect(throws: TxValidatorError.self) { try validator.inspect(transaction: transaction) }
                    #expect(throws: TxValidatorError.self) { try validator.fields(cborHex: transaction.toCBORHex()) }
                }
            }
        }
    }

    @Test("What the era's ledger cannot read is refused under it (17)")
    func decodeEra() async throws {
        // An input listed twice, which Conway's decoder refuses.
        let twice = Make.transaction(try Make.body { $0.inputs = .list([Make.input(), Make.input()]) })
        let hex = try twice.toCBORHex()
        #expect(throws: (any Error).self) { try Transaction.fromCBOR(data: #require(Data(hexString: hex)), era: .conway) }
        func report(_ era: Era?) async throws -> TxValidatorReport {
            try await validator.validatePhase1(
                cborHex: hex, protocolParams: Make.parameters(),
                context: ValidationContext(resolvedInputs: Make.resolved(), era: era))
        }
        #expect(try await report(.conway).phase1Result.errors.contains { $0.kind == .undecodableInEra })
        let babbage = try await report(.babbage)
        #expect(!babbage.allErrors.contains { $0.kind == .undecodableInEra })
        // Without an era it is validated under one that reads it, and says so.
        let open = try await report(nil)
        #expect(!open.allErrors.contains { $0.kind == .undecodableInEra })
        #expect(open.transactionView.possibleEras.contains("babbage"))
        #expect(!open.transactionView.possibleEras.contains("conway"))
    }

    @Test("An anchor's address is shown as written")
    func anchorURLs() throws {
        let anchor = try Make.anchor()
        var votes = VotingProcedures()
        votes[Voter(credential: .drepScriptHash(Make.script(4))), Make.action(0xAB)] = VotingProcedure(
            vote: .yes, anchor: anchor)
        let body = try Make.body {
            $0.votingProcedures = votes
            $0.proposalProcedures = NonEmptyOrderedSet([try Make.proposal(.newConstitution(
                NewConstitution(id: nil, constitution: Constitution(anchor: anchor, scriptHash: nil))))])
        }
        #expect(DetailViews.votes(body).map(\.anchorURL) == ["https://example.com"])
        let proposal = try #require(DetailViews.proposals(body).first)
        #expect(proposal.anchorURL == "https://example.com")
        let url = proposal.details?.first { $0.path == "constitution.url" }?.value
        #expect(url == "https://example.com")
    }
}
