// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title TrancheVault
/// @notice ERC-4626 Senior/Junior Vault with _decimalsOffset(6), bad-debt accounting, convex IRM & VCS Sentinel.
contract TrancheVault is ERC4626 {
    using Math for uint256;
    using SafeERC20 for IERC20;

    uint256 public constant WAD = 1e18;
    uint256 public constant KINK_U_WAD = 0.80e18;
    uint256 public constant SENTINEL_THRESH_WAD = 0.65e18;

    address public loanManager;
    address public owner;
    address public sentinel;
    uint256 public constant MAX_VCS_STEP_WAD = 0.25e18;
    uint256 public totalPrincipalLent;
    uint256 public totalBadDebt;
    uint256 public vcsMultWad = 1e18;

    event SentinelUpdated(uint256 vcsMultWad, bool stressMode);
    event BadDebtAbsorbed(uint256 amount, uint256 totalBadDebt);

    constructor(IERC20 asset_, string memory name_, string memory symbol_)
        ERC20(name_, symbol_)
        ERC4626(asset_)
    {
        owner = msg.sender;
        sentinel = msg.sender;
    }

    function setSentinel(address _sentinel) external {
        require(msg.sender == owner && _sentinel != address(0), "ONLY_OWNER");
        sentinel = _sentinel;
    }

    function setLoanManager(address _loanManager) external {
        require(msg.sender == owner && loanManager == address(0), "LOCKED");
        loanManager = _loanManager;
    }

    function _decimalsOffset() internal pure override returns (uint8) {
        return 6; // Mitigates ERC-4626 first-depositor inflation attacks
    }

    function totalAssets() public view override returns (uint256) {
        uint256 gross = IERC20(asset()).balanceOf(address(this)) + totalPrincipalLent;
        return gross > totalBadDebt ? gross - totalBadDebt : 0;
    }

    function utilizationWad() public view returns (uint256) {
        uint256 assets = totalAssets();
        return assets == 0 ? 0 : totalPrincipalLent.mulDiv(WAD, assets);
    }

    function borrowRateWad() public view returns (uint256) {
        uint256 u = utilizationWad();
        uint256 r2 = vcsMultWad < SENTINEL_THRESH_WAD ? 0.90e18 : 0.35e18;
        uint256 uCap = u < KINK_U_WAD ? u : KINK_U_WAD;
        uint256 base = 0.04e18 + uint256(0.08e18).mulDiv(uCap, KINK_U_WAD);
        if (u <= KINK_U_WAD) return base;
        uint256 ex = u - KINK_U_WAD;
        return base + r2.mulDiv(ex * ex, 0.04e36); // (1 - 0.80)^2 * 1e36 = 0.04e36
    }

    function isStressMode() external view returns (bool) {
        return vcsMultWad < SENTINEL_THRESH_WAD;
    }

    function updateSentinel(uint256 m1, uint256 m2, uint256 m3, uint256 m4, uint256 m5) external {
        require(msg.sender == sentinel || msg.sender == owner, "ONLY_SENTINEL");
        require(m1 <= WAD && m2 <= WAD && m3 <= WAD && m4 <= WAD && m5 <= WAD, "INVALID_METRIC");
        uint256 prod = m1.mulDiv(m2, WAD).mulDiv(m3, WAD).mulDiv(m4, WAD).mulDiv(m5, WAD);
        if (vcsMultWad > prod && (vcsMultWad - prod) > MAX_VCS_STEP_WAD) {
            prod = vcsMultWad - MAX_VCS_STEP_WAD; // Rate-of-change bound
        }
        vcsMultWad = prod;
        emit SentinelUpdated(prod, prod < SENTINEL_THRESH_WAD);
    }

    function lendOut(address to, uint256 amount) external {
        require(msg.sender == loanManager, "ONLY_MANAGER");
        require(IERC20(asset()).balanceOf(address(this)) >= amount, "INSUFFICIENT_LIQUIDITY");
        totalPrincipalLent += amount;
        IERC20(asset()).safeTransfer(to, amount);
    }

    function recordRepayment(uint256 principalRestored) external {
        require(msg.sender == loanManager, "ONLY_MANAGER");
        totalPrincipalLent = totalPrincipalLent > principalRestored ? totalPrincipalLent - principalRestored : 0;
    }

    function absorbLoss(uint256 lossAmount) external {
        require(msg.sender == loanManager, "ONLY_MANAGER");
        totalPrincipalLent = totalPrincipalLent > lossAmount ? totalPrincipalLent - lossAmount : 0;
        totalBadDebt += lossAmount;
        emit BadDebtAbsorbed(lossAmount, totalBadDebt);
    }

    uint256 public currentEpoch = 1;
    mapping(address => mapping(uint256 => uint256)) public queuedRedeemShares;

    event RedeemQueued(address indexed owner, uint256 indexed epoch, uint256 shares);
    event EpochAdvanced(uint256 newEpoch);
    event QueuedRedeemClaimed(address indexed owner, uint256 indexed epoch, uint256 assets);

    function requestRedeemEpoch(uint256 shares) external returns (uint256 epochId) {
        require(shares > 0 && balanceOf(msg.sender) >= shares, "INVALID_SHARES");
        _transfer(msg.sender, address(this), shares);
        epochId = currentEpoch + 1;
        queuedRedeemShares[msg.sender][epochId] += shares;
        emit RedeemQueued(msg.sender, epochId, shares);
    }

    function advanceEpoch() external {
        require(msg.sender == owner || msg.sender == loanManager, "ONLY_AUTH");
        currentEpoch += 1;
        emit EpochAdvanced(currentEpoch);
    }

    function claimEpochRedemption(uint256 epochId) external returns (uint256 assets) {
        require(epochId <= currentEpoch, "EPOCH_NOT_MATURED");
        uint256 shares = queuedRedeemShares[msg.sender][epochId];
        require(shares > 0, "NOTHING_QUEUED");
        queuedRedeemShares[msg.sender][epochId] = 0;
        assets = previewRedeem(shares);
        require(IERC20(asset()).balanceOf(address(this)) >= assets, "WAIT_NEXT_EPOCH_LIQUIDITY");
        _burn(address(this), shares);
        IERC20(asset()).safeTransfer(msg.sender, assets);
        emit QueuedRedeemClaimed(msg.sender, epochId, assets);
    }
}
