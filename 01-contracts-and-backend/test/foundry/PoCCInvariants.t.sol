// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "forge-std/StdInvariant.sol";

import {MockUSDC} from "../../contracts/MockUSDC.sol";
import {PoCCVerifier} from "../../contracts/PoCCVerifier.sol";
import {CreditRegistry} from "../../contracts/CreditRegistry.sol";
import {Circle} from "../../contracts/Circle.sol";
import {TrancheVault} from "../../contracts/TrancheVault.sol";
import {LoanManager} from "../../contracts/LoanManager.sol";
import {TransitionGateway} from "../../contracts/TransitionGateway.sol";

contract PoCCInvariantHandler is Test {
    MockUSDC public usdc;
    LoanManager public lm;
    TrancheVault public sr;
    TrancheVault public jr;
    TransitionGateway public gw;

    address[3] public borrowers = [address(0xB1), address(0xB2), address(0xB3)];

    constructor(MockUSDC _usdc, LoanManager _lm, TrancheVault _sr, TrancheVault _jr, TransitionGateway _gw) {
        usdc = _usdc;
        lm = _lm;
        sr = _sr;
        jr = _jr;
        gw = _gw;
    }

    function borrowStep(uint8 idxSeed, uint256 rawAmt) external {
        address b = borrowers[idxSeed % 3];
        uint256 amt = bound(rawAmt, 500e6, 4_000e6);
        usdc.mint(b, 5_000e6);
        vm.startPrank(b);
        usdc.approve(address(lm), 5_000e6);
        try lm.borrow(amt, 500e6, 14 days) {} catch {}
        vm.stopPrank();
    }

    function repayStep(uint8 idxSeed, uint256 rawAmt) external {
        address b = borrowers[idxSeed % 3];
        uint256 amt = bound(rawAmt, 100e6, 2_000e6);
        usdc.mint(b, amt);
        vm.startPrank(b);
        usdc.approve(address(lm), amt);
        try lm.repay(amt) {} catch {}
        vm.stopPrank();
    }
}

contract PoCCInvariantsTest is StdInvariant, Test {
    MockUSDC public usdc;
    PoCCVerifier public pocc;
    CreditRegistry public reg;
    Circle public circle;
    TrancheVault public jr;
    TrancheVault public sr;
    LoanManager public lm;
    TransitionGateway public gw;
    PoCCInvariantHandler public handler;

    function setUp() public {
        usdc = new MockUSDC();
        pocc = new PoCCVerifier(keccak256("init"));
        reg = new CreditRegistry(address(pocc));
        pocc.setCreditRegistry(address(reg));
        circle = new Circle(address(usdc));
        jr = new TrancheVault(usdc, "KametiFi Junior", "jKMT");
        sr = new TrancheVault(usdc, "KametiFi Senior", "sKMT");
        lm = new LoanManager(address(usdc), address(reg), address(circle), address(jr), address(sr));

        reg.setLoanManager(address(lm));
        circle.setLoanManager(address(lm));
        jr.setLoanManager(address(lm));
        sr.setLoanManager(address(lm));

        address[3] memory keepers = [address(0xK1), address(0xK2), address(0xK3)];
        gw = new TransitionGateway(address(usdc), address(lm), keepers);
        lm.setTransitionGateway(address(gw));

        usdc.mint(address(this), 100_000e6);
        usdc.approve(address(sr), 50_000e6);
        usdc.approve(address(jr), 20_000e6);
        usdc.approve(address(lm), 10_000e6);
        sr.deposit(50_000e6, address(this));
        jr.deposit(20_000e6, address(this));
        lm.fundReserve(10_000e6);

        handler = new PoCCInvariantHandler(usdc, lm, sr, jr, gw);
        targetContract(address(handler));
    }

    /// @notice Invariant 1: Sum of active borrower principals equals Senior + Junior totalPrincipalLent
    function invariant_principalConservation() public view {
        uint256 sumPrincipals = 0;
        for (uint256 i = 0; i < 3; i++) {
            (uint256 p,,,,,,,,, bool active) = lm.loans(handler.borrowers(i));
            if (active) sumPrincipals += p;
        }
        assertEq(sumPrincipals, sr.totalPrincipalLent() + jr.totalPrincipalLent());
    }

    /// @notice Invariant 2: Senior bad debt remains 0 while Junior/Reserve absorb within caps
    function invariant_seniorSolvent() public view {
        assertEq(sr.totalBadDebt(), 0);
    }
}
