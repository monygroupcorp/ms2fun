// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { Currency } from "v4-core/types/Currency.sol";

import { ZAMMAlignmentVault, IZAMM } from "../../src/vaults/zamm/ZAMMAlignmentVault.sol";
import { MockZAMM } from "../mocks/MockZAMM.sol";
import { MockZRouter } from "../mocks/MockZRouter.sol";
import { MockEXECToken } from "../mocks/MockEXECToken.sol";
import { MockAlignmentRegistry } from "../mocks/MockAlignmentRegistry.sol";
import { MockVaultPriceValidator } from "../mocks/MockVaultPriceValidator.sol";
import { IAlignmentRegistry } from "../../src/master/interfaces/IAlignmentRegistry.sol";
import { RouteAcquirer } from "../../src/shared/RouteAcquirer.sol";

contract Finding3_ZAMMHarvestSameBlockTest is Test {
    ZAMMAlignmentVault public vault;
    MockZAMM public mockZamm;
    MockZRouter public mockZRouter;
    MockEXECToken public token;
    IZAMM.PoolKey public poolKey;

    address alice = address(0xA);
    address treasury = address(0x99);

    function setUp() public {
        token = new MockEXECToken(1_000_000e18);
        mockZamm = new MockZAMM();
        mockZRouter = new MockZRouter();
        vm.deal(address(mockZamm), 100 ether);
        vm.deal(address(mockZRouter), 100 ether);
        token.transfer(address(mockZamm), 100_000e18);
        token.transfer(address(mockZRouter), 100_000e18);

        poolKey = IZAMM.PoolKey({ id0: 0, id1: 0, token0: address(0), token1: address(token), feeOrHook: 30 });

        MockAlignmentRegistry registry = new MockAlignmentRegistry();
        registry.setReferencePool(
            1, address(token), IAlignmentRegistry.ReferencePool({ pool: address(0xBEEF), kind: 0, twapWindow: 1800 })
        );
        MockVaultPriceValidator validator = new MockVaultPriceValidator();
        validator.setEthPer1e18Tokens(1e18); // honest 1:1 mock swaps clear the floor

        ZAMMAlignmentVault impl = new ZAMMAlignmentVault();
        vault = ZAMMAlignmentVault(payable(LibClone.clone(address(impl))));
        vault.initialize(
            address(mockZamm),
            address(mockZRouter),
            address(0xE7), // WETH fallback rail (nonzero)
            address(token),
            poolKey,
            treasury,
            address(validator),
            IAlignmentRegistry(address(registry)),
            1
        );
        vault.setAcquirer(
            address(new RouteAcquirer(address(mockZRouter), address(0), new RouteAcquirer.KnownVenue[](0)))
        );

        // Seed: contribute + convert
        vm.deal(alice, 100 ether);
        vm.prank(alice);
        vault.receiveContribution{ value: 1 ether }(Currency.wrap(address(0)), 1 ether, alice);
        vault.convertAndAddLiquidity(0, 0, 0);

        // Simulate fee growth: inflate reserves so harvest detects fees
        mockZamm.setPool(vault.poolId(), 200 ether, 1000e18, 1000 ether);
    }

    /// @notice Two harvest calls in same block must revert on the second
    function test_harvest_revertsOnSameBlockCall() public {
        vault.harvest(0);

        vm.expectRevert(ZAMMAlignmentVault.HarvestSameBlock.selector);
        vault.harvest(0);
    }

    /// @notice Harvest in a subsequent block succeeds
    function test_harvest_succeedsInNextBlock() public {
        vault.harvest(0);

        vm.roll(block.number + 1);
        mockZamm.setPool(vault.poolId(), 200 ether, 1000e18, 1000 ether);
        vault.harvest(0);
    }
}
