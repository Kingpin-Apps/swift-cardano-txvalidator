import Foundation
import SwiftCardanoCore
import SwiftCardanoUPLC

/// Phase-1 structural checks on the transaction witness set.
///
/// Everything a script has to agree to counts: spending inputs, minting
/// policies, withdrawals, certificates, votes, and the guardrails script that a
/// proposal names. Scripts come from the witness set and, from Babbage on, from
/// the reference scripts on spending and reference inputs.
///
/// Checks (all purely structural — no chain state required beyond resolved inputs):
/// - Missing script — a script that is needed must be in the witness set or be a
///   reference script
/// - Extraneous script — a script in the witness set that is not needed, or that a
///   reference script already provides
/// - Native script evaluation — each needed native script's timelock / multisig
///   predicates are checked against the transaction body
/// - Missing datum — a Plutus-locked spending input that names a datum by its hash must
///   have it in the witness set, and one locked by a PlutusV1/V2 script must have a datum
/// - Extraneous datum — a datum in the witness set that no Plutus-locked spending input,
///   output or reference input names
/// - Missing redeemer — each thing a Plutus script has to agree to needs a redeemer
/// - Extraneous redeemer — a redeemer that points at nothing a Plutus script has to
///   agree to
///
/// The ledger refuses a transaction for each of these. Those that say something is
/// not needed rest on knowing all that is, which is read off the resolved inputs. When
/// one cannot be resolved — the normal state of a transaction whose inputs are already
/// spent — they are withheld and reported as not performed, rather than accusing the
/// transaction of carrying something spare.
public struct WitnessRule: ValidationRule {
    public let name = "witness"

    public init() {}

