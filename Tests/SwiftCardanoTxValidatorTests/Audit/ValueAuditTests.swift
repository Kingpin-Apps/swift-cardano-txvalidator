import BigInt
import Foundation
import SwiftCardanoCore
import Testing

@testable import SwiftCardanoTxValidator

@Suite("Audit: values, limits and networks")
struct ValueAuditTests {
    private func balance(
        _ body: TransactionBody, _ resolved: [UTxO], _ context: (inout [AccountInputContext]) -> Void = { _ in },
        dreps: [DRepInputContext] = []
    ) throws -> [ValidationError] {
        var accounts: [AccountInputContext] = []
        context(&accounts)
        return try BalanceRule().issues(
            body, TransactionWitnessSet(),
            ValidationContext(resolvedInputs: resolved, accountContexts: accounts, drepContexts: dreps))
    }

    // MARK: Balance

    @Test("Native assets balance, with what is minted and burned (34)")
    func assets() throws {
        let holding = [UTxO(input: Make.input(), output: Make.output(try Make.address(), 10_000_000, assets: Make.assets(1, 5)))]
        func issues(out: BigInt?, mint: BigInt?) throws -> [ValidationError.Kind] {
            try balance(Make.body {
                $0.outputs = [Make.output(
                    try Make.address(), 9_800_000, assets: out.map { Make.assets(1, $0) } ?? MultiAsset([:]))]
                $0.mint = mint.map { Make.assets(1, $0) }
            }, holding).errors
        }
        #expect(try issues(out: 5, mint: nil) == [])
        #expect(try issues(out: 7, mint: 2) == [])
        #expect(try issues(out: nil, mint: -5) == [])
        #expect(try issues(out: 6, mint: nil) == [.valueNotConserved])
        #expect(try issues(out: nil, mint: nil) == [.valueNotConserved])
        #expect(try issues(out: 5, mint: 1) == [.valueNotConserved])
    }

    @Test("A refund is the deposit that was paid, not today's (35, 77)")
    func refund() throws {
        func issues(_ certificates: [Certificate], paid: Coin?) throws -> [ValidationError] {
            try balance(Make.body { $0.certificates = .list(certificates) }, []) {
                $0 = [Make.registered(Make.account(1), deposit: paid)]
            }
        }
        func unregister(_ coin: Coin) throws -> Certificate {
            .unregister(try Unregister(stakeCredential: Make.stake(1), coin: coin))
        }
        #expect(try issues([unregister(400_000)], paid: 400_000).errors == [])
        #expect(try issues([unregister(2_000_000)], paid: 400_000).errors == [.depositMismatch])
        #expect(try issues([unregister(400_000)], paid: nil).warnings.contains(.cannotCheckStakeDeregistrationRefund))
        // Registered again here, it is today's that was paid last.
        let again = Certificate.register(try Register(stakeCredential: Make.stake(1), coin: 2_000_000))
        #expect(try issues([unregister(400_000), again, unregister(2_000_000)], paid: 400_000).errors == [])
        #expect(try issues([unregister(400_000), again, unregister(400_000)], paid: 400_000).errors == [.depositMismatch])
    }

    @Test("A DRep's deposit is found by any form of its id (37)")
    func drepRefund() throws {
        let drep = DRep(credential: .verificationKeyHash(Make.key(1)))
        let body = try Make.body {
            $0.certificates = .list([.unRegisterDRep(try UnregisterDRep(drepCredential: Make.drep(1), coin: 500_000_000))])
        }
        for id in [try drep.id(), String(repeating: "01", count: 28), "22" + String(repeating: "01", count: 28)] {
            func context(_ paid: Coin) -> [DRepInputContext] {
                [DRepInputContext(drepId: id, isRegistered: true, payedDeposit: paid)]
            }
            #expect(try balance(body, [], dreps: context(1)).errors == [.depositMismatch], "\(id)")
            #expect(try balance(body, [], dreps: context(500_000_000)).errors == [], "\(id)")
        }
    }

