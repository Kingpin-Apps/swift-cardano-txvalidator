import Foundation
import SwiftCardanoCore
import SwiftCardanoChain
import SwiftCardanoUPLC

// MARK: - Phase2Outcome

/// Combined output of Phase-2 Plutus script evaluation.
struct Phase2Outcome: Sendable {
    /// Hard errors and warnings (compatible with `TxValidatorReport`).
    let result: ValidationResult
    /// Per-redeemer evaluation details (index, pass/fail, budget, logs).
    let redeemerEvalResults: [RedeemerEvalResult]
}

// MARK: - Phase2Validator

/// Executes all Plutus scripts in a transaction using the SwiftCardanoUPLC CEK machine.
///
/// This delegates to `PhaseTwo.evaluateWithinLimits`, which resolves scripts, builds a
/// `ScriptContext` for each redeemer, and runs each with the execution units its redeemer
/// declares, as the ledger does. One that runs out is run once more to measure what it
/// needs, on units that all such scripts share, so that the work a transaction can cause
/// stays near one transaction limit.
///
/// Usage requires a `ChainContext` (from SwiftCardanoChain) to load the cost models.
public struct Phase2Validator: Sendable {

    public init() {}

    // MARK: - Validate

    /// Whether a transaction has anything for phase 2 to do: a redeemer, or a
    /// script that needs one.
    static func isNeeded(for transaction: Transaction, context: ValidationContext) throws -> Bool {
        if !PhaseTwo.redeemers(of: transaction).isEmpty { return true }
        return try TransactionScripts(transaction, context: context).needsPlutus
    }

    /// Evaluate all Plutus redeemers in the transaction.
    ///
    /// - Parameters:
    ///   - transaction: The fully decoded transaction.
    ///   - resolvedInputs: UTxOs referenced by the transaction's inputs.
    ///   - chainContext: Provides cost models, budget limits and the slot timeline.
    /// - Returns: A `Phase2Outcome` with validation result and per-redeemer details.
    func evaluate(
        transaction: Transaction,
        resolvedInputs: [UTxO],
        chainContext: any ChainContext
    ) async throws -> Phase2Outcome {
        let context = ValidationContext(resolvedInputs: resolvedInputs)
        let redeemers = PhaseTwo.redeemers(of: transaction)
        guard try Self.isNeeded(for: transaction, context: context) else {
            return Phase2Outcome(result: .valid, redeemerEvalResults: [])
        }

        let protocolParams = try await chainContext.protocolParameters()

        // Its size bounds how much there is to run.
        let size = try transaction.toCBORData().count
        guard size <= Int(protocolParams.maxTxSize) else {
            return Phase2Outcome(
                result: .invalid([ValidationError(
                    kind: .scriptsNotEvaluated,
                    fieldPath: "transaction_witness_set.redeemers",
                    message: "The scripts were not run: the transaction is \(size) bytes, over the maximum "
                        + "of \(protocolParams.maxTxSize)."
                )]),
                redeemerEvalResults: [])
        }

        let (timeline, timelineFailure) = await slotTimeline(for: transaction.transactionBody, chainContext)
        let phaseTwo = try PhaseTwo(protocolParameters: protocolParams, slotTimeline: timeline)
        // A script sees the inputs it spends and refers to, not the collateral.
        let result = try await phaseTwo.evaluateWithinLimits(
            transaction: transaction,
            resolvedInputs: TransactionScripts.scriptSources(of: transaction.transactionBody, in: resolvedInputs)
        )

        var issues: [ValidationError] = []
        var evalResults: [RedeemerEvalResult] = []
        var logLimit = LogLimit()
        let inputsAreKnown = context.unresolved(
            transaction.transactionBody.inputs.asArray
                + (transaction.transactionBody.referenceInputs?.asList ?? [])).isEmpty

        for redeemer in result.redeemers {
            let notEvaluated = redeemer.consumedBudget == nil
                ? notEvaluatedReason(
                    redeemer, inputsAreKnown: inputsAreKnown, timelineFailure: timelineFailure) : nil
            let evaluated = RedeemerEvalResult(
                index: redeemer.index,
                passed: redeemer.passed,
                remainingBudget: ExUnitsView(redeemer.remainingBudget),
                logs: logLimit.take(redeemer.logs),
                error: redeemer.passed ? nil : LogLimit.cut(
                    redeemer.error.map { "\($0)" } ?? "Script execution failed (no error detail available).",
                    to: LogLimit.bytesInError),
                budgetMeasured: redeemer.budgetMeasured,
                consumedBudget: redeemer.consumedBudget.map(ExUnitsView.init),
                declaredBudget: redeemer.declaredUnits.map { ExUnitsView(memory: $0.mem, steps: $0.steps) },
                notEvaluatedReason: notEvaluated
            )
            evalResults.append(evaluated)
            issues += findings(for: evaluated, redeemer, isMarkedValid: result.isMarkedValid)
        }

        issues += try missingRedeemers(result, transaction: transaction, context: context)

        if result.success, !result.isMarkedValid, !redeemers.isEmpty {
            issues.append(ValidationError(
                kind: .validityFlagMismatch,
                fieldPath: "transaction.valid",
                message: "The transaction is marked invalid, but all its scripts pass. The ledger refuses it.",
                hint: "Set the validity flag to true."
            ))
        }

        return Phase2Outcome(
            result: issues.isEmpty ? .valid : .invalid(issues), redeemerEvalResults: evalResults)
    }

