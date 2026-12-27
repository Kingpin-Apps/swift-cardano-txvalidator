import Foundation
import SwiftCardanoCore
import SwiftCardanoUPLC

/// Checks a transaction that says its scripts fail, though it has none to run.
///
/// The ledger runs the scripts and refuses a transaction whose `isValid` flag says
/// something else. With no Plutus script there is nothing that can fail. Whether the
/// scripts of one that has some fail is for phase 2 to find.
public struct ValidityFlagRule: ValidationRule {
    public let name = "validityFlag"

    public init() {}

    public func validate(
        transaction: Transaction,
        context: ValidationContext,
        protocolParams: ProtocolParameters
    ) throws -> [ValidationError] {
        // The flag came with Alonzo.
        guard !transaction.valid, (context.era ?? .conway) >= .alonzo else { return [] }
        let scripts = try TransactionScripts(transaction, context: context)
        guard !scripts.needsPlutus, PhaseTwo.redeemers(of: transaction).isEmpty else { return [] }
        guard scripts.unresolvedSpendingInputs.isEmpty else {
            return [ValidationError(
                kind: .cannotCheckValidityFlag,
                fieldPath: "transaction.valid",
                message: "The transaction is marked invalid. Whether it has a script that can fail was not checked: "
                    + "\(scripts.unresolvedSpendingInputs.count) spending input(s) could not be resolved.",
                hint: "Resolve every spending input.",
                isWarning: true
            )]
        }
        return [ValidationError(
            kind: .validityFlagMismatch,
            fieldPath: "transaction.valid",
            message: "The transaction is marked invalid, but it runs no Plutus script that could fail.",
            hint: "Set the validity flag to true."
        )]
    }
}

extension TransactionScripts {
    /// Whether anything needs a script that is known to be a Plutus one.
    var runsKnownPlutus: Bool {
        purposes.contains {
            switch script($0.scriptHash) {
            case .plutusV1Script, .plutusV2Script, .plutusV3Script: true
            case .nativeScript, nil: false
            }
        }
    }

    /// Whether anything needs a script that is not known to be a native one.
    var needsPlutus: Bool {
        purposes.contains {
            if case .nativeScript? = script($0.scriptHash) { false } else { true }
        }
    }
}
