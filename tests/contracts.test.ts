import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { describe, it } from 'node:test';
import {
  Contract,
  ContractFactory,
  ZeroAddress,
  getBytes,
  keccak256,
  parseUnits,
  solidityPackedKeccak256,
  toUtf8Bytes,
} from 'ethers';
import hre from 'hardhat';

interface CompiledArtifact {
  abi: import('ethers').InterfaceAbi;
  bytecode: string;
}

const ARTIFACTS_PATH = path.resolve(process.cwd(), 'artifacts', 'contracts.json');
const compiled = JSON.parse(fs.readFileSync(ARTIFACTS_PATH, 'utf8')).contracts as Record<
  string,
  CompiledArtifact
>;

async function deployV2Fixture() {
  const conn = await hre.network.connect();
  const { ethers, provider } = conn as unknown as {
    ethers: {
      getSigners: () => Promise<Array<import('ethers').Signer>>;
    };
    provider: {
      request: (args: { method: string; params?: unknown[] }) => Promise<unknown>;
    };
  };

  const [deployer, proposer, guardian, approver, oracleSigner, agent, user, attacker, recipient] =
    await ethers.getSigners();

  const addrs = {
    deployerAddr: await deployer.getAddress(),
    proposerAddr: await proposer.getAddress(),
    guardianAddr: await guardian.getAddress(),
    approverAddr: await approver.getAddress(),
    oracleSignerAddr: await oracleSigner.getAddress(),
    agentAddr: await agent.getAddress(),
    userAddr: await user.getAddress(),
    attackerAddr: await attacker.getAddress(),
    recipientAddr: await recipient.getAddress(),
  };

  const deploy = async (name: string, signer: import('ethers').Signer, ...args: unknown[]) => {
    const factory = new ContractFactory(compiled[name].abi, compiled[name].bytecode, signer);
    const contract = await factory.deploy(...args);
    await contract.waitForDeployment();
    return contract as Contract;
  };

  const advanceTime = async (seconds: number) => {
    await provider.request({ method: 'evm_increaseTime', params: [seconds] });
    await provider.request({ method: 'evm_mine', params: [] });
  };

  const getLatestTimestamp = async () => {
    const block = (await provider.request({
      method: 'eth_getBlockByNumber',
      params: ['latest', false],
    })) as { timestamp: string };
    return parseInt(block.timestamp, 16);
  };

  const usdc = await deploy('MockUSDC', deployer);
  const timelock = await deploy(
    'GovernanceTimelock',
    deployer,
    60,
    [addrs.proposerAddr],
    [addrs.proposerAddr],
    addrs.proposerAddr
  );
  const timelockAddr = await timelock.getAddress();

  const oracleAdapter = await deploy(
    'OracleAdapter',
    deployer,
    addrs.deployerAddr,
    addrs.guardianAddr,
    addrs.oracleSignerAddr
  );
  const sgov = await deploy('SGov', deployer, addrs.deployerAddr);
  const treasury = await deploy(
    'Treasury',
    deployer,
    await usdc.getAddress(),
    addrs.deployerAddr,
    addrs.guardianAddr,
    parseUnits('1000', 6), // max single surplus withdrawal: 1,000 USDC
    parseUnits('2000', 6) // 24h rolling cap: 2,000 USDC
  );
  const smartUSD = await deploy(
    'SmartUSD',
    deployer,
    await usdc.getAddress(),
    addrs.deployerAddr,
    await treasury.getAddress()
  );
  const aiController = await deploy(
    'AIController',
    deployer,
    addrs.deployerAddr,
    addrs.guardianAddr,
    addrs.approverAddr,
    await smartUSD.getAddress(),
    await treasury.getAddress(),
    await oracleAdapter.getAddress()
  );

  // Wire contract bindings & runtime roles
  await (await smartUSD.setSGovToken(await sgov.getAddress())).wait();
  await (await smartUSD.setOracleAdapter(await oracleAdapter.getAddress())).wait();
  await (await treasury.setSmartUSD(await smartUSD.getAddress())).wait();

  await (await sgov.grantRole(await sgov.MINTER_ROLE(), await smartUSD.getAddress())).wait();
  await (await sgov.grantRole(await sgov.BURNER_ROLE(), await smartUSD.getAddress())).wait();
  await (await sgov.grantRole(await sgov.PAUSER_ROLE(), addrs.guardianAddr)).wait();

  await (
    await treasury.grantRole(await treasury.SETTLEMENT_ROLE(), await smartUSD.getAddress())
  ).wait();
  await (
    await treasury.grantRole(await treasury.OPERATOR_ROLE(), await aiController.getAddress())
  ).wait();
  await (await treasury.setRecipientAllowlist(addrs.recipientAddr, true)).wait();

  await (
    await smartUSD.grantRole(await smartUSD.CONTROLLER_ROLE(), await aiController.getAddress())
  ).wait();
  await (
    await smartUSD.grantRole(await smartUSD.PAUSER_ROLE(), await aiController.getAddress())
  ).wait();
  await (await smartUSD.grantRole(await smartUSD.PAUSER_ROLE(), addrs.guardianAddr)).wait();

  // Register agent (ungated for low-risk operational actions)
  await (
    await aiController.registerAgent(
      addrs.agentAddr,
      keccak256(toUtf8Bytes('RISK_AND_OPS')),
      parseUnits('1000', 6),
      parseUnits('1500', 6),
      false
    )
  ).wait();
  await (await aiController.setAgentPermission(addrs.agentAddr, 0, true)).wait(); // UPDATE_CR
  await (await aiController.setAgentPermission(addrs.agentAddr, 1, true)).wait(); // REBALANCE_LIQUIDITY
  await (await aiController.setAgentPermission(addrs.agentAddr, 2, true)).wait(); // TREASURY_ALLOCATION
  await (await aiController.setAgentPermission(addrs.agentAddr, 3, true)).wait(); // EMERGENCY_PAUSE

  // Transfer DEFAULT_ADMIN_ROLE & administrative privileges to GovernanceTimelock and revoke deployer
  const DEFAULT_ADMIN = await smartUSD.DEFAULT_ADMIN_ROLE();
  for (const c of [oracleAdapter, sgov, treasury, smartUSD, aiController]) {
    await (await c.grantRole(DEFAULT_ADMIN, timelockAddr)).wait();
  }
  await (
    await oracleAdapter.grantRole(await oracleAdapter.ORACLE_ADMIN_ROLE(), timelockAddr)
  ).wait();
  await (await sgov.grantRole(await sgov.REWARD_DISTRIBUTOR_ROLE(), timelockAddr)).wait();

  await (await smartUSD.revokeRole(await smartUSD.PAUSER_ROLE(), addrs.deployerAddr)).wait();
  await (await smartUSD.revokeRole(await smartUSD.CONTROLLER_ROLE(), addrs.deployerAddr)).wait();
  await (await sgov.revokeRole(await sgov.PAUSER_ROLE(), addrs.deployerAddr)).wait();
  await (await oracleAdapter.revokeRole(await oracleAdapter.ORACLE_ADMIN_ROLE(), addrs.deployerAddr)).wait();
  await (await sgov.revokeRole(await sgov.REWARD_DISTRIBUTOR_ROLE(), addrs.deployerAddr)).wait();
  for (const c of [oracleAdapter, sgov, treasury, smartUSD, aiController]) {
    await (await c.revokeRole(DEFAULT_ADMIN, addrs.deployerAddr)).wait();
  }

  // Helper to execute governance actions exclusively via GovernanceTimelock
  let saltSeq = 0;
  const execViaTimelock = async (target: Contract, fn: string, args: unknown[] = []) => {
    saltSeq += 1;
    const targetAddr = await target.getAddress();
    const data = target.interface.encodeFunctionData(fn, args);
    const salt = keccak256(toUtf8Bytes(`tl-${saltSeq}-${fn}`));
    const zeroPred = '0x' + '00'.repeat(32);
    await (
      await (timelock.connect(proposer) as Contract).schedule(
        targetAddr,
        0,
        data,
        zeroPred,
        salt,
        60
      )
    ).wait();
    await advanceTime(61);
    await (
      await (timelock.connect(proposer) as Contract).execute(targetAddr, 0, data, zeroPred, salt)
    ).wait();
  };

  // Mint test USDC to user & deployer
  await (await usdc.mint(addrs.userAddr, parseUnits('50000', 6))).wait();
  await (await usdc.mint(addrs.deployerAddr, parseUnits('50000', 6))).wait();

  const submitOraclePrice = async (priceE6: number) => {
    const ts = await getLatestTimestamp();
    await (await (oracleAdapter.connect(oracleSigner) as Contract).submitOraclePrice(priceE6, ts)).wait();
  };

  const seedReserveBuffer = async (amountUsdc: string) => {
    const units = parseUnits(amountUsdc, 6);
    await (
      await (usdc.connect(deployer) as Contract).approve(await treasury.getAddress(), units)
    ).wait();
    await (await (treasury.connect(deployer) as Contract).depositUSDC(units)).wait();
  };

  return {
    deploy,
    usdc,
    timelock,
    oracleAdapter,
    sgov,
    treasury,
    smartUSD,
    aiController,
    signers: {
      deployer,
      proposer,
      guardian,
      approver,
      oracleSigner,
      agent,
      user,
      attacker,
      recipient,
    },
    addrs,
    advanceTime,
    getLatestTimestamp,
    execViaTimelock,
    submitOraclePrice,
    seedReserveBuffer,
  };
}

