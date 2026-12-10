// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title CreditRegistry
/// @notice Bayesian Beta-Binomial credit scoring with Chernoff-optimal collateral & zkBID Sybil guard.
contract CreditRegistry {
    using Math for uint256;

    uint256 public constant WAD = 1e18;
    uint256 public constant BPS = 10_000;
    uint256 public constant MIN_TENOR = 7 days;

    // Chernoff schedule defaults: c_i = clip(1.50*(1 - r_i) + 0.15*A_s + 0.20, 0.20, 0.90)
    uint256 public constant KAPPA_0_BPS = 15_000;
    uint256 public constant TAU_ANON_BPS = 1_500;
    uint256 public constant C_MIN_BPS = 2_000;
    uint256 public constant C_MAX_BPS = 9_000;

    // Reserve leverage: alpha_res = 1 + 0.60 * max(0, (r_i - 0.60) / 0.40)
    uint256 public constant R_THRESH_WAD = 0.60e18;
    uint256 public constant LAMBDA_MAX_BPS = 6_000;

    struct Profile {
        uint64 a;           // failure weight (x100)
        uint64 b;           // success weight (x100)
        uint64 anonymity;   // 0 (verified) .. 10000 (100% anon)
        bool zkVerified;
    }

    mapping(address => Profile) public profiles;
    mapping(bytes32 => bool) public usedZkBidNullifier;

    address public loanManager;
    address public immutable poccVerifier;
    address public owner;

    event PriorSet(address indexed user, bool zkVerified, uint64 a, uint64 b);
    event ScoreUpdated(address indexed user, uint256 reliabilityWad, uint256 collateralBps);

    constructor(address _poccVerifier) {
        owner = msg.sender;
        poccVerifier = _poccVerifier;
    }

    function setLoanManager(address _loanManager) external {
        require(msg.sender == owner && loanManager == address(0), "LOCKED");
        loanManager = _loanManager;
    }

    function setPriorFromZkTLS(address user, bytes32 zkBidNullifier) external {
        require(msg.sender == poccVerifier, "ONLY_VERIFIER");
        require(!usedZkBidNullifier[zkBidNullifier], "SYBIL_ZKBID");
        usedZkBidNullifier[zkBidNullifier] = true;
        profiles[user] = Profile({a: 200, b: 1800, anonymity: 0, zkVerified: true}); // r_0 = 0.90
        emit PriorSet(user, true, 200, 1800);
    }

    function recordOutcome(address user, uint256 principalUsd6, uint256 duration, bool onTime) external {
        require(msg.sender == loanManager, "ONLY_MANAGER");
        Profile storage p = profiles[user];
        if (p.a == 0 && p.b == 0) {
            p.a = 500;
            p.b = 500;
            p.anonymity = 10_000; // anonymous default r_0 = 0.50
        }
        if (onTime) {
            if (duration < MIN_TENOR) return; // Anti-wash-borrowing guard
            uint256 w = principalUsd6 / 1e6;
            if (w > 500) w = 500;
            if (w == 0) w = 10;
            p.b += uint64(w);
        } else {
            p.a += 1200; // Steep Bayesian penalty on missed stream / default
        }
        emit ScoreUpdated(user, reliabilityWad(user), collateralRatioBps(user));
    }

    function reliabilityWad(address user) public view returns (uint256) {
        Profile memory p = profiles[user];
        if (p.a == 0 && p.b == 0) return 0.50e18;
        return uint256(p.b).mulDiv(WAD, uint256(p.a) + uint256(p.b));
    }

    function collateralRatioBps(address user) public view returns (uint256) {
        Profile memory p = profiles[user];
        uint256 r = reliabilityWad(user);
        uint256 anon = (p.a == 0 && p.b == 0) ? BPS : uint256(p.anonymity);
        uint256 cRaw = KAPPA_0_BPS.mulDiv(WAD - r, WAD) + TAU_ANON_BPS.mulDiv(anon, BPS) + C_MIN_BPS;
        if (cRaw < C_MIN_BPS) return C_MIN_BPS;
        if (cRaw > C_MAX_BPS) return C_MAX_BPS;
        return cRaw;
    }

    function reserveMultiplierBps(address user) public view returns (uint256) {
        uint256 r = reliabilityWad(user);
        if (r <= R_THRESH_WAD) return BPS; // 1.00x
        return BPS + LAMBDA_MAX_BPS.mulDiv(r - R_THRESH_WAD, WAD - R_THRESH_WAD);
    }

    mapping(address => address[3]) public guardians;
    mapping(address => address) public pendingRecoveryTarget;
    mapping(address => mapping(address => bool)) public recoveryVotes;
    mapping(address => uint8) public recoveryVoteCount;

    event RecoveryInitiated(address indexed oldAddr, address indexed newAddr);
    event RecoveryFinalized(address indexed oldAddr, address indexed newAddr);

    function setGuardians(address[3] calldata _guardians) external {
        guardians[msg.sender] = _guardians;
    }

    function initiateRecovery(address oldAddr, address newAddr) external {
        require(newAddr != address(0) && profiles[newAddr].a == 0 && profiles[newAddr].b == 0, "INVALID_TARGET");
        require(_isGuardian(oldAddr, msg.sender), "NOT_GUARDIAN");
        pendingRecoveryTarget[oldAddr] = newAddr;
        recoveryVotes[oldAddr][msg.sender] = true;
        recoveryVoteCount[oldAddr] = 1;
        emit RecoveryInitiated(oldAddr, newAddr);
    }

    function approveRecovery(address oldAddr) external {
        address newAddr = pendingRecoveryTarget[oldAddr];
        require(newAddr != address(0), "NO_RECOVERY");
        require(_isGuardian(oldAddr, msg.sender), "NOT_GUARDIAN");
        require(!recoveryVotes[oldAddr][msg.sender], "ALREADY_VOTED");
        recoveryVotes[oldAddr][msg.sender] = true;
        recoveryVoteCount[oldAddr] += 1;
        if (recoveryVoteCount[oldAddr] >= 2) {
            profiles[newAddr] = profiles[oldAddr];
            delete profiles[oldAddr];
            pendingRecoveryTarget[oldAddr] = address(0);
            recoveryVoteCount[oldAddr] = 0;
            emit RecoveryFinalized(oldAddr, newAddr);
        }
    }

    function _isGuardian(address user, address candidate) internal view returns (bool) {
        address[3] memory g = guardians[user];
        return g[0] == candidate || g[1] == candidate || g[2] == candidate;
    }
}
