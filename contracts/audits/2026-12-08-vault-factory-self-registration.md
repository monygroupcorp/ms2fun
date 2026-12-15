# Vault-factory self-registration: review of the Uniswap/ZAMM factory diff

**Scope:** commit `0876a256`, "make the Uniswap and ZAMM vault factories self-registering". That
covers `IFactory` on `UniAlignmentVaultFactory` and `ZAMMAlignmentVaultFactory`, the `registerVault`
call each `deployVault` now makes, the `registerFactory` calls `DeployCore` adds for both, and the
manual `registerVault` calls it removes from `DeployCore` and `SeedSepolia`. The `ComponentRegistry`
change in the same commit is a comment and was only read.
**Diff:** `git diff 8851d8cc 0876a256 -- contracts/src contracts/script`, five files, +130 −39.
Line numbers below are at `0876a256`. `MasterRegistryV1.registerVault` / `registerFactory` and
`AlignmentRegistryV1.registerAlignmentTarget` were read as the inputs the new path depends on, and
`AlignmentEndowmentVaultFactory` as the pattern the change copies.
**Method:** one reviewer pass in this project's usual form. Each hypothesis was hunted against the
diff and settled by a Foundry test against the real `MasterRegistryV1` and `AlignmentRegistryV1`
(the factories' own unit tests use `MockMasterRegistry`, so none of them reach the registry's checks).
A finding counts only if its proof holds on `0876a256`. Trust levels are those of the 2026-09-17
audit (section 1.2): the factory owner (the Timelock) and the registry owner are trusted.
**Fixes:** L-1 is fixed in `src/master/MasterRegistryV1.sol`. I-1 and I-2 are fixed as well. Both
depend on `0876a256`, so this branch merges it in and carries the fixes on top. I-3 was a pre-launch
step, not a code change; the launch has since happened on the old script (section 5).
**Status at the mainnet launch:** this change is not live. Mainnet was deployed on 2026-12-12 from
`d9e55447`, before `0876a256`, so the Uniswap and ZAMM factories on chain are the manual-registration
ones. Section 5 records what was read off the chain and what that means for the change.

## Result

| ID | Severity | Finding | Status | Proof |
|---|---|---|---|---|
| L-1 | Low | A target title the alignment registry accepts can make the derived vault name too long, so that target can never have a vault | Fixed | Appendix A `test_L1_*`; `test/audit/VaultFactorySelfRegistration.t.sol::test_longestAdmittedTitleStillDeploys`; `test/vaults/aave/AlignmentEndowmentVaultFactory.t.sol::test_derivedName_longestAdmittedTitleStillDeploys` |
| I-1 | Info | The Uniswap and ZAMM factories have no per-(target, token) dedup, unlike the Aave factory they mirror | Fixed | Appendix A `test_I1_duplicateVaultsSameNameBothRegister`; `test/audit/VaultFactorySelfRegistration.t.sol::test_secondVaultForSameTargetAndTokenReverts` |
| I-2 | Info | `SeedSepolia` no longer works against the recorded Sepolia deployment | Fixed | `test/audit/VaultFactorySelfRegistration.t.sol::test_seedRefusesFactoryThatIsNotARegistrar` |
| I-3 | Info | The mainnet fork rehearsal recorded as the launch gate ran the `DeployCore` from before this change | Overtaken: mainnet launched on that script. Applies to any later deployment | reasoning below; section 5 |

Nothing an outsider can do changed. Section 3 lists what was tried.

## 1. What changed

| Where | Change |
|---|---|
| `UniAlignmentVaultFactory`, `ZAMMAlignmentVaultFactory` | Implement `IFactory` (`protocol() = owner()`, empty feature sets). Take an immutable `masterRegistry`. `deployVault` ends with `registerVault(vault, msg.sender, "<target title> Uniswap LP Vault"` / `" ZAMM LP Vault", "https://ms2.fun", targetId)` |
| `DeployCore` | Registers both factories with `registerFactory` right after constructing them, before the Phase-5 vault loop. Drops the two manual `registerVault` calls |
| `SeedSepolia` | Drops the two manual `registerVault` calls, and with them the showcase `metadataURI` it passed |

## 2. Findings

### L-1: a long target title leaves the target with no deployable vault

