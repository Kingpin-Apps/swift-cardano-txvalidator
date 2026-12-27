import Foundation
import SwiftCardanoCore

/// One key per stake account, pool, DRep or committee credential: its kind and
/// the hex of its hash, as `key:<hex>` or `script:<hex>`.
///
/// Certificates carry typed credentials while chain contexts name the same
/// things by bech32 reward address, pool id, DRep id or committee id, so both
/// are brought to one form before they are compared. The kind is part of it: a
/// script and a key with the same hash are two credentials to the ledger.
enum RegistrationKey {
    static func of(_ credential: CredentialType) -> String {
        switch credential {
        case .verificationKeyHash(let hash): "key:" + hash.payload.toHex
        case .scriptHash(let hash): "script:" + hash.payload.toHex
        }
    }

    static func of(_ credential: StakeCredential) -> String { of(credential.credential) }
    static func of(_ credential: DRepCredential) -> String { of(credential.credential) }
    static func of(_ credential: CommitteeColdCredential) -> String { of(credential.credential) }
    static func of(_ credential: CommitteeHotCredential) -> String { of(credential.credential) }
    static func of(_ pool: PoolKeyHash) -> String { "key:" + pool.payload.toHex }

    /// A delegation target's key, or `nil` for abstain and no-confidence,
    /// which are never registered.
    static func of(_ drep: DRep) -> String? {
        switch drep.credential {
        case .verificationKeyHash(let hash): "key:" + hash.payload.toHex
        case .scriptHash(let hash): "script:" + hash.payload.toHex
        case .alwaysAbstain, .alwaysNoConfidence: nil
        }
    }

    /// The key of a reward account's credential, or `nil` when the bytes are
    /// not a reward account.
    static func of(rewardAccount: RewardAccount) -> String? {
        guard Utils.isRewardAccount(rewardAccount) else { return nil }
        let isScript = rewardAccount[rewardAccount.startIndex] & 0x10 != 0
        return (isScript ? "script:" : "key:") + rewardAccount.dropFirst().toHex
    }

    /// The keys an id from a chain context may stand for.
    ///
    /// One for a reward address, a pool id and a governance id, in bech32 or as
    /// the bytes in hex. Two, a key and a script, for a bare hash, which does
    /// not say which it is. None for text that is no id.
    static func keys(_ id: String) -> [String] {
        let text = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.allSatisfy(\.isHexDigit) { return keys(hex: text.lowercased()) }
        for kind in ["key", "script"] where text.hasPrefix(kind + ":") && text.count == kind.count + 57 {
            return [text.lowercased()]
        }

        switch text.prefix(while: { $0 != "1" }) {
        case "stake", "stake_test":
            guard let address = try? Address(from: .string(text)) else { return [] }
            return of(rewardAccount: address.toBytes()).map { [$0] } ?? []
        case "pool":
            guard let pool = try? PoolOperator(from: text) else { return [] }
            return [of(pool.poolKeyHash)]
        case "drep", "drep_vkh", "drep_script":
            guard let drep = try? DRep.fromBech32(text) else { return [] }
            return of(drep).map { [$0] } ?? []
        case let prefix where prefix.hasPrefix("cc_hot"):
            guard let credential = try? CommitteeHotCredential(from: text) else { return [] }
            return [of(credential)]
        case let prefix where prefix.hasPrefix("cc_cold"):
            guard let credential = try? CommitteeColdCredential(from: text) else { return [] }
            return [of(credential)]
        default:
            break
        }
        // A typed value's description holds its hash.
        if let match = text.firstMatch(of: /[0-9a-fA-F]{56}/) { return keys(hex: String(match.output).lowercased()) }
        return []
    }

    private static func keys(hex: String) -> [String] {
        switch hex.count {
        case 56:
            return ["key:" + hex, "script:" + hex]
        case 58:
            // A header byte and a hash: a reward account, or a CIP-129 id whose
            // header ends in 2 for a key and 3 for a script.
            let hash = hex.dropFirst(2)
            switch hex.prefix(2) {
            case "e0", "e1": return ["key:" + hash]
            case "f0", "f1": return ["script:" + hash]
            case "02", "12", "22": return ["key:" + hash]
            case "03", "13", "23": return ["script:" + hash]
            default: return []
            }
        default:
            return []
        }
    }
}

/// The entries of a chain context by the credential each is about.
struct KeyedContexts<Context: Sendable>: Sendable {
    private var positions: [String: Int] = [:]
    private let contexts: [Context]

    /// Of two entries for one credential the first counts.
    init(_ contexts: [Context], id: (Context) -> String?) {
        self.contexts = contexts
        for (position, context) in contexts.enumerated() {
            for key in id(context).map(RegistrationKey.keys) ?? [] where positions[key] == nil {
                positions[key] = position
            }
        }
    }

    var isEmpty: Bool { contexts.isEmpty }

    subscript(key: String) -> Context? { positions[key].map { contexts[$0] } }

    /// The entry an id in any form names.
    func find(_ id: String) -> Context? {
        RegistrationKey.keys(id).lazy.compactMap { self[$0] }.first
    }
}
