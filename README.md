# WrapYield

High-liquidity AMM pool for wrapped BTC on Stacks. Optimized yield routing for wBTC holders seeking capital-efficient on-chain exposure.

WrapYield implements a constant-product AMM (x * y = k) for the wBTC/STX trading pair. Liquidity providers earn swap fees proportional to their pool share, with accumulated fees distributed as on-chain yield via a per-share accounting model that prevents retroactive reward claims.

---

## Features

- **Constant-product AMM** - Standard x * y = k invariant with configurable swap fees (default 0.30%, max 1.00%)
- **LP token issuance** - SIP-010 fungible token representing proportional pool ownership
- **Yield routing** - Swap fees accumulate per LP share using a scaled precision accumulator; rewards are claimable at any time
- **Protocol fee split** - 10% of each swap fee is routed to a protocol treasury, collectible by the contract owner
- **Slippage protection** - All swap and liquidity calls accept minimum-output parameters that revert on violation
- **Inflation attack prevention** - MINIMUM_LIQUIDITY (1000 units) is permanently locked to the contract on pool initialization
- **Swap history** - Ring buffer storing the last 10 swaps for on-chain analytics
- **Admin controls** - Owner-gated fee adjustment, pause/unpause, protocol fee collection, and emergency withdrawal

---

## Contract Architecture

### Constants

| Name | Value | Description |
|---|---|---|
| `FEE-DENOMINATOR` | 10000 | Basis point denominator |
| `DEFAULT-SWAP-FEE` | 30 | 0.30% default swap fee |
| `PROTOCOL-FEE-SHARE` | 1000 | 10% of swap fee to protocol |
| `MAX-SWAP-FEE` | 100 | 1.00% maximum swap fee |
| `MINIMUM-LIQUIDITY` | 1000 | Permanently locked on first deposit |
| `PRECISION` | 1000000000000 | 1e12 scalar for yield accounting |

### Error Codes

| Code | Constant | Description |
|---|---|---|
| u100 | `ERR-NOT-AUTHORIZED` | Caller is not the contract owner |
| u101 | `ERR-ZERO-AMOUNT` | Input amount is zero |
| u102 | `ERR-INSUFFICIENT-BALANCE` | Caller balance too low |
| u103 | `ERR-INSUFFICIENT-LIQUIDITY` | Pool output would be zero or exceed reserves |
| u104 | `ERR-SLIPPAGE-EXCEEDED` | Output is below the caller-specified minimum |
| u105 | `ERR-POOL-EMPTY` | Pool has no reserves |
| u106 | `ERR-OVERFLOW` | Multiplication overflow detected |
| u107 | `ERR-SAME-BLOCK` | Interaction blocked within same block |
| u108 | `ERR-PAUSED` | Pool is paused |
| u109 | `ERR-INVALID-FEE` | Fee exceeds MAX-SWAP-FEE |
| u110 | `ERR-NO-REWARDS` | No pending rewards to claim |
| u111 | `ERR-BELOW-MINIMUM` | Initial LP mint below minimum liquidity |

---

## Public Functions

### add-liquidity

```
(add-liquidity (wbtc-amount uint) (stx-amount uint) (min-lp-out uint))
```

Deposits wBTC and STX into the pool and mints LP tokens to the caller.

- First call seeds the pool; LP minted is `sqrt(wbtc * stx) - MINIMUM_LIQUIDITY`
- Subsequent calls must match the current reserve ratio; excess input is scaled down automatically
- `min-lp-out` guards against slippage between submission and execution
- Updates the caller's LP position and snapshots current yield accumulators to prevent pre-join reward claims
- Returns `{ lp-minted, wbtc-used, stx-used }`

---

### remove-liquidity

```
(remove-liquidity (lp-amount uint) (min-wbtc-out uint) (min-stx-out uint))
```

Burns LP tokens and returns a proportional share of pool reserves to the caller.

- Automatically calls `claim-yield` before burning to settle any pending rewards
- `min-wbtc-out` and `min-stx-out` guard against slippage
- Returns `{ wbtc-out, stx-out }`

---

### swap-wbtc-for-stx

```
(swap-wbtc-for-stx (wbtc-in uint) (min-stx-out uint))
```

Sells wBTC for STX using the constant-product formula.

- Fee is deducted from `wbtc-in` before computing output
- 90% of fee is distributed to LP yield accumulators; 10% accrues to the protocol treasury
- Swap is recorded in the ring-buffer history
- Returns `{ stx-out, fee-wbtc }`

---

### swap-stx-for-wbtc

```
(swap-stx-for-wbtc (stx-in uint) (min-wbtc-out uint))
```

Sells STX for wBTC using the constant-product formula.

- Fee is deducted from `stx-in` before computing output
- 90% of fee is distributed to LP yield accumulators; 10% accrues to the protocol treasury
- Swap is recorded in the ring-buffer history
- Returns `{ wbtc-out, fee-stx }`

---

### claim-yield

```
(claim-yield)
```

Transfers accumulated swap-fee rewards to the caller based on their LP share.

