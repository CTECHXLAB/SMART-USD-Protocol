# SmartUSD V2 — Protocol Architecture, Collateral Model & Deployment Runbook

## 1. Collateral & Liability Valuation Model

### Definitions
- **Settlement & Reserve Asset:** Circle USDC on Arc (`0x3600000000000000000000000000000000000000`, 6 decimals). SmartUSD makes **no claim** that Circle issues, backs, or guarantees `$SUSD`.
- **Eligible Collateral (`eligibleReservesUsdc`):** Actual on-chain Circle USDC balance held by `Treasury.sol` (`usdc.balanceOf(address(treasury))`), verified via balance-delta checks (no fee-on-transfer tokens permitted).
- **Outstanding Redeemable Liabilities (`susdLiability`):** `SmartUSD.totalSupply()` (`18` decimals).
- **Required Collateral Ratio (`collateralRatioBps`):** Configured in `[10_500, 15_000]` (105.00%–150.00%, baseline 115.00%).
- **Encumbered Redemption Floor (`requiredReserveUsdc`):**
  $$\text{requiredReserveUsdc} = \left\lceil \frac{\text{totalSupply} \times \text{collateralRatioBps}}{10\_000 \times 10^{12}} \right\rceil$$
- **Discretionary Surplus Reserves (`surplusReservesUsdc`):**
  $$\text{surplusReservesUsdc} = \max\big(0,\ \text{actualUsdcBalance} - \text{requiredReserveUsdc}\big)$$
- **Reserve Deficit (`reserveDeficitUsdc`):**
  $$\text{reserveDeficitUsdc} = \max\big(0,\ \text{requiredReserveUsdc} - \text{actualUsdcBalance}\big)$$

### Enforced Mathematical Invariant
For all minting routes (`SmartUSD.mintWithUSDC` and `SmartUSD.mint`) and all discretionary Treasury withdrawals (`Treasury.withdrawUSDC`):
$$\text{postTxUsdcBalance} \times 10^{12} \times 10\_000 \ge \text{postTxSusdSupply} \times \text{collateralRatioBps}$$

- **Fee & Rounding Treatment:**
  - Mint fees (`mintFeeBps`, default `10 bps`) remain inside `Treasury.sol` as protocol equity buffer; user `$SUSD` output rounds **down** (`floor`), preventing over-issuance.
  - Redemption fees (`burnFeeBps`, default `30 bps`) stay inside `Treasury.sol`; USDC output rounds **down** (`floor`) and `requiredReserveUsdc` rounds **up** (`ceil`).
  - `SGOV` incentive emissions (`sgovRewardBps`, default `100 bps`) are governance/staking rewards (capped at `100,000,000 SGOV`), executed via non-blocking `try/catch` so `SGov` pause or cap exhaustion never blocks `$SUSD` minting or USDC redemption.

### Insolvency, Deficit & Depeg Procedures
1. **Reserve Deficit (`Treasury.reconcile()`):** If `actualUsdcBalance < accountedReservesUsdc` or `actualUsdcBalance < requiredReserveUsdc`, `Treasury` sets `reserveDeficitActive = true`, blocks all `withdrawUSDC()`, and `SmartUSD` automatically freezes both `mintWithUSDC` and `mint`.
2. **Oracle Outage / Critical Depeg (`OracleAdapter`):** If the price feed becomes stale (`> maxOracleStalenessSeconds`), jumps beyond `maxJumpBps`, hits `criticalDepegBps`, or triggers `circuitBreakerTripped`, `OracleAdapter.getValidatedPrice()` reports unhealthy (`fail-closed`), freezing new `$SUSD` mints and autonomous AI rebalancing while preserving user redemptions (`redeemToUSDC` + guardian oversight).
3. **Recovery:** Reserve replenishment (`Treasury.depositUSDC`) + governance verification (`Treasury.resolveDeficit()`) and timelocked `OracleAdapter.resetCircuitBreaker()` are required before minting resumes.

---

## 2. Authenticated Oracle Architecture (`OracleAdapter.sol`)

