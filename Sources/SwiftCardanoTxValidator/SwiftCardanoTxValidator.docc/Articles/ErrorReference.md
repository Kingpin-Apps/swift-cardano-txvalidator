# Error Reference

A complete catalogue of every ``ValidationError/Kind`` case, which rule produces it, and how to fix it.

## Overview

Every ``ValidationError`` carries a ``ValidationError/kind`` that identifies the category of failure. This article lists every kind, the built-in rule that emits it, and the most common fix.

Issues where ``ValidationError/isWarning`` is `true` do not make a report invalid. Some are advice about a transaction the node accepts. The others, for which ``ValidationError/isUnfinishedCheck`` is `true`, say that a check was not made: the node may still refuse the transaction. ``TxValidatorReport/isComplete`` is `false` when there is one.

---

## Phase-1 Errors

Phase-1 errors are produced by the built-in ``Phase1Validator`` rules and any custom rules you add.

### Auxiliary Data Errors

#### `auxiliaryDataHashMissing`

- **Rule:** ``AuxiliaryDataRule``
- **Field path:** `transaction_body.auxiliary_data_hash`
- **Cause:** The transaction contains auxiliary data but the `auxiliary_data_hash` field in the body is absent.
- **Fix:** Compute `Blake2b256(CBOR(auxiliaryData))` and set `auxiliary_data_hash` in the transaction body.

#### `auxiliaryDataHashUnexpected`

- **Rule:** ``AuxiliaryDataRule``
- **Field path:** `transaction_body.auxiliary_data_hash`
- **Cause:** The body declares an `auxiliary_data_hash` but the transaction contains no auxiliary data.
- **Fix:** Remove the `auxiliary_data_hash` field, or attach the corresponding auxiliary data to the transaction.

#### `auxiliaryDataHashMismatch`

- **Rule:** ``AuxiliaryDataRule``
- **Field path:** `transaction_body.auxiliary_data_hash`
- **Cause:** The `auxiliary_data_hash` field does not match `Blake2b256(CBOR(auxiliaryData))`.
- **Fix:** Recompute the hash after any change to the transaction's auxiliary data.

#### `invalidMetadata`

- **Rule:** ``AuxiliaryDataRule``
- **Field path:** `auxiliary_data.metadata[label]`
- **Cause:** Metadata holds a text or byte string of more than 64 bytes.
- **Fix:** Split it into a list of shorter strings.

---

### Transaction Limit Errors

#### `inputSetEmpty`

- **Rule:** ``TransactionLimitsRule``
- **Field path:** `transaction_body.inputs`
- **Cause:** The transaction has no spending inputs. At least one is required by the ledger.
- **Fix:** Add at least one UTxO as a spending input.

#### `maximumTransactionSizeExceeded`

- **Rule:** ``TransactionLimitsRule``
- **Field path:** `transaction_body` or `transaction_body.reference_inputs`
- **Cause:** The serialised CBOR of the transaction exceeds `maxTxSize` bytes, or the total size of inline reference scripts referenced by the transaction exceeds the protocol limit.
- **Fix:** Remove unnecessary witnesses, datums, or scripts, or split the work across multiple transactions.

#### `executionUnitsTooLarge`

- **Rule:** ``TransactionLimitsRule``
- **Field path:** `transaction_witness_set.redeemers`
- **Cause:** The sum of all declared execution units (CPU steps or memory) in the transaction's redeemers exceeds `maxTxExecutionUnits`.
- **Fix:** Reduce declared execution units or split scripts across multiple transactions.

#### `referenceInputOverlapsWithInput`

- **Rule:** ``TransactionLimitsRule``
- **Field path:** `transaction_body.reference_inputs[n]`
- **Cause:** An input is both spent and referenced. Protocol versions 9 and 10 refuse that; from 11 on it is allowed.
- **Fix:** A UTxO can appear in only one set. Use it as a spending input if you intend to consume it, or a reference input if you only need to read it.

#### `badInput`

- **Rule:** ``TransactionLimitsRule``
- **Field path:** `transaction_body.inputs[n]`
- **Cause:** A spending, collateral or reference input is not in the UTxO set, or (Conway on) is listed twice. Needs a context that tells which inputs are missing; ``ValidationContext/from(transaction:chainContext:)`` does.
- **Fix:** Remove the input, or build the transaction again from unspent outputs.

#### `inputsNotSorted` *(warning, no longer emitted)*

- **Rule:** ``TransactionLimitsRule``
- **Field path:** `transaction_body.inputs`
- **Cause:** The spending inputs are not in canonical lexicographic order (sort by transaction ID, then by output index).
- **Status:** No rule emits this any more. SwiftCardanoCore's tagged-set types
  return their elements in canonical order, so the order a transaction was
  actually encoded with is not available to a validation rule and the check
  could only produce false positives. The case is kept for source compatibility.

