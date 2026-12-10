require("@nomicfoundation/hardhat-toolbox");
require("dotenv").config();

const keys = [
  process.env.DEPLOYER_PRIVATE_KEY,
  process.env.KEEPER1_PRIVATE_KEY,
  process.env.KEEPER2_PRIVATE_KEY,
  process.env.KEEPER3_PRIVATE_KEY,
].filter(Boolean);

/** @type import('hardhat/config').HardhatUserConfig */
module.exports = {
  solidity: {
    version: "0.8.24",
    settings: { optimizer: { enabled: true, runs: 200 }, evmVersion: "cancun", viaIR: true },
  },
  networks: {
    baseSepolia: {
      url: process.env.BASE_SEPOLIA_RPC || "https://sepolia.base.org",
      chainId: 84532,
      accounts: keys,
    },
  },
};

// Sandbox/offline fallback: use the solcjs build from the `solc` npm package
// when the native compiler binary cannot be downloaded (set USE_SOLCJS=1).
if (process.env.USE_SOLCJS === "1") {
  const { subtask } = require("hardhat/config");
  const { TASK_COMPILE_SOLIDITY_GET_SOLC_BUILD } = require("hardhat/builtin-tasks/task-names");
  subtask(TASK_COMPILE_SOLIDITY_GET_SOLC_BUILD, async (args, hre, runSuper) => {
    if (args.solcVersion === "0.8.24") {
      const compilerPath = require.resolve("solc/soljson.js");
      return { compilerPath, isSolcJs: true, version: "0.8.24", longVersion: "0.8.24+commit.e11b9ed9" };
    }
    return runSuper();
  });
}
