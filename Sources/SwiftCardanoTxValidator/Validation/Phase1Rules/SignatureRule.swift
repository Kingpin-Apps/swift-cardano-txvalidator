import CryptoSwift
import Foundation
import SwiftCardanoCore
import SwiftNaCl

/// Phase-1 signature and vkey witness checks.
///
/// Checks:
/// - Ed25519 signature verification — Blake2b-256 of the tx body CBOR, then verify
///   each `(vkey, signature)` pair. Emits `invalidSignature` on failure.
/// - Key-locked input vkey witness completeness — every key-payment-locked spending
///   input must have a vkey witness. Emits `missingVKeyWitness`.
/// - Key-locked collateral input vkey witness completeness — every key-payment-locked
///   collateral input must also have a vkey witness (Rust: `collect_collateral_witnesses`).
/// - Certificate vkey witness completeness — stake/pool/DRep/committee key-credential
///   certificates require a corresponding vkey witness (Rust: `collect_certificate_witnesses`).
/// - Voting procedure vkey witness completeness — CC-hot key, DRep key, and SPO voters
///   all require a vkey witness (Rust: `collect_vote_witnesses`).
/// - Bootstrap witness completeness — every Byron spending or collateral input must have
///   the bootstrap witness that its address commits to. Emits `missingBootstrapWitness`.
/// - Withdrawal account shape — a withdrawal must name a 29-byte reward account. Emits
///   `malformedRewardAccount`.
/// - Withdrawal vkey witness completeness — every key-based withdrawal reward account
///   must have a vkey witness.
/// - Extraneous vkey witnesses (warning) — vkey witnesses not required by any input,
///   collateral, cert, withdrawal, vote, minting policy, or `requiredSigners`.
public struct SignatureRule: ValidationRule {
    public let name = "signature"

    public init() {}

