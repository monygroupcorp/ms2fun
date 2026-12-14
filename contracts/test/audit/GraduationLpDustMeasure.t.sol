// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";

import { LiquidityDeployerModule } from "../../src/factories/erc404/LiquidityDeployerModule.sol";
import { ILiquidityDeployerModule } from "../../src/interfaces/ILiquidityDeployerModule.sol";

import { MockVault } from "../mocks/MockVault.sol";
import { MockMasterRegistry } from "../mocks/MockMasterRegistry.sol";
import { RealMathV4PoolManager, FakeERC404Instance } from "./GraduationLpResidue.t.sol";

/**
 * @title GraduationLpDustMeasure
 * @notice Measures the LP leg the v4 graduation pool does not take.
 * @dev `LiquidityDeployerModule.unlockCallback` sizes the position with
 *      `LiquidityAmounts.getLiquidityForAmounts`, which takes `min(L0, L1)` at the pool's live price, so
 *      the over-supplied leg keeps a remainder. Two axes set the gap between the graduation price and
 *      the pool's price:
 *
 *        A. a fresh pool, opened by the module at `ethForPool / tokensForPool`, across the raises and
 *           coin reserves a launch graduates with. The only gap is the integer square root in
 *           `_computeSqrtPrice` and v4's rounding;
 *        B. a pool pre-initialized by a third party, swept across the +-1% on-price band the module
 *           accepts, the widest gap graduation can meet.
 *
 *      Each case logs both legs' residue in wei and as a fraction of its leg, and asserts the module
 *      ends the graduation holding neither.
 */
