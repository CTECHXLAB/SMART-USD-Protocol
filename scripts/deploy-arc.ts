import fs from 'node:fs';
import path from 'node:path';
import {
  Contract,
  ContractFactory,
  JsonRpcProvider,
  Wallet,
  encodeBytes32String,
  formatEther,
  isAddress,
  parseUnits,
} from 'ethers';

const ARC_CHAIN_ID = 5042002n;
const rawRpcEnv = (process.env.ARC_TESTNET_RPC_URL || '').trim();
const ARC_RPC_URL = /^https?:\/\//i.test(rawRpcEnv) ? rawRpcEnv : 'https://rpc.testnet.arc.io';
const ARC_EXPLORER = 'https://explorer.testnet.arc.io';
const CIRCLE_USDC_ADDRESS = '0x3600000000000000000000000000000000000000';

const ARTIFACTS_PATH = path.resolve(process.cwd(), 'artifacts', 'contracts.json');
const MANIFEST_PATH = path.resolve(process.cwd(), 'deployments', 'arc-testnet.json');

interface CompiledArtifact {
  sourceName: string;
  contractName: string;
  abi: unknown[];
  bytecode: string;
}

interface RoleConfig {
  deployerAddr: string;
  timelockProposerAddr: string;
  guardianAddr: string;
  approverAddr: string;
  oracleSignerAddr: string;
  agentAddr: string;
}

