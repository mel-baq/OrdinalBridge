# OrdinalBridge

Cross-chain AMM that bridges Bitcoin Ordinals to Stacks NFT derivatives. Enables trustless swaps between inscription-backed assets and on-chain synthetic tokens denominated in microSTX.

---

## Features

- **Inscription Bridging** — Registered relayers attest to Bitcoin-locked inscriptions and mint corresponding synthetic NFT derivatives on Stacks.
- **Constant Product AMM** — Each inscription type has a dedicated STX/synthetic liquidity pool using the x*y=k invariant with configurable fees.
- **Oracle Price Feeds** — Per-collection price oracles with staleness checks ensure accurate synthetic valuations.
- **LP Token System** — Liquidity providers deposit STX and receive proportional LP tokens redeemable for their share of reserves.
- **Trustless Withdrawal** — NFT holders can unbridge their inscription back to Bitcoin via a two-phase withdrawal with a cooldown period enforced on-chain.
- **Protocol Fee Collection** — A configurable slice of swap fees accumulates per pool and is claimable by the contract owner to a treasury address.
- **Emergency Pause** — Owner can halt all bridging, swapping, and liquidity operations globally.

---

## Contract Functions

### Oracle Management

#### `register-oracle`
| Parameter | Type | Description |
|---|---|---|
| `inscription-type` | `string-ascii 64` | Collection identifier (e.g. `"brc-20"`) |
| `oracle-address` | `principal` | Address authorized to submit price updates |

Registers a price feed for an inscription type. Owner only. Sets the oracle as invalid until the first price update is submitted.

---

#### `update-oracle-price`
| Parameter | Type | Description |
|---|---|---|
| `inscription-type` | `string-ascii 64` | Collection to update |
| `price-in-ustx` | `uint` | Current price in microSTX |

Called by the registered oracle address to post a fresh price. Marks the oracle valid and records the current block height. Fails if the caller is not the registered oracle or if the price is zero.

---

#### `get-oracle-price` _(read-only)_
| Parameter | Type | Description |
|---|---|---|
| `inscription-type` | `string-ascii 64` | Collection to query |

Returns `(ok uint)` with the price in microSTX, or `ERR-INVALID-ORACLE` if the oracle is invalid or the last update is older than `ORACLE-STALENESS-LIMIT` (20 blocks).

---

### Relayer Management

#### `register-relayer`
| Parameter | Type | Description |
|---|---|---|
| `relayer` | `principal` | Address of the off-chain Bitcoin watcher |

Adds a trusted relayer authorized to bridge inscriptions and finalize withdrawals. Owner only.

---

#### `deactivate-relayer`
| Parameter | Type | Description |
|---|---|---|
| `relayer` | `principal` | Relayer to revoke |

Revokes a relayer's bridging permissions without removing their historical record. Owner only.

---

### Pool Management

#### `create-pool`
| Parameter | Type | Description |
|---|---|---|
| `inscription-type` | `string-ascii 64` | Collection this pool serves |
| `swap-fee` | `uint` | Swap fee in basis points (max 200 = 2%) |
| `initial-stx` | `uint` | Initial STX liquidity in microSTX |

Creates a new AMM pool and seeds it with STX. Mints LP tokens to the caller using the geometric mean of the initial deposit. Owner only. Returns the new `pool-id`.

---

#### `add-liquidity`
| Parameter | Type | Description |
|---|---|---|
| `pool-id` | `uint` | Target pool |
| `stx-amount` | `uint` | STX to deposit in microSTX |
| `min-lp-out` | `uint` | Minimum LP tokens to accept (slippage guard) |

Deposits STX into a pool and mints proportional LP tokens. Returns the LP token amount minted.

---

#### `remove-liquidity`
| Parameter | Type | Description |
|---|---|---|
| `pool-id` | `uint` | Target pool |
| `lp-amount` | `uint` | LP tokens to burn |
| `min-stx-out` | `uint` | Minimum STX to accept (slippage guard) |

Burns LP tokens and returns the proportional share of STX reserves to the caller. Returns the STX amount withdrawn.

---

### Inscription Bridging

#### `bridge-inscription`
| Parameter | Type | Description |
|---|---|---|
| `inscription-id` | `string-ascii 80` | Bitcoin inscription ID |
| `sat-ordinal` | `uint` | Sat ordinal number |
| `content-type` | `string-ascii 64` | MIME type of the inscription |
| `owner` | `principal` | Stacks address to receive the synthetic |
| `pool-id` | `uint` | Pool matching the inscription type |

Called by an active relayer to attest that an inscription has been locked in a Bitcoin escrow. Mints a synthetic NFT derivative for the owner, increments the pool's synthetic reserve, and records the inscription. Requires a valid, non-stale oracle price. Returns the new `token-id`.

---

### Synthetic NFT Transfers

#### `transfer-synthetic`
| Parameter | Type | Description |
|---|---|---|
| `token-id` | `uint` | Synthetic NFT to transfer |
| `recipient` | `principal` | New owner |

