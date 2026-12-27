# SwiftCardanoTxValidator

A Swift package for parsing, inspecting, and validating Cardano transactions — covering both **Phase-1** (ledger rule checks) and **Phase-2** (Plutus script execution via the CEK machine).


---

## Features

- **Transaction parsing** — decode any raw CBOR hex into a structured, human-readable view
- **Phase-1 validation** — 18 built-in ledger rules covering fees, balance, collateral, script integrity, witnesses, signatures, output values, network IDs, registrations, and Conway-era governance
- **Phase-2 validation** — Plutus V1/V2/V3 script execution via `SwiftCardanoUPLC`
- **Conway governance** — `GovernanceProposalRule` and `VotingRule` implement the CIP-1694 validation matrix
- **Custom rules** — extend the rule set by conforming to `ValidationRule`
- **Chain-state context** — pass optional `ValidationContext` fields (accounts, pools, DReps, committee members, governance actions) for full ledger-level checks
- **`necessaryData()`** — inspect a transaction to discover exactly which chain-state records to fetch before validation
- **Structured errors** — every error carries a CBOR field path, a human-readable message, and an optional remediation hint
- **JSON export** — `TxValidatorReport` is fully `Codable`; call `.toJSON()` for pretty-printed output
- **Modern Swift** — async/await, Swift 6 strict concurrency, `Sendable` throughout

---

## Requirements

| Requirement | Version |
|---|---|
| Swift | 6.0+ |
| macOS | 15+ |
| iOS | 18+ |

---

## Installation

Add the package to your `Package.swift`:

```swift
dependencies: [
    .package(
        url: "https://github.com/Kingpin-Apps/swift-cardano-txvalidator.git",
        from: "0.4.0"
    ),
],
targets: [
    .target(
        name: "MyTarget",
        dependencies: [
            .product(name: "SwiftCardanoTxValidator", package: "swift-cardano-txvalidator"),
        ]
    ),
]
```

---

## Quick Start

### Inspect a transaction

Parse a raw CBOR hex string into a human-readable `TransactionView`:

```swift
import SwiftCardanoTxValidator

let validator = TxValidator()

let view = try validator.inspect(cborHex: rawTxHex)
print(view.txId)          // Blake2b-256 hash of the transaction body
print(view.fee)           // Fee in lovelace
print(view.inputs)        // ["<txhash>#<index>", ...]
print(view.outputs)       // [OutputView]
print(view.possibleEras)  // e.g. "babbage…conway"
print(try validator.inspect(cborHex: rawTxHex).toJSON())  // via TxValidatorReport
```

The view also lists certificates, withdrawals, votes, proposals, treasury fields,
witness-set datums and scripts, and every redeemer with its tag and what it is for
(the spent input, minting policy, reward account, certificate, voter or proposal).

### Phase-1 validation (ledger rules only)

Validate a transaction against the current protocol parameters without requiring a live node:

```swift
import SwiftCardanoTxValidator
import SwiftCardanoCore

let validator = TxValidator()

// Provide resolved UTxOs for balance and collateral checking
let context = ValidationContext(
    resolvedInputs: myUTxOs,        // [UTxO] — the inputs being spent
    currentSlot: 42_000_000,        // UInt64 — for validity interval checks
    network: .mainnet               // NetworkId — for address network checks
)

let report = try await validator.validatePhase1(
    cborHex: rawTxHex,
    protocolParams: protocolParams,
    context: context
)

if report.isValid && report.isComplete {
    print("Transaction is valid")
} else if report.isValid {
    print("No errors, but some checks were not made:", report.allWarnings.map(\.message))
} else {
    for error in report.allErrors {
        print("[\(error.kind)] \(error.fieldPath): \(error.message)")
        if let hint = error.hint { print("  Hint: \(hint)") }
    }
}
```

### Full validation (Phase-1 + Phase-2 Plutus)

Pass a `ChainContext` to enable Phase-2 Plutus script execution:

