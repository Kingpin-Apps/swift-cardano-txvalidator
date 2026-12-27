import BigInt
import Foundation
import SwiftCardanoCore

/// What tells how far ahead a chain's ledger can turn a slot into a time.
///
/// A hard fork may change how long a slot lasts, so the ledger only says when a
/// slot happens up to its forecast horizon: the first epoch boundary by which a
/// hard fork that is not known yet could take effect. A Plutus script sees the
/// transaction's validity interval as POSIX time, so from Babbage on the ledger
/// refuses a transaction that runs one and whose TTL is at or past the horizon.
///
/// On mainnet the horizon is 1.5 to 6.5 days ahead of the last block.
public struct ForecastParameters: Sendable, Hashable {
    /// How many slots an epoch has.
    public let epochLength: UInt64
    /// How many slots after the last block no unknown hard fork can happen in:
    /// the ledger's stability window, `3k/f` rounded up.
    public let stabilityWindow: UInt64
    /// The first slot of any epoch from Shelley on. The rest are counted from it.
    public let epochStartSlot: UInt64

    /// - Parameters:
    ///   - epochLength: How many slots an epoch has. Zero gives no horizon.
    ///   - stabilityWindow: The ledger's stability window, in slots.
    ///   - epochStartSlot: The first slot of any epoch from Shelley on. It is
    ///     zero on a chain that never had a Byron era.
    public init(epochLength: UInt64, stabilityWindow: UInt64, epochStartSlot: UInt64 = 0) {
        self.epochLength = epochLength
        self.stabilityWindow = stabilityWindow
        self.epochStartSlot = epochStartSlot
    }

    public static let mainnet = ForecastParameters(
        epochLength: 432_000, stabilityWindow: 129_600, epochStartSlot: 4_492_800)
    public static let preprod = ForecastParameters(
        epochLength: 432_000, stabilityWindow: 129_600, epochStartSlot: 86_400)
    public static let preview = ForecastParameters(epochLength: 86_400, stabilityWindow: 25_920)

    /// Read from a chain's genesis, or `nil` when it does not say enough.
    ///
    /// - Parameters:
    ///   - genesis: The chain's genesis parameters.
    ///   - timeline: When its slots happen. Its last era starts with an epoch.
    public init?(genesis: GenesisParameters, timeline: SlotTimeline) {
        guard let epochLength = genesis.epochLength, epochLength > 0,
            let k = genesis.securityParam,
            let f = genesis.activeSlotsCoefficient, f.numerator > 0,
            let start = timeline.eras.last?.startSlot
        else { return nil }
        let (window, rest) = (3 * BigInt(k) * BigInt(f.denominator)).quotientAndRemainder(dividingBy: BigInt(f.numerator))
        guard let stabilityWindow = UInt64(exactly: rest == 0 ? window : window + 1) else { return nil }
        self.init(epochLength: epochLength, stabilityWindow: stabilityWindow, epochStartSlot: start)
    }

    /// The first slot whose time is not known when the last block is at `slot`,
    /// or `nil` when there is no such slot in range.
    ///
    /// The ledger can look further ahead for the short while in which a hard
    /// fork to a new era is settled and has not happened yet. This does not
    /// know of one.
    public func horizon(lastBlockSlot slot: UInt64) -> UInt64? {
        guard epochLength > 0 else { return nil }
        let start = BigInt(epochStartSlot), length = BigInt(epochLength)
        // The window counts from the slot after the last block.
        let safe = max(BigInt(slot) + 1 + BigInt(stabilityWindow), start)
        let epochs = (safe - start + length - 1) / length
        return UInt64(exactly: start + epochs * length)
    }
}
