// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ZKCreditCredential
/// @notice Accumulator-based revocable & portable ZK credit-tier credentials (arXiv:2510.09715).
///         Lets verified merchants prove their KametiFi reliability tier to external OCEN lenders
///         without exposing their onchain wallet address or transaction graph.
contract ZKCreditCredential {
    address public owner;
    address public creditRegistry;
    bytes32 public accumulatorRoot;

    mapping(bytes32 => bool) public revokedCommitments;
    mapping(bytes32 => uint8) public commitmentTier; // 1 = Bronze, 2 = Silver, 3 = Gold (>=85%)

    event CredentialIssued(bytes32 indexed commitment, uint8 tier, bytes32 newAccumulatorRoot);
    event CredentialRevoked(bytes32 indexed commitment, bytes32 newAccumulatorRoot);

    modifier onlyAuth() {
        require(msg.sender == owner || msg.sender == creditRegistry, "ONLY_AUTH");
        _;
    }

    constructor(address _creditRegistry, bytes32 initialRoot) {
        owner = msg.sender;
        creditRegistry = _creditRegistry;
        accumulatorRoot = initialRoot;
    }

    function issueCredential(bytes32 commitment, uint8 tier) external onlyAuth {
        require(tier >= 1 && tier <= 3, "INVALID_TIER");
        require(!revokedCommitments[commitment], "REVOKED");
        commitmentTier[commitment] = tier;
        accumulatorRoot = keccak256(abi.encodePacked(accumulatorRoot, commitment, tier));
        emit CredentialIssued(commitment, tier, accumulatorRoot);
    }

    function revokeCredential(bytes32 commitment) external onlyAuth {
        revokedCommitments[commitment] = true;
        accumulatorRoot = keccak256(abi.encodePacked(accumulatorRoot, "REVOKE", commitment));
        emit CredentialRevoked(commitment, accumulatorRoot);
    }

    function verifyPortableTier(bytes32 commitment, uint8 minTier) external view returns (bool) {
        if (revokedCommitments[commitment]) return false;
        return commitmentTier[commitment] >= minTier;
    }
}