```swift
import SwiftCardanoTxValidator
import SwiftCardanoChain

let validator = TxValidator()
let blockfrost = BlockFrostChainContext(projectId: "mainnetXXX...")

let report = try await validator.validate(
    cborHex: rawTxHex,
    protocolParams: try await blockfrost.protocolParameters(),
    context: ValidationContext(resolvedInputs: utxos, currentSlot: slot, network: .mainnet),
    chainContext: blockfrost
)

print(try report.toJSON())   // Pretty-printed JSON report
```

### Export to JSON

`TxValidatorReport` conforms to `Codable`:

```swift
let json = try report.toJSON()
// {
//   "transactionView": { "txId": "abc...", "fee": 180000, ... },
//   "phase1Result": { "status": "valid", "issues": [] },
//   "phase2Result": { "status": "invalid", "issues": [...] }
// }
```

---

## Validation Rules

### Built-in Phase-1 rules

| Rule | What it checks |
|---|---|
| `AuxiliaryDataRule` | `auxiliaryDataHash` presence, absence, and Blake2b-256 integrity |
| `TransactionLimitsRule` | Non-empty input set, inputs that exist, are unspent and are listed once, max tx size, reference script size, total execution units, reference/spending input overlap |
| `FeeRule` | `fee ≥ txFeeFixed + txFeePerByte × tx_size` (warns if >10% over minimum) |
| `BalanceRule` | `Σ(inputs) + mint + Σ(withdrawals) + Σ(refunds) = Σ(outputs) + fee + Σ(deposits) + donation`, for ada and every native asset; deposits, refunds and withdrawals |
| `CollateralRule` | Collateral presence, count ≤ max, ADA ≥ fee × collateralPercentage, no script-locked collateral |
| `ScriptIntegrityRule` | `scriptDataHash = Blake2b256(redeemers ‖ datums ‖ language_views)` — needs `resolvedInputs` to see reference scripts |
| `ValidityIntervalRule` | `validityStart ≤ currentSlot < ttl`; with Plutus scripts, `ttl` is before the forecast horizon |
| `RequiredSignersRule` | Every required signer key hash has a matching vkey witness |
| `WitnessRule` | A script for everything that needs one, native script (multisig/timelock) evaluation, datums, a redeemer for each script that runs, nothing left over |
| `ScriptWellFormednessRule` | Plutus scripts in the witness set and in outputs decode under the protocol version |
| `ValidityFlagRule` | A transaction marked invalid has a Plutus script that could fail |
| `SignatureRule` | Ed25519 vkey and bootstrap signature verification; a signature for every key that inputs, collateral, withdrawals, certificates and votes need |
| `OutputValueRule` | Each output and the collateral return carry `minAda = utxoCostPerByte × (160 + size)`, within `maxValueSize`; Byron address attributes |
| `NetworkIdRule` | Output addresses, withdrawals, pool reward accounts and `network_id` match the expected network |
| `RegistrationRule` | Certificates in order, each against the chain state and the certificates before it |
| `GovernanceProposalRule` | Conway proposals: accounts, previous actions, protocol versions, parameter updates, guardrails script, committee updates |
| `VotingRule` | Conway voting: voter existence, action activity, CIP-1694 voter-permission matrix |
| `ChainLookupRule` | Reports lookups that failed while the context was built |

### Chain-state context

`ValidationContext` carries optional chain-state arrays. An empty array means that nothing is known, and the checks that need it are left out. Once an array has records, what it does not have counts as not being on the chain:

```swift
let context = ValidationContext(
    resolvedInputs: myUTxOs,
    currentSlot: 42_000_000,
    network: .mainnet,
    // Chain-state for registration / governance checks:
    accountContexts: accountContexts,    // [AccountInputContext]
    poolContexts: poolContexts,          // [PoolInputContext]
    drepContexts: drepContexts,          // [DRepInputContext]
    govActionContexts: govActionContexts,// [GovActionInputContext]
    currentCommitteeMembers: ccMembers,  // [CommitteeInputContext]
    currentEpoch: 500,
    era: .conway
)
```

