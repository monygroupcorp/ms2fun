// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { DN404Mirror } from "dn404/src/DN404Mirror.sol";
import { OwnableRoles } from "solady/auth/OwnableRoles.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IMasterRegistry } from "../../master/interfaces/IMasterRegistry.sol";
import { FeatureUtils } from "../../master/libraries/FeatureUtils.sol";
import { IAlignmentVault } from "../../interfaces/IAlignmentVault.sol";
import { IFactory } from "../../interfaces/IFactory.sol";
import { BondingCurveMath } from "./libraries/BondingCurveMath.sol";
import { ERC404BondingInstance } from "./ERC404BondingInstance.sol";
import { ERC404BondingStorage, InvalidBand, BandIdOverflow } from "./ERC404BondingStorage.sol";
import { LaunchManager } from "./LaunchManager.sol";
import { IComponentRegistry } from "../../registry/interfaces/IComponentRegistry.sol";
import { FreeMintParams } from "../../interfaces/IFactoryTypes.sol";
import { GatingScope } from "../../gating/IGatingModule.sol";
import { CreateXSalt, ICreateX, CREATEX } from "../../shared/CreateXConstants.sol";
import { RevenueSplitLib } from "../../shared/libraries/RevenueSplitLib.sol";
import { MetadataResolverRouter } from "../../metadata/MetadataResolverRouter.sol";
import { TokenTierBandResolver } from "../../metadata/TokenTierBandResolver.sol";
import { MetadataOverlayModule } from "../../metadata/MetadataOverlayModule.sol";

/// @dev Minimal surface of the deploy-bond escrow the factory drives at create. The escrow is a
///      separate contract (it holds the ETH) so the factory holds no ETH.
interface IDeployBondEscrow {
    function bondAmount() external view returns (uint256);
    function postBond(address instance, address creator) external payable;
}

/// @dev The curve-span calling convention this factory drives: the curve is scaled to the bonding span
///      computed here, so the span the curve is designed against and the cap the instance enforces are
///      one value. Declared locally to keep the shared ICurveComputer surface untouched.
interface ICurveSpanComputer {
    function computeCurveParamsFromBondingSupply(
        uint256 maxBondingSupply,
        uint256 targetETH,
        uint256 liquidityReserveBps
    ) external view returns (BondingCurveMath.Params memory);
}

/**
 * @title ERC404Factory
 * @notice Validates, deploys through CREATE3 and registers ERC404 bonding token instances.
 * @dev Note:
 *      - Holds no ETH: creation ETH goes to the treasury, and a deploy bond to `deployBondEscrow`.
 *      - Bonding curve params are derived from `LaunchManager` presets.
 *      - Each instance is sealed onto the carve terms standing at its create; the carve setters reach
 *        only later creates.
 *      - Only PROTOCOL_ROLE sets protocol levers; the role moves only through {transferProtocolRole}.
 */
