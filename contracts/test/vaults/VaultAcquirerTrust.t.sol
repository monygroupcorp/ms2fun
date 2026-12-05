// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { UniAlignmentVault } from "../../src/vaults/uni/UniAlignmentVault.sol";
import { ZAMMAlignmentVault, IZAMM } from "../../src/vaults/zamm/ZAMMAlignmentVault.sol";
import { RouteAcquirer } from "../../src/shared/RouteAcquirer.sol";
import { IVaultPriceValidator } from "../../src/interfaces/IVaultPriceValidator.sol";
import { IAlignmentRegistry } from "../../src/master/interfaces/IAlignmentRegistry.sol";
import { TestableUniAlignmentVault } from "../helpers/TestableUniAlignmentVault.sol";
import { MockEXECToken } from "../mocks/MockEXECToken.sol";
import { MockZRouter } from "../mocks/MockZRouter.sol";
import { MockZAMM } from "../mocks/MockZAMM.sol";
import { MockWETH } from "../mocks/MockWETH.sol";
import { MockVaultPriceValidator } from "../mocks/MockVaultPriceValidator.sol";
import { MockAlignmentRegistry } from "../mocks/MockAlignmentRegistry.sol";

/// @notice An acquirer that misbehaves in one chosen way. It holds a token float so it can pay out
///         without a router.
contract RogueAcquirer {
    enum Mode {
        KeepEth, // takes the ETH, delivers nothing
        ShortPay, // delivers one token less than minOut
        RefundEth, // delivers minOut but sends 1 wei of the ETH back
        PayThirdParty, // delivers minOut to someone other than the vault
        OverReport // delivers nothing but reports a large amount received
    }

    Mode public mode;
    IERC20 public immutable token;
    address public constant THIRD_PARTY = address(0x7171);

    constructor(IERC20 token_) {
        token = token_;
    }

    function setMode(Mode m) external {
        mode = m;
    }

    function acquireV4(address, uint256 minOut, uint24, int24) external payable returns (uint256) {
        return _act(minOut);
    }

    function acquireVZ(address, uint256 minOut, uint256) external payable returns (uint256) {
        return _act(minOut);
    }

    function _act(uint256 minOut) internal returns (uint256) {
        if (mode == Mode.KeepEth) return minOut;
        if (mode == Mode.ShortPay) {
            token.transfer(msg.sender, minOut - 1);
            return minOut;
        }
        if (mode == Mode.RefundEth) {
            token.transfer(msg.sender, minOut);
            (bool ok,) = msg.sender.call{ value: 1 }("");
            require(ok, "refund failed");
            return minOut;
        }
        if (mode == Mode.PayThirdParty) {
            token.transfer(THIRD_PARTY, minOut);
            return minOut;
        }
        return type(uint128).max; // OverReport
    }
}