#### `inputAlreadySpent`

- **Rule:** ``TransactionLimitsRule``
- **Field path:** `transaction_body.inputs[n]`
- **Cause:** A spending, collateral or reference input was found on-chain and is already spent.
- **Fix:** Build the transaction again from unspent outputs.

---

### Fee Errors

#### `feeTooSmall`

- **Rule:** ``FeeRule``
- **Field path:** `transaction_body.fee`
- **Ledger:** `FeeTooSmallUTxO`
- **Cause:** The declared fee is below the protocol minimum, computed as `txFeeFixed + txFeePerByte × tx_size_bytes` (plus script and reference-script fees). `tx_size_bytes` is the size the ledger charges for: the transaction as written, without its one-byte validity flag. A transaction still missing signatures is sized as it will be once signed, with a vkey witness for every key that must sign, written as a set tagged 258 as the Conway ledger writes it. So an unsigned transaction whose fee covers its unsigned bytes but not its signed ones fails here, as it will at the node.
- **Fix:** Increase the fee to at least the computed minimum. Most transaction builders do this automatically; check that `txFeePerByte` and `txFeeFixed` are sourced from current protocol parameters. When the shortfall comes from signatures still to be added, rebuild the transaction: signing cannot fix it, since the fee is part of what is signed.

#### `feeTooBig` *(warning)*

- **Rule:** ``FeeRule``
- **Field path:** `transaction_body.fee`
- **Cause:** The declared fee is more than 10% above the protocol minimum.
- **Fix:** This is a warning, not a rejection. If you're building the transaction, reduce the fee toward the computed minimum to avoid overpaying.

---

### Balance Errors

#### `valueNotConserved`

- **Rule:** ``BalanceRule``
- **Field path:** `transaction_body`
- **Cause:** The equation `Σ(inputs) + Σ(withdrawals) + Σ(refunds) ≠ Σ(outputs) + fee + Σ(deposits) + donation` does not hold.
- **Fix:** Check that all spending inputs are accounted for in `resolvedInputs`, that the change output is correctly sized, and that certificate deposits/refunds and governance proposal deposits are modelled correctly.

#### `wrongWithdrawalAmount`

- **Rule:** ``BalanceRule``
- **Field path:** `transaction_body.withdrawals`
- **Cause:** A withdrawal is not the reward account's whole balance.
- **Fix:** Withdraw the exact reward balance. Partial withdrawals are not permitted on Cardano.

#### `withdrawalNotDelegatedToDRep`

- **Rule:** ``BalanceRule``
- **Field path:** `transaction_body.withdrawals`
- **Cause:** (Conway+) A reward withdrawal was attempted but the stake key is not delegated to a DRep, which is required before withdrawals are permitted in the Conway era.
- **Fix:** Delegate the stake key to a DRep before withdrawing rewards.

#### `rewardAccountNotExisting`

- **Rule:** ``BalanceRule``
- **Field path:** `transaction_body.withdrawals`
- **Cause:** A withdrawal references a reward account that does not exist in the ledger.
- **Fix:** Remove the withdrawal or verify the reward address.

#### `treasuryValueMismatch`

- **Rule:** ``BalanceRule``
- **Field path:** `transaction_body`
- **Cause:** The transaction's `current_treasury_amount` is not the value of the treasury.
- **Fix:** State the current value of the treasury, or leave the field out.

#### `depositMismatch`

- **Rule:** ``BalanceRule``
- **Field path:** `transaction_body.certificates[n]` or `transaction_body.proposal_procedures[n]`
- **Cause:** A deposit is not the one the protocol parameters ask for, or a refund is not the deposit that was paid.
- **Fix:** State the current deposit when registering or proposing, and the deposit once paid when deregistering.

#### `changedDepositRefund` *(warning)*

- **Rule:** ``BalanceRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** A deregistration that states no refund gets back the deposit once paid, which is not today's.
- **Fix:** Check that the outputs count on the amount in the message.

#### `cannotCheckBalance` *(warning)*

- **Rule:** ``BalanceRule``
- **Field path:** `transaction_body.inputs`
- **Cause:** Value conservation was not checked, because a spending input could not be resolved.
- **Fix:** Resolve every spending input.

#### `cannotCheckWithdrawal` *(warning)*

- **Rule:** ``BalanceRule``
- **Field path:** `transaction_body.withdrawals`
- **Cause:** The chain backend does not tell whether the account is delegated to a DRep.
- **Fix:** Use a backend that tells, or fill in the account's context.

#### `cannotCheckStakeDeregistrationRefund` *(warning)*

