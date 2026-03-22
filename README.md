# Underwrite

Insurance claim settlement escrow on the Stacks blockchain. Underwrite manages the full lifecycle of insurance claims — from policy issuance and claim filing through adjuster review, fraud-flag holds, multi-party beneficiary splits, and final STX payout execution.

---

## Table of Contents

- [Overview](#overview)
- [Features](#features)
- [Architecture](#architecture)
- [Claim Lifecycle](#claim-lifecycle)
- [Contract Functions](#contract-functions)
  - [Adjuster Management](#adjuster-management)
  - [Policy Management](#policy-management)
  - [Claim Filing](#claim-filing)
  - [Adjuster Actions](#adjuster-actions)
  - [Payout Execution](#payout-execution)
  - [Beneficiary Management](#beneficiary-management)
  - [Read-Only Functions](#read-only-functions)
- [Error Reference](#error-reference)
- [Status Reference](#status-reference)
- [Installation](#installation)
- [Deployment](#deployment)
- [Usage Examples](#usage-examples)
- [Security Considerations](#security-considerations)

---

## Overview

Underwrite is a Clarity smart contract deployed on the Stacks blockchain that acts as a trustless escrow layer for insurance claim settlements. The contract owner (insurer) creates policies and manages a registry of approved adjusters. Policyholders file claims with beneficiary payout splits defined at filing time. Adjusters review claims, deposit the approved payout into escrow, and trigger or allow execution of funds distribution. Suspected fraudulent claims can be placed under a timed block-height hold before being cleared for re-review or permanently closed.

All payouts are denominated in uSTX (micro-STX, the native token of the Stacks blockchain).

---

## Features

- **Adjuster registry** — the contract owner maintains an allow-list of active adjusters who are the only principals authorized to approve, reject, or flag claims
- **Policy management** — policies are issued per policyholder with a configurable coverage limit and optional block-height expiry
- **Multi-party beneficiary splits** — up to five beneficiaries per claim, with payout shares expressed in basis points that must sum to exactly 10,000 (100%)
- **Escrow-backed payouts** — upon approval the adjuster transfers the approved amount into the contract as escrow; funds are held until payout execution
- **Fraud-flag holds** — any active adjuster can flag a suspicious claim with a reason string and a timed hold measured in blocks; the hold must expire before the flag can be cleared
- **Re-entrancy protection** — escrow balance is zeroed before beneficiary transfers are dispatched
- **Transparent audit trail** — every claim records who filed it, who acted on it, at which block height each state transition occurred, and any fraud-flag metadata
- **Claimant self-service payout** — once a claim is approved the claimant (as well as the owner or any active adjuster) may trigger payout execution without further adjuster involvement

---

## Architecture

```
CONTRACT-OWNER (Insurer)
    |
    |-- manages --> Adjuster Registry
    |-- creates --> Policies
    |
Adjuster
    |-- approves / rejects / flags --> Claims
    |-- deposits approved amount --> Escrow
    |
Policyholder
    |-- files --> Claims (with beneficiary list + basis-point shares)
    |-- updates beneficiaries (while PENDING)
    |-- triggers --> execute-payout (once APPROVED)
    |
Contract (as-contract)
    |-- holds --> Escrow (uSTX)
    |-- distributes --> Beneficiaries on payout
```

**Key data stores:**

| Map / Var | Purpose |
|---|---|
| `adjusters` | Active/inactive adjuster registry |
| `policies` | Policy terms per policy-id |
| `holder-policy` | Latest policy-id for each policyholder principal |
| `claims` | Full claim record including status and fraud metadata |
| `claim-beneficiaries` | Per-claim, per-index beneficiary address and share |
| `claim-beneficiary-count` | Number of active beneficiaries for a claim |
| `claim-escrow` | uSTX balance held per claim |
| `policy-claims` / `policy-claim-count` | Indexed list of claim-ids associated with each policy |
| `next-policy-id` / `next-claim-id` | Auto-incrementing ID counters |
| `total-escrowed` | Running total of all uSTX currently in escrow |

---

## Claim Lifecycle

```
                    file-claim
                        |
                        v
                    PENDING
                   /       \
         approve-claim   reject-claim
               |               |
           APPROVED         REJECTED
               |
        execute-payout
               |
             PAID

    (from PENDING, APPROVED, or FLAGGED)
                |
           flag-claim
                |
            FLAGGED
           /       \
     clear-flag   close-flagged-claim
          |               |
       PENDING           CLOSED
```

A claim may be flagged from any open state (PENDING, APPROVED, or FLAGGED). Clearing a flag returns the claim to PENDING for normal adjuster review. Closing a flagged claim is permanent and returns any escrowed funds to the contract owner.

---

## Contract Functions

### Adjuster Management

All adjuster management functions are restricted to the contract owner.

---

#### `add-adjuster`

```clarity
(define-public (add-adjuster (adjuster principal)) (response bool uint))
```

Registers a new adjuster in the active adjuster registry.

| Parameter | Type | Description |
|---|---|---|
| `adjuster` | `principal` | Stacks address of the adjuster to register |

**Authorization:** Contract owner only.

**Errors:** `ERR-NOT-AUTHORIZED` (u100), `ERR-ADJUSTER-EXISTS` (u113)

**Returns:** `(ok true)` on success.

---

#### `deactivate-adjuster`

```clarity
(define-public (deactivate-adjuster (adjuster principal)) (response bool uint))
```

Marks an existing adjuster as inactive. The adjuster record is retained for historical reference but the principal can no longer approve, reject, or flag claims.

| Parameter | Type | Description |
|---|---|---|
| `adjuster` | `principal` | Stacks address of the adjuster to deactivate |

**Authorization:** Contract owner only.

**Errors:** `ERR-NOT-AUTHORIZED` (u100), `ERR-ADJUSTER-NOT-FOUND` (u114)

**Returns:** `(ok true)` on success.

---

#### `reactivate-adjuster`

```clarity
(define-public (reactivate-adjuster (adjuster principal)) (response bool uint))
```

Restores an inactive adjuster to active status.

| Parameter | Type | Description |
|---|---|---|
| `adjuster` | `principal` | Stacks address of the adjuster to reactivate |

**Authorization:** Contract owner only.

**Errors:** `ERR-NOT-AUTHORIZED` (u100), `ERR-ADJUSTER-NOT-FOUND` (u114)

**Returns:** `(ok true)` on success.

---

### Policy Management

---

#### `create-policy`

```clarity
(define-public (create-policy
    (policyholder   principal)
    (coverage-limit uint)
    (expires-at     uint))
  (response uint uint))
```

Creates a new insurance policy and assigns it to the given policyholder. Each policyholder may hold only one policy at a time. Returns the new policy-id.

| Parameter | Type | Description |
|---|---|---|
| `policyholder` | `principal` | Address of the insured party |
| `coverage-limit` | `uint` | Maximum payout in uSTX |
| `expires-at` | `uint` | Block height after which the policy is expired; pass `u0` for no expiry |

**Authorization:** Contract owner only.

**Errors:** `ERR-NOT-AUTHORIZED` (u100), `ERR-INVALID-AMOUNT` (u105), `ERR-POLICY-EXISTS` (u115)

**Returns:** `(ok policy-id)` — the assigned policy identifier.

---

#### `record-premium`

```clarity
(define-public (record-premium (policy-id uint) (amount uint)) (response bool uint))
```

Increments the `premium-paid` field on a policy for record-keeping purposes. This function does not transfer STX; it is informational only and intended for off-chain premium accounting.

| Parameter | Type | Description |
|---|---|---|
| `policy-id` | `uint` | Target policy |
| `amount` | `uint` | Premium amount in uSTX to record |

**Authorization:** Contract owner only.

**Errors:** `ERR-NOT-AUTHORIZED` (u100), `ERR-INVALID-AMOUNT` (u105), `ERR-POLICY-NOT-FOUND` (u101)

**Returns:** `(ok true)` on success.

---

#### `deactivate-policy`

```clarity
(define-public (deactivate-policy (policy-id uint)) (response bool uint))
```

Sets a policy to inactive. Inactive policies cannot be used to file new claims.

| Parameter | Type | Description |
|---|---|---|
| `policy-id` | `uint` | Target policy |

**Authorization:** Contract owner only.

**Errors:** `ERR-NOT-AUTHORIZED` (u100), `ERR-POLICY-NOT-FOUND` (u101)

**Returns:** `(ok true)` on success.

---

### Claim Filing

---

#### `file-claim`

```clarity
(define-public (file-claim
    (policy-id         uint)
    (amount-requested  uint)
    (beneficiaries     (list 5 principal))
    (shares-bps        (list 5 uint)))
  (response uint uint))
```

Allows a policyholder to file a claim against their active policy. The claimant specifies one to five beneficiary addresses and their corresponding payout shares in basis points. The shares list must align positionally with the beneficiaries list and the shares must sum to exactly `10000` (100%).

| Parameter | Type | Description |
|---|---|---|
| `policy-id` | `uint` | ID of the policy being claimed against |
| `amount-requested` | `uint` | Amount of uSTX requested; must not exceed `coverage-limit` |
| `beneficiaries` | `(list 5 principal)` | Ordered list of payout recipient addresses (1–5 entries) |
| `shares-bps` | `(list 5 uint)` | Basis-point shares corresponding to each beneficiary; must sum to `10000` |

**Authorization:** The `tx-sender` must be the policyholder on record for the given policy.

**Validations:**
- `amount-requested` must be greater than zero and within the coverage limit
- Policy must be active and not expired
- `beneficiaries` and `shares-bps` must have equal length (1–5 entries)
- Share validation (sum = 10000) is enforced at approval time, not filing time

**Errors:** `ERR-INVALID-AMOUNT` (u105), `ERR-INVALID-SPLIT` (u111), `ERR-TOO-MANY-BENEFICIARIES` (u112), `ERR-POLICY-NOT-FOUND` (u101), `ERR-NOT-AUTHORIZED` (u100), `ERR-POLICY-INACTIVE` (u103)

**Returns:** `(ok claim-id)` — the assigned claim identifier.

---

### Adjuster Actions

---

#### `approve-claim`

```clarity
(define-public (approve-claim (claim-id uint) (amount-approved uint)) (response bool uint))
```

Approves a pending claim and immediately deposits the approved payout amount into escrow. The adjuster must send the exact `amount-approved` in uSTX as part of this transaction. Beneficiary basis-point shares are validated to sum to `10000` before approval proceeds.

| Parameter | Type | Description |
|---|---|---|
| `claim-id` | `uint` | Claim to approve |
| `amount-approved` | `uint` | Payout amount in uSTX; must not exceed the policy coverage limit |

**Authorization:** Active adjuster only.

**Errors:** `ERR-NOT-AUTHORIZED` (u100), `ERR-CLAIM-NOT-FOUND` (u102), `ERR-CLAIM-NOT-PENDING` (u106), `ERR-INVALID-AMOUNT` (u105), `ERR-POLICY-NOT-FOUND` (u101), `ERR-INVALID-SPLIT` (u111)

**Returns:** `(ok true)` on success.

**Note:** The calling adjuster must have a sufficient uSTX balance to cover `amount-approved`. The STX is transferred from the adjuster to the contract at this point.

---

#### `reject-claim`

```clarity
(define-public (reject-claim (claim-id uint)) (response bool uint))
```

Rejects a pending claim. No funds are moved. The claim transitions to REJECTED status and cannot be reopened.

| Parameter | Type | Description |
|---|---|---|
| `claim-id` | `uint` | Claim to reject |

**Authorization:** Active adjuster only.

**Errors:** `ERR-NOT-AUTHORIZED` (u100), `ERR-CLAIM-NOT-FOUND` (u102), `ERR-CLAIM-NOT-PENDING` (u106)

**Returns:** `(ok true)` on success.

---

#### `flag-claim`

```clarity
(define-public (flag-claim
    (claim-id      uint)
    (reason        (string-ascii 256))
    (hold-duration uint))
  (response bool uint))
```

Places a fraud-flag hold on a claim. The claim must be in an open state (PENDING, APPROVED, or FLAGGED). The hold lasts for `hold-duration` blocks from the current block height. No further adjuster action can be taken on the claim until the hold is cleared or the claim is permanently closed.

| Parameter | Type | Description |
|---|---|---|
| `claim-id` | `uint` | Claim to flag |
| `reason` | `(string-ascii 256)` | Human-readable explanation for the flag |
| `hold-duration` | `uint` | Number of blocks the hold remains active |

**Authorization:** Active adjuster only.

**Errors:** `ERR-NOT-AUTHORIZED` (u100), `ERR-CLAIM-NOT-FOUND` (u102), `ERR-CLAIM-CLOSED` (u119), `ERR-INVALID-AMOUNT` (u105)

**Returns:** `(ok true)` on success.

---

#### `clear-flag`

```clarity
(define-public (clear-flag (claim-id uint)) (response bool uint))
```

Clears a fraud flag after its hold period has expired and returns the claim to PENDING status for re-review. The hold expiry is checked against the current `stacks-block-height`; calling before expiry will fail.

| Parameter | Type | Description |
|---|---|---|
| `claim-id` | `uint` | Flagged claim to clear |

**Authorization:** Contract owner or any active adjuster.

**Errors:** `ERR-NOT-AUTHORIZED` (u100), `ERR-CLAIM-NOT-FOUND` (u102), `ERR-HOLD-NOT-ACTIVE` (u117), `ERR-HOLD-ACTIVE` (u116)

**Returns:** `(ok true)` on success.

---

#### `close-flagged-claim`

```clarity
(define-public (close-flagged-claim (claim-id uint)) (response bool uint))
```

Permanently closes a flagged claim as confirmed fraud. Any STX currently held in escrow for the claim is returned to the contract owner. The claim transitions to CLOSED status and cannot be reopened or paid out.

| Parameter | Type | Description |
|---|---|---|
| `claim-id` | `uint` | Flagged claim to close permanently |

**Authorization:** Contract owner only.

**Errors:** `ERR-NOT-AUTHORIZED` (u100), `ERR-CLAIM-NOT-FOUND` (u102), `ERR-HOLD-NOT-ACTIVE` (u117)

**Returns:** `(ok true)` on success.

---

### Payout Execution

---

#### `execute-payout`

```clarity
(define-public (execute-payout (claim-id uint)) (response uint uint))
```

Distributes the escrowed payout to all registered beneficiaries according to their basis-point shares. The escrow balance is zeroed before any transfers are dispatched to guard against re-entrancy. The claim transitions to PAID status upon success.

| Parameter | Type | Description |
|---|---|---|
| `claim-id` | `uint` | Approved claim to pay out |

**Authorization:** The claimant, the contract owner, or any active adjuster.

**Errors:** `ERR-CLAIM-NOT-FOUND` (u102), `ERR-CLAIM-NOT-APPROVED` (u108), `ERR-NOT-AUTHORIZED` (u100), `ERR-INSUFFICIENT-ESCROW` (u110), `ERR-TRANSFER-FAILED` (u120)

**Returns:** `(ok payout-amount)` — the total uSTX distributed.

---

### Beneficiary Management

---

#### `update-beneficiaries`

```clarity
(define-public (update-beneficiaries
    (claim-id      uint)
    (beneficiaries (list 5 principal))
    (shares-bps    (list 5 uint)))
  (response bool uint))
```

Replaces the beneficiary list and shares for a claim that is still in PENDING status. All existing beneficiary entries for the claim are deleted and replaced with the new list. Useful if the claimant needs to adjust split percentages or recipients before adjuster review.

| Parameter | Type | Description |
|---|---|---|
| `claim-id` | `uint` | Pending claim to update |
| `beneficiaries` | `(list 5 principal)` | New ordered list of beneficiary addresses (1–5 entries) |
| `shares-bps` | `(list 5 uint)` | New basis-point shares; must sum to `10000` at approval time |

**Authorization:** The claimant on record for the given claim only.

**Errors:** `ERR-NOT-AUTHORIZED` (u100), `ERR-CLAIM-NOT-FOUND` (u102), `ERR-CLAIM-NOT-PENDING` (u106), `ERR-INVALID-SPLIT` (u111), `ERR-TOO-MANY-BENEFICIARIES` (u112)

**Returns:** `(ok true)` on success.

---

### Read-Only Functions

All read-only functions can be called by any principal at no cost.

---

#### `get-policy`

```clarity
(define-read-only (get-policy (policy-id uint))
  (optional {policyholder, coverage-limit, premium-paid, active, created-at, expires-at}))
```

Returns the full policy record for the given policy-id, or `none` if not found.

---

#### `get-holder-policy`

```clarity
(define-read-only (get-holder-policy (holder principal))
  (optional {policy-id}))
```

Returns the policy-id associated with a given policyholder address, or `none` if no policy has been created for them.

---

#### `get-claim`

```clarity
(define-read-only (get-claim (claim-id uint))
  (optional { ... all claim fields ... }))
```

Returns the full raw claim record for the given claim-id, or `none` if not found.

---

#### `get-claim-summary`

```clarity
(define-read-only (get-claim-summary (claim-id uint))
  (optional {claim-id, policy-id, claimant, amount-requested, amount-approved,
             escrow-balance, status, filed-at, resolved-at,
             is-flagged, flag-held-until, fraud-flag-reason}))
```

Returns a condensed summary of a claim including the live escrow balance and a convenience `is-flagged` boolean field. Returns `none` if the claim-id does not exist.

---

#### `get-claim-escrow`

```clarity
(define-read-only (get-claim-escrow (claim-id uint)) {amount: uint})
```

Returns the current uSTX balance held in escrow for the given claim. Returns `{amount: u0}` if no escrow entry exists.

---

#### `get-claim-beneficiary`

```clarity
(define-read-only (get-claim-beneficiary (claim-id uint) (index uint))
  (optional {beneficiary, share-bps, paid}))
```

Returns the beneficiary record at the given index (0–4) for a claim, including whether that beneficiary slot has already been paid. Returns `none` if the slot is unoccupied.

---

#### `get-claim-beneficiary-count`

```clarity
(define-read-only (get-claim-beneficiary-count (claim-id uint)) {count: uint})
```

Returns the number of registered beneficiaries for a claim. Returns `{count: u0}` if not found.

---

#### `get-adjuster-info`

```clarity
(define-read-only (get-adjuster-info (adjuster principal))
  (optional {active, approved-at, approved-by}))
```

Returns the registry record for an adjuster, including their active status, the block height at which they were approved, and who approved them.

---

#### `is-adjuster-active`

```clarity
(define-read-only (is-adjuster-active (adjuster principal)) bool)
```

Returns `true` if the given principal is a registered and currently active adjuster, `false` otherwise.

---

#### `get-total-escrowed`

```clarity
(define-read-only (get-total-escrowed) uint)
```

Returns the total uSTX currently held in escrow across all active claims.

---

#### `get-next-policy-id`

```clarity
(define-read-only (get-next-policy-id) uint)
```

Returns the next policy-id that will be assigned. Useful for off-chain indexers.

---

#### `get-next-claim-id`

```clarity
(define-read-only (get-next-claim-id) uint)
```

Returns the next claim-id that will be assigned.

---

#### `get-policy-claim-count`

```clarity
(define-read-only (get-policy-claim-count (policy-id uint)) {count: uint})
```

Returns the number of claims ever filed against a given policy.

---

#### `get-policy-claim-at`

```clarity
(define-read-only (get-policy-claim-at (policy-id uint) (index uint))
  (optional {claim-id}))
```

Returns the claim-id at the given index in the policy's ordered claim list.

---

#### `is-hold-active`

```clarity
(define-read-only (is-hold-active (claim-id uint)) bool)
```

Returns `true` if the claim is currently FLAGGED and the block-height hold has not yet expired.

---

## Error Reference

| Constant | Code | Meaning |
|---|---|---|
| `ERR-NOT-AUTHORIZED` | u100 | Caller does not have permission for this action |
| `ERR-POLICY-NOT-FOUND` | u101 | No policy exists for the given policy-id |
| `ERR-CLAIM-NOT-FOUND` | u102 | No claim exists for the given claim-id |
| `ERR-POLICY-INACTIVE` | u103 | Policy is inactive or expired |
| `ERR-CLAIM-ALREADY-EXISTS` | u104 | Reserved for duplicate-claim detection |
| `ERR-INVALID-AMOUNT` | u105 | Amount is zero, negative, or exceeds coverage limit |
| `ERR-CLAIM-NOT-PENDING` | u106 | Action requires the claim to be in PENDING status |
| `ERR-CLAIM-FLAGGED` | u107 | Claim is under a fraud-flag hold |
| `ERR-CLAIM-NOT-APPROVED` | u108 | Payout requires APPROVED status |
| `ERR-ALREADY-PAID` | u109 | Claim has already been paid out |
| `ERR-INSUFFICIENT-ESCROW` | u110 | No escrowed funds available for payout |
| `ERR-INVALID-SPLIT` | u111 | Beneficiary/share list mismatch or shares do not sum to 10000 |
| `ERR-TOO-MANY-BENEFICIARIES` | u112 | More than 5 beneficiaries specified |
| `ERR-ADJUSTER-EXISTS` | u113 | Adjuster is already registered |
| `ERR-ADJUSTER-NOT-FOUND` | u114 | Adjuster is not in the registry |
| `ERR-POLICY-EXISTS` | u115 | Policyholder already has a policy |
| `ERR-HOLD-ACTIVE` | u116 | Fraud hold has not yet expired |
| `ERR-HOLD-NOT-ACTIVE` | u117 | Claim is not currently in FLAGGED status |
| `ERR-ZERO-ADDRESS` | u118 | Reserved for zero-address validation |
| `ERR-CLAIM-CLOSED` | u119 | Claim has been permanently closed |
| `ERR-TRANSFER-FAILED` | u120 | STX transfer failed during payout |

---

## Status Reference

| Constant | Value | Description |
|---|---|---|
| `STATUS-PENDING` | u0 | Claim has been filed and awaits adjuster review |
| `STATUS-APPROVED` | u1 | Claim approved; funds in escrow awaiting payout execution |
| `STATUS-REJECTED` | u2 | Claim rejected by adjuster; no funds disbursed |
| `STATUS-PAID` | u3 | Payout executed; beneficiaries have received funds |
| `STATUS-FLAGGED` | u4 | Claim is under a fraud-flag hold |
| `STATUS-CLOSED` | u5 | Claim permanently closed (confirmed fraud); escrowed funds returned |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0 or later
- [Node.js](https://nodejs.org/) v18 or later (for testing with Vitest)
- A funded Stacks wallet for mainnet or testnet deployment

### Setup

1. Clone the repository:

   ```bash
   git clone https://github.com/your-org/underwrite
   cd underwrite
   ```

2. Install Clarinet (if not already installed):

   ```bash
   brew install clarinet
   ```

   Or via the installer script:

   ```bash
   curl -sL https://sh.rustup.rs | sh   # ensure Rust is available
   cargo install clarinet-cli
   ```

3. Verify the installation:

   ```bash
   clarinet --version
   ```

4. Install JavaScript test dependencies (optional):

   ```bash
   npm install
   ```

### Project Structure

```
underwrite/
  Clarinet.toml          # project configuration
  contracts/
    underwrite.clar      # main contract
  tests/
    underwrite.test.ts   # Clarinet Vitest tests
  settings/
    Devnet.toml          # local devnet configuration
    Testnet.toml         # testnet deployment configuration
    Mainnet.toml         # mainnet deployment configuration
```

### Local Development

Start a local Clarinet console session with the contract deployed:

```bash
clarinet console
```

Run the test suite:

```bash
clarinet test
```

Check the contract for syntax and type errors:

```bash
clarinet check
```

---

## Deployment

### Devnet (Local)

1. Start the Clarinet devnet environment:

   ```bash
   clarinet devnet start
   ```

2. The contract will be automatically deployed to the local chain using the configuration in `settings/Devnet.toml`. The deployer address is set as `CONTRACT-OWNER` at deploy time.

3. Interact via the Clarinet console or Hiro Platform UI at `http://localhost:8080`.

### Testnet

1. Configure your deployer key in `settings/Testnet.toml`:

   ```toml
   [accounts.deployer]
   mnemonic = "your testnet mnemonic here"
   ```

2. Ensure the deployer account has sufficient STX from the [Stacks testnet faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).

3. Deploy with Clarinet:

   ```bash
   clarinet deployments apply --testnet
   ```

4. Note the deployed contract address printed in the output. It will follow the pattern:

   ```
   ST1DEPLOYER...ADDRESS.underwrite
   ```

### Mainnet

1. Configure your deployer key in `settings/Mainnet.toml`.

2. Ensure the deployer account has sufficient STX to cover deployment fees.

3. Review all contract constants — in particular `CONTRACT-OWNER`, `MAX-BENEFICIARIES`, and `BASIS-POINTS` — before deploying to mainnet. These values are immutable after deployment.

4. Deploy:

   ```bash
   clarinet deployments apply --mainnet
   ```

5. Verify the deployment on [Hiro Explorer](https://explorer.hiro.so/).

---

## Usage Examples

The following examples use the Clarinet console syntax. Replace principal literals with real addresses in production.

### Register an adjuster

```clarity
(contract-call? .underwrite add-adjuster 'ST2ADJUSTER...)
```

### Create a policy

```clarity
;; Coverage limit: 1000 STX (1,000,000,000 uSTX), no expiry
(contract-call? .underwrite create-policy 'ST3HOLDER... u1000000000 u0)
```

### File a claim with two beneficiaries

```clarity
;; Beneficiary A receives 70%, beneficiary B receives 30%
(contract-call? .underwrite file-claim
  u1                                  ;; policy-id
  u500000000                          ;; 500 STX requested
  (list 'ST4BENE-A... 'ST5BENE-B...)  ;; beneficiaries
  (list u7000 u3000))                 ;; shares in basis points (7000 + 3000 = 10000)
```

### Approve a claim and fund escrow (adjuster pays 500 STX)

```clarity
(contract-call? .underwrite approve-claim u1 u500000000)
```

### Execute payout

```clarity
(contract-call? .underwrite execute-payout u1)
```

### Flag a claim for fraud with a 144-block hold (~1 day on Stacks)

```clarity
(contract-call? .underwrite flag-claim u2 "Duplicate policy detected" u144)
```

### Clear a fraud flag after hold expires

```clarity
(contract-call? .underwrite clear-flag u2)
```

### Query a claim summary

```clarity
(contract-call? .underwrite get-claim-summary u1)
```

---

## Security Considerations

**Immutable owner.** `CONTRACT-OWNER` is set to `tx-sender` at deploy time and cannot be changed. Ensure the deployer key is secured with hardware or multi-signature custody.

**Adjuster key management.** Adjusters have the authority to move funds into escrow and trigger their release. Compromised adjuster keys should be deactivated immediately using `deactivate-adjuster`.

**Basis-point validation timing.** Share sums are validated at approval time, not at filing time. A claim filed with shares that do not sum to 10000 will fail at the `approve-claim` step. Claimants should verify their splits before filing to avoid delays.

**Escrow funded by adjuster.** The approved payout amount is drawn from the adjuster's STX balance, not from a pooled premium fund. Ensure adjusters maintain adequate liquidity before assigning them to high-value policies.

**Re-entrancy protection.** Escrow is set to zero before beneficiary transfers execute. This prevents re-entrant calls from double-spending escrowed funds.

**One policy per holder.** The `holder-policy` map enforces a single active policy per policyholder address at any time. Issuing a replacement policy requires deactivating the old one first.

**Block-height holds.** Fraud holds are measured in Stacks block heights. Stacks produces approximately one block every 10 minutes, so a hold of `u144` blocks is roughly 24 hours. Plan hold durations accordingly.

**No upgrade mechanism.** This contract has no proxy or upgrade path. Any bug discovered post-deployment requires migrating to a new contract and coordinating the migration of open claims with all parties.