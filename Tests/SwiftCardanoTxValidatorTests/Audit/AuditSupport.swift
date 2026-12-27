import BigInt
import Foundation
import SwiftCardanoCore
import SwiftCardanoUPLC
import SwiftNaCl
import Testing

@testable import SwiftCardanoTxValidator

/// Short names for the parts of the transactions that the security audit's
/// regression tests build. Each hash is one byte repeated.
enum Make {
    static func hash(_ byte: UInt8) -> Data { Data(repeating: byte, count: 28) }
    static func key(_ byte: UInt8) -> VerificationKeyHash { VerificationKeyHash(payload: hash(byte)) }
    static func script(_ byte: UInt8) -> ScriptHash { ScriptHash(payload: hash(byte)) }
    static func pool(_ byte: UInt8) -> PoolKeyHash { PoolKeyHash(payload: hash(byte)) }
    static func stake(_ byte: UInt8) -> StakeCredential { StakeCredential(credential: .verificationKeyHash(key(byte))) }
    static func stakeScript(_ byte: UInt8) -> StakeCredential { StakeCredential(credential: .scriptHash(script(byte))) }
    static func drep(_ byte: UInt8) -> DRepCredential { DRepCredential(credential: .verificationKeyHash(key(byte))) }
    static func drepScript(_ byte: UInt8) -> DRepCredential { DRepCredential(credential: .scriptHash(script(byte))) }
    static func cold(_ byte: UInt8) -> CommitteeColdCredential {
        CommitteeColdCredential(credential: .verificationKeyHash(key(byte)))
    }
    static func hot(_ byte: UInt8) -> CommitteeHotCredential {
        CommitteeHotCredential(credential: .verificationKeyHash(key(byte)))
    }

    /// The reward account of a key (`script: false`) or script credential.
    static func account(_ byte: UInt8, script: Bool = false, mainnet: Bool = false) -> RewardAccount {
        Data([(script ? 0xF0 : 0xE0) | (mainnet ? 1 : 0)]) + hash(byte)
    }

    static func address(_ byte: UInt8 = 1, network: NetworkId = .testnet) throws -> Address {
        try Address(paymentPart: .verificationKeyHash(key(byte)), network: network)
    }
    static func address(script hash: ScriptHash) throws -> Address {
        try Address(paymentPart: .scriptHash(hash), network: .testnet)
    }

    static func input(_ byte: UInt8 = 0xA1, _ index: UInt16 = 0) -> TransactionInput {
        TransactionInput(transactionId: TransactionId(payload: Data(repeating: byte, count: 32)), index: index)
    }
    static func output(
        _ address: Address, _ coin: Int64, assets: MultiAsset = MultiAsset([:]), datum: DatumOption? = nil,
        script: ScriptType? = nil
    ) -> TransactionOutput {
        TransactionOutput(
            address: address, amount: Value(coin: BigInt(coin), multiAsset: assets), datumOption: datum,
            script: script, postAlonzo: true)
    }
    static func assets(_ policy: UInt8, _ quantity: BigInt) -> MultiAsset {
        MultiAsset([script(policy): Asset([AssetName(from: "A"): quantity])])
    }

    /// A body that spends 10 ada of key 1, to which `change` adds the rest.
    static func body(_ change: (inout TransactionBody) throws -> Void = { _ in }) throws -> TransactionBody {
        var body = TransactionBody(
            inputs: .list([input()]), outputs: [output(try address(), 9_800_000)], fee: 200_000)
        try change(&body)
        return body
    }
    static func resolved(_ address: Address? = nil, _ coin: Int64 = 10_000_000) throws -> [UTxO] {
        [UTxO(input: input(), output: output(try address ?? Make.address(), coin))]
    }
    static func transaction(
        _ body: TransactionBody, _ witnesses: TransactionWitnessSet = TransactionWitnessSet(), valid: Bool = true
    ) -> Transaction {
        Transaction(transactionBody: body, transactionWitnessSet: witnesses, valid: valid)
    }

