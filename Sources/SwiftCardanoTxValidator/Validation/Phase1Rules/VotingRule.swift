import Foundation
import SwiftCardanoCore

/// Validates Conway-era voting procedures.
///
/// For each vote cast in `transaction_body.voting_procedures`, checks:
/// - The voter (committee hot key, DRep, or stake pool) is known to the ledger once the
///   transaction's own certificates have been applied
/// - From protocol version 11, a committee voter is an elected member
/// - The governance action being voted on exists and can still be voted on
/// - The voter's role may vote on that type of action
///
/// A check whose chain state the context does not hold is skipped, or reported as not
/// made when the context holds part of it.
public struct VotingRule: ValidationRule {
    public let name = "voting"

    public init() {}

    public func validate(
        transaction: Transaction,
        context: ValidationContext,
        protocolParams: ProtocolParameters
    ) throws -> [ValidationError] {
        guard (context.era ?? .conway) >= .conway,
            let votes = transaction.transactionBody.votingProcedures?.allVotes
        else { return [] }

        let state = CertificateState.after(
            transaction.transactionBody, context: context, protocolParams: protocolParams)
        var issues: [ValidationError] = []

        for (voter, action, _) in votes {
            let id = RegistrationKey.of(action)
            func report(_ kind: ValidationError.Kind, _ message: String, isWarning: Bool = false) {
                issues.append(ValidationError(
                    kind: kind, fieldPath: "transaction_body.voting_procedures[\(id)]", message: message,
                    isWarning: isWarning))
            }

            checkVoter(voter, state: state, context: context, protocolParams: protocolParams, report: report)

            guard let known = context.findGovActionContext(
                transactionId: action.transactionID.payload.toHex, govActionIndex: action.govActionIndex)
            else {
                // ChainLookupRule reports a failed lookup.
                if !context.isUnavailable(.govAction, id), !context.govActionContexts.isEmpty {
                    report(.govActionsDoNotExist, "Governance action \(id) does not exist in the ledger state.")
                }
                continue
            }
            if !known.isActive {
                report(
                    .votingOnExpiredGovAction,
                    "Governance action \(id) can no longer be voted on (expired, dropped or enacted).")
            }
            guard let type = known.actionType else { continue }
            let role = DetailViews.voterRole(voter)
            switch mayVote(
                voter, on: type, changesSecurityParameters: known.changesSecurityParameters,
                isBootstrapPhase: protocolParams.isBootstrapPhase)
            {
            case true?: break
            case false?:
                let phase = protocolParams.isBootstrapPhase ? " in the Conway bootstrap phase" : ""
                report(
                    .disallowedVoter,
                    "A \(role.role) voter (\(role.credential)) is not permitted to vote on \(type) actions\(phase) (CIP-1694).")
            case nil:
                report(
                    .cannotCheckVote,
                    "Whether stake pools may vote on \(id) was not checked: which parameters it changes is not known. "
                        + "They may only when it changes a security parameter.",
                    isWarning: true)
            }
        }
        return issues
    }

    // MARK: - Voters

    private func checkVoter(
        _ voter: Voter, state: CertificateState, context: ValidationContext, protocolParams: ProtocolParameters,
        report: (ValidationError.Kind, String, Bool) -> Void
    ) {
        let (role, credential) = DetailViews.voterRole(voter)
        let status: CertificateState.Status
        let subject: ValidationContext.Subject
        let what: String
        switch voter.credential {
        case .constitutionalCommitteeHotKeyhash, .constitutionalCommitteeHotScriptHash:
            (status, subject, what) = (state.committeeHot(credential), .committeeHot, "Constitutional committee hot credential")
        case .drepKeyhash, .drepScriptHash:
            (status, subject, what) = (state.drep(credential), .drep, "DRep")
        case .stakePoolKeyhash:
            (status, subject, what) = (state.pool(credential), .pool, "Stake pool")
        }

        switch status {
        case .registered:
            guard role == "committee", protocolParams.refusesUnelectedCommittee else { break }
            switch state.isElected(hot: credential) {
            case true?: break
            case false?:
                report(
                    .unelectedCommitteeVoter,
                    "\(what) \(credential) is authorized by someone who is not a member of the committee in force.",
                    false)
            case nil:
                report(
                    .cannotCheckVote,
                    "Whether \(credential) is the hot credential of an elected committee member was not checked: "
                        + "the context does not hold the committee in force.", true)
            }
        case .unregistered, .absent:
            report(.voterDoesNotExist, "\(what) \(credential) is not registered or authorized in the ledger state.", false)
        case .unknown:
            if context.hasRegistrations, !context.isUnavailable(subject, credential) {
                report(
                    .cannotCheckVote, "Whether \(role) voter \(credential) exists was not checked: "
                        + "the context does not say.", true)
            }
        }
    }

    // MARK: - CIP-1694 voting permission matrix

    /// Whether a voter's role may vote on an action type, or `nil` when that
    /// depends on parameters that are not known.
    ///
    /// | Action type         | Committee | DRep | Stake pool |
    /// |---------------------|-----------|------|------------|
    /// | NoConfidence        | no        | yes  | yes        |
    /// | UpdateCommittee     | no        | yes  | yes        |
    /// | NewConstitution     | yes       | yes  | no         |
    /// | HardForkInitiation  | yes       | yes  | yes        |
    /// | ParameterChange     | yes       | yes  | only when it changes a security parameter |
    /// | TreasuryWithdrawals | yes       | yes  | no         |
    /// | InfoAction          | yes       | yes  | yes        |
    ///
    /// In the bootstrap phase DReps vote on info actions only, and nobody on
    /// anything but parameter changes, hard forks and info.
    private func mayVote(
        _ voter: Voter, on type: GovActionType, changesSecurityParameters: Bool?, isBootstrapPhase: Bool
    ) -> Bool? {
        if isBootstrapPhase, ![.parameterChange, .hardForkInitiation, .info].contains(type) { return false }
        switch voter.credential {
        case .constitutionalCommitteeHotKeyhash, .constitutionalCommitteeHotScriptHash:
            return type != .noConfidence && type != .updateCommittee
        case .drepKeyhash, .drepScriptHash:
            return !isBootstrapPhase || type == .info
        case .stakePoolKeyhash:
            switch type {
            case .noConfidence, .updateCommittee, .hardForkInitiation, .info: return true
            case .treasuryWithdrawals, .newConstitution: return false
            case .parameterChange: return changesSecurityParameters
            }
        }
    }
}
