// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice Tacit's ConfidentialPool, vendored to the exact shapes this standard calls or is called
///         through. Verified against the live, Etherscan "Exact Match" contract at
///         0x000000000Ed1eabD231Be41d93b719056F7febFC (chain 1 only; no testnet deployment exists
///         anywhere — checked via Sourcify, 2026-12-05) and against z0r0z/tacit's public source
///         (github.com/z0r0z/tacit, contracts/src/ConfidentialPool.sol + ReflectionLib.sol). This file
///         is NOT the whole pool (2600+ lines covering shielded notes, the cBTC bridge, the CDP/cUSD
///         engine, etc.) — only the controller hook contract and the public views/entry points this
///         standard's edition and its fork test use.

/// @notice One collateral basket leg (asset, public value). File-level in the real pool so the
///         CDP-controller interface and the pool's settle internals share the exact tuple shape.
struct CdpLeg {
    bytes32 asset;
    uint256 value;
}

/// @notice The hook every CDP controller implements. The pool's only gate on a controller address is
///         `controller.code.length > 0` (ConfidentialPool.sol, `_applySettle`-adjacent checks) —
///         permissionless by design, confirmed by reading the verified source directly rather than
///         assuming it from Tacit's docs.
interface ICdpController {
    function onCdpMint(CdpLeg[] calldata legs, uint256 debtValue, bytes32 positionLeaf, uint256 rateSnapshot) external;
    function onCdpClose(
        uint256 principal,
        uint256 repaid,
        uint256 rateSnapshot,
        CdpLeg[] calldata legs,
        bytes32 positionNullifier
    ) external;
    function onCdpLiquidate(
        CdpLeg[] calldata legs,
        uint256 principal,
        uint256 repaid,
        uint256 rateSnapshot,
        bytes32 positionNullifier
    ) external;
    function onCdpTopup(
        CdpLeg[] calldata oldLegs,
        CdpLeg[] calldata newLegs,
        uint256 debtValue,
        uint256 rateSnapshot,
        bytes32 oldPositionNullifier,
        bytes32 newPositionLeaf
    ) external;
}

/// @notice The slice of the pool this standard reads: a pool's public reserves and share total.
///         Field order/types mirror `ReflectionLib.Pool` exactly (bool,bytes32,bytes32,uint256,uint256,
///         uint32,uint256) — a public-getter struct, so a wrong shape would silently misdecode rather
///         than revert.
interface ITacitPoolReserves {
    function pools(bytes32 poolId)
        external
        view
        returns (
            bool init,
            bytes32 assetA,
            bytes32 assetB,
            uint256 reserveA,
            uint256 reserveB,
            uint32 feeBps,
            uint256 totalShares
        );
}

/// @notice The asset-registry and pair-creation entry points this standard's deploy/setup flow and
///         fork test use. All three are permissionless on the real pool.
interface ITacitPoolAdmin {
    function registerWrappedAuto(address underlying, bytes32 crossChainLink) external returns (bytes32 assetId);
    function createPair(
        bytes32 assetA,
        bytes32 assetB,
        uint32 feeBps,
        uint8 rcptPrefix,
        bytes32 rcptX,
        uint32 protocolFeeBps
    ) external returns (bytes32 poolId);
}