/// @title VaultAcquirerTrust
/// @notice Both vault families call their acquirer as an untrusted external contract: the token delta
///         they measure must reach the oracle floor, and their ETH balance must fall by exactly the
///         swap amount. Each way an acquirer can misbehave reverts the convert and leaves the vault's
///         ETH and books as they were; an honest acquirer converts.
contract VaultAcquirerTrustTest is Test {
    uint256 internal constant TARGET_ID = 1;
    address internal constant REF_POOL = address(0xBEEF);
    address internal alice = address(0xA11CE);

    MockEXECToken internal token;
    MockZRouter internal router;
    MockVaultPriceValidator internal validator;
    MockAlignmentRegistry internal registry;
    RogueAcquirer internal rogue;

    TestableUniAlignmentVault internal uni;
    ZAMMAlignmentVault internal zv;
    MockZAMM internal zamm;

    function setUp() public {
        token = new MockEXECToken(1_000_000e18);
        router = new MockZRouter();
        vm.deal(address(router), 100 ether);
        token.transfer(address(router), 100_000e18);

        validator = new MockVaultPriceValidator();
        validator.setEthPer1e18Tokens(1e18); // 1:1 -> an honest 1:1 swap clears the floor
        registry = new MockAlignmentRegistry();
        registry.setTargetActive(TARGET_ID, true);
        registry.setTokenInTarget(TARGET_ID, address(token), true);
        registry.setReferencePool(
            TARGET_ID, address(token), IAlignmentRegistry.ReferencePool({ pool: REF_POOL, kind: 0, twapWindow: 1800 })
        );

        rogue = new RogueAcquirer(IERC20(address(token)));
        token.transfer(address(rogue), 100_000e18);

        // Uni: the test contract owns the clone directly, standing in for its factory.
        uni = TestableUniAlignmentVault(payable(LibClone.clone(address(new TestableUniAlignmentVault()))));
        uni.initialize(
            address(this),
            address(0x1111),
            address(0x2222),
            address(token),
            address(router),
            3000,
            60,
            IVaultPriceValidator(address(validator)),
            IAlignmentRegistry(address(registry)),
            TARGET_ID,
            address(0xFEE)
        );
        uni.setV4PoolKey(
            PoolKey({
                currency0: Currency.wrap(address(0)),
                currency1: Currency.wrap(address(token)),
                fee: 3000,
                tickSpacing: 60,
                hooks: IHooks(address(0))
            })
        );

        zamm = new MockZAMM();
        vm.deal(address(zamm), 100 ether);
        token.transfer(address(zamm), 100_000e18);
        zv = ZAMMAlignmentVault(payable(LibClone.clone(address(new ZAMMAlignmentVault()))));
        zv.initialize(
            address(zamm),
            address(router),
            address(new MockWETH()),
            address(token),
            IZAMM.PoolKey({ id0: 0, id1: 0, token0: address(0), token1: address(token), feeOrHook: 30 }),
            address(0xFEE),
            address(validator),
            IAlignmentRegistry(address(registry)),
            TARGET_ID
        );

        vm.deal(alice, 100 ether);
    }

    function _contribute(address vault) internal {
        vm.prank(alice);
        (bool ok,) = vault.call{ value: 10 ether }("");
        require(ok, "contribution failed");
    }

    // ── an honest acquirer converts ───────────────────────────────────────

    function test_uni_honestAcquirer_converts() public {
        uni.setAcquirer(address(new RouteAcquirer(address(router), address(0), new RouteAcquirer.KnownVenue[](0))));
        _contribute(address(uni));
        uni.convertAndAddLiquidity(1);
        assertGt(uni.totalLPUnits(), 0);
        assertEq(uni.totalPendingETH(), 0);
    }

    function test_zamm_honestAcquirer_converts() public {
        zv.setAcquirer(address(new RouteAcquirer(address(router), address(0), new RouteAcquirer.KnownVenue[](0))));
        _contribute(address(zv));
        zv.convertAndAddLiquidity(1, 0, 0);
        assertGt(zv.totalContributions(), 0);
        assertEq(zv.pendingETH(), 0);
    }

    // ── a rogue acquirer cannot complete a convert ────────────────────────

    function _assertUniRejects(RogueAcquirer.Mode m, bytes4 err) internal {
        rogue.setMode(m);
        uni.setAcquirer(address(rogue));
        _contribute(address(uni));
        uint256 ethBefore = address(uni).balance;
        uint256 pendingBefore = uni.totalPendingETH();

        vm.expectRevert(err);
        uni.convertAndAddLiquidity(1);

        assertEq(address(uni).balance, ethBefore, "vault ETH unchanged");
        assertEq(uni.totalPendingETH(), pendingBefore, "pending ETH unchanged");
        assertEq(uni.totalLPUnits(), 0, "no LP booked");
        assertEq(uni.benefactorShares(alice), 0, "no shares issued");
    }

    function _assertZammRejects(RogueAcquirer.Mode m, bytes4 err) internal {
        rogue.setMode(m);
        zv.setAcquirer(address(rogue));
        _contribute(address(zv));
        uint256 ethBefore = address(zv).balance;
        uint256 pendingBefore = zv.pendingETH();

        vm.expectRevert(err);
        zv.convertAndAddLiquidity(1, 0, 0);

        assertEq(address(zv).balance, ethBefore, "vault ETH unchanged");
        assertEq(zv.pendingETH(), pendingBefore, "pending ETH unchanged");
        assertEq(zv.pendingContribution(alice), 10 ether, "contribution still pending");
        assertEq(zv.totalContributions(), 0, "nothing converted");
    }

    function test_uni_acquirerKeepsEth_reverts() public {
        _assertUniRejects(RogueAcquirer.Mode.KeepEth, UniAlignmentVault.InsufficientOutput.selector);
    }

    function test_uni_acquirerShortPays_reverts() public {
        _assertUniRejects(RogueAcquirer.Mode.ShortPay, UniAlignmentVault.InsufficientOutput.selector);
    }

    function test_uni_acquirerRefundsEth_reverts() public {
        _assertUniRejects(RogueAcquirer.Mode.RefundEth, UniAlignmentVault.AcquirerEthMismatch.selector);
    }

    function test_uni_acquirerPaysThirdParty_reverts() public {
        _assertUniRejects(RogueAcquirer.Mode.PayThirdParty, UniAlignmentVault.InsufficientOutput.selector);
    }

    function test_uni_acquirerOverReports_reverts() public {
        _assertUniRejects(RogueAcquirer.Mode.OverReport, UniAlignmentVault.InsufficientOutput.selector);
    }

    function test_zamm_acquirerKeepsEth_reverts() public {
        _assertZammRejects(RogueAcquirer.Mode.KeepEth, ZAMMAlignmentVault.InsufficientOutput.selector);
    }

    function test_zamm_acquirerShortPays_reverts() public {
        _assertZammRejects(RogueAcquirer.Mode.ShortPay, ZAMMAlignmentVault.InsufficientOutput.selector);
    }

    function test_zamm_acquirerRefundsEth_reverts() public {
        _assertZammRejects(RogueAcquirer.Mode.RefundEth, ZAMMAlignmentVault.AcquirerEthMismatch.selector);
    }

    function test_zamm_acquirerPaysThirdParty_reverts() public {
        _assertZammRejects(RogueAcquirer.Mode.PayThirdParty, ZAMMAlignmentVault.InsufficientOutput.selector);
    }

    function test_zamm_acquirerOverReports_reverts() public {
        _assertZammRejects(RogueAcquirer.Mode.OverReport, ZAMMAlignmentVault.InsufficientOutput.selector);
    }

    // ── a vault never runs without an acquirer ────────────────────────────

    function test_setAcquirer_zeroReverts() public {
        vm.expectRevert(UniAlignmentVault.InvalidAddress.selector);
        uni.setAcquirer(address(0));
        vm.expectRevert(ZAMMAlignmentVault.InvalidAddress.selector);
        zv.setAcquirer(address(0));
    }
}
