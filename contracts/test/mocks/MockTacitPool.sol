// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { CdpLeg, ICdpController, ITacitPoolReserves } from "../../src/interfaces/privacy/ITacitConfidentialPool.sol";

/// @notice Stands in for Tacit's ConfidentialPool in unit tests: lets a test drive a controller's
///         hooks exactly as the real pool would (same call shapes), and serves a settable `pools()`
///         reserve tuple so fee-growth tiering can be exercised without a live chain. NOT a model of
///         the real pool's settle/proof logic — that lives in the fork test instead.
contract MockTacitPool is ITacitPoolReserves {
    mapping(bytes32 => Pool) internal _pools;

    struct Pool {
        bool init;
        bytes32 assetA;
        bytes32 assetB;
        uint256 reserveA;
        uint256 reserveB;
        uint32 feeBps;
        uint256 totalShares;
    }

    function setPool(bytes32 poolId, uint256 reserveA, uint256 reserveB, uint256 totalShares) external {
        _pools[poolId] = Pool({
            init: true,
            assetA: bytes32(0),
            assetB: bytes32(0),
            reserveA: reserveA,
            reserveB: reserveB,
            feeBps: 0,
            totalShares: totalShares
        });
    }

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
        )
    {
        Pool memory p = _pools[poolId];
        return (p.init, p.assetA, p.assetB, p.reserveA, p.reserveB, p.feeBps, p.totalShares);
    }

    function mint(
        address controller,
        CdpLeg[] calldata legs,
        uint256 debtValue,
        bytes32 positionLeaf,
        uint256 rateSnapshot
    ) external {
        ICdpController(controller).onCdpMint(legs, debtValue, positionLeaf, rateSnapshot);
    }

    function close(
        address controller,
        uint256 principal,
        uint256 repaid,
        uint256 rateSnapshot,
        CdpLeg[] calldata legs,
        bytes32 positionNullifier
    ) external {
        ICdpController(controller).onCdpClose(principal, repaid, rateSnapshot, legs, positionNullifier);
    }
}
