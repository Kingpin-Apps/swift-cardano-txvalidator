import Foundation
import SwiftCardanoCore
import SwiftCardanoChain
import SwiftCardanoUPLC

extension ValidationContext {

    /// Build a ``ValidationContext`` by fetching all chain-state derivable from a ``ChainContext``.
    ///
    /// Populates the following fields automatically:
    /// - ``resolvedInputs`` — UTxOs for all spending, collateral, and reference inputs
    /// - ``currentSlot`` — last block slot number
    /// - ``network`` — network identifier
    /// - ``forecast`` — from the chain's genesis parameters, for a transaction with a TTL and redeemers
    /// - ``currentEpoch`` — current epoch number
    /// - ``era`` — the chain's current era, clamped to the eras the transaction
    ///   could belong to (``SwiftCardanoCore/Transaction/possibleEras``)
    /// - ``missingInputRefs`` — the inputs the chain does not have
    /// - ``accountContexts`` — stake address state for each account in withdrawals, certificates
    ///   and proposals
    /// - ``poolContexts`` — stake pool state for each pool in certificates and votes
    /// - ``drepContexts`` — DRep state for each DRep in certificates and votes
    /// - ``govActionContexts`` — governance action state for each action voted on or named as the
    ///   previous action of a proposal
    /// - ``currentCommitteeMembers`` and ``potentialCommitteeMembers`` — the committee members in
    ///   certificates and votes; the second are those who are not members of the committee in force
    ///
    /// No chain backend tells the last action enacted of each purpose, the constitution's guardrails
    /// script or the VRF keys in use, so ``lastEnactedGovAction``, ``guardrailsScript`` and
    /// ``vrfKeysInUse`` stay empty, and the checks that need them say that they were not made.
    ///
    /// ``treasuryValue`` is only fetched when ``currentTreasuryAmount`` is present in the
    /// transaction body.
    ///
    /// - Parameters:
    ///   - transaction: The parsed transaction.
    ///   - chainContext: Chain context used to resolve UTxOs and query chain state.
    /// - Returns: A populated ``ValidationContext``.
    public static func from(
        transaction: Transaction,
        chainContext: any ChainContext
    ) async throws -> ValidationContext {
        let body = transaction.transactionBody
        let network = chainContext.networkId

        // A lookup that throws is recorded rather than dropped: the chain
        // backends report an absent pool, member or action and a failed
        // request alike, so what was not found is not known to be absent.
        var lookupFailures: [String] = []
        func lookup<T>(_ what: String, _ fetch: () async throws -> T) async -> T? {
            do {
                return try await fetch()
            } catch {
                lookupFailures.append("\(what): \(error)")
                return nil
            }
        }

        // MARK: - Resolved Inputs

        var resolvedInputs: [UTxO] = []
        var spentInputRefs: [TransactionInput] = []
        var missingInputRefs: [TransactionInput] = []
        var seenInputs = Set<InputReference>()
        let inputs = body.inputs.asArray + (body.collateral?.asList ?? []) + (body.referenceInputs?.asList ?? [])
        for input in inputs where seenInputs.insert(InputReference(input)).inserted {
            guard let (utxo, isSpent) = try await chainContext.utxo(input: input) else {
                // Backends like cardano-cli and Ogmios only return unspent
                // UTxOs, so this one is spent or never existed.
                missingInputRefs.append(input)
                continue
            }
            guard InputReference(utxo.input) == InputReference(input) else {
                lookupFailures.append(
                    "UTxO \(input.transactionId)#\(input.index): the backend answered with "
                        + "\(utxo.input.transactionId)#\(utxo.input.index)")
                continue
            }
            resolvedInputs.append(utxo)
            // Blockfrost/Koios explicitly tell us this UTxO was consumed.
            if isSpent { spentInputRefs.append(input) }
        }

        // MARK: - Chain Metadata

        let slot = try await chainContext.lastBlockSlot()
        let epoch = try await chainContext.epoch()
        // The chain's current era, unless the transaction cannot belong to
        // it — an older transaction is validated under the era it was
        // written for.
        let tipEra = try await chainContext.era()
        let era = transaction.possibleEras.clamp(tipEra ?? .conway)

        // What could not be looked up, so that a rule does not take it as absent.
        let subjects = TransactionSubjects(body, network: network)
        var unavailable: [(subject: Subject, key: String)] = []

        // MARK: - Forecast

        var forecast: ForecastParameters?
        if body.ttl != nil, !PhaseTwo.redeemers(of: transaction).isEmpty {
            do {
                if let timeline = try await chainContext.slotTimeline() {
                    forecast = ForecastParameters(
                        genesis: try await chainContext.genesisParameters(), timeline: timeline)
                }
            } catch where network != .mainnet {
                lookupFailures.append("genesis parameters: \(error)")
            } catch {}  // Mainnet's are known.
        }

        // MARK: - Account Contexts

        var accountContexts: [AccountInputContext] = []
        for account in subjects.accounts {
            guard let key = RegistrationKey.of(rewardAccount: account) else { continue }
            let hex = account.toHex
            let infos = await lookup("stake address \((try? Address(from: .bytes(account)).toBech32()) ?? hex)") {
                try await chainContext.stakeAddressInfo(address: Address(from: .bytes(account)))
            }
            guard let infos else {
                unavailable.append((.account, key))
                continue
            }
            // An empty answer is of an account that is not registered.
            guard let info = infos.first else {
                accountContexts.append(AccountInputContext(rewardAddress: hex, isRegistered: false))
                continue
            }
            accountContexts.append(AccountInputContext(
                rewardAddress: info.address,
                isRegistered: info.active ?? false,
                payedDeposit: info.stakeRegistrationDeposit.flatMap { $0 >= 0 ? Coin($0) : nil },
                delegatedToDRep: info.voteDelegation.map { "\($0)" },
                delegatedToPool: info.stakeDelegation.flatMap { try? $0.id(.hex) },
                balance: info.rewardAccountBalance >= 0 ? Coin(info.rewardAccountBalance) : nil,
                isDRepDelegationKnown: info.isVoteDelegationKnown
            ))
        }

        // MARK: - Pool Contexts

        var poolContexts: [PoolInputContext] = []
        for pool in subjects.pools {
            let info = await lookup("stake pool \(pool.payload.toHex)") {
                try await chainContext.stakePoolInfo(poolId: PoolOperator(poolKeyHash: pool).toBech32())
            }
            guard let info else {
                unavailable.append((.pool, RegistrationKey.of(pool)))
                continue
            }
            let (isRegistered, retirementEpoch): (Bool, UInt64?) = switch info.status {
            case .registered: (true, nil)
            case .retired: (false, nil)
            case .retiring(let epoch): (true, UInt64(epoch))
            case nil: (false, nil)
            }
            poolContexts.append(PoolInputContext(
                poolId: pool.payload.toHex,
                isRegistered: isRegistered,
                retirementEpoch: retirementEpoch,
                vrfKeyHash: info.poolParams.vrfKeyHash.payload.toHex
            ))
        }

        // MARK: - DRep Contexts

        var drepContexts: [DRepInputContext] = []
        for credential in subjects.dreps {
            let drep = DRep(credential: try DRepType(from: credential))
            guard let info = await lookup("DRep \(drep)", { try await chainContext.drepInfo(drep: drep) }) else {
                unavailable.append((.drep, RegistrationKey.of(credential)))
                continue
            }
            drepContexts.append(DRepInputContext(
                drepId: try drep.id(),
                isRegistered: info.status == .registered,
                payedDeposit: info.deposit
            ))
        }

        // MARK: - Committee Members

        // Someone who authorized a hot credential without being a member is in
        // the ledger's state too, as unrecognized. Only the rest are members.
        var currentCommitteeMembers: [CommitteeInputContext] = []
        var potentialCommitteeMembers: [CommitteeInputContext] = []
        var seenCommittee = Set<String>()
        func add(_ info: CommitteeMemberInfo) {
            let key = RegistrationKey.of(info.coldCredential)
            guard seenCommittee.insert(key).inserted else { return }
            let member = CommitteeInputContext(
                committeeColdCredential: info.coldCredential.description,
                committeeHotCredential: info.hotCredential?.description,
                isResigned: info.isResigned ?? false,
                isResignationKnown: info.isResigned != nil
            )
            if info.status == .unrecognized {
                potentialCommitteeMembers.append(member)
                // An update still proposed may name them; the backend does not tell.
                unavailable.append((.committeeCold, key))
            } else {
                currentCommitteeMembers.append(member)
            }
        }
        for cold in subjects.committeeCold {
            let info = await lookup("committee member \(cold)") {
                try await chainContext.committeeMemberInfo(cold: cold)
            }
            if let info { add(info) } else { unavailable.append((.committeeCold, RegistrationKey.of(cold))) }
        }
        for hot in subjects.committeeHotVoters {
            let info = await lookup("committee voter \(hot)") {
                try await chainContext.committeeMemberInfo(hot: hot)
            }
            if let info { add(info) } else { unavailable.append((.committeeHot, RegistrationKey.of(hot))) }
        }

        // MARK: - Governance Action Contexts

        var govActionContexts: [GovActionInputContext] = []
        var seenActions = Set<String>()
        for action in subjects.votedActions + subjects.previousActions {
            let key = RegistrationKey.of(action)
            guard seenActions.insert(key).inserted else { continue }
            let info = await lookup("governance action \(key)") {
                try await chainContext.govActionInfo(govActionID: action)
            }
            guard let info else {
                unavailable.append((.govAction, key))
                continue
            }
            // The ledger takes votes on a proposal, ratified or not, to the end
            // of its last epoch.
            let isOver = info.expiresAfter.map { Int64(clamping: $0) < Int64(epoch) } ?? false
            let state: GovActionState? = switch info.status {
            case .enacted: .enacted
            case .ratified: .pending
            // Some backends call an action they no longer find dropped or
            // expired, though it may have been enacted.
            case .dropped, .expired: nil
            case nil: isOver ? nil : .pending
            }
            var version: ProtocolVersionNumber?
            if case .hardForkInitiationAction(let fork)? = info.govAction {
                version = ProtocolVersionNumber(fork.protocolVersion)
            }
            govActionContexts.append(GovActionInputContext(
                transactionId: action.transactionID.payload.toHex,
                govActionIndex: action.govActionIndex,
                actionType: info.govAction?.type,
                isActive: state == .pending && !isOver,
                state: state,
                changesSecurityParameters: info.govAction?.changesSecurityParameters,
                proposedProtocolVersion: version
            ))
        }
        // No backend tells which action of a purpose was enacted last.
        for proposal in body.proposalProcedures?.elementsOrdered ?? [] {
            if let purpose = proposal.govAction.type.purpose { unavailable.append((.govAction, "root \(purpose)")) }
        }

        // MARK: - Treasury Value
        
        var treasuryValue: UInt64? = nil
        if body.currentTreasuryAmount != nil {
            treasuryValue = await lookup("treasury", { try await chainContext.treasury() })
        }

        return ValidationContext(
            resolvedInputs: resolvedInputs,
            spentInputRefs: spentInputRefs,
            currentSlot: UInt64(max(0, slot)),
            network: network,
            accountContexts: accountContexts,
            poolContexts: poolContexts,
            drepContexts: drepContexts,
            govActionContexts: govActionContexts,
            currentCommitteeMembers: currentCommitteeMembers,
            potentialCommitteeMembers: potentialCommitteeMembers,
            treasuryValue: treasuryValue,
            currentEpoch: UInt64(max(0, epoch)),
            era: era,
            lookupFailures: lookupFailures,
            missingInputRefs: missingInputRefs,
            forecast: forecast
        ).with(unavailable: unavailable)
    }
}
