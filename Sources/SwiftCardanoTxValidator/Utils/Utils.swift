import Foundation
import CBORCodable
import SwiftCardanoCore
import SwiftNaCl

/// Utilities used by validation rules.
public enum Utils {

    // MARK: - Blake2b-256

    /// Compute a Blake2b-256 hash of `data`.
    public static func blake2b256(_ data: Data) throws -> Data {
        return try Hash().blake2b(data: data, digestSize: 32, encoder: RawEncoder.self)
    }

    // MARK: - Script data hash

    /// Compute the `script_data_hash` as defined by the Cardano ledger spec:
    ///
    /// ```
    /// scriptDataHash = Blake2b256(redeemers_cbor || datums_cbor || language_views_cbor)
    /// ```
    ///
    /// - `redeemers_cbor`: CBOR of the redeemers (map or list encoding), as
    ///   written when the witness set was decoded;
    ///   `0xA0` (the empty map) when the witness set has no redeemers field —
    ///   this part is always present
    /// - `datums_cbor`: CBOR of the witness set's PlutusDatas, as written when
    ///   the witness set was decoded;
    ///   contributes *nothing* when there are no datums
    /// - `language_views_cbor`: cost models for only the Plutus versions actually used,
    ///   `0xA0` (empty map) if no redeemers — a Plutus script the transaction
    ///   actually needs always comes with a redeemer, so no redeemers means no
    ///   language to view
    /// - Parameters:
    ///   - witnessSet: The transaction's witness set.
    ///   - protocolParams: Protocol parameters supplying the cost models.
    ///   - transaction: The whole transaction. Required to work out which
    ///     reference scripts the transaction actually needs; without it only
    ///     witness-set scripts contribute to the language views.
    ///   - resolvedInputs: Resolved UTxOs for the transaction's spending,
    ///     collateral, and reference inputs — the only place a reference
    ///     script can be found.
    ///   - assumingUnresolvedInputsUseReferenceScripts: When a spending input
    ///     could not be resolved, its script hash is unknown, so a reference
    ///     script cannot be matched against it. Passing `true` counts every
    ///     Plutus reference script the transaction carries, which is the right
    ///     guess for a transaction whose inputs are already spent.
    public static func scriptDataHash(
        witnessSet: TransactionWitnessSet,
        protocolParams: ProtocolParameters,
        transaction: Transaction? = nil,
        resolvedInputs: [UTxO] = [],
        assumingUnresolvedInputsUseReferenceScripts: Bool = false
    ) throws -> ScriptDataHash {

        let costModels = try languageViewsCostModels(
            witnessSet: witnessSet,
            protocolParams: protocolParams,
            transaction: transaction,
            resolvedInputs: resolvedInputs,
            assumingUnresolvedInputsUseReferenceScripts:
                assumingUnresolvedInputsUseReferenceScripts
        )

        // Hash the redeemers and datums as written: the ledger never
        // re-encodes them, so a decoded witness set whose parts were not
        // written canonically (an indefinite list, a wider integer header)
        // only matches over its original bytes.
        return try scriptDataHash(
            redeemerBytes: witnessSet.redeemersCBOR(),
            datumBytes: witnessSet.plutusDataCBOR(),
            redeemersIsEmpty: isEmpty(witnessSet.redeemers),
            costModels: CostModels(costModels)
        )
    }
    
    /// Calculate plutus script data hash
    ///
    /// - Parameters:
    ///   - redeemers: Redeemers to include.
    ///   - datums: Datums to include.
    ///   - costModels: Cost models.
    /// - Returns: Plutus script data hash
    public static func scriptDataHash(
        redeemers: Redeemers? = .map(RedeemerMap()),
        datums: ListOrNonEmptyOrderedSet<Datum>? = nil,
        costModels: CostModels? = nil
    ) throws -> ScriptDataHash {
        
        return try scriptDataHash(
            redeemerBytes: redeemers?.toCBORData(),
            datumBytes: datums?.toCBORData(),
            redeemersIsEmpty: isEmpty(redeemers),
            costModels: costModels
        )
    }