async function main() {
  const dryRun = process.argv.includes('--dry-run');

  if (!fs.existsSync(ARTIFACTS_PATH)) {
    throw new Error('Missing artifacts/contracts.json. Run `npm run contracts:compile` first.');
  }
  const compiled = JSON.parse(fs.readFileSync(ARTIFACTS_PATH, 'utf8'));
  const contracts: Record<string, CompiledArtifact> = compiled.contracts;

  if (dryRun) {
    console.log('[DRY-RUN] Verifying deterministic V2 deployment & timelock authority transfer on local EDR EVM...');
    const hre = await import('hardhat');
    const conn = await hre.default.network.connect();
    const { ethers } = conn as unknown as {
      ethers: {
        getSigners: () => Promise<Array<import('ethers').Signer>>;
      };
    };
    const [deployer, proposer, guardian, approver, oracleSigner, agent] = await ethers.getSigners();
    const roles: RoleConfig = {
      deployerAddr: await deployer.getAddress(),
      timelockProposerAddr: await proposer.getAddress(),
      guardianAddr: await guardian.getAddress(),
      approverAddr: await approver.getAddress(),
      oracleSignerAddr: await oracleSigner.getAddress(),
      agentAddr: await agent.getAddress(),
    };

    const mockUsdcFactory = new ContractFactory(
      contracts.MockUSDC.abi as import('ethers').InterfaceAbi,
      contracts.MockUSDC.bytecode,
      deployer
    );
    const mockUsdc = await mockUsdcFactory.deploy();
    await mockUsdc.waitForDeployment();
    const usdcAddr = await mockUsdc.getAddress();

    const deployed = await deployProtocolStack(deployer, roles, usdcAddr, contracts);

    // Submit initial $1.000000 authenticated report in dry-run & verify role membership
    const oracleContract = new Contract(
      deployed.addresses.OracleAdapter,
      contracts.OracleAdapter.abi as import('ethers').InterfaceAbi,
      oracleSigner
    );
    const block = await deployer.provider!.getBlock('latest');
    await (await oracleContract.submitOraclePrice(1_000_000, block!.timestamp)).wait();

    console.log('[DRY-RUN] Verified V2 addresses & timelock authority:', {
      addresses: deployed.addresses,
      roleVerification: deployed.roleVerification,
    });
    return;
  }

  // Live Arc Testnet Guardrails
  const privateKey = process.env.ARC_DEPLOYER_PRIVATE_KEY;
  if (!privateKey) {
    throw new Error(
      'ARC_DEPLOYER_PRIVATE_KEY is not set. Refusing to fabricate deployment. Provide a funded Arc Testnet deployer key and rerun with --broadcast.'
    );
  }
  if (!process.argv.includes('--broadcast')) {
    throw new Error(
      'Missing --broadcast flag. Operator confirmation (--broadcast) is required before signing live Arc Testnet transactions.'
    );
  }

  const provider = new JsonRpcProvider(ARC_RPC_URL, Number(ARC_CHAIN_ID), { staticNetwork: true });
  const network = await provider.getNetwork();
  if (network.chainId !== ARC_CHAIN_ID) {
    throw new Error(`Safety abort: expected Arc Testnet chainId ${ARC_CHAIN_ID}, got ${network.chainId}`);
  }

  // Verify Circle USDC contract exists on Arc Testnet
  const usdcCode = await provider.getCode(CIRCLE_USDC_ADDRESS);
  if (!usdcCode || usdcCode === '0x') {
    throw new Error(`Circle USDC bytecode not found at ${CIRCLE_USDC_ADDRESS}`);
  }

  const wallet = new Wallet(privateKey, provider);
  const deployerAddr = await wallet.getAddress();
  const balance = await provider.getBalance(deployerAddr);
  console.log(`Deployer: ${deployerAddr} | Native balance: ${formatEther(balance)}`);
  if (balance === 0n) {
    throw new Error(
      `Deployer wallet ${deployerAddr} has 0 native gas balance on Arc Testnet. Fund via https://faucet.circle.com before broadcasting.`
    );
  }

  const pickAddr = (envKey: string, fallback: string) => {
    const val = (process.env[envKey] || '').trim();
    return val && isAddress(val) ? val : fallback;
  };

  const roles: RoleConfig = {
    deployerAddr,
    timelockProposerAddr: pickAddr('ARC_TIMELOCK_PROPOSER_ADDRESS', deployerAddr),
    guardianAddr: pickAddr('ARC_GUARDIAN_ADDRESS', deployerAddr),
    approverAddr: pickAddr('ARC_APPROVER_ADDRESS', deployerAddr),
    oracleSignerAddr: pickAddr('ARC_ORACLE_SIGNER_ADDRESS', deployerAddr),
    agentAddr: pickAddr('ARC_AGENT_ADDRESS', deployerAddr),
  };

  const deployed = await deployProtocolStack(wallet, roles, CIRCLE_USDC_ADDRESS, contracts);

  const manifest = {
    status: 'deployed',
    network: 'Arc Testnet',
    chainId: Number(ARC_CHAIN_ID),
    rpcUrl: ARC_RPC_URL,
    explorerUrl: ARC_EXPLORER,
    compilerVersion: compiled.compilerVersion,
    deployedAt: new Date().toISOString(),
    deployer: deployerAddr,
    roles,
    roleVerification: deployed.roleVerification,
    settlementAsset: {
      symbol: 'USDC',
      address: CIRCLE_USDC_ADDRESS,
      decimals: 6,
      verifiedBytecode: true,
    },
    contracts: deployed.addresses,
    transactions: deployed.txHashes,
  };

  fs.mkdirSync(path.dirname(MANIFEST_PATH), { recursive: true });
  fs.writeFileSync(MANIFEST_PATH, JSON.stringify(manifest, null, 2));
  console.log('Saved Arc Testnet V2 deployment manifest to deployments/arc-testnet.json');
}

