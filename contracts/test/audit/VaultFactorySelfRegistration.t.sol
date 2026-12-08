// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { Ownable } from "solady/auth/Ownable.sol";
import { MasterRegistryV1 } from "../../src/master/MasterRegistryV1.sol";
import { AlignmentRegistryV1 } from "../../src/master/AlignmentRegistryV1.sol";
import { IAlignmentRegistry } from "../../src/master/interfaces/IAlignmentRegistry.sol";
import { IMasterRegistry } from "../../src/master/interfaces/IMasterRegistry.sol";
import { IVaultPriceValidator } from "../../src/interfaces/IVaultPriceValidator.sol";
import { UniAlignmentVaultFactory } from "../../src/vaults/uni/UniAlignmentVaultFactory.sol";
import { ZAMMAlignmentVaultFactory } from "../../src/vaults/zamm/ZAMMAlignmentVaultFactory.sol";
import { IZAMM } from "../../src/vaults/zamm/ZAMMAlignmentVault.sol";
import { RouteAcquirer } from "../../src/shared/RouteAcquirer.sol";
import { MockZRouter } from "../mocks/MockZRouter.sol";
import { MockVaultPriceValidator } from "../mocks/MockVaultPriceValidator.sol";
import { MockEXECToken } from "../mocks/MockEXECToken.sol";
import { CREATEX } from "../../src/shared/CreateXConstants.sol";
import { CREATEX_BYTECODE } from "createx-forge/script/CreateX.d.sol";
import { SeedSepolia } from "../../script/SeedSepolia.s.sol";

/// @dev Exposes the seed's factory precondition so it can be checked without a Sepolia fork.
contract SeedSepoliaHarness is SeedSepolia {
    function requireSelfRegistering(address masterRegistry, address factory) external view {
        Deployed memory d;
        d.masterRegistry = masterRegistry;
        _requireSelfRegistering(d, factory, "UNI");
    }
}

