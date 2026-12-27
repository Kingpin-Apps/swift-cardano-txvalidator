import BigInt
import Foundation
import SwiftCardanoCore

/// Verifies that the transaction conserves value:
/// ```
/// Σ(inputs) + mint + Σ(withdrawals) + Σ(refunds) == Σ(outputs) + fee + Σ(deposits) + donation
/// ```
/// in lovelace and in every native asset.
///
/// Requires `context.resolvedInputs` to be populated; skips the check otherwise.
///
/// Also checks each deposit against the parameters, each refund against the deposit
/// that was paid, and each withdrawal against its account.
public struct BalanceRule: ValidationRule {
    public let name = "balance"

    public init() {}

    public func validate(
        transaction: Transaction,
        context: ValidationContext,
        protocolParams: ProtocolParameters
    ) throws -> [ValidationError] {

        let body = transaction.transactionBody
        var issues: [ValidationError] = []

        // -----------------------------------------------------------------------
        // MARK: Deposits and refunds of certificates
        // -----------------------------------------------------------------------
        // The certificates take effect one after another, so a refund is of the
        // deposit held when its turn comes.
        let stakeDeposit = Coin(protocolParams.stakeAddressDeposit)
        let drepDeposit = Coin(protocolParams.dRepDeposit)
        // Net deposits: Σ(deposits) - Σ(refunds), goes on the output side.
        // Positive = net ADA locked with protocol; negative = net ADA returned to wallet.
        var netDepositLovelace = BigInt(0)
        var state = CertificateState(context: context, protocolParams: protocolParams, withdrawals: body.withdrawals)

        for (i, cert) in (body.certificates?.asList ?? []).enumerated() {
            let fieldPath = "transaction_body.certificates[\(i)]"

            func checkDeposit(_ coin: Coin, _ expected: Coin, _ what: String, _ parameter: String) {
                netDepositLovelace += BigInt(coin)
                guard coin != expected else { return }
                issues.append(ValidationError(
                    kind: .depositMismatch,
                    fieldPath: fieldPath,
                    message: "\(what) cert deposit \(coin) lovelace does not match "
                        + "\(parameter) \(expected) lovelace.",
                    hint: "Set the deposit to \(expected) lovelace."
                ))
            }

            /// A refund is of what was paid. When that is not known, today's
            /// parameter only makes it likely.
            func checkRefund(
                _ coin: Coin, paid: CertificateState.Deposit, parameter: Coin, _ what: String, _ parameterName: String,
                unknown: ValidationError.Kind, hasContext: Bool
            ) {
                netDepositLovelace -= BigInt(coin)
                switch paid {
                case .paid(let paid) where coin != paid:
                    issues.append(ValidationError(
                        kind: .depositMismatch,
                        fieldPath: fieldPath,
                        message: "\(what) refund \(coin) lovelace does not match "
                            + "the \(paid) lovelace deposit that was paid.",
                        hint: "Set the refund to \(paid) lovelace."
                    ))
                case .paid:
                    break
                case .unknown where hasContext || coin != parameter:
                    let comparison = coin == parameter ? "equals" : "differs from"
                    issues.append(ValidationError(
                        kind: unknown,
                        fieldPath: fieldPath,
                        message: "Cannot verify the \(what) refund of \(coin) lovelace: the deposit that was paid "
                            + "is not known. The refund \(comparison) today's \(parameterName) of \(parameter).",
                        hint: "Supply the deposit that was paid in the validation context.",
                        isWarning: true
                    ))
                case .unknown:
                    break
                }
            }

            switch cert {
            case .stakeRegistration:
                netDepositLovelace += BigInt(stakeDeposit)
            case .register(let r):
                checkDeposit(r.coin, stakeDeposit, "Register", "stakeAddressDeposit")
            case .stakeRegisterDelegate(let d):
                checkDeposit(d.coin, stakeDeposit, "StakeRegisterDelegate", "stakeAddressDeposit")
            case .voteRegisterDelegate(let d):
                checkDeposit(d.coin, stakeDeposit, "VoteRegisterDelegate", "stakeAddressDeposit")
            case .stakeVoteRegisterDelegate(let d):
                checkDeposit(d.coin, stakeDeposit, "StakeVoteRegisterDelegate", "stakeAddressDeposit")
            case .registerDRep(let r):
                checkDeposit(r.coin, drepDeposit, "RegisterDRep", "dRepDeposit")
            case .unregister(let u):
                checkRefund(
                    u.coin, paid: state.accountDeposit(RegistrationKey.of(u.stakeCredential)),
                    parameter: stakeDeposit, "stake deregistration", "stakeAddressDeposit",
                    unknown: .cannotCheckStakeDeregistrationRefund, hasContext: !context.accountContexts.isEmpty)
            case .unRegisterDRep(let u):
                checkRefund(
                    u.coin, paid: state.drepDeposit(RegistrationKey.of(u.drepCredential)),
                    parameter: drepDeposit, "DRep deregistration", "dRepDeposit",
                    unknown: .cannotCheckDRepDeregistrationRefund, hasContext: !context.drepContexts.isEmpty)
            case .stakeDeregistration(let d):
                // The certificate states no refund; the ledger pays back what
                // was paid.
                guard case .paid(let paid) = state.accountDeposit(RegistrationKey.of(d.stakeCredential)) else {
                    netDepositLovelace -= BigInt(stakeDeposit)
                    break
                }
                netDepositLovelace -= BigInt(paid)
                if paid != stakeDeposit {
                    // A wallet working from today's parameter gets it wrong.
                    issues.append(ValidationError(
                        kind: .changedDepositRefund,
                        fieldPath: fieldPath,
                        message: "This deregistration refunds the \(paid) lovelace deposit that was "
                            + "paid, not today's stakeAddressDeposit of \(stakeDeposit).",
                        isWarning: true
                    ))
                }
            case .poolRegistration(let p):
                // Only a pool that is not registered yet pays; for one that is,
                // this is an update.
                if state.pool(RegistrationKey.of(p.poolParams.poolOperator)) != .registered {
                    netDepositLovelace += BigInt(protocolParams.stakePoolDeposit)
                }
            case .stakeDelegation, .poolRetirement, .genesisKeyDelegation, .moveInstantaneousRewards, .voteDelegate,
                .stakeVoteDelegate, .authCommitteeHot, .resignCommitteeCold, .updateDRep:
                break
            }
            state.apply(cert)
        }

        // Per-proposal deposit check
        if let proposals = body.proposalProcedures {
            let expectedGovDeposit = protocolParams.govActionDeposit
            for (i, proposal) in proposals.elementsOrdered.enumerated() {
                if BigInt(proposal.deposit) != BigInt(expectedGovDeposit) {
                    issues.append(ValidationError(
                        kind: .depositMismatch,
                        fieldPath: "transaction_body.proposal_procedures[\(i)]",
                        message: "Proposal deposit \(proposal.deposit) lovelace does not match "
                            + "govActionDeposit \(expectedGovDeposit) lovelace.",
                        hint: "Set the proposal deposit to \(expectedGovDeposit) lovelace."
                    ))
                }
            }
        }

        // -----------------------------------------------------------------------
        // MARK: Treasury value mismatch check
        // -----------------------------------------------------------------------
        if let declaredTreasury = body.currentTreasuryAmount,
           let contextTreasury = context.treasuryValue {
            if declaredTreasury != Coin(contextTreasury) {
                issues.append(ValidationError(
                    kind: .treasuryValueMismatch,
                    fieldPath: "transaction_body.current_treasury_amount",
                    message: "Declared treasury value \(declaredTreasury) lovelace does not match "
                        + "actual treasury value \(contextTreasury) lovelace.",
                    hint: "Set currentTreasuryAmount to \(contextTreasury) lovelace."
                ))
            }
        }

        // -----------------------------------------------------------------------
        // MARK: Withdrawal validation (requires accountContexts)
        // -----------------------------------------------------------------------
        // Withdrawals come before certificates, so they are judged by the chain
        // state alone.
        let needsDRep = (context.era ?? .conway) >= .conway && protocolParams.protocolVersion.major >= 10
        if let withdrawals = body.withdrawals, !context.accountContexts.isEmpty || !context.unavailable.isEmpty {
            for (i, (rewardAccount, amount)) in withdrawals.data.enumerated() {
                let fieldPath = "transaction_body.withdrawals[\(i)]"
                let rewardAddress = rewardAccount.toHexString()
                // SignatureRule reports what is no reward account.
                guard let key = RegistrationKey.of(rewardAccount: rewardAccount) else { continue }
                guard let account = context.accounts[key] else {
                    // ChainLookupRule reports a failed lookup.
                    if !context.isUnavailable(.account, key) {
                        issues.append(ValidationError(
                            kind: .rewardAccountNotExisting,
                            fieldPath: fieldPath,
                            message: "Reward account \(rewardAddress) does not exist."
                        ))
                    }
                    continue
                }
                guard account.isRegistered else {
                    issues.append(ValidationError(
                        kind: .rewardAccountNotExisting,
                        fieldPath: fieldPath,
                        message: "Reward account \(rewardAddress) is not registered."
                    ))
                    continue
                }
                // Check withdrawal amount matches balance
                if let balance = account.balance, amount != balance {
                    issues.append(ValidationError(
                        kind: .wrongWithdrawalAmount,
                        fieldPath: fieldPath,
                        message: "Withdrawal amount \(amount) lovelace does not match "
                            + "reward balance \(balance) lovelace for \(rewardAddress).",
                        hint: "Set the withdrawal amount to \(balance) lovelace."
                    ))
                }
                // Check DRep delegation. Only key-hash accounts need one, and
                // not in the bootstrap phase or before Conway.
                if needsDRep, account.delegatedToDRep == nil, key.hasPrefix("key:") {
                    if account.isDRepDelegationKnown == false {
                        issues.append(ValidationError(
                            kind: .cannotCheckWithdrawal,
                            fieldPath: fieldPath,
                            message: "Whether \(rewardAddress) is delegated to a DRep, which a withdrawal "
                                + "needs, was not checked: the chain backend does not tell.",
                            isWarning: true
                        ))
                    } else {
                        issues.append(ValidationError(
                            kind: .withdrawalNotDelegatedToDRep,
                            fieldPath: fieldPath,
                            message: "Withdrawal from \(rewardAddress) not allowed: "
                                + "stake credential is not delegated to a DRep."
                        ))
                    }
                }
            }
        }

        // -----------------------------------------------------------------------
        // MARK: Aggregate balance check
        // -----------------------------------------------------------------------

        guard !context.resolvedInputs.isEmpty || !context.missingInputRefs.isEmpty else {
            // Without resolved inputs we cannot check the aggregate balance.
            return issues
        }

        // Sum of spending input values. An input that cannot be resolved
        // leaves the sum unknown — TransactionLimitsRule reports it as a bad
        // input — so the balance is not checked rather than misreported.
        // Inputs are a set: one listed twice counts once.
        var inputLovelace = BigInt(0)
        var assets = body.mint ?? MultiAsset([:])
        var counted = Set<InputReference>()
        for input in body.inputs.asArray where counted.insert(InputReference(input)).inserted {
            guard let resolved = context.output(of: input) else {
                let key = "\(input.transactionId)#\(input.index)"
                issues.append(ValidationError(
                    kind: .cannotCheckBalance,
                    fieldPath: "transaction_body.inputs",
                    message: "Value conservation was not checked: input \(key) could not be resolved.",
                    isWarning: true
                ))
                return issues
            }
            inputLovelace += resolved.amount.coin
            assets += resolved.amount.multiAsset
        }
        for output in body.outputs { assets = assets - output.amount.multiAsset }

        for (policy, asset) in assets.normalize().data {
            for (name, quantity) in asset.data {
                issues.append(ValidationError(
                    kind: .valueNotConserved,
                    fieldPath: "transaction_body",
                    message: "Value not conserved: inputs and mint less outputs leave \(quantity) of asset "
                        + "\(policy.payload.toHex).\(name.payload.toHex).",
                    hint: quantity > 0
                        ? "Send the rest to an output, or burn it."
                        : "The outputs hold more of this asset than the inputs and the mint provide."
                ))
            }
        }

        // Sum of withdrawals (add to input side)
        let withdrawalLovelace = body.withdrawals?.data.values.reduce(BigInt(0)) { $0 + BigInt($1) } ?? 0

        // Sum of output values
        let outputLovelace = body.outputs.reduce(BigInt(0)) { $0 + $1.amount.coin }

        let feeLovelace = BigInt(body.fee)

        // Governance action deposits (Conway): each proposal's own deposit,
        // as the ledger balances them. Whether that deposit is the right one
        // is the per-proposal check above.
        if let proposals = body.proposalProcedures {
            netDepositLovelace += proposals.elementsOrdered.reduce(BigInt(0)) { $0 + BigInt($1.deposit) }
        }

        // Treasury donation (Conway)
        let donationLovelace = body.treasuryDonation.map { BigInt($0.value) } ?? 0

        let inputTotal  = inputLovelace + withdrawalLovelace
        let outputTotal = outputLovelace + feeLovelace + netDepositLovelace + donationLovelace
        
        if inputTotal != outputTotal {
            let diff = inputTotal - outputTotal
            issues.append(ValidationError(
                kind: .valueNotConserved,
                fieldPath: "transaction_body",
                message: "Value not conserved: "
                + "inputs+withdrawals=\(inputTotal) lovelace, "
                + "outputs+fee+deposits+donation=\(outputTotal) lovelace, "
                + "difference=\(diff) lovelace.",
                hint: diff > 0
                ? "Outputs are under-spending by \(diff) lovelace. Check for missing outputs or miscalculated fees."
                : "Outputs exceed inputs by \(-diff) lovelace. Check for missing inputs or overcounted outputs."
            ))
        }

        return issues
    }
}