- Computes pending wBTC and STX rewards using the delta between current and stored yield-per-LP accumulators
- Updates reward debt to prevent double-claiming
- Reverts with `ERR-NO-REWARDS` if nothing is owed
- Returns `{ wbtc-claimed, stx-claimed }`

---

### set-swap-fee

```
(set-swap-fee (new-fee-bps uint))
```

Owner only. Updates the swap fee in basis points. Reverts if `new-fee-bps` exceeds `MAX-SWAP-FEE` (100 = 1.00%).

---

### set-paused

```
(set-paused (paused bool))
```

Owner only. Pauses or unpauses all swap and liquidity operations.

---

### collect-protocol-fees

```
(collect-protocol-fees)
```

Owner only. Transfers accumulated protocol-share fees (wBTC and STX) to the contract owner and resets the fee accumulators. Returns `{ wbtc-collected, stx-collected }`.

---

### emergency-withdraw

```
(emergency-withdraw)
```

Owner only. Transfers the entire STX balance of the contract to the owner. Only callable when the pool is paused. Resets `pool-stx-reserve` to zero.

---

## Read-Only Functions

| Function | Parameters | Returns |
|---|---|---|
| `get-pool-info` | — | `{ wbtc-reserve, stx-reserve, total-lp-supply, swap-fee-bps, is-paused }` |
| `quote-wbtc-to-stx` | `wbtc-amount uint` | `{ stx-out, fee-wbtc }` |
| `quote-stx-to-wbtc` | `stx-amount uint` | `{ wbtc-out, fee-stx }` |
| `get-lp-balance` | `user principal` | `uint` |
| `get-pending-yield` | `user principal` | `{ pending-wbtc, pending-stx }` |
| `get-lp-position` | `user principal` | `{ lp-balance, reward-debt-wbtc, reward-debt-stx }` |
| `get-redemption-value` | `lp-amount uint` | `{ wbtc-out, stx-out }` |
| `get-spot-price` | — | `uint` (STX per wBTC scaled by 1e12) |
| `get-protocol-fees` | — | `{ wbtc, stx }` |
| `get-swap-record` | `idx uint` (0–9) | `{ swapper, block, wbtc-in, stx-in, wbtc-out, stx-out }` or `none` |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) >= 2.0
- Node.js >= 18 (optional, for integration tests)

### Setup

```bash
git clone https://github.com/your-org/wrapyield
cd wrapyield
clarinet check
```

### Project Structure

```
wrapyield/
  contracts/
    wrapyield.clar       # Main AMM contract
  tests/
    wrapyield_test.ts    # Clarinet integration tests
  Clarinet.toml
  settings/
    Devnet.toml
    Testnet.toml
    Mainnet.toml
```

### Clarinet.toml

Register the contract in `Clarinet.toml`:

```toml
[contracts.wrapyield]
path = "contracts/wrapyield.clar"
clarity_version = 2
epoch = "2.5"
```

### Running Tests

```bash
clarinet test
```

---

## wBTC Token Integration

The contract includes placeholder comments for SIP-010 wBTC `transfer` calls. Before deployment, replace each commented `contract-call? .wbtc transfer` line with a call to the deployed wBTC contract principal on your target network.

Locate the following pattern in the contract and substitute `.wbtc` with the actual contract address:

```clarity
;; (try! (contract-call? .wbtc transfer wbtc-used sender (as-contract tx-sender) none))
```

The wBTC contract must conform to the SIP-010 fungible token trait.

---

## Deployment

### Local Devnet

```bash
clarinet integrate
```

This starts a local Stacks devnet and deploys all contracts defined in `Clarinet.toml`.

### Testnet

1. Export your deployer key:

```bash
export STACKS_PRIVATE_KEY=<your-testnet-private-key>
```

2. Deploy using the Stacks CLI:

```bash
stacks deploy \
  --contract-name wrapyield \
  --contract-file contracts/wrapyield.clar \
  --network testnet \
  --private-key $STACKS_PRIVATE_KEY
```

3. Confirm deployment by querying pool info:

```bash
stacks call-read-only \
  --contract <deployer-address>.wrapyield \
  --function get-pool-info \
  --network testnet
```

### Mainnet

Replace `--network testnet` with `--network mainnet` in the commands above. Ensure the wBTC SIP-010 transfer calls are uncommented and point to the verified mainnet wBTC contract before deploying.

---

## Security Considerations

- **MINIMUM_LIQUIDITY lock** - 1000 LP units are permanently locked to the contract on pool initialization, preventing the reserve-ratio inflation attack against the first depositor.
- **Yield snapshot on entry** - New LPs receive a reward-debt snapshot at the current accumulator value, ensuring they cannot claim fees earned before they joined.
- **Overflow detection** - `safe-mul` checks for integer overflow on critical multiplications.
- **Slippage parameters** - All state-mutating functions expose minimum-output parameters; callers should always set these to non-zero values.
- **Emergency pause** - The owner can halt all user-facing operations and recover STX via `emergency-withdraw` in a critical scenario.
- **wBTC transfers are placeholders** - The contract as written does not transfer wBTC until the SIP-010 lines are uncommented and the token contract address is set. Do not deploy to mainnet without completing this integration.

---

## License

MIT