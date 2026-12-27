import Foundation
import SwiftCardanoChain
import SwiftCardanoCore
import SwiftCardanoUPLC
import Testing

@testable import SwiftCardanoTxValidator

@Suite("Audit: phase 2")
struct PhaseTwoAuditTests {
    private typealias Script = SwiftCardanoUPLC.Term<DeBruijn>

    private static func force(_ term: Script) -> Script { .force(term) }
    private static func apply(_ function: Script, _ argument: Script) -> Script { .apply(function: function, argument: argument) }

    /// Runs until it is stopped: `(\x -> x x) (\x -> x x)`.
    private static var endless: Script {
        let twice = Script.lambda(
            parameterName: DeBruijn(0), body: apply(.var(DeBruijn(1)), .var(DeBruijn(1))))
        return apply(twice, twice)
    }
    /// Traces `text` `count` times, then goes on with `last`.
    private static func tracing(_ text: String, _ count: Int, then last: Script) -> Script {
        (0..<count).reduce(last) { rest, _ in
            apply(apply(force(.builtin(.trace)), .constant(.string(text))), rest)
        }
    }

    private func script(_ term: Script) throws -> PlutusV2Script { PlutusV2Script(data: try Make.plutus(term, arguments: 3)) }

    /// Spends one output per unit in `units`, each locked by `script`.
    private func spending(
        _ script: PlutusV2Script, _ units: [ExecutionUnits], redeemers: [Int]? = nil, valid: Bool = true,
        _ change: (inout TransactionBody) -> Void = { _ in }
    ) throws -> (transaction: Transaction, resolved: [UTxO]) {
        let address = try Make.address(script: scriptHash(script: .plutusV2Script(script)))
        let inputs = units.indices.map { Make.input(0xA1, UInt16($0)) }
        let body = try Make.body { $0.inputs = .list(inputs); change(&$0) }
        let all = units.enumerated().map {
            Redeemer(tag: .spend, index: $0.offset, data: .bigInt(.int(0)), exUnits: $0.element)
        }
        let used = redeemers.map { $0.map { all[$0] } } ?? all
        return (
            Make.transaction(
                body, TransactionWitnessSet(plutusV2Script: .list([script]), redeemers: used.isEmpty ? nil : .list(used)),
                valid: valid),
            inputs.map {
                UTxO(input: $0, output: Make.output(address, 10_000_000, datum: DatumOption(datum: PlutusData.bigInt(.int(1)))))
            })
    }

    private func evaluate(
        _ made: (transaction: Transaction, resolved: [UTxO]), chain: (any ChainContext)? = nil
    ) async throws -> Phase2Outcome {
        try await Phase2Validator().evaluate(
            transaction: made.transaction, resolvedInputs: made.resolved,
            chainContext: chain ?? MockChainContext(protocolParams: loadProtocolParams()))
    }

    private let large = ExecutionUnits(mem: 1_000_000, steps: 1_000_000_000)
    private let tiny = ExecutionUnits(mem: 1, steps: 1)

