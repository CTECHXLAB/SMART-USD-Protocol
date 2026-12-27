import { defineConfig } from 'hardhat/config';
import hardhatEthers from '@nomicfoundation/hardhat-ethers';

export default defineConfig({
  plugins: [hardhatEthers],
  solidity: {
    version: '0.8.28',
    settings: {
      optimizer: {
        enabled: true,
        runs: 200,
      },
    },
  },
  networks: {
    arcTestnet: {
      type: 'http',
      url: process.env.ARC_TESTNET_RPC_URL || 'https://rpc.testnet.arc.io',
      chainId: 5042002,
      accounts: process.env.ARC_DEPLOYER_PRIVATE_KEY ? [process.env.ARC_DEPLOYER_PRIVATE_KEY] : [],
    },
  },
});
