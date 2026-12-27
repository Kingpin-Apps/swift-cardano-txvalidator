import Foundation
import SwiftCardanoChain
import SwiftCardanoCore
import Testing

@testable import SwiftCardanoTxValidator

@Suite("Audit: forecast horizon (lead)")
struct ForecastAuditTests {
    private let plutus = TransactionWitnessSet(
        redeemers: .list([Redeemer(tag: .spend, index: 0, data: PlutusData.bigInt(.int(1)), exUnits: ExecutionUnits(mem: 1, steps: 1))]))

    private func check(
        ttl: UInt64, at slot: UInt64, _ forecast: ForecastParameters? = .mainnet, network: NetworkId? = nil,
        era: Era? = .conway, _ witnesses: TransactionWitnessSet? = nil, valid: Bool = true
    ) throws -> [ValidationError] {
        try ValidityIntervalRule().issues(
            try Make.body { $0.ttl = SlotNumber(ttl) }, witnesses ?? plutus, valid: valid,
            ValidationContext(currentSlot: slot, network: network, era: era, forecast: forecast))
    }

    // MARK: - The horizon

    @Test("The horizon is the first epoch boundary the stability window reaches")
    func horizon() {
        // Epoch 500 of mainnet starts at 4,492,800 + (500 - 208) * 432,000.
        let epoch: UInt64 = 130_636_800
        let next = epoch + 432_000
        let mainnet = ForecastParameters.mainnet
        #expect(mainnet.horizon(lastBlockSlot: epoch) == next)
        // The last block from which the window ends at the boundary, and the next slot.
        #expect(mainnet.horizon(lastBlockSlot: next - 129_601) == next)
        #expect(mainnet.horizon(lastBlockSlot: next - 129_600) == next + 432_000)
        #expect(mainnet.horizon(lastBlockSlot: next - 1) == next + 432_000)
        #expect(ForecastParameters.preprod.horizon(lastBlockSlot: 86_400) == 86_400 + 432_000)
        #expect(ForecastParameters.preview.horizon(lastBlockSlot: 0) == 86_400)
    }

    @Test("A horizon that is out of range or has no epochs is none")
    func extremes() {
        #expect(ForecastParameters.mainnet.horizon(lastBlockSlot: .max) == nil)
        #expect(ForecastParameters(epochLength: 0, stabilityWindow: 1).horizon(lastBlockSlot: 1) == nil)
        let huge = ForecastParameters(epochLength: .max, stabilityWindow: .max, epochStartSlot: .max)
        #expect(huge.horizon(lastBlockSlot: .max) == nil)
        #expect(ForecastParameters.mainnet.horizon(lastBlockSlot: 0) == 4_492_800)
    }

    // MARK: - From genesis

