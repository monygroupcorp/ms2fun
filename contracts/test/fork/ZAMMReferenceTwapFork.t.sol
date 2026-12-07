// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Test } from "forge-std/Test.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { AlignmentRegistryV1 } from "../../src/master/AlignmentRegistryV1.sol";
import { IAlignmentRegistry } from "../../src/master/interfaces/IAlignmentRegistry.sol";
import { UniswapVaultPriceValidator } from "../../src/peripherals/UniswapVaultPriceValidator.sol";
import {
    ZAMMReferenceCheckpoint,
    ZAMMReferenceCheckpointFactory,
    ZAMMPoolKey,
    IZAMMPools
} from "../../src/peripherals/ZAMMReferenceCheckpoint.sol";
import { MainnetAddresses } from "../../script/MainnetAddresses.sol";

/// @notice ZAMM V0's pool key: the same five words as V1's, its last typed `uint96 swapFee`, which
///         gives its swap a different selector.
struct ZAMMV0PoolKey {
    uint256 id0;
    uint256 id1;
    address token0;
    address token1;
    uint96 swapFee;
}

/// @notice ZAMM V0's exact-in swap, as zRouter reaches it (selector 0x7466fde7).
interface IZAMMV0Swap {
    function swapExactIn(
        ZAMMV0PoolKey calldata poolKey,
        uint256 amountIn,
        uint256 amountOutMin,
        bool zeroForOne,
        address to,
        uint256 deadline
    ) external payable returns (uint256 amountOut);
}

/// @notice Moves the pool and reads the floor in one transaction, the shape of a sandwich's front leg.
contract SameTxManipulator {
    function swapThenQuote(
        ZAMMPoolKey calldata key,
        UniswapVaultPriceValidator validator,
        address checkpoint,
        address token,
        uint32 window
    ) external payable returns (uint256 quote) {
        ZAMMV0PoolKey memory v0Key = ZAMMV0PoolKey({
            id0: key.id0, id1: key.id1, token0: key.token0, token1: key.token1, swapFee: uint96(key.feeOrHook)
        });
        IZAMMV0Swap(MainnetAddresses.ZAMM_V0).swapExactIn{ value: msg.value }(
            v0Key, msg.value, 0, true, address(this), block.timestamp
        );
        // A poke after the swap is part of what the attacker can do too.
        ZAMMReferenceCheckpoint(checkpoint).checkpoint();
        quote = validator.quoteEthForTokensVia(checkpoint, 1, window, token, 1e18);
    }
}

/**
 * @title ZAMMReferenceTwapForkTest
 * @notice The ZAMM token's reference as the mainnet deploy pins it: ZAMM V0's 1% pool, keyed by the
 *         token's Coins entry, read through a checkpoint. A swap that moves the pool's spot price many
 *         times over cannot move the floor in the transaction that makes it.
 * @dev Fork-gated: skips unless run against mainnet, e.g.
 *      `forge test --match-path test/fork/ZAMMReferenceTwapFork.t.sol --fork-url $MAINNET_RPC_URL`.
 */
contract ZAMMReferenceTwapForkTest is Test {
    address internal constant ZAMM_TOKEN = 0xE9b1cFEA55BAA219e34301f2F31b9FD0921664ED;
    uint32 internal constant WINDOW = 1800;

    ZAMMReferenceCheckpointFactory internal factory;
    ZAMMReferenceCheckpoint internal checkpoint;
    UniswapVaultPriceValidator internal validator;
    AlignmentRegistryV1 internal registry;
    ZAMMPoolKey internal key;
    address internal dao = makeAddr("dao");

    function setUp() public {
        if (MainnetAddresses.ZAMM_V0.code.length == 0) vm.skip(true);

        key = ZAMMPoolKey({
            id0: 0,
            id1: uint256(uint160(ZAMM_TOKEN)),
            token0: address(0),
            token1: MainnetAddresses.COINS,
            feeOrHook: 100
        });
        factory = new ZAMMReferenceCheckpointFactory(
            MainnetAddresses.WETH, MainnetAddresses.COINS, MainnetAddresses.ZAMM_V0, MainnetAddresses.ZAMM_V1
        );
        checkpoint = ZAMMReferenceCheckpoint(factory.create(MainnetAddresses.ZAMM_V0, key));
        validator = new UniswapVaultPriceValidator(
            MainnetAddresses.WETH, MainnetAddresses.V3_FACTORY, MainnetAddresses.V4_POOL_MANAGER, 500, WINDOW
        );

        AlignmentRegistryV1 impl =
            new AlignmentRegistryV1(MainnetAddresses.WETH, MainnetAddresses.V3_FACTORY, address(factory), address(0));
        registry = AlignmentRegistryV1(LibClone.deployERC1967(address(impl)));
        registry.initialize(dao);
        IAlignmentRegistry.AlignmentAsset[] memory assets = new IAlignmentRegistry.AlignmentAsset[](1);
        assets[0] = IAlignmentRegistry.AlignmentAsset({ token: ZAMM_TOKEN, symbol: "ZAMM", info: "", metadataURI: "" });
        vm.startPrank(dao);
        uint256 targetId = registry.registerAlignmentTarget("ZAMM", "", "", assets);
        registry.setReferencePool(
            targetId,
            ZAMM_TOKEN,
            IAlignmentRegistry.ReferencePool({ pool: address(checkpoint), kind: 1, twapWindow: 0 })
        );
        vm.stopPrank();

        vm.warp(block.timestamp + WINDOW);
        vm.roll(block.number + WINDOW / 12);
    }

    function _spotEthPerToken() internal view returns (uint256) {
        (uint112 r0, uint112 r1,,,,,) = IZAMMPools(MainnetAddresses.ZAMM_V0).pools(checkpoint.poolId());
        return uint256(r0) * 1e18 / r1;
    }

    /// The pinned reference reads a positive TWAP once the checkpoint is a window old, and it sits near
    /// the pool's spot price, which nothing has moved in between.
    function test_PinnedReferenceQuotesNearSpot() public view {
        uint256 quote = validator.quoteEthForTokensVia(address(checkpoint), 1, WINDOW, ZAMM_TOKEN, 1e18);
        assertGt(quote, 0);
        assertApproxEqRel(quote, _spotEthPerToken(), 0.001e18);
    }

    /// A swap of three times the pool's ETH reserve, followed by a poke and the read, all in one
    /// transaction: the spot price moves many times over and the floor does not move at all.
    function test_SameTransactionSwapCannotMoveTheFloor() public {
        uint256 before = validator.quoteEthForTokensVia(address(checkpoint), 1, WINDOW, ZAMM_TOKEN, 1e18);
        uint256 spotBefore = _spotEthPerToken();
        (uint112 ethReserve,,,,,,) = IZAMMPools(MainnetAddresses.ZAMM_V0).pools(checkpoint.poolId());

        SameTxManipulator m = new SameTxManipulator();
        uint256 amountIn = uint256(ethReserve) * 3;
        uint256 during = m.swapThenQuote{ value: amountIn }(key, validator, address(checkpoint), ZAMM_TOKEN, WINDOW);

        assertGt(_spotEthPerToken(), spotBefore * 10, "the swap moved spot");
        assertEq(during, before, "the floor did not move");
    }
}