    // MARK: - Slot timeline

    /// When the chain's slots happen, for a transaction whose scripts see a
    /// validity interval, or why that is not known.
    ///
    /// A script sees the interval as POSIX time. Asking the chain rather than
    /// assuming: a wrong answer would make a script's deadline check pass or
    /// fail for the wrong reason.
    private func slotTimeline(
        for body: TransactionBody, _ chainContext: any ChainContext
    ) async -> (timeline: SlotTimeline?, failure: String?) {
        guard body.validityStart != nil || body.ttl != nil else { return (nil, nil) }
        var failure = "the chain's genesis parameters do not tell when its slots happen"
        do {
            if let timeline = try await chainContext.slotTimeline() { return (timeline, nil) }
        } catch {
            failure = "looking up when the chain's slots happen failed: \(error)"
        }
        return chainContext.networkId == .mainnet ? (.mainnet, nil) : (nil, failure)
    }

    // MARK: - Findings

    /// Why a script did not run through no fault of its own, or `nil` when the
    /// ledger could not run it either.
    private func notEvaluatedReason(
        _ redeemer: RedeemerResult, inputsAreKnown: Bool, timelineFailure: String?
    ) -> String? {
        let error = redeemer.error.map { "\($0)" } ?? ""
        if !inputsAreKnown, error.contains("resolve") || error.contains("no script found matching") {
            return "An input could not be resolved. This occurs when validating past transactions with a chain "
                + "backend that only supports the current UTxO set (e.g., cardano-cli, Ogmios). Use a backend that "
                + "supports historical UTxO lookup (Blockfrost, Koios) to validate spent transactions."
        }
        if let timelineFailure, error.contains("SlotTimeline") {
            return "The script needs the transaction's validity interval as POSIX time, and \(timelineFailure)."
        }
        return nil
    }