    public func validate(
        transaction: Transaction,
        context: ValidationContext,
        protocolParams: ProtocolParameters
    ) throws -> [ValidationError] {

        let body = transaction.transactionBody
        let witnesses = transaction.transactionWitnessSet
        let era = context.era ?? .conway
        let scripts = try TransactionScripts(transaction, context: context)

        // The first place that needs each script.
        var needed: [String: String] = [:]
        for purpose in scripts.purposes where needed[purpose.scriptHash] == nil {
            needed[purpose.scriptHash] = purpose.fieldPath
        }

        var issues: [ValidationError] = []
        /// Findings that only hold if everything the transaction needs is known.
        var unusedFindings: [ValidationError] = []

        // -----------------------------------------------------------------------
        // MARK: 1. Missing scripts
        // -----------------------------------------------------------------------
        // From Babbage on, a script may also be a reference script on any
        // spending or reference input. While one of those is unresolved, a
        // script not found may be sitting in it, so its absence is reported as
        // a warning rather than an error.
        for (hash, fieldPath) in needed.sorted(by: { $0.key < $1.key }) where scripts.script(hash) == nil {
            if era < .babbage || scripts.sourcesAreKnown {
                issues.append(ValidationError(
                    kind: .missingScript,
                    fieldPath: fieldPath,
                    message: "Script \(hash) is required but not present in the witness "
                        + "set or as an inline reference script in any resolved spending or reference input.",
                    hint: "Include the script in the witness set "
                        + "or provide a reference input with the script inline."
                ))
            } else {
                issues.append(ValidationError(
                    kind: .missingScript,
                    fieldPath: fieldPath,
                    message: "Script \(hash) is required and is not in the witness set; "
                        + "it may be a reference script on an input that was not resolved.",
                    hint: "Resolve every spending and reference input to confirm the script is available.",
                    isWarning: true
                ))
            }
        }

        // -----------------------------------------------------------------------
        // MARK: 2. Extraneous scripts
        // -----------------------------------------------------------------------
        for hash in scripts.witnesses.keys.sorted() {
            if needed[hash] == nil {
                unusedFindings.append(ValidationError(
                    kind: .extraneousScript,
                    fieldPath: "transaction_witness_set.scripts",
                    message: "Script \(hash) is present in the witness set but nothing "
                        + "in the transaction needs it.",
                    hint: "Remove unreferenced scripts from the witness set."
                ))
            } else if scripts.references[hash] != nil {
                issues.append(ValidationError(
                    kind: .extraneousScript,
                    fieldPath: "transaction_witness_set.scripts",
                    message: "Script \(hash) is present in the witness set although a spending or "
                        + "reference input already provides it as a reference script.",
                    hint: "Remove the script from the witness set."
                ))
            }
        }

        // -----------------------------------------------------------------------
        // MARK: 3. Native script evaluation
        // -----------------------------------------------------------------------
        let signed = Set((witnesses.vkeyWitnesses?.asList ?? []).compactMap {
            RequiredWitnesses.keyHash($0.vkey.payload)
        })
        for (hash, fieldPath) in needed.sorted(by: { $0.key < $1.key }) {
            guard case .nativeScript(let script)? = scripts.script(hash),
                !script.isSatisfied(signedBy: signed, validFrom: body.validityStart, validUntil: body.ttl)
            else { continue }
            issues.append(ValidationError(
                kind: .nativeScriptFailed,
                fieldPath: fieldPath,
                message: "Native script \(hash) evaluation failed: "
                    + failReason(script, body: body, signed: signed),
                hint: "Ensure the transaction satisfies all script conditions: "
                    + "required signatures are present and validity interval bounds match timelock bounds."
            ))
        }

        // -----------------------------------------------------------------------
        // MARK: 4. Datums
        // -----------------------------------------------------------------------
        // The ledger knows a datum by the hash of its bytes as written.
        let witnessedDatums = (try witnesses.plutusDataHashes() ?? []).map { $0.payload.toHex }
        var knownDatums = Set<String>()

        for (i, input) in body.inputs.asArray.enumerated() {
            guard let output = context.output(of: input),
                case .scriptHash(let scriptHash)? = output.address.paymentPart
            else { continue }
            let hash = scriptHash.payload.toHex
            guard let script = scripts.script(hash), let version = Utils.plutusVersion(of: script) else {
                // Whether its datum is needed depends on the script's language.
                if let datumHash = datumHash(of: output), scripts.script(hash) == nil { knownDatums.insert(datumHash) }
                continue
            }

            let name = "\(input.transactionId)#\(input.index)"
            if let datumHash = datumHash(of: output) {
                knownDatums.insert(datumHash)
                if !witnessedDatums.contains(datumHash) {
                    issues.append(ValidationError(
                        kind: .missingDatum,
                        fieldPath: "transaction_body.inputs[\(i)]",
                        message: "Input \(name) references datum hash \(datumHash) "
                            + "but no matching datum is present in the transaction witness set.",
                        hint: "Include the datum bytes corresponding to hash \(datumHash) "
                            + "in the transaction witness set, or use an inline datum."
                    ))
                }
            } else if version < 3, !(era >= .babbage && hasInlineDatum(output)) {
                // A PlutusV3 script can be spent from without a datum.
                issues.append(ValidationError(
                    kind: .missingDatum,
                    fieldPath: "transaction_body.inputs[\(i)]",
                    message: "Script-locked input \(name) (script \(hash)) requires a datum "
                        + "but its output has none, inline or by hash.",
                    hint: "A PlutusV1 or PlutusV2 script cannot be spent from an output without a datum."
                ))
            }
        }

        // A datum may also be there for a script to read: one that an output
        // or, from Babbage on, a reference input names by its hash.
        var readable = body.outputs + (body.collateralReturn.map { [$0] } ?? [])
        if era >= .babbage {
            readable += (body.referenceInputs?.asList ?? []).compactMap(context.output)
        }
        knownDatums.formUnion(readable.compactMap(datumHash))
        let datumSourcesAreKnown = scripts.sourcesAreKnown
        var unknownDatums: [ValidationError] = []
        for hash in witnessedDatums where !knownDatums.contains(hash) {
            unknownDatums.append(ValidationError(
                kind: .extraneousDatum,
                fieldPath: "transaction_witness_set.plutusData",
                message: "Datum with hash \(hash) is present in the witness set but "
                    + "no Plutus-locked spending input, output or reference input names it.",
                hint: "Remove unreferenced datums from the witness set."
            ))
        }

        // -----------------------------------------------------------------------
        // MARK: 5. Redeemers
        // -----------------------------------------------------------------------
        let plutusPurposes = scripts.purposes.filter {
            scripts.script($0.scriptHash).flatMap(Utils.plutusVersion) != nil
        }
        // A redeemer for a script that was not found may be right.
        let expected = Set(plutusPurposes.map(\.pointer)).union(scripts.missing.map(\.pointer))
        let redeemers = PhaseTwo.redeemers(of: transaction)
        let present = Set(redeemers.compactMap { redeemer in
            redeemer.tag.map { RedeemerPointer(tag: $0, index: redeemer.index) }
        })

        for purpose in plutusPurposes where !present.contains(purpose.pointer) {
            issues.append(.missingRedeemer(scriptHash: purpose.scriptHash, pointer: purpose.pointer))
        }
        for pointer in present.subtracting(expected).sorted(by: { "\($0)" < "\($1)" }) {
            unusedFindings.append(ValidationError(
                kind: .extraneousRedeemer,
                fieldPath: "transaction_witness_set.redeemers",
                message: "Redeemer \(pointer) is present in the witness set but no Plutus script "
                    + "has to agree to what it points at.",
                hint: "Remove the redeemer, or correct its tag and index."
            ))
        }

        // -----------------------------------------------------------------------
        // MARK: 6. Report the "unused" findings only if they can be trusted
        // -----------------------------------------------------------------------
        var withheld: [ValidationError] = []
        if scripts.unresolvedSpendingInputs.isEmpty {
            issues.append(contentsOf: unusedFindings)
        } else {
            withheld += unusedFindings
        }
        if datumSourcesAreKnown {
            issues.append(contentsOf: unknownDatums)
        } else {
            withheld += unknownDatums
        }
        if !withheld.isEmpty {
            // Each of these would have accused the transaction of carrying
            // something it does not need, on the strength of inputs we never saw.
            // One honest note replaces them.
            let unresolved = scripts.unresolvedSpendingInputs + scripts.unresolvedReferenceInputs
            let names = unresolved.map { "\($0.transactionId)#\($0.index)" }.joined(separator: ", ")
            let kinds = Set(withheld.map { $0.kind.description }).sorted().joined(separator: ", ")
            issues.append(ValidationError(
                kind: .cannotCheckUnusedWitnesses,
                fieldPath: "transaction_witness_set",
                message: "\(withheld.count) unused-witness check(s) were not performed "
                    + "(\(kinds)): \(unresolved.count) input(s) could not "
                    + "be resolved (\(names)), so what this transaction requires is not fully "
                    + "known. Nothing here has been shown to be unnecessary.",
                hint: "Resolve the inputs against a chain context that still has them — a UTxO "
                    + "that has already been spent is not returned by every backend.",
                isWarning: true
            ))
        }

        return issues
    }

