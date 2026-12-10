// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {CreditRegistry} from "./CreditRegistry.sol";
import {Circle} from "./Circle.sol";
import {TrancheVault} from "./TrancheVault.sol";

interface IFxBufferTarget {
    function fundFxBuffer(uint256 amount) external;
    function depegPaused() external view returns (bool);
}

/// @title LoanManager
/// @notice Core PoCC engine: O(1) accrual index, Reserve-backed leverage, 5-tier waterfall & keeper bounty.
contract LoanManager is ReentrancyGuard {
    using SafeERC20 for IERC20;
    using Math for uint256;

    uint256 public constant WAD = 1e18;
    uint256 public constant BPS = 10_000;
    uint256 public constant GRACE_PERIOD = 48 hours;
    uint256 public constant MIN_KEEPER_BOUNTY_BPS = 20;  // 0.2% Dutch-auction start
    uint256 public constant MAX_KEEPER_BOUNTY_BPS = 150; // 1.5% Dutch-auction cap
    uint256 public constant BOUNTY_RAMP_WINDOW = 1 hours;
    uint256 public constant RESERVE_FEE_BPS = 2_000; // 20% of interest to Reserve
    uint256 public constant MAX_UTILIZATION_BPS = 8_500; // 85% cap -> 15% Senior exit buffer
    uint256 public constant MAX_SOURCE_EXPOSURE_BPS = 3_500; // 35% max Junior+Senior per source

    IERC20 public immutable usdc;
    CreditRegistry public immutable registry;
    Circle public immutable circle;
    TrancheVault public immutable juniorVault;
    TrancheVault public immutable seniorVault;

    uint256 public protocolReserve;
    uint256 public totalActiveUnbackedExcess;
    uint256 public accrualIndexWad = 1e18;
    uint256 public lastAccrualTs;
    address public owner;
    address public transitionGateway;

    struct Loan {
        uint256 principal;
        uint256 collateral;
        uint256 bond;
        uint256 fundedJunior;
        uint256 fundedSenior;
        uint256 unbackedExcess;
        uint256 entryIndexWad;
        uint256 startTs;
        uint256 dueTs;
        bool active;
    }

    mapping(address => Loan) public loans;
    mapping(bytes32 => uint256) public sourceDebt;
    mapping(address => bytes32) public borrowerSource;

    event Borrowed(address indexed borrower, uint256 principal, uint256 collateral, uint256 bond, uint256 unbackedExcess);
    event Repaid(address indexed borrower, uint256 principalPaid, uint256 interestPaid);
    event DefaultTriggered(address indexed borrower, address indexed keeper, uint256 seniorLoss, uint256 juniorLoss);

    constructor(
        address _usdc,
        address _registry,
        address _circle,
        address _juniorVault,
        address _seniorVault
    ) {
        usdc = IERC20(_usdc);
        registry = CreditRegistry(_registry);
        circle = Circle(_circle);
        juniorVault = TrancheVault(_juniorVault);
        seniorVault = TrancheVault(_seniorVault);
        owner = msg.sender;
        lastAccrualTs = block.timestamp;
    }

    function setTransitionGateway(address _gw) external {
        require(msg.sender == owner && _gw != address(0), "INVALID_GW");
        transitionGateway = _gw;
    }

    function fundReserve(uint256 amount) external {
        usdc.safeTransferFrom(msg.sender, address(this), amount);
        protocolReserve += amount;
    }

    function accrueGlobal() public {
        uint256 dt = block.timestamp - lastAccrualTs;
        if (dt == 0) return;
        uint256 rateWad = seniorVault.borrowRateWad();
        accrualIndexWad += accrualIndexWad.mulDiv(rateWad * dt, 365 days * WAD);
        lastAccrualTs = block.timestamp;
    }

    function creditLimit(address borrower, uint256 bond, uint256 feesPaid) public view returns (uint256 limit, uint256 cBps, uint256 alphaBps) {
        cBps = registry.collateralRatioBps(borrower);
        alphaBps = seniorVault.isStressMode() ? BPS : registry.reserveMultiplierBps(borrower);
        uint256 circleStake = circle.totalVouchedFor(borrower);
        uint256 effectiveCircle = circleStake.mulDiv(alphaBps, BPS);
        limit = (bond + feesPaid + effectiveCircle).mulDiv(BPS, BPS - cBps);
    }

    /// @notice Hybrid INR-USDC Credit Limit: L_{i,hybrid} = (1 - eta_FX) * L_i(AA_cashflow)
    function hybridCreditLimit(
        address borrower,
        uint256 bond,
        uint256 aaMonthlyUsdc6,
        uint256 fxHaircutBps
    ) external view returns (uint256 hybridLimit, uint256 cBps, uint256 alphaBps) {
        require(fxHaircutBps <= 500, "HAIR_CUT_TOO_HIGH");
        cBps = registry.collateralRatioBps(borrower);
        alphaBps = seniorVault.isStressMode() ? BPS : registry.reserveMultiplierBps(borrower);
        uint256 circleStake = circle.totalVouchedFor(borrower);
        uint256 aaPledge = aaMonthlyUsdc6.mulDiv(6000, BPS); // gamma = 0.60
        uint256 base = (bond + circleStake + aaPledge).mulDiv(BPS, cBps).mulDiv(alphaBps, BPS);
        hybridLimit = base.mulDiv(BPS - fxHaircutBps, BPS);
    }

    function borrow(uint256 amount, uint256 bond, uint256 tenor) external {
        borrowWithSource(amount, bond, tenor, keccak256("DEFAULT"));
    }

    function borrowWithSource(uint256 amount, uint256 bond, uint256 tenor, bytes32 sourceId) public nonReentrant {
        accrueGlobal();
        if (transitionGateway != address(0)) require(!IFxBufferTarget(transitionGateway).depegPaused(), "USDC_DEPEG_PAUSED");
        require(!loans[msg.sender].active && amount > 0 && tenor >= 7 days, "INVALID_LOAN");
        (uint256 maxLimit, uint256 cBps, uint256 alphaBps) = creditLimit(msg.sender, bond, 0);
        require(amount <= maxLimit, "EXCEEDS_CREDIT_LIMIT");

        uint256 coll = amount.mulDiv(cBps, BPS);
        uint256 circleStake = circle.totalVouchedFor(msg.sender);
        uint256 unbacked = alphaBps > BPS ? circleStake.mulDiv(alphaBps - BPS, BPS) : 0;
        uint256 juniorBuffer = juniorVault.totalAssets() / 2;
        require(totalActiveUnbackedExcess + unbacked <= protocolReserve + juniorBuffer, "RESERVE_CAP_EXCEEDED");

        usdc.safeTransferFrom(msg.sender, address(this), coll + bond);
        totalActiveUnbackedExcess += unbacked;

        uint256 totalAssets = seniorVault.totalAssets() + juniorVault.totalAssets();
        uint256 idleBefore = usdc.balanceOf(address(seniorVault)) + usdc.balanceOf(address(juniorVault));
        require(idleBefore >= amount, "INSUFFICIENT_VAULT_LIQUIDITY");
        uint256 idleAfter = idleBefore - amount;
        require(totalAssets == 0 || (totalAssets - idleAfter).mulDiv(BPS, totalAssets) <= MAX_UTILIZATION_BPS, "UTILIZATION_CAP_85");
        require(totalAssets == 0 || (sourceDebt[sourceId] + amount).mulDiv(BPS, totalAssets) <= MAX_SOURCE_EXPOSURE_BPS, "SOURCE_EXPOSURE_CAP_35");
        sourceDebt[sourceId] += amount;
        borrowerSource[msg.sender] = sourceId;
        if (circle.isMember(msg.sender)) circle.recordBorrowState(true);
        uint256 jrAvail = usdc.balanceOf(address(juniorVault));
        uint256 fromJr = amount > jrAvail ? jrAvail : amount;
        uint256 fromSr = amount - fromJr;

        if (fromJr > 0) juniorVault.lendOut(msg.sender, fromJr);
        if (fromSr > 0) seniorVault.lendOut(msg.sender, fromSr);

        loans[msg.sender] = Loan({
            principal: amount,
            collateral: coll,
            bond: bond,
            fundedJunior: fromJr,
            fundedSenior: fromSr,
            unbackedExcess: unbacked,
            entryIndexWad: accrualIndexWad,
            startTs: block.timestamp,
            dueTs: block.timestamp + tenor,
            active: true
        });
        emit Borrowed(msg.sender, amount, coll, bond, unbacked);
    }


    /// @notice Allows TransitionGateway (UPI Autopay / e-NACH bridge) to repay on behalf of borrower
    function repayOnBehalf(address borrower, uint256 amount) external nonReentrant {
        require(transitionGateway == address(0) || msg.sender == transitionGateway, "ONLY_GATEWAY");
        accrueGlobal();
        Loan storage ln = loans[borrower];
        require(ln.active && amount > 0, "NO_ACTIVE_LOAN");
        uint256 accrued = ln.principal.mulDiv(accrualIndexWad, ln.entryIndexWad) - ln.principal;
        uint256 totalOwed = ln.principal + accrued;
        uint256 pay = amount > totalOwed ? totalOwed : amount;
        usdc.safeTransferFrom(msg.sender, address(this), pay);
        uint256 interestPaid = pay > accrued ? accrued : pay;
        uint256 principalPaid = pay - interestPaid;
        uint256 resCut = interestPaid.mulDiv(RESERVE_FEE_BPS, BPS);
        uint256 fxHedgeCut = (transitionGateway != address(0) && resCut >= 10) ? resCut / 10 : 0;
        if (fxHedgeCut > 0) {
            usdc.forceApprove(transitionGateway, fxHedgeCut);
            IFxBufferTarget(transitionGateway).fundFxBuffer(fxHedgeCut);
        }
        protocolReserve += (resCut - fxHedgeCut);
        if (interestPaid > resCut) {
            uint256 netInt = interestPaid - resCut;
            uint256 jrAssets = juniorVault.totalAssets();
            uint256 srAssets = seniorVault.totalAssets();
            // Dynamic Junior spread multiplier: 4x when Junior < 15% of Senior, 3x < 25%, 2x otherwise
            uint256 jrMult = (srAssets > 0 && jrAssets.mulDiv(BPS, srAssets) < 1500) ? 4 : ((srAssets > 0 && jrAssets.mulDiv(BPS, srAssets) < 2500) ? 3 : 2);
            uint256 jrWeight = ln.fundedJunior * jrMult;
            uint256 srWeight = ln.fundedSenior;
            uint256 toSrInt = (jrWeight + srWeight) > 0 ? netInt.mulDiv(srWeight, jrWeight + srWeight) : netInt;
            uint256 toJrInt = netInt - toSrInt;
            if (toSrInt > 0) usdc.safeTransfer(address(seniorVault), toSrInt);
            if (toJrInt > 0) usdc.safeTransfer(address(juniorVault), toJrInt);
        }
        if (principalPaid > 0) {
            uint256 toSr = principalPaid.mulDiv(ln.fundedSenior, ln.principal);
            uint256 toJr = principalPaid - toSr;
            if (toSr > 0) { usdc.safeTransfer(address(seniorVault), toSr); seniorVault.recordRepayment(toSr); ln.fundedSenior -= toSr; }
            if (toJr > 0) { usdc.safeTransfer(address(juniorVault), toJr); juniorVault.recordRepayment(toJr); ln.fundedJunior -= toJr; }
            ln.principal -= principalPaid;
        }
        ln.entryIndexWad = accrualIndexWad;
        if (ln.principal == 0) {
            ln.active = false;
            bytes32 sid = borrowerSource[msg.sender];
            sourceDebt[sid] = sourceDebt[sid] > pay ? sourceDebt[sid] - pay : 0;
            if (circle.isMember(msg.sender)) circle.recordBorrowState(false);
            totalActiveUnbackedExcess -= ln.unbackedExcess;
            usdc.safeTransfer(borrower, ln.collateral + ln.bond);
            registry.recordOutcome(borrower, pay, block.timestamp - ln.startTs, block.timestamp <= ln.dueTs + GRACE_PERIOD);
        }
        emit Repaid(borrower, principalPaid, interestPaid);
    }

    function repay(uint256 amount) external nonReentrant {
        accrueGlobal();
        Loan storage ln = loans[msg.sender];
        require(ln.active && amount > 0, "NO_ACTIVE_LOAN");

        uint256 accrued = ln.principal.mulDiv(accrualIndexWad, ln.entryIndexWad) - ln.principal;
        uint256 totalOwed = ln.principal + accrued;
        uint256 pay = amount > totalOwed ? totalOwed : amount;
        usdc.safeTransferFrom(msg.sender, address(this), pay);

        uint256 interestPaid = pay > accrued ? accrued : pay;
        uint256 principalPaid = pay - interestPaid;

        uint256 resCut = interestPaid.mulDiv(RESERVE_FEE_BPS, BPS);
        uint256 fxHedgeCut = (transitionGateway != address(0) && resCut >= 10) ? resCut / 10 : 0;
        if (fxHedgeCut > 0) {
            usdc.forceApprove(transitionGateway, fxHedgeCut);
            IFxBufferTarget(transitionGateway).fundFxBuffer(fxHedgeCut);
        }
        protocolReserve += (resCut - fxHedgeCut);
        if (interestPaid > resCut) {
            uint256 netInt = interestPaid - resCut;
            uint256 jrAssets = juniorVault.totalAssets();
            uint256 srAssets = seniorVault.totalAssets();
            // Dynamic Junior spread multiplier: 4x when Junior < 15% of Senior, 3x < 25%, 2x otherwise
            uint256 jrMult = (srAssets > 0 && jrAssets.mulDiv(BPS, srAssets) < 1500) ? 4 : ((srAssets > 0 && jrAssets.mulDiv(BPS, srAssets) < 2500) ? 3 : 2);
            uint256 jrWeight = ln.fundedJunior * jrMult;
            uint256 srWeight = ln.fundedSenior;
            uint256 toSrInt = (jrWeight + srWeight) > 0 ? netInt.mulDiv(srWeight, jrWeight + srWeight) : netInt;
            uint256 toJrInt = netInt - toSrInt;
            if (toSrInt > 0) usdc.safeTransfer(address(seniorVault), toSrInt);
            if (toJrInt > 0) usdc.safeTransfer(address(juniorVault), toJrInt);
        }

        if (principalPaid > 0) {
            uint256 toSr = principalPaid.mulDiv(ln.fundedSenior, ln.principal);
            uint256 toJr = principalPaid - toSr;
            if (toSr > 0) {
                usdc.safeTransfer(address(seniorVault), toSr);
                seniorVault.recordRepayment(toSr);
                ln.fundedSenior -= toSr;
            }
            if (toJr > 0) {
                usdc.safeTransfer(address(juniorVault), toJr);
                juniorVault.recordRepayment(toJr);
                ln.fundedJunior -= toJr;
            }
            ln.principal -= principalPaid;
        }
        ln.entryIndexWad = accrualIndexWad;

        if (ln.principal == 0) {
            ln.active = false;
            bytes32 sid = borrowerSource[msg.sender];
            sourceDebt[sid] = sourceDebt[sid] > pay ? sourceDebt[sid] - pay : 0;
            if (circle.isMember(msg.sender)) circle.recordBorrowState(false);
            totalActiveUnbackedExcess -= ln.unbackedExcess;
            usdc.safeTransfer(msg.sender, ln.collateral + ln.bond);
            registry.recordOutcome(msg.sender, pay, block.timestamp - ln.startTs, block.timestamp <= ln.dueTs + GRACE_PERIOD);
        }
        emit Repaid(msg.sender, principalPaid, interestPaid);
    }

    /// @notice 5-Tier Loss Waterfall: Borrower -> Circle -> Reserve -> Junior -> Senior
    function triggerDefault(address borrower) external nonReentrant {
        accrueGlobal();
        Loan storage ln = loans[borrower];
        require(ln.active && block.timestamp > ln.dueTs + GRACE_PERIOD, "NOT_DEFAULTED");

        uint256 elapsed = block.timestamp - (ln.dueTs + GRACE_PERIOD);
        uint256 ramp = elapsed >= BOUNTY_RAMP_WINDOW ? BOUNTY_RAMP_WINDOW : elapsed;
        uint256 bountyBps = MIN_KEEPER_BOUNTY_BPS + (MAX_KEEPER_BOUNTY_BPS - MIN_KEEPER_BOUNTY_BPS).mulDiv(ramp, BOUNTY_RAMP_WINDOW);
        uint256 bounty = ln.bond.mulDiv(bountyBps, BPS);
        if (bounty > 0) usdc.safeTransfer(msg.sender, bounty);

        uint256 recovered = ln.collateral + (ln.bond - bounty);
        uint256 remainingDebt = ln.principal;

        // Tier 2: Slash Circle Micro-CDS
        if (recovered < remainingDebt) {
            recovered += circle.slashBorrowerPool(borrower, remainingDebt - recovered);
        }
        // Tier 3: Protocol Insurance Reserve
        if (recovered < remainingDebt && protocolReserve > 0) {
            uint256 need = remainingDebt - recovered;
            uint256 fromRes = need > protocolReserve ? protocolReserve : need;
            protocolReserve -= fromRes;
            recovered += fromRes;
        }

        // Restore Senior first, then Junior
        uint256 toSr = recovered > ln.fundedSenior ? ln.fundedSenior : recovered;
        if (toSr > 0) {
            usdc.safeTransfer(address(seniorVault), toSr);
            seniorVault.recordRepayment(toSr);
        }
        uint256 srLoss = ln.fundedSenior - toSr;
        if (srLoss > 0) seniorVault.absorbLoss(srLoss);

        uint256 remRec = recovered - toSr;
        uint256 toJr = remRec > ln.fundedJunior ? ln.fundedJunior : remRec;
        if (toJr > 0) {
            usdc.safeTransfer(address(juniorVault), toJr);
            juniorVault.recordRepayment(toJr);
        }
        uint256 jrLoss = ln.fundedJunior - toJr;
        if (jrLoss > 0) juniorVault.absorbLoss(jrLoss);

        ln.active = false;
        totalActiveUnbackedExcess -= ln.unbackedExcess;
        registry.recordOutcome(borrower, ln.principal, block.timestamp - ln.startTs, false);
        emit DefaultTriggered(borrower, msg.sender, srLoss, jrLoss);
    }
}