Transfers a synthetic NFT derivative to a new owner. Also updates the linked inscription ownership record. Caller must be the current owner and cannot transfer to themselves.

---

### AMM Swaps

#### `swap-stx-for-synthetic`
| Parameter | Type | Description |
|---|---|---|
| `pool-id` | `uint` | Target pool |
| `stx-in` | `uint` | STX to sell in microSTX |
| `min-out` | `uint` | Minimum synthetic exposure value to accept |

Sells STX into the pool and credits the caller with synthetic exposure denominated in microSTX. Uses the constant product formula with the pool's swap fee. A protocol fee is deducted and accumulated in the pool's fee ledger. Returns the net synthetic value credited.

---

#### `swap-synthetic-for-stx`
| Parameter | Type | Description |
|---|---|---|
| `pool-id` | `uint` | Target pool |
| `synthetic-value-in` | `uint` | Synthetic exposure value to sell |
| `min-stx-out` | `uint` | Minimum STX to accept |

Burns synthetic exposure balance and returns STX to the caller via the AMM. A protocol fee is deducted from the STX output. Returns the net STX amount sent.

---

### Inscription Withdrawal (Unbridge)

#### `request-withdrawal`
| Parameter | Type | Description |
|---|---|---|
| `inscription-id` | `string-ascii 80` | Inscription to unbridge |
| `token-id` | `uint` | Corresponding synthetic NFT token ID |

Initiates a withdrawal request for an inscription back to Bitcoin. The caller must own both the inscription record and the synthetic NFT. Deactivates the inscription during the cooldown period. Only one pending request per inscription is allowed.

---

#### `finalize-withdrawal`
| Parameter | Type | Description |
|---|---|---|
| `inscription-id` | `string-ascii 80` | Inscription being withdrawn |
| `requester` | `principal` | Address that submitted the request |

Called by an active relayer after confirming Bitcoin delivery. Enforces a `WITHDRAWAL-COOLDOWN` of 144 blocks (~1 day) before processing. Burns the synthetic NFT and decrements the pool's synthetic reserve. Marks the withdrawal request as processed.

---

### Protocol Fee Collection

#### `collect-protocol-fees`
| Parameter | Type | Description |
|---|---|---|
| `pool-id` | `uint` | Pool to sweep fees from |

Transfers all accumulated protocol fees for a pool to the treasury address. Owner only. Resets the fee accumulator to zero. Returns the STX amount collected.

---

### Admin Functions

#### `set-bridge-paused`
| Parameter | Type | Description |
|---|---|---|
| `paused` | `bool` | `true` to pause, `false` to resume |

Globally pauses or resumes the bridge. When paused, all bridging, swapping, and liquidity operations revert. Owner only.

---

#### `set-treasury`
| Parameter | Type | Description |
|---|---|---|
| `new-treasury` | `principal` | New treasury address |

Updates the address that receives collected protocol fees. Owner only.

---

#### `set-protocol-fee-rate`
| Parameter | Type | Description |
|---|---|---|
| `new-rate` | `uint` | Fee rate in basis points (max 200 = 2%) |

Updates the protocol's cut of swap fees across all pools. Owner only.

---

#### `deactivate-pool`
| Parameter | Type | Description |
|---|---|---|
| `pool-id` | `uint` | Pool to deactivate |

Marks a pool as inactive, preventing new swaps and liquidity deposits. Owner only.

---

### Read-Only Views

| Function | Parameters | Returns |
|---|---|---|
| `get-inscription` | `inscription-id` | Inscription record or `none` |
| `get-synthetic-nft` | `token-id` | Synthetic NFT record or `none` |
| `get-pool-info` | `pool-id` | Pool record or `none` |
| `get-lp-balance` | `pool-id`, `provider` | `{ lp-tokens: uint }` |
| `get-user-synthetic-balance` | `user` | `{ balance: uint }` |
| `get-relayer-info` | `relayer` | Relayer record or `none` |
| `get-withdrawal-request` | `inscription-id`, `requester` | Withdrawal request or `none` |
| `get-accumulated-protocol-fees` | `pool-id` | `{ accumulated-stx: uint }` |
| `quote-stx-to-synthetic` | `pool-id`, `stx-in` | `(ok uint)` estimated synthetic value out |
| `quote-synthetic-to-stx` | `pool-id`, `synthetic-value-in` | `(ok uint)` estimated STX out |
| `get-bridge-stats` | — | Global stats snapshot |

---

## Error Codes

