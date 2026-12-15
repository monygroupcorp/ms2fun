// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "../../src/vaults/uni/UniAlignmentVaultFactory.sol";
import { UniAlignmentVault } from "../../src/vaults/uni/UniAlignmentVault.sol";
import { IVaultPriceValidator } from "../../src/interfaces/IVaultPriceValidator.sol";
import { IAlignmentRegistry } from "../../src/master/interfaces/IAlignmentRegistry.sol";
import { MockZRouter } from "../mocks/MockZRouter.sol";
import { MockVaultPriceValidator } from "../mocks/MockVaultPriceValidator.sol";
import { MockAlignmentRegistry } from "../mocks/MockAlignmentRegistry.sol";
import { MockMasterRegistry } from "../mocks/MockMasterRegistry.sol";
import { MockEXECToken } from "../mocks/MockEXECToken.sol";
import { CREATEX } from "../../src/shared/CreateXConstants.sol";
import { CREATEX_BYTECODE } from "createx-forge/script/CreateX.d.sol";
import { Ownable } from "solady/auth/Ownable.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { RouteAcquirer } from "../../src/shared/RouteAcquirer.sol";

contract UniAlignmentVaultFactoryTest is Test {
    UniAlignmentVaultFactory public factory;
    MockEXECToken public alignmentToken;
    MockAlignmentRegistry public mockRegistry;

    address public owner;
    address public mockPoolManager;
    address public mockWeth;

    MockZRouter public mockZRouter;
    MockVaultPriceValidator public mockPriceValidator;

    uint256 internal _saltCounter;

    uint256 constant TARGET_ID = 1;
    address constant TREASURY = address(0xFEE);

    event VaultDeployed(address indexed vault, address indexed alignmentToken);
    event DefaultAcquirerUpdated(address indexed acquirer);
    event AcquirerUpdated(address indexed acquirer);

    function _nextSalt() internal returns (bytes32) {
        _saltCounter++;
        return bytes32(abi.encodePacked(address(factory), uint8(0x00), bytes11(uint88(_saltCounter))));
    }

    function setUp() public {
        vm.etch(CREATEX, CREATEX_BYTECODE);
        owner = address(this);
        mockPoolManager = makeAddr("poolManager");
        mockWeth = makeAddr("weth");

        alignmentToken = new MockEXECToken(1000000e18);

        mockZRouter = new MockZRouter();
        mockPriceValidator = new MockVaultPriceValidator();
        mockRegistry = new MockAlignmentRegistry();
        mockRegistry.setTargetActive(TARGET_ID, true);
        mockRegistry.setTokenInTarget(TARGET_ID, address(alignmentToken), true);

        factory = new UniAlignmentVaultFactory(
            mockWeth,
            mockPoolManager,
            address(mockZRouter),
            3000,
            60,
            TREASURY,
            IVaultPriceValidator(address(mockPriceValidator)),
            IAlignmentRegistry(address(mockRegistry)),
            address(new MockMasterRegistry()),
            address(new RouteAcquirer(address(mockZRouter), address(0), new RouteAcquirer.KnownVenue[](0)))
        );
    }

    /// @dev A vault binds itself to an alignment target and takes a caller-supplied price validator,
    ///      so creation is owner-only. Any other wallet is rejected by solady `Ownable`.
    function test_deployVault_nonOwnerReverts() public {
        vm.prank(makeAddr("outsider"));
        vm.expectRevert(Ownable.Unauthorized.selector);
        factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, IVaultPriceValidator(address(0)));
    }

    function test_deployVault_setsAlignmentToken() public {
        assertEq(factory.owner(), owner, "positive path must run as the factory owner");
        address vault =
            factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, IVaultPriceValidator(address(0)));

        assertEq(UniAlignmentVault(payable(vault)).alignmentToken(), address(alignmentToken));
    }

    function test_deployVault_usesFactoryZRouterConfig() public {
        address vault =
            factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, IVaultPriceValidator(address(0)));

        assertEq(UniAlignmentVault(payable(vault)).zRouter(), factory.zRouter(), "Should use factory zRouter");
        assertEq(UniAlignmentVault(payable(vault)).zRouterFee(), factory.zRouterFee(), "Should use factory fee");
        assertEq(
            UniAlignmentVault(payable(vault)).zRouterTickSpacing(),
            factory.zRouterTickSpacing(),
            "Should use factory tickSpacing"
        );
        assertEq(
            address(UniAlignmentVault(payable(vault)).priceValidator()),
            address(factory.defaultPriceValidator()),
            "Should use default price validator"
        );
    }

    function test_deployVault_acceptsCustomPriceValidator() public {
        MockVaultPriceValidator customValidator = new MockVaultPriceValidator();

        address vault = factory.deployVault(
            _nextSalt(), address(alignmentToken), TARGET_ID, IVaultPriceValidator(address(customValidator))
        );

        assertEq(
            address(UniAlignmentVault(payable(vault)).priceValidator()),
            address(customValidator),
            "Should use custom price validator"
        );
    }

    /// @dev Governance unbrick: the factory owns every vault, so the vault's onlyOwner
    ///      setPriceValidator / setMaxPriceDeviationBps are only reachable via the factory
    ///      passthroughs. Pre-fix the Uni vault had NO setPriceValidator at all (field set only at
    ///      init) — this proves the added setter + passthrough make the validator rotatable.
    function test_setVaultPriceValidator_ownerCanRotate() public {
        address vault =
            factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, IVaultPriceValidator(address(0)));
        assertEq(UniAlignmentVault(payable(vault)).owner(), address(factory));

        MockVaultPriceValidator newValidator = new MockVaultPriceValidator();
        factory.setVaultPriceValidator(vault, address(newValidator));
        assertEq(address(UniAlignmentVault(payable(vault)).priceValidator()), address(newValidator));
    }

    function test_setVaultMaxPriceDeviationBps_ownerCanRotate() public {
        address vault =
            factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, IVaultPriceValidator(address(0)));
        factory.setVaultMaxPriceDeviationBps(vault, 250);
        assertEq(UniAlignmentVault(payable(vault)).maxPriceDeviationBps(), 250);
    }

    function test_setVaultPriceValidator_nonOwnerReverts() public {
        address vault =
            factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, IVaultPriceValidator(address(0)));
        vm.prank(makeAddr("attacker"));
        vm.expectRevert(Ownable.Unauthorized.selector);
        factory.setVaultPriceValidator(vault, makeAddr("rotatedValidator"));
    }

    function test_setVaultMaxPriceDeviationBps_nonOwnerReverts() public {
        address vault =
            factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, IVaultPriceValidator(address(0)));
        vm.prank(makeAddr("attacker"));
        vm.expectRevert(Ownable.Unauthorized.selector);
        factory.setVaultMaxPriceDeviationBps(vault, 250);
    }

    function test_deployVault_differentInstancesAreIndependent() public {
        MockEXECToken token2 = new MockEXECToken(1000000e18);
        mockRegistry.setTokenInTarget(TARGET_ID, address(token2), true);

        address vault1 =
            factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, IVaultPriceValidator(address(0)));

        address vault2 = factory.deployVault(_nextSalt(), address(token2), TARGET_ID, IVaultPriceValidator(address(0)));

        assertTrue(vault1 != vault2, "Vaults should be different addresses");
        assertEq(UniAlignmentVault(payable(vault1)).alignmentToken(), address(alignmentToken));
        assertEq(UniAlignmentVault(payable(vault2)).alignmentToken(), address(token2));
    }

    function test_deployVault_emitsVaultDeployed() public {
        vm.expectEmit(false, true, false, false);
        emit VaultDeployed(address(0), address(alignmentToken));

        factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, IVaultPriceValidator(address(0)));
    }

    function test_deployVault_revertsWhenTokenNotInTarget() public {
        address rogueToken = address(0xBAD);

        vm.expectRevert(UniAlignmentVault.TokenNotInTarget.selector);
        factory.deployVault(_nextSalt(), rogueToken, TARGET_ID, IVaultPriceValidator(address(0)));
    }

    function test_deployVault_revertsWhenTargetNotActive() public {
        mockRegistry.setTargetActive(TARGET_ID, false);

        vm.expectRevert(UniAlignmentVault.TargetNotActive.selector);
        factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, IVaultPriceValidator(address(0)));
    }

    function test_constructor_storesAddresses() public view {
        assertEq(factory.weth(), mockWeth);
        assertEq(factory.poolManager(), mockPoolManager);
        assertEq(factory.zRouter(), address(mockZRouter));
        assertEq(factory.zRouterFee(), 3000);
        assertEq(factory.zRouterTickSpacing(), 60);
        assertEq(factory.protocolTreasury(), TREASURY);
        assertEq(address(factory.defaultPriceValidator()), address(mockPriceValidator));
        assertEq(address(factory.alignmentRegistry()), address(mockRegistry));
        assertTrue(factory.vaultImplementation() != address(0));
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

    // ── Protocol treasury threading (the 1% yield-cut destination) ───────────

    /// @dev The vault's protocol cut accrues from its first fee collection, and the vault has no
    ///      treasury setter — so a factory-deployed vault must be born with a non-zero destination.
    function test_deployVault_threadsProtocolTreasury() public {
        address vault =
            factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, IVaultPriceValidator(address(0)));

        assertTrue(UniAlignmentVault(payable(vault)).protocolTreasury() != address(0), "treasury must be set");
        assertEq(UniAlignmentVault(payable(vault)).protocolTreasury(), factory.protocolTreasury(), "matches factory");
    }

    function test_initialize_revertsOnZeroProtocolTreasury() public {
        UniAlignmentVault impl = new UniAlignmentVault();
        UniAlignmentVault vault = UniAlignmentVault(payable(LibClone.clone(address(impl))));

        vm.expectRevert(UniAlignmentVault.TreasuryNotSet.selector);
        vault.initialize(
            address(this),
            mockWeth,
            mockPoolManager,
            address(alignmentToken),
            address(mockZRouter),
            3000,
            60,
            IVaultPriceValidator(address(mockPriceValidator)),
            IAlignmentRegistry(address(mockRegistry)),
            TARGET_ID,
            address(0)
        );
    }

    // ── Dust distribution threshold passthrough ──────────────────────────────

    /// @dev The vault's owner is the factory, so the threshold is only reachable through this
    ///      passthrough. Vaults aligned to a token that does not use 18 decimals need it retuned.
    function test_setVaultDustDistributionThreshold_ownerCanRetune() public {
        address vault =
            factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, IVaultPriceValidator(address(0)));

        factory.setVaultDustDistributionThreshold(vault, 1e6);

        assertEq(UniAlignmentVault(payable(vault)).dustDistributionThreshold(), 1e6, "threshold retuned");
    }

    function test_setVaultDustDistributionThreshold_nonOwnerReverts() public {
        address vault =
            factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, IVaultPriceValidator(address(0)));

        vm.prank(address(0xBAD));
        vm.expectRevert(Ownable.Unauthorized.selector);
        factory.setVaultDustDistributionThreshold(vault, 1e6);
    }

    // ── Acquirer rotation ───────────────────────────────────────────────

    function _deploy() internal returns (address) {
        return factory.deployVault(_nextSalt(), address(alignmentToken), TARGET_ID, IVaultPriceValidator(address(0)));
    }

    function _otherFactory() internal returns (UniAlignmentVaultFactory) {
        return new UniAlignmentVaultFactory(
            mockWeth,
            mockPoolManager,
            address(mockZRouter),
            3000,
            60,
            TREASURY,
            IVaultPriceValidator(address(mockPriceValidator)),
            IAlignmentRegistry(address(mockRegistry)),
            address(new MockMasterRegistry()),
            address(new RouteAcquirer(address(mockZRouter), address(0), new RouteAcquirer.KnownVenue[](0)))
        );
    }

    function test_deployVault_wiresDefaultAcquirer() public {
        address vault = _deploy();
        assertTrue(factory.defaultAcquirer() != address(0), "factory always carries an acquirer");
        assertEq(
            address(UniAlignmentVault(payable(vault)).acquirer()),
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
        mockRegistry.setTargetActive(2, true);
        mockRegistry.setTokenInTarget(2, address(alignmentToken), true);
        assertEq(address(UniAlignmentVault(payable(before)).acquirer()), oldAcq, "existing vault keeps its acquirer");
        assertEq(
            address(
                UniAlignmentVault(
                        payable(factory.deployVault(
                                _nextSalt(), address(alignmentToken), 2, IVaultPriceValidator(address(0))
                            ))
                    ).acquirer()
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

        assertEq(address(UniAlignmentVault(payable(vault)).acquirer()), newAcq);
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
        UniAlignmentVault(payable(vault)).setAcquirer(address(0xACC));
    }

    function test_setVaultAcquirer_vaultFromAnotherFactoryReverts() public {
        UniAlignmentVaultFactory other = _otherFactory();
        address foreign = _deploy();
        vm.expectRevert(Ownable.Unauthorized.selector);
        other.setVaultAcquirer(foreign, address(0xACC));
    }

    function test_zeroAcquirerReverts() public {
        address vault = _deploy();
        vm.expectRevert(UniAlignmentVault.InvalidAddress.selector);
        factory.setVaultAcquirer(vault, address(0));
        vm.expectRevert(UniAlignmentVaultFactory.InvalidAddress.selector);
        factory.setDefaultAcquirer(address(0));
    }
}