- **Rule:** ``BalanceRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** The deposit that was paid for the stake credential is not known.
- **Fix:** Supply the deposit in the account's context.

#### `cannotCheckDRepDeregistrationRefund` *(warning)*

- **Rule:** ``BalanceRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** The deposit that was paid for the DRep is not known.
- **Fix:** Supply the deposit in the DRep's context.

---

### Collateral Errors

#### `noCollateralInputs`

- **Rule:** ``CollateralRule``
- **Field path:** `transaction_body.collateral`
- **Cause:** The transaction contains redeemers but declares no collateral inputs.
- **Fix:** Add at least one ADA-only, non-script-locked UTxO as a collateral input.

#### `tooManyCollateralInputs`

- **Rule:** ``CollateralRule``
- **Field path:** `transaction_body.collateral`
- **Cause:** The number of collateral inputs exceeds `protocolParameters.maxCollateralInputs`.
- **Fix:** Remove collateral inputs until the count is at or below the maximum (typically 3).

#### `insufficientCollateral`

- **Rule:** ``CollateralRule``
- **Field path:** `transaction_body.collateral`
- **Cause:** The total ADA in collateral inputs (minus the collateral return, if any) is less than `fee × collateralPercentage ÷ 100`.
- **Fix:** Add higher-value collateral UTxOs, or reduce the transaction fee.

#### `incorrectTotalCollateral`

- **Rule:** ``CollateralRule``
- **Field path:** `transaction_body.total_collateral`
- **Cause:** The `totalCollateral` field does not match `Σ(collateral_inputs) − collateral_return`.
- **Fix:** Recompute `totalCollateral` as the net collateral amount and update the field.

#### `collateralLockedByScript`

- **Rule:** ``CollateralRule``
- **Field path:** `transaction_body.collateral[n]`
- **Cause:** One of the collateral inputs is locked by a script rather than a plain key hash address.
- **Fix:** Use only wallet (vkey) UTxOs as collateral.

#### `collateralContainsNonAdaAssets`

- **Rule:** ``CollateralRule``
- **Field path:** `transaction_body.collateral[n]`
- **Cause:** A collateral input contains native tokens and there is no collateral return to capture the change.
- **Fix:** Either use ADA-only UTxOs for collateral, or add a `collateralReturn` output that returns the native tokens to a wallet address.

#### `collateralUnnecessary` *(warning)*

- **Rule:** ``CollateralRule``
- **Field path:** `transaction_body.collateral`
- **Cause:** Collateral inputs are declared but no redeemers are present — collateral is not needed.
- **Fix:** Remove the collateral field if this transaction does not execute scripts.

#### `collateralReturnTooSmall`

- **Rule:** ``CollateralRule``
- **Field path:** `transaction_body.collateral_return`
- **Cause:** The collateral return output is below the minimum ADA (minUTxO) requirement.
- **Fix:** Increase the ADA in the collateral return output to meet the minimum.

#### `cannotCheckCollateral` *(warning)*

- **Rule:** ``CollateralRule``
- **Field path:** `transaction_body.collateral`
- **Cause:** Net collateral was not checked, because a collateral input could not be resolved.
- **Fix:** Resolve every collateral input.

#### `totalCollateralNotDeclared` *(warning)*

- **Rule:** ``CollateralRule``
- **Field path:** `transaction_body.total_collateral`
- **Cause:** There is a collateral return but no `total_collateral`.
- **Fix:** Declare `total_collateral`, so that a wallet can show what is at stake.

#### `collateralUsesRewardAddress` *(warning)*

- **Rule:** ``CollateralRule``
- **Field path:** `transaction_body.collateral[n]`
- **Cause:** A collateral input is at a reward address.
- **Fix:** Use an output at a payment address.

---

### Script Integrity Errors

#### `scriptDataHashMismatch`

- **Rule:** ``ScriptIntegrityRule``
- **Field path:** `transaction_body.script_data_hash`
- **Cause:** The `script_data_hash` field does not match `Blake2b256(redeemers_cbor ‖ datums_cbor ‖ language_views_cbor)` as computed from the witness set and current cost models.
- **Fix:** Regenerate the script data hash after any change to redeemers, datums, or cost models. Most transaction builders do this automatically.
- **Note:** Only reported when every spending input resolved. See ``ValidationError/Kind/cannotCheckScriptDataHash`` for why.

#### `cannotCheckScriptDataHash` *(warning)*

- **Rule:** ``ScriptIntegrityRule``
- **Field path:** `transaction_body.script_data_hash`
- **Cause:** A spending input could not be resolved, so its script hash is unknown and a reference script satisfying it cannot be matched to it. The language views are then incomplete and the recomputed hash is meaningless — reporting a mismatch from it would accuse a correct transaction. The rule first retries counting every Plutus reference script the transaction carries, and only reports this if that still disagrees.
- **Fix:** Resolve the inputs against a chain context that still has them. `cardano-cli` and Ogmios return only unspent UTxOs, so a transaction whose inputs are already spent needs Blockfrost or Koios. **The declared hash has not been shown to be wrong.**