export async function deployProtocolStack(
  signer: import('ethers').Signer,
  roles: RoleConfig,
  usdcAddress: string,
  contracts: Record<string, CompiledArtifact>
) {
  const txHashes: Record<string, string> = {};
  const {
    deployerAddr,
    timelockProposerAddr,
    guardianAddr,
    approverAddr,
    oracleSignerAddr,
    agentAddr,
  } = roles;

  // 1. GovernanceTimelock (proposer & executor set to timelockProposerAddr; self-administered after setup)
  const TimelockFactory = new ContractFactory(
    contracts.GovernanceTimelock.abi as import('ethers').InterfaceAbi,
    contracts.GovernanceTimelock.bytecode,
    signer
  );
  const timelock = await TimelockFactory.deploy(
    60,
    [timelockProposerAddr],
    [timelockProposerAddr],
    timelockProposerAddr
  );
  await timelock.waitForDeployment();
  txHashes.GovernanceTimelock = timelock.deploymentTransaction()?.hash || '';
  const timelockAddr = await timelock.getAddress();

  // 2. OracleAdapter
  const OracleFactory = new ContractFactory(
    contracts.OracleAdapter.abi as import('ethers').InterfaceAbi,
    contracts.OracleAdapter.bytecode,
    signer
  );
  const oracleAdapter = await OracleFactory.deploy(deployerAddr, guardianAddr, oracleSignerAddr);
  await oracleAdapter.waitForDeployment();
  txHashes.OracleAdapter = oracleAdapter.deploymentTransaction()?.hash || '';
  const oracleAddr = await oracleAdapter.getAddress();

  // 3. SGov
  const SGovFactory = new ContractFactory(
    contracts.SGov.abi as import('ethers').InterfaceAbi,
    contracts.SGov.bytecode,
    signer
  );
  const sgov = await SGovFactory.deploy(deployerAddr);
  await sgov.waitForDeployment();
  txHashes.SGov = sgov.deploymentTransaction()?.hash || '';
  const sgovAddr = await sgov.getAddress();

  // 4. Treasury
  const TreasuryFactory = new ContractFactory(
    contracts.Treasury.abi as import('ethers').InterfaceAbi,
    contracts.Treasury.bytecode,
    signer
  );
  const treasury = await TreasuryFactory.deploy(
    usdcAddress,
    deployerAddr,
    guardianAddr,
    parseUnits('10000', 6), // 10,000 USDC max single surplus withdrawal
    parseUnits('50000', 6) // 50,000 USDC rolling 24h cap
  );
  await treasury.waitForDeployment();
  txHashes.Treasury = treasury.deploymentTransaction()?.hash || '';
  const treasuryAddr = await treasury.getAddress();

  // 5. SmartUSD
  const SmartUSDFactory = new ContractFactory(
    contracts.SmartUSD.abi as import('ethers').InterfaceAbi,
    contracts.SmartUSD.bytecode,
    signer
  );
  const smartUSD = await SmartUSDFactory.deploy(usdcAddress, deployerAddr, treasuryAddr);
  await smartUSD.waitForDeployment();
  txHashes.SmartUSD = smartUSD.deploymentTransaction()?.hash || '';
  const smartUSDAddr = await smartUSD.getAddress();

  // 6. AIController
  const AIControllerFactory = new ContractFactory(
    contracts.AIController.abi as import('ethers').InterfaceAbi,
    contracts.AIController.bytecode,
    signer
  );
  const aiController = await AIControllerFactory.deploy(
    deployerAddr,
    guardianAddr,
    approverAddr,
    smartUSDAddr,
    treasuryAddr,
    oracleAddr
  );
  await aiController.waitForDeployment();
  txHashes.AIController = aiController.deploymentTransaction()?.hash || '';
  const aiControllerAddr = await aiController.getAddress();

  // Wire contract references & least-privilege runtime roles
  const oracleContract = new Contract(
    oracleAddr,
    contracts.OracleAdapter.abi as import('ethers').InterfaceAbi,
    signer
  );
  const sgovContract = new Contract(
    sgovAddr,
    contracts.SGov.abi as import('ethers').InterfaceAbi,
    signer
  );
  const smartUsdContract = new Contract(
    smartUSDAddr,
    contracts.SmartUSD.abi as import('ethers').InterfaceAbi,
    signer
  );
  const treasuryContract = new Contract(
    treasuryAddr,
    contracts.Treasury.abi as import('ethers').InterfaceAbi,
    signer
  );
  const aiControllerContract = new Contract(
    aiControllerAddr,
    contracts.AIController.abi as import('ethers').InterfaceAbi,
    signer
  );

  await (await smartUsdContract.setSGovToken(sgovAddr)).wait();
  await (await smartUsdContract.setOracleAdapter(oracleAddr)).wait();
  await (await treasuryContract.setSmartUSD(smartUSDAddr)).wait();

  await (await sgovContract.grantRole(await sgovContract.MINTER_ROLE(), smartUSDAddr)).wait();
  await (await sgovContract.grantRole(await sgovContract.BURNER_ROLE(), smartUSDAddr)).wait();
  await (await sgovContract.grantRole(await sgovContract.PAUSER_ROLE(), guardianAddr)).wait();

  await (
    await treasuryContract.grantRole(await treasuryContract.SETTLEMENT_ROLE(), smartUSDAddr)
  ).wait();
  await (
    await treasuryContract.grantRole(await treasuryContract.OPERATOR_ROLE(), aiControllerAddr)
  ).wait();

  await (
    await smartUsdContract.grantRole(await smartUsdContract.CONTROLLER_ROLE(), aiControllerAddr)
  ).wait();
  await (
    await smartUsdContract.grantRole(await smartUsdContract.PAUSER_ROLE(), aiControllerAddr)
  ).wait();
  await (await smartUsdContract.grantRole(await smartUsdContract.PAUSER_ROLE(), guardianAddr)).wait();

  await (
    await aiControllerContract.registerAgent(
      agentAddr,
      encodeBytes32String('AUTONOMOUS_CORE'),
      parseUnits('25000', 6),
      parseUnits('100000', 6),
      false // low-risk bounded stabilization; high-risk TREASURY_ALLOCATION/EMERGENCY_PAUSE still require APPROVER_ROLE
    )
  ).wait();
  await (await aiControllerContract.setAgentPermission(agentAddr, 0, true)).wait(); // UPDATE_CR
  await (await aiControllerContract.setAgentPermission(agentAddr, 1, true)).wait(); // REBALANCE_LIQUIDITY
  await (await aiControllerContract.setAgentPermission(agentAddr, 2, true)).wait(); // TREASURY_ALLOCATION (gated by APPROVER_ROLE)

  // Transfer DEFAULT_ADMIN_ROLE & administrative roles to GovernanceTimelock and revoke temporary deployer admin
  const DEFAULT_ADMIN = await smartUsdContract.DEFAULT_ADMIN_ROLE();

  for (const c of [oracleContract, sgovContract, treasuryContract, smartUsdContract, aiControllerContract]) {
    await (await c.grantRole(DEFAULT_ADMIN, timelockAddr)).wait();
  }
  await (
    await oracleContract.grantRole(await oracleContract.ORACLE_ADMIN_ROLE(), timelockAddr)
  ).wait();
  await (
    await sgovContract.grantRole(await sgovContract.REWARD_DISTRIBUTOR_ROLE(), timelockAddr)
  ).wait();

  // Revoke temporary deployer privileges
  if (deployerAddr.toLowerCase() !== guardianAddr.toLowerCase()) {
    await (await smartUsdContract.revokeRole(await smartUsdContract.PAUSER_ROLE(), deployerAddr)).wait();
    await (await sgovContract.revokeRole(await sgovContract.PAUSER_ROLE(), deployerAddr)).wait();
  }
  await (
    await smartUsdContract.revokeRole(await smartUsdContract.CONTROLLER_ROLE(), deployerAddr)
  ).wait();
  await (
    await oracleContract.revokeRole(await oracleContract.ORACLE_ADMIN_ROLE(), deployerAddr)
  ).wait();
  await (
    await sgovContract.revokeRole(await sgovContract.REWARD_DISTRIBUTOR_ROLE(), deployerAddr)
  ).wait();

  for (const c of [oracleContract, sgovContract, treasuryContract, smartUsdContract, aiControllerContract]) {
    await (await c.revokeRole(DEFAULT_ADMIN, deployerAddr)).wait();
  }

  // On-chain verification of timelock ownership & deployer revocation
  const verifyRoles = async (label: string, c: Contract) => ({
    timelockIsAdmin: Boolean(await c.hasRole(DEFAULT_ADMIN, timelockAddr)),
    deployerIsAdmin: Boolean(await c.hasRole(DEFAULT_ADMIN, deployerAddr)),
    contract: label,
  });

  const checks = await Promise.all([
    verifyRoles('OracleAdapter', oracleContract),
    verifyRoles('SGov', sgovContract),
    verifyRoles('Treasury', treasuryContract),
    verifyRoles('SmartUSD', smartUsdContract),
    verifyRoles('AIController', aiControllerContract),
  ]);

  for (const ch of checks) {
    if (!ch.timelockIsAdmin || ch.deployerIsAdmin) {
      throw new Error(`Role transfer verification failed on ${ch.contract}: ${JSON.stringify(ch)}`);
    }
  }

  return {
    addresses: {
      GovernanceTimelock: timelockAddr,
      OracleAdapter: oracleAddr,
      SGov: sgovAddr,
      Treasury: treasuryAddr,
      SmartUSD: smartUSDAddr,
      AIController: aiControllerAddr,
    },
    txHashes,
    roleVerification: checks,
  };
}

if (import.meta.url === `file://${process.argv[1]}`) {
  main().catch((err) => {
    console.error(err instanceof Error ? err.message : err);
    process.exitCode = 1;
  });
}
