// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Test } from "forge-std/Test.sol";
import { DeployMainnet } from "../../script/DeployMainnet.s.sol";
import { MainnetAddresses } from "../../script/MainnetAddresses.sol";
import { PinZammReference } from "../../script/PinZammReference.s.sol";
import { RouteAcquirer } from "../../src/shared/RouteAcquirer.sol";
import { IAlignmentRegistry } from "../../src/master/interfaces/IAlignmentRegistry.sol";
import { ZAMMReferenceCheckpoint, ZAMMPoolKey } from "../../src/peripherals/ZAMMReferenceCheckpoint.sol";

/// @notice Runs the mainnet deploy from a test, with unguarded salts so CreateX accepts a sender other
///         than the deployer the guarded set is bound to. `leaveZammUnpinned` drops ZAMM's known venue,
///         so the deploy pins nothing for it.
contract DeployMainnetPinHarness is DeployMainnet {
    function runForTest(bool leaveZammUnpinned) external {
        NetworkConfig memory cfg = _mainnetConfig();
        cfg.saltMasterRegistry = bytes32(uint256(201));
        cfg.saltTreasury = bytes32(uint256(202));
        cfg.saltQueueManager = bytes32(uint256(203));
        cfg.saltGlobalMsgReg = bytes32(uint256(204));
        cfg.saltAlignmentReg = bytes32(uint256(205));
        cfg.saltComponentReg = bytes32(uint256(206));
        cfg.saltNonce = block.timestamp;
        cfg.jsonOutputPath = "";
        if (leaveZammUnpinned) cfg.alignmentTargets[4].knownVenue.kind = RouteAcquirer.VenueKind.NONE;
        deploy(address(this), cfg);
    }
}

/**
 * @title PinZammReferenceForkTest
 * @notice `PinZammReference`'s batch, executed as the registry's owner the way the Timelock executes it:
 *         re-pinning ZAMM to the pool the deploy pins reuses the deploy's checkpoint, and pinning a ZAMM
 *         left unpinned lands a kind-1 reference the floor reads once its checkpoint is a window old.
 * @dev Fork-gated: skips unless run against mainnet.
 */
contract PinZammReferenceForkTest is Test {
    address internal constant ZAMM_TOKEN = 0xE9b1cFEA55BAA219e34301f2F31b9FD0921664ED;

    DeployMainnetPinHarness internal s;
    PinZammReference internal pin;

    function setUp() public {
        if (MainnetAddresses.ZAMM_V0.code.length == 0) vm.skip(true);
        s = new DeployMainnetPinHarness();
        pin = new PinZammReference();
    }

    function _zammTarget() internal view returns (uint256) {
        return s.alignmentTargetIds(4);
    }

    function _reference() internal view returns (IAlignmentRegistry.ReferencePool memory) {
        return s.alignmentRegistry().getReferencePool(_zammTarget(), ZAMM_TOKEN);
    }

    /// @dev The batch, as the Timelock would execute it: the registry's owner is the deployer here.
    function _execute(address checkpoint) internal {
        PinZammReference.Call[] memory calls =
            pin.referenceCalls(address(s.alignmentRegistry()), _zammTarget(), checkpoint);
        for (uint256 i; i < calls.length; i++) {
            vm.prank(address(s));
            (bool ok, bytes memory ret) = calls[i].to.call(calls[i].data);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }

    function test_DefaultPoolIsTheOneTheDeployPins() public {
        s.runForTest(false);
        address deployed = _reference().pool;
        assertEq(pin.checkpointOf(s.zammCheckpointFactory()), deployed, "same checkpoint");

        _execute(deployed);
        IAlignmentRegistry.ReferencePool memory ref = _reference();
        assertEq(ref.pool, deployed);
        assertEq(uint256(ref.kind), 1);
        assertEq(uint256(ref.twapWindow), 1800);
    }

    function test_PinsAnUnpinnedZamm() public {
        s.runForTest(true);
        assertEq(_reference().pool, address(0), "the deploy left ZAMM unpinned");
        assertEq(pin.checkpointOf(s.zammCheckpointFactory()), address(0), "no checkpoint yet");

        // `createCheckpoint()`: permissionless.
        (address zamm, ZAMMPoolKey memory key) = pin.poolKey();
        vm.prank(makeAddr("anyone"));
        address checkpoint = s.zammCheckpointFactory().create(zamm, key);
        assertEq(pin.checkpointOf(s.zammCheckpointFactory()), checkpoint);
        assertEq(ZAMMReferenceCheckpoint(checkpoint).zamm(), MainnetAddresses.ZAMM_V0);
        assertEq(ZAMMReferenceCheckpoint(checkpoint).token(), ZAMM_TOKEN);

        // The Timelock's delay passes between the proposal and the execution, warming the checkpoint.
        vm.warp(block.timestamp + 1 days);
        _execute(checkpoint);
        IAlignmentRegistry.ReferencePool memory ref = _reference();
        assertEq(ref.pool, checkpoint);
        assertEq(uint256(ref.kind), 1);
        assertGt(s.priceValidator().quoteEthForTokensVia(ref.pool, ref.kind, ref.twapWindow, ZAMM_TOKEN, 1e18), 0);
    }
}