    private static func isEmpty(_ redeemers: Redeemers?) -> Bool {
        switch redeemers {
            case .list(let list):
                return list.isEmpty
            case .map(let map):
                return map.count == 0
            case .none:
                return true
        }
    }

    /// Hash the encoded parts of the `script_data_hash` preimage.
    private static func scriptDataHash(
        redeemerBytes: Data?,
        datumBytes: Data?,
        redeemersIsEmpty: Bool,
        costModels: CostModels?
    ) throws -> ScriptDataHash {
        let costModelsBytes: Data
        if redeemersIsEmpty {
            costModelsBytes = try CBOREncoder().encode(CBOR.map([:]))
        } else if let costModels = costModels {
            costModelsBytes = try costModels.toCBORData()
        } else {
            let costModels = try CostModels.forScriptDataHash()
            costModelsBytes = try costModels.toCBORData()
        }
        
        // The ledger always hashes a redeemers value. A witness set that omits
        // the field decodes to the empty redeemer map, which still contributes
        // its `0xA0` — contributing nothing instead shifts the whole preimage
        // and makes every datum-carrying, redeemer-free transaction (one that
        // only *sends* to a script address) look like a hash mismatch.
        let redeemerBytes = try redeemerBytes ?? Redeemers.map(RedeemerMap()).toCBORData()
        
        return ScriptDataHash(
            payload: try SwiftNaCl.Hash().blake2b(
                data: redeemerBytes + (datumBytes ?? Data()) + costModelsBytes,
                digestSize: SCRIPT_DATA_HASH_SIZE,
                encoder: RawEncoder.self
            )
        )
    }

    /// Build the cost-model language views CBOR.
    ///
    /// Only the Plutus versions actually required by the scripts in this transaction
    /// are included. Keys are sorted by encoded length first, then lexicographically
    /// (canonical ordering). For 1-byte keys 0/1/2, the order is V1 → V2 → V3.
    ///
    /// **PlutusV1** (due to cardano-ledger bug cardano-ledger#2512):
    ///   - Language key: CBOR bytestring `0x4100` (1-byte bstr containing `0x00`)
    ///   - Cost model value: CBOR bytestring wrapping an indefinite-length array
    ///     Format: `0x59XXXX 9F <cost1> <cost2> ... FF`
    ///
    /// **PlutusV2/V3** (standard encoding):
    ///   - Language key: CBOR unsigned integer (1 for V2, 2 for V3)
    ///   - Cost model value: definite-length CBOR array of integers
    ///
    /// Reference: Cardano Ledger Spec § "language views encoding",
    public static func languageViewsCostModels(
        witnessSet: TransactionWitnessSet,
        protocolParams: ProtocolParameters,
        transaction: Transaction? = nil,
        resolvedInputs: [UTxO] = [],
        assumingUnresolvedInputsUseReferenceScripts: Bool = false
    ) throws -> [Int: [Int64]] {

        // Plutus versions carried directly in the witness set.
        var versions = Set<Int>()
        if witnessSet.plutusV1Script != nil { versions.insert(1) }
        if witnessSet.plutusV2Script != nil { versions.insert(2) }
        if witnessSet.plutusV3Script != nil { versions.insert(3) }

        // Plutus versions supplied by reference scripts. A transaction that
        // spends from a script address using a reference script carries no
        // script in its witness set at all, so skipping these leaves the
        // language views empty and the recomputed hash wrong.
        //
        // Only scripts the transaction actually needs count — a reference
        // input included solely to read its datum must not drag its script's
        // language into the hash.
        if !resolvedInputs.isEmpty, let transaction {
            let required = requiredScriptHashes(
                transaction: transaction,
                resolvedInputs: resolvedInputs
            )
            // An input we could not resolve has an unknown address, so its
            // script hash never reaches `required` and a reference script that
            // satisfies it would be filtered out here — leaving the language
            // views empty and the recomputed hash wrong. That is why the caller
            // can ask for those reference scripts to be counted anyway.
            let inputsAreComplete = unresolvedSpendingInputs(
                transaction: transaction, resolvedInputs: resolvedInputs
            ).isEmpty
            let countEveryReferenceScript =
                assumingUnresolvedInputsUseReferenceScripts && !inputsAreComplete

            // A script on a collateral input is not available to the transaction.
            for utxo in TransactionScripts.scriptSources(of: transaction.transactionBody, in: resolvedInputs) {
                guard let script = utxo.output.script,
                      let version = plutusVersion(of: script),
                      let hash = try? scriptHash(script: script),
                      countEveryReferenceScript || required.contains(hash.payload.toHex)
                else { continue }
                versions.insert(version)
            }
        }

        var costModels: [Int: [Int64]] = [:]
        for version in versions.sorted() {
            // A nil cost model removes the key, matching the ledger's
            // behaviour of only viewing languages it knows about.
            costModels[version - 1] = protocolParams.costModels.getVersion(version)
        }

        return costModels
    }

