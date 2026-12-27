import Foundation
import SwiftCardanoCore

/// Verifies that everything in the transaction that names a network names the same
/// one: the body's `network_id`, the outputs and the collateral return, the
/// withdrawals, and the reward accounts of pool registrations.
///
/// They are compared with the context's network, which is the node's. Without one,
/// the body's own `network_id` or the first output stands in, which only finds a
/// transaction that disagrees with itself.
public struct NetworkIdRule: ValidationRule {
    public let name = "networkId"

    public init() {}

    public func validate(
        transaction: Transaction,
        context: ValidationContext,
        protocolParams: ProtocolParameters
    ) throws -> [ValidationError] {

        let body = transaction.transactionBody

        let expectedNetworkId = context.network
            ?? body.networkId.map { $0 == 1 ? .mainnet : .testnet }
            ?? body.outputs.first?.address.network

        guard let expected = expectedNetworkId else { return [] }

        var issues: [ValidationError] = []

        // Check body networkId declaration matches expected
        if let bodyNetworkInt = body.networkId {
            let bodyNetwork: NetworkId = bodyNetworkInt == 1 ? .mainnet : .testnet
            if bodyNetwork != expected {
                issues.append(ValidationError(
                    kind: .networkIdMismatch,
                    fieldPath: "transaction_body.network_id",
                    message: "Declared network_id \(bodyNetworkInt) does not match "
                        + "the expected network \(expected).",
                    hint: "Set transaction_body.network_id to match the target network."
                ))
            }
        }

        // Check each output address
        for (i, output) in body.outputs.enumerated() {
            let addrNetwork = output.address.network
            if addrNetwork != expected {
                issues.append(ValidationError(
                    kind: .networkIdMismatch,
                    fieldPath: "transaction_body.outputs[\(i)].address",
                    message: "Output[\(i)] address has network \(addrNetwork) "
                        + "but the transaction targets \(expected).",
                    hint: "Use the correct address for the \(expected) network."
                ))
            }
        }

        // Check collateral return address
        if let ret = body.collateralReturn {
            if ret.address.network != expected {
                issues.append(ValidationError(
                    kind: .networkIdMismatch,
                    fieldPath: "transaction_body.collateral_return.address",
                    message: "Collateral return address has network \(ret.address.network) "
                        + "but the transaction targets \(expected).",
                    hint: "Use a \(expected) address for the collateral return output."
                ))
            }
        }

        // Check the reward accounts withdrawn from
        for account in DetailViews.orderedAccounts(body.withdrawals) {
            if let issue = Self.mismatch(
                account, expected: expected, kind: .networkIdMismatch,
                fieldPath: "transaction_body.withdrawals", what: "Withdrawal account") {
                issues.append(issue)
            }
        }

        // Check the reward accounts of pool registrations, as the ledger does
        // from protocol version 5 on.
        if protocolParams.protocolVersion.major > 4 {
            for (i, certificate) in (body.certificates?.asList ?? []).enumerated() {
                guard case .poolRegistration(let c) = certificate else { continue }
                if let issue = Self.mismatch(
                    c.poolParams.rewardAccount.payload, expected: expected, kind: .networkIdMismatch,
                    fieldPath: "transaction_body.certificates[\(i)]", what: "Pool reward account") {
                    issues.append(issue)
                }
            }
        }

        return issues
    }

    /// The finding for a reward account on another network than `expected`.
    static func mismatch(
        _ account: RewardAccount, expected: NetworkId, kind: ValidationError.Kind, fieldPath: String, what: String
    ) -> ValidationError? {
        guard Utils.isRewardAccount(account) else { return nil }
        let network: NetworkId = account[account.startIndex] & 0x01 == 1 ? .mainnet : .testnet
        guard network != expected else { return nil }
        return ValidationError(
            kind: kind,
            fieldPath: fieldPath,
            message: "\(what) \(account.toHex) has network \(network) but the expected network is \(expected).",
            hint: "Use a reward account of the \(expected) network."
        )
    }
}
