// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title AARegistry
/// @notice Onchain registry of RBI-licensed Account Aggregator FIP public key hashes.
contract AARegistry {
    address public owner;
    mapping(bytes32 => bool) public trustedFipKeys;

    event FipKeyRegistered(bytes32 indexed fipKeyId);
    event FipKeyRevoked(bytes32 indexed fipKeyId);

    modifier onlyOwner() {
        require(msg.sender == owner, "ONLY_OWNER");
        _;
    }

    constructor(bytes32[] memory initialKeys) {
        owner = msg.sender;
        for (uint256 i = 0; i < initialKeys.length; i++) {
            trustedFipKeys[initialKeys[i]] = true;
            emit FipKeyRegistered(initialKeys[i]);
        }
    }

    function registerFipKey(bytes32 fipKeyId) external onlyOwner {
        trustedFipKeys[fipKeyId] = true;
        emit FipKeyRegistered(fipKeyId);
    }

    function revokeFipKey(bytes32 fipKeyId) external onlyOwner {
        trustedFipKeys[fipKeyId] = false;
        emit FipKeyRevoked(fipKeyId);
    }

    function isTrustedFip(bytes32 fipKeyId) external view returns (bool) {
        return trustedFipKeys[fipKeyId];
    }
}