---

### Validity Interval Errors

#### `outsideValidityInterval`

- **Rule:** ``ValidityIntervalRule``
- **Field path:** `transaction_body.ttl` / `transaction_body.validity_start`
- **Cause:** `currentSlot` falls outside `[validityStart, ttl)`. Either the transaction has expired or its validity start has not yet been reached.
- **Fix:** Resubmit with an updated TTL, or wait until the validity start is reached.

#### `outsideForecast`

- **Rule:** ``ValidityIntervalRule``
- **Field path:** `transaction_body.ttl`
- **Cause:** The transaction runs a Plutus script and its TTL is at or past the ledger's forecast horizon: the first epoch boundary at least `3k/f` slots after the last block. A script sees the TTL as a time, and the ledger does not say when a slot past the horizon is. A node refuses the transaction with `TimeTranslationPastHorizon`, before it runs any script. On mainnet the horizon is 1.5 to 6.5 days ahead. An Alonzo transaction has no such limit, nor has one without Plutus scripts.
- **Fix:** Rebuild with a TTL before the slot the message names.

#### `cannotCheckForecast` *(warning)*

- **Rule:** ``ValidityIntervalRule``
- **Field path:** `transaction_body.ttl`
- **Cause:** The transaction runs a Plutus script and has a TTL, and ``ValidationContext/forecast`` is not known. Only mainnet's is known without being given.
- **Fix:** Give the context ``ForecastParameters/preprod``, ``ForecastParameters/preview`` or the chain's own, or build it with ``ValidationContext/from(transaction:chainContext:)``.

---

### Witness Errors

#### `missingRequiredSigner`

- **Rule:** ``RequiredSignersRule``, ``SignatureRule``
- **Field path:** `transaction_body.required_signers[n]` or `transaction_witness_set.vkeyWitnesses`
- **Cause:** A key hash listed in `required_signers`, or required to authorise a spending input or withdrawal, has no matching vkey witness in the witness set.
- **Fix:** Sign the transaction with the corresponding private key.

#### `missingScript`

- **Rule:** ``WitnessRule``
- **Field path:** the input, policy, withdrawal, certificate, vote or proposal that needs it
- **Cause:** Something in the transaction needs a script that is not in the witness set, nor on a spending or reference input. A script on a collateral input alone does not count. It is a warning while an input that may carry the script is unresolved.
- **Fix:** Include the script in the witness set, or provide a reference input that carries the script inline.

#### `extraneousScript`

- **Rule:** ``WitnessRule``
- **Field path:** `transaction_witness_set.scripts`
- **Cause:** A script in the witness set is not needed by anything in the transaction, or a spending or reference input already carries it. The ledger refuses both.
- **Fix:** Remove the script.

#### `nativeScriptFailed`

- **Rule:** ``WitnessRule``
- **Field path:** `transaction_body.inputs[n]` or `transaction_body.mint.policy[n]`
- **Cause:** A native script's multisig or timelock evaluation failed against the transaction body and witness set.
- **Fix:** Ensure all required signers are present in the witness set and that the transaction's validity interval satisfies any `invalidBefore` / `invalidHereAfter` timelock bounds.

#### `missingDatum`

- **Rule:** ``WitnessRule``
- **Field path:** `transaction_body.inputs[n]`
- **Cause:** A Plutus-locked input has no datum. PlutusV1 and V2 always need one, inline or in the witness set. PlutusV3 needs one only when the input names it by hash. Datums are matched by the hash of their bytes as written.
- **Fix:** Either attach the datum inline to the UTxO (Babbage/Conway) or include the datum bytes in the witness set.

#### `extraneousDatum`

- **Rule:** ``WitnessRule``
- **Field path:** `transaction_witness_set.plutusData`
- **Cause:** A datum in the witness set is not that of a script-locked input, and no output or reference input names it. The ledger refuses it.
- **Fix:** Remove the datum.

#### `missingRedeemer`

- **Rule:** ``WitnessRule``, ``Phase2Validator``
- **Field path:** `transaction_witness_set.redeemers`
- **Cause:** A Plutus script must run for an input, policy, withdrawal, certificate, vote or proposal, and no redeemer points there. It is a warning while the script was not found and may be a native one.
- **Fix:** Add a redeemer with that tag and index.

#### `extraneousRedeemer`

