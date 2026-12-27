import Foundation
import SwiftCardanoCore

/// Validates Conway-era governance proposal procedures.
///
/// For each `ProposalProcedure` in the transaction body, checks:
/// - In the bootstrap phase (protocol version 9), that the action is one it has
/// - The return account's network, and that it is registered once the transaction's own
///   certificates have been applied
/// - The previous action: the last one enacted of its purpose, or one still proposed
/// - Hard fork: the version can follow the one before it
/// - Parameter change: the update is not empty and sets nothing to zero that may not be
/// - Treasury withdrawal: accounts registered and on the right network, and a sum above zero
/// - Committee update: no member both added and removed, and no term that is already over
/// - Parameter change and treasury withdrawal: the constitution's guardrails script is named
///
/// The deposit is checked by ``BalanceRule``.
public struct GovernanceProposalRule: ValidationRule {
    public let name = "governanceProposal"

    public init() {}

    public func validate(
        transaction: Transaction,
        context: ValidationContext,
        protocolParams: ProtocolParameters
    ) throws -> [ValidationError] {
        guard (context.era ?? .conway) >= .conway,
            let proposals = transaction.transactionBody.proposalProcedures?.elementsOrdered
        else { return [] }

        var check = ProposalCheck(
            state: .after(transaction.transactionBody, context: context, protocolParams: protocolParams),
            context: context, protocolParams: protocolParams)
        for (i, proposal) in proposals.enumerated() {
            check.run(proposal, fieldPath: "transaction_body.proposal_procedures[\(i)]")
        }
        check.checkGuardrails(proposals)
        return check.issues
    }
}

// MARK: - One transaction's proposals

private struct ProposalCheck {
    let state: CertificateState
    let context: ValidationContext
    let protocolParams: ProtocolParameters
    var issues: [ValidationError] = []

    private mutating func report(
        _ kind: ValidationError.Kind, _ fieldPath: String, _ message: String, hint: String? = nil,
        isWarning: Bool = false
    ) {
        issues.append(ValidationError(
            kind: kind, fieldPath: fieldPath, message: message, hint: hint, isWarning: isWarning))
    }

