import Foundation
import SwiftCardanoCore
import SwiftCardanoUPLC

/// Checks that the transaction's validity interval contains the current slot.
///
/// - Lower bound: `transaction_body.validity_start_interval` (inclusive)
/// - Upper bound: `transaction_body.ttl` (exclusive)
///
/// A transaction that runs a Plutus script must also end before the forecast
/// horizon (see ``ForecastParameters``): the ledger has to tell the script when
/// it ends, and refuses the transaction if it cannot. Alonzo had no such limit.
///
/// Skips the checks if `context.currentSlot` is not provided.
public struct ValidityIntervalRule: ValidationRule {
    public let name = "validityInterval"

    public init() {}

    public func validate(
        transaction: Transaction,
        context: ValidationContext,
        protocolParams: ProtocolParameters
    ) throws -> [ValidationError] {

        guard let currentSlot = context.currentSlot else {
            // Cannot check without the current slot — skip gracefully.
            return []
        }

        let body = transaction.transactionBody
        let start = body.validityStart.map { UInt64($0) }
        let end   = body.ttl.map { UInt64($0) }

        // Neither bound set — transaction is always valid
        if start == nil && end == nil {
            return []
        }

        var issues: [ValidationError] = []

        if let start, currentSlot < start {
            issues.append(ValidationError(
                kind: .outsideValidityInterval,
                fieldPath: "transaction_body.validity_start_interval",
                message: "Current slot \(currentSlot) is before the transaction's "
                    + "validity_start_interval \(start).",
                hint: "Wait until slot \(start) before submitting this transaction, "
                    + "or rebuild with an earlier start interval."
            ))
        }

        if let end, currentSlot >= end {
            issues.append(ValidationError(
                kind: .outsideValidityInterval,
                fieldPath: "transaction_body.ttl",
                message: "Current slot \(currentSlot) is at or after the transaction's TTL \(end). "
                    + "The transaction has expired.",
                hint: "Rebuild the transaction with a later TTL."
            ))
        } else if let end, let issue = try forecastIssue(
            end: end, currentSlot: currentSlot, transaction: transaction, context: context) {
            issues.append(issue)
        }

        return issues
    }

    private func forecastIssue(
        end: UInt64, currentSlot: UInt64, transaction: Transaction, context: ValidationContext
    ) throws -> ValidationError? {
        // Alonzo's ledger carries the last slot length on for as long as it takes.
        guard (context.era ?? .conway) >= .babbage else { return nil }
        guard try !PhaseTwo.redeemers(of: transaction).isEmpty
            || TransactionScripts(transaction, context: context).runsKnownPlutus
        else { return nil }

        guard let forecast = context.forecast else {
            return ValidationError(
                kind: .cannotCheckForecast,
                fieldPath: "transaction_body.ttl",
                message: "Whether the TTL \(end) is before the ledger's forecast horizon was not checked: "
                    + "the chain's epoch length and stability window are not known.",
                hint: "Give the context the chain's ForecastParameters.",
                isWarning: true
            )
        }
        guard let horizon = forecast.horizon(lastBlockSlot: currentSlot), end >= horizon else { return nil }
        return ValidationError(
            kind: .outsideForecast,
            fieldPath: "transaction_body.ttl",
            message: "The TTL \(end) is at or past slot \(horizon), the forecast horizon. The transaction runs a "
                + "Plutus script, and the ledger cannot yet tell it when that slot is.",
            hint: "Rebuild the transaction with a TTL before slot \(horizon)."
        )
    }
}
