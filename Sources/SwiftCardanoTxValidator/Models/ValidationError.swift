import Foundation

/// A single validation error found in a Cardano transaction.
public struct ValidationError: Sendable, Codable, Equatable {

    // MARK: - Error kinds

    public enum Kind: String, Sendable, Codable, Equatable {
        // Phase-1 errors
        case feeTooSmall
        case feeTooBig  // warning: fee more than 10% above minimum
        case valueNotConserved
        case tooManyCollateralInputs
        case noCollateralInputs
        case insufficientCollateral
        case incorrectTotalCollateral
        case collateralLockedByScript
        case collateralContainsNonAdaAssets
        case collateralReturnTooSmall
        case collateralUnnecessary  // warning
        case totalCollateralNotDeclared  // warning
        case collateralUsesRewardAddress  // warning
        case scriptDataHashMismatch
        case outsideValidityInterval
        /// The transaction runs a Plutus script and its TTL is too far ahead
        /// for the ledger to say when it is.
        case outsideForecast
        case missingRequiredSigner
        case missingVKeyWitness
        case extraneousSignature
        case invalidSignature
        case outputTooSmall
        case outputValueTooBig
        case networkIdMismatch
        case auxiliaryDataHashMissing
        case auxiliaryDataHashUnexpected
        case auxiliaryDataHashMismatch
        case inputSetEmpty
        case maximumTransactionSizeExceeded
        case executionUnitsTooLarge
        case referenceInputOverlapsWithInput
        case badInput  // input UTxO not in the UTxO set, or listed twice
        case inputAlreadySpent  // input UTxO found on-chain but already spent
        case inputsNotSorted  // warning
        // Phase-2 errors
        case plutusScriptFailed
        case missingRedeemer
        case missingDatum
        case missingScript
        case extraneousRedeemer
        case executionBudgetExceeded
        case excessiveExecutionUnits  // warning: declared >> calculated
        // Witness errors
        case extraneousScript  // script in witness set not required
        case extraneousDatum  // datum in witness set not referenced
        case nativeScriptFailed  // timelock or multisig evaluation failed
        case depositMismatch  // cert/proposal deposit ≠ protocol param
        // Balance — withdrawal / treasury errors (Batch 6)
        case treasuryValueMismatch
        case wrongWithdrawalAmount
        case withdrawalNotDelegatedToDRep
        case rewardAccountNotExisting
        // Balance — refund warnings (Batch 6)
        /// warning: the transaction's script_data_hash could not be recomputed
        /// faithfully, because an unresolved input leaves the set of
        /// Plutus languages in play unknown. Distinct from
        /// ``scriptDataHashMismatch``, which asserts the hash is wrong.
        case cannotCheckScriptDataHash  // warning
        /// warning: the unused-witness checks were skipped, because an
        /// unresolved spending input leaves what the transaction requires
        /// unknown. Distinct from ``extraneousScript`` and friends, which
        /// assert that something is not needed.
        case cannotCheckUnusedWitnesses  // warning
        case cannotCheckStakeDeregistrationRefund  // warning
        case cannotCheckDRepDeregistrationRefund  // warning
        /// warning: a deregistration that states no refund gets back the deposit
        /// that was paid, which is not today's.
        case changedDepositRefund  // warning
        /// warning: value conservation was not checked, because a spending
        /// input could not be resolved (reported as ``badInput``).
        case cannotCheckBalance  // warning
        /// warning: the net collateral was not checked, because a collateral
        /// input could not be resolved.
        case cannotCheckCollateral  // warning
        /// warning: a chain-state lookup failed, so a check that depends on
        /// it may report the thing as absent when it could not be read.
        case chainLookupFailed  // warning
        /// The metadata holds a byte string or text longer than 64 bytes.
        case invalidMetadata
        // Registration errors (Batch 6)
        case stakeAlreadyRegistered
        case stakeNotRegistered
        case stakeNonZeroAccountBalance
        case stakePoolNotRegistered
        case wrongRetirementEpoch
        case stakePoolCostTooLow
        case committeeIsUnknown
        case committeeHasPreviouslyResigned
        // Registration warnings (Batch 6)
        case poolAlreadyRegistered  // warning
        case drepAlreadyRegistered
        case committeeAlreadyAuthorized  // warning
        case drepNotRegistered  // warning at protocol version 9 for a delegation
        case duplicateRegistrationInTx  // warning for a pool
        case duplicateCommitteeColdResignationInTx
        case duplicateCommitteeHotRegistrationInTx  // warning
        // Governance proposal errors (Batch 7)
        case govActionsDoNotExist
        case invalidPrevGovActionId
        case proposalCantFollow
        case malformedProposal
        case conflictingCommitteeUpdate
        case expirationEpochTooSmall
        case invalidConstitutionPolicyHash
        case proposalProcedureNetworkIdMismatch
        case treasuryWithdrawalsNetworkIdMismatch
        case zeroTreasuryWithdrawals
        case proposalReturnAccountDoesNotExist
        case treasuryWithdrawalReturnAccountDoesNotExist
        // Voting errors (Batch 7)
        case disallowedVoter
        case votingOnExpiredGovAction
        case voterDoesNotExist
        // Byron / bootstrap witness errors (Batch 8)
        case missingBootstrapWitness  // Byron-addressed input has no matching bootstrap witness
        // Shapes the ledger refuses
        /// A withdrawal names something that is not a reward account.
        case malformedRewardAccount
        /// A Plutus script in the witness set or in an output does not decode,
        /// or uses what its language does not have at this protocol version.
        case malformedScript
        /// An output's Byron address has attributes of more than 64 bytes.
        case byronAddressAttributesTooBig
        /// The hash of a pool's metadata is longer than 32 bytes.
        case poolMetadataHashTooBig
        /// Another pool uses the VRF key of a pool registration (protocol
        /// version 11 on).
        case vrfKeyAlreadyRegistered
        /// The transaction does not decode by the rules of the era it is
        /// validated under.
        case undecodableInEra
        /// The transaction's `isValid` flag is not what running its scripts
        /// gives.
        case validityFlagMismatch
        // Governance in the bootstrap phase and by elected members
        /// The Conway bootstrap phase (protocol version 9) has no such proposal.
        case disallowedProposal
        /// The hot key of a committee voter is not of an elected member
        /// (protocol version 11 on).
        case unelectedCommitteeVoter
        // Checks that were not made, for want of chain data
        case cannotCheckWithdrawal  // warning
        case cannotCheckCertificate  // warning
        case cannotCheckProposal  // warning
        case cannotCheckVote  // warning
        case cannotCheckValidityFlag  // warning
        case cannotCheckForecast  // warning
        /// A script was not run, for want of chain data or because the
        /// transaction is too large. Not a warning, as nothing says it passes.
        case scriptsNotEvaluated
        // Parse errors
        case malformedCBOR
        // Generic fallback
        case unknown