Leave `era` out to validate under the latest era whose ledger can read the transaction.
With an `era`, a transaction that its ledger cannot read is refused with `undecodableInEra`.
`ValidationContext.from(transaction:chainContext:)` takes the chain's current era, but
clamps it to the eras the transaction could belong to (`transaction.possibleEras`), so a
transaction from an earlier era is checked under that era's rules.

Use `TxValidator.necessaryData(cborHex:)` to discover exactly which chain-state records to fetch for a given transaction before constructing the context:

```swift
let necessary = try validator.necessaryData(cborHex: rawTxHex)
// necessary.inputs            — UTxO references to resolve
// necessary.rewardAccounts    — stake addresses to query
// necessary.stakePools        — pool IDs to query
// necessary.dReps             — DRep IDs to query
// necessary.govActionIds      — governance action IDs to query
// necessary.committeeMembersCold — committee cold credentials to query
```

### Graceful degradation

Rules that need resolved inputs, the current slot, or chain-state data skip their checks rather than failing when that data is absent from `ValidationContext`. This lets you run partial validation during transaction construction.

`isValid` means that no error was found, not that everything was checked. With a context built by `ValidationContext.from(transaction:chainContext:)`, a check that could not be made is reported as a warning, and `isComplete` is then `false`. Before relying on the answer, ask for both. A script that was not run is an error (`scriptsNotEvaluated`), as nothing says that it passes.

### Adding custom rules

Conform to `ValidationRule` and pass your rule to the `TxValidator` initialiser:

```swift
struct MyCustomRule: ValidationRule {
    var name: String { "MyCustomRule" }

    func validate(
        transaction: Transaction,
        context: ValidationContext,
        protocolParams: ProtocolParameters
    ) throws -> [ValidationError] {
        // Return an empty array if the rule passes.
        guard someCondition(transaction) else {
            return [ValidationError(
                kind: .unknown,
                fieldPath: "transaction_body.outputs",
                message: "Custom constraint violated",
                hint: "Try doing X instead"
            )]
        }
        return []
    }
}

let validator = TxValidator(additionalRules: [MyCustomRule()])
```

---

## Error Reference

Every `ValidationError` carries:

| Property | Type | Description |
|---|---|---|
| `kind` | `ValidationError.Kind` | Enum case identifying the failure category |
| `fieldPath` | `String` | Dot-separated CBOR path, e.g. `"transaction_body.fee"` |
| `message` | `String` | Human-readable description of the failure |
| `hint` | `String?` | Optional remediation suggestion |
| `isWarning` | `Bool` | `true` for non-fatal warnings (e.g. `feeTooBig`) |

### Error kinds

**Auxiliary data**

| Kind | Description |
|---|---|
| `auxiliaryDataHashMissing` | Auxiliary data present but `auxiliaryDataHash` field absent |
| `auxiliaryDataHashUnexpected` | `auxiliaryDataHash` declared but no auxiliary data present |
| `auxiliaryDataHashMismatch` | `auxiliaryDataHash` doesn't match Blake2b-256 of auxiliary data CBOR |
| `invalidMetadata` | Metadata holds a text or byte string of more than 64 bytes |

**Transaction limits**

| Kind | Description |
|---|---|
| `inputSetEmpty` | Transaction has no spending inputs |
| `maximumTransactionSizeExceeded` | The transaction is larger than `maxTxSize`, or its reference scripts add up to more than 200 KiB |
| `executionUnitsTooLarge` | Total declared execution units exceed `maxTxExecutionUnits` |
| `referenceInputOverlapsWithInput` | An input is both spent and referenced (protocol versions 9 and 10) |
| `badInput` | A spending, collateral or reference input is not in the UTxO set, or is listed twice |
| `inputsNotSorted` | No longer emitted |
| `inputAlreadySpent` | A spending, collateral or reference input was found on-chain and is already spent |