`AlignmentRegistryV1.registerAlignmentTarget` admits a title of up to 256 bytes
(`AlignmentRegistryV1.sol:193`). `MasterRegistryV1.registerVault` rejects a name longer than
256 bytes (`MasterRegistryV1.sol:366`). Each factory now passes the title plus a fixed suffix:
" Uniswap LP Vault" (17 bytes, `UniAlignmentVaultFactory.sol:201`) and " ZAMM LP Vault" (14 bytes,
`ZAMMAlignmentVaultFactory.sol:135`). So for any title over 239 bytes (Uniswap) or 242 bytes (ZAMM),
`deployVault` reverts `InvalidName()`, every time. Titles have no setter (`updateAlignmentTarget`
takes only the description and metadata URI), so the target can never get a vault from that factory.
The only way round is to register a second target and abandon the first.

The Aave endowment factory, already on `main`, has the same defect at 236 bytes (" Aave Endowment
Vault" is 21). Before this change the deploy scripts chose the Uniswap and ZAMM names themselves, so
the defect is new for those two factories.

Only the registry owner registers targets, so the impact is a stuck target and the likelihood is
low. The launch configs use short titles.

| test (Appendix A) | on `0876a256` |
|---|---|
| `test_L1_longTargetTitleBricksVaultDeploy`: a 256-byte title, both factories | both revert `InvalidName()` |
| `test_L1_boundary`: 239 / 240 bytes (Uniswap), 242 / 243 bytes (ZAMM) | fits / reverts, fits / reverts |

*Fix.* `MasterRegistryV1` now caps a vault name at `MAX_VAULT_NAME_BYTES = 320`: the 256-byte title
cap plus 64 bytes for a factory's suffix. The title cap is left alone, because
`AlignmentTargetRequestRegistry` and the app's target-request form both mirror it. The constant is
`internal` and adds no storage, so the upgrade is layout-safe and the ABI does not change. The fix
lands on `main`'s copy of the registry and covers all three factories.
`test_derivedName_longestAdmittedTitleStillDeploys` deploys an Aave vault for a 256-byte title. It
fails without the fix and passes with it (section 4). Once this branch and `0876a256` are both
merged, the `test_L1_*` expectations in Appendix A invert: those deploys succeed.

### I-1: no dedup on the Uniswap and ZAMM factories

The commit says both factories now "exactly mirror" `AlignmentEndowmentVaultFactory`. They copy its
registration but not its `canonicalVault` guard, which allows one vault per
`(targetId, alignmentToken)`. Two Uniswap vaults for the same target register under the same derived
name, and the roster cannot tell them apart (`test_I1_duplicateVaultsSameNameBothRegister`). Only
the owner can deploy, and the manual flow this replaces had no dedup either, so nothing gets worse.
It is recorded because the commit claims parity.

*Fix.* Both factories now carry the Aave factory's `canonicalVault` mapping and revert
`VaultAlreadyExists()` on a second vault for the same `(targetId, alignmentToken)`, whatever the
salt. The same token under another target still deploys. The `contract-surface.json` skip rule for
`canonicalVault` now matches all three factories. Note that a redeploy of a vault for the same target (for example after a CREATE3 salt
collision, see `_vaultSaltNonce`) would then need a different token or a new factory.

### I-2: `SeedSepolia` needs factories deployed from this commit

`SeedSepolia` reads its factories from `deployments/sepolia.json`. The factories recorded there
predate this change. They deploy vaults without registering them, and the seed no longer registers
them itself. Run against that file, the seed's vaults stay unregistered, and its first
`createInstance` on one of them reverts `UnregisteredVault()`. `forge script` simulates the whole
run before it broadcasts, so this fails before anything is sent. Re-running `DeployCore` for Sepolia
before seeding avoids it. Not reproduced: no Sepolia RPC was available to this review.

*Fix.* `SeedSepolia` now checks that each vault factory it uses is an active registrar in the
deployment's `MasterRegistry` before it broadcasts that leg, and otherwise stops with "redeploy with
DeployCore first". A factory from before this change cannot be registered at all, because it has no
`protocol()`.

The showcase `metadataURI` the seed used to pass is gone too. No app code reads a vault's
`metadataURI` (`useVaultOverview` reads the target's), so nothing renders differently.

### I-3: the launch-gate rehearsal predates this `DeployCore`

`092b49d4` records the mainnet fork rehearsal at `15d54c31` as the launch gate. This change edits
`DeployCore`'s Phase 4 and Phase 5. `DeployTest` and the fork tests touched by the commit cover the
new ordering. The rehearsal itself was run on the old script, so it should be run again before
launch.

*Update, 2026-12-15.* The rehearsal was re-run on 2026-12-12 against `2e21cb78` (`3898f1cf`), and
mainnet was deployed the same day from `d9e55447`, which descends from it (`4d752337`). Both predate
`0876a256`, so the launch
exercised the old `DeployCore` and this finding no longer gates anything on mainnet. It stands for
any later deployment that runs the new script for the first time (a Sepolia redeploy, another
chain): rehearse it on a fork first. `DeployTest` covers the ordering in unit form.

### Merge note: `0876a256` does not compile on current `main`

`test/fork/MS2V4SelfPokeFork.t.sol` reached `main` (#615) after `0876a256` was cut, and it builds a
`UniAlignmentVaultFactory` with the old nine-argument constructor. Merged as it stands, the contracts
build fails. This branch passes a `MockMasterRegistry` there, as `0876a256` does for the other fork
tests.

### Merge note: `main`'s comment pass

`main` trimmed every contract's NatSpec to one comment form after this branch was cut (`2e21cb78`,
`62ea59bd` and the banner commits behind it). The file headers of `MasterRegistryV1`,
`ComponentRegistry`, `UniAlignmentVaultFactory` and `ZAMMAlignmentVaultFactory` conflicted. Each
took `main`'s form; the two factory headers gained the self-registration and dedup bullets the Aave
factory's header already carries. No code moved in the resolution.

## 3. Hypotheses that did not hold

- **Ordering.** A factory that is not registered, or that has been deactivated, cannot deploy at all:
  `registerVault` reverts `Unauthorized()` and the whole `deployVault` rolls back, CREATE3 deploy
  included (`test_ordering_*`). `DeployCore` registers each factory right after constructing it and
  before Phase 5, inside the same `cfg.zamm != address(0)` branch that creates the ZAMM factory.
  Deactivating a factory now stops it deploying vaults. That is the intended kill switch.
- **New registrar power.** A registered active factory may call `registerVault` for any address. The
  only call site is `deployVault`, which is `onlyOwner` and passes the vault it just deployed. The
  registry still checks code length, target active, and token in target, so even the owner cannot
  register an off-target vault through the factory. Vault factories never call `registerInstance`.
- **Reentrancy.** The new external calls go to `alignmentRegistry.getAlignmentTarget` and
  `masterRegistry.registerVault`, both protocol-owned. They run after the vault is initialized and
  wired, and the only effect after them is the event.
- **Creator attribution.** `msg.sender` (the owner) is credited, as it is in the Aave factory. In
  `DeployCore` that is the broadcasting deployer, the same address the removed calls passed.
- **`protocol()` tracks `owner()`.** The registry reads it only inside `registerFactory`, so a later
  ownership handover to the Timelock changes nothing stored.
- **Registration metadata.** "Uniswap-V4-Vault-Factory" and "ZAMM-Vault-Factory" pass
  `isValidName`. "https://ms2.fun" passes `isValidURI`. "UNIV4" and "ZAMM" are non-empty contract
  types. Nothing in the app enumerates factories outside the admin panel, so the two new rows do
  not reach the creation wizard. The Aave factory set this precedent.
- **Vault names.** Nothing in the app, the tools or the tests reads the old "`<SYMBOL>` UNIv4 Vault"
  names.
- **Surface and bindings.** The new getters (`masterRegistry`, `protocol`, `features`,
  `requiredFeatures`) are covered by existing `*.`-wildcard skip rules in
  `tools/contract-surface.json`. Neither factory is in `app/src/generated/contracts.ts`, so the
  bindings do not drift.

## 4. What was run

At `0876a256`, in a clean checkout:

| command | result |
|---|---|
| `forge test --match-path test/audit/VaultFactorySelfRegistrationPoC.t.sol` (Appendix A) | 6 passed |
| `FOUNDRY_PROFILE=ci forge test` over the touched unit suites (`UniAlignmentVaultFactory`, `ZAMMAlignmentVaultFactory`, `VaultFlavors`, `DeployTest`, `AccessControlCluster`, `SlitherSuppressionCensus`) plus `AlignmentEndowmentVaultFactory` | 87 passed, 0 failed |
| `forge fmt --check` on the touched paths | clean |

The four touched fork tests (`BestRouteOffFamilyFork`, `VaultUniGraduationFork`,
`VaultAcquireLegFork`, `VaultSellLegFork`) were run against a mainnet RPC on this branch, with the
fixes below; see the last table.

For the L-1 fix:

| command | without the fix | with the fix |
|---|---|---|
| `test_derivedName_longestAdmittedTitleStillDeploys` (on `main`) | FAIL `InvalidName()` | PASS |
| Appendix A at `0876a256`, with the fixed `MasterRegistryV1` swapped in | 6 passed | 4 passed. The two `test_L1_*` fail with "did not revert", because the 256-byte deploys now succeed |
| `FOUNDRY_PROFILE=ci forge test` over `test/master/*`, `test/audit/*`, `DeployTest`, `AlignmentEndowmentVaultFactory` | | 396 passed, 0 failed |
| `forge fmt --check src test` | | clean |

With the I-1 and I-2 fixes, on this branch (which merges `0876a256` into `main` at `1c9bdeab`):

| command | result |
|---|---|
| `forge fmt --check`, `forge build`, `eip170-diet-gate.sh` | clean, PASS |
| `FOUNDRY_PROFILE=ci forge test` (whole suite, no fork URL) | 2,847 passed, 1 failed, 33 skipped. The failure is `MS2V4SelfPokeFork::test_ColdCheckpoint_SweepsAloneConvert` (`Slippage()`). It fails the same way, at the same gas, on a clean `main` |
| `test/audit/VaultFactorySelfRegistration.t.sol` | 7 passed |
| the four touched fork tests, `--fork-url` mainnet | 14 passed, 2 failed, 1 skipped. The failures are `VaultAcquireLegFork::test_sameSwapThroughDeepV3Pool_wouldClearTheFloor` and `::test_uni_secondConvert_succeeds`, both assertions on live pool depth. Both fail identically on a clean `main`. `BestRouteOffFamilyFork` skips without `ZQUOTER_ADDRESS` |
| `node tools/contract-surface.mjs` | 0 unclaimed |
| `node tools/validate-records.mjs` | 0 invalid |

The three failures are fork tests that read live mainnet state at the chain head and reproduce
without this change. They are not findings of this review.

After merging `main` at `4d752337` (the mainnet launch), on this branch:

| command | result |
|---|---|
| `forge fmt --check`, `forge build`, `eip170-diet-gate.sh` | clean, PASS |
| `FOUNDRY_PROFILE=ci forge test` over the factory, vault-flavor, registry, deploy-script and audit suites (24 suites) | 318 passed, 0 failed |
| `node tools/contract-surface.mjs` | 0 unclaimed |
| `node tools/validate-records.mjs` | 0 invalid |

The full suite and the fork tests were not run after this merge.

## 5. After the mainnet launch

Read off mainnet at block 26,636,291 through a public RPC, against the addresses in
`deployments/mainnet.json`:

| read | result |
|---|---|
| `UniAlignmentVaultFactory` (`0x738d…4ACf`) `protocol()` | reverts: no such function |
| `ZAMMAlignmentVaultFactory` (`0xE34E…A017`) `protocol()` | reverts: no such function |
| `AlignmentEndowmentVaultFactory` (`0x9bcA…9162`) `protocol()` | the deployer |
| `MasterRegistry.isFactoryRegistered` for the Uniswap, ZAMM, Aave factories | false, false, true |
| `MasterRegistry.isVaultRegistered` for `SeedUniVault`, `SeedZammVault` | true, true |

So the factories on chain are the ones from before this change. Their vaults were registered by the
manual `registerVault` calls the old `DeployCore` made, which is what this change removes. What
follows:

- **Nothing in this diff reaches mainnet by merging it.** Self-registration is factory code, and the
  factories are immutable deployments. The L-1 fix is different: it lands in `MasterRegistryV1`,
  which is UUPS, and so would ship with the registry's next upgrade. Until then the 256-byte name cap
  stands on mainnet, which matters only for the Aave factory, the one self-registering factory live.
- **A new Uniswap or ZAMM vault on mainnet still needs the old flow.** `deployVault` on the live
  factories does not register; the registry owner calls `registerVault` afterwards, as `DeployCore`
  did at launch. After the ownership handover that is a Timelock action. Nothing in `script/` or
  `app/scripts/` does this today, so there is no post-launch script for I-2's guard to protect; the
  guard stays in `SeedSepolia`, which is the one script that deploys vaults against a recorded
  deployment.
- **Rotating to self-registering factories on mainnet** means deploying new factories and
  registering each with `registerFactory`, the owner-only call `DeployCore` makes on a fresh deploy.
  Existing vaults stay owned by the old factories; their owner-only setters remain reachable only
  through those. That is a deployment decision, not a finding, and this review does not pick it.

## Appendix A: PoC suite

The suite as it ran against `0876a256`, before any fix. It shows the defects. The regression form
with fixed expectations is `test/audit/VaultFactorySelfRegistration.t.sol` on this branch.

```solidity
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

contract VaultFactorySelfRegistrationPoC is Test {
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
            makeAddr("weth"), makeAddr("poolManager"), address(zRouter), 3000, 60, makeAddr("treasury"),
            IVaultPriceValidator(address(validator)), IAlignmentRegistry(address(alignmentRegistry)),
            address(registry), acquirer
        );
        zamm = new ZAMMAlignmentVaultFactory(
            address(0xADD0), address(zRouter), makeAddr("weth"), makeAddr("treasury"),
            IVaultPriceValidator(address(validator)), IAlignmentRegistry(address(alignmentRegistry)),
            address(registry), acquirer
        );
    }

    function _target(string memory title) internal returns (uint256) {
        IAlignmentRegistry.AlignmentAsset[] memory assets = new IAlignmentRegistry.AlignmentAsset[](1);
        assets[0] =
            IAlignmentRegistry.AlignmentAsset({ token: address(token), symbol: "TKN", info: "", metadataURI: "" });
        return alignmentRegistry.registerAlignmentTarget(title, "desc", "", assets);
    }

    function _registerBoth() internal {
        registry.registerFactory(
            address(uni), "UNIV4", "Uniswap-V4-Vault-Factory", "Uniswap V4 LP Vault", "https://ms2.fun",
            new bytes32[](0), address(this)
        );
        registry.registerFactory(
            address(zamm), "ZAMM", "ZAMM-Vault-Factory", "ZAMM LP Vault", "https://ms2.fun", new bytes32[](0),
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

    function _title(uint256 len) internal pure returns (string memory s) {
        bytes memory b = new bytes(len);
        for (uint256 i; i < len; ++i) b[i] = "A";
        s = string(b);
    }

    function test_baseline_selfRegistersWithDerivedNameAndHardcodedURI() public {
        _registerBoth();
        uint256 id = _target("Remilia");
        address u = _deployUni(id);
        address z = _deployZamm(id);
        IMasterRegistry.VaultInfo memory ui = registry.getVaultInfo(u);
        IMasterRegistry.VaultInfo memory zi = registry.getVaultInfo(z);
        assertEq(ui.name, "Remilia Uniswap LP Vault");
        assertEq(zi.name, "Remilia ZAMM LP Vault");
        assertEq(ui.metadataURI, "https://ms2.fun");
        assertEq(ui.creator, address(this));
        assertTrue(registry.isVaultRegistered(u) && registry.isVaultRegistered(z));
    }

    function test_ordering_unregisteredFactoryCannotDeploy() public {
        uint256 id = _target("Remilia");
        vm.expectRevert(Ownable.Unauthorized.selector);
        _deployUni(id);
    }

    function test_ordering_deactivatedFactoryCannotDeploy() public {
        _registerBoth();
        uint256 id = _target("Remilia");
        registry.deactivateFactory(address(uni));
        vm.expectRevert(Ownable.Unauthorized.selector);
        _deployUni(id);
    }

    function test_L1_longTargetTitleBricksVaultDeploy() public {
        _registerBoth();
        uint256 id = _target(_title(256)); // accepted by the alignment registry
        assertTrue(alignmentRegistry.isAlignmentTargetActive(id));

        vm.expectRevert(MasterRegistryV1.InvalidName.selector);
        _deployUni(id);
        vm.expectRevert(MasterRegistryV1.InvalidName.selector);
        _deployZamm(id);
    }

    function test_L1_boundary() public {
        _registerBoth();
        _deployUni(_target(_title(239))); // 239 + 17 = 256: fits
        uint256 over = _target(_title(240));
        vm.expectRevert(MasterRegistryV1.InvalidName.selector);
        _deployUni(over);
        _deployZamm(_target(_title(242))); // 242 + 14 = 256: fits
        uint256 overZ = _target(_title(243));
        vm.expectRevert(MasterRegistryV1.InvalidName.selector);
        _deployZamm(overZ);
    }

    function test_I1_duplicateVaultsSameNameBothRegister() public {
        _registerBoth();
        uint256 id = _target("Remilia");
        address a = _deployUni(id);
        address b = _deployUni(id);
        assertTrue(a != b);
        assertEq(registry.getVaultInfo(a).name, registry.getVaultInfo(b).name);
        assertTrue(registry.isVaultRegistered(a) && registry.isVaultRegistered(b));
    }
}
```
