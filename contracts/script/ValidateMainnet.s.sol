// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { console } from "forge-std/Script.sol";
import { DeployMainnet } from "./DeployMainnet.s.sol";
import { LaunchPresets } from "./LaunchPresets.sol";
import { SepoliaSalts } from "./SepoliaSalts.sol";
import { CREATEX, ICreateX } from "../src/shared/CreateXConstants.sol";
import { RouteAcquirer } from "../src/shared/RouteAcquirer.sol";
import { MasterRegistryV1 } from "../src/master/MasterRegistryV1.sol";
import { IAlignmentRegistry } from "../src/master/interfaces/IAlignmentRegistry.sol";
import { ComponentRegistry } from "../src/registry/ComponentRegistry.sol";
import { LaunchManager } from "../src/factories/erc404/LaunchManager.sol";
import { ERC404Factory } from "../src/factories/erc404/ERC404Factory.sol";
import { UniTitheHookFactory } from "../src/factories/erc404/hooks/UniTitheHookFactory.sol";
import { Timelock } from "solady/accounts/Timelock.sol";

interface IAcquiringVaultFactory {
    function defaultAcquirer() external view returns (address);
}

/// @title ValidateMainnet
/// @notice Read-only check of a live mainnet deployment after launch: the mainnet counterpart of
///         `ValidateSepolia`. It reads the chain back against what this repo says the deploy is, and
///         exits non-zero on the first disagreement. Four groups, each a public function so it can be
///         run alone:
///
///           `checkRegistries()`  the six CREATE3 registry proxies sit at the addresses the salt set
///                                derives for the bound deployer, carry code, and point at an
///                                implementation that carries code;
///           `checkPresets()`     the LaunchManager carries the `LaunchPresets` ladder, each rung bound
///                                to a curve computer approved under the tag the factory gates on;
///           `checkGovernance()`  the Timelock runs at the mainnet delay with the Safe as its only
///                                admin, proposer and canceller; every contract in the record that
///                                answers `owner()` is owned by the Timelock (a vault by its factory);
///                                and the powers `owner()` does not show (the emergency revoker,
///                                PROTOCOL_ROLE, the stamped hook owner) are the Timelock's too;
///           `checkVaults()`      the record holds exactly the roster `DeployMainnet` ships, each vault
///                                registered, typed and bound to its target and token, and every Uni
///                                and ZAMM vault acquires through its factory's default acquirer, which
///                                routes through the canonical zRouter and zQuoter and carries the
///                                roster's known venues.
///
///         The acquirer is not pinned to the record's `RouteAcquirer`: the runbook's rotation moves
///         every vault and both factory defaults to a new one, so after a rotation the record's entry
///         is history. What must hold is that no vault was left behind and that whatever the vaults
///         now use is built the way `DeployMainnet` builds one.
///
///         A vault whose target has no reference pool pinned cannot convert (`NoReferencePool`), and
///         `DeployMainnet` pins none; pinning is a governed step after the deploy. It is reported per
///         vault rather than asserted, so the validator reads green on the day of the deploy.
///
///         Run with:
///           TIMELOCK_ADDRESS=<timelock> forge script script/ValidateMainnet.s.sol --rpc-url mainnet
///         `DEPLOY_RECORD` overrides the record path (default `./deployments/mainnet.json`), which is
///         how it is pointed at a fork rehearsal's record.
contract ValidateMainnet is DeployMainnet {
    string constant DEFAULT_RECORD = "./deployments/mainnet.json";

    /// @dev ERC-1967's implementation slot: where a UUPS proxy keeps the address it delegates to.
    bytes32 constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @dev `DeployTimelock.MIN_DELAY`, the mainnet default. A Solidity constant on another contract
    ///      cannot be read from here, so it is restated; `DeployTimelock` is the place to change it.
    uint256 constant MAINNET_TIMELOCK_DELAY = 24 hours;

    /// @dev The tag `ERC404Factory` requires of a preset's curve computer (see `ValidateSepolia`).
    bytes32 constant CURVE_COMPUTER_TAG = bytes32("curve_computer");

    /// @dev Record entries that answer `owner()` but are not this deployment's to own: the canonical
    ///      zRouter singleton (mainnet reuses it, and its owner is upstream's) and the upstream quoter.
    string[2] internal EXTERNAL_ENTRIES = ["zRouter", "zQuoter"];

    /// @dev The clone templates the instance factories copy. A template is never initialised, so it
    ///      answers `owner()` with zero, and that is asserted: a template someone owns is one somebody
    ///      initialised, which is not a state the deploy leaves.
    string[2] internal TEMPLATE_ENTRIES = ["ERC1155Instance", "ERC404BondingInstance"];

    /// @dev Not the deploy: this script inherits `DeployMainnet` for its config alone.
    function run() public view override {
        console.log("\n=== Mainnet Protocol Validation ===\n");
        require(block.chainid == 1, "ValidateMainnet: not running against chain id 1");
        checkRegistries();
        checkPresets();
        checkGovernance();
        checkVaults();
        console.log("=== MAINNET DEPLOY VALIDATED ===");
    }

    // ── Resolution seams ──────────────────────────────────────────────────

    function _deploymentJson() internal view virtual returns (string memory) {
        return vm.readFile(vm.envOr("DEPLOY_RECORD", string(DEFAULT_RECORD)));
    }

    function _timelock() internal view virtual returns (address timelock) {
        timelock = vm.envAddress("TIMELOCK_ADDRESS");
        require(timelock.code.length > 0, "ValidateMainnet: TIMELOCK_ADDRESS holds no code");
    }

    // ── 1. Registries against the salt set ────────────────────────────────

    function checkRegistries() public view {
        console.log("-- Registries against the salt set --");
        string memory json = _deploymentJson();
        require(
            vm.parseJsonAddress(json, ".deployer") == SepoliaSalts.DEPLOYER,
            "ValidateMainnet: the record's deployer is not the address the salt set is bound to"
        );
        NetworkConfig memory cfg = _mainnetConfig();
        _checkRegistry(json, "MasterRegistry", cfg.saltMasterRegistry);
        _checkRegistry(json, "ProtocolTreasury", cfg.saltTreasury);
        _checkRegistry(json, "FeaturedQueueManager", cfg.saltQueueManager);
        _checkRegistry(json, "GlobalMessageRegistry", cfg.saltGlobalMsgReg);
        _checkRegistry(json, "AlignmentRegistry", cfg.saltAlignmentReg);
        _checkRegistry(json, "ComponentRegistry", cfg.saltComponentReg);
        console.log("");
    }

    function _checkRegistry(string memory json, string memory name, bytes32 salt) internal view {
        address derived = ICreateX(CREATEX)
            .computeCreate3Address(keccak256(abi.encodePacked(uint256(uint160(SepoliaSalts.DEPLOYER)), salt)), CREATEX);
        address recorded = vm.parseJsonAddress(json, string.concat(".contracts.", name));
        console.log(string.concat("  ", name, ":"), recorded);
        require(
            recorded == derived,
            string.concat(name, ": the record's address is not the one its salt derives, ", vm.toString(derived))
        );
        require(derived.code.length > 0, string.concat(name, ": no code at the derived address"));
        address impl = address(uint160(uint256(vm.load(derived, IMPLEMENTATION_SLOT))));
        require(
            impl != address(0) && impl.code.length > 0,
            string.concat(name, ": the proxy points at no implementation with code")
        );
    }

    // ── 2. The launch preset ladder ───────────────────────────────────────

    function checkPresets() public view {
        console.log("-- LaunchManager presets against LaunchPresets --");
        string memory json = _deploymentJson();
        LaunchManager lm = LaunchManager(_entry(json, ".contracts.LaunchManager"));
        ComponentRegistry cr = ComponentRegistry(_entry(json, ".contracts.ComponentRegistry"));
        for (uint256 i; i < LaunchPresets.COUNT; i++) {
            LaunchManager.Preset memory live = lm.getPreset(i); // reverts PresetNotActive when inactive
            LaunchManager.Preset memory shipped = LaunchPresets.preset(i, live.curveComputer);
            string memory at = string.concat("preset ", vm.toString(i));
            console.log(string.concat("  ", at, ": unitPerNFT"), live.unitPerNFT, "targetETH", live.targetETH);
            require(live.unitPerNFT == shipped.unitPerNFT, string.concat(at, ": unitPerNFT is not the shipped rung"));
            require(live.targetETH == shipped.targetETH, string.concat(at, ": targetETH is not the shipped one"));
            require(
                live.liquidityReserveBps == shipped.liquidityReserveBps,
                string.concat(at, ": liquidityReserveBps is not the shipped one")
            );
            require(
                live.curveComputer != address(0) && cr.isApprovedForTag(live.curveComputer, CURVE_COMPUTER_TAG),
                string.concat(at, ": curve computer is not approved under the curve_computer tag")
            );
        }
        // One past the ladder must not be live: a fourth preset is a rung this repo does not ship.
        (bool extra,) = address(lm).staticcall(abi.encodeCall(LaunchManager.getPreset, (LaunchPresets.COUNT)));
        require(!extra, "LaunchManager: an active preset beyond the shipped ladder");
        console.log("");
    }

    // ── 3. Owners and the Safe ────────────────────────────────────────────

    function checkGovernance() public view {
        console.log("-- Timelock, Safe and owners --");
        string memory json = _deploymentJson();
        address timelock = _timelock();
        address safe = _mainnetConfig().safe;
        Timelock t = Timelock(payable(timelock));
        console.log("  timelock:", timelock);
        console.log("  safe:", safe);

        require(t.minDelay() == MAINNET_TIMELOCK_DELAY, "Timelock: delay is not the mainnet delay");
        require(safe.code.length > 0, "Safe: no code at the configured Safe");
        _soleHolder(t, t.ADMIN_ROLE(), safe, "admin");
        _soleHolder(t, t.PROPOSER_ROLE(), safe, "proposer");
        _soleHolder(t, t.CANCELLER_ROLE(), safe, "canceller");
        require(t.hasRole(t.OPEN_ROLE_HOLDER(), t.EXECUTOR_ROLE()), "Timelock: the executor role is not open");

        uint256 swept = _sweepOwners(json, ".contracts", timelock) + _sweepOwners(json, ".factories", timelock);
        console.log("  record entries owned by the Timelock:", swept);

        MasterRegistryV1 mr = MasterRegistryV1(_entry(json, ".contracts.MasterRegistry"));
        require(mr.emergencyRevoker() == timelock, "MasterRegistry: the emergency revoker is not the Timelock");

        ERC404Factory f404 = ERC404Factory(_entry(json, ".factories.ERC404"));
        uint256 protocolRole = f404.PROTOCOL_ROLE();
        require(f404.hasAnyRole(timelock, protocolRole), "ERC404Factory: the Timelock does not hold PROTOCOL_ROLE");
        require(
            !f404.hasAnyRole(SepoliaSalts.DEPLOYER, protocolRole),
            "ERC404Factory: the deployer still holds PROTOCOL_ROLE"
        );

        require(
            UniTitheHookFactory(_entry(json, ".contracts.UniTitheHookFactory")).hookOwner() == timelock,
            "UniTitheHookFactory: the stamped hook owner is not the Timelock"
        );
        console.log("");
    }

    function _soleHolder(Timelock t, uint256 role, address holder, string memory name) internal view {
        require(
            t.roleHolderCount(role) == 1 && t.hasRole(holder, role),
            string.concat("Timelock: the Safe is not the sole ", name)
        );
    }

    /// @dev Every address under `section` that answers `owner()` must answer the Timelock, except a
    ///      vault, which its factory owns, a clone template, which nobody owns, and the stated external
    ///      entries. A contract added to the deploy is covered without being named here.
    function _sweepOwners(string memory json, string memory section, address timelock)
        internal
        view
        returns (uint256 swept)
    {
        string[] memory keys = vm.parseJsonKeys(json, section);
        for (uint256 i; i < keys.length; i++) {
            if (_isListed(EXTERNAL_ENTRIES, keys[i])) continue;
            address a = vm.parseJsonAddress(json, string.concat(section, ".", keys[i]));
            if (a == address(0) || _isVault(json, a)) continue;
            (bool answers, address owner_) = _ownerOf(a);
            if (!answers) continue;
            if (_isListed(TEMPLATE_ENTRIES, keys[i])) {
                require(owner_ == address(0), string.concat(keys[i], ": a clone template with an owner"));
                continue;
            }
            require(
                owner_ == timelock, string.concat(keys[i], ": owned by ", vm.toString(owner_), ", not the Timelock")
            );
            swept++;
        }
    }

    function _isListed(string[2] storage list, string memory key) internal view returns (bool) {
        for (uint256 i; i < list.length; i++) {
            if (keccak256(bytes(key)) == keccak256(bytes(list[i]))) return true;
        }
        return false;
    }

    // ── 4. The roster's vaults and their acquisition ──────────────────────

    struct VaultRecord {
        address vault;
        string kind;
        address token;
        uint256 targetId;
    }

    function checkVaults() public view {
        console.log("-- Roster vaults and acquisition --");
        string memory json = _deploymentJson();
        NetworkConfig memory cfg = _mainnetConfig();
        VaultRecord[] memory vaults = _vaults(json);
        MasterRegistryV1 mr = MasterRegistryV1(_entry(json, ".contracts.MasterRegistry"));
        IAlignmentRegistry ar = IAlignmentRegistry(_entry(json, ".contracts.AlignmentRegistry"));

        address uniFactory = _entry(json, ".factories.UNI");
        address zammFactory = _entry(json, ".factories.ZAMM");
        address aaveFactory = _entry(json, ".factories.AAVE");
        address acquirer = IAcquiringVaultFactory(uniFactory).defaultAcquirer();
        require(
            IAcquiringVaultFactory(zammFactory).defaultAcquirer() == acquirer,
            "vault factories: the Uni and ZAMM default acquirers differ"
        );
        _checkAcquirer(acquirer, cfg);
        console.log("  acquirer (both factory defaults):", acquirer);

        uint256 expected;
        for (uint256 i; i < cfg.alignmentTargets.length; i++) {
            AlignmentTargetConfig memory t = cfg.alignmentTargets[i];
            if (t.deployUniVault) {
                _checkVault(_find(vaults, "UNIv4", t.token), "UniswapV4LP", uniFactory, acquirer, mr, ar);
                expected++;
            }
            if (t.deployZAMMVault) {
                _checkVault(_find(vaults, "ZAMM", t.token), "ZAMMLP", zammFactory, acquirer, mr, ar);
                expected++;
            }
            if (cfg.aaveStataToken != address(0)) {
                _checkVault(_find(vaults, "AaveEndowment", t.token), "AaveEndowment", aaveFactory, address(0), mr, ar);
                expected++;
            }
        }
        require(vaults.length == expected, "vaults: the record lists a vault the roster does not ship");
        console.log("  roster vaults:", expected);
        console.log("");
    }

    /// @dev The acquirer every vault uses must be built the way `DeployMainnet` builds one: the
    ///      canonical router and quoter, and each roster token's known venue exactly as configured.
    function _checkAcquirer(address acquirer, NetworkConfig memory cfg) internal view {
        require(acquirer.code.length > 0, "acquirer: no code at the factories' default acquirer");
        RouteAcquirer a = RouteAcquirer(payable(acquirer));
        require(a.zRouter() == cfg.zrouter, "acquirer: routes through a different zRouter");
        require(a.zQuoter() == cfg.zQuoter, "acquirer: quotes through a different zQuoter");
        for (uint256 i; i < cfg.alignmentTargets.length; i++) {
            RouteAcquirer.Venue memory want = cfg.alignmentTargets[i].knownVenue;
            (RouteAcquirer.VenueKind kind, uint256 feeOrHook, int24 tickSpacing, address coin, uint256 coinId) =
                a.knownVenueOf(cfg.alignmentTargets[i].token);
            require(
                kind == want.kind && feeOrHook == want.feeOrHook && tickSpacing == want.tickSpacing && coin == want.coin
                    && coinId == want.coinId,
                string.concat(
                    "acquirer: the known venue for ", cfg.alignmentTargets[i].symbol, " is not the configured one"
                )
            );
        }
    }

    function _checkVault(
        VaultRecord memory v,
        string memory vaultType,
        address factory,
        address acquirer,
        MasterRegistryV1 mr,
        IAlignmentRegistry ar
    ) internal view {
        string memory at = string.concat(vaultType, " vault ", vm.toString(v.vault));
        require(mr.isVaultRegistered(v.vault), string.concat(at, ": not registered"));
        require(
            keccak256(bytes(_readString(v.vault, "vaultType()"))) == keccak256(bytes(vaultType)),
            string.concat(at, ": vaultType() disagrees")
        );
        require(_readAddress(v.vault, "alignmentToken()") == v.token, string.concat(at, ": aligned to another token"));
        // The endowment family names its target `targetId()`; the liquidity families `alignmentTargetId()`.
        string memory targetGetter = acquirer == address(0) ? "targetId()" : "alignmentTargetId()";
        require(_readUint(v.vault, targetGetter) == v.targetId, string.concat(at, ": serves another target"));
        require(ar.isTokenInTarget(v.targetId, v.token), string.concat(at, ": its token is not in its target"));
        (, address owner_) = _ownerOf(v.vault);
        require(owner_ == factory, string.concat(at, ": not owned by its family's factory"));
        console.log("  ", at);

        if (acquirer == address(0)) return; // the endowment family buys nothing
        require(_readAddress(v.vault, "acquirer()") == acquirer, string.concat(at, ": left on another acquirer"));
        require(_readBool(v.vault, "isLiquidityReady()"), string.concat(at, ": not liquidity-ready"));
        (bool pinned,) =
            address(ar).staticcall(abi.encodeCall(IAlignmentRegistry.getReferencePool, (v.targetId, v.token)));
        if (!pinned || ar.getReferencePool(v.targetId, v.token).pool == address(0)) {
            console.log("     no reference pool pinned: converts revert NoReferencePool until the Timelock pins one");
        }
    }

    function _vaults(string memory json) internal view returns (VaultRecord[] memory vaults) {
        string memory list = vm.parseJsonString(json, ".vaults");
        uint256 n;
        while (vm.keyExistsJson(list, string.concat("$[", vm.toString(n), "]"))) ++n;
        vaults = new VaultRecord[](n);
        for (uint256 i; i < n; i++) {
            string memory at = string.concat("$[", vm.toString(i), "]");
            vaults[i] = VaultRecord({
                vault: vm.parseJsonAddress(list, string.concat(at, ".address")),
                kind: vm.parseJsonString(list, string.concat(at, ".type")),
                token: vm.parseJsonAddress(list, string.concat(at, ".alignmentToken")),
                targetId: vm.parseJsonUint(list, string.concat(at, ".targetId"))
            });
        }
    }

    function _find(VaultRecord[] memory vaults, string memory kind, address token)
        internal
        pure
        returns (VaultRecord memory)
    {
        for (uint256 i; i < vaults.length; i++) {
            if (vaults[i].token == token && keccak256(bytes(vaults[i].kind)) == keccak256(bytes(kind))) {
                return vaults[i];
            }
        }
        revert(string.concat("vaults: the record has no ", kind, " vault for a roster token"));
    }

    function _isVault(string memory json, address a) internal view returns (bool) {
        VaultRecord[] memory vaults = _vaults(json);
        for (uint256 i; i < vaults.length; i++) {
            if (vaults[i].vault == a) return true;
        }
        return false;
    }

    // ── Reads ─────────────────────────────────────────────────────────────

    /// @dev One record address that must be set and carry code.
    function _entry(string memory json, string memory key) internal view returns (address a) {
        a = vm.parseJsonAddress(json, key);
        require(a != address(0) && a.code.length > 0, string.concat(key, ": unset or no code in the record"));
    }

    /// @dev `owner()` where the contract answers it. The length is checked before decoding because a
    ///      return-data decode failure is not catchable.
    function _ownerOf(address target) internal view returns (bool answers, address owner_) {
        (bool ok, bytes memory ret) = target.staticcall{ gas: 100_000 }(abi.encodeWithSignature("owner()"));
        if (!ok || ret.length != 32) return (false, address(0));
        return (true, abi.decode(ret, (address)));
    }

    function _read(address target, string memory sig) internal view returns (bytes memory ret) {
        bool ok;
        (ok, ret) = target.staticcall(abi.encodeWithSignature(sig));
        require(ok && ret.length >= 32, string.concat(vm.toString(target), ": ", sig, " failed"));
    }

    function _readString(address target, string memory sig) internal view returns (string memory) {
        return abi.decode(_read(target, sig), (string));
    }

    function _readAddress(address target, string memory sig) internal view returns (address) {
        return abi.decode(_read(target, sig), (address));
    }

    function _readUint(address target, string memory sig) internal view returns (uint256) {
        return abi.decode(_read(target, sig), (uint256));
    }

    function _readBool(address target, string memory sig) internal view returns (bool) {
        return abi.decode(_read(target, sig), (bool));
    }
}