    @Test("Declared units are compared with the redeemer's own (42)")
    func declaredUnits() async throws {
        let passing = try script(.constant(.unit))
        // Listed the other way round from what they point at.
        let made = try spending(passing, [tiny, large], redeemers: [1, 0])
        let outcome = try await evaluate(made)
        #expect(outcome.redeemerEvalResults.map(\.declaredBudget?.memory) == [large.mem, tiny.mem])
        #expect(outcome.result.allIssues.map(\.kind) == [.excessiveExecutionUnits, .executionBudgetExceeded])
        #expect(outcome.result.allIssues.map(\.fieldPath) == [
            "transaction_witness_set.redeemers[0]", "transaction_witness_set.redeemers[1]"])
        // The hint says how much it takes.
        let consumed = try #require(outcome.redeemerEvalResults[1].consumedBudget)
        #expect(outcome.result.errors[0].message.contains("consumes \(consumed.memory) memory"))
    }

    @Test("The limit is the chain's, above 14 million too (43)")
    func higherLimit() async throws {
        let heavy = try script(Self.tracing(String(repeating: "x", count: 10), 1, then: Self.endless))
        let parameters = try Make.parameters(["maxTxExecutionUnits": ["memory": 16_500_000, "steps": 10_000_000_000]])
        let units = ExecutionUnits(mem: 16_400_000, steps: 9_900_000_000)
        let outcome = try await evaluate(spending(heavy, [units]), chain: MockChainContext(protocolParams: parameters))
        let consumed = try #require(outcome.redeemerEvalResults.first?.consumedBudget)
        #expect(consumed.memory > 14_000_000 && consumed.memory < 17_000_000)
    }

    @Test("A script without a redeemer is reported once, whether or not there are others (44)")
    func missingRedeemer() async throws {
        let passing = try script(.constant(.unit))
        for redeemers in [[], [0]] {
            let made = try spending(passing, [large, large], redeemers: redeemers)
            let outcome = try await evaluate(made)
            #expect(outcome.result.errors.filter { $0.kind == .missingRedeemer }.count == 2 - redeemers.count)
            let report = try await TxValidator().validate(
                transaction: made.transaction, protocolParams: loadProtocolParams(),
                context: ValidationContext(resolvedInputs: made.resolved),
                chainContext: MockChainContext(protocolParams: loadProtocolParams()))
            #expect(!report.isValid)
            #expect(report.allErrors.filter { $0.kind == .missingRedeemer }.count == 2 - redeemers.count)
        }
    }

    @Test("A needed script that may be native is a warning until its input is known (44)")
    func perhapsNative() async throws {
        let body = try Make.body { $0.mint = Make.assets(1, 1); $0.referenceInputs = .list([Make.input(0xA2)]) }
        let outcome = try await evaluate((Make.transaction(body), Make.resolved()))
        #expect(outcome.result.allIssues.map(\.kind) == [.missingRedeemer])
        #expect(outcome.result.errors.isEmpty)
    }

    @Test("The validity flag must say what the scripts do (45)")
    func validityFlag() async throws {
        let (passing, failing) = (try script(.constant(.unit)), try script(.error))
        func kinds(_ script: PlutusV2Script, _ valid: Bool) async throws -> [ValidationError.Kind] {
            try await evaluate(spending(script, [large], valid: valid)).result.errors.map(\.kind)
        }
        #expect(try await kinds(passing, true) == [])
        #expect(try await kinds(passing, false) == [.validityFlagMismatch])
        #expect(try await kinds(failing, true) == [.plutusScriptFailed])
        #expect(try await kinds(failing, false) == [.plutusScriptFailed])

        // Without a script it is phase 1 that tells.
        let context = ValidationContext(resolvedInputs: try Make.resolved())
        #expect(try ValidityFlagRule().issues(Make.body(), TransactionWitnessSet(), valid: false, context).errors
            == [.validityFlagMismatch])
        #expect(try ValidityFlagRule().issues(Make.body(), TransactionWitnessSet(), valid: true, context).isEmpty)
        #expect(try ValidityFlagRule().issues(Make.body(), TransactionWitnessSet(), valid: false).warnings
            == [.cannotCheckValidityFlag])
        let made = try spending(passing, [large], valid: false)
        let report = try await TxValidator().validatePhase1(
            transaction: made.transaction, protocolParams: loadProtocolParams(),
            context: ValidationContext(resolvedInputs: made.resolved))
        #expect(report.allWarnings.contains { $0.kind == .cannotCheckValidityFlag })
        #expect(!report.isComplete)
    }

    @Test("All the scripts of a transaction together do about one transaction's work (60)")
    func boundedWork() async throws {
        let endless = try script(Self.endless)
        for units in [tiny, ExecutionUnits(mem: 14_000_000, steps: 10_000_000_000)] {
            let outcome = try await evaluate(spending(endless, Array(repeating: units, count: 60)))
            let memory = outcome.redeemerEvalResults.compactMap(\.consumedBudget?.memory).reduce(0, +)
            #expect(memory < 2 * 14_000_000 + 60 * 1_000, "\(memory)")
            #expect(outcome.result.errors.count == 60)
            #expect(outcome.result.errors.allSatisfy { $0.kind == .executionBudgetExceeded })
        }
    }

    @Test("A transaction over the maximum size is not run (60)")
    func tooLarge() async throws {
        let made = try spending(script(.constant(.unit)), [large]) {
            $0.referenceInputs = .list((0..<500).map { Make.input(0xB0, UInt16($0)) })
        }
        let outcome = try await evaluate(made)
        #expect(outcome.result.errors.map(\.kind) == [.scriptsNotEvaluated])
        #expect(outcome.redeemerEvalResults.isEmpty)
    }

    @Test("What scripts trace is cut to size, in messages and in JSON (61)")
    func boundedLogs() async throws {
        let text = String(repeating: "é", count: 4_000)
        for last in [Script.constant(.unit), .error] {
            let outcome = try await evaluate(spending(
                // An argument is evaluated first, so the long text is traced
                // first and `last` comes after them all.
                script(Self.apply(
                    .lambda(parameterName: DeBruijn(0), body: last),
                    Self.tracing("short", 150, then: Self.tracing(text, 1, then: .constant(.unit))))),
                [large, large]))
            let logs = outcome.redeemerEvalResults.flatMap(\.logs)
            #expect(logs.contains { $0.contains("more bytes left out") })
            #expect(logs.contains { $0.contains("more log messages left out") })
            #expect(logs.map(\.utf8.count).reduce(0, +) < LogLimit.totalBytes + 1_000)
            #expect(try JSONExport.encode(outcome.redeemerEvalResults).utf8.count < 100_000)
            #expect(outcome.result.errors.allSatisfy { $0.message.utf8.count < 5_000 })
        }
        var limit = LogLimit()
        for _ in 0..<100 { _ = limit.take(Array(repeating: String(repeating: "x", count: 5_000), count: 100)) }
        #expect(limit.take(["more"]) == ["(1 more log messages left out)"])
    }

    @Test("A failed look at the slot times is named, and matters only when the scripts need them (66, 67)")
    func slotTimes() async throws {
        let passing = try script(.constant(.unit))
        // The mock's genesis lookup throws.
        #expect(try await evaluate(spending(passing, [large])).result.errors.isEmpty)
        let bounded = try spending(passing, [large]) { $0.ttl = 1_000 }
        let failed = try await evaluate(bounded)
        #expect(failed.result.errors.map(\.kind) == [.scriptsNotEvaluated])
        #expect(failed.result.errors[0].message.contains("notImplemented"))
        #expect(failed.redeemerEvalResults[0].notEvaluatedReason != nil)
        #expect(!failed.result.isValid && !failed.result.isComplete)

        // A context that knows its own chain is asked.
        let timeline = try SlotTimeline(systemStart: Date(timeIntervalSince1970: 0), slotLengthMilliseconds: 1_000)
        let known = StubChainContext(parameters: try loadProtocolParams(), timeline: timeline)
        #expect(try await evaluate(bounded, chain: known).result.errors.isEmpty)
    }

    @Test("An input that was not resolved is not the script's failure (52)")
    func unresolvedInput() async throws {
        let made = try spending(script(.constant(.unit)), [large, large])
        let outcome = try await evaluate((made.transaction, Array(made.resolved.prefix(1))))
        #expect(!outcome.result.errors.isEmpty)
        #expect(outcome.result.errors.allSatisfy { $0.kind == .scriptsNotEvaluated })
    }

    @Test("Warnings leave a report valid, unfinished checks leave it incomplete (52)")
    func verdict() throws {
        func result(_ kind: ValidationError.Kind, isWarning: Bool) -> ValidationResult {
            .invalid([ValidationError(kind: kind, fieldPath: "x", message: "x", isWarning: isWarning)])
        }
        #expect(result(.feeTooBig, isWarning: true).isValid && result(.feeTooBig, isWarning: true).isComplete)
        #expect(result(.excessiveExecutionUnits, isWarning: true).isValid)
        #expect(!result(.valueNotConserved, isWarning: false).isValid)
        let unfinished = result(.cannotCheckBalance, isWarning: true)
        #expect(unfinished.isValid && !unfinished.isComplete)
        #expect(try JSONExport.encode(result(.feeTooBig, isWarning: true)).contains("\"valid\""))
        let decoded = try JSONExport.decode(ValidationResult.self, from: JSONExport.encode(unfinished))
        #expect(decoded.allIssues.map(\.kind) == [.cannotCheckBalance])
    }
}
