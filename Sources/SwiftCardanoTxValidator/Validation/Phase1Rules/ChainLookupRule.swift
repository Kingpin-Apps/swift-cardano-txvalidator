import Foundation
import SwiftCardanoCore

/// Reports each chain-state lookup that failed while the
/// ``ValidationContext`` was built. The checks that needed one are not made,
/// so this is what tells that the result is not complete.
public struct ChainLookupRule: ValidationRule {
    public let name = "chainLookup"

    public init() {}

    public func validate(
        transaction: Transaction,
        context: ValidationContext,
        protocolParams: ProtocolParameters
    ) throws -> [ValidationError] {
        context.lookupFailures.map { failure in
            ValidationError(
                kind: .chainLookupFailed,
                fieldPath: "context",
                message: "Chain lookup failed: \(failure). Checks that depend on it were not made.",
                hint: "It may not exist, or the chain backend may be unreachable or not support this query.",
                isWarning: true
            )
        }
    }
}