contract ERC404Factory is OwnableRoles, ReentrancyGuard, IFactory {
    uint256 public constant PROTOCOL_ROLE = _ROLE_0; // 1 << 0 = 1

    /// @dev Infrastructure only — no AMM-specific addresses.
    struct CoreConfig {
        address implementation;
        address masterRegistry;
        address protocol;
        address weth;
    }

    /// @dev Module addresses.
    struct ModuleConfig {
        address globalMessageRegistry;
        address componentRegistry;
        address launchManager;
    }

    /// @notice Parameters for instance creation.
    struct CreateParams {
        bytes32 salt;
        string name;
        string symbol;
        string styleUri;
        string tokenBaseURI; // NFT base URI for tokenURI(tokenId); independent of the project metadataURI
        address owner;
        address vault;
        uint256 nftCount;
        uint8 presetId;
        address stakingModule; // address(0) = staking not available for this instance
        // Fraction (bps, <= 10000) of the protocol carve allowance this creator may ever take at
        // graduation. IMMUTABLE per instance — a disclosure buyers can price in before the first buy.
        uint16 declaredMaxAllowanceBps;
    }

    /// @dev Metadata-resolution stack config; empty (`resolver == address(0)`) leaves the feature off.
    ///      `resolver` is the instance's METADATA_RESOLVER target: a MetadataResolverRouter over
    ///      `childResolvers`, or a single resolver module. `overlay`/`tier` name the modules to seal on.
    ///
    ///      Note: `tiers` is the single source of Token Tiers: the instance's ladder and the resolver's art
    ///      table are sealed from the same derived ranges, so they cannot disagree. Required when `tier` is set.
    struct MetadataConfig {
        address resolver; // instance modules[METADATA_RESOLVER] target
        address[] childResolvers; // router's ordered children (empty if no router)
        address overlay; // overlay module to initConfig (address(0) = skip)
        address tier; // tier module to initBands (address(0) = skip)
        TierSpec[] tiers; // the economic ladder; id ranges are DERIVED from it (sealed at create)
        bool autoLatest; // overlay initial policy
        MetadataOverlayModule.Payout defaultPayout;
    }

    /// @notice One rung of the Token Tiers ladder, as the creator supplies it. Id ranges are never
    ///         hand-typed — `_wireMetadata` packs them contiguously above the instance's id ceiling.
    struct TierSpec {
        /// @dev Denomination: this tier's NFT is worth `weight` coin units. Must be >= 2 and strictly
        ///      increasing across the list (enforced by the instance's `initTierBands` seal).
        uint32 weight;
        /// @dev How many ids this tier has. 0 => the maximum, `idLimit / weight`. A value above that
        ///      maximum is clamped to it, not rejected. Below it the tier is scarce:
        ///      it can sell out (`BandExhausted`) while coin remains, and reopens on `mintDown`.
        uint32 count;
        /// @dev Band art prefix; resolves to `baseURI + id`. "" => fall through to the collection base.
        string baseURI;
    }

    bytes32 internal constant METADATA_RESOLVER = keccak256("metadata.resolver");

    // slither-disable-next-line immutable-states
    IMasterRegistry public masterRegistry;
    address public immutable globalMessageRegistry;
    // slither-disable-next-line immutable-states
    address public implementation;

    address public protocolTreasury;
    address public weth;
    uint256 public bondingFeeBps = 100; // 1% default

    /// @notice Refundable deploy-bond escrow. address(0) or `bondAmount() == 0` means no bond is
    ///         taken at create.
    address public deployBondEscrow;

    // ── Graduation-carve params ───────────────────────────────────────────────
    // The terms the next create is sealed onto (`_carveTermsOf`) and the wizard previews. A deployed
    // collection reads its own seal, never these.

    /// @notice Minimum ETH the LP pool must keep at graduation. A carve clamp, never a
    ///         graduation gate: thin raises still graduate, the floor only eats carve headroom.
    uint256 public minPoolEth = 1 ether;
    /// @dev Progressive carve-allowance brackets: 50% of first 4 ETH, 25% of next 16, 10% beyond 20.
    RevenueSplitLib.BracketParams internal _carveBrackets =
        RevenueSplitLib.BracketParams({ b1: 4 ether, b2: 20 ether, r1: 5000, r2: 2500, r3: 1000 });

    /// @dev Hard ceiling on `setMinPoolEth`, 4× the 1 ETH default.
    ///
    ///      Note: The floor eats carve headroom out of the LP's 80% share, so a floor of F zeroes every
    ///      carve on raises below `F / 0.8`; this ceiling ends that dead band at 5 ETH.
    uint256 public constant MAX_MIN_POOL_ETH = 4 ether;

    /// @dev The carve terms one instance was created under. Flattened rather than holding a nested
    ///      `BracketParams` so `recorded` packs into the rate slot: four slots written once at create.
    struct CarveTerms {
        uint256 minPoolEth;
        uint256 b1;
        uint256 b2;
        uint16 r1;
        uint16 r2;
        uint16 r3;
        bool recorded;
    }

    /// @dev instance => the terms sealed at its create. Absent (`recorded` false) for any address this
    ///      factory did not create, which is the pre-create case the wizard previews.
    mapping(address => CarveTerms) internal _carveTermsOf;

    LaunchManager public immutable launchManager;
    IComponentRegistry public immutable componentRegistry;

    bytes32[] internal _features = [FeatureUtils.GATING, FeatureUtils.LIQUIDITY_DEPLOYER, FeatureUtils.STAKING];

    event InstanceCreated(
        address indexed instance, address indexed creator, string name, string symbol, address indexed vault
    );
    event VaultCapabilityWarning(address indexed vault, bytes32 indexed capability);
    error ProtocolRoleNotTransferable();
    error InvalidAddress();
    error InvalidImplementation();
    error InvalidGlobalMessageRegistry();
    error InvalidLaunchManager();
    error InvalidComponentRegistry();
    error InvalidNftCount();
    error InvalidName();
    error InvalidSymbol();
    error InvalidOwner();
    error VaultRequired();
    error VaultMustBeContract();
    error UnapprovedVault();
    error NameAlreadyTaken();
    error FreeMintAllocationExceedsNftCount();
    /// @dev The free-mint allocation exceeds the supply left after the liquidity reserve, which would make
    ///      the bonding cap `maxSupply - liquidityReserve - allocation·unit` underflow.
    error FreeMintAllocationExceedsBondingCap();
    error UnapprovedLiquidityDeployer();
    error UnapprovedGatingModule();
    error UnapprovedStakingModule();
    error UnapprovedCurveComputer();
    error UnapprovedResolver();
    error MaxBondingFeeExceeded();
    error NotAuthorizedAgent();
    error InvalidDeclaredMaxAllowance();
    error InvalidBracketParams();
    error MinPoolEthTooHigh();
    error InsufficientBond();
    event ProtocolTreasuryUpdated(address indexed oldTreasury, address indexed newTreasury);
    event DeployBondEscrowUpdated(address indexed oldEscrow, address indexed newEscrow);
    event BondingFeeUpdated(uint256 newBps);
    event MinPoolEthUpdated(uint256 newMinPoolEth);
    event CarveBracketsUpdated(uint256 b1, uint256 b2, uint16 r1, uint16 r2, uint16 r3);
    event DeclaredMaxAllowance(address indexed instance, uint16 declaredMaxAllowanceBps);
    /// @notice The carve terms `instance` was created under, and is bound to for the rest of its life.
    event CarveTermsSealed(
        address indexed instance, uint256 minPoolEth, uint256 b1, uint256 b2, uint16 r1, uint16 r2, uint16 r3
    );

    constructor(CoreConfig memory core, ModuleConfig memory modules) {
        if (core.implementation == address(0)) revert InvalidImplementation();
        if (core.protocol == address(0)) revert InvalidAddress();
        if (core.weth == address(0)) revert InvalidAddress();
        if (modules.globalMessageRegistry == address(0)) revert InvalidGlobalMessageRegistry();
        if (modules.launchManager == address(0)) revert InvalidLaunchManager();
        if (modules.componentRegistry == address(0)) revert InvalidComponentRegistry();
        _initializeOwner(core.protocol);
        _grantRoles(core.protocol, PROTOCOL_ROLE);
        implementation = core.implementation;
        masterRegistry = IMasterRegistry(core.masterRegistry);
        weth = core.weth;
        globalMessageRegistry = modules.globalMessageRegistry;
        launchManager = LaunchManager(modules.launchManager);
        componentRegistry = IComponentRegistry(modules.componentRegistry);
    }

    /// @notice Transfer PROTOCOL_ROLE to a new address.
    function transferProtocolRole(address newProtocol) external onlyRoles(PROTOCOL_ROLE) {
        if (newProtocol == address(0)) revert InvalidAddress();
        _removeRoles(msg.sender, PROTOCOL_ROLE);
        _grantRoles(newProtocol, PROTOCOL_ROLE);
    }

    /// @dev Prevent owner from granting/revoking PROTOCOL_ROLE via base OwnableRoles.
    function grantRoles(address user, uint256 roles) public payable override onlyOwner {
        if (roles & PROTOCOL_ROLE != 0) revert ProtocolRoleNotTransferable();
        super.grantRoles(user, roles);
    }

    /// @dev Prevent owner from granting/revoking PROTOCOL_ROLE via base OwnableRoles.
    function revokeRoles(address user, uint256 roles) public payable override onlyOwner {
        if (roles & PROTOCOL_ROLE != 0) revert ProtocolRoleNotTransferable();
        super.revokeRoles(user, roles);
    }

    /// @dev Refuses to renounce PROTOCOL_ROLE: {grantRoles} cannot restore it, so renouncing would destroy
    ///      every protocol lever. The role moves only through {transferProtocolRole}.
    function renounceRoles(uint256 roles) public payable override {
        if (roles & PROTOCOL_ROLE != 0) revert ProtocolRoleNotTransferable();
        super.renounceRoles(roles);
    }

    /// @notice Create an instance with a caller-supplied liquidity deployer and optional gating module.
    ///         Any ETH forwarded goes directly to treasury — factory holds no ETH.
    /// @dev The gating module is attached (address(0) = open); its config is authored post-create by the
    ///      owner via the module's own typed setter — the factory does not thread module config at create.
    function createInstance(
        CreateParams calldata params,
        string calldata metadataURI,
        address liquidityDeployer,
        address gatingModule,
        FreeMintParams calldata freeMint
    ) external payable nonReentrant returns (address instance) {
        MetadataConfig memory emptyMeta;
        return _createInstance(params, metadataURI, liquidityDeployer, gatingModule, freeMint, emptyMeta);
    }

    /// @notice Create an instance and wire a metadata-resolution stack in the same tx.
    /// @param metadataConfig Resolver pointer + router children + sealed band/overlay config.
    ///        Empty (resolver == address(0)) leaves the instance with no metadata augmentation.
    function createInstance(
        CreateParams calldata params,
        string calldata metadataURI,
        address liquidityDeployer,
        address gatingModule,
        FreeMintParams calldata freeMint,
        MetadataConfig calldata metadataConfig
    ) external payable nonReentrant returns (address instance) {
        return _createInstance(params, metadataURI, liquidityDeployer, gatingModule, freeMint, metadataConfig);
    }

    function _createInstance(
        CreateParams calldata params,
        string calldata metadataURI,
        address liquidityDeployer,
        address gatingModule,
        FreeMintParams calldata freeMint,
        MetadataConfig memory metadataConfig
    ) private returns (address instance) {
        if (gatingModule != address(0)) {
            if (!componentRegistry.isApprovedForTag(gatingModule, FeatureUtils.GATING)) {
                revert UnapprovedGatingModule();
            }
        }
        if (params.stakingModule != address(0)) {
            if (!componentRegistry.isApprovedForTag(params.stakingModule, FeatureUtils.STAKING)) {
                revert UnapprovedStakingModule();
            }
        }

        // Route creation ETH. With no escrow wired, or a zero bondAmount, everything goes to treasury
        // (the factory holds no ETH). Otherwise hold the bond, forward only the excess now, and
        // escrow the bond after the instance address is known (the instance is the bond key).
        uint256 bondAmt = deployBondEscrow == address(0) ? 0 : IDeployBondEscrow(deployBondEscrow).bondAmount();
        if (bondAmt == 0) {
            if (msg.value > 0 && protocolTreasury != address(0)) {
                SafeTransferLib.safeTransferETH(protocolTreasury, msg.value);
            }
        } else {
            if (msg.value < bondAmt) revert InsufficientBond();
            uint256 excess = msg.value - bondAmt;
            if (excess > 0 && protocolTreasury != address(0)) {
                SafeTransferLib.safeTransferETH(protocolTreasury, excess);
            }
        }

        // Validate params
        if (params.nftCount == 0) revert InvalidNftCount();
        if (bytes(params.name).length == 0) revert InvalidName();
        if (bytes(params.symbol).length == 0) revert InvalidSymbol();
        if (params.owner == address(0)) revert InvalidOwner();
        if (params.vault == address(0)) revert VaultRequired();
        if (params.vault.code.length == 0) revert VaultMustBeContract();
        // Only a master-registry-registered vault may receive the 19% graduation tithe; a code-length
        // check alone would let it be redirected. Vaults are not componentRegistry components.
        if (!masterRegistry.isVaultRegistered(params.vault)) revert UnapprovedVault();
        if (params.declaredMaxAllowanceBps > 10000) revert InvalidDeclaredMaxAllowance();

        // Agent-on-behalf-of check
        bool agentCreated = false;
        if (msg.sender != params.owner) {
            if (!masterRegistry.isAgent(msg.sender)) revert NotAuthorizedAgent();
            agentCreated = true;
        }

        if (masterRegistry.isNameTaken(params.name)) revert NameAlreadyTaken();
        if (freeMint.allocation >= params.nftCount) revert FreeMintAllocationExceedsNftCount();

        // Validate liquidity deployer
        if (!componentRegistry.isApprovedForTag(liquidityDeployer, FeatureUtils.LIQUIDITY_DEPLOYER)) {
            revert UnapprovedLiquidityDeployer();
        }

        // Soft vault capability check — YIELD_GENERATION is expected for ERC404 staking rewards
        try IAlignmentVault(payable(params.vault)).supportsCapability(keccak256("YIELD_GENERATION")) returns (
            bool supported
        ) {
            if (!supported) emit VaultCapabilityWarning(params.vault, keccak256("YIELD_GENERATION"));
        } catch {
            emit VaultCapabilityWarning(params.vault, keccak256("YIELD_GENERATION"));
        }

        instance = _deployAndInitialize(params, metadataURI, liquidityDeployer, gatingModule, freeMint, agentCreated);
        // Escrow the held bond now that the instance address (the bond key) exists.
        if (bondAmt > 0) {
            IDeployBondEscrow(deployBondEscrow).postBond{ value: bondAmt }(instance, params.owner);
        }
        masterRegistry.registerInstance(instance, address(this), params.owner, params.name, metadataURI, params.vault);
        // Staking wired after registration — module's enableStaking checks isRegisteredInstance
        if (params.stakingModule != address(0)) {
            ERC404BondingInstance(payable(instance)).initializeStaking(params.stakingModule);
        }
        // Empty metadata config (resolver == address(0)) = feature off.
        _wireMetadata(instance, metadataConfig);
        // Seal the terms `declaredMaxAllowanceBps` is measured against, so a later `setMinPoolEth` or
        // `setCarveBrackets` cannot move this collection's economics.
        _sealCarveTerms(instance);
        emit DeclaredMaxAllowance(instance, params.declaredMaxAllowanceBps);
        emit InstanceCreated(instance, params.owner, params.name, params.symbol, params.vault);
    }

    /// @dev Validate (registry) and seal the metadata-resolution stack onto `instance`. All pointers
    ///      are registry-validated; the instance slot + router list + band table + overlay config are
    ///      each wired exactly once here, then frozen (sealed mechanism — no owner setter).
    function _wireMetadata(address instance, MetadataConfig memory cfg) private {
        // A ladder is consumed only under a wired `cfg.tier` with the feature on; reject one that would be
        // silently dropped. Checked before the feature-off return, since `resolver == address(0)` drops it.
        if (cfg.tiers.length != 0 && (cfg.resolver == address(0) || cfg.tier == address(0))) revert InvalidBand();

        if (cfg.resolver == address(0)) return; // feature off

        // An untiered create must not wire a TIER module anywhere in the chain: it would sit over an empty
        // `tierBands`, which the instance reads as "opted out of tiers", and the create-only seal cannot
        // repair it. Component tags are exclusive, so this rejects exactly the TIER family.
        bool untiered = cfg.tier == address(0);

        // The resolver slot accepts any resolver-family module and rejects gating/staking/liquidity ones.
        if (!_isApprovedResolverFamily(cfg.resolver)) revert UnapprovedResolver();
        if (untiered && componentRegistry.isApprovedForTag(cfg.resolver, FeatureUtils.TIER)) revert InvalidBand();
        ERC404BondingInstance(payable(instance)).initModule(METADATA_RESOLVER, cfg.resolver);

        // Router children (precedence order), validated + sealed. Empty when resolver is a single module.
        if (cfg.childResolvers.length > 0) {
            for (uint256 i = 0; i < cfg.childResolvers.length; i++) {
                address child = cfg.childResolvers[i];
                if (!_isApprovedResolverFamily(child)) revert UnapprovedResolver();
                if (untiered && componentRegistry.isApprovedForTag(child, FeatureUtils.TIER)) revert InvalidBand();
            }
            MetadataResolverRouter(cfg.resolver).initResolvers(instance, cfg.childResolvers);
        }

        // Per-module sealed config.
        if (cfg.tier != address(0)) {
            if (!componentRegistry.isApprovedForTag(cfg.tier, FeatureUtils.TIER)) revert UnapprovedResolver();

            // The tier module must be in the chain this create seals (the resolver or a router child):
            // outside it, the bands mint and burn as tiers but render as ordinary ids.
            bool tierInChain = cfg.tier == cfg.resolver;
            for (uint256 i = 0; !tierInChain && i < cfg.childResolvers.length; i++) {
                tierInChain = cfg.childResolvers[i] == cfg.tier;
            }
            if (!tierInChain) revert InvalidBand();

            // A tier module with no ladder leaves `tierBands` empty, which makes every tier op a
            // permanent no-op; that state must not be constructible.
            if (cfg.tiers.length == 0) revert InvalidBand();

            // Derive every id range once, then seal the ladder and the art table from the same list.
            (ERC404BondingStorage.TierBand[] memory ladder, TokenTierBandResolver.Band[] memory art) =
                _deriveTierBands(instance, cfg.tiers);

            // Ladder first: the economics are what make the art meaningful, and a rejected ladder must
            // not leave a sealed art table behind on a create that reverts anyway.
            ERC404BondingInstance(payable(instance)).initTierBands(ladder);
            // Token Tiers art is static and unconditional, so there is no minBalance threshold to
            // guard. Range sanity (ascending, non-overlapping, idEnd >= idStart) is validated by the
            // resolver at seal.
            TokenTierBandResolver(cfg.tier).initBands(instance, art);
        }
        if (cfg.overlay != address(0)) {
            if (!componentRegistry.isApprovedForTag(cfg.overlay, FeatureUtils.OVERLAY)) revert UnapprovedResolver();
            MetadataOverlayModule(cfg.overlay).initConfig(instance, cfg.autoLatest, cfg.defaultPayout);
        }
    }

    /// @dev Derives the Token Tiers id ranges from `tiers` once and returns them as the instance's
    ///      `TierBand[]` and the resolver's `Band[]`. Bands pack contiguously from `idLimit + 1`, each
    ///      `min(count, idLimit / weight)` ids, `count == 0` meaning the maximum. Reverts `InvalidBand` on
    ///      a zero-size tier and `BandIdOverflow` when an `idEnd` exceeds `uint32`.
    ///
    ///      Note: DN404 allows an `idLimit` up to `0xfffffffe`, so a derived `idEnd` can exceed `uint32`,
    ///      and a bare cast would wrap the band into the ordinary id space. The `weight >= 2` and
    ///      increasing-weight rules live only in the instance's `initTierBands`.
    function _deriveTierBands(address instance, TierSpec[] memory tiers)
        private
        view
        returns (ERC404BondingStorage.TierBand[] memory ladder, TokenTierBandResolver.Band[] memory art)
    {
        ERC404BondingInstance inst = ERC404BondingInstance(payable(instance));
        uint256 idLimit = inst.maxSupply() / inst.unit();

        uint256 n = tiers.length;
        ladder = new ERC404BondingStorage.TierBand[](n);
        art = new TokenTierBandResolver.Band[](n);

        uint256 prevEnd = idLimit; // bands start strictly above the ordinary id space
        for (uint256 i = 0; i < n; i++) {
            uint32 weight = tiers[i].weight;
            uint256 maxSize = weight == 0 ? 0 : idLimit / uint256(weight);
            uint256 count = tiers[i].count;
            uint256 size = count == 0 || count > maxSize ? maxSize : count;
            if (size == 0) revert InvalidBand();

            uint256 idStart = prevEnd + 1;
            uint256 idEnd = idStart + size - 1;
            // Reject before narrowing. `idEnd >= idStart`, so bounding `idEnd` bounds the whole range.
            if (idEnd > type(uint32).max) revert BandIdOverflow();

            ladder[i] =
                ERC404BondingStorage.TierBand({ idStart: uint32(idStart), idEnd: uint32(idEnd), weight: weight });
            art[i] = TokenTierBandResolver.Band({ idStart: idStart, idEnd: idEnd, baseURI: tiers[i].baseURI });
            prevEnd = idEnd;
        }
    }

    /// @dev Returns whether `component` is approved under RESOLVER, OVERLAY or TIER. Composed here so the
    ///      registry stays type-agnostic.
    function _isApprovedResolverFamily(address component) private view returns (bool) {
        return componentRegistry.isApprovedForTag(component, FeatureUtils.RESOLVER)
            || componentRegistry.isApprovedForTag(component, FeatureUtils.OVERLAY)
            || componentRegistry.isApprovedForTag(component, FeatureUtils.TIER);
    }

    function _deployAndInitialize(
        CreateParams calldata params,
        string calldata metadataURI,
        address liquidityDeployer,
        address gatingModule,
        FreeMintParams calldata freeMint,
        bool agentCreated
    ) private returns (address instance) {
        // Fetch preset and validate its curve computer
        LaunchManager.Preset memory preset = launchManager.getPreset(params.presetId);
        // DeployCore approves the curve computer under the raw literal tag bytes32("curve_computer")
        // (NOT keccak256) — mirror that exactly so the real deploy path still passes.
        if (!componentRegistry.isApprovedForTag(preset.curveComputer, bytes32("curve_computer"))) {
            revert UnapprovedCurveComputer();
        }

        uint256 unit = preset.unitPerNFT * 1e18;
        uint256 maxSupply = params.nftCount * unit;
        // On the full supply, the same basis the instance stores its `liquidityReserve` on.
        uint256 liquidityReserve = (maxSupply * preset.liquidityReserveBps) / 10000;
        uint256 allocationTokens = freeMint.allocation * unit;
        // The bonding cap, defined once: the same expression `buyBonding`/`sellBonding` enforce. An
        // allocation larger than the post-reserve supply is refused rather than underflowing at first trade.
        if (allocationTokens > maxSupply - liquidityReserve) revert FreeMintAllocationExceedsBondingCap();
        uint256 maxBondingSupply = maxSupply - liquidityReserve - allocationTokens;
        ERC404BondingInstance.BondingParams memory bonding = ERC404BondingInstance.BondingParams({
            maxSupply: maxSupply,
            unit: unit,
            liquidityReserveBps: preset.liquidityReserveBps,
            declaredMaxAllowanceBps: params.declaredMaxAllowanceBps,
            // The curve raises `targetETH` across exactly the cap the instance enforces, so a fully-sold
            // curve reaches its endpoint.
            curve: ICurveSpanComputer(preset.curveComputer)
                .computeCurveParamsFromBondingSupply(maxBondingSupply, preset.targetETH, preset.liquidityReserveBps)
        });

        // Deploy EIP-1167 minimal proxy via CREATE3.
        bytes memory proxyCreationCode = abi.encodePacked(
            hex"3d602d80600a3d3981f3363d3d373d3d3d363d73", implementation, hex"5af43d82803e903d91602b57fd5bf3"
        );
        // CreateX reads its front-run guard off the SHAPE of this salt: first 20 bytes the caller,
        // 21st byte 0x00, and the guard becomes keccak256(msg.sender, salt), which no third party can
        // reproduce. See CreateXSalt.
        bytes32 create3Salt = CreateXSalt.permissioned(address(this), msg.sender, params.salt);
        instance = ICreateX(CREATEX).deployCreate3(create3Salt, proxyCreationCode);

        // The DN404 mirror is deployed here, not by the instance, so its creation code stays out of the
        // instance's runtime under EIP-170. `_initializeDN404` links it with `caller()`, this factory; clone
        // and initialize are atomic, so no outside caller can supply a mirror.
        ERC404BondingInstance(payable(instance))
            .initialize(
                params.owner,
                params.vault,
                bonding,
                liquidityDeployer,
                gatingModule,
                address(new DN404Mirror(address(this)))
            );
        ERC404BondingInstance(payable(instance))
            .initializeProtocol(
                ERC404BondingInstance.ProtocolParams({
                    globalMessageRegistry: globalMessageRegistry,
                    protocolTreasury: protocolTreasury,
                    masterRegistry: address(masterRegistry),
                    bondingFeeBps: bondingFeeBps,
                    weth: weth
                })
            );
        // `metadataURI` is the collection URI the registry also holds and becomes the instance's ERC-7572
        // `contractURI`; `params.tokenBaseURI` is the per-token base and becomes its `metadataURI`.
        ERC404BondingInstance(payable(instance))
            .initializeMetadata(params.name, params.symbol, params.styleUri, params.tokenBaseURI, metadataURI);
        ERC404BondingInstance(payable(instance)).initializeFreeMint(freeMint.allocation, freeMint.scope);
        if (agentCreated) {
            ERC404BondingInstance(payable(instance)).setAgentDelegationFromFactory();
        }
    }

    // ── Admin ─────────────────────────────────────────────────────────────────

    function setProtocolTreasury(address _treasury) external onlyRoles(PROTOCOL_ROLE) {
        if (_treasury == address(0)) revert InvalidAddress();
        address old = protocolTreasury;
        protocolTreasury = _treasury;
        emit ProtocolTreasuryUpdated(old, _treasury);
    }

    /// @notice Wire (or unwire) the deploy-bond escrow. address(0) disables the lever. When set, the
    ///         bond is only actually charged once the escrow's `bondAmount` is nonzero.
    function setDeployBondEscrow(address _escrow) external onlyRoles(PROTOCOL_ROLE) {
        address old = deployBondEscrow;
        deployBondEscrow = _escrow;
        emit DeployBondEscrowUpdated(old, _escrow);
    }

    function setWeth(address _weth) external onlyRoles(PROTOCOL_ROLE) {
        if (_weth == address(0)) revert InvalidAddress();
        weth = _weth;
    }

    function setBondingFeeBps(uint256 _bps) external onlyRoles(PROTOCOL_ROLE) {
        if (_bps > 300) revert MaxBondingFeeExceeded();
        bondingFeeBps = _bps;
        emit BondingFeeUpdated(_bps);
    }

    /// @notice Set the graduation pool floor for later creates. A carve clamp only — it never blocks
    ///         graduation, and never reaches a collection that already exists.
    /// @dev    Reverts `MinPoolEthTooHigh` above `MAX_MIN_POOL_ETH`.
    function setMinPoolEth(uint256 _minPoolEth) external onlyRoles(PROTOCOL_ROLE) {
        if (_minPoolEth > MAX_MIN_POOL_ETH) revert MinPoolEthTooHigh();
        minPoolEth = _minPoolEth;
        emit MinPoolEthUpdated(_minPoolEth);
    }

    /// @notice Set the progressive carve-allowance brackets for later creates (market regimes change).
    ///         Collections already deployed keep the brackets sealed at their own create.
    function setCarveBrackets(RevenueSplitLib.BracketParams calldata p) external onlyRoles(PROTOCOL_ROLE) {
        if (p.b1 > p.b2 || p.r1 > 10000 || p.r2 > 10000 || p.r3 > 10000) revert InvalidBracketParams();
        // `r1 == 0` would force every rate to zero under the monotonicity guard, switching the carve off;
        // that is not a bracket tune. r2 and r3 may taper to zero.
        if (p.r1 == 0) revert InvalidBracketParams();
        // Marginal rate must fall (or hold) as the raise grows — the income-tax-inverted shape
        // (r1 >= r2 >= r3). Stops a PROTOCOL_ROLE holder inverting it so larger raises carve a
        // higher marginal rate.
        if (p.r1 < p.r2 || p.r2 < p.r3) revert InvalidBracketParams();
        _carveBrackets = p;
        emit CarveBracketsUpdated(p.b1, p.b2, p.r1, p.r2, p.r3);
    }

    /// @notice Current carve-allowance bracket params (UI reads them for the wizard/admin previews).
    function carveBracketParams() external view returns (RevenueSplitLib.BracketParams memory) {
        return _carveBrackets;
    }

    /// @notice The carve terms `instance` is bound to: the ones sealed at its create, or — for an
    ///         address this factory did not create — the current ones, which is the pre-create preview
    ///         the wizard wants.
    function carveTermsOf(address instance)
        external
        view
        returns (uint256 minPoolEth_, RevenueSplitLib.BracketParams memory brackets_)
    {
        return _carveTermsFor(instance);
    }

    /// @notice Effective creator-carve ETH for a graduation, called by instances (and their `previewCarve`),
    ///         since the instance has no EIP-170 headroom for the bracket math.
    /// @dev Returns `min(request, allowance(raise) × declaredMax / 10000, headroom above the pool floor)`.
    ///
    ///      Note: Terms come from `msg.sender`'s own seal, so the instance threads no argument and stores
    ///      nothing. Any other caller (a preview, a wizard quote) has no seal and gets the current terms.
    function effectiveCarveEth(uint256 raise, uint256 declaredMaxBps, uint256 carveRequestBps)
        external
        view
        returns (uint256 carveEth)
    {
        if (raise == 0 || declaredMaxBps == 0 || carveRequestBps == 0) return 0;
        (uint256 floor_, RevenueSplitLib.BracketParams memory brackets_) = _carveTermsFor(msg.sender);

        uint256 allowanceEth = RevenueSplitLib.carveAllowance(raise, brackets_);
        uint256 effBps = carveRequestBps < declaredMaxBps ? carveRequestBps : declaredMaxBps;
        if (effBps > 10000) effBps = 10000;
        carveEth = (allowanceEth * effBps) / 10000;

        // Clamp to the headroom the LP 80 has above the pool floor.
        uint256 lpShare = RevenueSplitLib.split(raise).remainder;
        uint256 headroom = lpShare > floor_ ? lpShare - floor_ : 0;
        if (carveEth > headroom) carveEth = headroom;
    }

    /// @dev Seal the current carve terms onto a freshly created instance. Called once, from
    ///      `createInstance`, before the instance can reach any path that reads them back.
    function _sealCarveTerms(address instance) internal {
        RevenueSplitLib.BracketParams memory b = _carveBrackets;
        uint256 floor_ = minPoolEth;
        _carveTermsOf[instance] =
            CarveTerms({ minPoolEth: floor_, b1: b.b1, b2: b.b2, r1: b.r1, r2: b.r2, r3: b.r3, recorded: true });
        emit CarveTermsSealed(instance, floor_, b.b1, b.b2, b.r1, b.r2, b.r3);
    }

    /// @dev The sealed terms, falling back to the current ones when there is no seal.
    function _carveTermsFor(address instance)
        internal
        view
        returns (uint256 floor_, RevenueSplitLib.BracketParams memory brackets_)
    {
        CarveTerms storage t = _carveTermsOf[instance];
        if (!t.recorded) return (minPoolEth, _carveBrackets);
        return (t.minPoolEth, RevenueSplitLib.BracketParams({ b1: t.b1, b2: t.b2, r1: t.r1, r2: t.r2, r3: t.r3 }));
    }

    // ── IFactory ─────────────────────────────────────────────────────────────

    function protocol() external view returns (address) {
        return owner();
    }

    function features() external view returns (bytes32[] memory) {
        return _features;
    }

    function requiredFeatures() external pure returns (bytes32[] memory) {
        bytes32[] memory req = new bytes32[](1);
        req[0] = FeatureUtils.LIQUIDITY_DEPLOYER;
        return req;
    }

    // ── Utilities ────────────────────────────────────────────────────────────

    /// @notice Preview the deterministic address for a given (creator, salt) pair.
    /// @dev Derives the salt through the same `CreateXSalt.permissioned` the deploy uses, so the
    ///      preview and the deploy return the same address.
    function computeInstanceAddress(address creator, bytes32 salt) external view returns (address) {
        bytes32 create3Salt = CreateXSalt.permissioned(address(this), creator, salt);
        return ICreateX(CREATEX).computeCreate3Address(CreateXSalt.guarded(address(this), create3Salt), CREATEX);
    }
}