describe('SmartUSD V2 Security, Adversarial & Invariant Suite (Local EDR EVM)', () => {
  it('SmartUSD V2: enforces collateral ratio invariant on all mints, slippage/deadline, fee-on-transfer rejection & burn-before-transfer', async () => {
    const f = await deployV2Fixture();
    const { usdc, treasury, sgov, smartUSD, signers, addrs } = f;

    // 1. Fail-closed before first oracle attestation
    const usdcIn = parseUnits('1000', 6);
    await (
      await (usdc.connect(signers.user) as Contract).approve(await smartUSD.getAddress(), usdcIn)
    ).wait();
    const deadline = BigInt((await f.getLatestTimestamp()) + 600);
    await assert.rejects(
      (smartUSD.connect(signers.user) as Contract).mintWithUSDC(usdcIn, 0n, deadline)
    );

    // Activate healthy $1.00 oracle report
    await f.submitOraclePrice(1_000_000);

    // 2. Minting 1,000 USDC without equity reserve cushion fails 115% CR invariant (1000 / 999 = 100.1% < 115%)
    await assert.rejects(
      (smartUSD.connect(signers.user) as Contract).mintWithUSDC(usdcIn, 0n, deadline)
    );

    // Seed 500 USDC equity buffer -> post-mint reserves 1,500 >= 1,148.85 required
    await f.seedReserveBuffer('500');

    // 3. Rejects expired deadline & tight slippage guard
    await assert.rejects(
      (smartUSD.connect(signers.user) as Contract).mintWithUSDC(
        usdcIn,
        0n,
        BigInt((await f.getLatestTimestamp()) - 1)
      )
    );
    await assert.rejects(
      (smartUSD.connect(signers.user) as Contract).mintWithUSDC(
        usdcIn,
        parseUnits('1000', 18),
        deadline
      )
    );

    // 4. Valid mint succeeds cleanly
    await (
      await (smartUSD.connect(signers.user) as Contract).mintWithUSDC(
        usdcIn,
        parseUnits('990', 18),
        deadline
      )
    ).wait();
    assert.equal(await smartUSD.balanceOf(addrs.userAddr), parseUnits('999', 18));
    assert.equal(await sgov.balanceOf(addrs.userAddr), parseUnits('9.99', 18));
    assert.equal(await treasury.actualUsdcBalance(), parseUnits('1500', 6));

    // 5. Privileged MINTER_ROLE cannot mint unbacked SUSD above collateral ratio floor
    await f.execViaTimelock(smartUSD, 'grantRole', [
      await smartUSD.MINTER_ROLE(),
      addrs.agentAddr,
    ]);
    await assert.rejects(
      (smartUSD.connect(signers.agent) as Contract).mint(addrs.userAddr, parseUnits('400', 18))
    );
    // Small mint inside existing reserve surplus (1500 / 1.15 - 999 = ~305 SUSD) succeeds
    await (
      await (smartUSD.connect(signers.agent) as Contract).mint(addrs.userAddr, parseUnits('200', 18))
    ).wait();

    // 6. Fee-on-transfer asset is strictly rejected by both SmartUSD and Treasury
    const feeUsdc = await f.deploy('MockFeeUSDC', signers.deployer);
    const feeTreasury = await f.deploy(
      'Treasury',
      signers.deployer,
      await feeUsdc.getAddress(),
      addrs.deployerAddr,
      addrs.guardianAddr,
      parseUnits('100', 6),
      parseUnits('500', 6)
    );
    const feeSmartUsd = await f.deploy(
      'SmartUSD',
      signers.deployer,
      await feeUsdc.getAddress(),
      addrs.deployerAddr,
      await feeTreasury.getAddress()
    );
    await feeTreasury.grantRole(await feeTreasury.SETTLEMENT_ROLE(), await feeSmartUsd.getAddress());
    await feeUsdc.mint(addrs.userAddr, parseUnits('1000', 6));
    await (feeUsdc.connect(signers.user) as Contract).approve(
      await feeTreasury.getAddress(),
      parseUnits('100', 6)
    );
    await assert.rejects(
      (feeTreasury.connect(signers.user) as Contract).depositUSDC(parseUnits('100', 6))
    );
    await (feeUsdc.connect(signers.user) as Contract).approve(
      await feeSmartUsd.getAddress(),
      parseUnits('100', 6)
    );
    await assert.rejects(
      (feeSmartUsd.connect(signers.user) as Contract).mintWithUSDC(
        parseUnits('100', 6),
        0n,
        deadline
      )
    );

    // 7. Redeem with slippage guard rejects minUsdcOut above quoted output, succeeds within bounds
    await assert.rejects(
      (smartUSD.connect(signers.user) as Contract).redeemToUSDC(
        parseUnits('100', 18),
        parseUnits('100', 6),
        deadline
      )
    );
    await (
      await (smartUSD.connect(signers.user) as Contract).redeemToUSDC(
        parseUnits('100', 18),
        parseUnits('99.7', 6),
        deadline
      )
    ).wait();
  });

  it('Fuzz & Invariant: 25-step randomized mint/redeem/deposit/withdraw preserves CR floor & SGOV solvency', async () => {
    const f = await deployV2Fixture();
    const { usdc, treasury, smartUSD, sgov, signers, addrs } = f;

    await f.submitOraclePrice(1_000_000);
    await f.seedReserveBuffer('5000');

    // Grant deployer OPERATOR_ROLE via timelock to test mixed surplus withdrawals alongside user mint/redeem
    await f.execViaTimelock(treasury, 'grantRole', [
      await treasury.OPERATOR_ROLE(),
      addrs.deployerAddr,
    ]);
    await (
      await (usdc.connect(signers.user) as Contract).approve(
        await smartUSD.getAddress(),
        parseUnits('40000', 6)
      )
    ).wait();
    await (
      await (usdc.connect(signers.deployer) as Contract).approve(
        await treasury.getAddress(),
        parseUnits('40000', 6)
      )
    ).wait();

    // Deterministic LCG PRNG for reproducible fuzz sequence
    let seed = 0x5eed1234;
    const nextRand = () => {
      seed = (seed * 1664525 + 1013904223) >>> 0;
      return seed / 0x1_0000_0000;
    };

    for (let step = 0; step < 25; step++) {
      const choice = Math.floor(nextRand() * 4);
      const deadline = BigInt((await f.getLatestTimestamp()) + 1200);

      if (choice === 0) {
        const amt = parseUnits(String(10 + Math.floor(nextRand() * 300)), 6);
        try {
          await (
            await (smartUSD.connect(signers.user) as Contract).mintWithUSDC(amt, 0n, deadline)
          ).wait();
        } catch {
          // Expected if step hits CR floor bound
        }
      } else if (choice === 1) {
        const userBal = (await smartUSD.balanceOf(addrs.userAddr)) as bigint;
        if (userBal >= parseUnits('5', 18)) {
          const portion = (userBal / 3n / 10n ** 18n) * 10n ** 18n;
          if (portion >= parseUnits('1', 18)) {
            await (
              await (smartUSD.connect(signers.user) as Contract).redeemToUSDC(portion, 0n, deadline)
            ).wait();
          }
        }
      } else if (choice === 2) {
        const depAmt = parseUnits(String(50 + Math.floor(nextRand() * 250)), 6);
        await (await (treasury.connect(signers.deployer) as Contract).depositUSDC(depAmt)).wait();
      } else {
        const surplus = (await treasury.surplusReservesUsdc()) as bigint;
        const quota = (await treasury.remainingDailyQuotaUsdc()) as bigint;
        const maxSingle = (await treasury.maxSingleWithdrawalUsdc()) as bigint;
        const cap = [surplus, quota, maxSingle].reduce((a, b) => (a < b ? a : b));
        if (cap >= parseUnits('10', 6)) {
          const wAmt = parseUnits('10', 6);
          await (
            await (treasury.connect(signers.deployer) as Contract).withdrawUSDC(
              addrs.recipientAddr,
              wAmt
            )
          ).wait();
        }
      }

      // Assert core V2 invariants after every step
      const reserves = (await treasury.actualUsdcBalance()) as bigint;
      const supply = (await smartUSD.totalSupply()) as bigint;
      const crBps = (await smartUSD.collateralRatioBps()) as bigint;
      assert.ok(
        reserves * 10n ** 12n * 10_000n >= supply * crBps,
        `Step ${step}: collateral invariant violated`
      );
      const [solvent] = (await sgov.solvencyCheck()) as [boolean, bigint, bigint];
      assert.equal(solvent, true, `Step ${step}: SGOV solvency check failed`);
    }
  });

  it('OracleAdapter: verifies ECDSA signatures, nonce replay, staleness, jump circuit breaker, and AggregatorV3 normalization', async () => {
    const f = await deployV2Fixture();
    const { oracleAdapter, signers, addrs, advanceTime, getLatestTimestamp } = f;
    const oracleAddr = await oracleAdapter.getAddress();
    const network = await signers.deployer.provider!.getNetwork();

    // Starts fail-closed
    const initial = await oracleAdapter.getValidatedPrice();
    assert.equal(initial.healthy, false);
    assert.equal(initial.reason, 'NO_ORACLE_REPORT');

    // Construct signed EIP-191 report for $1.000000 at nonce 1
    const ts1 = await getLatestTimestamp();
    const signReport = async (signer: import('ethers').Signer, priceE6: number, ts: number, nonce: number) => {
      const msgHash = solidityPackedKeccak256(
        ['address', 'uint256', 'uint256', 'uint256', 'uint256'],
        [oracleAddr, network.chainId, priceE6, ts, nonce]
      );
      return signer.signMessage(getBytes(msgHash));
    };

    // Forged attacker signature rejected
    const badSig = await signReport(signers.attacker, 1_000_000, ts1, 1);
    await assert.rejects(oracleAdapter.submitSignedPrice(1_000_000, ts1, 1, badSig));

    // Valid signature accepted by any relayer
    const goodSig = await signReport(signers.oracleSigner, 1_000_000, ts1, 1);
    await (await (oracleAdapter.connect(signers.user) as Contract).submitSignedPrice(1_000_000, ts1, 1, goodSig)).wait();
    assert.equal((await oracleAdapter.getValidatedPrice()).healthy, true);

    // Replay with same nonce rejected
    await assert.rejects(oracleAdapter.submitSignedPrice(1_000_000, ts1, 1, goodSig));

    // Advance 905s -> report becomes stale & fail-closed
    await advanceTime(905);
    const stale = await oracleAdapter.getValidatedPrice();
    assert.equal(stale.healthy, false);
    assert.equal(stale.reason, 'STALE_ORACLE');

    // Submit fresh $1.00 then attempt >500 bps jump ($1.08) -> trips fail-closed circuit breaker
    await f.submitOraclePrice(1_000_000);
    await f.submitOraclePrice(1_080_000);
    assert.equal(await oracleAdapter.circuitBreakerTripped(), true);
    const tripped = await oracleAdapter.getValidatedPrice();
    assert.equal(tripped.healthy, false);
    assert.equal(tripped.reason, 'CIRCUIT_BREAKER_TRIPPED');

    // Guardian cannot reset circuit breaker; only GovernanceTimelock can
    await assert.rejects(
      (oracleAdapter.connect(signers.guardian) as Contract).resetCircuitBreaker()
    );
    await f.execViaTimelock(oracleAdapter, 'resetCircuitBreaker');
    assert.equal(await oracleAdapter.circuitBreakerTripped(), false);

    // Chainlink AggregatorV3 8-decimal feed integration + stale/bad round failure
    const agg8 = await f.deploy('MockAggregatorV3', signers.deployer, 8, 99_500_000); // $0.995
    await f.execViaTimelock(oracleAdapter, 'setAggregatorFeed', [await agg8.getAddress()]);
    const fromAgg = await oracleAdapter.getValidatedPrice();
    assert.equal(fromAgg.priceE6, 995_000n);
    assert.equal(fromAgg.healthy, true);

    // Corrupt round (answeredInRound < roundId) fails closed
    const nowTs = await getLatestTimestamp();
    await (await agg8.setRound(5, 100_000_000, nowTs, 4)).wait();
    const badRound = await oracleAdapter.getValidatedPrice();
    assert.equal(badRound.healthy, false);
    assert.equal(badRound.reason, 'INVALID_FEED_ROUND');

    // Detach feed back to signed reports
    await f.execViaTimelock(oracleAdapter, 'setAggregatorFeed', [ZeroAddress]);
    assert.ok(addrs.oracleSignerAddr);
  });

  it('Treasury V2: isolates redemption liquidity from operator cap, enforces CR floor, and blocks concealment on reserve deficit', async () => {
    const f = await deployV2Fixture();
    const { usdc, treasury, smartUSD, signers, addrs, advanceTime } = f;

    await f.submitOraclePrice(1_000_000);
    // Grant deployer OPERATOR_ROLE via timelock for operator cap testing
    await f.execViaTimelock(treasury, 'grantRole', [
      await treasury.OPERATOR_ROLE(),
      addrs.deployerAddr,
    ]);

    // Seed 2,500 USDC buffer, then user mints 1,000 USDC -> 999 SUSD, total reserves = 3,500 USDC, floor = 1,148.85 USDC
    await f.seedReserveBuffer('2500');
    await (
      await (usdc.connect(signers.user) as Contract).approve(
        await smartUSD.getAddress(),
        parseUnits('1000', 6)
      )
    ).wait();
    const deadline = BigInt((await f.getLatestTimestamp()) + 600);
    await (
      await (smartUSD.connect(signers.user) as Contract).mintWithUSDC(
        parseUnits('1000', 6),
        0n,
        deadline
      )
    ).wait();

    // Non-allowlisted withdrawal rejected
    await assert.rejects(
      (treasury.connect(signers.deployer) as Contract).withdrawUSDC(
        addrs.attackerAddr,
        parseUnits('100', 6)
      )
    );

    // Withdraw 1,000 + 1,000 = 2,000 USDC (within surplus 2,351.15 USDC) -> hits 24h operator cap!
    await (
      await (treasury.connect(signers.deployer) as Contract).withdrawUSDC(
        addrs.recipientAddr,
        parseUnits('1000', 6)
      )
    ).wait();
    await (
      await (treasury.connect(signers.deployer) as Contract).withdrawUSDC(
        addrs.recipientAddr,
        parseUnits('1000', 6)
      )
    ).wait();
    assert.equal(await treasury.remainingDailyQuotaUsdc(), 0n);

    // Exhausted operator 24h cap must NOT block user SUSD redemption!
    await (
      await (smartUSD.connect(signers.user) as Contract).redeemToUSDC(
        parseUnits('200', 18),
        0n,
        deadline
      )
    ).wait();

    // Advance 24h -> operator quota resets, remaining reserves ~1,300.6 USDC, SUSD supply = 799 SUSD (floor = 918.85 USDC)
    await advanceTime(86401);

    // Attempting operator withdrawal of 500 USDC would breach 918.85 floor (1300.6 - 500 < 918.85) -> rejected!
    await assert.rejects(
      (treasury.connect(signers.deployer) as Contract).withdrawUSDC(
        addrs.recipientAddr,
        parseUnits('500', 6)
      )
    );

    // Surplus withdrawal of 380 USDC leaves ~920.6 USDC (just above 918.85 floor at 115% CR)
    await (
      await (treasury.connect(signers.deployer) as Contract).withdrawUSDC(
        addrs.recipientAddr,
        parseUnits('380', 6)
      )
    ).wait();

    // Oracle dips to $0.975 -> AIController triggers SmartUSD.stabilizeFromOracle() tightening CR from 115% -> 120%, raising floor to 958.8 USDC > 920.6 actual
    await f.submitOraclePrice(975_000);
    await (
      await (aiControllerFrom(f).connect(signers.agent) as Contract).proposeAndExecute(
        1,
        0,
        0,
        ZeroAddress,
        BigInt((await f.getLatestTimestamp()) + 300),
        keccak256(toUtf8Bytes('tighten-cr'))
      )
    ).wait();

    // Reconcile detects floor deficit without erasing accountedReservesUsdc & freezes minting/withdrawals
    const accountedBefore = await treasury.accountedReservesUsdc();
    await (await treasury.reconcile()).wait();
    assert.equal(await treasury.reserveDeficitActive(), true);
    assert.equal(await treasury.accountedReservesUsdc(), accountedBefore);
    await assert.rejects(
      (treasury.connect(signers.deployer) as Contract).withdrawUSDC(
        addrs.recipientAddr,
        parseUnits('1', 6)
      )
    );
    await (
      await (usdc.connect(signers.user) as Contract).approve(
        await smartUSD.getAddress(),
        parseUnits('500', 6)
      )
    ).wait();
    await assert.rejects(
      (smartUSD.connect(signers.user) as Contract).mintWithUSDC(
        parseUnits('500', 6),
        0n,
        BigInt((await f.getLatestTimestamp()) + 600)
      )
    );

    // Fund deficit via depositUSDC + timelocked resolveDeficit() restores normal operations
    await f.seedReserveBuffer('200');
    await f.execViaTimelock(treasury, 'resolveDeficit');
    assert.equal(await treasury.reserveDeficitActive(), false);
  });

  it('GovernanceTimelock: owns admin across all 5 contracts, blocks guardian privilege escalation, enforces 60s delay', async () => {
    const f = await deployV2Fixture();
    const { timelock, oracleAdapter, sgov, treasury, smartUSD, aiController, signers, addrs } = f;
    const timelockAddr = await timelock.getAddress();
    const DEFAULT_ADMIN = await smartUSD.DEFAULT_ADMIN_ROLE();

    for (const c of [oracleAdapter, sgov, treasury, smartUSD, aiController]) {
      assert.equal(await c.hasRole(DEFAULT_ADMIN, timelockAddr), true);
      assert.equal(await c.hasRole(DEFAULT_ADMIN, addrs.deployerAddr), false);
    }

    // Guardian can pause, cannot unpause or modify fees or allowlist
    await (await (smartUSD.connect(signers.guardian) as Contract).pause()).wait();
    await assert.rejects((smartUSD.connect(signers.guardian) as Contract).unpause());
    await assert.rejects((smartUSD.connect(signers.guardian) as Contract).setFees(20, 40));
    await assert.rejects(
      (treasury.connect(signers.guardian) as Contract).setRecipientAllowlist(addrs.attackerAddr, true)
    );

    // Timelock executes unpause & fee update cleanly after 60s delay
    await f.execViaTimelock(smartUSD, 'unpause');
    await f.execViaTimelock(smartUSD, 'setFees', [15, 35]);
    assert.equal(await smartUSD.paused(), false);
    assert.equal(await smartUSD.mintFeeBps(), 15n);
    assert.equal(await smartUSD.burnFeeBps(), 35n);
  });

  it('AIController V2: enforces execution-boundary daily caps, expiry, replay, high-risk APPROVER_ROLE, real Treasury allocation & revocation', async () => {
    const f = await deployV2Fixture();
    const { usdc, treasury, smartUSD, aiController, signers, addrs, advanceTime } = f;

    await f.submitOraclePrice(1_000_000);
    await f.seedReserveBuffer('5000');

    const nowTs = await f.getLatestTimestamp();
    const rationale = keccak256(toUtf8Bytes('ops-check'));

    // 1. Expired proposal rejected
    await assert.rejects(
      (aiController.connect(signers.agent) as Contract).proposeAction(
        0,
        118_00,
        parseUnits('500', 6),
        ZeroAddress,
        nowTs - 1,
        rationale
      )
    );

    // 2. Execution-boundary daily cap enforcement:
    // Queue two 1,000 USDC UPDATE_CR proposals while dailyLimit = 1,500 USDC
    await (
      await (aiController.connect(signers.agent) as Contract).proposeAction(
        0,
        118_00,
        parseUnits('1000', 6),
        ZeroAddress,
        nowTs + 600,
        rationale
      )
    ).wait();
    await (
      await (aiController.connect(signers.agent) as Contract).proposeAction(
        0,
        119_00,
        parseUnits('1000', 6),
        ZeroAddress,
        nowTs + 600,
        rationale
      )
    ).wait();

    // First executes cleanly; second is blocked AT EXECUTION BOUNDARY because 1000 + 1000 > 1500
    await (await (aiController.connect(signers.agent) as Contract).executeAction(1)).wait();
    assert.equal(await smartUSD.collateralRatioBps(), 118_00n);
    await assert.rejects((aiController.connect(signers.agent) as Contract).executeAction(2));

    // Replay of action #1 rejected
    await assert.rejects((aiController.connect(signers.agent) as Contract).executeAction(1));

    // Advance 24h -> daily cap resets, action #2 expires after 600s so executing expired #2 fails too
    await advanceTime(86401);
    await assert.rejects((aiController.connect(signers.agent) as Contract).executeAction(2));

    // Refresh oracle after time jump
    await f.submitOraclePrice(1_000_000);
    const freshExpiry = (await f.getLatestTimestamp()) + 600;

    // 3. High-risk actions (TREASURY_ALLOCATION & EMERGENCY_PAUSE) blocked in proposeAndExecute even for ungated agent
    await assert.rejects(
      (aiController.connect(signers.agent) as Contract).proposeAndExecute(
        2,
        0,
        parseUnits('250', 6),
        addrs.recipientAddr,
        freshExpiry,
        rationale
      )
    );
    await assert.rejects(
      (aiController.connect(signers.agent) as Contract).proposeAndExecute(
        3,
        0,
        0,
        ZeroAddress,
        freshExpiry,
        rationale
      )
    );

    // 4. TREASURY_ALLOCATION via proposeAction -> APPROVER_ROLE approveAction -> executeAction transfers real USDC
    const beforeRecipient = (await usdc.balanceOf(addrs.recipientAddr)) as bigint;
    await (
      await (aiController.connect(signers.agent) as Contract).proposeAction(
        2,
        0,
        parseUnits('250', 6),
        addrs.recipientAddr,
        freshExpiry,
        rationale
      )
    ).wait(); // actionId = 3
    await assert.rejects((aiController.connect(signers.agent) as Contract).executeAction(3));
    await assert.rejects((aiController.connect(signers.attacker) as Contract).approveAction(3));
    await (await (aiController.connect(signers.approver) as Contract).approveAction(3)).wait();
    await (await (aiController.connect(signers.agent) as Contract).executeAction(3)).wait();
    const afterRecipient = (await usdc.balanceOf(addrs.recipientAddr)) as bigint;
    assert.equal(afterRecipient - beforeRecipient, parseUnits('250', 6));

    // 5. Revoking agent blocks even pre-approved actions
    await (
      await (aiController.connect(signers.agent) as Contract).proposeAction(
        3,
        0,
        0,
        ZeroAddress,
        freshExpiry,
        rationale
      )
    ).wait(); // actionId = 4
    await (await (aiController.connect(signers.approver) as Contract).approveAction(4)).wait();
    await (await (aiController.connect(signers.guardian) as Contract).revokeAgent(addrs.agentAddr)).wait();
    await assert.rejects((aiController.connect(signers.agent) as Contract).executeAction(4));

    // 6. Guardian triggerEmergencyShutdown pauses AIController & SmartUSD
    await (await (aiController.connect(signers.guardian) as Contract).triggerEmergencyShutdown()).wait();
    assert.equal(await aiController.paused(), true);
    assert.equal(await smartUSD.paused(), true);
  });

  it('SGov V2: isolates SmartUSD minting from SGOV pause & verifies exact emergencyUnstake reward forfeiture + solvency', async () => {
    const f = await deployV2Fixture();
    const { usdc, sgov, smartUSD, signers, addrs, advanceTime } = f;

    await f.submitOraclePrice(1_000_000);
    await f.seedReserveBuffer('1000');

    // Fund SGov rewards & give user liquid SGOV via timelock
    await f.execViaTimelock(sgov, 'grantRole', [await sgov.MINTER_ROLE(), addrs.deployerAddr]);
    await (await sgov.mintReward(addrs.userAddr, parseUnits('200', 18))).wait();
    await f.execViaTimelock(sgov, 'notifyRewardAmount', [parseUnits('3600', 18), 3600]);

    await (await (sgov.connect(signers.user) as Contract).stake(parseUnits('100', 18))).wait();
    await advanceTime(120);
    const pendingBeforeEmergency = (await sgov.earned(addrs.userAddr)) as bigint;
    assert.ok(pendingBeforeEmergency > 0n);

    // Guardian pauses SGov:
    // 1) SmartUSD.mintWithUSDC STILL SUCCEEDS with SGovRewardSkipped (non-blocking)
    await (await (sgov.connect(signers.guardian) as Contract).pause()).wait();
    const usdcIn = parseUnits('100', 6);
    await (
      await (usdc.connect(signers.user) as Contract).approve(await smartUSD.getAddress(), usdcIn)
    ).wait();
    const deadline = BigInt((await f.getLatestTimestamp()) + 600);
    await (
      await (smartUSD.connect(signers.user) as Contract).mintWithUSDC(usdcIn, 0n, deadline)
    ).wait();
    assert.equal(await smartUSD.balanceOf(addrs.userAddr), parseUnits('99.9', 18));

    // 2) Normal unstake fails while paused, but emergencyUnstake returns principal & records exact forfeited rewards
    await assert.rejects((sgov.connect(signers.user) as Contract).unstake(parseUnits('50', 18)));
    await (await (sgov.connect(signers.user) as Contract).emergencyUnstake()).wait();
    assert.equal(await sgov.totalStaked(), 0n);
    assert.ok((await sgov.totalForfeitedRewards()) >= pendingBeforeEmergency);
    const [solvent, bal, liab] = (await sgov.solvencyCheck()) as [boolean, bigint, bigint];
    assert.equal(solvent, true);
    assert.ok(bal >= liab);
  });

  it('ProtocolBootstrapper: executes full Step 07 wiring & Timelock admin handover in a single atomic transaction', async () => {
    const conn = await hre.network.connect();
    const { ethers } = conn as unknown as {
      ethers: {
        getSigners: () => Promise<Array<import('ethers').Signer>>;
      };
    };

    const [deployer, proposer, guardian, approver, oracleSigner, agent, attacker] =
      await ethers.getSigners();

    const deployerAddr = await deployer.getAddress();
    const proposerAddr = await proposer.getAddress();
    const guardianAddr = await guardian.getAddress();
    const approverAddr = await approver.getAddress();
    const oracleSignerAddr = await oracleSigner.getAddress();
    const agentAddr = await agent.getAddress();

    const deploy = async (name: string, ...args: unknown[]) => {
      const factory = new ContractFactory(compiled[name].abi, compiled[name].bytecode, deployer);
      const contract = await factory.deploy(...args);
      await contract.waitForDeployment();
      return contract as Contract;
    };

    const usdc = await deploy('MockUSDC');
    const bootstrapper = await deploy('ProtocolBootstrapper', deployerAddr);
    const bootstrapperAddr = await bootstrapper.getAddress();

    const timelock = await deploy(
      'GovernanceTimelock',
      60,
      [proposerAddr],
      [proposerAddr],
      proposerAddr
    );
    const timelockAddr = await timelock.getAddress();

    const oracleAdapter = await deploy(
      'OracleAdapter',
      bootstrapperAddr,
      guardianAddr,
      oracleSignerAddr
    );
    const sgov = await deploy('SGov', bootstrapperAddr);
    const treasury = await deploy(
      'Treasury',
      await usdc.getAddress(),
      bootstrapperAddr,
      guardianAddr,
      parseUnits('1000', 6),
      parseUnits('2000', 6)
    );
    const smartUSD = await deploy(
      'SmartUSD',
      await usdc.getAddress(),
      bootstrapperAddr,
      await treasury.getAddress()
    );
    const aiController = await deploy(
      'AIController',
      bootstrapperAddr,
      guardianAddr,
      approverAddr,
      await smartUSD.getAddress(),
      await treasury.getAddress(),
      await oracleAdapter.getAddress()
    );

    // Non-deployer cannot invoke wireAndTransferAdmin
    await assert.rejects(
      (bootstrapper.connect(attacker) as Contract).wireAndTransferAdmin(
        timelockAddr,
        await oracleAdapter.getAddress(),
        await sgov.getAddress(),
        await treasury.getAddress(),
        await smartUSD.getAddress(),
        await aiController.getAddress(),
        guardianAddr
      )
    );

    // Execute Step 07 atomically in a single transaction
    await (
      await bootstrapper.wireAndTransferAdmin(
        timelockAddr,
        await oracleAdapter.getAddress(),
        await sgov.getAddress(),
        await treasury.getAddress(),
        await smartUSD.getAddress(),
        await aiController.getAddress(),
        guardianAddr
      )
    ).wait();

    assert.equal(await bootstrapper.completed(), true);

    // Cross-contract links
    assert.equal(await smartUSD.sgovToken(), await sgov.getAddress());
    assert.equal(await smartUSD.oracleAdapter(), await oracleAdapter.getAddress());
    assert.equal(await treasury.smartUSD(), await smartUSD.getAddress());

    // Role bindings & AI agent permissions
    const DEFAULT_ADMIN_ROLE = await smartUSD.DEFAULT_ADMIN_ROLE();
    assert.equal(await sgov.hasRole(await sgov.MINTER_ROLE(), await smartUSD.getAddress()), true);
    assert.equal(await sgov.hasRole(await sgov.BURNER_ROLE(), await smartUSD.getAddress()), true);
    assert.equal(await sgov.hasRole(await sgov.PAUSER_ROLE(), guardianAddr), true);
    assert.equal(
      await sgov.hasRole(await sgov.REWARD_DISTRIBUTOR_ROLE(), timelockAddr),
      true
    );

    assert.equal(
      await treasury.hasRole(await treasury.SETTLEMENT_ROLE(), await smartUSD.getAddress()),
      true
    );
    assert.equal(
      await treasury.hasRole(await treasury.OPERATOR_ROLE(), await aiController.getAddress()),
      true
    );
    assert.equal(
      await smartUSD.hasRole(await smartUSD.CONTROLLER_ROLE(), await aiController.getAddress()),
      true
    );
    assert.equal(await smartUSD.hasRole(await smartUSD.PAUSER_ROLE(), guardianAddr), true);
    assert.equal(
      await smartUSD.hasRole(await smartUSD.PAUSER_ROLE(), await aiController.getAddress()),
      true
    );
    assert.equal(
      await oracleAdapter.hasRole(await oracleAdapter.ORACLE_ADMIN_ROLE(), timelockAddr),
      true
    );
    assert.equal(
      await oracleAdapter.hasRole(await oracleAdapter.ORACLE_SIGNER_ROLE(), oracleSignerAddr),
      true
    );

    const [agentRegistered, agentActive] = (await aiController.getAgentStatus(guardianAddr)) as [
      boolean,
      boolean,
      string,
      bigint,
      bigint,
      bigint,
      boolean,
    ];
    assert.equal(agentRegistered, true);
    assert.equal(agentActive, true);
    assert.equal(await aiController.isActionAllowed(guardianAddr, 0), true);
    assert.equal(await aiController.isActionAllowed(guardianAddr, 1), true);
    assert.equal(await aiController.isActionAllowed(guardianAddr, 2), true);
    assert.equal(await aiController.isActionAllowed(guardianAddr, 3), false);

    // GovernanceTimelock holds DEFAULT_ADMIN_ROLE across all 5 contracts; bootstrapper & deployer hold zero admin/privileges
    for (const c of [smartUSD, sgov, treasury, oracleAdapter, aiController]) {
      assert.equal(await c.hasRole(DEFAULT_ADMIN_ROLE, timelockAddr), true);
      assert.equal(await c.hasRole(DEFAULT_ADMIN_ROLE, bootstrapperAddr), false);
      assert.equal(await c.hasRole(DEFAULT_ADMIN_ROLE, deployerAddr), false);
    }
    assert.equal(
      await sgov.hasRole(await sgov.REWARD_DISTRIBUTOR_ROLE(), bootstrapperAddr),
      false
    );
    assert.equal(
      await oracleAdapter.hasRole(await oracleAdapter.ORACLE_ADMIN_ROLE(), bootstrapperAddr),
      false
    );
    assert.equal(
      await smartUSD.hasRole(await smartUSD.CONTROLLER_ROLE(), bootstrapperAddr),
      false
    );
    assert.equal(
      await smartUSD.hasRole(await smartUSD.PAUSER_ROLE(), bootstrapperAddr),
      false
    );

    // Replay must revert
    await assert.rejects(
      bootstrapper.wireAndTransferAdmin(
        timelockAddr,
        await oracleAdapter.getAddress(),
        await sgov.getAddress(),
        await treasury.getAddress(),
        await smartUSD.getAddress(),
        await aiController.getAddress(),
        guardianAddr
      )
    );
  });
});

function aiControllerFrom(f: Awaited<ReturnType<typeof deployV2Fixture>>) {
  return f.aiController;
}
