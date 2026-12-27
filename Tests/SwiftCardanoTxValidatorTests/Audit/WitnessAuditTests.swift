import Foundation
import SwiftCardanoCore
import SwiftNaCl
import Testing

@testable import SwiftCardanoTxValidator

@Suite("Audit: witnesses")
struct WitnessAuditTests {
    /// A V3 script that passes.
    private func passing() throws -> PlutusV3Script { PlutusV3Script(data: try Make.plutus(.constant(.unit), arguments: 1)) }

    private func hash(_ script: ScriptType) throws -> ScriptHash { try scriptHash(script: script) }

    private func redeemer(_ tag: RedeemerTag = .spend, _ index: Int = 0) -> Redeemer {
        Redeemer(tag: tag, index: index, data: .bigInt(.int(0)), exUnits: ExecutionUnits(mem: 1_000, steps: 1_000_000))
    }

    /// Spends one output, at `address`, and `others`.
    private func witnessIssues(
        _ address: Address, datum: DatumOption? = nil, _ witnesses: TransactionWitnessSet = TransactionWitnessSet(),
        others: [UTxO] = [], era: Era? = nil, _ change: (inout TransactionBody) throws -> Void = { _ in }
    ) throws -> [ValidationError] {
        try WitnessRule().issues(
            Make.body(change), witnesses,
            ValidationContext(
                resolvedInputs: [UTxO(input: Make.input(), output: Make.output(address, 10_000_000, datum: datum))] + others,
                era: era))
    }

    // MARK: Signatures

