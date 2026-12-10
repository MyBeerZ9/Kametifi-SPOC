const hre = require("hardhat");
const fs = require("fs");
const path = require("path");

async function main() {
  const signers = await hre.ethers.getSigners();
  const deployer = signers[0];
  if (!deployer) throw new Error("No deployer signer. Set DEPLOYER_PRIVATE_KEY in .env");
  // Keepers: extra signers (local/hardhat or KEEPER*_PRIVATE_KEY) else KEEPER*_ADDRESS env vars
  const keeperAddrs = [1, 2, 3].map((i) => signers[i]?.address || process.env[`KEEPER${i}_ADDRESS`]);
  if (keeperAddrs.some((a) => !a || !hre.ethers.isAddress(a))) {
    throw new Error("Need 3 keeper addresses: set KEEPER1..3_PRIVATE_KEY or KEEPER1..3_ADDRESS in .env");
  }
  const net = await hre.ethers.provider.getNetwork();
  console.log("Network:", hre.network.name, "chainId:", net.chainId.toString());
  console.log("Deploying KametiFi PoCC v2 + Hybrid INR-USDC with:", deployer.address);
  if (hre.network.name === "baseSepolia") {
    const bal = await hre.ethers.provider.getBalance(deployer.address);
    console.log("Deployer balance (ETH):", hre.ethers.formatEther(bal));
    if (bal === 0n) throw new Error("Deployer has 0 Base Sepolia ETH - fund it from a faucet first");
  }

  const MockUSDC = await hre.ethers.getContractFactory("MockUSDC");
  const usdc = await MockUSDC.deploy();
  await usdc.waitForDeployment();

  const PoCCVerifier = await hre.ethers.getContractFactory("PoCCVerifier");
  const pocc = await PoCCVerifier.deploy(hre.ethers.keccak256(hre.ethers.toUtf8Bytes("kametifi-init-root")));
  await pocc.waitForDeployment();

  const VerifierRouter = await hre.ethers.getContractFactory("VerifierRouter");
  const router = await VerifierRouter.deploy();
  await router.waitForDeployment();
  await pocc.setVerifierRouter(await router.getAddress());

  // Register RBI-licensed Account Aggregator FIP keys
  const fipKeys = [
    hre.ethers.keccak256(hre.ethers.toUtf8Bytes("RBI_FIP_HDFC_V1")),
    hre.ethers.keccak256(hre.ethers.toUtf8Bytes("RBI_FIP_ICICI_V1")),
    hre.ethers.keccak256(hre.ethers.toUtf8Bytes("RBI_FIP_SBI_V1")),
  ];
  const AARegistry = await hre.ethers.getContractFactory("AARegistry");
  const aaRegistry = await AARegistry.deploy(fipKeys);
  await aaRegistry.waitForDeployment();

  const AAProofAdapter = await hre.ethers.getContractFactory("AAProofAdapter");
  const aaAdapter = await AAProofAdapter.deploy(await pocc.getAddress(), await aaRegistry.getAddress());
  await aaAdapter.waitForDeployment();

  const CreditRegistry = await hre.ethers.getContractFactory("CreditRegistry");
  const registry = await CreditRegistry.deploy(await pocc.getAddress());
  await registry.waitForDeployment();
  await pocc.setCreditRegistry(await registry.getAddress());

  const ZKCreditCredential = await hre.ethers.getContractFactory("ZKCreditCredential");
  const zkCred = await ZKCreditCredential.deploy(
    await registry.getAddress(),
    hre.ethers.keccak256(hre.ethers.toUtf8Bytes("zkcred-init"))
  );
  await zkCred.waitForDeployment();

  const Circle = await hre.ethers.getContractFactory("Circle");
  const circle = await Circle.deploy(await usdc.getAddress());
  await circle.waitForDeployment();

  const TrancheVault = await hre.ethers.getContractFactory("TrancheVault");
  const juniorVault = await TrancheVault.deploy(await usdc.getAddress(), "KametiFi Junior", "jKMT");
  const seniorVault = await TrancheVault.deploy(await usdc.getAddress(), "KametiFi Senior", "sKMT");
  await juniorVault.waitForDeployment();
  await seniorVault.waitForDeployment();

  const LoanManager = await hre.ethers.getContractFactory("LoanManager");
  const loanManager = await LoanManager.deploy(
    await usdc.getAddress(),
    await registry.getAddress(),
    await circle.getAddress(),
    await juniorVault.getAddress(),
    await seniorVault.getAddress()
  );
  await loanManager.waitForDeployment();

  await registry.setLoanManager(await loanManager.getAddress());
  await circle.setLoanManager(await loanManager.getAddress());
  await juniorVault.setLoanManager(await loanManager.getAddress());
  await seniorVault.setLoanManager(await loanManager.getAddress());

  const TransitionGateway = await hre.ethers.getContractFactory("TransitionGateway");
  const gateway = await TransitionGateway.deploy(
    await usdc.getAddress(),
    await loanManager.getAddress(),
    keeperAddrs
  );
  await gateway.waitForDeployment();
  await loanManager.setTransitionGateway(await gateway.getAddress());

  // Pre-fund settlementFloatUsdc escrow (5,000 USDC)
  await usdc.mint(deployer.address, 5_000n * 10n ** 6n);
  await usdc.approve(await gateway.getAddress(), 5_000n * 10n ** 6n);
  await gateway.fundSettlementFloat(5_000n * 10n ** 6n);

  const CashflowHook = await hre.ethers.getContractFactory("CashflowHook");
  const cashflowHook = await CashflowHook.deploy(await usdc.getAddress(), await loanManager.getAddress());
  await cashflowHook.waitForDeployment();

  const addresses = {
    MockUSDC: await usdc.getAddress(),
    PoCCVerifier: await pocc.getAddress(),
    VerifierRouter: await router.getAddress(),
    AARegistry: await aaRegistry.getAddress(),
    AAProofAdapter: await aaAdapter.getAddress(),
    CreditRegistry: await registry.getAddress(),
    ZKCreditCredential: await zkCred.getAddress(),
    Circle: await circle.getAddress(),
    TrancheVault_Junior: await juniorVault.getAddress(),
    TrancheVault_Senior: await seniorVault.getAddress(),
    LoanManager: await loanManager.getAddress(),
    CashflowHook: await cashflowHook.getAddress(),
    TransitionGateway: await gateway.getAddress(),
  };

  // Addresses only - never secrets. Real testnet run -> base-sepolia.json; anything else -> <network>-local.json
  const outName = hre.network.name === "baseSepolia" ? "base-sepolia.json" : `${hre.network.name}-local.json`;
  const outDir = path.join(__dirname, "..", "deployments");
  fs.mkdirSync(outDir, { recursive: true });
  fs.writeFileSync(
    path.join(outDir, outName),
    JSON.stringify(
      { network: hre.network.name, chainId: Number(net.chainId), deployer: deployer.address, keepers: keeperAddrs, contracts: addresses },
      null,
      2
    ) + "\n"
  );
  console.log(addresses);
  console.log(`Deployed all 12 contract types (13 instances: 2 TrancheVaults) + funded 5,000 USDC settlementFloat -> deployments/${outName}`);
}

main().catch((err) => {
  console.error(err);
  process.exitCode = 1;
});
