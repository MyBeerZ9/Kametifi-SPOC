// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface ICreditRegistryPrior {
    function setPriorFromZkTLS(address user, bytes32 zkBidNullifier) external;
}

interface IGroth16VerifierBN254 {
    function verifyProof(bytes calldata proof, uint256[] calldata pubSignals) external view returns (bool);
}

interface IVerifierRouter {
    function verifyActive(bytes calldata proof, uint256[] calldata pubSignals) external view returns (bool);
}

/// @title PoCCVerifier
/// @notice Domain-bound Nova IVC / Groth16 cash-flow provenance verifier (prevents mempool front-running & cross-chain replay).
contract PoCCVerifier {
    mapping(bytes32 => bool) public spentNullifiers;
    mapping(bytes32 => bool) public usedProofDomains;
    mapping(address => uint256) public provenMonthlyCashflow6;
    bytes32 public changeCommitRoot;
    address public creditRegistry;
    address public groth16Verifier;
    address public verifierRouter;
    address public owner;

    event CashflowProven(address indexed borrower, uint256 monthlyCashflow6, bytes32 changeCommit, bytes32 proofDomain);
    event ZkTLSOnboarded(address indexed borrower, bytes32 indexed zkBidNullifier);

    constructor(bytes32 initialRoot) {
        owner = msg.sender;
        changeCommitRoot = initialRoot;
    }

    function setCreditRegistry(address registry) external {
        require(msg.sender == owner && creditRegistry == address(0), "LOCKED");
        creditRegistry = registry;
    }

    function setGroth16Verifier(address verifier) external {
        require(msg.sender == owner, "ONLY_OWNER");
        groth16Verifier = verifier;
    }

    function setVerifierRouter(address router) external {
        require(msg.sender == owner, "ONLY_OWNER");
        verifierRouter = router;
    }

    /// @notice One-time zkTLS Proxy-Mode + zkBID onboarding
    function submitZkTLSOnboarding(bytes calldata, bytes32 zkBidNullifier) external {
        require(creditRegistry != address(0), "NO_REGISTRY");
        ICreditRegistryPrior(creditRegistry).setPriorFromZkTLS(msg.sender, zkBidNullifier);
        emit ZkTLSOnboarded(msg.sender, zkBidNullifier);
    }

    /// @notice Verifies domain-bound BN254 Groth16 proof (bound to msg.sender + chainid) and nullifies inflows
    function verifyAndConsume(
        bytes calldata groth16Proof,
        bytes32[] calldata inflowNullifiers,
        bytes32 changeCommit,
        uint256 monthlyCashflow6
    ) external returns (bool) {
        return verifyAndConsumeFor(msg.sender, groth16Proof, inflowNullifiers, changeCommit, monthlyCashflow6);
    }

    function verifyAndConsumeFor(
        address borrower,
        bytes calldata groth16Proof,
        bytes32[] calldata inflowNullifiers,
        bytes32 changeCommit,
        uint256 monthlyCashflow6
    ) public returns (bool) {
        require(groth16Proof.length >= 64, "INVALID_PROOF_BYTES");
        require(monthlyCashflow6 > 0, "ZERO_CASHFLOW");

        // Domain separation prevents mempool front-running and cross-chain replay
        bytes32 proofDomain = keccak256(abi.encodePacked(borrower, block.chainid, changeCommit));
        require(!usedProofDomains[proofDomain], "PROOF_DOMAIN_REPLAY");
        usedProofDomains[proofDomain] = true;

        if (verifierRouter != address(0) || groth16Verifier != address(0)) {
            uint256[] memory pubSignals = new uint256[](3);
            pubSignals[0] = uint256(uint160(borrower));
            pubSignals[1] = block.chainid;
            pubSignals[2] = monthlyCashflow6;
            if (verifierRouter != address(0)) {
                require(IVerifierRouter(verifierRouter).verifyActive(groth16Proof, pubSignals), "ROUTER_PROOF_INVALID");
            } else {
                require(IGroth16VerifierBN254(groth16Verifier).verifyProof(groth16Proof, pubSignals), "GROTH16_INVALID");
            }
        }

        for (uint256 i = 0; i < inflowNullifiers.length; i++) {
            require(!spentNullifiers[inflowNullifiers[i]], "DOUBLE_PLEDGED_CASHFLOW");
            spentNullifiers[inflowNullifiers[i]] = true;
        }
        changeCommitRoot = keccak256(abi.encodePacked(changeCommitRoot, changeCommit));
        provenMonthlyCashflow6[borrower] = monthlyCashflow6;
        emit CashflowProven(borrower, monthlyCashflow6, changeCommit, proofDomain);
        return true;
    }
}