    @Test("A signature is 64 bytes, over the transaction's id (14)")
    func signatureLength() throws {
        let (key, _) = try Make.signer()
        let body = try Make.body()
        let good = try Make.witness(key, body)
        #expect(!(try SignatureRule().issues(body, TransactionWitnessSet(vkeyWitnesses: .list([good])))).errors
            .contains(.invalidSignature))
        // A signature of another message with that message after it.
        let other = Data("something else".utf8)
        let long = VerificationKeyWitness(vkey: good.vkey, signature: try key.sign(message: other).getSignature + other)
        #expect(try SignatureRule().issues(body, TransactionWitnessSet(vkeyWitnesses: .list([long]))).errors
            .contains(.invalidSignature))
    }

    @Test("A Byron input needs the witness of its own address, spent or as collateral (12)")
    func byronWitness() throws {
        func owner() throws -> (key: SwiftNaCl.SigningKey, address: Address, witness: (TransactionBody) throws -> BootstrapWitness) {
            let (key, _) = try Make.signer()
            let attributes = Data([0xA0])
            let chainCode = Data(repeating: 0xCC, count: 32)
            func witness(_ body: TransactionBody) throws -> BootstrapWitness {
                try BootstrapWitness(
                    publicKey: key.verifyKey.bytes, signature: key.sign(message: body.id.payload).getSignature,
                    chainCode: chainCode, attributes: attributes)
            }
            let root = try bootstrapAddressRoot(witness(Make.body()))
            return (key, try Address(from: .bytes(ByronAddress.create(root: root).toBytes())), witness)
        }
        let (one, two) = (try owner(), try owner())
        func issues(_ body: TransactionBody, _ witness: BootstrapWitness?) throws -> [ValidationError.Kind] {
            try SignatureRule().issues(
                body, TransactionWitnessSet(bootstrapWitness: witness.map { .list([$0]) }),
                ValidationContext(resolvedInputs: [
                    UTxO(input: Make.input(), output: TransactionOutput(address: one.address, amount: Value(coin: 10_000_000))),
                    UTxO(input: Make.input(0xA2), output: TransactionOutput(address: one.address, amount: Value(coin: 10_000_000))),
                ])).errors
        }
        let spend = try Make.body()
        #expect(try issues(spend, one.witness(spend)) == [])
        #expect(try issues(spend, two.witness(spend)).contains(.missingBootstrapWitness))
        let collateral = try Make.body {
            $0.inputs = .list([Make.input(0xA3)])
            $0.collateral = .list([Make.input(0xA2)])
        }
        #expect(try issues(collateral, nil).contains(.missingBootstrapWitness))
        #expect(try issues(collateral, one.witness(collateral)) == [])
    }

    @Test("A withdrawal from what is no reward account is refused (15)")
    func withdrawalAccount() throws {
        for account in [Data([0xE0]) + Data(count: 27), Data([0xE0]) + Data(count: 29), Data([0x60]) + Data(count: 28)] {
            let body = try Make.body { $0.withdrawals = Withdrawals([account: 1]) }
            #expect(try SignatureRule().issues(body).errors.contains(.malformedRewardAccount), "\(account.toHex)")
        }
    }

    @Test("Signers of a multisig are only as many as it asks for (53)")
    func fullySignedMultisig() throws {
        let signers = try (0..<3).map { _ in try Make.signer() }
        let keys = signers.map { NativeScript.scriptPubkey(ScriptPubkey(keyHash: VerificationKeyHash(payload: $0.hash))) }
        let scripts: [(NativeScript, Int)] = [
            (.scriptNofK(ScriptNofK(required: 2, scripts: keys)), 2), (.scriptAny(ScriptAny(scripts: keys)), 1),
            (.scriptAll(ScriptAll(scripts: keys)), 3),
        ]
        for (script, needed) in scripts {
            let address = try Make.address(script: hash(.nativeScript(script)))
            let body = try Make.body()
            let context = ValidationContext(resolvedInputs: try Make.resolved(address))
            // Any of the keys will do, not only the first.
            for count in 0...3 {
                let witnesses = TransactionWitnessSet(
                    vkeyWitnesses: count == 0 ? nil : .list(try signers.suffix(count).map { try Make.witness($0.key, body) }),
                    nativeScripts: .list([script]))
                let size = try SignedSize.of(Make.transaction(body, witnesses), context: context)
                #expect(size.missingWitnesses == max(0, needed - count), "\(count) of \(needed)")
                let errors = try WitnessRule().issues(body, witnesses, context).errors
                #expect(errors.contains(.nativeScriptFailed) == (count < needed))
            }
        }
    }

    // MARK: Scripts

    @Test("A script on a collateral input alone is not available (26)")
    func scriptOnCollateral() throws {
        let script = ScriptType.plutusV3Script(try passing())
        let holder = UTxO(input: Make.input(0xA2), output: Make.output(try Make.address(), 5_000_000, script: script))
        let address = try Make.address(script: hash(script))
        let witnesses = TransactionWitnessSet(redeemers: .list([redeemer()]))
        #expect(try witnessIssues(address, witnesses, others: [holder]) { $0.collateral = .list([holder.input]) }.errors
            == [.missingScript])
        #expect(try witnessIssues(address, witnesses, others: [holder]) { $0.referenceInputs = .list([holder.input]) }
            .errors == [])
    }

    @Test("Every script that has to run needs its own redeemer (28, 72)")
    func redeemers() throws {
        let script = try passing()
        let address = try Make.address(script: hash(.plutusV3Script(script)))
        let second = UTxO(input: Make.input(0xA2), output: Make.output(address, 5_000_000))
        func issues(_ redeemers: [Redeemer]) throws -> [ValidationError.Kind] {
            try witnessIssues(
                address, TransactionWitnessSet(redeemers: .list(redeemers), plutusV3Script: .list([script])), others: [second]
            ) { $0.inputs = .list([Make.input(), second.input]) }.errors
        }
        #expect(try issues([redeemer(), redeemer(.spend, 1)]) == [])
        #expect(try issues([redeemer()]) == [.missingRedeemer])
        #expect(try issues([]) == [.missingRedeemer, .missingRedeemer])
        #expect(try issues([redeemer(), redeemer(.spend, 1), redeemer(.mint)]) == [.extraneousRedeemer])
    }

    @Test("A native reference script is evaluated and takes no redeemer (29, 30)")
    func nativeReference() throws {
        let (key, hash) = try Make.signer()
        let script = ScriptType.nativeScript(.scriptPubkey(ScriptPubkey(keyHash: VerificationKeyHash(payload: hash))))
        let holder = UTxO(input: Make.input(0xA2), output: Make.output(try Make.address(), 5_000_000, script: script))
        let context = ValidationContext(resolvedInputs: try Make.resolved(Make.address(script: self.hash(script))) + [holder])
        let body = try Make.body { $0.referenceInputs = .list([holder.input]) }
        #expect(try WitnessRule().issues(body, TransactionWitnessSet(), context).errors == [.nativeScriptFailed])
        let signed = TransactionWitnessSet(vkeyWitnesses: .list([try Make.witness(key, body)]))
        #expect(try WitnessRule().issues(body, signed, context).isEmpty)
    }

    @Test("Withdrawals, certificates, votes and proposals need their scripts (31)")
    func everyPurpose() throws {
        var votes = VotingProcedures()
        votes[Voter(credential: .drepScriptHash(Make.script(4))), Make.action(0xAB)] = VotingProcedure(vote: .yes)
        let proposal = try Make.proposal(.treasuryWithdrawalsAction(TreasuryWithdrawalsAction(
            withdrawals: [Make.account(9): 5], policyHash: PolicyHash(payload: Make.hash(5)))))
        let certificate = Certificate.unregister(try Unregister(stakeCredential: Make.stakeScript(3), coin: 1))
        let changes: [(inout TransactionBody) -> Void] = [
            { $0.mint = Make.assets(1, 1) }, { $0.withdrawals = Withdrawals([Make.account(2, script: true): 1]) },
            { $0.certificates = .list([certificate]) }, { $0.votingProcedures = votes },
            { $0.proposalProcedures = NonEmptyOrderedSet([proposal]) },
        ]
        for change in changes {
            #expect(try witnessIssues(Make.address()) { change(&$0) }.errors == [.missingScript])
        }
        #expect(try witnessIssues(Make.address()).isEmpty)
    }

    @Test("Unneeded scripts are refused (72)")
    func extraneous() throws {
        #expect(try witnessIssues(Make.address(), TransactionWitnessSet(plutusV3Script: .list([passing()]))).errors
            == [.extraneousScript])
    }

    @Test("A script that cannot be decoded is refused, wherever the transaction has it (10)")
    func undecodableScript() throws {
        let rule = ScriptWellFormednessRule()
        let bad = PlutusV3Script(data: Data([0x43, 0xFF, 0xFF, 0xFF]))
        for (script, expected) in [(try passing(), []), (bad, [ValidationError.Kind.malformedScript])] {
            #expect(try rule.issues(Make.body(), TransactionWitnessSet(plutusV3Script: .list([script]))).errors == expected)
            let publishing = try Make.body {
                $0.outputs = [Make.output(try Make.address(), 9_800_000, script: .plutusV3Script(script))]
            }
            #expect(try rule.issues(publishing).errors == expected)
        }
    }

    @Test("Each script is hashed once, however many inputs it could belong to (62)")
    func linearWork() throws {
        /// The best of three, for `count` inputs that each have their own V2 reference script.
        func time(_ count: Int) throws -> Duration {
            let resolved = try (0..<count).map { index in
                let bytes = withUnsafeBytes(of: UInt32(index).bigEndian) { Data($0) }
                let script = ScriptType.plutusV2Script(PlutusV2Script(data: bytes + Data(count: 2_000)))
                return UTxO(input: Make.input(0xA1, UInt16(index)), output: Make.output(
                    try Make.address(script: hash(script)), 10_000_000, script: script))
            }
            let body = try Make.body { $0.inputs = .list(resolved.map(\.input)) }
            let context = ValidationContext(resolvedInputs: resolved)
            return try (0..<3).map { _ in
                try ContinuousClock().measure { _ = try WitnessRule().issues(body, TransactionWitnessSet(), context) }
            }.min()!
        }
        // Eight times the inputs is about 8 times the work; by input and script it would be 64.
        #expect(try time(400) < time(50) * 24)
    }

    // MARK: Datums

    @Test("Datums match by the bytes they are written as (27)")
    func datumBytes() throws {
        let script = try passing()
        let address = try Make.address(script: hash(.plutusV3Script(script)))
        // 42 in three bytes, and in two.
        for (written, named, expected) in [
            ("19002a", "19002a", []), ("c2412a", "c2412a", []),
            ("19002a", "182a", [ValidationError.Kind.extraneousDatum, .missingDatum]),
        ] as [(String, String, [ValidationError.Kind])] {
            // {4: [datum]}
            let witnesses = try TransactionWitnessSet.fromCBOR(data: #require(Data(hexString: "a10481" + written)))
            var full = witnesses
            full.plutusV3Script = .list([script])
            full.redeemers = .list([redeemer()])
            let name = try DatumHash(payload: #require(Data(hexString: named)).blake2b256())
            let errors = try witnessIssues(address, datum: DatumOption(datum: name), full).errors
            #expect(Set(errors.map { "\($0)" }) == Set(expected.map { "\($0)" }), "\(written) as \(named)")
        }
    }

    @Test("A V3 input's datum hash needs its datum, one without is fine (33)")
    func v3Datum() throws {
        let script = try passing()
        let address = try Make.address(script: hash(.plutusV3Script(script)))
        let datum = PlutusData.bigInt(.int(1))
        func witnesses(_ datums: [PlutusData]) -> TransactionWitnessSet {
            TransactionWitnessSet(
                plutusData: datums.isEmpty ? nil : .list(datums), redeemers: .list([redeemer()]),
                plutusV3Script: .list([script]))
        }
        let named = DatumOption(datum: try datum.hash())
        #expect(try witnessIssues(address, witnesses([])).errors == [])
        #expect(try witnessIssues(address, datum: named, witnesses([])).errors == [.missingDatum])
        #expect(try witnessIssues(address, datum: named, witnesses([datum])).errors == [])
    }

    @Test("A datum that an output or reference input names is allowed, any other refused (32)")
    func supplementalDatum() throws {
        let datum = PlutusData.bigInt(.int(1))
        let named = DatumOption(datum: try datum.hash())
        let witnesses = TransactionWitnessSet(plutusData: .list([datum]))
        let holder = UTxO(input: Make.input(0xA2), output: Make.output(try Make.address(), 5_000_000, datum: named))
        #expect(try witnessIssues(Make.address(), witnesses).errors == [.extraneousDatum])
        #expect(try witnessIssues(Make.address(), witnesses) {
            $0.outputs = [Make.output(try Make.address(), 9_800_000, datum: named)]
        }.isEmpty)
        #expect(try witnessIssues(Make.address(), witnesses) {
            $0.collateralReturn = Make.output(try Make.address(), 1_000_000, datum: named)
        }.isEmpty)
        #expect(try witnessIssues(Make.address(), witnesses, others: [holder]) { $0.referenceInputs = .list([holder.input]) }
            .isEmpty)
    }

    // MARK: Script data hash

    @Test("The languages of every script that runs count, and an unseen script is not a mismatch (11, 18)")
    func scriptDataHash() throws {
        let script = ScriptType.plutusV3Script(try passing())
        let policy = try hash(script)
        let holder = UTxO(input: Make.input(0xA2), output: Make.output(try Make.address(), 5_000_000, script: script))
        let resolved = try Make.resolved() + [holder]
        let proposal = try Make.proposal(.treasuryWithdrawalsAction(TreasuryWithdrawalsAction(
            withdrawals: [Make.account(9): 5], policyHash: PolicyHash(payload: policy.payload))))
        let drep = DRepCredential(credential: .scriptHash(policy))
        let changes: [(RedeemerTag, (inout TransactionBody) -> Void)] = [
            (.proposing, { $0.proposalProcedures = NonEmptyOrderedSet([proposal]) }),
            (.cert, { $0.certificates = try? .list([.updateDRep(UpdateDRep(drepCredential: drep))]) }),
        ]
        for (tag, change) in changes {
            let witnesses = TransactionWitnessSet(redeemers: .list([redeemer(tag)]))
            var body = try Make.body { $0.referenceInputs = .list([holder.input]); change(&$0) }
            // What the ledger computes: the V3 cost model is in it.
            let parameters = try loadProtocolParams()
            body.scriptDataHash = try SwiftCardanoTxValidator.Utils.scriptDataHash(
                witnessSet: witnesses, protocolParams: parameters, transaction: Make.transaction(body, witnesses),
                resolvedInputs: resolved)
            let without = try SwiftCardanoTxValidator.Utils.scriptDataHash(
                witnessSet: witnesses, protocolParams: parameters,
                transaction: Make.transaction(Make.body(), witnesses), resolvedInputs: resolved)
            #expect(body.scriptDataHash != without)
            let rule = ScriptIntegrityRule()
            #expect(try rule.issues(body, witnesses, ValidationContext(resolvedInputs: resolved), parameters).isEmpty)
            #expect(try rule.issues(body, witnesses, ValidationContext(resolvedInputs: Make.resolved()), parameters).errors
                == [])
            body.scriptDataHash = without
            #expect(try rule.issues(body, witnesses, ValidationContext(resolvedInputs: resolved), parameters).errors
                == [.scriptDataHashMismatch])
        }
    }

    // MARK: Native script shapes

    @Test("An n-of-k that asks for a negative number passes, as in the ledger (58)")
    func negativeCount() async throws {
        let script = NativeScript.scriptNofK(ScriptNofK(
            required: -1, scripts: [.scriptPubkey(ScriptPubkey(keyHash: Make.key(1)))]))
        let body = try Make.body { $0.mint = MultiAsset([try hash(.nativeScript(script)): Asset([AssetName(from: "A"): 1])]) }
        let report = try await TxValidator().validatePhase1(
            transaction: Make.transaction(body, TransactionWitnessSet(nativeScripts: .list([script]))),
            protocolParams: Make.parameters(), context: ValidationContext(resolvedInputs: Make.resolved()))
        #expect(!report.phase1Result.errors.contains { $0.kind == .nativeScriptFailed })
    }

    @Test("A native script nested as deep as a transaction can hold runs on a small stack (59)")
    func deepScript() throws {
        for shape in 0..<3 {
            var script = NativeScript.scriptPubkey(ScriptPubkey(keyHash: Make.key(1)))
            for _ in 0..<5_380 {
                script = switch shape {
                case 0: .scriptAll(ScriptAll(scripts: [script]))
                case 1: .scriptAny(ScriptAny(scripts: [script]))
                default: .scriptNofK(ScriptNofK(required: 1, scripts: [script]))
                }
            }
            let hash = try self.hash(.nativeScript(script))
            let body = try Make.body { $0.mint = MultiAsset([hash: Asset([AssetName(from: "A"): 1])]) }
            let transaction = Make.transaction(body, TransactionWitnessSet(nativeScripts: .list([script])))
            let context = ValidationContext(resolvedInputs: try Make.resolved())
            let parameters = try Make.parameters()
            nonisolated(unsafe) var kinds: [ValidationError.Kind]?
            nonisolated(unsafe) let input = (transaction, context, parameters)
            let done = DispatchSemaphore(value: 0)
            let thread = Thread {
                kinds = (try? WitnessRule().validate(
                    transaction: input.0, context: input.1, protocolParams: input.2))?.errors
                _ = try? SignedSize.of(input.0, context: input.1)
                done.signal()
            }
            thread.stackSize = 512 * 1024
            thread.start()
            done.wait()
            #expect(kinds == [.nativeScriptFailed])
        }
    }
}

private extension Data {
    /// Blake2b-256, the ledger's datum hash.
    func blake2b256() throws -> Data { try SwiftCardanoTxValidator.Utils.blake2b256(self) }
}