    /// The size of a transaction as the ledger measures it for its fee and
    /// against the maximum transaction size.
    ///
    /// From Alonzo on, a transaction is written `[body, witnesses, isValid,
    /// auxiliary data]`, but the ledger sizes it without the one-byte
    /// `isValid` flag, as the three-element shape earlier eras used — so the
    /// fee does not change with the flag. Shelley to Mary transactions are
    /// sized as written.
    ///
    /// This is the ledger's `toCBORForSizeComputation`: a three-element list
    /// head, then the body, the witness set and the auxiliary data (or null),
    /// each as the bytes it was written with. The node never re-encodes what
    /// it was sent, so neither does this: a part keeps its written bytes for
    /// as long as it is unchanged, and only a changed part is encoded afresh.
    public static func feeRelevantSize(of transaction: Transaction) throws -> Int {
        let body = try transaction.transactionBody.toCBORData()
        let witnesses = try transaction.originalWitnessSetCBOR ?? transaction.transactionWitnessSet.toCBORData()
        let auxiliary: Data
        if let written = transaction.originalAuxiliaryDataCBOR {
            auxiliary = written
        } else if let auxiliaryData = transaction.auxiliaryData {
            auxiliary = try auxiliaryData.toCBORData()
        } else {
            auxiliary = Data([0xF6])
        }
        return 1 + body.count + witnesses.count + auxiliary.count
    }

    /// Whether these bytes are a reward account: a header that says so, with a
    /// network the ledger knows, and a 28-byte hash.
    static func isRewardAccount(_ account: RewardAccount) -> Bool {
        account.count == 29 && account[account.startIndex] & 0xEE == 0xE0
    }

    /// Spending inputs with no resolved UTxO behind them.
    ///
    /// These are the inputs whose addresses — and so whose script hashes — are
    /// unknown. Collateral and reference inputs are not included: neither
    /// contributes a script hash that the transaction is required to satisfy,
    /// though a reference input may hold a script that it needs.
    public static func unresolvedSpendingInputs(
        transaction: Transaction?,
        resolvedInputs: [UTxO]
    ) -> [TransactionInput] {
        guard let transaction else { return [] }
        let resolved = Set(
            resolvedInputs.map { "\($0.input.transactionId)#\($0.input.index)" }
        )
        return transaction.transactionBody.inputs.asArray.filter {
            !resolved.contains("\($0.transactionId)#\($0.index)")
        }
    }

    /// The Plutus language version of a script, or `nil` for native scripts.
    public static func plutusVersion(of script: ScriptType) -> Int? {
        switch script {
        case .plutusV1Script: return 1
        case .plutusV2Script: return 2
        case .plutusV3Script: return 3
        case .nativeScript:   return nil
        }
    }

    /// Hex-encoded hashes of every script the transaction needs in order to
    /// validate: script-locked spending inputs, minting policies, script
    /// credentials in withdrawals and certificates, script voters, and the
    /// guardrails script a proposal names.
    ///
    /// The script itself may live in the witness set or in a reference input.
    public static func requiredScriptHashes(
        transaction: Transaction,
        resolvedInputs: [UTxO] = []
    ) -> Set<String> {
        let outputs = Dictionary(
            resolvedInputs.map { (InputReference($0.input), $0.output) },
            uniquingKeysWith: { first, _ in first }
        )
        return Set(
            ScriptPurpose.all(in: transaction.transactionBody) { outputs[InputReference($0)] }.map(\.scriptHash))
    }
}
