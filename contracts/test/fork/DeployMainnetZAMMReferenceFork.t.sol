// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Test } from "forge-std/Test.sol";
import { DeployMainnet } from "../../script/DeployMainnet.s.sol";
import { MainnetAddresses } from "../../script/MainnetAddresses.sol";
import { IAlignmentRegistry } from "../../src/master/interfaces/IAlignmentRegistry.sol";
import { ZAMMReferenceCheckpoint, ZAMMPoolKey } from "../../src/peripherals/ZAMMReferenceCheckpoint.sol";

/// @notice Runs the mainnet deploy from a test: the real config, with unguarded salts so CreateX
///         accepts a sender other than the deployer the guarded set is bound to.
contract DeployMainnetZAMMHarness is DeployMainnet {
    function runForTest() external {
        NetworkConfig memory cfg = _mainnetConfig();
        cfg.saltMasterRegistry = bytes32(uint256(101));
        cfg.saltTreasury = bytes32(uint256(102));
        cfg.saltQueueManager = bytes32(uint256(103));
        cfg.saltGlobalMsgReg = bytes32(uint256(104));
        cfg.saltAlignmentReg = bytes32(uint256(105));
        cfg.saltComponentReg = bytes32(uint256(106));
        cfg.saltNonce = block.timestamp;
        cfg.jsonOutputPath = "";
        deploy(address(this), cfg);
    }
}

/**
 * @title DeployMainnetZAMMReferenceForkTest
 * @notice The mainnet deploy pins the ZAMM token's reference to its real market, ZAMM V0's 1% pool
 *         keyed by its Coins entry, as a kind-1 reference, and leaves the Uniswap-traded targets unpinned
 *         for the owner. Once a window has passed, the floor reads a positive price from it.
 * @dev Fork-gated: skips unless run against mainnet.
 */
contract DeployMainnetZAMMReferenceForkTest is Test {
    address internal constant ZAMM_TOKEN = 0xE9b1cFEA55BAA219e34301f2F31b9FD0921664ED;
    address internal constant CULT_TOKEN = 0x0000000000c5dc95539589fbD24BE07c6C14eCa4;

    DeployMainnetZAMMHarness internal s;

    function setUp() public {
        if (MainnetAddresses.ZAMM_V0.code.length == 0) vm.skip(true);
        s = new DeployMainnetZAMMHarness();
        s.runForTest();
    }

    function test_ZAMMTargetIsPinnedToTheV0CoinsPool() public {
        IAlignmentRegistry.ReferencePool memory ref =
            s.alignmentRegistry().getReferencePool(s.alignmentTargetIds(4), ZAMM_TOKEN);
        assertEq(uint256(ref.kind), 1, "kind 1");
        assertEq(uint256(ref.twapWindow), 1800);

        ZAMMReferenceCheckpoint cp = ZAMMReferenceCheckpoint(ref.pool);
        ZAMMPoolKey memory v0Coins = ZAMMPoolKey({
            id0: 0,
            id1: uint256(uint160(ZAMM_TOKEN)),
            token0: address(0),
            token1: MainnetAddresses.COINS,
            feeOrHook: 100
        });
        assertEq(cp.zamm(), MainnetAddresses.ZAMM_V0);
        assertEq(cp.poolId(), uint256(keccak256(abi.encode(v0Coins))));
        assertEq(cp.token(), ZAMM_TOKEN);
        assertEq(s.alignmentRegistry().zammCheckpointFactory(), address(s.zammCheckpointFactory()));

        vm.warp(block.timestamp + 1800);
        assertGt(s.priceValidator().quoteEthForTokensVia(ref.pool, ref.kind, ref.twapWindow, ZAMM_TOKEN, 1e18), 0);
    }

    function test_UniswapTargetsAreLeftForTheOwner() public view {
        assertEq(s.alignmentRegistry().getReferencePool(s.alignmentTargetIds(0), CULT_TOKEN).pool, address(0));
    }
}