> `inputsNotSorted` is retained for source compatibility but no rule raises it.
> SwiftCardanoCore's tagged-set types hand their elements back in canonical order,
> so the order a transaction was actually encoded with is not available to a rule.
> The check could only ever confirm the canonical order against itself, or fire
> spuriously — string ordering puts `#10` before `#2`, CBOR ordering does not.

**Fee**

| Kind | Description |
|---|---|
| `feeTooSmall` | Fee is below the protocol minimum |
| `feeTooBig` | Warning — fee is more than 10% above minimum |

**Balance**

| Kind | Description |
|---|---|
| `valueNotConserved` | Input/output/fee/deposit/withdrawal balance equation fails |
| `wrongWithdrawalAmount` | Withdrawal is not the whole reward balance |
| `withdrawalNotDelegatedToDRep` | Conway reward withdrawal requires DRep delegation |
| `rewardAccountNotExisting` | Withdrawal from a non-existent reward account |
| `treasuryValueMismatch` | `current_treasury_amount` is not the treasury's value |
| `depositMismatch` | A deposit is not the one the protocol parameters ask for, or a refund is not the deposit that was paid |
| `changedDepositRefund` | Warning — a deregistration that states no refund gets back the deposit once paid, which is not today's |
| `cannotCheckBalance` | Warning — value conservation was not checked, because a spending input could not be resolved |
| `cannotCheckWithdrawal` | Warning — the chain backend does not tell whether the account is delegated to a DRep |
| `cannotCheckStakeDeregistrationRefund` | Warning — the deposit that was paid for the stake credential is not known |
| `cannotCheckDRepDeregistrationRefund` | Warning — the deposit that was paid for the DRep is not known |

**Collateral**

| Kind | Description |
|---|---|
| `noCollateralInputs` | Script transaction has no collateral inputs |
| `tooManyCollateralInputs` | Collateral count exceeds `maxCollateralInputs` |
| `insufficientCollateral` | Collateral ADA < fee × collateralPercentage |
| `incorrectTotalCollateral` | `totalCollateral` field doesn't match actual collateral − return |
| `collateralLockedByScript` | A collateral input is locked by a script |
| `collateralContainsNonAdaAssets` | Collateral inputs contain native tokens |
| `collateralUnnecessary` | Warning — collateral declared but no scripts being executed |
| `collateralReturnTooSmall` | Collateral return output is below the minimum ADA requirement |
| `cannotCheckCollateral` | Warning — net collateral was not checked, because a collateral input could not be resolved |
| `totalCollateralNotDeclared` | Warning — there is a collateral return but no `total_collateral` |
| `collateralUsesRewardAddress` | Warning — a collateral input is at a reward address |

**Script integrity**

| Kind | Description |
|---|---|
| `scriptDataHashMismatch` | `scriptDataHash` doesn't match redeemer/datum/cost-model CBOR |
| `cannotCheckScriptDataHash` | Warning — the hash was not checked, because an input that may carry a script could not be resolved |

**Validity interval**

| Kind | Description |
|---|---|
| `outsideValidityInterval` | `currentSlot` is outside `[validityStart, ttl)` |
| `outsideForecast` | The transaction runs Plutus scripts and its `ttl` is past the ledger's forecast horizon (1.5 to 6.5 days ahead on mainnet) |
| `cannotCheckForecast` | Warning — the horizon is not known: pass `forecast` in the context (not needed on mainnet) |

**Witnesses**

| Kind | Description |
|---|---|
| `missingRequiredSigner` | A required signer has no matching vkey witness |
| `missingScript` | A script that something in the transaction needs is not in it, nor on a spending or reference input. A warning while an input is unresolved |
| `extraneousScript` | A script in the witness set is not needed, or a spending or reference input already has it |
| `nativeScriptFailed` | Native script multisig/timelock evaluation failed |
| `missingDatum` | A Plutus-locked input has no datum: V1 and V2 always need one, V3 when the input names one by hash |
| `extraneousDatum` | A datum in the witness set belongs to no script input, output or reference input |
| `missingRedeemer` | A Plutus script that must run has no redeemer. A warning while the script may be a native one |
| `extraneousRedeemer` | A redeemer points at nothing that runs a Plutus script |
| `malformedScript` | A Plutus script in the witness set or in an output does not decode, or uses what its language does not have at this protocol version |
| `validityFlagMismatch` | The transaction is marked invalid, but its scripts pass or it has none that could fail |
| `cannotCheckValidityFlag` | Warning — the transaction is marked invalid, and whether its scripts fail was not checked |
| `cannotCheckUnusedWitnesses` | Warning — unneeded scripts, datums and redeemers were not looked for, because an input could not be resolved |

