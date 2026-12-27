# Repository Audit & System Architecture (`SMART USD` — Arc Testnet Upgrade)

## 1. Pre-Upgrade Repository Audit Findings

An inspection of the pre-upgrade codebase identified the following critical gaps and risks:

| Area | Finding | Severity | Remediation Applied |
| --- | --- | --- | --- |
| Target Network | Hardcoded Ethereum Sepolia (`11155111` / `0xaa36a7`) | High | Retargeted frontend, backend RPC, gas oracle, wallet switcher, and deploy scripts to **Circle Arc Testnet (`5042002` / `0x4cef52`)**. |
| Transaction Integrity | `server.ts` generated random fake `txHash` strings for `/api/mint`, `/api/burn`, `/api/stake`, `/api/airdrop`, and `/api/agents/:id/trigger` | Critical | Eliminated fabricated hashes. Added real on-chain Circle USDC (`0x3600...0000`) ERC-20 transfer/approve flows with `/api/arc/verify-tx/:txHash` receipt checks, and labeled local sandbox endpoints `SIMULATION_ONLY` (`txHash: null`). |
| Unverified Claims | UI claimed `"Trail of Bits Q1 2026"`, `"$500K Immunefi"`, `"$25M InsurAce"`, `"$148.5M TVL"`, `"62,318 Holders"`, and `"18.4% APY"` | Critical | Removed all fabricated claims. Labeled `$SUSD` as an experimental testnet token and replaced audit/coverage badges with verifiable pre-audit security posture. |
| Missing Contracts | Solidity code existed only as strings in `protocolData.ts`; `Treasury.sol`, `AIController.sol`, and `GovernanceTimelock.sol` were missing | High | Authored and compiled 5 OpenZeppelin v5 contracts in `/contracts/` using `solc 0.8.38`, including reward reserve bounds, 24h rolling Treasury caps, and oracle/depeg guards. |
| Automated Tests | Zero contract, API, or frontend unit tests existed | High | Implemented 11 real positive & negative tests in `/tests/` covering all 5 Solidity contracts (local Hardhat EDR EVM), API validation, agent orchestration, and gas/USDC utilities. |
| AI Agent Safety | Static mocked agent payloads with no permission caps or human approval gate | High | Built `server/agents/orchestrator.ts` with 6 modular agents, per-agent USDC caps, human-approval queue, revocation, emergency shutdown, FlashArb `SIMULATION_ONLY` lock, and replaceable Gemini provider. |

## 2. System Architecture Diagram

```text
+-----------------------------------------------------------------------------------+
|                        Frontend SPA (React 19 + ethers.js v6)                     |
|  - Arc Network Switcher (5042002)      - Real Circle USDC (6-dec) Transfer/Approve|
|  - Live Arc Gas Estimator (18-dec RPC) - AI Multi-Agent & Human Approval Console  |
|  - Dark / Midnight CSS Theme Toggle    - Explicit Pending/Confirmed/Simulated UI  |
+-----------------------------------------+-----------------------------------------+
                                          | REST (/api/*) + BrowserProvider
                                          v
+-----------------------------------------------------------------------------------+
|                    Express Backend (server/app.ts + Security)                     |
|  - IP Rate Limiter (429), Input Validation (isAddress / 32B Hash), JSON Logs      |
|  - Arc RPC Client (server/config/arc.ts) -> https://rpc.testnet.arc.io            |
|  - Multi-Agent Orchestrator (server/agents/orchestrator.ts)                       |
|      1. Market Intelligence (read_only)   4. Treasury Monitor (approval_gated)    |
|      2. Liquidity Analyzer (approval_gated) 5. FlashArb (SIMULATION_ONLY lock)    |
|      3. Risk Sentinel (approval_gated)    6. MEV Shield Monitor (read_only)       |
|      -> Deterministic Monitoring Engine + Optional Gemini (gemini-4-hydrogen)     |
+-----------------------------------------+-----------------------------------------+
                                          | JSON-RPC / Signed EVM Transactions
                                          v
+-----------------------------------------------------------------------------------+
|                       Circle Arc Testnet (Chain ID: 5042002)                      |
|  - Verified Circle USDC ERC-20: 0x3600000000000000000000000000000000000000 (6d)   |
|  - Protocol Stack (pending operator deployment via scripts/deploy-arc.ts):        |
|      SmartUSD.sol <-> Treasury.sol <-> SGov.sol <-> AIController.sol <-> Timelock |
+-----------------------------------------------------------------------------------+
```

## 3. Why Circle Arc & USDC Are Central to SmartUSD

1. **Direct USDC Settlement & Custody (`Treasury.sol`)**: Every protocol deposit, collateral lock, and withdrawal proposal settles directly in Circle's native Arc Testnet USDC (`0x3600000000000000000000000000000000000000`, 6 decimals) with on-chain `reconcile()` verification.
2. **Predictable Stable-Denominated Gas**: Arc Testnet's USDC-based native gas model keeps gas estimation (`src/services/gasEstimator.ts`) consistent with USDC treasury operations while cleanly separating 18-decimal RPC gas pricing from 6-decimal ERC-20 token amounts.
3. **Bounded Agent Operations**: AI agents analyze live Arc block/USDC telemetry and queue human-approved proposals rather than holding private keys or direct treasury transfer authority.
