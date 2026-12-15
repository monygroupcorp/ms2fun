// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Test } from "forge-std/Test.sol";
import { DeployCore, noKnownVenue } from "../../script/DeployCore.sol";
import { CREATEX } from "../../src/shared/CreateXConstants.sol";
import { CREATEX_BYTECODE } from "createx-forge/script/CreateX.d.sol";
import { MasterRegistryV1 } from "../../src/master/MasterRegistryV1.sol";
import { IMasterRegistry } from "../../src/master/interfaces/IMasterRegistry.sol";
import { IAlignmentVault } from "../../src/interfaces/IAlignmentVault.sol";
import { IZAMM, ZAMMAlignmentVault } from "../../src/vaults/zamm/ZAMMAlignmentVault.sol";
import { ZAMMAlignmentVaultFactory } from "../../src/vaults/zamm/ZAMMAlignmentVaultFactory.sol";
import { UniAlignmentVault } from "../../src/vaults/uni/UniAlignmentVault.sol";
import { IVaultPriceValidator } from "../../src/interfaces/IVaultPriceValidator.sol";
import { IAlignmentRegistry } from "../../src/master/interfaces/IAlignmentRegistry.sol";
import { RouteAcquirer } from "../../src/shared/RouteAcquirer.sol";
import { MockAlignmentRegistry } from "../mocks/MockAlignmentRegistry.sol";
import { MockMasterRegistry } from "../mocks/MockMasterRegistry.sol";