        public var description: String {
            switch self {
            case .feeTooSmall: return "Fee Too Small"
            case .feeTooBig: return "Fee Too Big"
            case .valueNotConserved: return "Value Not Conserved"
            case .tooManyCollateralInputs: return "Too Many Collateral Inputs"
            case .noCollateralInputs: return "No Collateral Inputs"
            case .insufficientCollateral: return "Insufficient Collateral"
            case .incorrectTotalCollateral: return "Incorrect Total Collateral"
            case .collateralLockedByScript: return "Collateral Locked By Script"
            case .collateralContainsNonAdaAssets: return "Collateral Contains Non-Ada Assets"
            case .collateralReturnTooSmall: return "Collateral Return Too Small"
            case .collateralUnnecessary: return "Collateral Unnecessary"
            case .totalCollateralNotDeclared: return "Total Collateral Not Declared"
            case .collateralUsesRewardAddress: return "Collateral Uses Reward Address"
            case .scriptDataHashMismatch: return "Script Data Hash Mismatch"
            case .outsideValidityInterval: return "Outside Validity Interval"
            case .outsideForecast: return "Outside Forecast"
            case .missingRequiredSigner: return "Missing Required Signer"
            case .missingVKeyWitness: return "Missing Verification Key witness"
            case .extraneousSignature: return "Extraneous Signature"
            case .invalidSignature: return "Invalid Signature"
            case .outputTooSmall: return "Output Too Small"
            case .outputValueTooBig: return "Output Value Too Big"
            case .networkIdMismatch: return "Network ID Mismatch"
            case .auxiliaryDataHashMissing: return "Auxiliary Data Hash Missing"
            case .auxiliaryDataHashUnexpected: return "Auxiliary Data Hash Unexpected"
            case .auxiliaryDataHashMismatch: return "Auxiliary Data Hash Mismatch"
            case .inputSetEmpty: return "Input Set Empty"
            case .maximumTransactionSizeExceeded: return "Maximum Transaction Size Exceeded"
            case .executionUnitsTooLarge: return "Execution Units Too Large"
            case .referenceInputOverlapsWithInput: return "Reference Input Overlaps With Input"
            case .badInput: return "Bad Input"
            case .inputAlreadySpent: return "Input Already Spent"
            case .inputsNotSorted: return "Inputs Not Sorted"
            case .plutusScriptFailed: return "Plutus Script Failed"
            case .missingRedeemer: return "Missing Redeemer"
            case .missingDatum: return "Missing Datum"
            case .missingScript: return "Missing Script"
            case .extraneousRedeemer: return "Extraneous Redeemer"
            case .executionBudgetExceeded: return "Execution Budget Exceeded"
            case .excessiveExecutionUnits: return "Excessive Execution Units"
            case .extraneousScript: return "Extraneous Script"
            case .extraneousDatum: return "Extraneous Datum"
            case .nativeScriptFailed: return "Native Script Failed"
            case .depositMismatch: return "Deposit Mismatch"
            case .treasuryValueMismatch: return "Treasury Value Mismatch"
            case .wrongWithdrawalAmount: return "Wrong Withdrawal Amount"
            case .withdrawalNotDelegatedToDRep: return "Withdrawal Not Delegated To DRep"
            case .rewardAccountNotExisting: return "Reward Account Not Existing"
            case .cannotCheckScriptDataHash: return "Script Data Hash Not Verified"
            case .cannotCheckUnusedWitnesses: return "Unused Witness Checks Skipped"
            case .cannotCheckStakeDeregistrationRefund:
                return "Cannot Check Stake Deregistration Refund"
            case .cannotCheckDRepDeregistrationRefund:
                return "Cannot Check DRep Deregistration Refund"
            case .changedDepositRefund: return "Changed Deposit Refund"
            case .cannotCheckBalance: return "Balance Not Checked"
            case .cannotCheckCollateral: return "Collateral Not Checked"
            case .chainLookupFailed: return "Chain Lookup Failed"
            case .invalidMetadata: return "Invalid Metadata"
            case .stakeAlreadyRegistered: return "Stake Already Registered"
            case .stakeNotRegistered: return "Stake Not Registered"
            case .stakeNonZeroAccountBalance: return "Stake Non-Zero Account Balance"
            case .stakePoolNotRegistered: return "Stake Pool Not Registered"
            case .wrongRetirementEpoch: return "Wrong Retirement Epoch"
            case .stakePoolCostTooLow: return "Stake Pool Cost Too Low"
            case .committeeIsUnknown: return "Committee Is Unknown"
            case .committeeHasPreviouslyResigned: return "Committee Has Previously Resigned"
            case .poolAlreadyRegistered: return "Pool Already Registered"
            case .drepAlreadyRegistered: return "DRep Already Registered"
            case .committeeAlreadyAuthorized: return "Committee Already Authorized"
            case .drepNotRegistered: return "DRep Not Registered"
            case .duplicateRegistrationInTx: return "Duplicate Registration In Tx"
            case .duplicateCommitteeColdResignationInTx:
                return "Duplicate Committee Cold Resignation In Tx"
            case .duplicateCommitteeHotRegistrationInTx:
                return "Duplicate Committee Hot Registration In Tx"
            case .govActionsDoNotExist: return "Gov Actions Do Not Exist"
            case .invalidPrevGovActionId: return "Invalid Prev Gov Action Id"
            case .proposalCantFollow: return "Proposal Can't Follow"
            case .malformedProposal: return "Malformed Proposal"
            case .conflictingCommitteeUpdate: return "Conflicting Committee Update"
            case .expirationEpochTooSmall: return "Expiration Epoch Too Small"
            case .invalidConstitutionPolicyHash: return "Invalid Constitution Policy Hash"
            case .proposalProcedureNetworkIdMismatch:
                return "Proposal Procedure Network ID Mismatch"
            case .treasuryWithdrawalsNetworkIdMismatch:
                return "Treasury Withdrawals Network ID Mismatch"
            case .zeroTreasuryWithdrawals: return "Zero Treasury Withdrawals"
            case .proposalReturnAccountDoesNotExist: return "Proposal Return Account Does Not Exist"
            case .treasuryWithdrawalReturnAccountDoesNotExist:
                return "Treasury Withdrawal Return Account Does Not Exist"
            case .disallowedVoter: return "Disallowed Voter"
            case .votingOnExpiredGovAction: return "Voting On Expired Gov Action"
            case .voterDoesNotExist: return "Voter Does Not Exist"
            case .missingBootstrapWitness: return "Missing Bootstrap Witness"
            case .malformedRewardAccount: return "Malformed Reward Account"
            case .malformedScript: return "Malformed Script"
            case .byronAddressAttributesTooBig: return "Byron Address Attributes Too Big"
            case .poolMetadataHashTooBig: return "Pool Metadata Hash Too Big"
            case .vrfKeyAlreadyRegistered: return "VRF Key Already Registered"
            case .undecodableInEra: return "Undecodable In Era"
            case .validityFlagMismatch: return "Validity Flag Mismatch"
            case .disallowedProposal: return "Disallowed Proposal"
            case .unelectedCommitteeVoter: return "Unelected Committee Voter"
            case .cannotCheckWithdrawal: return "Withdrawal Not Checked"
            case .cannotCheckCertificate: return "Certificate Not Checked"
            case .cannotCheckProposal: return "Proposal Not Checked"
            case .cannotCheckVote: return "Vote Not Checked"
            case .cannotCheckValidityFlag: return "Validity Flag Not Checked"
            case .cannotCheckForecast: return "Forecast Horizon Not Checked"
            case .scriptsNotEvaluated: return "Scripts Not Evaluated"
            case .malformedCBOR: return "Malformed CBOR"
            case .unknown: return "Unknown"
            }
        }
    }

