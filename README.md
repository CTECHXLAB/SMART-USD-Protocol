# SMART USD (`$SUSD` + `SGOV`) — V2 Protocol Suite for Circle Arc Testnet

> **Current Release Status:** SMART USD V2 is hardened for **Circle Arc Testnet (`Chain ID: 5042002`)** evaluation and operator-approved testnet deployment (`deployments/arc-testnet.json` remains `pending_operator_deployment` until broadcast). Mainnet readiness requires passing all Release Gates in `docs/V2_ARCHITECTURE_AND_RUNBOOK.md`, including external smart contract audit sign-off and live Circle USDC testnet validation.

## Overview

SMART USD V2 pairs a dual-token ERC-20 stablecoin & governance vault (`SmartUSD` + `SGov`) with **Circle USDC** reserve settlement in `Treasury.sol`, an authenticated `OracleAdapter.sol`, timelocked `GovernanceTimelock` administration, and an execution-boundary-enforced `AIController.sol` multi-agent policy gate.

### Verified Circle Arc Testnet Configuration

| Setting | Verified Value |
| --- | --- |
| Network Name | `Arc Testnet` |
| Chain ID | `5042002` (`0x4cef52`) |
| RPC URL | `https://rpc.testnet.arc.io` |
| Block Explorer | `https://explorer.testnet.arc.io` |
| Circle USDC Contract | `0x3600000000000000000000000000000000000000` |
| Circle USDC Decimals | `6` |
| Arc Native Gas Accounting | `18` decimals in JSON-RPC (`eth_getBalance` / `eth_gasPrice`) |
| Faucet | `https://faucet.circle.com` |

## V2 Contract & Security Architecture

- **`contracts/`** — Hardened Solidity `^0.8.24` (`solc 0.8.38`) suite built on `@openzeppelin/contracts` v5:
  - `SmartUSD.sol`: Collateral-enforced `$SUSD` ERC-20 verifying actual Treasury USDC balance deltas (rejecting fee-on-transfer assets), enforcing `reservesUsdc * 1e12 * 10_000 >= postSupply * collateralRatioBps` across **both** `mintWithUSDC(usdcAmount, minSusdOut, deadline)` and `mint()`, enforcing slippage & deadline guards on `redeemToUSDC()`, reading `OracleAdapter` directly in `stabilizeFromOracle()`, and isolating `SGov` reward emissions inside non-blocking `try/catch`.
  - `OracleAdapter.sol`: Authenticated EIP-191 ECDSA signed-report (`ORACLE_SIGNER_ROLE`) and optional Chainlink `AggregatorV3Interface` adapter with decimals normalization to `1e6`, monotonic replay `nonce`, max staleness (`<= 900s`), jump-deviation circuit breaker (`500 bps`), and fail-closed defaults until attested.
  - `Treasury.sol`: Separates user redemption liquidity (`releaseCollateral`) from operator discretionary surplus withdrawals (`withdrawUSDC`), protects `requiredReserveFloorUsdc()`, enforces 24h rolling withdrawal limits and allowlists, and implements non-concealing `reconcile()` deficit freeze + timelocked `resolveDeficit()`.
  - `SGov.sol`: Reserve-funded staking vault (`rewardReserve`) with `solvencyCheck()` (`balanceOf(this) >= totalStaked + rewardReserve`) and exact reward accrual prior to forfeiture in `emergencyUnstake()`.
  - `AIController.sol`: Reads exclusively from `OracleAdapter` (never caller-supplied prices), enforces expiry, replay protection, and per-tx/daily spending caps at the **execution boundary**, blocks autonomous `proposeAndExecute` on high-risk actions (`TREASURY_ALLOCATION`, `EMERGENCY_PAUSE`, or `>25,000 USDC` notional), and executes real `TREASURY_ALLOCATION` via `Treasury.withdrawUSDC`.
  - `GovernanceTimelock.sol`: OpenZeppelin `TimelockController` holding `DEFAULT_ADMIN_ROLE` across all 5 protocol contracts after deployment, with temporary deployer admin revoked.
- **`docs/`** — `V2_AUDIT_FINDINGS.md` (`F-01`–`F-08` audit remediation register) and `V2_ARCHITECTURE_AND_RUNBOOK.md` (mathematical invariants, role matrix, and testnet-to-mainnet release gates).
- **`tests/`** — Contract integration, adversarial, fuzz/invariant-style, and deployment scenarios.
- **`scripts/`** — Solidity compilation and deterministic Arc Testnet deployment scripts.

## Quickstart & Reproducible Commands

```bash
# 1. Install dependencies
npm install

# 2. Optionally configure Arc deployment variables
export ARC_TESTNET_RPC_URL="https://rpc.testnet.arc.io"
export ARC_DEPLOYER_PRIVATE_KEY="0x_YOUR_TESTNET_KEY"

# 3. Compile Solidity contracts -> artifacts/contracts.json
npm run contracts:compile

# 4. Run full automated test suite (V2 Adversarial + Fuzz/Invariant EVM + API/Agents + Gas/USDC)
npm test

# 5. Verify deterministic 6-contract V2 deployment & GovernanceTimelock transfer locally
npm run deploy:dry-run

```

## Deploying to Circle Arc Testnet

Contract deployment to live Arc Testnet requires explicit operator confirmation (`--broadcast`) and an Arc Testnet wallet funded via `https://faucet.circle.com`:

```bash
ARC_DEPLOYER_PRIVATE_KEY="0x_YOUR_TESTNET_KEY" npm run deploy:arc
```

Running `npm run deploy:arc` enforces `chainId == 5042002`, verifies Circle USDC bytecode at `0x3600000000000000000000000000000000000000`, deploys all 6 V2 contracts, transfers `DEFAULT_ADMIN_ROLE` to `GovernanceTimelock`, revokes temporary deployer admin privileges, verifies role ownership on-chain, and writes the verified addresses and transaction hashes to `deployments/arc-testnet.json`.