- Agents **cannot** pass raw prices or timestamps as trusted inputs.
- `OracleAdapter` supports:
  1. **ECDSA-Signed Oracle Reports (`submitSignedPrice`)** signed by `ORACLE_SIGNER_ROLE` with monotonic `nonce` replay protection and `observedAt` freshness bounds.
  2. **Authenticated Push (`submitOraclePrice`)** by `ORACLE_SIGNER_ROLE`.
  3. **Optional Chainlink-Compatible On-Chain Feed (`AggregatorV3Interface`)** with decimals normalization to `1e6`.
- Jump deviations exceeding `maxJumpBps` (default `500 bps`) or `0`/stale values trip `circuitBreakerTripped = true` (fail-closed) until reset by `DEFAULT_ADMIN_ROLE` (`GovernanceTimelock`).

---

## 3. Role Separation & Timelocked Governance

| Role / Contract | Intended Production / Testnet Assignee | Authority Scope |
| :--- | :--- | :--- |
| `DEFAULT_ADMIN_ROLE` (`SmartUSD`, `SGov`, `Treasury`, `AIController`, `OracleAdapter`) | **`GovernanceTimelock`** | Timelocked parameter changes, fee bounds, allowlists, adapter/treasury wiring, `resolveDeficit()`, `resetCircuitBreaker()`, `unpause()`. **Deployer EOA admin is revoked post-deploy.** |
| `GUARDIAN_ROLE` / `PAUSER_ROLE` | Separate Security Multisig / Guardian | Emergency `pause()`, `revokeAgent()`, `triggerEmergencyShutdown()`, `tripCircuitBreaker()`. **Cannot withdraw funds, mint tokens, or edit fees/allowlists.** |
| `APPROVER_ROLE` (`AIController`) | Governance / Operations Multisig | Approves or rejects high-risk AI proposals (`TREASURY_ALLOCATION`, `EMERGENCY_PAUSE`, high-notional ops). |
| `ORACLE_SIGNER_ROLE` (`OracleAdapter`) | Dedicated Attestation Key / Enclave | Submits signed `$SUSD/$USDC` price attestations. |
| `OPERATOR_ROLE` (`Treasury`) | `AIController` (bounded) | Executes allowlisted surplus allocations strictly above `requiredReserveUsdc()`. |
| Registered Agents (`AIController`) | Dedicated Agent Address (no admin/key access) | Proposes bounded actions; cannot bypass collateral floor, oracle health, or high-risk approval gates. |

---

## 4. Testnet to Mainnet Migration & Release Gates

Do **not** deploy to mainnet until every gate below has documented acceptance evidence and explicit written operator approval:

| Gate | Required Acceptance Evidence | Current Repository Status |
| :--- | :--- | :--- |
| **Collateral Model** | Mathematical invariant enforced on all mint/withdraw paths; fuzz & edge cases pass | Implemented & verified locally in `tests/contracts.test.ts` |
| **Oracle Security** | Authenticated ECDSA/on-chain feed; staleness, jump & outage tests pass | Implemented & verified locally (`OracleAdapter.sol`) |
| **Treasury Separation** | Redemption floor separated from surplus; non-concealing `reconcile()` | Implemented & verified locally (`Treasury.sol`) |
| **Governance Authority** | `GovernanceTimelock` owns `DEFAULT_ADMIN_ROLE`; deployer admin revoked | Implemented in `scripts/deploy-arc.ts` & verified in tests |
| **AI & SGOV** | Execution-boundary limits, expiry, non-blocking SGOV mint, `emergencyUnstake` accounting | Implemented & verified locally |
| **Testnet Validation** | Live Arc Testnet (`5042002`) deployment + real USDC mint/redeem tx hashes | Pending operator funded broadcast (`pending_operator_deployment`) |
| **Independent Audit** | External third-party audit of frozen release commit; all Critical/High resolved | **Pending external audit (required before mainnet)** |
| **Legal & Operations** | Jurisdiction review, incident runbook, monitoring, backups, explicit operator sign-off | **Pending operator & legal sign-off (required before mainnet)** |

### Reproducible Commands
```bash
npm install
npm run contracts:compile
npm test
npm run deploy:dry-run
# Live Arc Testnet (requires funded testnet deployer & explicit --broadcast):
ARC_DEPLOYER_PRIVATE_KEY="0x..." npm run deploy:arc
```