    public func validate(
        transaction: Transaction,
        context: ValidationContext,
        protocolParams: ProtocolParameters
    ) throws -> [ValidationError] {

        let body = transaction.transactionBody
        let witnesses = transaction.transactionWitnessSet
        let vkeyWitnesses = witnesses.vkeyWitnesses?.asList ?? []
        let bootstrapWitnesses = witnesses.bootstrapWitness?.asList ?? []

        var issues: [ValidationError] = []

        // -----------------------------------------------------------------------
        // MARK: 1. Pre-compute vkey witness key hashes
        // -----------------------------------------------------------------------
        // Map: blake2b-224(vkey) hex → index in vkeyWitnesses
        var witnessedKeyHashes: Set<String> = []
        var witnessKeyHashToIndex: [String: Int] = [:]
        for (i, vkw) in vkeyWitnesses.enumerated() {
            if let hashBytes = try? Hash().blake2b(
                data: vkw.vkey.payload,
                digestSize: 28,
                encoder: RawEncoder.self
            ) {
                let hex = hashBytes.toHex
                witnessedKeyHashes.insert(hex)
                witnessKeyHashToIndex[hex] = i
            }
        }

        // -----------------------------------------------------------------------
        // MARK: 2. Ed25519 signature verification — vkey witnesses
        // -----------------------------------------------------------------------
        // The signed message is the transaction id: Blake2b-256 of the body
        // *as written*. A re-encoding of the decoded body can differ from it,
        // and every signature would then fail to verify.
        let txBodyHash = try body.hash()

        for (i, vkw) in vkeyWitnesses.enumerated() {
            let vkeyBytes = vkw.vkey.payload
            let sigBytes  = vkw.signature
            do {
                let verifyKey = try VerifyKey(key: vkeyBytes)
                // The detached form refuses a signature that is not 64 bytes. Joined
                // to the hash, a longer one would sign another message.
                _ = try verifyKey.verify(smessage: txBodyHash, signature: sigBytes)
            } catch {
                issues.append(ValidationError(
                    kind: .invalidSignature,
                    fieldPath: "transaction_witness_set.vkeyWitnesses[\(i)]",
                    message: "Ed25519 signature verification failed for vkey "
                        + "\(vkeyBytes.toHex.prefix(16))…: \(error.localizedDescription)",
                    hint: "Ensure the transaction was signed with the correct private key "
                        + "and the transaction body has not been modified after signing."
                ))
            }
        }

        // -----------------------------------------------------------------------
        // MARK: 2b. Ed25519 signature verification — bootstrap witnesses
        // -----------------------------------------------------------------------
        for (i, bw) in bootstrapWitnesses.enumerated() {
            do {
                let verifyKey = try VerifyKey(key: bw.publicKey)
                _ = try verifyKey.verify(smessage: txBodyHash, signature: bw.signature)
            } catch {
                issues.append(ValidationError(
                    kind: .invalidSignature,
                    fieldPath: "transaction_witness_set.bootstrapWitness[\(i)]",
                    message: "Ed25519 signature verification failed for bootstrap witness "
                        + "\(bw.publicKey.toHex.prefix(16))…: \(error.localizedDescription)",
                    hint: "Ensure the transaction was signed with the correct Byron private key "
                        + "and the transaction body has not been modified after signing."
                ))
            }
        }

        // -----------------------------------------------------------------------
        // MARK: 3. Collect required key hashes and report missing witnesses
        // -----------------------------------------------------------------------
        // Build the full set of key hashes for extraneous check (MARK 5),
        // while reporting specific missing ones for each section.
        var allRequiredKeyHashes: Set<String> = []

        // 3a. Required signers from tx body
        let explicitRequiredSigners: Set<String> = Set(body.requiredSigners?.asList.map { $0.payload.toHex } ?? [])
        allRequiredKeyHashes.formUnion(explicitRequiredSigners)

        // The address roots the bootstrap witnesses can sign for.
        let bootstrapRoots = Set(try bootstrapWitnesses.map(bootstrapAddressRoot))
        var spendsByron = false

        /// Reports a Byron input that no bootstrap witness signs for.
        func checkByron(_ address: Address, input: TransactionInput, fieldPath: String) {
            spendsByron = true
            guard let root = address.byronAddress?.root, !bootstrapRoots.contains(root) else { return }
            issues.append(ValidationError(
                kind: .missingBootstrapWitness,
                fieldPath: fieldPath,
                message: "Input \(input.transactionId)#\(input.index) is at a Byron address, and no "
                    + "bootstrap witness is of the key that address commits to (root \(root.toHex)).",
                hint: "Sign the transaction with the Byron key of this address and include its bootstrap witness."
            ))
        }

        // 3b. Spending inputs — key-payment-locked (Shelley) and Byron-addressed
        for (i, input) in body.inputs.asArray.enumerated() {
            guard let output = context.output(of: input) else { continue }

            if output.address.addressType == .byron {
                checkByron(output.address, input: input, fieldPath: "transaction_body.inputs[\(i)]")
            } else if let paymentPart = output.address.paymentPart,
                      case .verificationKeyHash(let vkh) = paymentPart {
                let hashHex = vkh.payload.toHex
                allRequiredKeyHashes.insert(hashHex)
                if !witnessedKeyHashes.contains(hashHex) {
                    issues.append(ValidationError(
                        kind: .missingVKeyWitness,
                        fieldPath: "transaction_body.inputs[\(i)]",
                        message: "Key hash \(hashHex) is required by spending input at index \(i) "
                            + "but has no corresponding vkey witness.",
                        hint: "Sign the transaction with the private key whose public key "
                            + "hashes to \(hashHex)."
                    ))
                }
            }
        }

        // 3c. Collateral inputs — every key-locked collateral must also be witnessed.
        if let collateralInputs = body.collateral {
            for (i, input) in collateralInputs.asList.enumerated() {
                guard let output = context.output(of: input) else { continue }
                if output.address.addressType == .byron {
                    checkByron(output.address, input: input, fieldPath: "transaction_body.collateral[\(i)]")
                } else if let paymentPart = output.address.paymentPart,
                   case .verificationKeyHash(let vkh) = paymentPart {
                    let hashHex = vkh.payload.toHex
                    allRequiredKeyHashes.insert(hashHex)
                    if !witnessedKeyHashes.contains(hashHex) {
                        issues.append(ValidationError(
                            kind: .missingVKeyWitness,
                            fieldPath: "transaction_body.collateral[\(i)]",
                            message: "Key hash \(hashHex) is required by collateral input at index \(i) "
                                + "but has no corresponding vkey witness.",
                            hint: "Sign the transaction with the private key whose public key "
                                + "hashes to \(hashHex)."
                        ))
                    }
                }
            }
        }

        // 3d. Certificate key-credential witnesses.
        if let certs = body.certificates {
            for (i, cert) in certs.asList.enumerated() {
                var certKeyHashes = Set<String>()
                collectCertificateKeyHashes(cert, into: &certKeyHashes)
                for hashHex in certKeyHashes {
                    allRequiredKeyHashes.insert(hashHex)
                    if !witnessedKeyHashes.contains(hashHex) {
                        issues.append(ValidationError(
                            kind: .missingVKeyWitness,
                            fieldPath: "transaction_body.certificates[\(i)]",
                            message: "Key hash \(hashHex) is required by certificate at index \(i) "
                                + "(\(String(describing: cert))) but has no corresponding vkey witness.",
                            hint: "Sign the transaction with the private key whose public key "
                                + "hashes to \(hashHex)."
                        ))
                    }
                }
            }
        }

        // 3e. Voting procedure vkey witnesses — CC-hot key, DRep key, SPO.
        if let votingProcedures = body.votingProcedures {
            for (voter, _, _) in votingProcedures.allVotes {
                var voterKeyHash: String?
                switch voter.credential {
                case .constitutionalCommitteeHotKeyhash(let hash):
                    voterKeyHash = hash.payload.toHex
                case .drepKeyhash(let hash):
                    voterKeyHash = hash.payload.toHex
                case .stakePoolKeyhash(let hash):
                    voterKeyHash = hash.payload.toHex
                case .constitutionalCommitteeHotScriptHash, .drepScriptHash:
                    break
                }

                if let hashHex = voterKeyHash {
                    allRequiredKeyHashes.insert(hashHex)
                    if !witnessedKeyHashes.contains(hashHex) {
                        issues.append(ValidationError(
                            kind: .missingVKeyWitness,
                            fieldPath: "transaction_body.voting_procedures",
                            message: "Key hash \(hashHex) is required by voting procedure (voter: \(voter)) "
                                + "but has no corresponding vkey witness.",
                            hint: "Sign the transaction with the private key whose public key "
                                + "hashes to \(hashHex)."
                        ))
                    }
                }
            }
        }

        // 3f. Withdrawal key hashes (reward accounts with key-based credentials)
        if let withdrawals = body.withdrawals {
            for (rewardAccount, _) in withdrawals.data {
                guard Utils.isRewardAccount(rewardAccount) else {
                    issues.append(ValidationError(
                        kind: .malformedRewardAccount,
                        fieldPath: "transaction_body.withdrawals",
                        message: "\(rewardAccount.toHex) is not a reward account.",
                        hint: "A reward account is a header byte (e0, e1, f0 or f1) and a 28-byte credential hash."
                    ))
                    continue
                }
                let header = rewardAccount[rewardAccount.startIndex]
                let credentialType = (header & 0x10) >> 4  // bit 4: 0 = key, 1 = script
                if credentialType == 0 {
                    let hashHex = rewardAccount.dropFirst().toHex
                    allRequiredKeyHashes.insert(hashHex)
                    if !witnessedKeyHashes.contains(hashHex) {
                        issues.append(ValidationError(
                            kind: .missingVKeyWitness,
                            fieldPath: "transaction_body.withdrawals",
                            message: "Key hash \(hashHex) is required by withdrawal for reward account \(rewardAccount.toHex) "
                                + "but has no corresponding vkey witness.",
                            hint: "Sign the transaction with the private key whose public key "
                                + "hashes to \(hashHex)."
                        ))
                    }
                }
            }
        }


        // -----------------------------------------------------------------------
        // MARK: 5. Extraneous vkey witnesses (warning)
        // -----------------------------------------------------------------------
        // Any key a native script names may sign, whether the script is in the
        // witness set or a reference script.
        let nativeScriptKeyHashes = try TransactionScripts(transaction, context: context).nativeScripts
            .reduce(into: Set<String>()) { $0.formUnion($1.keyHashes) }

        let allRequiredHashes = allRequiredKeyHashes.union(nativeScriptKeyHashes)

        for (witnessHash, idx) in witnessKeyHashToIndex {
            if !allRequiredHashes.contains(witnessHash) {
                issues.append(ValidationError(
                    kind: .extraneousSignature,
                    fieldPath: "transaction_witness_set.vkeyWitnesses[\(idx)]",
                    message: "Vkey witness with key hash \(witnessHash) is not required by any "
                        + "spending input, withdrawal, certificate, minting policy, or requiredSigners.",
                    hint: "Remove unreferenced vkey witnesses to reduce transaction size.",
                    isWarning: true
                ))
            }
        }

        // -----------------------------------------------------------------------
        // MARK: 5b. Extraneous bootstrap witnesses (warning)
        // -----------------------------------------------------------------------
        if !bootstrapWitnesses.isEmpty && !spendsByron {
            issues.append(ValidationError(
                kind: .extraneousSignature,
                fieldPath: "transaction_witness_set.bootstrapWitness",
                message: "Bootstrap witnesses are present but no resolved spending or collateral input is at a Byron address.",
                hint: "Remove unreferenced bootstrap witnesses to reduce transaction size.",
                isWarning: true
            ))
        }

        return issues
    }
}