    private func findings(
        for evaluated: RedeemerEvalResult, _ redeemer: RedeemerResult, isMarkedValid: Bool
    ) -> [ValidationError] {
        let index = evaluated.index
        let fieldPath = "transaction_witness_set.redeemers[\(index)]"

        if let reason = evaluated.notEvaluatedReason {
            // An error all the same: nothing says that the script passes.
            return [ValidationError(
                kind: .scriptsNotEvaluated,
                fieldPath: fieldPath,
                message: "The script of redeemer[\(index)] was not run, so whether it passes is not known. \(reason)",
                hint: "This says nothing about the script. Supply what is missing and validate again."
            )]
        }

        let ranOut = if case .outOfExBudget? = redeemer.error { true } else { false }
        if ranOut || evaluated.exceedsDeclared, let declared = evaluated.declaredBudget {
            // The ledger runs each script within the units its redeemer declares.
            let needs = if redeemer.isFullyMeasured, let consumed = evaluated.consumedBudget {
                "consumes \(consumed.memory) memory and \(consumed.steps) steps, more than"
            } else {
                "runs out of"
            }
            return [ValidationError(
                kind: .executionBudgetExceeded,
                fieldPath: fieldPath,
                message: "Redeemer[\(index)] \(needs) the \(declared.memory) memory and "
                    + "\(declared.steps) steps it declares. The ledger stops the script at its declared units.",
                hint: redeemer.isFullyMeasured
                    ? "Raise the redeemer's execution units to at least what the script consumes."
                    : "The script needs more than was left of a transaction's units to measure it with. "
                        + "Check that it ends, then raise the redeemer's execution units."
            )]
        }

        if !evaluated.passed {
            let logs = evaluated.logs.isEmpty ? "" : " Script logs: \(LogLimit.joined(evaluated.logs))"
            var hint = redeemer.consumedBudget == nil
                ? "The script never ran — it could not be decoded, located, or given a script context. "
                    + "See the error above for the specific cause."
                : "Check the script logic, the redeemer value, and the datum passed to it. "
                    + "Inspect the script logs above for more detail."
            if !isMarkedValid {
                hint += " The transaction is marked invalid, so the ledger would take its collateral and apply nothing else."
            }
            return [ValidationError(
                kind: .plutusScriptFailed,
                fieldPath: fieldPath,
                message: "Plutus script execution failed for redeemer[\(index)]: \(evaluated.error ?? "")\(logs)",
                hint: hint
            )]
        }

        // Declared units well above what the script takes cost more than need be.
        if evaluated.budgetMeasured, let consumed = evaluated.consumedBudget, let declared = evaluated.declaredBudget,
            isMoreThanTwice(declared.memory, consumed.memory) || isMoreThanTwice(declared.steps, consumed.steps) {
            return [ValidationError(
                kind: .excessiveExecutionUnits,
                fieldPath: fieldPath,
                message: "Declared execution units for redeemer[\(index)] "
                    + "(mem=\(declared.memory), steps=\(declared.steps)) are more than 2× the "
                    + "calculated units (mem=\(consumed.memory), steps=\(consumed.steps)).",
                hint: "Recalculate execution units using a local evaluator or "
                    + "reduce declared units to avoid overpaying fees.",
                isWarning: true
            )]
        }
        return []
    }

    private func isMoreThanTwice(_ declared: Int64, _ consumed: Int64) -> Bool {
        consumed > 0 && declared / 2 >= consumed && declared != consumed * 2
    }

    /// The scripts that have to run and have no redeemer.
    private func missingRedeemers(
        _ result: PhaseTwoResult, transaction: Transaction, context: ValidationContext
    ) throws -> [ValidationError] {
        guard !result.missingRedeemers.isEmpty else { return [] }
        let scripts = try TransactionScripts(transaction, context: context)
        return result.missingRedeemers.map { missing in
            let hash = missing.scriptHash.toHex
            let pointer = RedeemerPointer(tag: missing.tag, index: missing.index)
            // A script that was not found may be a native one on an input that
            // was not resolved, and a native script takes no redeemer.
            guard scripts.script(hash) == nil, !scripts.sourcesAreKnown else {
                return .missingRedeemer(scriptHash: hash, pointer: pointer)
            }
            return ValidationError(
                kind: .missingRedeemer,
                fieldPath: "transaction_witness_set.redeemers",
                message: "Script \(hash) is needed for \(pointer) and has no redeemer. It was not found, "
                    + "so it may be a native script on an input that was not resolved.",
                hint: "Resolve every spending and reference input to confirm the script's type.",
                isWarning: true
            )
        }
    }
}

private extension ExUnitsView {
    init(_ budget: ExBudget) { self.init(memory: budget.mem, steps: budget.cpu) }
}
