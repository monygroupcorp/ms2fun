// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { DeployCore, noKnownVenue } from "./DeployCore.sol";
import { MainnetAddresses } from "./MainnetAddresses.sol";
import { SepoliaSalts } from "./SepoliaSalts.sol";
import { RouteAcquirer } from "../src/shared/RouteAcquirer.sol";

/// @notice Mainnet deployment configuration.
///         Run with: forge script script/DeployMainnet.s.sol --account <keystore> \
///                   --rpc-url mainnet --broadcast --verify
///
///         Every external address this deploys against is stated in `script/MainnetAddresses.sol`,
///         which `DeployAnvil` reads too when it rehearses this deploy on a mainnet fork. What is set
///         here is what mainnet chooses rather than inherits: the salts, the governance Safe, the
///         roster, and the oracle/pool params.
///
///         Salts: one deployer and one salt set serve both chains. CreateX's guarded salt takes no
///         chain id (byte 20 is 0x00), so the same salt under the same deployer yields the same
///         address on every chain, and the CREATE2 proxy that collides is per-chain; a set spent on
///         Sepolia is unspent here. The set in `SepoliaSalts.sol` gives mainnet the addresses Sepolia
///         rehearsed. CreateX reverts `InvalidSalt` for any other sender.
///
///         `hookFeeBips` / `lpFeeRate` (the perpetual swap tithe) ship LIVE at launch, matching
///         Sepolia's rehearsed rate: decided 2026-11-10 by the owner — mainnet launches on 1% fees, not zero,
///         and not deferred to a later `EnableAlignmentTithe` switch-on. The rate is immutable per
///         hook, baked into its init code at graduation, so this is the number every pool graduating
///         from day one keeps for good.
contract DeployMainnet is DeployCore {
    function run() public virtual {
        require(
            msg.sender == SepoliaSalts.DEPLOYER,
            "DeployMainnet: sender is not the deployer the salt set is bound to (see script/SepoliaSalts.sol)"
        );
        vm.startBroadcast();
        deploy(msg.sender, _mainnetConfig());
        vm.stopBroadcast();
    }

    // The curated launch roster: five communities, each already rehearsed on Sepolia under a
    // fixture standing in for the mainnet address below (`SeedSepoliaShared._alignmentRoster`).
    // Both vault families are opened for every target so a creator can align a collection to
    // either venue. `communityPayout` is left unset for all five: each is pinned on the registry
    // after deploy (`AlignmentRegistryV1.setCommunityPayout`), since a real-world payout address
    // is operator input a deploy script cannot derive.
    address internal constant CULT_TOKEN = 0x0000000000c5dc95539589fbD24BE07c6C14eCa4;
    address internal constant MS2_TOKEN = 0x98Ed411B8cf8536657c660Db8aA55D9D4bAAf820;
    address internal constant SPX6900_TOKEN = 0xE0f63A424a4439cBE457D80E4f4b51aD25b2c56C;
    address internal constant MOG_TOKEN = 0xaaeE1A9723aaDB7afA2810263653A34bA2C21C7a;
    address internal constant ZAMM_TOKEN = 0xE9b1cFEA55BAA219e34301f2F31b9FD0921664ED;
    // The reference pools: each target's deepest WETH/token Uniswap V3 pool, whose 30-minute TWAP is
    // the price floor of every Uni and ZAMM vault's swaps (`AlignmentTargetConfig.referencePool`).
    // Measured on mainnet at block 26,572,060, the TWAP against the token's deep venue:
    //   CULT     1%   ~1,105 WETH, the pool `VaultAcquireLegFork` buys through
    //   SPX6900  0.3%    ~29 WETH, within 0.15% of the WETH/SPX V2 pair (~2,451 WETH)
    //   MOG      1%     ~1.2 WETH, within 0.8% of the WETH/MOG V2 pair (~1,164 WETH); the deepest V3 tier
    // ZAMM trades on no V3 pool; its market is a ZAMM pool, and the deploy pins that pool as a kind-1
    // reference from its known venue below (`PinZammReference` re-pins it later, through the Timelock,
    // should ZAMM's market move). MS2 is left unpinned here, and its vaults cannot convert
    // until it is: its market is the hookless V4 CULT/MS2 1% pool, pinned afterwards as a kind-2
    // reference through CULT (`PinLaunchReferences`). MS2's only V3 pool (1%,
    // 0xdC7e9E9808BB28aa4cbef08Fe604C4AB4CfE0402) is empty and sits at the minimum tick. See the runbook,
    // section 7.
    address internal constant CULT_REFERENCE_POOL = 0xC4ce8E63921b8B6cBdB8fCB6Bd64cC701Fb926f2;
    address internal constant SPX6900_REFERENCE_POOL = 0x7C706586679Af2BA6D1A9fC2DA9C6aF59883fdD3;
    address internal constant MOG_REFERENCE_POOL = 0x7832310Cd0de39c4cE0A635F34d9a4B5b47fd434;
    // ZAMM trades against native ETH on the original ZAMM deployment (V0), in the 1% pool keyed by
    // its Coins ledger entry: token1 is the Coins contract and id1 is the token's address, the ledger
    // the ZAMM ERC-20 reads its balances from. The quoter searches ZAMM by the ERC-20 key, so it
    // finds no route and the acquirer is told the pool by name. `RouteAcquirerFork.t.sol` pins it.
    uint256 internal constant ZAMM_V0_FEE_OR_HOOK = 100;

    function _mainnetConfig() internal pure returns (NetworkConfig memory cfg) {
        AlignmentTargetConfig[] memory targets = new AlignmentTargetConfig[](5);
        targets[0] = AlignmentTargetConfig({
            token: CULT_TOKEN,
            symbol: "CULT",
            name: "Remilia",
            description: "Milady Cult Coin, the ecosystem token of Remilia Corporation's Milady Maker community, and the community every collection on this platform descends from. A share of every aligned sale buys CULT and holds it as liquidity.",
            deployUniVault: true,
            deployZAMMVault: true,
            communityPayout: address(0),
            referencePool: CULT_REFERENCE_POOL,
            knownVenue: noKnownVenue()
        });
        targets[1] = AlignmentTargetConfig({
            token: MS2_TOKEN,
            symbol: "MS2",
            name: "MS2",
            description: "MS2 (Miladystation2), StationThisBot's original token, migrated from Solana to Ethereum, and now the shared ecosystem token across the noesis and noema launchpads and their generative AI art studio. A share of every aligned sale buys MS2 and holds it as liquidity.",
            deployUniVault: true,
            deployZAMMVault: true,
            communityPayout: address(0),
            referencePool: address(0),
            knownVenue: noKnownVenue()
        });
        targets[2] = AlignmentTargetConfig({
            token: SPX6900_TOKEN,
            symbol: "SPX",
            name: "SPX6900",
            description: "SPX6900, a cultural memecoin positioned as a satirical challenge to the S&P 500, with no official team and no utility beyond its community. A creator can align a collection to it instead of the platform's own.",
            deployUniVault: true,
            deployZAMMVault: true,
            communityPayout: address(0),
            referencePool: SPX6900_REFERENCE_POOL,
            knownVenue: noKnownVenue()
        });
        targets[3] = AlignmentTargetConfig({
            token: MOG_TOKEN,
            symbol: "MOG",
            name: "Mog Coin",
            description: "Mog Coin, a community-driven memecoin that fair-launched on Uniswap in 2023 around humor and meme culture rather than DeFi utility. A creator can align a collection to it instead of the platform's own.",
            deployUniVault: true,
            deployZAMMVault: true,
            communityPayout: address(0),
            referencePool: MOG_REFERENCE_POOL,
            knownVenue: noKnownVenue()
        });
        targets[4] = AlignmentTargetConfig({
            token: ZAMM_TOKEN,
            symbol: "ZAMM",
            name: "ZAMM",
            description: "ZAMM, a minimalist single-contract Ethereum AMM where one contract handles every pool, trade and token launch, and the venue this platform already routes one of its vault families through.",
            deployUniVault: true,
            deployZAMMVault: true,
            communityPayout: address(0),
            referencePool: address(0),
            knownVenue: RouteAcquirer.Venue({
                kind: RouteAcquirer.VenueKind.ZAMM_V0,
                feeOrHook: ZAMM_V0_FEE_OR_HOOK,
                tickSpacing: 0,
                coin: MainnetAddresses.COINS,
                coinId: uint256(uint160(ZAMM_TOKEN))
            })
        });

        cfg.chainId = 1;
        cfg.weth = MainnetAddresses.WETH;
        cfg.v4PoolManager = MainnetAddresses.V4_POOL_MANAGER;
        cfg.v3Factory = MainnetAddresses.V3_FACTORY;
        cfg.v2Factory = MainnetAddresses.V2_FACTORY;
        cfg.zamm = MainnetAddresses.ZAMM_V1;
        // ZAMM's market is the V0 1% pool keyed by its Coins entry (the target's known venue above), so
        // the deploy pins that pool as its reference price.
        cfg.zammV0 = MainnetAddresses.ZAMM_V0;
        cfg.zammCoins = MainnetAddresses.COINS;
        // The Aave endowment family. A zero stataToken gates the family off entirely (`DeployCore`
        // reads it as "this network has no endowment rail"). `cfg.aaveWeth` is unset: this token's
        // `asset()` is canonical WETH, so the field resolves to `cfg.weth` and `deploy()` asserts the match.
        cfg.aaveStataToken = MainnetAddresses.WETH_STATA_TOKEN;
        cfg.zrouter = MainnetAddresses.ZROUTER;
        cfg.zQuoter = MainnetAddresses.ZQUOTER;
        cfg.safe = 0xBCE7DF8d399F145745C660DecB9ef50CA723d262; // 1-of-1 Safe, sole owner (0x1821BD18CBdD267CE4e389f893dDFe7BEB333aB6)
        cfg.saltMasterRegistry = SepoliaSalts.MASTER_REGISTRY;
        cfg.saltTreasury = SepoliaSalts.TREASURY;
        cfg.saltQueueManager = SepoliaSalts.QUEUE_MANAGER;
        cfg.saltGlobalMsgReg = SepoliaSalts.GLOBAL_MSG_REG;
        cfg.saltAlignmentReg = SepoliaSalts.ALIGNMENT_REG;
        cfg.saltComponentReg = SepoliaSalts.COMPONENT_REG;
        cfg.priceDeviationBps = 500; // 5% — mainnet liquidity is deeper
        cfg.twapSeconds = 1800;
        cfg.zrouterFee = 3000;
        cfg.zrouterTickSpacing = 60;
        // The Uni vaults' tier is 1% / 200, the deepest native-ETH V4 tier for CULT, MS2, SPX6900 and MOG.
        // CULT's ETH 0.3% / 60 pool holds no liquidity and MS2's is not initialised, and a vault on a tier
        // with no liquidity cannot sell its collected token fees, so it reverts every convert after its
        // first. ZAMM holds no in-range V4 liquidity on either tier.
        cfg.uniVaultFee = 10000;
        cfg.uniVaultTickSpacing = 200;
        cfg.zammFeeOrHook = 30; // 0.3%; matches vault feeOrHook() and the Uni launch tier
        cfg.hookFeeBips = 100; // 1% of the ETH leg of every swap, to the pool's alignment vault — live at launch, see header
        cfg.lpFeeRate = 3000; // 0.3%
        cfg.alignmentTargets = targets;
        cfg.jsonOutputPath = "./deployments/mainnet.json";
    }
}
