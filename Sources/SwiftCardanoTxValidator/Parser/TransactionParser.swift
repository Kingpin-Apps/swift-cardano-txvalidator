import Foundation
import SwiftCardanoCore

/// Parses raw Cardano transaction CBOR into structured types.
public struct TransactionParser: Sendable {

    public init() {}

    // MARK: - Parse to Transaction

    /// Decode a hex-encoded CBOR string to a `Transaction`.
    ///
    /// See ``parse(cborBytes:)`` for which era's rules it is read by.
    /// - Throws: `TxValidatorError.malformedCBOR` wrapping the underlying decode error.
    public func parse(cborHex: String) throws -> Transaction {
        try decode(cborHex: cborHex).transaction
    }

    /// Decode raw CBOR bytes to a `Transaction`.
    ///
    /// Each era's ledger reads a transaction by its own rules — a Shelley
    /// body's protocol-parameter update, for one, is no field of a Conway
    /// body. The transaction is read by the latest era whose ledger accepts
    /// it, so a current transaction is read as Conway and an older one as the
    /// era it was submitted in.
    /// - Throws: `TxValidatorError.malformedCBOR` with why the current era
    ///   rejects it, when no era reads it.
    public func parse(cborBytes: Data) throws -> Transaction {
        try decode(cborBytes: cborBytes, from: "bytes").transaction
    }

    /// A transaction, and the era whose ledger reads its bytes.
    struct Decoded {
        let transaction: Transaction
        /// The latest era that reads it.
        let era: Era
        /// Why each later era does not.
        let refusals: [Era: String]

        /// The eras it could belong to: those its contents allow, less the
        /// ones that do not read it.
        var possibleEras: TransactionEraRange {
            let range = transaction.possibleEras
            return TransactionEraRange(earliest: min(range.earliest, era), latest: min(range.latest, era))
        }
    }

    func decode(cborHex: String) throws -> Decoded {
        guard let bytes = Data(hexString: cborHex.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw TxValidatorError.malformedCBOR("Failed to decode transaction from CBOR hex: not hex")
        }
        return try decode(cborBytes: bytes, from: "hex")
    }

    private func decode(cborBytes: Data, from source: String) throws -> Decoded {
        var latestError: (any Error)?
        var refusals: [Era: String] = [:]
        for era in Era.allCases.reversed() where era >= .shelley {
            do {
                return Decoded(
                    transaction: try Transaction.fromCBOR(data: cborBytes, era: era), era: era, refusals: refusals)
            } catch {
                latestError = latestError ?? error
                refusals[era] = "\(error)"
            }
        }
        throw TxValidatorError.malformedCBOR(
            "Failed to decode transaction from CBOR \(source): \(latestError.map { "\($0)" } ?? "no era reads it")"
        )
    }

    // MARK: - Human-readable view

    /// Parse CBOR hex and return a `TransactionView` (human-readable flat model).
    public func view(cborHex: String) throws -> TransactionView {
        try buildView(try decode(cborHex: cborHex))
    }

    func buildView(_ decoded: Decoded) throws -> TransactionView {
        var view = try buildView(transaction: decoded.transaction)
        view.possibleEras = decoded.possibleEras.description
        return view
    }

    /// Build a `TransactionView` from an already-decoded `Transaction`.
    public func buildView(transaction: Transaction) throws -> TransactionView {
        do {
            return try TransactionView.from(transaction)
        } catch let error as TxValidatorError {
            throw error
        } catch {
            throw TxValidatorError.internalError(
                "Failed to build TransactionView: \(error.localizedDescription)"
            )
        }
    }

    // MARK: - Field extraction

    /// Extract all fields of a transaction as a flat list of `FieldView` values:
    /// each field of the body and the witness set that is there.
    public func fields(cborHex: String) throws -> [FieldView] {
        let tx = try parse(cborHex: cborHex)
        return try extractFields(from: tx)
    }

