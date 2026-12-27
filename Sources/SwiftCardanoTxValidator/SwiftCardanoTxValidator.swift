import Foundation
import SwiftCardanoCore
import SwiftCardanoChain
import Logging

// MARK: - TxValidator

/// Main entry point for the SwiftCardanoTxValidator library.
///
/// ```swift
/// let validator = TxValidator()
/// let report = try await validator.validate(
///     cborHex: rawTxHex,
///     protocolParams: pp,
///     context: ValidationContext(resolvedInputs: utxos, currentSlot: 42_000_000, network: .mainnet)
/// )
/// print(report.phase1Result.isValid)
/// print(try report.toJSON())
/// ```
public struct TxValidator: Sendable {

    private let parser: TransactionParser
    private let phase1: Phase1Validator
    private let phase2: Phase2Validator
    private let logger: Logger

    // MARK: - Init

    public init(
        additionalRules: [any ValidationRule] = [],
        logger: Logger = Logger(label: "SwiftCardanoTxValidator")
    ) {
        self.parser  = TransactionParser()
        self.phase1  = Phase1Validator(additionalRules: additionalRules, logger: logger)
        self.phase2  = Phase2Validator()
        self.logger  = logger
    }

    // MARK: - Inspect

    /// Parse CBOR hex and return a human-readable `TransactionView`.
    public func inspect(cborHex: String) throws -> TransactionView {
        try parser.view(cborHex: cborHex)
    }

    // MARK: - Data discovery

    /// Inspect a transaction and return the complete list of chain state that must be
    /// fetched before running full validation.
    ///
    /// - Parameters:
    ///   - cborHex: Hex-encoded CBOR transaction.
    ///   - network: The network of the stake addresses that certificates name by
    ///     credential alone. Without one it is read off the transaction.
    /// - Returns: Structured list of everything the caller must fetch.
    public func necessaryData(cborHex: String, network: NetworkId? = nil) throws -> NecessaryData {
        let transaction = try parser.parse(cborHex: cborHex)
        return NecessaryData.from(transaction, network: network)
    }

    /// Extract all fields of a transaction as a flat list.
    public func fields(cborHex: String) throws -> [FieldView] {
        try parser.fields(cborHex: cborHex)
    }

    // MARK: - Validate (Phase-1 only)

    /// Parse and run Phase-1 ledger rule checks.
    ///
    /// - Parameters:
    ///   - cborHex: Hex-encoded CBOR transaction.
    ///   - protocolParams: Current protocol parameters.
    ///   - context: Optional resolved inputs, current slot, and network.
    public func validatePhase1(
        cborHex: String,
        protocolParams: ProtocolParameters,
        context: ValidationContext = ValidationContext()
    ) async throws -> TxValidatorReport {
        try await validate(cborHex: cborHex, protocolParams: protocolParams, context: context, chainContext: nil)
    }

    // MARK: - Validate (Phase-1 + Phase-2)

    /// Full validation pipeline: parse → Phase-1 → Phase-2 (if requested).
    ///
    /// The transaction is read by the latest era whose ledger reads it. When
    /// the context names a later era, that it is unreadable there is an error;
    /// when it names none, the transaction is validated under an era that reads it.
    ///
    /// - Parameters:
    ///   - cborHex: Hex-encoded CBOR transaction.
    ///   - protocolParams: Current protocol parameters.
    ///   - context: Resolved inputs, current slot, and network.
    ///   - chainContext: Required for Phase-2 script execution. Pass `nil` to skip Phase-2.
    public func validate(
        cborHex: String,
        protocolParams: ProtocolParameters,
        context: ValidationContext = ValidationContext(),
        chainContext: (any ChainContext)? = nil
    ) async throws -> TxValidatorReport {
        let decoded = try parser.decode(cborHex: cborHex)
        let era = context.era ?? decoded.possibleEras.latest
        var issues: [ValidationError] = []
        if era > decoded.era {
            issues.append(ValidationError(
                kind: .undecodableInEra,
                fieldPath: "transaction",
                message: "The \(era) ledger cannot read this transaction, only the \(decoded.era) one can: "
                    + (decoded.refusals[era] ?? "it does not decode") + ".",
                hint: "Encode the transaction by the rules of the \(era) era."
            ))
        }
        return try await validate(
            transaction: decoded.transaction, view: try parser.buildView(decoded), protocolParams: protocolParams,
            context: context.with(era: era), chainContext: chainContext, decodeIssues: issues)
    }

    // MARK: - Transaction overloads

    /// Parse and return a human-readable ``TransactionView`` from an already-decoded transaction.
    public func inspect(transaction: Transaction) throws -> TransactionView {
        try parser.buildView(transaction: transaction)
    }

    /// Return the chain-state fetch requirements for an already-decoded transaction.
    public func necessaryData(transaction: Transaction, network: NetworkId? = nil) -> NecessaryData {
        NecessaryData.from(transaction, network: network)
    }