    // MARK: - Properties

    /// The category of validation failure.
    public let kind: Kind

    /// Dot-separated CBOR field path, e.g. `"transaction_body.fee"`.
    public let fieldPath: String

    /// Human-readable description of what went wrong.
    public let message: String

    /// Suggested remediation, if available.
    public let hint: String?

    /// Whether this is a warning rather than a hard error.
    public let isWarning: Bool

    // MARK: - Init

    public init(
        kind: Kind,
        fieldPath: String,
        message: String,
        hint: String? = nil,
        isWarning: Bool = false
    ) {
        self.kind = kind
        self.fieldPath = fieldPath
        self.message = message
        self.hint = hint
        self.isWarning = isWarning
    }
}

extension ValidationError {
    /// Whether this says that a check was not made, rather than what one found.
    ///
    /// Such an issue is a warning, but not advice: the transaction may still be
    /// one the ledger refuses. See ``ValidationResult/isComplete``.
    public var isUnfinishedCheck: Bool {
        switch kind {
        case .cannotCheckScriptDataHash, .cannotCheckUnusedWitnesses, .cannotCheckStakeDeregistrationRefund,
            .cannotCheckDRepDeregistrationRefund, .cannotCheckBalance, .cannotCheckCollateral, .chainLookupFailed,
            .cannotCheckWithdrawal, .cannotCheckCertificate, .cannotCheckProposal, .cannotCheckVote,
            .cannotCheckValidityFlag, .cannotCheckForecast, .scriptsNotEvaluated:
            return true
        // As warnings these say that the script may be on an unresolved input.
        case .missingScript, .missingRedeemer:
            return isWarning
        case .unknown:
            return isWarning
        default:
            return false
        }
    }
}
