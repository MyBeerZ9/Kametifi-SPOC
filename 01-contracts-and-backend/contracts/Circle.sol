// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title Circle (Micro-CDS Peer Underwriting)
/// @notice Peers selectively vouch stake onto specific borrowers in exchange for interest spread.
contract Circle is ReentrancyGuard {
    using SafeERC20 for IERC20;

    IERC20 public immutable usdc;
    address public loanManager;
    address public owner;

    mapping(address => bool) public isMember;
    uint256 public memberCount;

    // Micro-CDS ledger: peer => borrower => vouched USDC (6 dec)
    mapping(address => mapping(address => uint256)) public vouchStake;
    mapping(address => uint256) public totalVouchedFor;
    mapping(address => address[]) private _vouchersOf;
    mapping(address => mapping(address => bool)) private _hasVouched;
    mapping(address => bytes32) public clusterHash;
    uint256 public activeCircleBorrowers;

    event JoinedCircle(address indexed member);
    event Vouched(address indexed peer, address indexed borrower, uint256 amount);
    event Unvouched(address indexed peer, address indexed borrower, uint256 amount);
    event SlashedForBorrower(address indexed borrower, uint256 amountSlashed);

    constructor(address _usdc) {
        usdc = IERC20(_usdc);
        owner = msg.sender;
    }

    function setLoanManager(address _loanManager) external {
        require(msg.sender == owner && loanManager == address(0), "LOCKED");
        loanManager = _loanManager;
    }

    function joinCircle() external {
        require(!isMember[msg.sender], "ALREADY_MEMBER");
        isMember[msg.sender] = true;
        memberCount += 1;
        emit JoinedCircle(msg.sender);
    }

    function setClusterHash(bytes32 _cluster) external {
        clusterHash[msg.sender] = _cluster;
    }

    function effectiveVouchedFor(address borrower) public view returns (uint256 eff) {
        address[] memory peers = _vouchersOf[borrower];
        bytes32 bCluster = clusterHash[borrower];
        for (uint256 i = 0; i < peers.length; i++) {
            uint256 st = vouchStake[peers[i]][borrower];
            if (bCluster != bytes32(0) && clusterHash[peers[i]] == bCluster) {
                eff += (st * 8_000) / 10_000; // 20% same-cluster correlation haircut
            } else {
                eff += st;
            }
        }
    }

    function recordBorrowState(bool opening) external {
        require(msg.sender == loanManager, "ONLY_MANAGER");
        if (opening) {
            if (memberCount >= 3) {
                require((activeCircleBorrowers + 1) * 10_000 <= memberCount * 4_000, "CIRCLE_CONCURRENCY_CAP_40");
            }
            activeCircleBorrowers += 1;
        } else if (activeCircleBorrowers > 0) {
            activeCircleBorrowers -= 1;
        }
    }

    function vouch(address borrower, uint256 amount) external nonReentrant {
        require(isMember[msg.sender] && isMember[borrower], "BOTH_MUST_BE_MEMBERS");
        require(amount > 0, "ZERO_AMOUNT");
        require(vouchStake[borrower][msg.sender] == 0, "RECIPROCAL_VOUCH_BLOCKED");
        usdc.safeTransferFrom(msg.sender, address(this), amount);
        vouchStake[msg.sender][borrower] += amount;
        totalVouchedFor[borrower] += amount;
        if (!_hasVouched[msg.sender][borrower]) {
            _hasVouched[msg.sender][borrower] = true;
            _vouchersOf[borrower].push(msg.sender);
        }
        emit Vouched(msg.sender, borrower, amount);
    }

    function slashBorrowerPool(address borrower, uint256 maxSlash) external nonReentrant returns (uint256 slashed) {
        require(msg.sender == loanManager, "ONLY_MANAGER");
        uint256 available = totalVouchedFor[borrower];
        if (available == 0 || maxSlash == 0) return 0;
        slashed = maxSlash > available ? available : maxSlash;

        address[] storage peers = _vouchersOf[borrower];
        uint256 remaining = slashed;
        for (uint256 i = 0; i < peers.length && remaining > 0; i++) {
            address peer = peers[i];
            uint256 st = vouchStake[peer][borrower];
            if (st == 0) continue;
            uint256 cut = (i == peers.length - 1) ? remaining : (slashed * st) / available;
            if (cut > st) cut = st;
            if (cut > remaining) cut = remaining;
            vouchStake[peer][borrower] -= cut;
            remaining -= cut;
        }
        uint256 actual = slashed - remaining;
        totalVouchedFor[borrower] -= actual;
        usdc.safeTransfer(loanManager, actual);
        emit SlashedForBorrower(borrower, actual);
        return actual;
    }
}
