// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

interface ILoanManagerBridge {
    function repayOnBehalf(address borrower, uint256 amount) external;
}

/// @title TransitionGateway
/// @notice Hardened Hybrid INR <-> USDC bridge with:
///         1) In-contract settlementFloatUsdc escrow (keepers only submit lightweight attestations).
///         2) 2-of-3 Keeper quorum for NPCI / e-NACH settlement verification.
///         3) Non-freezing repayments during FX spikes + fxBufferUsdc spread absorption.
contract TransitionGateway is ReentrancyGuard {
    using SafeERC20 for IERC20;
    using Math for uint256;

    uint256 public constant WAD = 1e18;
    uint256 public constant BPS = 10_000;
    uint256 public constant MAX_FX_DEVIATION_BPS = 150; // 1.5% delta_max guard
    uint256 public constant MAX_HAIRCUT_BPS = 500;      // 5.0% eta_FX ceiling
    uint256 public constant DEPEG_FLOOR_WAD = 0.985e18; // $0.985 USDC/USD depeg threshold

    enum RampProvider { OnMeta, Transak, Xflow }

    IERC20 public immutable usdc;
    ILoanManagerBridge public immutable loanManager;
    address public owner;

    uint256 public fxRateWad = 845e17;       // 84.5 INR per USDC (1e18)
    uint256 public rampFeeBps = 50;          // 0.5% f_ramp
    uint256 public tdsBps = 100;             // 1.0% tau_TDS on direct VDA legs
    uint256 public fxHaircutBps = 300;       // 3.0% eta_FX volatility haircut
    uint256 public fxBufferUsdc;
    uint256 public settlementFloatUsdc;
    bool public fxFrozen;
    bool public depegPaused;
    uint256 public usdcUsdPriceWad = 1e18;
    RampProvider public activeRamp = RampProvider.OnMeta;

    mapping(address => bool) public isKeeper;
    uint256 public keeperThreshold = 2;
    mapping(bytes32 => mapping(address => bool)) public settlementVotes;
    mapping(bytes32 => uint256) public settlementVoteCount;
    mapping(bytes32 => bool) public settlementExecuted;

    mapping(address => uint8) public mandateBounces;
    mapping(address => uint256) public defaultEligibleAt;

    event FxUpdated(uint256 oldRateWad, uint256 newRateWad, bool frozen);
    event UsdcPegUpdated(uint256 priceWad, bool depegPaused);
    event FxBufferFunded(address indexed funder, uint256 amount);
    event SettlementFloatFunded(address indexed funder, uint256 amount);
    event RampFailover(RampProvider indexed fromRamp, RampProvider indexed toRamp);
    event InrDisbursalQuoted(address indexed borrower, RampProvider indexed ramp, uint256 usdcAmount, uint256 inrAmount6, bool nbfcWrapped);
    event MandateSettlementVoted(bytes32 indexed mandateId, address indexed keeper, uint256 votes);
    event MandateRepaymentSettled(address indexed borrower, bytes32 indexed mandateId, uint256 inrAmount6, uint256 usdcSettled, uint256 bufferUsed);
    event MandateBounceRecorded(address indexed borrower, uint8 consecutiveBounces, uint256 defaultEligibleAt);

    modifier onlyOwner() {
        require(msg.sender == owner, "ONLY_OWNER");
        _;
    }

    modifier onlyKeeper() {
        require(isKeeper[msg.sender], "ONLY_KEEPER");
        _;
    }

    constructor(address _usdc, address _loanManager, address[3] memory _keepers) {
        usdc = IERC20(_usdc);
        loanManager = ILoanManagerBridge(_loanManager);
        owner = msg.sender;
        for (uint256 i = 0; i < 3; i++) {
            require(_keepers[i] != address(0), "ZERO_KEEPER");
            isKeeper[_keepers[i]] = true;
        }
    }

    function fundFxBuffer(uint256 amount) external {
        usdc.safeTransferFrom(msg.sender, address(this), amount);
        fxBufferUsdc += amount;
        emit FxBufferFunded(msg.sender, amount);
    }

    function fundSettlementFloat(uint256 amount) external {
        usdc.safeTransferFrom(msg.sender, address(this), amount);
        settlementFloatUsdc += amount;
        emit SettlementFloatFunded(msg.sender, amount);
    }

    function updateUsdcPeg(uint256 newPriceWad) external onlyOwner {
        usdcUsdPriceWad = newPriceWad;
        depegPaused = newPriceWad < DEPEG_FLOOR_WAD;
        if (depegPaused) fxFrozen = true;
        emit UsdcPegUpdated(newPriceWad, depegPaused);
    }

    function updateFxRate(uint256 newRateWad) external onlyOwner {
        require(newRateWad > 0, "ZERO_FX");
        uint256 diff = newRateWad > fxRateWad ? newRateWad - fxRateWad : fxRateWad - newRateWad;
        uint256 devBps = diff.mulDiv(BPS, fxRateWad);
        if (devBps > MAX_FX_DEVIATION_BPS) {
            fxFrozen = true;
            emit FxUpdated(fxRateWad, newRateWad, true);
            return;
        }
        uint256 old = fxRateWad;
        fxRateWad = newRateWad;
        fxFrozen = false;
        emit FxUpdated(old, newRateWad, false);
    }

    function failoverRamp(RampProvider nextRamp) external onlyOwner {
        RampProvider prev = activeRamp;
        activeRamp = nextRamp;
        emit RampFailover(prev, nextRamp);
    }

    function quoteDisbursalINR(uint256 usdcAmount6) public view returns (uint256 inrAmount6) {
        uint256 grossInr6 = usdcAmount6.mulDiv(fxRateWad, WAD);
        inrAmount6 = grossInr6.mulDiv(BPS - rampFeeBps, BPS);
    }

    function quoteRepaymentUSDC(uint256 inrAmount6, bool isNbfcWrapped) public view returns (uint256 usdcAmount6) {
        uint256 effTds = isNbfcWrapped ? 0 : tdsBps;
        uint256 grossUsdc6 = inrAmount6.mulDiv(WAD, fxRateWad);
        usdcAmount6 = grossUsdc6.mulDiv(BPS - rampFeeBps - effTds, BPS);
    }

    function requestInrDisbursal(uint256 usdcAmount6, bool nbfcWrapped) external nonReentrant returns (uint256 inrAmount6) {
        require(!depegPaused, "USDC_DEPEG_PAUSED");
        require(!fxFrozen, "FX_BREACH_NEW_DISBURSAL_FROZEN");
        inrAmount6 = quoteDisbursalINR(usdcAmount6);
        emit InrDisbursalQuoted(msg.sender, activeRamp, usdcAmount6, inrAmount6, nbfcWrapped);
    }

    /// @notice 2-of-3 Keeper quorum settlement pulling baseUsdc from pre-funded settlementFloatUsdc escrow
    function approveAndSettleMandate(
        address borrower,
        uint256 inrAmount6,
        bytes32 mandateId,
        bool isNbfcWrapped
    ) external onlyKeeper nonReentrant {
        bytes32 settlementKey = keccak256(abi.encodePacked(borrower, inrAmount6, mandateId, isNbfcWrapped));
        require(!settlementExecuted[settlementKey], "ALREADY_SETTLED");
        require(!settlementVotes[settlementKey][msg.sender], "ALREADY_VOTED");

        settlementVotes[settlementKey][msg.sender] = true;
        settlementVoteCount[settlementKey] += 1;
        emit MandateSettlementVoted(mandateId, msg.sender, settlementVoteCount[settlementKey]);

        if (settlementVoteCount[settlementKey] >= keeperThreshold) {
            uint256 baseUsdc = quoteRepaymentUSDC(inrAmount6, isNbfcWrapped);
            require(settlementFloatUsdc >= baseUsdc, "INSUFFICIENT_SETTLEMENT_FLOAT");
            settlementExecuted[settlementKey] = true;
            settlementFloatUsdc -= baseUsdc;

            uint256 bufferTopUp = 0;
            if (fxFrozen && fxBufferUsdc > 0) {
                uint256 idealTopUp = baseUsdc.mulDiv(fxHaircutBps, BPS);
                bufferTopUp = idealTopUp > fxBufferUsdc ? fxBufferUsdc : idealTopUp;
                fxBufferUsdc -= bufferTopUp;
            }
            uint256 totalUsdc = baseUsdc + bufferTopUp;
            usdc.forceApprove(address(loanManager), totalUsdc);
            loanManager.repayOnBehalf(borrower, totalUsdc);

            mandateBounces[borrower] = 0;
            defaultEligibleAt[borrower] = 0;
            emit MandateRepaymentSettled(borrower, mandateId, inrAmount6, totalUsdc, bufferTopUp);
        }
    }

    function recordMandateBounce(address borrower) external onlyKeeper {
        mandateBounces[borrower] += 1;
        if (mandateBounces[borrower] >= 2 && defaultEligibleAt[borrower] == 0) {
            defaultEligibleAt[borrower] = block.timestamp + 48 hours;
        }
        emit MandateBounceRecorded(borrower, mandateBounces[borrower], defaultEligibleAt[borrower]);
    }

    event AtomicDvPSettled(address indexed borrower, bytes32 indexed dltTxHash, uint256 tokenAmount6, uint256 usdcSettled);

    /// @notice Zero-fee atomic DvP settlement for programmable CBDC (e-Rupee) or bank deposit tokens
    function settleAtomicDvP(address borrower, uint256 inrTokenAmount6, bytes32 dltTxHash) external onlyKeeper nonReentrant {
        uint256 usdcSettled = inrTokenAmount6.mulDiv(WAD, fxRateWad); // 0% rampFee & 0% TDS
        require(settlementFloatUsdc >= usdcSettled, "INSUFFICIENT_SETTLEMENT_FLOAT");
        settlementFloatUsdc -= usdcSettled;
        usdc.forceApprove(address(loanManager), usdcSettled);
        loanManager.repayOnBehalf(borrower, usdcSettled);
        emit AtomicDvPSettled(borrower, dltTxHash, inrTokenAmount6, usdcSettled);
    }
}