/// @title Uniswap/ZAMM vault-factory self-registration, against the real registries
/// @notice The factories' own unit tests use `MockMasterRegistry`, which skips every check
///         `MasterRegistryV1.registerVault` makes. These run both factories against the real
///         MasterRegistryV1 + AlignmentRegistryV1: the derived name and hardcoded URI, the
///         registration-before-deploy ordering, the longest admitted target title, the
///         per-(target, token) dedup, and the seed's refusal of a factory that is not a registrar.
///         See audits/2026-12-08-vault-factory-self-registration.md.
contract VaultFactorySelfRegistrationTest is Test {
    MasterRegistryV1 internal registry;
    AlignmentRegistryV1 internal alignmentRegistry;
    UniAlignmentVaultFactory internal uni;
    ZAMMAlignmentVaultFactory internal zamm;
    MockEXECToken internal token;
    MockZRouter internal zRouter;

    uint256 internal nonce;

    function setUp() public {
        vm.etch(CREATEX, CREATEX_BYTECODE);
        token = new MockEXECToken(1_000_000e18);
        zRouter = new MockZRouter();

        registry = new MasterRegistryV1();
        registry.initialize(address(this));
        alignmentRegistry = new AlignmentRegistryV1(makeAddr("weth"), address(0), address(0), address(0));
        alignmentRegistry.initialize(address(this));
        registry.setAlignmentRegistry(address(alignmentRegistry));

        address acquirer = address(new RouteAcquirer(address(zRouter), address(0), new RouteAcquirer.KnownVenue[](0)));
        MockVaultPriceValidator validator = new MockVaultPriceValidator();

        uni = new UniAlignmentVaultFactory(
            makeAddr("weth"),
            makeAddr("poolManager"),
            address(zRouter),
            3000,
            60,
            makeAddr("treasury"),
            IVaultPriceValidator(address(validator)),
            IAlignmentRegistry(address(alignmentRegistry)),
            address(registry),
            acquirer
        );
        zamm = new ZAMMAlignmentVaultFactory(
            address(0xADD0),
            address(zRouter),
            makeAddr("weth"),
            makeAddr("treasury"),
            IVaultPriceValidator(address(validator)),
            IAlignmentRegistry(address(alignmentRegistry)),
            address(registry),
            acquirer
        );
    }

    // ── helpers ──────────────────────────────────────────────────────────────

    function _target(string memory title) internal returns (uint256) {
        IAlignmentRegistry.AlignmentAsset[] memory assets = new IAlignmentRegistry.AlignmentAsset[](1);
        assets[0] =
            IAlignmentRegistry.AlignmentAsset({ token: address(token), symbol: "TKN", info: "", metadataURI: "" });
        return alignmentRegistry.registerAlignmentTarget(title, "desc", "", assets);
    }

    function _registerBoth() internal {
        registry.registerFactory(
            address(uni),
            "UNIV4",
            "Uniswap-V4-Vault-Factory",
            "Uniswap V4 LP Vault",
            "https://ms2.fun",
            new bytes32[](0),
            address(this)
        );
        registry.registerFactory(
            address(zamm),
            "ZAMM",
            "ZAMM-Vault-Factory",
            "ZAMM LP Vault",
            "https://ms2.fun",
            new bytes32[](0),
            address(this)
        );
    }

    function _deployUni(uint256 targetId) internal returns (address) {
        return uni.deployVault(bytes32(++nonce), address(token), targetId, IVaultPriceValidator(address(0)));
    }

    function _deployZamm(uint256 targetId) internal returns (address) {
        IZAMM.PoolKey memory key =
            IZAMM.PoolKey({ id0: 0, id1: 0, token0: address(0), token1: address(token), feeOrHook: 30 });
        return zamm.deployVault(bytes32(++nonce), address(token), targetId, key);
    }

    function _title(uint256 len) internal pure returns (string memory) {
        bytes memory b = new bytes(len);
        for (uint256 i; i < len; ++i) {
            b[i] = "A";
        }
        return string(b);
    }

    // ── self-registration ──────────────────────────────────────────────────────

    function test_selfRegistersWithDerivedNameAndHardcodedURI() public {
        _registerBoth();
        uint256 id = _target("Remilia");
        address u = _deployUni(id);
        address z = _deployZamm(id);

        IMasterRegistry.VaultInfo memory ui = registry.getVaultInfo(u);
        IMasterRegistry.VaultInfo memory zi = registry.getVaultInfo(z);
        assertEq(ui.name, "Remilia Uniswap LP Vault");
        assertEq(zi.name, "Remilia ZAMM LP Vault");
        assertEq(ui.metadataURI, "https://ms2.fun");
        assertEq(zi.metadataURI, "https://ms2.fun");
        assertEq(ui.creator, address(this));
        assertTrue(registry.isVaultRegistered(u) && registry.isVaultRegistered(z));
    }

    // ── ordering: a factory deploys only while it is an active registrar ───────

    function test_unregisteredFactoryCannotDeploy() public {
        uint256 id = _target("Remilia");
        vm.expectRevert(Ownable.Unauthorized.selector);
        _deployUni(id);
        vm.expectRevert(Ownable.Unauthorized.selector);
        _deployZamm(id);
    }

    function test_deactivatedFactoryCannotDeploy() public {
        _registerBoth();
        uint256 id = _target("Remilia");
        registry.deactivateFactory(address(uni));
        vm.expectRevert(Ownable.Unauthorized.selector);
        _deployUni(id);
    }

    // ── L-1: every title the alignment registry admits can have a vault ────────

    function test_longestAdmittedTitleStillDeploys() public {
        _registerBoth();
        uint256 id = _target(_title(256));
        address u = _deployUni(id);
        address z = _deployZamm(id);
        assertEq(registry.getVaultInfo(u).name, string.concat(_title(256), " Uniswap LP Vault"));
        assertEq(registry.getVaultInfo(z).name, string.concat(_title(256), " ZAMM LP Vault"));
    }

    // ── I-1: one vault per (target, token) per factory ─────────────────────────

    function test_secondVaultForSameTargetAndTokenReverts() public {
        _registerBoth();
        uint256 id = _target("Remilia");
        address u = _deployUni(id);
        address z = _deployZamm(id);
        bytes32 key = keccak256(abi.encode(id, address(token)));
        assertEq(uni.canonicalVault(key), u);
        assertEq(zamm.canonicalVault(key), z);

        // A different salt does not get round it.
        vm.expectRevert(UniAlignmentVaultFactory.VaultAlreadyExists.selector);
        _deployUni(id);
        vm.expectRevert(ZAMMAlignmentVaultFactory.VaultAlreadyExists.selector);
        _deployZamm(id);
    }

    function test_sameTokenUnderAnotherTargetStillDeploys() public {
        _registerBoth();
        _deployUni(_target("Remilia"));
        address second = _deployUni(_target("Milady"));
        assertTrue(registry.isVaultRegistered(second));
    }

    // ── I-2: the Sepolia seed refuses a factory that would not register its vaults ──

    function test_seedRefusesFactoryThatIsNotARegistrar() public {
        SeedSepoliaHarness seed = new SeedSepoliaHarness();
        vm.expectRevert(
            bytes("SeedSepolia: the UNI vault factory is not an active registrar; redeploy with DeployCore first")
        );
        seed.requireSelfRegistering(address(registry), address(uni));

        _registerBoth();
        seed.requireSelfRegistering(address(registry), address(uni));

        registry.deactivateFactory(address(uni));
        vm.expectRevert(
            bytes("SeedSepolia: the UNI vault factory is not an active registrar; redeploy with DeployCore first")
        );
        seed.requireSelfRegistering(address(registry), address(uni));
    }
}
