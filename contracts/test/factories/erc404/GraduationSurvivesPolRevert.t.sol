// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test, Vm } from "forge-std/Test.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { DN404Mirror } from "dn404/src/DN404Mirror.sol";

import { ERC404BondingInstance } from "../../../src/factories/erc404/ERC404BondingInstance.sol";
import { ERC404BondingOps } from "../../../src/factories/erc404/ERC404BondingOps.sol";
import { LiquidityDeployerModule } from "../../../src/factories/erc404/LiquidityDeployerModule.sol";
import { CurveParamsComputer } from "../../../src/factories/erc404/CurveParamsComputer.sol";
import { BondingCurveMath } from "../../../src/factories/erc404/libraries/BondingCurveMath.sol";
import { IProtocolOwnedLiquidity } from "../../../src/interfaces/IProtocolOwnedLiquidity.sol";

import { MockMasterRegistry } from "../../mocks/MockMasterRegistry.sol";
import { MockVault } from "../../mocks/MockVault.sol";
import { MockV4PoolManagerWithTick } from "./GraduationFundsProtocolOwnedLiquidity.t.sol";

import { PoolKey } from "v4-core/types/PoolKey.sol";

/// @notice Stands in for a POL contract that always refuses the deposit — the exact shape of
///         `ProtocolOwnedLiquidityV1.receivePOL` reverting `POLAlreadyDeployed` when a position for the
///         instance already exists.
contract MockRevertingPOL is IProtocolOwnedLiquidity {
    error POLAlreadyDeployed();

    function receivePOL(address, PoolKey calldata, int24, int24, uint256, uint256) external payable {
        revert POLAlreadyDeployed();
    }
}

/**
 * @title GraduationSurvivesPolRevertTest
 * @notice `LiquidityDeployerModule._fundProtocolOwnedLiquidity` calls `receivePOL` inside a try/catch:
 *         a revert (e.g. `POLAlreadyDeployed`, or any other POL-side failure) sends that cut to the
 *         protocol treasury instead and graduation completes, rather than bricking on the POL leg.
 */