**Signatures**

| Kind | Description |
|---|---|
| `invalidSignature` | Ed25519 signature verification failed for a vkey or bootstrap witness |
| `missingBootstrapWitness` | A Byron-addressed input or collateral input has no bootstrap witness of its own address |
| `extraneousSignature` | Warning — vkey witness not required by any input, withdrawal, or certificate |
| `missingVKeyWitness` | A key that must sign has no vkey witness |
| `malformedRewardAccount` | What is named as a reward account is not one: the wrong length or the wrong kind of address |

**Output values**

| Kind | Description |
|---|---|
| `outputTooSmall` | Output is below the minimum ADA (minUTxO) requirement |
| `outputValueTooBig` | Output value serialises to more than `maxValueSize` bytes |
| `byronAddressAttributesTooBig` | A Byron address has more than 64 bytes of attributes |

**Network ID**

| Kind | Description |
|---|---|
| `networkIdMismatch` | An address, withdrawal, pool reward account or the `network_id` field is of another network |

**Registration**

| Kind | Description |
|---|---|
| `stakeAlreadyRegistered` | Stake credential is already registered |
| `stakeNotRegistered` | Stake key not registered (required for deregistration or delegation) |
| `stakeNonZeroAccountBalance` | Deregistration blocked by non-zero reward balance |
| `stakePoolNotRegistered` | Pool not registered (required for delegation or retirement) |
| `stakePoolCostTooLow` | Pool cost below `minPoolCost` |
| `wrongRetirementEpoch` | Pool retirement epoch outside valid range |
| `committeeIsUnknown` | Committee cold credential not known to the ledger |
| `committeeHasPreviouslyResigned` | Committee member has resigned on-chain or in this tx |
| `poolAlreadyRegistered` | Warning — pool re-registration (treated as update) |
| `drepAlreadyRegistered` | DRep is already registered |
| `drepNotRegistered` | DRep is not registered (a warning for a delegation at protocol version 9) |
| `committeeAlreadyAuthorized` | Warning — committee member already has an authorized hot key |
| `duplicateRegistrationInTx` | The same stake credential or DRep is registered twice in this tx. A warning for a pool |
| `duplicateCommitteeColdResignationInTx` | Committee cold credential resigns twice in this tx |
| `duplicateCommitteeHotRegistrationInTx` | Warning — committee hot credential authorized more than once in this tx |
| `poolMetadataHashTooBig` | The hash of a pool's metadata is longer than 32 bytes |
| `vrfKeyAlreadyRegistered` | Another pool uses the VRF key (protocol version 11 on) |
| `cannotCheckCertificate` | Warning — the chain state that a certificate depends on is not in the context |

**Governance proposals (Conway)**

| Kind | Description |
|---|---|
| `proposalProcedureNetworkIdMismatch` | Proposal reward account uses wrong network |
| `proposalReturnAccountDoesNotExist` | Proposal return account not registered on-chain |
| `invalidPrevGovActionId` | Previous governance action ID not found or has wrong type |
| `zeroTreasuryWithdrawals` | Treasury withdrawal amounts sum to zero |
| `treasuryWithdrawalsNetworkIdMismatch` | Treasury withdrawal reward account uses wrong network |
| `treasuryWithdrawalReturnAccountDoesNotExist` | Treasury withdrawal account not registered |
| `conflictingCommitteeUpdate` | A credential is both added and removed by an `UpdateCommittee` action |
| `expirationEpochTooSmall` | Committee expiration epoch ≤ current epoch |
| `malformedProposal` | The action's contents are not allowed, such as a parameter update that is empty or sets a parameter to zero |
| `disallowedProposal` | The bootstrap phase (protocol version 9) has no such action |
| `proposalCantFollow` | A hard fork's protocol version cannot follow the version before it |
| `invalidConstitutionPolicyHash` | The guardrails script named is not the constitution's, or two proposals name different ones |
| `cannotCheckProposal` | Warning — the chain state that a proposal depends on is not in the context |

