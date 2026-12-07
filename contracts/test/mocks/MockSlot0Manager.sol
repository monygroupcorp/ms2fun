// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { TickMath } from "v4-core/libraries/TickMath.sol";

/// @notice Answers `StateLibrary.getSlot0` for every pool id with one settable tick, through the single-slot
///         `extsload` it reads. A tick of `type(int24).min` stands for an uninitialised pool (price 0).
contract MockSlot0Manager {
    int24 public tick;
    bool public uninitialised;

    function setTick(int24 t) external {
        tick = t;
    }

    function setUninitialised(bool v) external {
        uninitialised = v;
    }

    function extsload(bytes32) external view returns (bytes32) {
        if (uninitialised) return bytes32(0);
        uint160 sqrtPriceX96 = TickMath.getSqrtPriceAtTick(tick);
        return bytes32(uint256(sqrtPriceX96) | (uint256(uint24(tick)) << 160));
    }
}