    mutating func run(_ proposal: ProposalProcedure, fieldPath: String) {
        let actionPath = "\(fieldPath).gov_action"
        let action = proposal.govAction

        if protocolParams.isBootstrapPhase, ![.parameterChange, .hardForkInitiation, .info].contains(action.type) {
            report(
                .disallowedProposal, actionPath,
                "The Conway bootstrap phase (protocol version 9) has no \(action.type) proposals.",
                hint: "Propose it from protocol version 10 on.")
        }

        checkAccount(
            proposal.rewardAccount, "Proposal return account", fieldPath: "\(fieldPath).reward_account",
            network: .proposalProcedureNetworkIdMismatch, missing: .proposalReturnAccountDoesNotExist)
        checkPreviousAction(action, fieldPath: actionPath)

        switch action {
        case .parameterChangeAction(let a):
            checkParameterUpdate(a.protocolParamUpdate, fieldPath: "\(actionPath).protocol_param_update")
        case .hardForkInitiationAction(let a):
            checkVersion(a, fieldPath: "\(actionPath).protocol_version")
        case .treasuryWithdrawalsAction(let a):
            // Withdrawals must not sum to zero
            if a.withdrawals.values.allSatisfy({ $0 == 0 }) {
                report(
                    .zeroTreasuryWithdrawals, "\(actionPath).withdrawals",
                    "Treasury withdrawals sum to zero lovelace.")
            }
            for account in a.withdrawals.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                checkAccount(
                    account, "Treasury withdrawal account", fieldPath: "\(actionPath).withdrawals",
                    network: .treasuryWithdrawalsNetworkIdMismatch, missing: .treasuryWithdrawalReturnAccountDoesNotExist)
            }
        case .updateCommittee(let a):
            checkCommitteeUpdate(a, fieldPath: actionPath)
        case .noConfidence, .newConstitution, .infoAction:
            break
        }
    }

    // MARK: Accounts

    /// The ledger asks for the network always, and for the registration only
    /// after the bootstrap phase.
    private mutating func checkAccount(
        _ account: RewardAccount, _ what: String, fieldPath: String, network: ValidationError.Kind,
        missing: ValidationError.Kind
    ) {
        guard let key = RegistrationKey.of(rewardAccount: account) else {
            report(.malformedRewardAccount, fieldPath, "\(what) \(account.toHex) is not a reward account.")
            return
        }
        if let expected = context.network, let issue = NetworkIdRule.mismatch(
            account, expected: expected, kind: network, fieldPath: fieldPath, what: what) {
            issues.append(issue)
        }
        guard !protocolParams.isBootstrapPhase else { return }
        switch state.account(key) {
        case .registered: break
        case .unregistered, .absent:
            report(
                missing, fieldPath, "\(what) \(account.toHex) is not registered.",
                hint: "Register its stake credential before this proposal, or in this transaction.")
        case .unknown:
            if context.hasRegistrations, !context.isUnavailable(.account, key) {
                report(
                    .cannotCheckProposal, fieldPath,
                    "Whether \(what.lowercased()) \(account.toHex) is registered was not checked: "
                        + "the context does not say.", isWarning: true)
            }
        }
    }

    // MARK: Ancestry

    /// The last action enacted of a purpose, if the context names it.
    private func root(_ purpose: GovActionPurpose) -> GovActionInputContext? {
        context.lastEnactedGovAction.first { $0.actionType?.purpose == purpose }
    }

    private func enacted(_ id: GovActionID) -> GovActionInputContext? {
        let hash = id.transactionID.payload.toHex
        return context.lastEnactedGovAction.first {
            $0.govActionIndex == id.govActionIndex && $0.transactionId.lowercased() == hash
        }
    }

    private func proposed(_ id: GovActionID) -> GovActionInputContext? {
        context.findGovActionContext(transactionId: id.transactionID.payload.toHex, govActionIndex: id.govActionIndex)
    }

    /// Whether the context holds anything of the ledger's governance actions.
    private var hasActions: Bool {
        !context.govActionContexts.isEmpty || !context.lastEnactedGovAction.isEmpty
    }

    /// A proposal follows the last action enacted of its purpose, or one that is
    /// still proposed; and it names none only while none of its purpose was
    /// ever enacted.
    private mutating func checkPreviousAction(_ action: GovAction, fieldPath: String) {
        guard let purpose = action.type.purpose else { return }
        let rootIsMissing = context.isUnavailable(.govAction, "root \(purpose)")

        guard let id = action.previousAction else {
            if let root = root(purpose) {
                report(
                    .invalidPrevGovActionId, fieldPath,
                    "The proposal names no previous governance action, but \(root.transactionId)#\(root.govActionIndex) "
                        + "was enacted before it.",
                    hint: "Name the last enacted action, or one of the same purpose that is still proposed.")
            } else if hasActions || rootIsMissing {
                report(
                    .cannotCheckProposal, fieldPath,
                    "Whether the proposal may name no previous governance action was not checked: "
                        + "the last one enacted of its purpose is not known.", isWarning: true)
            }
            return
        }

        let name = RegistrationKey.of(id)
        guard let previous = enacted(id) ?? proposed(id) else {
            if hasActions, !context.isUnavailable(.govAction, name) {
                report(
                    .invalidPrevGovActionId, fieldPath,
                    "Previous governance action \(name) not found in ledger state.")
            }
            return
        }
        // An action whose body the chain no longer holds has no known type, so
        // it cannot be shown to be the wrong one.
        if let type = previous.actionType, type.purpose != purpose {
            report(
                .invalidPrevGovActionId, fieldPath,
                "Previous governance action \(name) has type \(type), which a \(action.type) proposal cannot follow.")
            return
        }
        if enacted(id) != nil { return }

        switch previous.state {
        case .pending: break
        case nil where previous.isActive: break
        case .enacted? where root(purpose) != nil, .removed:
            report(
                .invalidPrevGovActionId, fieldPath,
                "Previous governance action \(name) is neither the last one enacted of its purpose nor still proposed.")
        case .enacted:
            report(
                .cannotCheckProposal, fieldPath,
                "Previous governance action \(name) was enacted. Whether it is the last one of its purpose "
                    + "was not checked: the chain backend does not tell.", isWarning: true)
        case nil:
            report(
                .cannotCheckProposal, fieldPath,
                "Previous governance action \(name) can no longer be voted on. Whether a proposal may still follow "
                    + "it was not checked: the context does not say if it was enacted or removed.", isWarning: true)
        }
    }

    // MARK: Hard fork

    /// The version has to follow the current one, or that of the hard fork
    /// still proposed that this one names.
    private mutating func checkVersion(_ action: HardForkInitiationAction, fieldPath: String) {
        guard let proposed = ProtocolVersionNumber(action.protocolVersion) else {
            report(.malformedProposal, fieldPath, "The proposal names no protocol version.")
            return
        }
        let current = protocolParams.version
        let before: ProtocolVersionNumber
        if proposed.major > current.major + 1 {
            before = current
        } else if let id = action.id {
            if enacted(id) != nil {
                before = current
            } else if let previous = self.proposed(id) {
                if previous.state == .enacted {
                    before = current
                } else if previous.actionType == nil || previous.actionType == .hardForkInitiation,
                    previous.state == .pending || (previous.state == nil && previous.isActive) {
                    guard let version = previous.proposedProtocolVersion else {
                        report(
                            .cannotCheckProposal, fieldPath,
                            "Whether version \(proposed) can follow the hard fork \(RegistrationKey.of(id)) proposes "
                                + "was not checked: that version is not known.", isWarning: true)
                        return
                    }
                    before = version
                } else {
                    return
                }
            } else {
                // Its absence, or that it was not looked up, is reported above.
                return
            }
        } else {
            before = current
        }
        if !before.canBeFollowed(by: proposed) {
            report(
                .proposalCantFollow, fieldPath,
                "Protocol version \(proposed) cannot follow version \(before).",
                hint: "Propose \(before.major + 1).0 or \(before.major).\(before.minor + 1).")
        }
    }

    // MARK: Parameter update

    /// The ledger's `ppuWellFormed`.
    private mutating func checkParameterUpdate(_ update: ProtocolParamUpdate, fieldPath: String) {
        let major = protocolParams.protocolVersion.major
        var problems: [String] = []
        if case .orderedDict(let fields)? = try? update.toPrimitive(), fields.isEmpty {
            problems.append("it changes nothing")
        }
        func check(_ isZero: Bool, _ name: String) {
            if isZero { problems.append("\(name) is zero") }
        }
        check(update.maxBlockBodySize == 0, "maxBlockBodySize")
        check(update.maxTransactionSize == 0, "maxTxSize")
        check(update.maxBlockHeaderSize == 0, "maxBlockHeaderSize")
        check(update.maxValueSize == 0, "maxValueSize")
        check(update.collateralPercentage == 0, "collateralPercentage")
        check(update.committeeTermLimit == 0, "committeeMaxTermLength")
        check(update.governanceActionValidityPeriod == 0, "govActionLifetime")
        check(update.poolDeposit == 0, "stakePoolDeposit")
        check(update.governanceActionDeposit == 0, "govActionDeposit")
        check(update.drepDeposit == 0, "dRepDeposit")
        check(major >= 10 && update.adaPerUtxoByte == 0, "utxoCostPerByte")
        check(major >= 11 && update.nOpt == 0, "stakePoolTargetNum")
        guard !problems.isEmpty else { return }
        report(
            .malformedProposal, fieldPath,
            "The ledger refuses this parameter update: \(problems.joined(separator: ", ")).")
    }

    // MARK: Committee update

    private mutating func checkCommitteeUpdate(_ action: UpdateCommittee, fieldPath: String) {
        // No credential should appear in both the add set and the remove set
        let conflicts = Set(action.credentialEpochs.keys).intersection(action.coldCredentials)
        if !conflicts.isEmpty {
            report(
                .conflictingCommitteeUpdate, fieldPath,
                "Committee update has \(conflicts.count) credential(s) in both the add and remove sets: "
                    + conflicts.map { "\($0)" }.sorted().joined(separator: ", "))
        }
        guard let epoch = context.currentEpoch else { return }
        for (member, end) in action.credentialEpochs.sorted(by: { "\($0.key)" < "\($1.key)" }) where end <= epoch {
            report(
                .expirationEpochTooSmall, fieldPath,
                "Committee member \(member) expiration epoch \(end) must be greater than current epoch \(epoch).")
        }
    }

    // MARK: Guardrails

    /// A parameter change and a treasury withdrawal name the guardrails script
    /// of the constitution in force, or none when it has none.
    mutating func checkGuardrails(_ proposals: [ProposalProcedure]) {
        var named: [(path: String, hash: String?)] = []
        for (i, proposal) in proposals.enumerated() {
            let path = "transaction_body.proposal_procedures[\(i)].gov_action.policy_hash"
            switch proposal.govAction {
            case .parameterChangeAction(let a): named.append((path, a.policyHash?.payload.toHex))
            case .treasuryWithdrawalsAction(let a): named.append((path, a.policyHash?.payload.toHex))
            default: break
            }
        }
        guard let first = named.first else { return }

        let expected: String?
        switch context.guardrailsScript {
        case .hash(let hash): expected = hash.lowercased()
        case GuardrailsScript.none?: expected = nil
        case nil:
            // No constitution takes two different ones.
            if let other = named.first(where: { $0.hash != first.hash }) {
                report(
                    .invalidConstitutionPolicyHash, other.path,
                    "This proposal names guardrails script \(other.hash ?? "none"), and another in this "
                        + "transaction \(first.hash ?? "none"). A constitution has one.")
            } else {
                report(
                    .cannotCheckProposal, first.path,
                    "Whether guardrails script \(first.hash ?? "none") is the constitution's was not checked: "
                        + "the constitution's is not known.",
                    hint: "Supply guardrailsScript in the validation context.", isWarning: true)
            }
            return
        }
        for (path, hash) in named where hash != expected {
            report(
                .invalidConstitutionPolicyHash, path,
                "The proposal names guardrails script \(hash ?? "none"), but the constitution's is \(expected ?? "none").",
                hint: "Name the guardrails script of the constitution in force.")
        }
    }
}