    // MARK: - Helpers

    /// The hash (hex) by which an output names its datum, if it does.
    private func datumHash(of output: TransactionOutput) -> String? {
        if let option = output.datumOption {
            guard case .datumHash(let hash) = option.datum else { return nil }
            return hash.payload.toHex
        }
        // Before Babbage, and from chain backends that fill in this field.
        return output.datumHash?.payload.toHex
    }

    private func hasInlineDatum(_ output: TransactionOutput) -> Bool {
        if case .data? = output.datumOption?.datum { true } else { false }
    }

    /// A human-readable reason why a native script failed.
    private func failReason(_ script: NativeScript, body: TransactionBody, signed: Set<String>) -> String {
        switch script {
        case .scriptPubkey(let key):
            return "required key \(key.keyHash.payload.toHex) is not in the witness set"
        case .scriptAll:
            return "one or more sub-scripts of 'all' failed"
        case .scriptAny:
            return "no sub-script of 'any' succeeded"
        case .scriptNofK(let nOfK):
            let passed = nOfK.scripts.count {
                $0.isSatisfied(signedBy: signed, validFrom: body.validityStart, validUntil: body.ttl)
            }
            return "\(passed) of \(nOfK.required) required sub-scripts passed"
        case .invalidBefore(let bound):
            return "validityStart (\(body.validityStart.map { "\($0)" } ?? "nil")) must be >= \(bound.slot)"
        case .invalidHereAfter(let bound):
            return "ttl (\(body.ttl.map { "\($0)" } ?? "nil")) must be <= \(bound.slot)"
        }
    }
}

extension ValidationError {
    /// The finding for a Plutus script that has to run and has no redeemer.
    /// Phase 1 and phase 2 both find it, so both say it in the same words.
    static func missingRedeemer(scriptHash: String, pointer: RedeemerPointer) -> ValidationError {
        ValidationError(
            kind: .missingRedeemer,
            fieldPath: "transaction_witness_set.redeemers",
            message: "Script \(scriptHash) must run for \(pointer), but the transaction has no redeemer for it.",
            hint: "Add a redeemer for each thing a Plutus script has to agree to."
        )
    }
}
