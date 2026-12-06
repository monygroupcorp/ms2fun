// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { ZAMMAlignmentVault, IZAMM } from "../../src/vaults/zamm/ZAMMAlignmentVault.sol";
import { IVaultPriceValidator } from "../../src/interfaces/IVaultPriceValidator.sol";
import { IAlignmentRegistry } from "../../src/master/interfaces/IAlignmentRegistry.sol";
import { UniswapVaultPriceValidator } from "../../src/peripherals/UniswapVaultPriceValidator.sol";
import {
    ZAMMReferenceCheckpoint,
    ZAMMReferenceCheckpointFactory,
    ZAMMPoolKey
} from "../../src/peripherals/ZAMMReferenceCheckpoint.sol";
import { RouteAcquirer } from "../../src/shared/RouteAcquirer.sol";
import { TestableUniAlignmentVault } from "../helpers/TestableUniAlignmentVault.sol";
import { MockZAMMPools } from "../peripherals/ZAMMReferenceCheckpoint.t.sol";
import { MockZAMM } from "../mocks/MockZAMM.sol";
import { MockZRouter } from "../mocks/MockZRouter.sol";
import { MockWETH } from "../mocks/MockWETH.sol";
import { MockEXECToken } from "../mocks/MockEXECToken.sol";
import { MockAlignmentRegistry } from "../mocks/MockAlignmentRegistry.sol";

/// @notice Prices the floor through the production kind-1 read; the swap proportion is the mock's fixed 50%.
contract ZAMMReadingValidator is IVaultPriceValidator {
    UniswapVaultPriceValidator internal immutable real;

    constructor(UniswapVaultPriceValidator _real) {
        real = _real;
    }

    function calculateSwapProportion(address, int24, int24, address, bytes32) external pure returns (uint256) {
        return 5e17;
    }

    function calculateSwapProportionFromSqrtPrice(address, int24, int24, uint160, bool)
        external
        pure
        returns (uint256)
    {
        return 5e17;
    }

    function quoteEthForTokensVia(address pool, uint8 kind, uint32 window, address token, uint256 amount)
        external
        view
        returns (uint256)
    {
        return real.quoteEthForTokensVia(pool, kind, window, token, amount);
    }
}

/// @notice A ZAMM reference checkpoint that nobody keeps. The vault's own floor read pokes it, so after a
///         week idle one vault action is enough for the next read, a window later, to average over the
///         window and not over the week.
/// @dev The reference sits at 1 ETH per token for the idle week, then doubles at the first vault action.
///      A window later the router pays 0.6 token per ETH. Averaged over the window the price is 2 ETH per
///      token, a floor of 0.475 token per ETH, and the swap clears. Averaged back to the week-old
///      observation it is still about 1, a floor of about 0.95, and the swap reverts.
abstract contract ZAMMReferencePokedOnUseBase is Test {
    uint32 internal constant WINDOW = 1800;
    uint256 internal constant TARGET_ID = 1;

    MockZAMMPools internal refPools;
    ZAMMReferenceCheckpoint internal checkpoint;
    MockZRouter internal router;
    MockEXECToken internal token;
    MockAlignmentRegistry internal registry;
    IVaultPriceValidator internal validator;
    address internal alice = makeAddr("alice");

    uint256 internal refPoolId;
    /// @dev Under via-IR a test reads `block.timestamp` once, so time is tracked here.
    uint256 internal _now = 1_700_000_000;

    function _skip(uint256 dt) internal {
        _now += dt;
        vm.warp(_now);
    }

    function _deployReference() internal {
        vm.warp(_now);
        token = new MockEXECToken(1_000_000e18);
        router = new MockZRouter();
        vm.deal(address(router), 100 ether);
        token.transfer(address(router), 100_000e18);
        vm.deal(alice, 100 ether);

        refPools = new MockZAMMPools();
        ZAMMReferenceCheckpointFactory factory =
            new ZAMMReferenceCheckpointFactory(makeAddr("WETH"), address(0), address(0), address(refPools));
        ZAMMPoolKey memory key =
            ZAMMPoolKey({ id0: 0, id1: 0, token0: address(0), token1: address(token), feeOrHook: 30 });
        refPoolId = uint256(keccak256(abi.encode(key)));
        refPools.setReserves(refPoolId, 10 ether, 10 ether); // 1 ETH per token
        _skip(12);
        checkpoint = ZAMMReferenceCheckpoint(factory.create(address(refPools), key));

        validator = new ZAMMReadingValidator(
            new UniswapVaultPriceValidator(makeAddr("WETH"), address(0), address(0), 500, WINDOW)
        );
        registry = new MockAlignmentRegistry();
        registry.setTargetActive(TARGET_ID, true);
        registry.setTokenInTarget(TARGET_ID, address(token), true);
        registry.setReferencePool(
            TARGET_ID,
            address(token),
            IAlignmentRegistry.ReferencePool({ pool: address(checkpoint), kind: 1, twapWindow: WINDOW })
        );
    }

    /// @dev Pay `eth` into the vault and convert it, the floor read included.
    function _convert(uint256 eth) internal virtual;

    /// @dev The span the floor read averages over at this moment.
    function _span() internal view returns (uint256) {
        (, uint32 from) = checkpoint.observationAtLeast(WINDOW);
        return _now - from;
    }

    function test_IdleWeekThenOneActionKeepsTheNextReadWithinAPeriodOfTheWindow() public {
        _skip(7 days);
        uint256 firstAction = _now;
        _convert(1 ether);
        refPools.setReserves(refPoolId, 10 ether, 5 ether); // the price doubles: 2 ETH per token

        _skip(WINDOW);
        assertEq(_span(), WINDOW, "averages from the vault's own observation");
        assertLe(_span(), WINDOW + checkpoint.PERIOD());
        assertEq(_now - WINDOW, firstAction);

        router.setOutRatio(0.6e18);
        _convert(1 ether); // clears only against the window's price, not the week's
    }

    /// The control: with the reference left alone for the same week, the read a window later still
    /// averages back to the week-old observation.
    function test_WithoutAVaultActionTheReadStretchesBackOverTheIdleWeek() public {
        _skip(7 days);
        refPools.setReserves(refPoolId, 10 ether, 5 ether);
        _skip(WINDOW);
        assertGt(_span(), 7 days);
    }

    function test_FloorReadRecordsAtMostOncePerPeriod() public {
        _skip(7 days);
        _convert(1 ether);
        assertEq(checkpoint.count(), 2);
        _skip(checkpoint.PERIOD() - 1);
        _convert(1 ether);
        assertEq(checkpoint.count(), 2, "a read within PERIOD records nothing and does not revert");
    }
}