- **Rule:** ``WitnessRule``, ``Phase2Validator``
- **Field path:** `transaction_witness_set.redeemers`
- **Cause:** A redeemer points at something that runs no Plutus script. The ledger refuses it.
- **Fix:** Remove the redeemer, or correct its tag and index.
- **Note:** Only reported when every spending input resolved.

#### `cannotCheckUnusedWitnesses` *(warning)*

- **Rule:** ``WitnessRule``
- **Field path:** `transaction_witness_set`
- **Cause:** One or more spending inputs could not be resolved, so what the transaction requires is not fully known. The `extraneousScript`, `extraneousDatum` and `extraneousRedeemer` checks all compare what a transaction carries against what it needs, and an unresolved input contributes nothing to the latter — so a script, datum or redeemer that only *that* input justifies would look spare. Those checks are withheld and summarised here instead. Raised only when one of them would otherwise have fired.
- **Fix:** Resolve the inputs against a chain context that still has them. **Nothing has been shown to be unnecessary.**

#### `malformedScript`

- **Rule:** ``ScriptWellFormednessRule``
- **Field path:** `transaction_witness_set` or `transaction_body.outputs[n].script_ref`
- **Cause:** A Plutus script in the witness set or in an output does not decode, or uses what its language does not have at this protocol version.
- **Fix:** Compile the script for the language and protocol version it is used with.

#### `validityFlagMismatch`

- **Rule:** ``ValidityFlagRule`` and ``Phase2Validator``
- **Field path:** `transaction.valid`
- **Cause:** The transaction is marked invalid, but its scripts pass or it has none that could fail.
- **Fix:** Set the flag to true.

#### `cannotCheckValidityFlag` *(warning)*

- **Rule:** ``ValidityFlagRule``
- **Field path:** `transaction.valid`
- **Cause:** The transaction is marked invalid, and whether its scripts fail was not checked.
- **Fix:** Resolve its inputs and run phase 2.

---

### Signature Errors

#### `invalidSignature`

- **Rule:** ``SignatureRule``
- **Field path:** `transaction_witness_set.vkeyWitnesses[n]` or `transaction_witness_set.bootstrapWitness[n]`
- **Cause:** Ed25519 signature verification failed — the signature does not match the transaction body hash for the given vkey.
- **Fix:** Ensure the transaction was signed with the correct private key and the transaction body has not been modified after signing.

#### `missingBootstrapWitness`

- **Rule:** ``SignatureRule``
- **Field path:** `transaction_witness_set.bootstrapWitness`
- **Cause:** A Byron-addressed input or collateral input has no bootstrap witness whose key, chain code and attributes give that address.
- **Fix:** Sign with the Byron key of that input.

#### `extraneousSignature` *(warning)*

- **Rule:** ``SignatureRule``
- **Field path:** `transaction_witness_set.vkeyWitnesses[n]` or `transaction_witness_set.bootstrapWitness`
- **Cause:** A vkey or bootstrap witness is present but not required by any spending input, withdrawal, certificate, minting policy, or `requiredSigners`.
- **Fix:** Remove unreferenced witnesses to reduce transaction size.

#### `missingVKeyWitness`

- **Rule:** ``SignatureRule``
- **Field path:** `transaction_body.inputs[n]`, `.collateral[n]`, `.certificates[n]`, `.withdrawals` or `.voting_procedures`
- **Cause:** A key that must sign has no vkey witness.
- **Fix:** Sign the transaction with that key.

#### `malformedRewardAccount`

- **Rule:** ``SignatureRule`` and ``GovernanceProposalRule``
- **Field path:** `transaction_body.withdrawals` or the proposal's account`
- **Cause:** What is named as a reward account is not one: the wrong length or the wrong kind of address.
- **Fix:** Use the 29 bytes of a stake address.

---

### Output Value Errors

#### `outputTooSmall`

- **Rule:** ``OutputValueRule``
- **Field path:** `transaction_body.outputs[n]`
- **Cause:** The ada of an output, or of the collateral return, is below `utxoCostPerByte × (160 + serialized_output_size)`.
- **Fix:** Increase the output's ADA to meet the minimum. This threshold rises with the size of the output.

#### `outputValueTooBig`

- **Rule:** ``OutputValueRule``
- **Field path:** `transaction_body.outputs[n]`
- **Cause:** The serialised value of an output exceeds `maxValueSize` bytes (typically 5000 bytes).
- **Fix:** Reduce the number of distinct native token policies or asset names in the output.

#### `byronAddressAttributesTooBig`

- **Rule:** ``OutputValueRule``
- **Field path:** `transaction_body.outputs[n].address` or `transaction_body.collateral_return.address`
- **Cause:** A Byron address has more than 64 bytes of attributes.
- **Fix:** Pay to another address of the recipient.

---

### Network Errors

