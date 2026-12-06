// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { IAlignmentRegistry } from "../../src/master/interfaces/IAlignmentRegistry.sol";

/// @notice Minimal mock for vault tests — only implements token-in-target and active checks.
contract MockAlignmentRegistry is IAlignmentRegistry {
    mapping(uint256 => bool) public activeTargets;
    mapping(uint256 => mapping(address => bool)) public tokenInTarget;
    mapping(uint256 => mapping(address => AcquireRoute)) internal acquireRoutes;
    mapping(uint256 => mapping(address => ReferencePool)) internal referencePools;
    mapping(uint256 => mapping(address => V4ReferenceLeg)) internal v4ReferenceLegs;
    mapping(uint256 => address) internal communityPayouts;
    /// @notice Mirrors AlignmentRegistryV1's public `tokenToTargetIds` (reverse index) for the
    ///         request registry's best-effort dup guard.
    mapping(address => uint256[]) public tokenToTargetIds;

    function setTargetActive(uint256 targetId, bool active) external {
        activeTargets[targetId] = active;
    }

    function setTokenInTarget(uint256 targetId, address token, bool inTarget) external {
        tokenInTarget[targetId][token] = inTarget;
    }

    function pushTokenTarget(address token, uint256 targetId) external {
        tokenToTargetIds[token].push(targetId);
    }

    function setAcquireRouteRaw(uint256 targetId, address token, AcquireRoute calldata route) external {
        acquireRoutes[targetId][token] = route;
    }

    // ── IAlignmentRegistry implementation ──

    function isAlignmentTargetActive(uint256 targetId) external view override returns (bool) {
        return activeTargets[targetId];
    }

    function isTokenInTarget(uint256 targetId, address token) external view override returns (bool) {
        return tokenInTarget[targetId][token];
    }

    /// @notice Mirrors AlignmentRegistryV1.hasActiveTarget — exact reverse lookup over every target the
    ///         token is registered under, so the request registry's dup guard can be driven through this mock.
    function hasActiveTarget(address token) external view returns (bool) {
        uint256[] storage ids = tokenToTargetIds[token];
        for (uint256 i = 0; i < ids.length; i++) {
            if (activeTargets[ids[i]]) return true;
        }
        return false;
    }

    // ── Stubs (not used by vault) ──

    function registerAlignmentTarget(string memory, string memory, string memory, AlignmentAsset[] memory)
        external
        pure
        override
        returns (uint256)
    {
        return 0;
    }

    function getAlignmentTarget(uint256) external pure override returns (AlignmentTarget memory) {
        return AlignmentTarget(0, "", "", "", 0, false);
    }

    function getAlignmentTargetAssets(uint256) external pure override returns (AlignmentAsset[] memory) {
        return new AlignmentAsset[](0);
    }
    function deactivateAlignmentTarget(uint256) external pure override { }
    function updateAlignmentTarget(uint256, string memory, string memory) external pure override { }
    function addAmbassador(uint256, address) external pure override { }
    function removeAmbassador(uint256, address) external pure override { }

    function getAmbassadors(uint256) external pure override returns (address[] memory) {
        return new address[](0);
    }

    function ambassadorCount(uint256) external pure override returns (uint256) {
        return 0;
    }

    function isAmbassador(uint256, address) external pure override returns (bool) {
        return false;
    }

    function setCommunityPayout(uint256 targetId, address payout) external override {
        communityPayouts[targetId] = payout;
    }

    /// @dev Mirrors the real registry's authority — only the current sink may move the payout on — so a
    ///      consumer test cannot pass here on a rotation the deployed registry would reject.
    function rotateCommunityPayout(uint256 targetId, address newPayout) external override {
        require(msg.sender == communityPayouts[targetId], "not payout");
        communityPayouts[targetId] = newPayout;
    }

    function getCommunityPayout(uint256 targetId) external view override returns (address) {
        return communityPayouts[targetId];
    }

    function setAcquireRoute(uint256 targetId, address token, AcquireRoute calldata route) external override {
        acquireRoutes[targetId][token] = route;
    }

    function getAcquireRoute(uint256 targetId, address token) external view override returns (AcquireRoute memory) {
        return acquireRoutes[targetId][token];
    }

    function setReferencePool(uint256 targetId, address token, ReferencePool calldata ref) external override {
        referencePools[targetId][token] = ref;
    }

    function getReferencePool(uint256 targetId, address token) external view override returns (ReferencePool memory) {
        return referencePools[targetId][token];
    }

    /// @dev Stores the leg as given, with a zero pool id; tests that read a kind-2 reference set it with
    ///      `setV4ReferenceLeg`.
    function setV4Reference(uint256 targetId, address token, V4Reference calldata ref) external override {
        v4ReferenceLegs[targetId][token] =
            V4ReferenceLeg({ poolId: bytes32(0), pairToken: ref.pairToken, pairTargetId: ref.pairTargetId });
    }

    function setV4ReferenceLeg(uint256 targetId, address token, V4ReferenceLeg calldata leg) external {
        v4ReferenceLegs[targetId][token] = leg;
    }

    function getV4ReferenceLeg(uint256 targetId, address token) external view override returns (V4ReferenceLeg memory) {
        return v4ReferenceLegs[targetId][token];
    }
}
