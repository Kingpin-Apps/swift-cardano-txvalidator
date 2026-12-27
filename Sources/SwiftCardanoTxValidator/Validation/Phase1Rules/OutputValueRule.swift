import BigInt
import Foundation
import SwiftCardanoCore

/// Checks that every transaction output, the collateral return included, meets
/// the minimum ADA requirement, does not exceed the maximum serialised value
/// size, and has no Byron address with oversized attributes.
///
/// Conway / Babbage min-ADA formula:
/// ```
/// min_ada = utxoCostPerByte × (160 + serialised_output_size_bytes)
/// ```
public struct OutputValueRule: ValidationRule {
    public let name = "outputValue"

    public init() {}

    public func validate(
        transaction: Transaction,
        context: ValidationContext,
        protocolParams: ProtocolParameters
    ) throws -> [ValidationError] {

        var issues: [ValidationError] = []

        let body = transaction.transactionBody
        let outputs = body.outputs.enumerated().map {
            (output: $1, name: "Output[\($0)]", path: "transaction_body.outputs[\($0)]", tooSmall: ValidationError.Kind.outputTooSmall)
        } + (body.collateralReturn.map {
            [($0, "Collateral return", "transaction_body.collateral_return", .collateralReturnTooSmall)]
        } ?? [])

        for (output, name, path, tooSmall) in outputs {
            // The ledger refuses a Byron address with more than 64 bytes of attributes.
            if let size = output.address.byronAddress?.attributesSize, size > 64 {
                issues.append(ValidationError(
                    kind: .byronAddressAttributesTooBig,
                    fieldPath: "\(path).address",
                    message: "\(name) is at a Byron address with \(size) bytes of attributes, "
                        + "over the 64 the ledger allows.",
                    hint: "Pay to an address without the extra attributes."
                ))
            }

            // Serialise the output to measure its size.
            guard let outputBytes = try? output.toCBORData() else {
                issues.append(ValidationError(
                    kind: .unknown,
                    fieldPath: path,
                    message: "Could not serialise \(name) to compute minimum ADA requirement.",
                    isWarning: true
                ))
                continue
            }

            // Minimum ADA check
            let minAda = BigInt(protocolParams.utxoCostPerByte) * BigInt(160 + outputBytes.count)
            let lovelace = output.amount.coin

            if lovelace < minAda {
                issues.append(ValidationError(
                    kind: tooSmall,
                    fieldPath: "\(path).amount",
                    message: "\(name) contains \(lovelace) lovelace which is below the "
                        + "minimum \(minAda) lovelace required for its size "
                        + "(\(outputBytes.count) bytes, utxoCostPerByte=\(protocolParams.utxoCostPerByte)).",
                    hint: "Increase the ADA amount in \(path) to at least \(minAda) lovelace, "
                        + "or reduce the output size (fewer assets / smaller datum)."
                ))
            }

            // Maximum serialised value size check
            // The value field (amount) is checked separately
            if let valueBytes = try? output.amount.toCBORData() {
                if valueBytes.count > protocolParams.maxValueSize {
                    issues.append(ValidationError(
                        kind: .outputValueTooBig,
                        fieldPath: "\(path).amount",
                        message: "\(name) value serialises to \(valueBytes.count) bytes, "
                            + "exceeding the maximum allowed \(protocolParams.maxValueSize) bytes.",
                        hint: "Split the output or reduce the number of distinct native assets."
                    ))
                }
            }
        }

        return issues
    }
}