    private func genesis(
        k: UInt64? = 2160, f: UnitInterval? = UnitInterval(numerator: 1, denominator: 20), epoch: UInt64? = 432_000
    ) throws -> GenesisParameters {
        var json: [String: Any] = [:]
        json["securityParam"] = k
        json["epochLength"] = epoch
        json["activeSlotsCoefficient"] = try f.map {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode($0), options: .fragmentsAllowed)
        }
        return try JSONDecoder().decode(GenesisParameters.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test("Genesis gives the parameters of the public networks")
    func fromGenesis() throws {
        #expect(try ForecastParameters(genesis: genesis(), timeline: .mainnet) == .mainnet)
        #expect(try ForecastParameters(genesis: genesis(), timeline: .preprod) == .preprod)
        #expect(try ForecastParameters(genesis: genesis(k: 432, epoch: 86_400), timeline: .preview) == .preview)
        // 3k/f rounds up.
        let uneven = try ForecastParameters(
            genesis: genesis(k: 5, f: UnitInterval(numerator: 2, denominator: 5)), timeline: .preview)
        #expect(uneven?.stabilityWindow == 38)
    }

    @Test("A genesis that lacks a value, or has an unusable one, gives none")
    func incompleteGenesis() throws {
        for genesis in try [
            genesis(k: nil), genesis(f: nil), genesis(epoch: nil), genesis(epoch: 0), genesis(k: .max),
            genesis(f: UnitInterval(numerator: 0, denominator: 1)),
        ] {
            #expect(ForecastParameters(genesis: genesis, timeline: .mainnet) == nil)
        }
    }

    // MARK: - The rule

    @Test("A Plutus transaction ends before the horizon", arguments: [true, false])
    func boundary(valid: Bool) throws {
        let slot: UInt64 = 130_636_800
        let horizon = slot + 432_000
        #expect(try check(ttl: horizon - 1, at: slot, valid: valid).isEmpty)
        for ttl in [horizon, slot + 31_536_000, .max] {
            let issues = try check(ttl: ttl, at: slot, valid: valid)
            #expect(issues.errors == [.outsideForecast])
            #expect(issues.first?.hint?.contains("\(horizon)") == true)
        }
    }

    @Test("Neither Alonzo nor a transaction without Plutus scripts has the limit")
    func unaffected() throws {
        let far: UInt64 = 1_000_000_000
        #expect(try check(ttl: far, at: 130_636_800, era: .alonzo).isEmpty)
        #expect(try check(ttl: far, at: 130_636_800, era: .babbage).errors == [.outsideForecast])
        #expect(try check(ttl: far, at: 130_636_800, era: nil).errors == [.outsideForecast])
        #expect(try check(ttl: far, at: 130_636_800, nil, TransactionWitnessSet()).isEmpty)
    }

    @Test("A Plutus script without its redeemer counts, a native one does not")
    func knownScripts() throws {
        let script = PlutusV2Script(data: Data([0x41, 0x00]))
        let native = NativeScript.scriptPubkey(ScriptPubkey(keyHash: Make.key(1)))
        for (hash, witnesses, expected) in [
            (try scriptHash(script: .plutusV2Script(script)), TransactionWitnessSet(plutusV2Script: .list([script])),
             [ValidationError.Kind.outsideForecast]),
            (try scriptHash(script: .nativeScript(native)), TransactionWitnessSet(nativeScripts: .list([native])), []),
            // It may be a native one on an input that is not known.
            (Make.script(7), TransactionWitnessSet(), []),
        ] {
            let issues = try ValidityIntervalRule().issues(
                try Make.body { $0.ttl = 1_000_000_000 }, witnesses,
                ValidationContext(
                    resolvedInputs: try Make.resolved(Make.address(script: hash)), currentSlot: 130_636_800,
                    era: .conway, forecast: .mainnet))
            #expect(issues.errors == expected)
        }
    }

    @Test("Without the parameters a warning says the check was not made; mainnet's are known")
    func unknown() throws {
        let far: UInt64 = 1_000_000_000
        let issues = try check(ttl: far, at: 130_636_800, nil, network: .testnet)
        #expect(issues.errors.isEmpty)
        #expect(issues.warnings == [.cannotCheckForecast])
        #expect(issues.first?.isUnfinishedCheck == true)
        #expect(try check(ttl: far, at: 130_636_800, nil, network: .mainnet).errors == [.outsideForecast])
        // An expired one is only that.
        #expect(try check(ttl: 5, at: 5, nil).errors == [.outsideValidityInterval])
        #expect(try check(ttl: 5, at: 5, nil).warnings.isEmpty)
    }

    // MARK: - From a chain

    @Test("The context of a chain takes the parameters from its genesis")
    func fromChain() async throws {
        let transaction = Make.transaction(try Make.body { $0.ttl = 1_000_000 }, plutus)
        var chain = StubChainContext(parameters: try Make.parameters(), timeline: .preview)
        chain.genesis = try genesis(k: 432, epoch: 86_400)
        let context = try await ValidationContext.from(transaction: transaction, chainContext: chain)
        #expect(context.forecast == .preview)
        #expect(context.lookupFailures.isEmpty)
        let issues = try ValidityIntervalRule().validate(
            transaction: transaction, context: context, protocolParams: chain.parameters)
        #expect(issues.errors == [.outsideForecast])

        chain.genesis = nil
        let failed = try await ValidationContext.from(transaction: transaction, chainContext: chain)
        #expect(failed.forecast == nil)
        #expect(failed.lookupFailures.count == 1)

        // Nothing is asked for a transaction that runs no script.
        let plain = Make.transaction(try Make.body { $0.ttl = 1_000_000 })
        #expect(try await ValidationContext.from(transaction: plain, chainContext: chain).lookupFailures.isEmpty)
    }

    @Test("The whole validator reports it invalid")
    func report() async throws {
        let report = try await TxValidator().validatePhase1(
            transaction: Make.transaction(try Make.body { $0.ttl = 1_000_000_000 }, plutus),
            protocolParams: try Make.parameters(),
            context: ValidationContext(
                resolvedInputs: try Make.resolved(), currentSlot: 130_636_800, era: .conway, forecast: .mainnet))
        #expect(report.allErrors.contains { $0.kind == .outsideForecast })
    }
}