| Constant | Code | Meaning |
|---|---|---|
| `ERR-NOT-AUTHORIZED` | u100 | Caller lacks permission |
| `ERR-ALREADY-INITIALIZED` | u101 | Contract already initialized |
| `ERR-NOT-INITIALIZED` | u102 | Contract not yet initialized |
| `ERR-INVALID-INSCRIPTION` | u103 | Malformed inscription ID |
| `ERR-INSCRIPTION-EXISTS` | u104 | Inscription already bridged |
| `ERR-INSCRIPTION-NOT-FOUND` | u105 | Inscription record missing |
| `ERR-INSUFFICIENT-LIQUIDITY` | u106 | Pool lacks sufficient reserves |
| `ERR-INSUFFICIENT-BALANCE` | u107 | Caller balance too low |
| `ERR-SLIPPAGE-EXCEEDED` | u108 | Output below minimum threshold |
| `ERR-POOL-NOT-FOUND` | u109 | Pool does not exist or is inactive |
| `ERR-POOL-EXISTS` | u110 | Pool already exists |
| `ERR-ZERO-AMOUNT` | u111 | Amount must be greater than zero |
| `ERR-INVALID-ORACLE` | u112 | Oracle missing, invalid, or stale |
| `ERR-BRIDGE-PAUSED` | u113 | Bridge is globally paused |
| `ERR-INVALID-PROOF` | u114 | Bitcoin proof verification failed |
| `ERR-WITHDRAWAL-PENDING` | u115 | Withdrawal already pending or not found |
| `ERR-COOLDOWN-ACTIVE` | u116 | Withdrawal cooldown not elapsed |
| `ERR-MAX-SUPPLY-REACHED` | u117 | Synthetic supply cap hit |
| `ERR-NOT-NFT-OWNER` | u118 | Caller does not own the synthetic NFT |
| `ERR-INVALID-PRICE` | u119 | Oracle price must be greater than zero |
| `ERR-RELAYER-NOT-FOUND` | u120 | Relayer not registered |

---

## Protocol Parameters

| Constant | Value | Description |
|---|---|---|
| `SCALE-FACTOR` | 1,000,000 | 6 decimal precision multiplier |
| `FEE-DENOMINATOR` | 10,000 | Basis points denominator |
| `DEFAULT-SWAP-FEE` | 30 | Default swap fee (0.30%) |
| `BRIDGE-FEE` | 50 | Bridge fee (0.50%) |
| `MIN-LIQUIDITY` | 1,000 | Minimum LP tokens on initialization |
| `WITHDRAWAL-COOLDOWN` | 144 blocks | ~1 day cooldown before withdrawal finalizes |
| `MAX-SYNTHETIC-SUPPLY` | 1,000,000 | Maximum synthetic NFTs per pool |
| `ORACLE-STALENESS-LIMIT` | 20 blocks | Max age of an oracle price before it is considered stale |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0 or later
- [Node.js](https://nodejs.org/) v18 or later (for deployment scripts)
- [Stacks CLI](https://docs.hiro.so/stacks-cli) (optional, for manual deployment)

### Setup

```bash
# Clone the repository
git clone https://github.com/your-org/ordinal-bridge
cd ordinal-bridge

# Install Clarinet (macOS/Linux via Homebrew)
brew install clarinet

# Verify installation
clarinet --version
```

### Project Structure

```
ordinal-bridge/
├── Clarinet.toml
├── contracts/
│   └── ordinal-bridge.clar
├── tests/
│   └── ordinal-bridge_test.ts
└── settings/
    ├── Devnet.toml
    ├── Testnet.toml
    └── Mainnet.toml
```

### Running Tests

```bash
# Check contract syntax
clarinet check

# Run the full test suite
clarinet test

# Open the interactive REPL
clarinet console
```

---

## Deployment

### Devnet (Local)

```bash
# Start a local Stacks devnet
clarinet integrate
```

The contract deploys automatically to the local devnet using the configuration in `settings/Devnet.toml`. The deployer address defined in `Clarinet.toml` becomes `CONTRACT-OWNER`.

### Testnet

1. Fund your deployer wallet with testnet STX from the [Stacks Testnet Faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).

2. Deploy the contract:

```bash
clarinet deployments apply --testnet
```

3. Verify the deployment on the [Stacks Testnet Explorer](https://explorer.hiro.so/?chain=testnet).

### Mainnet

1. Ensure your deployer wallet holds sufficient STX to cover deployment fees.

2. Review `settings/Mainnet.toml` and confirm the deployer address and network settings.

3. Generate the deployment plan and inspect it before applying:

```bash
clarinet deployments generate --mainnet
clarinet deployments apply --mainnet
```

4. Confirm the transaction on the [Stacks Explorer](https://explorer.hiro.so/).

---

## Post-Deployment Setup

After deploying, complete the following steps to make the bridge operational:

**1. Register relayers**

```clarity
(contract-call? .ordinal-bridge register-relayer 'SP_RELAYER_ADDRESS)
```

**2. Register oracle feeds for each inscription type**

```clarity
(contract-call? .ordinal-bridge register-oracle "brc-20" 'SP_ORACLE_ADDRESS)
```

**3. Submit an initial oracle price**

```clarity
;; Called by the oracle address
(contract-call? .ordinal-bridge update-oracle-price "brc-20" u5000000)
```

**4. Create a liquidity pool**

```clarity
(contract-call? .ordinal-bridge create-pool "brc-20" u30 u10000000)
```

**5. (Optional) Set a treasury address for fee collection**

```clarity
(contract-call? .ordinal-bridge set-treasury 'SP_TREASURY_ADDRESS)
```

---

## License

MIT