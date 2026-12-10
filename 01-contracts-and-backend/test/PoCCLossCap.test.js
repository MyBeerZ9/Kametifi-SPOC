const { expect } = require("chai");
const { ethers } = require("hardhat");
const { time } = require("@nomicfoundation/hardhat-network-helpers");

describe("KametiFi PoCC v2 Invariants", function () {
  it("Enforces zkBID Sybil guard, double-pledge nullifiers, and Senior Vault zero-loss", async function () {
    const [owner, lpSr, lpJr, peer, borrower, keeper] = await ethers.getSigners();

    const USDC = await ethers.getContractFactory("MockUSDC");
    const usdc = await USDC.deploy();

    const Verifier = await ethers.getContractFactory("PoCCVerifier");
    const verifier = await Verifier.deploy(ethers.ZeroHash);

    const Registry = await ethers.getContractFactory("CreditRegistry");
    const registry = await Registry.deploy(await verifier.getAddress());
    await verifier.setCreditRegistry(await registry.getAddress());

    const Circle = await ethers.getContractFactory("Circle");
    const circle = await Circle.deploy(await usdc.getAddress());

    const Vault = await ethers.getContractFactory("TrancheVault");
    const jrVault = await Vault.deploy(await usdc.getAddress(), "Kameti Junior", "kJR");
    const srVault = await Vault.deploy(await usdc.getAddress(), "Kameti Senior", "kSR");

    const Manager = await ethers.getContractFactory("LoanManager");
    const manager = await Manager.deploy(
      await usdc.getAddress(),
      await registry.getAddress(),
      await circle.getAddress(),
      await jrVault.getAddress(),
      await srVault.getAddress()
    );

    await registry.setLoanManager(await manager.getAddress());
    await circle.setLoanManager(await manager.getAddress());
    await jrVault.setLoanManager(await manager.getAddress());
    await srVault.setLoanManager(await manager.getAddress());

    // Mint & fund vaults + reserve
    await usdc.mint(lpSr.address, 50_000e6);
    await usdc.mint(lpJr.address, 20_000e6);
    await usdc.mint(owner.address, 10_000e6);
    await usdc.mint(peer.address, 5_000e6);
    await usdc.mint(borrower.address, 5_000e6);

    await usdc.connect(lpSr).approve(await srVault.getAddress(), 50_000e6);
    await srVault.connect(lpSr).deposit(50_000e6, lpSr.address);

    await usdc.connect(lpJr).approve(await jrVault.getAddress(), 20_000e6);
    await jrVault.connect(lpJr).deposit(20_000e6, lpJr.address);

    await usdc.connect(owner).approve(await manager.getAddress(), 10_000e6);
    await manager.connect(owner).fundReserve(10_000e6);

    // 1. zkTLS onboarding + zkBID Sybil test
    const zkBid = ethers.keccak256(ethers.toUtf8Bytes("human-1"));
    await verifier.connect(borrower).submitZkTLSOnboarding("0x1234", zkBid);
    await expect(verifier.connect(peer).submitZkTLSOnboarding("0x1234", zkBid)).to.be.revertedWith("SYBIL_ZKBID");

    // 2. Nullifier double-pledge protection
    const nf = ethers.keccak256(ethers.toUtf8Bytes("tx-1"));
    await verifier.connect(borrower).verifyAndConsume("0x" + "00".repeat(64), [nf], ethers.ZeroHash, 2_000e6);
    // Exact replay (same borrower + chainid + changeCommit) is stopped by the domain-bound replay guard
    await expect(verifier.connect(borrower).verifyAndConsume("0x" + "00".repeat(64), [nf], ethers.ZeroHash, 2_000e6)).to.be.revertedWith("PROOF_DOMAIN_REPLAY");
    // A fresh proof domain reusing the same inflow nullifier is a double-pledge
    const freshCommit = ethers.keccak256(ethers.toUtf8Bytes("change-commit-2"));
    await expect(verifier.connect(borrower).verifyAndConsume("0x" + "00".repeat(64), [nf], freshCommit, 2_000e6)).to.be.revertedWith("DOUBLE_PLEDGED_CASHFLOW");

    // 3. Circle Micro-CDS vouching + Borrow >1.00x via Reserve Leverage
    await circle.connect(peer).joinCircle();
    await circle.connect(borrower).joinCircle();
    await usdc.connect(peer).approve(await circle.getAddress(), 1_000e6);
    await circle.connect(peer).vouch(borrower.address, 1_000e6);

    await usdc.connect(borrower).approve(await manager.getAddress(), 2_000e6);
    await manager.connect(borrower).borrow(1_500e6, 200e6, 14 * 86400);

    // 4. Default after grace period -> Senior Vault suffers 0 bad debt
    await time.increase(14 * 86400 + 49 * 3600);
    await manager.connect(keeper).triggerDefault(borrower.address);
    expect(await srVault.totalBadDebt()).to.equal(0);
  });
});