#### `networkIdMismatch`

- **Rule:** ``NetworkIdRule``
- **Field path:** `transaction_body.outputs[n].address`, `.collateral_return.address`, `.withdrawals`, `.certificates[n]` or `.network_id`
- **Cause:** An address, a withdrawal, a pool's reward account or the `network_id` field is of another network than the one in the context.
- **Fix:** Ensure all addresses are generated for the correct network (mainnet vs. testnet).

---

### Registration Errors

#### `stakeAlreadyRegistered`

- **Rule:** ``RegistrationRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** A `stakeRegistration` or `register` certificate was submitted for a stake key that is already registered on-chain.
- **Fix:** Remove the duplicate registration, or deregister the key first.

#### `stakeNotRegistered`

- **Rule:** ``RegistrationRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** A deregistration or delegation certificate references a stake key that is not registered.
- **Fix:** Register the stake key before delegating or deregistering.

#### `stakeNonZeroAccountBalance`

- **Rule:** ``RegistrationRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** A stake key deregistration was attempted but the reward account has a non-zero balance.
- **Fix:** Withdraw all rewards before deregistering the stake key.

#### `stakePoolNotRegistered`

- **Rule:** ``RegistrationRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** A delegation or pool retirement certificate references a pool that is not registered.
- **Fix:** Ensure the pool is registered before delegating to it or retiring it.

#### `stakePoolCostTooLow`

- **Rule:** ``RegistrationRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** The pool's declared operating cost is below `minPoolCost`.
- **Fix:** Set the pool cost to at least `minPoolCost` lovelace.

#### `wrongRetirementEpoch`

- **Rule:** ``RegistrationRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** The pool retirement epoch is outside `[currentEpoch + 1, currentEpoch + poolRetireMaxEpoch]`.
- **Fix:** Set the retirement epoch within the valid range.

#### `committeeIsUnknown`

- **Rule:** ``RegistrationRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** An `authCommitteeHot` or `resignCommitteeCold` certificate references a cold credential that is not known to the ledger.
- **Fix:** Verify the committee cold credential is correct.

#### `committeeHasPreviouslyResigned`

- **Rule:** ``RegistrationRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** A certificate authorizes a hot key for, or resigns, a committee member who has already resigned.
- **Fix:** A resigned member cannot authorize a new hot key. Coordinate with the committee governance process.

#### `poolAlreadyRegistered` *(warning)*

- **Rule:** ``RegistrationRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** A `poolRegistration` certificate was submitted for a pool that is already registered. This is a pool update, not an error.
- **Fix:** This is advisory. No action required if you intend to update pool parameters.

#### `drepAlreadyRegistered`

- **Rule:** ``RegistrationRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** A `registerDRep` certificate names a DRep that is already registered. The ledger refuses it.
- **Fix:** Remove the certificate; use `updateDRep` to change the metadata.

#### `drepNotRegistered`

- **Rule:** ``RegistrationRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** A certificate deregisters, updates or delegates to a DRep that is not registered. For a delegation at protocol version 9 it is a warning, as the ledger then allowed it.
- **Fix:** Verify the DRep credential or register the DRep first.

#### `committeeAlreadyAuthorized` *(warning)*

- **Rule:** ``RegistrationRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** An `authCommitteeHot` certificate targets a committee member who already has an authorized hot credential.
- **Fix:** This is advisory. The new authorization will replace the existing one.

#### `duplicateRegistrationInTx`

- **Rule:** ``RegistrationRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** The same stake credential or DRep is registered twice in the transaction, with no deregistration between. For a pool it is a warning, as the second replaces the first.
- **Fix:** Remove the duplicate certificate.

#### `duplicateCommitteeColdResignationInTx`

- **Rule:** ``RegistrationRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** The same committee cold credential resigns twice in the transaction. The ledger refuses the second.
- **Fix:** Remove the duplicate resignation certificate.

#### `duplicateCommitteeHotRegistrationInTx` *(warning)*

- **Rule:** ``RegistrationRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** The same committee cold credential is authorized in more than one `authCommitteeHot` certificate within the transaction.
- **Fix:** Remove the duplicate authorization certificate.

#### `poolMetadataHashTooBig`

- **Rule:** ``RegistrationRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** The hash of a pool's metadata is longer than 32 bytes.
- **Fix:** Use the Blake2b-256 hash of the metadata file.

#### `vrfKeyAlreadyRegistered`

- **Rule:** ``RegistrationRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** Another pool uses the VRF key (protocol version 11 on).
- **Fix:** Make a new VRF key for this pool.

#### `cannotCheckCertificate` *(warning)*

- **Rule:** ``RegistrationRule``
- **Field path:** `transaction_body.certificates[n]`
- **Cause:** The chain state that a certificate depends on is not in the context.
- **Fix:** Supply it. The message says what is missing.

