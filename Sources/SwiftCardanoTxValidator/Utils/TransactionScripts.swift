import Foundation
import SwiftCardanoCore

/// One thing in a transaction that a script has to agree to.
struct ScriptPurpose: Sendable {
    /// The tag and index a redeemer for it carries. The index counts through
    /// the ledger's order for the tag, which is not always the written one.
    let tag: RedeemerTag
    let index: Int
    /// The hash of the script, in hex.
    let scriptHash: String
    /// Where the transaction names it.
    let fieldPath: String

    var pointer: RedeemerPointer { RedeemerPointer(tag: tag, index: index) }
}

struct RedeemerPointer: Hashable, Sendable, CustomStringConvertible {
    let tag: RedeemerTag
    let index: Int

    var description: String { "\(tag.description())[\(index)]" }
}

extension ScriptPurpose {
    /// Everything in `body` that a script has to agree to.
    ///
    /// A spending input counts once `output` knows its address.
    static func all(
        in body: TransactionBody, output: (TransactionInput) -> TransactionOutput?
    ) -> [ScriptPurpose] {
        var purposes: [ScriptPurpose] = []

        // The ledger numbers a set of inputs by transaction id, then index.
        var seen = Set<InputReference>()
        let inputs = body.inputs.asArray.enumerated()
            .filter { seen.insert(InputReference($0.element)).inserted }
            .sorted { lhs, rhs in
                let (l, r) = (lhs.element, rhs.element)
                return l.transactionId.payload == r.transactionId.payload
                    ? l.index < r.index
                    : l.transactionId.payload.lexicographicallyPrecedes(r.transactionId.payload)
            }
        for (index, input) in inputs.enumerated() {
            guard case .scriptHash(let hash)? = output(input.element)?.address.paymentPart else { continue }
            purposes.append(ScriptPurpose(
                tag: .spend, index: index, scriptHash: hash.payload.toHex,
                fieldPath: "transaction_body.inputs[\(input.offset)]"))
        }

        // A minting policy is a script hash by definition.
        let policies = (body.mint.map { Array($0.data.keys) } ?? []).enumerated()
            .sorted { $0.element.payload.lexicographicallyPrecedes($1.element.payload) }
        for (index, policy) in policies.enumerated() {
            purposes.append(ScriptPurpose(
                tag: .mint, index: index, scriptHash: policy.element.payload.toHex,
                fieldPath: "transaction_body.mint.policy[\(policy.offset)]"))
        }

        for (index, certificate) in (body.certificates?.asList ?? []).enumerated() {
            guard let hash = script(of: certificate) else { continue }
            purposes.append(ScriptPurpose(
                tag: .cert, index: index, scriptHash: hash.payload.toHex,
                fieldPath: "transaction_body.certificates[\(index)]"))
        }

        for (index, account) in DetailViews.orderedAccounts(body.withdrawals).enumerated()
        where Utils.isRewardAccount(account) && account[account.startIndex] & 0x10 != 0 {
            purposes.append(ScriptPurpose(
                tag: .reward, index: index, scriptHash: account.dropFirst().toHex,
                fieldPath: "transaction_body.withdrawals"))
        }

        // Typed on its own line: Swift before 6.4 does not infer it inside the loop's pattern.
        let voters: [Voter] = body.votingProcedures.map(DetailViews.orderedVoters) ?? []
        for (index, voter) in voters.enumerated() {
            switch voter.credential {
            case .constitutionalCommitteeHotScriptHash(let hash), .drepScriptHash(let hash):
                purposes.append(ScriptPurpose(
                    tag: .voting, index: index, scriptHash: hash.payload.toHex,
                    fieldPath: "transaction_body.voting_procedures"))
            case .constitutionalCommitteeHotKeyhash, .drepKeyhash, .stakePoolKeyhash:
                break
            }
        }

        for (index, proposal) in (body.proposalProcedures?.elementsOrdered ?? []).enumerated() {
            let policy: ScriptHash?
            switch proposal.govAction {
            case .parameterChangeAction(let action): policy = action.policyHash
            case .treasuryWithdrawalsAction(let action): policy = action.policyHash
            case .hardForkInitiationAction, .noConfidence, .updateCommittee, .newConstitution, .infoAction:
                policy = nil
            }
            guard let policy else { continue }
            purposes.append(ScriptPurpose(
                tag: .proposing, index: index, scriptHash: policy.payload.toHex,
                fieldPath: "transaction_body.proposal_procedures[\(index)]"))
        }
        return purposes
    }