    @Test("An input listed twice is worth what it holds once (36)")
    func repeatedInput() throws {
        let twice = try Make.body {
            $0.inputs = .list([Make.input(), Make.input()])
            $0.outputs = [Make.output(try Make.address(), 19_800_000)]
        }
        #expect(try balance(twice, Make.resolved()).errors == [.valueNotConserved])
        #expect(try TransactionLimitsRule().issues(twice, TransactionWitnessSet(), ValidationContext(era: .conway)).errors
            .contains(.badInput))
        // The same goes for collateral.
        let collateral = try Make.body {
            $0.collateral = .list([Make.input(0xA2), Make.input(0xA2)])
            $0.totalCollateral = 200_000
        }
        let context = ValidationContext(resolvedInputs: [
            UTxO(input: Make.input(0xA2), output: Make.output(try Make.address(), 200_000))])
        let redeemer = Redeemer(
            tag: .spend, data: .bigInt(.int(0)), exUnits: ExecutionUnits(mem: 1, steps: 1))
        #expect(try CollateralRule().issues(collateral, TransactionWitnessSet(redeemers: .list([redeemer])), context).errors
            .contains(.insufficientCollateral))
    }

    @Test("A DRep delegation that is not known is not read as none (19)")
    func unknownDelegation() throws {
        let body = try Make.body { $0.withdrawals = Withdrawals([Make.account(1): 5]) }
        func issues(_ isKnown: Bool?) throws -> [ValidationError] {
            try balance(body, []) {
                $0 = [AccountInputContext(
                    rewardAddress: Make.account(1).toHex, isRegistered: true, balance: 5, isDRepDelegationKnown: isKnown)]
            }
        }
        #expect(try issues(nil).errors == [.withdrawalNotDelegatedToDRep])
        #expect(try issues(false).errors == [])
        #expect(try issues(false).warnings.contains(.cannotCheckWithdrawal))
    }

    // MARK: Inputs

    @Test("Missing and spent inputs of every kind are refused (20, 40)")
    func missingInputs() throws {
        let changes: [(inout TransactionBody) -> Void] = [
            { $0.inputs = .list([Make.input(), Make.input(0xA2)]) }, { $0.referenceInputs = .list([Make.input(0xA2)]) },
            { $0.collateral = .list([Make.input(0xA2)]) },
        ]
        for change in changes {
            let body = try Make.body { change(&$0) }
            func errors(_ context: ValidationContext) throws -> [ValidationError.Kind] {
                try TransactionLimitsRule().issues(body, TransactionWitnessSet(), context).errors
            }
            #expect(try errors(ValidationContext()) == [])
            #expect(try errors(ValidationContext(missingInputRefs: [Make.input(0xA2)])) == [.badInput])
            #expect(try errors(ValidationContext(spentInputRefs: [Make.input(0xA2)])) == [.inputAlreadySpent])
        }
        // With none of them there, the balance is not passed over either.
        #expect(try errorsOfAll(ValidationContext(missingInputRefs: [Make.input()])).contains(.badInput))
    }

    private func errorsOfAll(_ context: ValidationContext) throws -> [ValidationError.Kind] {
        try TransactionLimitsRule().issues(Make.body(), TransactionWitnessSet(), context).errors
    }

    @Test("Spending and referencing one input is allowed from protocol version 11 (65)")
    func spendAndReference() throws {
        let body = try Make.body { $0.referenceInputs = .list([Make.input()]) }
        for (major, expected) in [(10, [ValidationError.Kind.referenceInputOverlapsWithInput]), (11, [])] {
            #expect(try TransactionLimitsRule().issues(
                body, TransactionWitnessSet(), ValidationContext(), Make.parameters(major: major)).errors == expected)
        }
    }

    @Test("Reference scripts stay under 200 KiB, on spending and reference inputs alone (54)")
    func referenceScriptLimit() throws {
        let scripts = try (0..<14).map { index in
            UTxO(input: Make.input(0xB0, UInt16(index)), output: Make.output(
                try Make.address(), 100_000_000, script: .plutusV3Script(PlutusV3Script(data: Data(count: 16_000)))))
        }
        let resolved = try Make.resolved() + scripts
        for parameters in [try Make.parameters(), try Make.parameters(["maxReferenceScriptsSize": 204_800])] {
            func errors(_ change: (inout TransactionBody) -> Void) throws -> [ValidationError.Kind] {
                try TransactionLimitsRule().issues(
                    Make.body { change(&$0) }, TransactionWitnessSet(), ValidationContext(resolvedInputs: resolved), parameters
                ).errors + FeeRule().issues(
                    Make.body { $0.fee = 50_000_000; change(&$0) }, TransactionWitnessSet(),
                    ValidationContext(resolvedInputs: resolved), parameters).errors
            }
            #expect(try !errors { $0.referenceInputs = .list(scripts.map(\.input)) }.isEmpty)
            let under = try errors { $0.referenceInputs = .list(scripts.prefix(12).map(\.input)) }
            #expect(under == [], "\(under)")
            #expect(try errors {
                $0.referenceInputs = .list(scripts.prefix(12).map(\.input))
                $0.collateral = .list(scripts.suffix(2).map(\.input))
            } == [])
        }
    }

    // MARK: Collateral

    @Test("The collateral return is held to the limits of an output, and may go to a script (38, 39)")
    func collateralReturn() throws {
        func errors(_ output: TransactionOutput) throws -> [ValidationError.Kind] {
            try OutputValueRule().issues(Make.body { $0.collateralReturn = output }).errors
        }
        #expect(try errors(Make.output(Make.address(), 2_000_000)) == [])
        #expect(try !errors(Make.output(Make.address(), 1)).isEmpty)
        let many = MultiAsset(Dictionary(uniqueKeysWithValues: (0..<200).map { byte in
            (Make.script(UInt8(byte)), Asset([AssetName(from: "ABCDEFGH"): 1]))
        }))
        #expect(try errors(Make.output(Make.address(), 500_000_000, assets: many)).contains(.outputValueTooBig))

        let redeemer = Redeemer(tag: .spend, data: .bigInt(.int(0)), exUnits: ExecutionUnits(mem: 1, steps: 1))
        let body = try Make.body {
            $0.collateral = .list([Make.input(0xA2)])
            $0.collateralReturn = Make.output(try Make.address(script: Make.script(1)), 4_000_000)
        }
        let context = ValidationContext(resolvedInputs: [
            UTxO(input: Make.input(0xA2), output: Make.output(try Make.address(), 5_000_000))])
        #expect(try CollateralRule().issues(body, TransactionWitnessSet(redeemers: .list([redeemer])), context).errors == [])
    }

    @Test("There are at most three collateral inputs, with redeemers or without (73)")
    func collateralCount() throws {
        for (count, expected) in [(3, []), (4, [ValidationError.Kind.tooManyCollateralInputs])] {
            let body = try Make.body { $0.collateral = .list((0..<count).map { Make.input(0xA2, UInt16($0)) }) }
            #expect(try CollateralRule().issues(body).errors == expected)
        }
    }

    // MARK: Addresses

    @Test("Byron attributes over 64 bytes are refused (41)")
    func byronAttributes() throws {
        func address(_ count: Int) throws -> Address {
            // [root, {3: bytes}, 0], in a tagged byte string beside its checksum.
            let payload = Data([0x83, 0x58, 28]) + Make.hash(1) + Data([0xA1, 0x03, 0x58, UInt8(count)])
                + Data(count: count) + Data([0x00])
            let checksum = withUnsafeBytes(of: Checksum32.crc32(payload).bigEndian) { Data($0) }
            return try Address(from: .bytes(
                Data([0x82, 0xD8, 0x18, 0x58, UInt8(payload.count)]) + payload + Data([0x1A]) + checksum))
        }
        for (count, expected) in [(64, []), (65, [ValidationError.Kind.byronAddressAttributesTooBig])] {
            let output = TransactionOutput(address: try address(count), amount: Value(coin: 9_800_000))
            #expect(try OutputValueRule().issues(Make.body { $0.outputs = [output] }).errors == expected)
            #expect(try OutputValueRule().issues(Make.body { $0.collateralReturn = output }).errors == expected)
        }
    }

    @Test("The host's network counts, not the one the transaction names (8, 9)")
    func network() throws {
        func errors(_ context: ValidationContext, _ change: (inout TransactionBody) throws -> Void) throws
            -> [ValidationError.Kind] {
            try NetworkIdRule().issues(Make.body(change), TransactionWitnessSet(), context).errors
        }
        let mainnet = ValidationContext(network: .mainnet)
        #expect(try errors(ValidationContext(network: .testnet)) { $0.networkId = 0 } == [])
        #expect(try !errors(mainnet) { $0.networkId = 0 }.isEmpty)
        let outputs = [Make.output(try Make.address(network: .mainnet), 9_800_000)]
        #expect(try errors(mainnet) { $0.outputs = outputs } == [])
        #expect(try errors(mainnet) {
            $0.outputs = outputs; $0.withdrawals = Withdrawals([Make.account(1): 1])
        } == [.networkIdMismatch])
        #expect(try errors(mainnet) {
            $0.outputs = outputs
            $0.certificates = .list([.poolRegistration(try PoolRegistration(poolParams: Make.poolParams(1)))])
        } == [.networkIdMismatch])
    }

    // MARK: Extremes

    @Test("A UTxO given twice is taken once (56)")
    func repeatedUTxO() async throws {
        let context = ValidationContext(resolvedInputs: try Make.resolved() + Make.resolved())
        #expect(context.resolvedInputs.count == 1)
        let report = try await TxValidator().validatePhase1(
            transaction: Make.transaction(Make.body()), protocolParams: Make.parameters(), context: context)
        #expect(!report.phase1Result.errors.contains { $0.kind == .valueNotConserved })
    }

    @Test("The largest numbers a field holds do not stop the process (55, 57)")
    func extremes() async throws {
        let top = UInt64.max
        let redeemers = [0, 1].map {
            Redeemer(tag: .spend, index: $0, data: .bigInt(.int(0)), exUnits: ExecutionUnits(mem: .max, steps: .max))
        }
        let changes: [(inout TransactionBody) throws -> Void] = [
            { $0.proposalProcedures = NonEmptyOrderedSet([
                try Make.proposal(.infoAction(InfoAction()), deposit: top),
                try Make.proposal(.infoAction(InfoAction()), account: Make.account(8), deposit: top)]) },
            { $0.proposalProcedures = NonEmptyOrderedSet([try Make.proposal(.treasuryWithdrawalsAction(
                TreasuryWithdrawalsAction(withdrawals: [Make.account(1): top, Make.account(2): top], policyHash: nil)))]) },
            { $0.ttl = top; $0.validityStart = top }, { $0.fee = top; $0.totalCollateral = top },
            { $0.withdrawals = Withdrawals([Make.account(1): top, Make.account(2): top]) },
            { $0.currentTreasuryAmount = top; $0.treasuryDonation = try PositiveCoin(UInt(top)) },
        ]
        for change in changes {
            let report = try await TxValidator().validatePhase1(
                transaction: Make.transaction(Make.body(change), TransactionWitnessSet(redeemers: .list(redeemers))),
                protocolParams: Make.parameters(),
                context: ValidationContext(resolvedInputs: Make.resolved(), currentSlot: top, currentEpoch: top))
            #expect(!report.isValid)
        }
    }
}

/// The CRC-32 that a Byron address carries.
private enum Checksum32 {
    static func crc32(_ data: Data) -> UInt32 {
        // In steps: Swift 6.3 takes too long to check this as one expression.
        var crc = UInt32.max
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                let isOdd = crc & 1 == 1
                crc >>= 1
                if isOdd { crc ^= 0xEDB8_8320 }
            }
        }
        return ~crc
    }
}