---

### Governance Proposal Errors (Conway)

#### `proposalProcedureNetworkIdMismatch`

- **Rule:** ``GovernanceProposalRule``
- **Field path:** `transaction_body.proposal_procedures[n].reward_account`
- **Cause:** The proposal's reward account uses a different network than the transaction's target network.
- **Fix:** Use a reward address encoded for the correct network.

#### `proposalReturnAccountDoesNotExist`

- **Rule:** ``GovernanceProposalRule``
- **Field path:** `transaction_body.proposal_procedures[n].reward_account`
- **Cause:** The proposal's return account is not registered in the ledger.
- **Fix:** Register the stake key that corresponds to the return address before submitting the proposal.

#### `invalidPrevGovActionId`

- **Rule:** ``GovernanceProposalRule``
- **Field path:** `transaction_body.proposal_procedures[n].gov_action`
- **Cause:** The previous action named is not the last one enacted of that purpose, nor a proposal of it that is still open.
- **Fix:** Name the last enacted action of the same purpose, or none if there is none.

#### `zeroTreasuryWithdrawals`

- **Rule:** ``GovernanceProposalRule``
- **Field path:** `transaction_body.proposal_procedures[n].gov_action.withdrawals`
- **Cause:** A `TreasuryWithdrawalsAction` proposal specifies withdrawal amounts that sum to zero.
- **Fix:** Include at least one non-zero treasury withdrawal amount.

#### `treasuryWithdrawalsNetworkIdMismatch`

- **Rule:** ``GovernanceProposalRule``
- **Field path:** `transaction_body.proposal_procedures[n].gov_action.withdrawals`
- **Cause:** A treasury withdrawal recipient address uses a different network than the transaction's target network.
- **Fix:** Use a recipient reward address for the correct network.

#### `treasuryWithdrawalReturnAccountDoesNotExist`

- **Rule:** ``GovernanceProposalRule``
- **Field path:** `transaction_body.proposal_procedures[n].gov_action.withdrawals`
- **Cause:** A treasury withdrawal recipient account does not exist in the ledger.
- **Fix:** Register the stake key for each withdrawal recipient before proposing.

#### `conflictingCommitteeUpdate`

- **Rule:** ``GovernanceProposalRule``
- **Field path:** `transaction_body.proposal_procedures[n].gov_action`
- **Cause:** An `UpdateCommittee` action includes the same committee cold credential in both the add set (with expiry epoch) and the remove set.
- **Fix:** A credential cannot be added and removed in the same action. Remove it from one of the sets.

#### `expirationEpochTooSmall`

- **Rule:** ``GovernanceProposalRule``
- **Field path:** `transaction_body.proposal_procedures[n].gov_action`
- **Cause:** A committee member's expiration epoch in an `UpdateCommittee` action is not strictly greater than the current epoch.
- **Fix:** Set the expiration epoch to a value after the current epoch.

#### `malformedProposal`

- **Rule:** ``GovernanceProposalRule``
- **Field path:** `transaction_body.proposal_procedures[n].gov_action`
- **Cause:** The action's contents are not allowed, such as a parameter update that is empty or sets a parameter to zero.
- **Fix:** Correct the part the message names.

#### `disallowedProposal`

- **Rule:** ``GovernanceProposalRule``
- **Field path:** `transaction_body.proposal_procedures[n].gov_action`
- **Cause:** The bootstrap phase (protocol version 9) has no such action.
- **Fix:** Wait for the end of the bootstrap phase.

#### `proposalCantFollow`

- **Rule:** ``GovernanceProposalRule``
- **Field path:** `transaction_body.proposal_procedures[n].gov_action`
- **Cause:** A hard fork's protocol version cannot follow the version before it.
- **Fix:** Raise the major version by one with minor 0, or the minor version by one.

#### `invalidConstitutionPolicyHash`

- **Rule:** ``GovernanceProposalRule``
- **Field path:** `transaction_body.proposal_procedures[n].gov_action.policy_hash`
- **Cause:** The guardrails script named is not the constitution's, or two proposals name different ones.
- **Fix:** Name the script of the current constitution, or none if it has none.

#### `cannotCheckProposal` *(warning)*

- **Rule:** ``GovernanceProposalRule``
- **Field path:** `transaction_body.proposal_procedures[n]`
- **Cause:** The chain state that a proposal depends on is not in the context.
- **Fix:** Supply it. The message says what is missing.

---

### Voting Errors (Conway)

#### `govActionsDoNotExist`

- **Rule:** ``VotingRule``
- **Field path:** `transaction_body.voting_procedures[txId#index]`
- **Cause:** A vote references a governance action ID that does not exist in the ledger.
- **Fix:** Verify the governance action ID is correct.

