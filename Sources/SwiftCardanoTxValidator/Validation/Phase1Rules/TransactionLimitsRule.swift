import BigInt
import Foundation
import SwiftCardanoCore

/// Validates structural transaction-level size and composition limits.
///
/// Checks (structural, but for the inputs' UTxOs):
/// - Input set must be non-empty
/// - Serialised CBOR size must not exceed `maxTxSize`
/// - Total declared execution units must not exceed `maxTxExecutionUnits`
/// - A reference input must not also appear in the spending input set (protocol
///   versions 9 and 10)
/// - Every spending, collateral and reference input must be in the UTxO set, and
///   not be spent, as far as the context tells
/// - No input may be listed twice (Conway on)
/// - Reference scripts on spending and reference inputs must not add up to more than
///   the ledger allows (Conway on)
public struct TransactionLimitsRule: ValidationRule {
    public let name = "transactionLimits"

    public init() {}

    public func validate(
        transaction: Transaction,
        context: ValidationContext,
        protocolParams: ProtocolParameters
    ) throws -> [ValidationError] {

        let body = transaction.transactionBody
        let witnesses = transaction.transactionWitnessSet
        var issues: [ValidationError] = []

        // 1. Input set must not be empty
        if body.inputs.count == 0 {
            issues.append(ValidationError(
                kind: .inputSetEmpty,
                fieldPath: "transaction_body.inputs",
                message: "Transaction has no spending inputs. At least one input is required.",
                hint: "Add at least one UTxO as a spending input."
            ))
        }

        // 2. Maximum transaction size
        // Once signed: the witnesses still to be added count too.
        if let signedSize = try? SignedSize.of(transaction, context: context) {
            let txSize = signedSize.bytes
            if txSize > protocolParams.maxTxSize {
                let counting = signedSize.missingWitnesses == 0
                    ? "" : ", counting the \(signedSize.missingWitnesses) vkey witnesses still to be added"
                issues.append(ValidationError(
                    kind: .maximumTransactionSizeExceeded,
                    fieldPath: "transaction_body",
                    message: "Transaction serialises to \(txSize) bytes\(counting), exceeding the "
                        + "maximum allowed \(protocolParams.maxTxSize) bytes.",
                    hint: "Reduce the transaction size by removing unnecessary witnesses, "
                        + "datums, or splitting into multiple transactions."
                ))
            }
        }

        // 3. Total declared execution units must not exceed maxTxExecutionUnits
        if let redeemers = witnesses.redeemers {
            // A redeemer may declare any 64-bit number, so the sum may not fit one.
            var totalMem = BigInt(0)
            var totalSteps = BigInt(0)

            switch redeemers {
            case .list(let list):
                for r in list {
                    if let eu = r.exUnits {
                        totalMem  += BigInt(eu.mem)
                        totalSteps += BigInt(eu.steps)
                    }
                }
            case .map(let map):
                for rv in map.dictionary.values {
                    totalMem  += BigInt(rv.exUnits.mem)
                    totalSteps += BigInt(rv.exUnits.steps)
                }
            }

            let maxMem   = BigInt(protocolParams.maxTxExecutionUnits.memory)
            let maxSteps = BigInt(protocolParams.maxTxExecutionUnits.steps)

            if totalMem > maxMem || totalSteps > maxSteps {
                issues.append(ValidationError(
                    kind: .executionUnitsTooLarge,
                    fieldPath: "transaction_witness_set.redeemers",
                    message: "Total declared execution units "
                        + "(mem=\(totalMem), steps=\(totalSteps)) exceed the maximum "
                        + "(mem=\(maxMem), steps=\(maxSteps)).",
                    hint: "Reduce the execution units declared in one or more redeemers, "
                        + "or split the transaction."
                ))
            }
        }

        // 4. Reference inputs must not overlap with spending inputs. The ledger
        //    asks this at protocol versions 9 and 10 only.
        let major = protocolParams.protocolVersion.major
        if major > 8, major < 11, let refInputs = body.referenceInputs {
            let spendingKeys = Set(body.inputs.asArray.map { "\($0.transactionId)#\($0.index)" })
            for (i, refInput) in refInputs.asList.enumerated() {
                let key = "\(refInput.transactionId)#\(refInput.index)"
                if spendingKeys.contains(key) {
                    issues.append(ValidationError(
                        kind: .referenceInputOverlapsWithInput,
                        fieldPath: "transaction_body.reference_inputs[\(i)]",
                        message: "Reference input \(key) is also listed as a spending input.",
                        hint: "At protocol versions 9 and 10 an input can appear in either the spending set or the reference set, not both."
                    ))
                }
            }
        }

        // 5. Every input the transaction names, in any set, has to be in the
        //    UTxO set. The context tells which were looked up and are not
        //    there, and which are spent. A context that says neither but
        //    resolved some inputs was to resolve them all.
        let missing = Set(context.missingInputRefs.map(InputReference.init))
        let spent = Set(context.spentInputRefs.map(InputReference.init))
        let conway = (context.era ?? .conway) >= .conway
        let sets: [(name: String, path: String, inputs: [TransactionInput])] = [
            ("Spending", "inputs", body.inputs.asArray),
            ("Collateral", "collateral", body.collateral?.asList ?? []),
            ("Reference", "reference_inputs", body.referenceInputs?.asList ?? []),
        ]
        for set in sets {
            var listed = Set<InputReference>()
            for (i, input) in set.inputs.enumerated() {
                let key = "\(input.transactionId)#\(input.index)"
                let reference = InputReference(input)
                let path = "transaction_body.\(set.path)[\(i)]"
                guard listed.insert(reference).inserted else {
                    if conway {
                        issues.append(ValidationError(
                            kind: .badInput,
                            fieldPath: path,
                            message: "\(set.name) input \(key) is listed more than once, "
                                + "which the ledger refuses from Conway on.",
                            hint: "List each input once."
                        ))
                    }
                    continue
                }
                if spent.contains(reference) {
                    issues.append(ValidationError(
                        kind: .inputAlreadySpent,
                        fieldPath: path,
                        message: "\(set.name) input \(key) has already been spent on-chain.",
                        hint: "Remove this input or replace it with a current unspent UTxO."
                    ))
                } else if context.output(of: input) == nil,
                    missing.contains(reference) || !context.resolvedInputs.isEmpty {
                    issues.append(ValidationError(
                        kind: .badInput,
                        fieldPath: path,
                        message: "\(set.name) input \(key) does not exist in the UTxO set "
                            + "or has already been spent.",
                        hint: "Remove this input or provide the correct UTxO."
                    ))
                }
            }
        }

        // 6. Spending input ordering is deliberately not checked here.
        //    SwiftCardanoCore's tagged-set types keep their elements in a
        //    Swift `Set` and hand them back in canonical order, so the order
        //    the transaction was actually encoded with is gone by the time a
        //    rule sees it. Comparing the canonical order against itself would
        //    either never fire or fire spuriously (string ordering puts "#10"
        //    before "#2", CBOR ordering does not). Checking this properly
        //    needs the raw transaction bytes, which rules are not given.

        // 7. The reference scripts on the spending and reference inputs must not
        //    add up to more than the ledger allows (Conway on). The limit is a
        //    constant of the ledger, so it holds when the parameters leave it
        //    out. The ledger does not ask it of a transaction marked invalid.
        if transaction.valid, conway {
            let maxRefSize = protocolParams.maxReferenceScriptsSize ?? 204_800
            let totalRefScriptBytes = try TransactionScripts.scriptSources(of: body, in: context.resolvedInputs)
                .reduce(0) { try $0 + ($1.output.script.map(TransactionScripts.size) ?? 0) }
            if totalRefScriptBytes > maxRefSize {
                issues.append(ValidationError(
                    kind: .maximumTransactionSizeExceeded,
                    fieldPath: "transaction_body.reference_inputs",
                    message: "Total inline reference script size \(totalRefScriptBytes) bytes "
                        + "exceeds the maximum allowed \(maxRefSize) bytes.",
                    hint: "Reduce the number or size of inline reference scripts referenced by this transaction."
                ))
            }
        }

        return issues
    }
}
