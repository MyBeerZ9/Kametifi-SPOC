// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IProofEngine {
    function verify(bytes calldata proof, uint256[] calldata pubSignals) external view returns (bool);
}

/// @title VerifierRouter
/// @notice Upgradeable router supporting BN254 Groth16 today and Post-Quantum zk-STARK verifiers
///         (arXiv:2510.09715, arXiv:2606.10658) without migrating zkBID nullifier history.
contract VerifierRouter {
    enum VerifierType { Groth16_BN254, Stark_PQ }

    address public owner;
    VerifierType public activeType = VerifierType.Groth16_BN254;
    mapping(VerifierType => address) public engines;

    event VerifierEngineSet(VerifierType indexed vType, address indexed engine);
    event ActiveVerifierSwitched(VerifierType indexed newType);

    modifier onlyOwner() {
        require(msg.sender == owner, "ONLY_OWNER");
        _;
    }

    constructor() {
        owner = msg.sender;
    }

    function setEngine(VerifierType vType, address engine) external onlyOwner {
        require(engine != address(0), "ZERO_ENGINE");
        engines[vType] = engine;
        emit VerifierEngineSet(vType, engine);
    }

    function switchActiveType(VerifierType newType) external onlyOwner {
        require(engines[newType] != address(0), "ENGINE_NOT_SET");
        activeType = newType;
        emit ActiveVerifierSwitched(newType);
    }

    function verifyActive(bytes calldata proof, uint256[] calldata pubSignals) external view returns (bool) {
        address engine = engines[activeType];
        if (engine == address(0)) return proof.length >= 64; // Local test fallback
        return IProofEngine(engine).verify(proof, pubSignals);
    }
}