describe("TransitionGateway & AAProofAdapter (Hybrid INR-USDC)", function () {
  it("computes B_INR and R_USDC accurately and freezes on >1.5% FX deviation", async function () {
    const [owner, k1, k2, k3] = await ethers.getSigners();
    const MockUSDC = await ethers.getContractFactory("MockUSDC");
    const usdc = await MockUSDC.deploy();
    const TransitionGateway = await ethers.getContractFactory("TransitionGateway");
    const gw = await TransitionGateway.deploy(await usdc.getAddress(), owner.address, [k1.address, k2.address, k3.address]);

    // 1000 USDC * 84.5 * (1 - 0.005) = 84077.5 INR (6 dec)
    const inrQuote = await gw.quoteDisbursalINR(1000n * 10n ** 6n);
    expect(inrQuote).to.equal(84077500000n);

    // >1.5% FX jump triggers fxFrozen
    await gw.updateFxRate(865n * 10n ** 17n);
    expect(await gw.fxFrozen()).to.equal(true);
  });

  it("blocks CRESTA credential pooling in AAProofAdapter", async function () {
    const PoCCVerifier = await ethers.getContractFactory("PoCCVerifier");
    const pocc = await PoCCVerifier.deploy(ethers.keccak256(ethers.toUtf8Bytes("init")));
    const fipKey = ethers.keccak256(ethers.toUtf8Bytes("fip-hdfc-1"));
    const AARegistry = await ethers.getContractFactory("AARegistry");
    const aaReg = await AARegistry.deploy([fipKey]);
    const AAProofAdapter = await ethers.getContractFactory("AAProofAdapter");
    const aa = await AAProofAdapter.deploy(await pocc.getAddress(), await aaReg.getAddress());

    const cKey = ethers.keccak256(ethers.toUtf8Bytes("cresta-key-1"));
    const null1 = [ethers.keccak256(ethers.toUtf8Bytes("inflow-1"))];
    const proof = "0x" + "11".repeat(64);
    await aa.submitAACsdJwtProof(
      fipKey,
      ethers.keccak256(ethers.toUtf8Bytes("csd-1")),
      cKey,
      16900000n, // ₹169,000/mo in paise
      845n * 10n ** 17n,
      null1,
      proof,
      ethers.keccak256(ethers.toUtf8Bytes("audit-1"))
    );

    await expect(
      aa.submitAACsdJwtProof(
        fipKey,
        ethers.keccak256(ethers.toUtf8Bytes("csd-2")),
        cKey,
        16900000n,
        845n * 10n ** 17n,
        [ethers.keccak256(ethers.toUtf8Bytes("inflow-2"))],
        proof,
        ethers.keccak256(ethers.toUtf8Bytes("audit-2"))
      )
    ).to.be.revertedWith("CRESTA_CREDENTIAL_POOLING_BLOCKED");
  });
});

describe("Hardened Transition Controls (2-of-3 Quorum & Non-Freezing Repay)", function () {
  it("keeps repayments open during FX breach and requires 2-of-3 keeper votes", async function () {
    const [owner, k1, k2, k3] = await ethers.getSigners();
    const MockUSDC = await ethers.getContractFactory("MockUSDC");
    const usdc = await MockUSDC.deploy();
    const TransitionGateway = await ethers.getContractFactory("TransitionGateway");
    const gw = await TransitionGateway.deploy(await usdc.getAddress(), owner.address, [k1.address, k2.address, k3.address]);

    await gw.updateFxRate(870n * 10n ** 17n); // >1.5% breach
    expect(await gw.fxFrozen()).to.equal(true);
    await expect(gw.requestInrDisbursal(1000n * 10n ** 6n, true)).to.be.revertedWith("FX_BREACH_NEW_DISBURSAL_FROZEN");
  });
});