contract GraduationSurvivesPolRevertTest is Test {
    address internal owner = address(0xA11CE);
    address internal buyer = address(0xB0B);
    address internal treasury = address(0x7EA);
    address internal weth = address(0xBEEF);

    uint256 internal constant NFT_COUNT = 1000;
    uint256 internal constant UNIT = 1e18;
    uint256 internal constant MAX_SUPPLY = NFT_COUNT * UNIT;
    uint256 internal constant TARGET_ETH = 10 ether;
    uint256 internal constant PROD_BPS = 1000;

    ERC404BondingInstance internal instance;
    LiquidityDeployerModule internal deployer;
    MockRevertingPOL internal pol;
    MockMasterRegistry internal registry;
    MockVault internal vault;
    MockV4PoolManagerWithTick internal poolManager;

    function _rig(uint16 polFeeBps) internal {
        registry = new MockMasterRegistry();
        vault = new MockVault();
        poolManager = new MockV4PoolManagerWithTick();
        deployer = new LiquidityDeployerModule(address(poolManager), weth, 3000, 60, address(registry));

        pol = new MockRevertingPOL();
        deployer.setProtocolOwnedLiquidity(address(pol));
        deployer.setPolFeeBps(polFeeBps);

        CurveParamsComputer curveComputer = new CurveParamsComputer(address(this));
        BondingCurveMath.Params memory curve = curveComputer.computeCurveParams(NFT_COUNT, TARGET_ETH, 1, PROD_BPS);

        vm.startPrank(owner);
        ERC404BondingInstance impl = new ERC404BondingInstance(address(new ERC404BondingOps()));
        instance = ERC404BondingInstance(payable(LibClone.clone(address(impl))));
        DN404Mirror mirror = new DN404Mirror(owner);
        instance.initialize(
            owner,
            address(vault),
            ERC404BondingInstance.BondingParams({
                maxSupply: MAX_SUPPLY,
                unit: UNIT,
                liquidityReserveBps: PROD_BPS,
                declaredMaxAllowanceBps: 0,
                curve: curve
            }),
            address(deployer),
            address(0),
            address(mirror)
        );
        instance.initializeProtocol(
            ERC404BondingInstance.ProtocolParams({
                globalMessageRegistry: address(0x700),
                protocolTreasury: treasury,
                masterRegistry: address(registry),
                bondingFeeBps: 100,
                weth: weth
            })
        );
        instance.initializeMetadata("POL Revert", "POLR", "", "", "");
        instance.setBondingOpenTime(block.timestamp + 1);
        instance.setBondingActive(true);
        vm.stopPrank();
        vm.warp(block.timestamp + 1);
    }

    function _buyPercent(uint256 pct) internal {
        uint256 amount = ((MAX_SUPPLY - instance.liquidityReserve()) * pct) / 100;
        vm.deal(buyer, 1000 ether);
        vm.startPrank(buyer);
        instance.setSkipNFT(true);
        instance.buyBonding{ value: 1000 ether }(amount, type(uint256).max, false, bytes(""), bytes(""), 0);
        vm.stopPrank();
    }

    function _graduate() internal returns (Vm.Log[] memory logs) {
        vm.recordLogs();
        vm.prank(owner);
        instance.deployLiquidity(0);
        logs = vm.getRecordedLogs();
    }

    function _findEvent(Vm.Log[] memory logs, bytes32 sig) internal view returns (bool seen, uint256 ethAmount) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(deployer) && logs[i].topics[0] == sig) {
                seen = true;
                ethAmount = abi.decode(logs[i].data, (uint256));
            }
        }
    }

    /// @notice THE REVERT SURVIVES. A POL that reverts `POLAlreadyDeployed` does not brick graduation:
    ///         the cut lands at the treasury instead, and `ProtocolOwnedLiquidityFundingSkipped` fires
    ///         where `ProtocolOwnedLiquidityFunded` would have.
    function test_graduationSurvivesReceivePolRevert() public {
        _rig(10_000); // the whole protocol fee leg, to make the treasury-got-it-anyway assertion crisp
        _buyPercent(100);

        uint256 treasuryBefore = treasury.balance;
        Vm.Log[] memory logs = _graduate();

        (bool funded,) = _findEvent(logs, keccak256("ProtocolOwnedLiquidityFunded(address,uint256)"));
        assertFalse(funded, "a reverting POL never emits ProtocolOwnedLiquidityFunded");

        (bool skipped, uint256 skippedAmount) =
            _findEvent(logs, keccak256("ProtocolOwnedLiquidityFundingSkipped(address,uint256)"));
        assertTrue(skipped, "the skipped-POL fallback fires on a receivePOL revert");
        assertGt(skippedAmount, 0, "a real amount was redirected");

        assertEq(treasury.balance, treasuryBefore + skippedAmount, "the whole fee leg still reached the treasury");
        assertEq(address(pol).balance, 0, "the reverting call never kept the ETH it refused");
    }

    /// @notice A partial bps: the POL slice falls back to the treasury on revert, on top of the 60% of
    ///         the fee leg that was never diverted and reaches the treasury as its own direct payment.
    function test_graduationSurvivesReceivePolRevert_partialBps() public {
        _rig(4_000); // 40% of the protocol fee leg would have gone to POL
        _buyPercent(100);

        uint256 treasuryBefore = treasury.balance;
        Vm.Log[] memory logs = _graduate();

        (bool skipped, uint256 skippedAmount) =
            _findEvent(logs, keccak256("ProtocolOwnedLiquidityFundingSkipped(address,uint256)"));
        assertTrue(skipped, "the skipped-POL fallback fires on a receivePOL revert");

        bytes32 feePaidSig = keccak256("GraduationFeePaid(address,uint256)");
        uint256 feePaidTotal;
        uint256 feePaidEvents;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(deployer) && logs[i].topics[0] == feePaidSig) {
                feePaidEvents++;
                feePaidTotal += abi.decode(logs[i].data, (uint256));
            }
        }
        assertEq(feePaidEvents, 2, "the direct 60% and the POL fallback's 40% are paid as two separate transfers");
        assertEq(treasury.balance, treasuryBefore + feePaidTotal, "every GraduationFeePaid transfer landed");
        assertGt(feePaidTotal, skippedAmount, "the treasury received more than just the reverted POL slice");
    }
}