    /// The script a certificate needs, or `nil` when it needs none.
    ///
    /// There is no default case, so that a new kind of certificate has to be
    /// decided on here.
    private static func script(of certificate: Certificate) -> ScriptHash? {
        let credential: CredentialType
        switch certificate {
        // The registration without a deposit asks no witness of anyone.
        case .stakeRegistration: return nil
        case .stakeDeregistration(let c): credential = c.stakeCredential.credential
        case .stakeDelegation(let c): credential = c.stakeCredential.credential
        case .register(let c): credential = c.stakeCredential.credential
        case .unregister(let c): credential = c.stakeCredential.credential
        case .voteDelegate(let c): credential = c.stakeCredential.credential
        case .stakeVoteDelegate(let c): credential = c.stakeCredential.credential
        case .stakeRegisterDelegate(let c): credential = c.stakeCredential.credential
        case .voteRegisterDelegate(let c): credential = c.stakeCredential.credential
        case .stakeVoteRegisterDelegate(let c): credential = c.stakeCredential.credential
        case .registerDRep(let c): credential = c.drepCredential.credential
        case .unRegisterDRep(let c): credential = c.drepCredential.credential
        case .updateDRep(let c): credential = c.drepCredential.credential
        case .authCommitteeHot(let c): credential = c.committeeColdCredential.credential
        case .resignCommitteeCold(let c): credential = c.committeeColdCredential.credential
        // Signed for by keys alone.
        case .poolRegistration, .poolRetirement, .genesisKeyDelegation, .moveInstantaneousRewards: return nil
        }
        guard case .scriptHash(let hash) = credential else { return nil }
        return hash
    }
}

/// The scripts a transaction needs, and the ones it brings.
struct TransactionScripts {
    /// Everything a script has to agree to, as far as the inputs are known.
    let purposes: [ScriptPurpose]
    /// The scripts in the witness set, by hash in hex.
    let witnesses: [String: ScriptType]
    /// The reference scripts on its spending and reference inputs, by hash in
    /// hex. A script on a collateral input is not available to it.
    let references: [String: ScriptType]
    /// The spending inputs whose UTxO is not known. What they need is not in
    /// ``purposes``, and nothing can be called unneeded.
    let unresolvedSpendingInputs: [TransactionInput]
    /// The reference inputs whose UTxO is not known. A script that was not
    /// found may be on one, or on a spending input.
    let unresolvedReferenceInputs: [TransactionInput]

    init(_ transaction: Transaction, context: ValidationContext) throws {
        let body = transaction.transactionBody
        let era = context.era ?? .conway
        purposes = ScriptPurpose.all(in: body, output: context.output)
        unresolvedSpendingInputs = context.unresolved(body.inputs.asArray)
        unresolvedReferenceInputs = context.unresolved(body.referenceInputs?.asList ?? [])

        var witnesses: [String: ScriptType] = [:]
        for script in Self.witnessScripts(transaction.transactionWitnessSet) where Self.isKnown(script, in: era) {
            witnesses[try scriptHash(script: script).payload.toHex] = script
        }
        self.witnesses = witnesses

        // Reference scripts came with Babbage.
        var references: [String: ScriptType] = [:]
        if era >= .babbage {
            for utxo in Self.scriptSources(of: body, in: context.resolvedInputs) {
                guard let script = utxo.output.script, Self.isKnown(script, in: era) else { continue }
                references[try scriptHash(script: script).payload.toHex] = script
            }
        }
        self.references = references
    }

    /// Whether every place a reference script can be is known.
    var sourcesAreKnown: Bool { unresolvedSpendingInputs.isEmpty && unresolvedReferenceInputs.isEmpty }

    /// The script with a hash, wherever the transaction has it.
    func script(_ hash: String) -> ScriptType? { witnesses[hash] ?? references[hash] }

    /// The native scripts it brings, whether or not it needs them.
    var nativeScripts: [NativeScript] {
        (Array(witnesses.values) + Array(references.values)).compactMap {
            if case .nativeScript(let script) = $0 { script } else { nil }
        }
    }

    /// The needed scripts that were not found.
    var missing: [ScriptPurpose] { purposes.filter { script($0.scriptHash) == nil } }

    static func witnessScripts(_ witnesses: TransactionWitnessSet) -> [ScriptType] {
        (witnesses.nativeScripts?.asList ?? []).map { .nativeScript($0) }
            + (witnesses.plutusV1Script?.asList ?? []).map { .plutusV1Script($0) }
            + (witnesses.plutusV2Script?.asList ?? []).map { .plutusV2Script($0) }
            + (witnesses.plutusV3Script?.asList ?? []).map { .plutusV3Script($0) }
    }

    /// The UTxOs whose reference scripts a transaction can use: those of its
    /// spending and reference inputs, not of its collateral, each once.
    static func scriptSources(of body: TransactionBody, in resolvedInputs: [UTxO]) -> [UTxO] {
        let sources = Set((body.inputs.asArray + (body.referenceInputs?.asList ?? [])).map(InputReference.init))
        var seen = Set<InputReference>()
        return resolvedInputs.filter {
            let reference = InputReference($0.input)
            return sources.contains(reference) && seen.insert(reference).inserted
        }
    }

    /// The bytes of a script as the ledger counts them for a fee and a limit.
    static func size(of script: ScriptType) throws -> Int {
        switch script {
        case .nativeScript(let native): try native.toCBORData().count
        case .plutusV1Script(let plutus): plutus.data.count
        case .plutusV2Script(let plutus): plutus.data.count
        case .plutusV3Script(let plutus): plutus.data.count
        }
    }

    private static func isKnown(_ script: ScriptType, in era: Era) -> Bool {
        switch script {
        case .nativeScript: true
        case .plutusV1Script: era >= .alonzo
        case .plutusV2Script: era >= .babbage
        case .plutusV3Script: era >= .conway
        }
    }
}