// MARK: - Helpers

/// Collects key-credential vkey witness requirements from a certificate.
///
/// Mirrors Rust `collect_certificate_witness` / `add_certificate_credential_witness`.
/// Only key-credential cases are collected here; script-credential cases are handled
/// by `WitnessRule` (script witness checks).
func collectCertificateKeyHashes(_ cert: Certificate, into set: inout Set<String>) {
    /// Helper to extract a key hash hex from a `StakeCredential` if it is key-based.
    func keyHashHex(from cred: StakeCredential) -> String? {
        switch cred.credential {
        case .verificationKeyHash(let vkh): return vkh.payload.toHex
        case .scriptHash:                   return nil
        }
    }

    /// Helper to extract a key hash hex from a `DRepCredential` if it is key-based.
    func keyHashHex(from cred: DRepCredential) -> String? {
        switch cred.credential {
        case .verificationKeyHash(let vkh): return vkh.payload.toHex
        case .scriptHash:                   return nil
        }
    }

    /// Helper to extract a key hash hex from a `CommitteeColdCredential` if it is key-based.
    func keyHashHex(from cred: CommitteeColdCredential) -> String? {
        switch cred.credential {
        case .verificationKeyHash(let vkh): return vkh.payload.toHex
        case .scriptHash:                   return nil
        }
    }

    switch cert {
    // Stake credential certs — key-credential requires vkey witness. The
    // pre-Conway registration (cert 0) is the exception: the ledger asks no
    // witness for it.
    case .stakeDeregistration(let c):       if let h = keyHashHex(from: c.stakeCredential) { set.insert(h) }
    case .stakeDelegation(let c):           if let h = keyHashHex(from: c.stakeCredential) { set.insert(h) }
    case .register(let c):                  if let h = keyHashHex(from: c.stakeCredential) { set.insert(h) }
    case .unregister(let c):                if let h = keyHashHex(from: c.stakeCredential) { set.insert(h) }
    case .voteDelegate(let c):              if let h = keyHashHex(from: c.stakeCredential) { set.insert(h) }
    case .stakeVoteDelegate(let c):         if let h = keyHashHex(from: c.stakeCredential) { set.insert(h) }
    case .stakeRegisterDelegate(let c):     if let h = keyHashHex(from: c.stakeCredential) { set.insert(h) }
    case .voteRegisterDelegate(let c):      if let h = keyHashHex(from: c.stakeCredential) { set.insert(h) }
    case .stakeVoteRegisterDelegate(let c): if let h = keyHashHex(from: c.stakeCredential) { set.insert(h) }
    // Pool registration — operator + all owners
    case .poolRegistration(let c):
        set.insert(c.poolParams.poolOperator.payload.toHex)
            for owner in c.poolParams.poolOwners.asArray {
            set.insert(owner.payload.toHex)
        }
    // Pool retirement — pool keyhash
    case .poolRetirement(let c):
        set.insert(c.poolKeyHash.payload.toHex)
    // DRep certs — key-credential only
    case .registerDRep(let c):
        if let h = keyHashHex(from: c.drepCredential) { set.insert(h) }
    case .unRegisterDRep(let c):
        if let h = keyHashHex(from: c.drepCredential) { set.insert(h) }
    case .updateDRep(let c):
        if let h = keyHashHex(from: c.drepCredential) { set.insert(h) }
    // Committee certs — cold credential
    case .authCommitteeHot(let c):
        if let h = keyHashHex(from: c.committeeColdCredential) { set.insert(h) }
    case .resignCommitteeCold(let c):
        if let h = keyHashHex(from: c.committeeColdCredential) { set.insert(h) }
    // Genesis delegation — the genesis key the certificate names
    case .genesisKeyDelegation(let c):
        set.insert(c.genesisHash.payload.toHex)
    // The ledger asks no witness for cert 0. Moving instantaneous rewards names
    // no key of its own: it needs a quorum of genesis delegates, which is not
    // checked here.
    case .stakeRegistration, .moveInstantaneousRewards:
        break
    }
}

/// The root of the Byron address a bootstrap witness can sign for: the hash of
/// what that address commits to, which is a key, its chain code and the
/// address's attributes.
func bootstrapAddressRoot(_ witness: BootstrapWitness) throws -> Data {
    let committed = Data([0x83, 0x00, 0x82, 0x00, 0x58, 0x40])
        + witness.publicKey + witness.chainCode + witness.attributes
    return try Hash().blake2b(
        data: Data(committed.byteArray.sha3(.sha256)), digestSize: 28, encoder: RawEncoder.self)
}

private extension Data {
    var byteArray: [UInt8] { [UInt8](self) }
}
