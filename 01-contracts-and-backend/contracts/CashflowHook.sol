// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface ILoanManagerRepay {
    function repay(uint256 amount) external;
}

/// @title CashflowHook
/// @notice ERC-4337 settlement hook that auto-intercepts 10-15% of merchant inflows to stream repayments.
contract CashflowHook {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    IERC20 public immutable usdc;
    address public immutable loanManager;

    mapping(address => uint256) public interceptBps; // e.g., 1200 = 12%

    event InterceptConfigured(address indexed merchant, uint256 bps);
    event SettlementIntercepted(address indexed merchant, uint256 grossInflow, uint256 streamedToLoan);

    constructor(address _usdc, address _loanManager) {
        usdc = IERC20(_usdc);
        loanManager = _loanManager;
    }

    function setInterceptBps(uint256 bps) external {
        require(bps <= 3_000, "MAX_30_PCT");
        interceptBps[msg.sender] = bps;
        emit InterceptConfigured(msg.sender, bps);
    }

    function onMerchantSettlement(address merchant, uint256 inflowAmount) external {
        usdc.safeTransferFrom(msg.sender, address(this), inflowAmount);
        uint256 slice = (inflowAmount * interceptBps[merchant]) / BPS;
        if (slice > 0) {
            usdc.forceApprove(loanManager, slice);
            ILoanManagerRepay(loanManager).repay(slice);
        }
        if (inflowAmount > slice) {
            usdc.safeTransfer(merchant, inflowAmount - slice);
        }
        emit SettlementIntercepted(merchant, inflowAmount, slice);
    }
}