    /// Run Phase-1 ledger rule checks on an already-decoded transaction.
    ///
    /// - Parameters:
    ///   - transaction: The decoded transaction.
    ///   - protocolParams: Current protocol parameters.
    ///   - context: Optional resolved inputs, current slot, and network.
    public func validatePhase1(
        transaction: Transaction,
        protocolParams: ProtocolParameters,
        context: ValidationContext = ValidationContext()
    ) async throws -> TxValidatorReport {

        try await validate(
            transaction: transaction, protocolParams: protocolParams, context: context, chainContext: nil)
    }

    /// Full validation pipeline on an already-decoded transaction: Phase-1 → Phase-2 (if requested).
    ///
    /// - Parameters:
    ///   - transaction: The decoded transaction.
    ///   - protocolParams: Current protocol parameters.
    ///   - context: Resolved inputs, current slot, and network.
    ///   - chainContext: Required for Phase-2 script execution. Pass `nil` to skip Phase-2.
    public func validate(
        transaction: Transaction,
        protocolParams: ProtocolParameters,
        context: ValidationContext = ValidationContext(),
        chainContext: (any ChainContext)? = nil
    ) async throws -> TxValidatorReport {

        try await validate(
            transaction: transaction, view: try parser.buildView(transaction: transaction),
            protocolParams: protocolParams, context: context, chainContext: chainContext, decodeIssues: [])
    }

    /// Phase 1, then phase 2 if there is a chain context and a script to run.
    ///
    /// One after another: `ProtocolParameters` and `any ChainContext` are not
    /// unconditionally `Sendable`, so they cannot go to concurrent child tasks.
    private func validate(
        transaction: Transaction,
        view: TransactionView,
        protocolParams: ProtocolParameters,
        context: ValidationContext,
        chainContext: (any ChainContext)?,
        decodeIssues: [ValidationError]
    ) async throws -> TxValidatorReport {
        logger.debug("Validating transaction \(view.txId)")

        var issues = decodeIssues
        issues += try await phase1.validate(
            transaction: transaction, context: context, protocolParams: protocolParams
        ).allIssues

        let hasScripts = try Phase2Validator.isNeeded(for: transaction, context: context)
        var phase2Outcome: Phase2Outcome?
        if hasScripts, let chainContext {
            let outcome = try await phase2.evaluate(
                transaction: transaction,
                resolvedInputs: context.resolvedInputs,
                chainContext: chainContext
            )
            // Both phases find a script that has no redeemer. Say it once.
            let found = Set(issues.filter { $0.kind == .missingRedeemer }.map(\.message))
            let remaining = outcome.result.allIssues.filter {
                $0.kind != .missingRedeemer || !found.contains($0.message)
            }
            phase2Outcome = Phase2Outcome(
                result: remaining.isEmpty ? .valid : .invalid(remaining),
                redeemerEvalResults: outcome.redeemerEvalResults)
        } else if hasScripts, !transaction.valid {
            issues.append(ValidationError(
                kind: .cannotCheckValidityFlag,
                fieldPath: "transaction.valid",
                message: "The transaction is marked invalid. Whether its scripts fail was not checked: "
                    + "they were not run.",
                hint: "Validate with a chain context to run the scripts.",
                isWarning: true
            ))
        }

        return TxValidatorReport(
            transactionView: view,
            phase1Result: issues.isEmpty ? .valid : .invalid(issues),
            phase2Result: phase2Outcome?.result,
            redeemerEvalResults: phase2Outcome?.redeemerEvalResults
        )
    }
}

// MARK: - TxValidatorReport

/// The combined output of parsing and validation.
public struct TxValidatorReport: Sendable, Codable {

    /// Human-readable representation of the transaction.
    public let transactionView: TransactionView

    /// Results of Phase-1 ledger rule checks.
    public let phase1Result: ValidationResult

    /// Results of Phase-2 Plutus script execution, or `nil` if Phase-2 was not run.
    public let phase2Result: ValidationResult?

    /// Per-redeemer evaluation details from Phase-2, or `nil` if Phase-2 was not run.
    public let redeemerEvalResults: [RedeemerEvalResult]?

    // MARK: - Convenience

    /// All hard errors from both phases (warnings excluded).
    public var allErrors: [ValidationError] {
        phase1Result.errors + (phase2Result?.errors ?? [])
    }

    /// All warnings from both phases.
    public var allWarnings: [ValidationError] {
        phase1Result.warnings + (phase2Result?.warnings ?? [])
    }

    /// `true` if there are no hard errors in either phase.
    ///
    /// Warnings do not count, and one may say that a check was not made: ask
    /// for ``isComplete`` too before relying on the answer.
    public var isValid: Bool {
        phase1Result.isValid && (phase2Result?.isValid ?? true)
    }

    /// `true` if every check was made: no input or chain state was missing, and
    /// the transaction's Plutus scripts, if it has any, were run.
    public var isComplete: Bool {
        phase1Result.isComplete && (phase2Result?.isComplete ?? !transactionView.hasPlutusScripts)
    }

    // MARK: - JSON export

    /// Pretty-printed JSON string representation of the full report.
    public func toJSON() throws -> String {
        try JSONExport.encode(self)
    }
}