    static func anchor() throws -> Anchor {
        Anchor(anchorUrl: try Url("https://example.com"), anchorDataHash: AnchorDataHash(payload: Data(repeating: 0xAA, count: 32)))
    }
    static func action(_ byte: UInt8, _ index: UInt16 = 0) -> GovActionID {
        GovActionID(transactionID: TransactionId(payload: Data(repeating: byte, count: 32)), govActionIndex: index)
    }
    static func proposal(
        _ action: GovAction, account: RewardAccount = Make.account(9), deposit: Coin = 100_000_000_000
    ) throws -> ProposalProcedure {
        try ProposalProcedure(deposit: deposit, rewardAccount: account, govAction: action, anchor: anchor())
    }
    static func known(
        _ byte: UInt8, _ type: GovActionType?, isActive: Bool = true, state: GovActionState? = nil,
        security: Bool? = nil, version: ProtocolVersionNumber? = nil
    ) -> GovActionInputContext {
        GovActionInputContext(
            transactionId: String(repeating: String(format: "%02x", byte), count: 32), govActionIndex: 0,
            actionType: type, isActive: isActive, state: state, changesSecurityParameters: security,
            proposedProtocolVersion: version)
    }
    static func registered(_ account: RewardAccount, deposit: Coin? = nil, balance: Coin? = nil) -> AccountInputContext {
        AccountInputContext(rewardAddress: account.toHex, isRegistered: true, payedDeposit: deposit, balance: balance)
    }

    static func poolParams(
        _ byte: UInt8, account: RewardAccount = Make.account(9), cost: Coin = 170_000_000, vrf: UInt8 = 0x77,
        metadataHash: Data? = nil
    ) throws -> PoolParams {
        PoolParams(
            poolOperator: pool(byte), vrfKeyHash: VrfKeyHash(payload: Data(repeating: vrf, count: 32)),
            pledge: 5, cost: cost, margin: UnitInterval(numerator: 1, denominator: 50),
            rewardAccount: RewardAccountHash(payload: account), poolOwners: .list([key(0x55)]), relays: nil,
            poolMetadata: try metadataHash.map {
                try PoolMetadata(url: Url("https://example.com/p.json"), poolMetadataHash: PoolMetadataHash(payload: $0))
            })
    }

    /// The test parameters with some of their JSON replaced; `nil` removes a field.
    static func parameters(_ changes: [String: Any?] = [:], major: Int = 10) throws -> ProtocolParameters {
        let url = try #require(Bundle.module.url(
            forResource: "protocol_params", withExtension: "json", subdirectory: "Resources"))
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["protocolVersion"] = ["major": major, "minor": 0]
        // Written back from a Double these gain digits.
        json["executionUnitPrices"] = [
            "priceMemory": NSDecimalNumber(string: "0.0577"), "priceSteps": NSDecimalNumber(string: "0.0000721"),
        ]
        for (name, value) in changes { json[name] = value }
        return try JSONDecoder().decode(ProtocolParameters.self, from: JSONSerialization.data(withJSONObject: json))
    }

    /// A Plutus script of a term under `arguments` lambdas.
    static func plutus(_ term: Term<DeBruijn>, arguments: Int) throws -> Data {
        var term = term
        for _ in 0..<arguments { term = .lambda(parameterName: DeBruijn(0), body: term) }
        let flat = try FlatEncoder().encode(DeBruijnProgram(version: (1, 0, 0), term: term))
        return Data(flat.count < 24 ? [0x40 | UInt8(flat.count)] : flat.count < 256
            ? [0x58, UInt8(flat.count)] : [0x59, UInt8(flat.count >> 8), UInt8(flat.count & 0xFF)]) + flat
    }

    /// A key and its witness of `body`.
    static func signer() throws -> (key: SwiftNaCl.SigningKey, hash: Data) {
        let key = try SwiftNaCl.SigningKey.generate()
        return (key, try #require(Data(hexString: RequiredWitnesses.keyHash(key.verifyKey.bytes) ?? "")))
    }
    static func witness(_ key: SwiftNaCl.SigningKey, _ body: TransactionBody) throws -> VerificationKeyWitness {
        VerificationKeyWitness(
            vkey: try VerificationKeyType(from: .bytes(key.verifyKey.bytes)),
            signature: try key.sign(message: body.id.payload).getSignature)
    }
}

extension ValidationRule {
    /// The issues of this rule alone.
    func issues(
        _ body: TransactionBody, _ witnesses: TransactionWitnessSet = TransactionWitnessSet(), valid: Bool = true,
        _ context: ValidationContext = ValidationContext(), _ parameters: ProtocolParameters? = nil
    ) throws -> [ValidationError] {
        try validate(
            transaction: Make.transaction(body, witnesses, valid: valid), context: context,
            protocolParams: try parameters ?? Make.parameters())
    }
}

extension [ValidationError] {
    var errors: [ValidationError.Kind] { filter { !$0.isWarning }.map(\.kind) }
    var warnings: [ValidationError.Kind] { filter(\.isWarning).map(\.kind) }
}
