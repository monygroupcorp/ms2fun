// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { ZAMMAlignmentVaultFactory } from "../../src/vaults/zamm/ZAMMAlignmentVaultFactory.sol";
import { ZAMMAlignmentVault, IZAMM } from "../../src/vaults/zamm/ZAMMAlignmentVault.sol";
import { IVaultPriceValidator } from "../../src/interfaces/IVaultPriceValidator.sol";
import { MockAlignmentRegistry } from "../mocks/MockAlignmentRegistry.sol";
import { MockMasterRegistry } from "../mocks/MockMasterRegistry.sol";
import { MockZAMM } from "../mocks/MockZAMM.sol";
import { MockZRouter } from "../mocks/MockZRouter.sol";
import { MockEXECToken } from "../mocks/MockEXECToken.sol";
import { CREATEX } from "../../src/shared/CreateXConstants.sol";
import { CREATEX_BYTECODE } from "createx-forge/script/CreateX.d.sol";
import { Ownable } from "solady/auth/Ownable.sol";
import { RouteAcquirer } from "../../src/shared/RouteAcquirer.sol";

contract ZAMMAlignmentVaultFactoryTest is Test {
    ZAMMAlignmentVaultFactory public factory;
    uint256 internal _saltCounter;
    MockZAMM public mockZamm;
    MockZRouter public mockZRouter;
    MockEXECToken public alignmentToken;
    MockAlignmentRegistry public registry;

    uint256 internal constant TARGET_ID = 1;
    address internal constant WETH_STUB = address(0xE7); // house WETH threaded into every deployed vault

    address public treasury = address(0x99);

    IZAMM.PoolKey public poolKey;

    event VaultDeployed(address indexed vault, address indexed alignmentToken);
    event DefaultAcquirerUpdated(address indexed acquirer);
    event AcquirerUpdated(address indexed acquirer);

    function _nextSalt() internal returns (bytes32) {
        _saltCounter++;
        return bytes32(abi.encodePacked(address(factory), uint8(0x00), bytes11(uint88(_saltCounter))));
    }

    function setUp() public {
        vm.etch(CREATEX, CREATEX_BYTECODE);
        mockZamm = new MockZAMM();
        mockZRouter = new MockZRouter();
        alignmentToken = new MockEXECToken(1_000_000e18);
        registry = new MockAlignmentRegistry();
        registry.setTargetActive(TARGET_ID, true);
        registry.setTokenInTarget(TARGET_ID, address(alignmentToken), true);

        poolKey = IZAMM.PoolKey({ id0: 0, id1: 0, token0: address(0), token1: address(alignmentToken), feeOrHook: 30 });

        factory = new ZAMMAlignmentVaultFactory(
            address(mockZamm),
            address(mockZRouter),
            WETH_STUB,
            treasury,
            IVaultPriceValidator(address(0)), // floor-mechanics covered elsewhere; deploy test only
            registry,
            address(new MockMasterRegistry()),
            address(new RouteAcquirer(address(mockZRouter), address(0), new RouteAcquirer.KnownVenue[](0)))
        );
    }

    /// @dev A vault binds itself to an alignment target and takes a caller-supplied pool key, so
    ///      creation is owner-only. Any other wallet is rejected by solady `Ownable`.
    function test_deployVault_nonOwnerReverts() public {
        vm.prank(makeAddr("outsider"));
        vm.expectRevert(Ownable.Unauthorized.selector);
        factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, poolKey);
    }

    function test_deployVault_returnsAddress() public {
        assertEq(factory.owner(), address(this), "positive path must run as the factory owner");
        address vault = factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, poolKey);
        assertTrue(vault != address(0));
    }

    function test_deployVault_isInitialized() public {
        address vault = factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, poolKey);
        ZAMMAlignmentVault v = ZAMMAlignmentVault(payable(vault));
        assertEq(v.alignmentToken(), address(alignmentToken));
        assertEq(v.zamm(), address(mockZamm));
        assertEq(v.weth(), WETH_STUB, "factory threads house WETH into the vault");
        assertEq(v.PROTOCOL_CUT_BPS(), 100);
    }

    function test_deployVault_emitsEvent() public {
        vm.expectEmit(false, false, false, false);
        emit VaultDeployed(address(0), address(alignmentToken));
        factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, poolKey);
    }

    function test_vaultImplementation_isShared() public {
        address impl = factory.vaultImplementation();
        assertTrue(impl != address(0));

        address v1 = factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, poolKey);

        MockEXECToken t2 = new MockEXECToken(1e18);
        registry.setTokenInTarget(TARGET_ID, address(t2), true);
        IZAMM.PoolKey memory pk2 = IZAMM.PoolKey(0, 0, address(0), address(t2), 30);
        address v2 = factory.deployVault(_nextSalt(), address(t2), TARGET_ID, pk2);

        assertTrue(v1 != v2);
        assertTrue(v1 != impl);
    }

    /// @dev Governance unbrick: the factory owns every vault, so the vault's onlyOwner
    ///      setPriceValidator / setMaxPriceDeviationBps are only reachable via the factory
    ///      passthroughs (the ZAMM vault setters already existed; they were just never exposed).
    function test_setVaultPriceValidator_ownerCanRotate() public {
        address vault = factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, poolKey);
        assertEq(ZAMMAlignmentVault(payable(vault)).owner(), address(factory));

        address newValidator = makeAddr("rotatedValidator");
        factory.setVaultPriceValidator(vault, newValidator);
        assertEq(address(ZAMMAlignmentVault(payable(vault)).priceValidator()), newValidator);
    }

    function test_setVaultMaxPriceDeviationBps_ownerCanRotate() public {
        address vault = factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, poolKey);
        factory.setVaultMaxPriceDeviationBps(vault, 250);
        assertEq(ZAMMAlignmentVault(payable(vault)).maxPriceDeviationBps(), 250);
    }

    function test_setVaultPriceValidator_nonOwnerReverts() public {
        address vault = factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, poolKey);
        vm.prank(makeAddr("attacker"));
        vm.expectRevert(Ownable.Unauthorized.selector);
        factory.setVaultPriceValidator(vault, makeAddr("rotatedValidator"));
    }

    function test_setVaultMaxPriceDeviationBps_nonOwnerReverts() public {
        address vault = factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, poolKey);
        vm.prank(makeAddr("attacker"));
        vm.expectRevert(Ownable.Unauthorized.selector);
        factory.setVaultMaxPriceDeviationBps(vault, 250);
    }

    /// @dev F6: the deployment salt is bound to the caller — the same salt resolves to a different
    ///      deterministic address per creator, so a front-runner cannot squat the victim's address.
    function test_F6_SaltBoundToCreator_DifferentPerCaller() public view {
        bytes32 salt = bytes32(uint256(0xABCDEF));
        assertTrue(
            factory.computeVaultAddress(address(0xA11CE), salt) != factory.computeVaultAddress(address(0xBAD), salt),
            "same salt must map to different address per creator"
        );
    }

    // ── Acquirer rotation ───────────────────────────────────────────────

    function _deploy() internal returns (address) {
        return factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, poolKey);
    }

    function _otherFactory() internal returns (ZAMMAlignmentVaultFactory) {
        return new ZAMMAlignmentVaultFactory(
            address(mockZamm),
            address(mockZRouter),
            WETH_STUB,
            treasury,
            IVaultPriceValidator(address(0)),
            registry,
            address(new MockMasterRegistry()),
            address(new RouteAcquirer(address(mockZRouter), address(0), new RouteAcquirer.KnownVenue[](0)))
        );
    }

    function test_deployVault_wiresDefaultAcquirer() public {
        address vault = _deploy();
        assertTrue(factory.defaultAcquirer() != address(0), "factory always carries an acquirer");
        assertEq(
            address(ZAMMAlignmentVault(payable(vault)).acquirer()),
            factory.defaultAcquirer(),
            "new vault gets the default"
        );
    }

    function test_setDefaultAcquirer_appliesToNewVaultsOnly() public {
        address before = _deploy();
        address oldAcq = factory.defaultAcquirer();
        address newAcq = address(new RouteAcquirer(address(mockZRouter), address(0), new RouteAcquirer.KnownVenue[](0)));

        vm.expectEmit(true, false, false, false, address(factory));
        emit DefaultAcquirerUpdated(newAcq);
        factory.setDefaultAcquirer(newAcq);

        assertEq(factory.defaultAcquirer(), newAcq);
        // A second vault needs its own target: the factory keeps one vault per (target, token).
        registry.setTargetActive(2, true);
        registry.setTokenInTarget(2, address(alignmentToken), true);
        assertEq(address(ZAMMAlignmentVault(payable(before)).acquirer()), oldAcq, "existing vault keeps its acquirer");
        assertEq(
            address(
                ZAMMAlignmentVault(payable(factory.deployVault(_nextSalt(), address(alignmentToken), 2, poolKey)))
                    .acquirer()
            ),
            newAcq,
            "vault deployed after gets the new default"
        );
    }

    function test_setVaultAcquirer_ownerRotates() public {
        address vault = _deploy();
        address newAcq = address(new RouteAcquirer(address(mockZRouter), address(0), new RouteAcquirer.KnownVenue[](0)));

        vm.expectEmit(true, false, false, false, vault);
        emit AcquirerUpdated(newAcq);
        factory.setVaultAcquirer(vault, newAcq);

        assertEq(address(ZAMMAlignmentVault(payable(vault)).acquirer()), newAcq);
    }

    function test_setVaultAcquirer_nonOwnerReverts() public {
        address vault = _deploy();
        vm.prank(makeAddr("outsider"));
        vm.expectRevert(Ownable.Unauthorized.selector);
        factory.setVaultAcquirer(vault, address(0xACC));
    }

    function test_setDefaultAcquirer_nonOwnerReverts() public {
        vm.prank(makeAddr("outsider"));
        vm.expectRevert(Ownable.Unauthorized.selector);
        factory.setDefaultAcquirer(address(0xACC));
    }

    function test_vaultSetAcquirer_directCallReverts() public {
        // The factory owns the vault; nobody else, the factory's own owner included, reaches the setter.
        address vault = _deploy();
        vm.expectRevert(Ownable.Unauthorized.selector);
        ZAMMAlignmentVault(payable(vault)).setAcquirer(address(0xACC));
    }

    function test_setVaultAcquirer_vaultFromAnotherFactoryReverts() public {
        ZAMMAlignmentVaultFactory other = _otherFactory();
        address foreign = _deploy();
        vm.expectRevert(Ownable.Unauthorized.selector);
        other.setVaultAcquirer(foreign, address(0xACC));
    }

    function test_zeroAcquirerReverts() public {
        address vault = _deploy();
        vm.expectRevert(ZAMMAlignmentVault.InvalidAddress.selector);
        factory.setVaultAcquirer(vault, address(0));
        vm.expectRevert(ZAMMAlignmentVaultFactory.InvalidAddress.selector);
        factory.setDefaultAcquirer(address(0));
    }
}