contract ZAMMVaultPokesReferenceTest is ZAMMReferencePokedOnUseBase {
    ZAMMAlignmentVault internal vault;
    MockZAMM internal venue;

    function setUp() public {
        _deployReference();
        venue = new MockZAMM();
        vm.deal(address(venue), 100 ether);
        token.transfer(address(venue), 100_000e18);

        vault = ZAMMAlignmentVault(payable(LibClone.clone(address(new ZAMMAlignmentVault()))));
        vault.initialize(
            address(venue),
            address(router),
            address(new MockWETH()),
            address(token),
            IZAMM.PoolKey({ id0: 0, id1: 0, token0: address(0), token1: address(token), feeOrHook: 30 }),
            makeAddr("treasury"),
            address(validator),
            IAlignmentRegistry(address(registry)),
            TARGET_ID
        );
        vault.setAcquirer(address(new RouteAcquirer(address(router), address(0), new RouteAcquirer.KnownVenue[](0))));
        venue.setPool(vault.poolId(), 10 ether, 10_000e18, 0);
    }

    function _convert(uint256 eth) internal override {
        vm.prank(alice);
        vault.receiveContribution{ value: eth }(Currency.wrap(address(0)), eth, alice);
        vault.convertAndAddLiquidity(0, 0, 0);
    }
}

contract UniVaultPokesReferenceTest is ZAMMReferencePokedOnUseBase {
    TestableUniAlignmentVault internal vault;

    function setUp() public {
        _deployReference();
        address owner = makeAddr("owner");
        vm.startPrank(owner);
        vault = TestableUniAlignmentVault(payable(LibClone.clone(address(new TestableUniAlignmentVault()))));
        vault.initialize(
            owner,
            makeAddr("WETH"),
            makeAddr("poolManager"),
            address(token),
            address(router),
            3000,
            60,
            validator,
            IAlignmentRegistry(address(registry)),
            TARGET_ID,
            makeAddr("treasury")
        );
        vault.setAcquirer(address(new RouteAcquirer(address(router), address(0), new RouteAcquirer.KnownVenue[](0))));
        vault.setV4PoolKey(
            PoolKey({
                currency0: Currency.wrap(address(0)),
                currency1: Currency.wrap(address(token)),
                fee: 3000,
                tickSpacing: 60,
                hooks: IHooks(address(0))
            })
        );
        vm.stopPrank();
    }

    function _convert(uint256 eth) internal override {
        vm.prank(alice);
        (bool ok,) = address(vault).call{ value: eth }("");
        assertTrue(ok);
        vault.convertAndAddLiquidity(1);
    }
}
