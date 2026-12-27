import Foundation
import SwiftCardanoCore

/// Walks over native scripts that do not use the call stack for each level.
///
/// The ledger reads native scripts of any depth, so one nested as deep as a
/// transaction has room for must not exhaust a thread's stack.
extension NativeScript {
    /// The scripts this one combines; empty for a signature or a slot bound.
    var children: [NativeScript] {
        switch self {
        case .scriptAll(let all): all.scripts
        case .scriptAny(let any): any.scripts
        case .scriptNofK(let nOfK): nOfK.scripts
        case .scriptPubkey, .invalidBefore, .invalidHereAfter: []
        }
    }

    /// Every key hash (hex) the script names.
    var keyHashes: Set<String> {
        var hashes = Set<String>()
        var pending = [self]
        while let script = pending.popLast() {
            if case .scriptPubkey(let key) = script { hashes.insert(key.keyHash.payload.toHex) }
            pending.append(contentsOf: script.children)
        }
        return hashes
    }

    /// The value of the script from the values of the scripts it combines.
    func fold<Value>(_ value: (NativeScript, [Value]) -> Value) -> Value {
        var stack: [(script: NativeScript, children: [NativeScript], values: [Value])] = [(self, children, [])]
        while true {
            let top = stack.count - 1
            let next = stack[top].values.count
            if next < stack[top].children.count {
                let child = stack[top].children[next]
                stack.append((child, child.children, []))
                continue
            }
            let frame = stack.removeLast()
            let result = value(frame.script, frame.values)
            guard !stack.isEmpty else { return result }
            stack[stack.count - 1].values.append(result)
        }
    }

    /// Whether the script is satisfied by these signatures and slot bounds.
    func isSatisfied(signedBy keys: Set<String>, validFrom start: UInt64?, validUntil end: UInt64?) -> Bool {
        fold { script, values in
            switch script {
            case .scriptPubkey(let key): keys.contains(key.keyHash.payload.toHex)
            case .scriptAll: values.allSatisfy { $0 }
            case .scriptAny: values.contains(true)
            case .scriptNofK(let nOfK): values.count { $0 } >= nOfK.required
            // A bound the transaction does not set proves nothing about time.
            case .invalidBefore(let bound): start.map { $0 >= bound.slot } ?? false
            case .invalidHereAfter(let bound): end.map { $0 <= bound.slot } ?? false
            }
        }
    }
}