#### `votingOnExpiredGovAction`

- **Rule:** ``VotingRule``
- **Field path:** `transaction_body.voting_procedures[txId#index]`
- **Cause:** The last epoch in which the governance action takes votes is over, or it was enacted or removed.
- **Fix:** Remove the vote for the inactive action.

#### `disallowedVoter`

- **Rule:** ``VotingRule``
- **Field path:** `transaction_body.voting_procedures[txId#index]`
- **Cause:** The voter type (constitutional committee, DRep, or SPO) is not permitted to vote on the referenced action type per the CIP-1694 permission matrix.

  | Action Type | CC | DRep | SPO |
  |---|---|---|---|
  | `NoConfidence` | ✗ | ✓ | ✓ |
  | `UpdateCommittee` | ✗ | ✓ | ✓ |
  | `NewConstitution` | ✓ | ✓ | ✗ |
  | `HardForkInitiation` | ✓ | ✓ | ✓ |
  | `ParameterChange` | ✓ | ✓ | only if it changes a security parameter |
  | `TreasuryWithdrawals` | ✓ | ✓ | ✗ |
  | `InfoAction` | ✓ | ✓ | ✓ |

  In the bootstrap phase (protocol version 9) DReps vote on `InfoAction` only.

- **Fix:** Remove the vote or ensure the voter type matches the CIP-1694 matrix.

#### `voterDoesNotExist`

- **Rule:** ``VotingRule``
- **Field path:** `transaction_body.voting_procedures[txId#index]`
- **Cause:** The voter (constitutional committee hot key, DRep, or stake pool) is not registered in the ledger.
- **Fix:** Ensure the voter is registered before casting a vote.

#### `unelectedCommitteeVoter`

- **Rule:** ``VotingRule``
- **Field path:** `transaction_body.voting_procedures[txId#index]`
- **Cause:** A committee voter's hot key is not of an elected member (protocol version 11 on).
- **Fix:** Vote with the hot key of an elected member.

#### `cannotCheckVote` *(warning)*

- **Rule:** ``VotingRule``
- **Field path:** `transaction_body.voting_procedures[txId#index]`
- **Cause:** The action or voter is not in the context.
- **Fix:** Supply it. The message says what is missing.

### Chain Data

#### `chainLookupFailed` *(warning)*

- **Rule:** ``ChainLookupRule``
- **Field path:** `context`
- **Cause:** A look at the chain failed, and what depends on it was not checked.
- **Fix:** Try again, or use another backend. The message has the backend's error.

---

## Phase-2 Errors

Phase-2 errors are produced by ``Phase2Validator`` when Plutus scripts are executed via the CEK machine.

#### `plutusScriptFailed`

- **Field path:** `transaction_witness_set.redeemers[n]`
- **Cause:** A Plutus script evaluated to `Error`. The script's own logic rejected the transaction.
- **Fix:** Debug the script with the redeemer and datum that caused the failure.

#### `executionBudgetExceeded`

- **Field path:** `transaction_witness_set.redeemers[n]`
- **Cause:** The script consumed more execution units (CPU steps or memory) than the budget declared in its redeemer.
- **Fix:** Increase the execution units in the redeemer, or optimise the script.

#### `excessiveExecutionUnits` *(warning)*

- **Field path:** `transaction_witness_set.redeemers[n]`
- **Cause:** The declared execution units are significantly higher than the units actually consumed by the script. The transaction will be accepted but you are over-estimating.
- **Fix:** Lower the declared execution units closer to the calculated cost.

#### `scriptsNotEvaluated`

- **Rule:** ``Phase2Validator``
- **Field path:** `transaction_witness_set.redeemers[n]`
- **Cause:** A script was not run: chain data is missing or its lookup failed, or the transaction is over the maximum size. Nothing says that the script passes.
- **Fix:** Supply what the message names.

---

## Generic / Parse Errors

#### `malformedCBOR`

- **Field path:** `transaction`
- **Cause:** The input hex could not be decoded as valid CBOR, or the decoded CBOR does not conform to the Cardano transaction structure.
- **Fix:** Verify that the CBOR hex is complete and correctly encoded.

#### `undecodableInEra`

- **Rule:** ``TxValidator``
- **Field path:** `transaction`
- **Cause:** The ledger of the era asked for cannot read the transaction, though that of another era can.
- **Fix:** Validate under an era in `possibleEras`, or build the transaction again. The message says what is refused.

#### `unknown`

- **Field path:** varies
- **Cause:** Catch-all for errors that do not fit a more specific category, including errors thrown by custom rules or unexpected internal failures.
- **Fix:** Inspect the `message` field for details.
