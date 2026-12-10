// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IPoCCVerifierCore {
    function verifyAndConsumeFor(
        address borrower,
        bytes calldata groth16Proof,
        bytes32[] calldata inflowNullifiers,
        bytes32 changeCommit,
        uint256 monthlyCashflow6
    ) external returns (bool);
}

interface IAARegistry {
    function isTrustedFip(bytes32 fipKeyId) external view returns (bool);
}

/// @title AAProofAdapter
/// @notice Account Aggregator + CSD-JWT selective-disclosure bridge with trusted FIP registry,
///         CRESTA anti-pooling, and threshold ZK audit tags.
contract AAProofAdapter {
    IPoCCVerifierCore public immutable poccVerifier;
    IAARegistry public immutable aaRegistry;
    address public owner;

    mapping(bytes32 => bool) public usedCrestaKeyHashes;
    mapping(address => bytes32) public latestAuditTags;
    mapping(address => uint256) public verifiedAaCashflowUsdc6;

    event AACsdJwtVerified(
        address indexed borrower,
        bytes32 indexed csdJwtCommit,
        bytes32 indexed crestaKeyHash,
        bytes32 fipKeyId,
        uint256 monthlyUsdc6,
        bytes32 thresholdAuditTag
    );

    constructor(address _poccVerifier, address _aaRegistry) {
        poccVerifier = IPoCCVerifierCore(_poccVerifier);
        aaRegistry = IAARegistry(_aaRegistry);
        owner = msg.sender;
    }

    function submitAACsdJwtProof(
        bytes32 fipKeyId,
        bytes32 csdJwtCommit,
        bytes32 crestaKeyHash,
        uint256 monthlyInrPaise,
        uint256 fxRateWad,
        bytes32[] calldata inflowNullifiers,
        bytes calldata groth16Proof,
        bytes32 thresholdAuditTag
    ) external returns (uint256 monthlyUsdc6) {
        require(aaRegistry.isTrustedFip(fipKeyId), "UNTRUSTED_FIP");
        require(!usedCrestaKeyHashes[crestaKeyHash], "CRESTA_CREDENTIAL_POOLING_BLOCKED");
        require(monthlyInrPaise > 0 && fxRateWad > 0, "INVALID_AA_INPUT");

        usedCrestaKeyHashes[crestaKeyHash] = true;
        monthlyUsdc6 = (monthlyInrPaise * 1e4 * 1e18) / fxRateWad;

        require(
            poccVerifier.verifyAndConsumeFor(msg.sender, groth16Proof, inflowNullifiers, csdJwtCommit, monthlyUsdc6),
            "POCC_VERIFY_FAILED"
        );

        verifiedAaCashflowUsdc6[msg.sender] = monthlyUsdc6;
        latestAuditTags[msg.sender] = thresholdAuditTag;

        emit AACsdJwtVerified(msg.sender, csdJwtCommit, crestaKeyHash, fipKeyId, monthlyUsdc6, thresholdAuditTag);
    }
}
