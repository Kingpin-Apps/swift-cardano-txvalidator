import Foundation
import SwiftCardanoCore
import SwiftCardanoUPLC

/// Checks that every Plutus script the transaction carries is one the ledger can
/// read at this protocol version.
///
/// The ledger decodes the scripts in the witness set, in the outputs and in the
/// collateral return, whether or not any of them runs. A script in an input's
/// UTxO was checked when that UTxO was made.
public struct ScriptWellFormednessRule: ValidationRule {
    public let name = "scriptWellFormedness"

    public init() {}

    public func validate(
        transaction: Transaction,
        context: ValidationContext,
        protocolParams: ProtocolParameters
    ) throws -> [ValidationError] {
        // The ledger asks this from Babbage on.
        guard (context.era ?? .conway) >= .babbage else { return [] }
        let body = transaction.transactionBody

        var scripts = TransactionScripts.witnessScripts(transaction.transactionWitnessSet)
            .map { (script: $0, path: "transaction_witness_set") }
        for (i, output) in body.outputs.enumerated() {
            if let script = output.script { scripts.append((script, "transaction_body.outputs[\(i)].script_ref")) }
        }
        if let script = body.collateralReturn?.script {
            scripts.append((script, "transaction_body.collateral_return.script_ref"))
        }

        return try scripts.compactMap { script, path in
            do {
                try checkWellFormed(script, protocolMajorVersion: Int(protocolParams.protocolVersion.major))
                return nil
            } catch {
                let hash = try scriptHash(script: script).payload.toHex
                return ValidationError(
                    kind: .malformedScript,
                    fieldPath: path,
                    message: "Script \(hash) is not one the ledger can read at protocol version "
                        + "\(protocolParams.version): \(error)",
                    hint: "Compile the script for this network's protocol version, and store it as "
                        + "flat bytes in one CBOR byte string."
                )
            }
        }
    }
}