/// @title VaultFlavorsTest
/// @notice Coverage for the vault-flavors promotion (Yield + LP families): all four vault families
///         register per alignment target, self-report the four `vaultType()` discriminators, and gate
///         wizard availability on `isLiquidityReady()` (O2). Also exercises the ZAMM post-init
///         pool-key wiring gap-fill (`setPoolKey` / factory `setVaultPoolKey`).
contract VaultFlavorsTest is Test {
    address constant STUB_LINK = 0x779877A7B0D9E8603169DdbD7836e478b4624789;
    // Stub external singletons — nonzero so the factories instantiate; vault initializers only STORE
    // these (no calls at deploy), except the Aave path which calls weth.approve(stataToken) — covered
    // by the RETURN_TRUE etch on weth below.
    address constant STUB_ZAMM = address(0xADD0);
    address constant STUB_STATA = address(0xADD3);
    // Nonzero best-route quoter used to prove the deploy path wires it into every vault (F1 enablement).
    address constant STUB_QUOTER = address(0xADD5);

    bytes constant RETURN_TRUE = hex"600160005260206000f3";

    DeployCore s;

    function setUp() public {
        vm.etch(CREATEX, CREATEX_BYTECODE);
        vm.etch(STUB_LINK, RETURN_TRUE); // doubles as weth stub — approve() returns true
        // The Aave deploy path asserts the stataToken's `asset()` equals the endowment family's WETH,
        // so the stub must answer it. `cfg.aaveWeth` is left unset in this config, which resolves to
        // `cfg.weth` (STUB_LINK) — the default path every network but Sepolia takes.
        vm.mockCall(STUB_STATA, abi.encodeWithSignature("asset()"), abi.encode(STUB_LINK));

        s = new DeployCore();
        s.deploy(address(s), _allFamiliesConfig());
    }

    /// @dev One target with ALL FOUR vault families enabled, using nonzero stub externals.
    function _allFamiliesConfig() internal pure returns (DeployCore.NetworkConfig memory cfg) {
        DeployCore.AlignmentTargetConfig[] memory targets = new DeployCore.AlignmentTargetConfig[](1);
        targets[0] = DeployCore.AlignmentTargetConfig({
            token: STUB_LINK,
            symbol: "LINK",
            name: "Chainlink",
            description: "Test alignment target",
            deployUniVault: true,
            deployZAMMVault: true,
            communityPayout: address(0),
            referencePool: address(0),
            knownVenue: noKnownVenue()
        });

        cfg.chainId = 1337;
        cfg.weth = STUB_LINK; // etched RETURN_TRUE — Aave init's approve() succeeds
        cfg.v4PoolManager = address(1);
        cfg.zamm = STUB_ZAMM;
        cfg.aaveStataToken = STUB_STATA;
        cfg.saltMasterRegistry = bytes32(uint256(1));
        cfg.saltTreasury = bytes32(uint256(2));
        cfg.saltQueueManager = bytes32(uint256(3));
        cfg.saltGlobalMsgReg = bytes32(uint256(4));
        cfg.saltAlignmentReg = bytes32(uint256(5));
        cfg.saltComponentReg = bytes32(uint256(6));
        cfg.priceDeviationBps = 1000;
        cfg.twapSeconds = 1800;
        cfg.zrouterFee = 3000;
        cfg.zrouterTickSpacing = 60;
        cfg.zammFeeOrHook = 100;
        cfg.alignmentTargets = targets;
        cfg.jsonOutputPath = "";
    }

    // ── All three families register per target ───────────────────────────────

    function test_threeVaultFamiliesRegisteredPerTarget() public view {
        uint256 targetId = s.alignmentTargetIds(0);
        _assertRegistered(s.uniVaults(0), targetId);
        _assertRegistered(s.zammVaults(0), targetId);
        _assertRegistered(s.aaveVaults(0), targetId);
    }

    function _assertRegistered(address vault, uint256 targetId) internal view {
        IMasterRegistry.VaultInfo memory info = MasterRegistryV1(s.masterRegistry()).getVaultInfo(vault);
        assertEq(info.vault, vault, "registered vault");
        assertEq(info.targetId, targetId, "vault target");
        assertTrue(info.active, "vault active");
    }

    // ── vaultType() discriminators ───────────────────────────────────────────

    function test_vaultTypeDiscriminators() public view {
        assertEq(IAlignmentVault(payable(s.uniVaults(0))).vaultType(), "UniswapV4LP");
        assertEq(IAlignmentVault(payable(s.zammVaults(0))).vaultType(), "ZAMMLP");
        assertEq(IAlignmentVault(payable(s.aaveVaults(0))).vaultType(), "AaveEndowment");
    }

    // ── isLiquidityReady() — deploy wires each LP family so it's selectable (O2) ─────

    function test_allDeployedVaultsAreLiquidityReady() public view {
        assertTrue(_ready(s.uniVaults(0)), "uni ready");
        assertTrue(_ready(s.zammVaults(0)), "zamm ready");
        assertTrue(_ready(s.aaveVaults(0)), "aave ready");
    }

    function _ready(address vault) internal view returns (bool ok) {
        (, bytes memory ret) = vault.staticcall(abi.encodeWithSignature("isLiquidityReady()"));
        ok = abi.decode(ret, (bool));
    }

    // ── ZAMM pool-key wiring gap-fill + O2 gate ──────────────────────────────

    /// @dev A ZAMM vault deployed with a ZERO pool key is NOT liquidity-ready (wizard hides it);
    ///      wiring the real ETH/token key via the factory flips it ready. Guards the O2 contract.
    function test_zammPoolKeyWiringGate() public {
        MockAlignmentRegistry reg = new MockAlignmentRegistry();
        reg.setTargetActive(1, true);
        reg.setTokenInTarget(1, STUB_LINK, true);
        ZAMMAlignmentVaultFactory f = new ZAMMAlignmentVaultFactory(
            STUB_ZAMM,
            address(1),
            address(0xE7), // weth fallback rail (nonzero)
            address(2),
            IVaultPriceValidator(address(3)),
            IAlignmentRegistry(address(reg)),
            address(new MockMasterRegistry()),
            address(new RouteAcquirer(address(1), address(0), new RouteAcquirer.KnownVenue[](0)))
        );

        IZAMM.PoolKey memory zero; // token1 == address(0) → unwired
        address vault = f.deployVault(bytes32(uint256(0xF1A)), STUB_LINK, 1, zero);

        assertFalse(_ready(vault), "unwired ZAMM must not be liquidity-ready");

        IZAMM.PoolKey memory key =
            IZAMM.PoolKey({ id0: 0, id1: 0, token0: address(0), token1: STUB_LINK, feeOrHook: 100 });
        f.setVaultPoolKey(vault, key);

        assertTrue(_ready(vault), "wired ZAMM must be liquidity-ready");
        assertEq(ZAMMAlignmentVault(payable(vault)).getPoolKey().token1, STUB_LINK, "pool key stored");
    }

    /// @dev Only the factory owner (deployer/protocol) may wire the pool key — a front-runner cannot
    ///      point the vault at a manipulated pool before the real key is set.
    function test_zammSetVaultPoolKeyOnlyOwner() public {
        MockAlignmentRegistry reg = new MockAlignmentRegistry();
        reg.setTargetActive(1, true);
        reg.setTokenInTarget(1, STUB_LINK, true);
        ZAMMAlignmentVaultFactory f = new ZAMMAlignmentVaultFactory(
            STUB_ZAMM,
            address(1),
            address(0xE7), // weth fallback rail (nonzero)
            address(2),
            IVaultPriceValidator(address(3)),
            IAlignmentRegistry(address(reg)),
            address(new MockMasterRegistry()),
            address(new RouteAcquirer(address(1), address(0), new RouteAcquirer.KnownVenue[](0)))
        );
        IZAMM.PoolKey memory zero;
        address vault = f.deployVault(bytes32(uint256(0xF1B)), STUB_LINK, 1, zero);

        IZAMM.PoolKey memory key =
            IZAMM.PoolKey({ id0: 0, id1: 0, token0: address(0), token1: STUB_LINK, feeOrHook: 100 });
        vm.prank(address(0xBEEF));
        vm.expectRevert();
        f.setVaultPoolKey(vault, key);
    }

    // ── F1: best-route enablement wiring ────────────────────────────────────

    /// @dev The finding-1 regression: the default deploy config carries no zQuoter (`cfg.zQuoter == 0`),
    ///      so the acquirer every vault is wired to runs best-route DISABLED (fixed-pool fallback only).
    ///      This pins that the multi-venue purchase capability is off by default — the state that
    ///      silently shipped — and that both families share the one acquirer DeployCore deploys.
    function test_bestRouteDisabledByDefault() public view {
        address acq = address(s.routeAcquirer());
        assertEq(address(UniAlignmentVault(payable(s.uniVaults(0))).acquirer()), acq, "uni: wired to the acquirer");
        assertEq(address(ZAMMAlignmentVault(payable(s.zammVaults(0))).acquirer()), acq, "zamm: wired to the acquirer");
        assertEq(RouteAcquirer(acq).zQuoter(), address(0), "quoter unset by default");
    }

    /// @dev Setting `cfg.zQuoter` to a real quoter must thread it through DeployCore into the acquirer
    ///      both LP vault factories wire onto every deployed vault at deploy time — best-route ENABLED,
    ///      no post-deploy admin action required. This is the load-bearing F1 fix (the deploy scripts
    ///      passed `address(0)` at every site).
    function test_bestRouteEnabledWhenConfigWiresQuoter() public {
        DeployCore s2 = new DeployCore();
        DeployCore.NetworkConfig memory cfg = _allFamiliesConfig();
        cfg.zQuoter = STUB_QUOTER;
        // Distinct CREATE3 proxy salts so s2's core proxies don't collide with setUp()'s deploy.
        cfg.saltMasterRegistry = bytes32(uint256(11));
        cfg.saltTreasury = bytes32(uint256(12));
        cfg.saltQueueManager = bytes32(uint256(13));
        cfg.saltGlobalMsgReg = bytes32(uint256(14));
        cfg.saltAlignmentReg = bytes32(uint256(15));
        cfg.saltComponentReg = bytes32(uint256(16));
        s2.deploy(address(s2), cfg);

        assertEq(_vaultQuoter(s2.uniVaults(0)), STUB_QUOTER, "uni: quoter wired at deploy");
        assertEq(_vaultQuoter(s2.zammVaults(0)), STUB_QUOTER, "zamm: quoter wired at deploy");
    }

    function _vaultQuoter(address vault) internal view returns (address) {
        (, bytes memory ret) = vault.staticcall(abi.encodeWithSignature("acquirer()"));
        return RouteAcquirer(abi.decode(ret, (address))).zQuoter();
    }
}