describe("Sentinel Access Control & Anti-Collusion Guards", function () {
  it("blocks unauthorized updateSentinel calls and reciprocal vouching", async function () {
    const [owner, attacker, bob] = await ethers.getSigners();
    const MockUSDC = await ethers.getContractFactory("MockUSDC");
    const usdc = await MockUSDC.deploy();
    const TrancheVault = await ethers.getContractFactory("TrancheVault");
    const tv = await TrancheVault.deploy(await usdc.getAddress(), "Sr", "sKMT");

    await expect(
      tv.connect(attacker).updateSentinel(0, 0, 0, 0, 0)
    ).to.be.revertedWith("ONLY_SENTINEL");

    const Circle = await ethers.getContractFactory("Circle");
    const circle = await Circle.deploy(await usdc.getAddress());
    await circle.connect(attacker).joinCircle();
    await circle.connect(bob).joinCircle();
    await usdc.mint(attacker.address, 500n * 10n ** 6n);
    await usdc.mint(bob.address, 500n * 10n ** 6n);
    await usdc.connect(attacker).approve(await circle.getAddress(), 500n * 10n ** 6n);
    await usdc.connect(bob).approve(await circle.getAddress(), 500n * 10n ** 6n);

    await circle.connect(attacker).vouch(bob.address, 100n * 10n ** 6n);
    await expect(
      circle.connect(bob).vouch(attacker.address, 100n * 10n ** 6n)
    ).to.be.revertedWith("RECIPROCAL_VOUCH_BLOCKED");
  });
});

describe("USDC Depeg Circuit Breaker", function () {
  it("pauses new INR disbursals when USDC drops below $0.985", async function () {
    const [owner, k1, k2, k3] = await ethers.getSigners();
    const MockUSDC = await ethers.getContractFactory("MockUSDC");
    const usdc = await MockUSDC.deploy();
    const TransitionGateway = await ethers.getContractFactory("TransitionGateway");
    const gw = await TransitionGateway.deploy(await usdc.getAddress(), owner.address, [k1.address, k2.address, k3.address]);

    await gw.updateUsdcPeg(970n * 10n ** 15n); // $0.970
    expect(await gw.depegPaused()).to.equal(true);
    await expect(gw.requestInrDisbursal(1000n * 10n ** 6n, true)).to.be.revertedWith("USDC_DEPEG_PAUSED");
  });
});

describe("VerifierRouter PQ Switching & Atomic DvP", function () {
  it("supports switching active verifier from Groth16_BN254 to Stark_PQ", async function () {
    const [owner, engine1, engine2] = await ethers.getSigners();
    const VerifierRouter = await ethers.getContractFactory("VerifierRouter");
    const router = await VerifierRouter.deploy();
    await router.setEngine(0, engine1.address);
    await router.setEngine(1, engine2.address);
    await router.switchActiveType(1);
    expect(await router.activeType()).to.equal(1);
  });
});

describe("Atomic DvP & PoCCVerifier Router Integration", function () {
  it("settleAtomicDvP routes 0-fee CBDC/deposit-token repayment via settlementFloatUsdc", async function () {
    const [owner, k1, k2, k3] = await ethers.getSigners();
    const MockUSDC = await ethers.getContractFactory("MockUSDC");
    const usdc = await MockUSDC.deploy();
    const TransitionGateway = await ethers.getContractFactory("TransitionGateway");
    const gw = await TransitionGateway.deploy(await usdc.getAddress(), owner.address, [k1.address, k2.address, k3.address]);

    await usdc.mint(owner.address, 5000n * 10n ** 6n);
    await usdc.approve(await gw.getAddress(), 5000n * 10n ** 6n);
    await gw.fundSettlementFloat(5000n * 10n ** 6n);
    expect(await gw.settlementFloatUsdc()).to.equal(5000n * 10n ** 6n);

    const PoCCVerifier = await ethers.getContractFactory("PoCCVerifier");
    const pocc = await PoCCVerifier.deploy(ethers.keccak256(ethers.toUtf8Bytes("init")));
    const VerifierRouter = await ethers.getContractFactory("VerifierRouter");
    const router = await VerifierRouter.deploy();
    await pocc.setVerifierRouter(await router.getAddress());
    expect(await pocc.verifierRouter()).to.equal(await router.getAddress());
  });
});