contract GraduationLpDustMeasureTest is Test {
    uint24 internal constant POOL_FEE = 3000;
    int24 internal constant TICK_SPACING = 60;
    address internal constant CREATOR = address(0xC0FFEE);

    struct Outcome {
        uint256 ethForPool;
        uint256 tokensForPool;
        uint256 ethResidue;
        uint256 coinResidue;
    }

    function _ethForPool(uint256 ethReserve) internal pure returns (uint256) {
        return ethReserve - ethReserve / 100 - (ethReserve * 19) / 100;
    }

    function _intendedSqrtPrice(uint256 ethForPool, uint256 tokensForPool) internal pure returns (uint160) {
        return uint160(FixedPointMathLib.sqrt(FixedPointMathLib.fullMulDiv(tokensForPool, 1 << 192, ethForPool)));
    }

    function _sqrtPriceAtDeviationBps(uint160 intended, int256 bps) internal pure returns (uint160) {
        uint256 ratioWad = uint256(int256(1e18) + bps * 1e18 / 10_000);
        return uint160(uint256(intended) * FixedPointMathLib.sqrt(ratioWad * 1e18) / 1e18);
    }

    /// @dev One graduation on a fresh module and pool manager. `gapBps == type(int256).min` leaves the
    ///      pool uninitialized so the module opens it at its own price.
    function _graduate(uint256 ethReserve, uint256 tokenReserve, int256 gapBps) internal returns (Outcome memory o) {
        RealMathV4PoolManager pm = new RealMathV4PoolManager();
        FakeERC404Instance instance = new FakeERC404Instance();
        MockVault vault = new MockVault();
        LiquidityDeployerModule module = new LiquidityDeployerModule(
            address(pm), address(0x3), POOL_FEE, TICK_SPACING, address(new MockMasterRegistry())
        );

        o.ethForPool = _ethForPool(ethReserve);
        o.tokensForPool = tokenReserve;
        if (gapBps != type(int256).min) {
            pm.seed(_sqrtPriceAtDeviationBps(_intendedSqrtPrice(o.ethForPool, tokenReserve), gapBps));
        }

        instance.mint(address(module), tokenReserve);
        vm.deal(address(instance), ethReserve);
        instance.graduate(
            address(module),
            ILiquidityDeployerModule.DeployParams({
                ethReserve: ethReserve,
                tokenReserve: tokenReserve,
                protocolTreasury: makeAddr("treasury"),
                vault: address(vault),
                token: address(instance),
                instance: address(instance),
                creator: CREATOR,
                carveEth: 0,
                excessEth: 0
            }),
            ethReserve
        );

        o.ethResidue = o.ethForPool - address(pm).balance;
        o.coinResidue = tokenReserve - instance.balanceOf(address(pm));

        // The residue is routed out: the singleton ends every graduation empty on both legs.
        assertEq(address(module).balance, 0, "module holds no ETH");
        assertEq(instance.balanceOf(address(module)), 0, "module holds no coin");
    }

    /// @dev `part / whole` in units of 1e-18.
    function _frac(uint256 part, uint256 whole) internal pure returns (uint256) {
        return FixedPointMathLib.fullMulDiv(part, 1e18, whole);
    }

    function _log(Outcome memory o) internal pure {
        console2.log("  eth  residue: wei, fraction of leg x1e18", o.ethResidue, _frac(o.ethResidue, o.ethForPool));
        console2.log("  coin residue: wei, fraction of leg x1e18", o.coinResidue, _frac(o.coinResidue, o.tokensForPool));
    }

    /// @notice Axis A: raises of 0.1 to 1,000 ETH against coin reserves of 1e3 to 1e10 whole coins.
    /// @dev The launch presets are 5 / 25 / 50 ETH; DN404's uint96 supply caps a reserve below ~7.9e10
    ///      coins. A fresh pool's residue is rounding, under one part per trillion of either leg.
    function test_measure_freshPool_acrossReserves() public {
        uint256[6] memory raises = [uint256(0.1 ether), 1 ether, 5 ether, 25 ether, 50 ether, 1000 ether];
        uint256[4] memory coins = [uint256(1e3 ether), 1e6 ether, 1e8 ether, 1e10 ether];

        uint256 worstEthFrac;
        uint256 worstCoinFrac;
        uint256 worstEthWei;
        uint256 worstCoinWei;
        for (uint256 i; i < raises.length; ++i) {
            for (uint256 j; j < coins.length; ++j) {
                Outcome memory o = _graduate(raises[i], coins[j], type(int256).min);
                console2.log("fresh pool: raise wei, coin reserve wei", raises[i], coins[j]);
                _log(o);
                worstEthWei = FixedPointMathLib.max(worstEthWei, o.ethResidue);
                worstCoinWei = FixedPointMathLib.max(worstCoinWei, o.coinResidue);
                worstEthFrac = FixedPointMathLib.max(worstEthFrac, _frac(o.ethResidue, o.ethForPool));
                worstCoinFrac = FixedPointMathLib.max(worstCoinFrac, _frac(o.coinResidue, o.tokensForPool));
            }
        }
        console2.log("fresh pool worst eth : wei, fraction x1e18", worstEthWei, worstEthFrac);
        console2.log("fresh pool worst coin: wei, fraction x1e18", worstCoinWei, worstCoinFrac);

        assertLt(worstEthFrac, 1e6, "fresh-pool ETH residue under 1e-12 of the leg");
        assertLt(worstCoinFrac, 1e6, "fresh-pool coin residue under 1e-12 of the leg");
    }

    /// @notice Axis B: the mid preset (25 ETH raise, 1e6 coin reserve) on a pool pre-initialized across
    ///         the accepted band.
    /// @dev For a full-range position `L1 / L0 = P_graduation / P_pool`, so the unbound leg keeps the
    ///      whole gap: `g / (1 + g)` of the ETH leg above the graduation price, `|g|` of the coin leg
    ///      below it. At the 99 bps edge that is ~0.98% of the ETH leg or 0.99% of the coin leg.
    function test_measure_preInitialized_acrossTheBand() public {
        int256[9] memory gaps = [int256(-99), -50, -10, -1, 0, 1, 10, 50, 99];

        for (uint256 k; k < gaps.length; ++k) {
            int256 g = gaps[k];
            Outcome memory o = _graduate(25 ether, 1e6 ether, g);
            console2.log("pre-initialized, gap on price in bps:", g);
            _log(o);

            uint256 absG = uint256(g < 0 ? -g : g) * 1e14;
            uint256 expected = g > 0 ? FixedPointMathLib.fullMulDiv(absG, 1e18, 1e18 + absG) : absG;
            uint256 unbound = g > 0 ? _frac(o.ethResidue, o.ethForPool) : _frac(o.coinResidue, o.tokensForPool);
            uint256 bound = g > 0 ? _frac(o.coinResidue, o.tokensForPool) : _frac(o.ethResidue, o.ethForPool);
            // The seeded root is rounded through a 1e18 square root, so the gap is exact to ~1e-9.
            assertApproxEqAbs(unbound, expected, 1e9, "unbound leg keeps the whole gap");
            assertLt(bound, 1e6, "the binding leg is consumed to rounding");
        }
    }
}