    private func extractFields(from tx: Transaction) throws -> [FieldView] {
        var fields: [FieldView] = []
        let body = tx.transactionBody

        fields.append(FieldView(path: "transaction_body.tx_id", value: "\(try body.id)"))
        fields.append(FieldView(path: "transaction_body.fee", value: "\(body.fee) lovelace"))
        fields.append(FieldView(path: "transaction.valid", value: "\(tx.valid)"))

        if let ttl = body.ttl {
            fields.append(FieldView(path: "transaction_body.ttl", value: "\(ttl)"))
        }
        if let start = body.validityStart {
            fields.append(FieldView(path: "transaction_body.validity_start_interval", value: "\(start)"))
        }
        if let hash = body.scriptDataHash {
            fields.append(FieldView(path: "transaction_body.script_data_hash", value: "\(hash)"))
        }
        if let netId = body.networkId {
            fields.append(FieldView(path: "transaction_body.network_id", value: "\(netId)"))
        }
        if let totalCol = body.totalCollateral {
            fields.append(FieldView(path: "transaction_body.total_collateral", value: "\(totalCol) lovelace"))
        }

        func add(_ path: String, _ value: String, raw: String? = nil) {
            fields.append(FieldView(path: path, value: value, raw: raw))
        }
        func add(_ path: String, _ inputs: [TransactionInput]) {
            for (i, input) in inputs.enumerated() { add("\(path)[\(i)]", "\(input.transactionId)#\(input.index)") }
        }
        func add(_ path: String, _ assets: MultiAsset) {
            let quantities = assets.data.flatMap { policy, asset in
                asset.data.map { (name: "\(policy.payload.toHex).\($0.key.payload.toHex)", quantity: $0.value) }
            }
            for (name, quantity) in quantities.sorted(by: { $0.name < $1.name }) {
                add("\(path)[\(name)]", "\(quantity)")
            }
        }
        func add(_ path: String, _ output: TransactionOutput) throws {
            add("\(path).address", (try? output.address.toBech32()) ?? output.address.toBytes().toHex)
            add("\(path).amount", "\(output.amount.coin) lovelace")
            add("\(path).assets", output.amount.multiAsset)
            switch output.datumOption?.datum {
            case .data(let datum)?: add("\(path).datum", "inline", raw: try datum.toCBORData().toHex)
            case .datumHash(let hash)?: add("\(path).datum_hash", hash.payload.toHex)
            case nil: output.datumHash.map { add("\(path).datum_hash", $0.payload.toHex) }
            }
            if let script = output.script { add("\(path).script_ref", try scriptHash(script: script).payload.toHex) }
        }

        add("transaction_body.inputs", body.inputs.asArray)
        add("transaction_body.reference_inputs", body.referenceInputs?.asList ?? [])
        add("transaction_body.collateral", body.collateral?.asList ?? [])
        for (i, output) in body.outputs.enumerated() { try add("transaction_body.outputs[\(i)]", output) }
        if let output = body.collateralReturn { try add("transaction_body.collateral_return", output) }
        if let mint = body.mint { add("transaction_body.mint", mint) }
        for (i, signer) in (body.requiredSigners?.asList ?? []).enumerated() {
            add("transaction_body.required_signers[\(i)]", signer.payload.toHex)
        }
        if let hash = body.auxiliaryDataHash { add("transaction_body.auxiliary_data_hash", "\(hash)") }

        for (i, withdrawal) in DetailViews.withdrawals(body).enumerated() {
            add("transaction_body.withdrawals[\(i)]", "\(withdrawal.rewardAddress): \(withdrawal.lovelace) lovelace")
        }
        for certificate in try DetailViews.certificates(body) {
            let path = "transaction_body.certificates[\(certificate.index)]"
            add(path, certificate.summary)
            add("\(path).kind", certificate.kind)
            certificate.credential.map { add("\(path).credential", $0) }
            certificate.pool.map { add("\(path).pool", $0) }
            certificate.drep.map { add("\(path).drep", $0) }
            certificate.deposit.map { add("\(path).deposit", "\($0) lovelace") }
            certificate.anchorURL.map { add("\(path).anchor", $0, raw: certificate.anchorHash) }
            for detail in certificate.details ?? [] { add("\(path).\(detail.path)", detail.value, raw: detail.raw) }
        }
        for (i, vote) in DetailViews.votes(body).enumerated() {
            add("transaction_body.voting_procedures[\(i)]",
                "\(vote.voterRole) \(vote.voter) votes \(vote.vote) on \(vote.govActionId)")
            vote.anchorURL.map { add("transaction_body.voting_procedures[\(i)].anchor", $0, raw: vote.anchorHash) }
        }
        for proposal in DetailViews.proposals(body) {
            let path = "transaction_body.proposal_procedures[\(proposal.index)]"
            add(path, proposal.actionType)
            add("\(path).deposit", "\(proposal.deposit) lovelace")
            add("\(path).reward_account", proposal.returnAddress)
            add("\(path).anchor", proposal.anchorURL, raw: proposal.anchorHash)
            for (i, withdrawal) in (proposal.treasuryWithdrawals ?? []).enumerated() {
                add("\(path).withdrawals[\(i)]", "\(withdrawal.rewardAddress): \(withdrawal.lovelace) lovelace")
            }
            for detail in proposal.details ?? [] { add("\(path).\(detail.path)", detail.value, raw: detail.raw) }
        }
        if let treasury = body.currentTreasuryAmount {
            add("transaction_body.current_treasury_amount", "\(treasury) lovelace")
        }
        if let donation = body.treasuryDonation { add("transaction_body.treasury_donation", "\(donation.value) lovelace") }
        for detail in DetailViews.update(body.update) ?? [] {
            add("transaction_body.update.\(detail.path)", detail.value, raw: detail.raw)
        }

        let witnesses = tx.transactionWitnessSet
        for (i, witness) in (witnesses.vkeyWitnesses?.asList ?? []).enumerated() {
            add("transaction_witness_set.vkey_witnesses[\(i)]",
                RequiredWitnesses.keyHash(witness.vkey.payload) ?? "unknown key", raw: witness.signature.toHex)
        }
        for (i, _) in (witnesses.bootstrapWitness?.asList ?? []).enumerated() {
            add("transaction_witness_set.bootstrap_witnesses[\(i)]", "Byron witness")
        }
        for (i, script) in DetailViews.scripts(witnesses).enumerated() {
            add("transaction_witness_set.scripts[\(i)]", "\(script.language) \(script.hash), \(script.size) bytes")
        }
        for (i, datum) in try DetailViews.datums(witnesses).enumerated() {
            add("transaction_witness_set.plutus_data[\(i)]", datum.hash, raw: datum.cborHex)
        }
        for redeemer in DetailViews.redeemers(tx) {
            let units = redeemer.exUnits.map { ", \($0.memory) memory, \($0.steps) steps" } ?? ""
            add("transaction_witness_set.redeemers[\(redeemer.position)]",
                "\(redeemer.tag)[\(redeemer.index)]\(units)", raw: redeemer.dataCBORHex)
        }
        if let data = tx.auxiliaryData { add("auxiliary_data", "present", raw: try data.toCBORData().toHex) }

        return fields
    }
}

// MARK: - Library-level errors

public enum TxValidatorError: Error, Sendable {
    case malformedCBOR(String)
    case internalError(String)
    case phase2UnavailableNoChainContext
    case notImplemented(String)

    public var localizedDescription: String {
        switch self {
        case .malformedCBOR(let msg):        return "Malformed CBOR: \(msg)"
        case .internalError(let msg):        return "Internal error: \(msg)"
        case .phase2UnavailableNoChainContext: return "Phase-2 validation requires a ChainContext"
        case .notImplemented(let msg):       return "Not implemented: \(msg)"
        }
    }
}
