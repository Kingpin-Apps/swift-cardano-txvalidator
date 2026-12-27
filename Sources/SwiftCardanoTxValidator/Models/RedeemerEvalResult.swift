import Foundation

/// Execution-unit view used in per-redeemer evaluation results.
public struct ExUnitsView: Sendable, Codable, Equatable {
    /// Memory execution units.
    public let memory: Int64
    /// CPU step execution units.
    public let steps: Int64

    public init(memory: Int64, steps: Int64) {
        self.memory = memory
        self.steps = steps
    }
}

/// Per-redeemer outcome from Phase-2 Plutus script evaluation.
public struct RedeemerEvalResult: Sendable, Codable, Equatable {

    /// Index of the redeemer within the transaction witness set.
    public let index: Int

    /// `true` if the script passed within the units it declares; `false` if it
    /// failed or was not run: see ``notEvaluatedReason``.
    public let passed: Bool

    /// Execution-unit budget remaining after this script ran — up to the
    /// failure when it failed. Negative in a dimension the script ran out of.
    public let remainingBudget: ExUnitsView

    /// Execution units the script consumed — up to the failure when it failed.
    /// `nil` when the script never ran (it could not be found or prepared).
    public let consumedBudget: ExUnitsView?

    /// Execution units the transaction declares for this redeemer.
    public let declaredBudget: ExUnitsView?

    /// Script trace / debug logs emitted during evaluation. Long ones are cut,
    /// with a note of how much was left out.
    public let logs: [String]

    /// Human-readable error from the CEK machine, if the script failed.
    public let error: String?

    /// Whether ``remainingBudget`` came from a real cost model.
    ///
    /// `false` when the protocol parameters have no cost model for the script's
    /// language, or it never ran. The budget figures then carry no meaning.
    public let budgetMeasured: Bool

    /// Why the script was not run, when that says nothing about the script:
    /// an input or the chain's slot times could not be looked up.
    public let notEvaluatedReason: String?

    /// Whether the script consumed more than the transaction declares for it.
    public var exceedsDeclared: Bool {
        guard budgetMeasured, let consumed = consumedBudget, let declared = declaredBudget else { return false }
        return consumed.memory > declared.memory || consumed.steps > declared.steps
    }

    public init(
        index: Int,
        passed: Bool,
        remainingBudget: ExUnitsView,
        logs: [String],
        error: String?,
        budgetMeasured: Bool = false,
        consumedBudget: ExUnitsView? = nil,
        declaredBudget: ExUnitsView? = nil,
        notEvaluatedReason: String? = nil
    ) {
        self.index = index
        self.passed = passed
        self.remainingBudget = remainingBudget
        self.consumedBudget = consumedBudget
        self.declaredBudget = declaredBudget
        self.logs = logs
        self.error = error
        self.budgetMeasured = budgetMeasured
        self.notEvaluatedReason = notEvaluatedReason
    }
}