**Voting (Conway)**

| Kind | Description |
|---|---|
| `govActionsDoNotExist` | Governance action being voted on not found in ledger state |
| `votingOnExpiredGovAction` | Governance action is expired or already enacted |
| `disallowedVoter` | Voter type not permitted for this action type per CIP-1694 |
| `voterDoesNotExist` | Voter (CC member, DRep, or SPO) not registered in ledger state |
| `unelectedCommitteeVoter` | A committee voter's hot key is not of an elected member (protocol version 11 on) |
| `cannotCheckVote` | Warning — the action or voter is not in the context |

**Chain data**

| Kind | Description |
|---|---|
| `chainLookupFailed` | Warning — a look at the chain failed, and what depends on it was not checked |

**Phase-2 (Plutus)**

| Kind | Description |
|---|---|
| `plutusScriptFailed` | A Plutus script failed |
| `executionBudgetExceeded` | Script exceeded its declared execution units budget |
| `excessiveExecutionUnits` | Warning — declared execution units far exceed the computed cost |
| `scriptsNotEvaluated` | A script was not run: chain data is missing or its lookup failed, or the transaction is over the maximum size. Nothing says that the script passes |

Scripts run up to the limits of the protocol parameters, all of a transaction's
together within about one transaction's worth of work. Each `RedeemerEvalResult`
says in `notEvaluatedReason` why a script was not run, and in `budgetMeasured`
whether its units were measured to the end; where that is `false`, do not show or
compare them. What a script traces is cut to 100 messages of up to 1,000 bytes.

**Parse**

| Kind | Description |
|---|---|
| `malformedCBOR` | Input cannot be decoded as a Cardano transaction of any era |
| `unknown` | Catch-all for unexpected or custom-rule errors |
| `undecodableInEra` | The ledger of the era asked for cannot read the transaction, though that of another era can |

---

## Architecture

```
TxValidator
├── TransactionParser          — CBOR hex → Transaction + TransactionView
├── Phase1Validator            — runs ValidationRule[] sequentially
│   ├── AuxiliaryDataRule
│   ├── TransactionLimitsRule
│   ├── FeeRule
│   ├── BalanceRule
│   ├── CollateralRule
│   ├── ScriptIntegrityRule
│   ├── ValidityIntervalRule
│   ├── RequiredSignersRule
│   ├── WitnessRule
│   ├── ScriptWellFormednessRule
│   ├── ValidityFlagRule
│   ├── SignatureRule
│   ├── OutputValueRule
│   ├── NetworkIdRule
│   ├── RegistrationRule
│   ├── GovernanceProposalRule
│   ├── VotingRule
│   └── ChainLookupRule
└── Phase2Validator            — delegates to SwiftCardanoUPLC PhaseTwo
```

`TxValidator` is a lightweight façade. `Phase1Validator` and `Phase2Validator` are public and can be used directly if you need finer control.

---

## Generating Documentation

```bash
# Requires Swift-DocC plugin (Xcode 15+)
swift package generate-documentation \
  --target SwiftCardanoTxValidator \
  --output-path ./docs
```

Or open the package in Xcode and select **Product → Build Documentation**.

---

## Development

```bash
# Build
just build          # or: swift build

# Test
just test           # or: swift test

# Release build
just release        # or: swift build -c release
```

---

## License

[Apache 2.0](LICENSE) — © Kingpin Apps
