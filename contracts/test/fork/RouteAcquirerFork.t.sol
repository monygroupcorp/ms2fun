// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/console2.sol";
import { ForkTestBase } from "./helpers/ForkTestBase.sol";
import { RouteAcquirer, IVenueQuoter, IBestRouteQuoter } from "src/shared/RouteAcquirer.sol";
import { MainnetAddresses } from "script/MainnetAddresses.sol";
import { DeployMainnet } from "script/DeployMainnet.s.sol";

/**
 * @title RouteAcquirerFork
 * @notice `RouteAcquirer` against the canonical mainnet zRouter and zQuoter, as `DeployMainnet` wires
 *         them. CULT is the case it exists for: the aggregate `getQuotes(ETH -> CULT)` reverts inside
 *         one broken V4 candidate, and the per-venue sweep has to find the deep V3 1% pool on its own.
 *
 * @dev Fork-gated: `ForkTestBase.loadAddresses()` skips without `--fork-url`.
 *      Run: forge test --mp test/fork/RouteAcquirerFork.t.sol --fork-url $MAINNET_RPC_URL -vv
 */
contract RouteAcquirerForkTest is ForkTestBase {
    address constant CULT = 0x0000000000c5dc95539589fbD24BE07c6C14eCa4;
    address constant MS2 = 0x98Ed411B8cf8536657c660Db8aA55D9D4bAAf820;
    address constant SPX6900 = 0xE0f63A424a4439cBE457D80E4f4b51aD25b2c56C;
    address constant MOG = 0xaaeE1A9723aaDB7afA2810263653A34bA2C21C7a;
    address constant ZAMM_TOKEN = 0xE9b1cFEA55BAA219e34301f2F31b9FD0921664ED;
    // The original ZAMM deployment, which zRouter's `swapVZ` reaches by the max-deadline sentinel.
    address constant ZAMM_V0 = 0x00000000000008882D72EfA6cCE4B6a40b24C860;

    uint256 constant DEMO = 0.05 ether;
    // The Uni vault's network tier on mainnet (DeployCore._uniVaultFee/_uniVaultTickSpacing).
    uint24 constant UNI_FEE = 10000;
    int24 constant UNI_TICK = 200;

    RouteAcquirer acquirer;

    function setUp() public {
        loadAddresses();
        require(MainnetAddresses.ZQUOTER.code.length > 0, "canonical zQuoter has no code at this fork block");
        acquirer =
            new RouteAcquirer(MainnetAddresses.ZROUTER, MainnetAddresses.ZQUOTER, new RouteAcquirer.KnownVenue[](0));
        vm.deal(address(this), 10 ether);
    }

    function _aggregateOk(address token, uint256 amount) internal view returns (bool ok) {
        (ok,) = MainnetAddresses.ZQUOTER
            .staticcall(abi.encodeCall(IBestRouteQuoter.getQuotes, (false, address(0), token, amount)));
    }

    function _v3Quote(address token, uint24 fee, uint256 amount) internal view returns (uint256 out) {
        (bool ok, bytes memory r) = MainnetAddresses.ZQUOTER
            .staticcall(abi.encodeCall(IVenueQuoter.quoteV3, (false, address(0), token, fee, amount)));
        if (ok && r.length >= 64) (, out) = abi.decode(r, (uint256, uint256));
    }

    function _bal(address token) internal view returns (uint256) {
        return IERC20Bal(token).balanceOf(address(this));
    }

    /// @notice The CULT defect, closed: the aggregate reverts, the sweep picks V3 1% and delivers
    ///         exactly what that pool quotes, comfortably over a 5% floor taken off the same quote.
    function test_cult_aggregateReverts_sweepBuysThroughV3OnePercent() public {
        assertFalse(_aggregateOk(CULT, DEMO), "precondition: getQuotes(ETH -> CULT) reverts on mainnet");

        uint256 quoted = _v3Quote(CULT, 10000, DEMO);
        assertGt(quoted, 0, "the V3 1% pool quotes on its own");

        // Deltas, not absolutes: forge's deterministic deployment address holds dust on mainnet.
        uint256 acquirerEth = address(acquirer).balance;
        uint256 acquirerCult = IERC20Bal(CULT).balanceOf(address(acquirer));
        uint256 before = _bal(CULT);
        uint256 got = acquirer.acquireV4{ value: DEMO }(CULT, (quoted * 95) / 100, UNI_FEE, UNI_TICK);
        uint256 delta = _bal(CULT) - before;

        assertEq(delta, got, "the router's report is what arrived");
        assertEq(delta, quoted, "delivered exactly the V3 1% quote: that is the pool it swapped through");
        assertEq(address(acquirer).balance, acquirerEth, "no ETH rests in the acquirer");
        assertEq(IERC20Bal(CULT).balanceOf(address(acquirer)), acquirerCult, "no CULT rests in the acquirer");
        console2.log("CULT 0.05 ETH via sweep (V3 1%):", delta);
    }

    /// @notice A second buy right after the first still routes, and the ZAMM-family entry finds the
    ///         same pool (acquiring a token is family-independent; only the fixed leg differs).
    function test_cult_secondBuyAndZammEntry() public {
        acquirer.acquireV4{ value: DEMO }(CULT, 1, UNI_FEE, UNI_TICK);

        uint256 quoted = _v3Quote(CULT, 10000, DEMO);
        uint256 before = _bal(CULT);
        acquirer.acquireVZ{ value: DEMO }(CULT, (quoted * 95) / 100, 30);
        assertEq(_bal(CULT) - before, quoted, "ZAMM entry also takes the V3 1% pool");
    }

    /// @notice ZAMM trades on the original ZAMM deployment, in a 1% pool keyed by its Coins ledger
    ///         entry. The quoter searches ZAMM by the ERC-20 key, so it answers with no route and the
    ///         sweep never runs. Built with `DeployMainnet`'s known venues, the acquirer buys through
    ///         that pool from both vault-family entries: the pool's reserves move by exactly each buy,
    ///         and what arrives is ZAMM's ERC-20 balance, the balance a vault measures.
    function test_zamm_buysThroughItsKnownVenue() public {
        RouteAcquirer wired = new RouteAcquirer(
            MainnetAddresses.ZROUTER, MainnetAddresses.ZQUOTER, new MainnetKnownVenues().knownVenues()
        );
        uint256 restingBefore = address(wired).balance; // deltas: the deployment address may hold dust
        (RouteAcquirer.VenueKind kind, uint256 feeOrHook,, address coin, uint256 coinId) =
            wired.knownVenueOf(ZAMM_TOKEN);
        assertEq(uint256(kind), uint256(RouteAcquirer.VenueKind.ZAMM_V0), "DeployMainnet names the ZAMM V0 pool");

        (bool ok, bytes memory reply) = MainnetAddresses.ZQUOTER
            .staticcall(abi.encodeCall(IBestRouteQuoter.getQuotes, (false, address(0), ZAMM_TOKEN, DEMO)));
        assertTrue(ok && reply.length >= 0xa0, "precondition: the aggregate answers for ZAMM");
        (,,, uint256 aggregateOut) = abi.decode(reply, (uint256, uint256, uint256, uint256));
        assertEq(aggregateOut, 0, "precondition: the aggregate finds no ZAMM route");

        uint256 poolId = uint256(keccak256(abi.encode(uint256(0), coinId, address(0), coin, feeOrHook)));
        (uint112 ethBefore, uint112 zammBefore) = IZammV0Pools(ZAMM_V0).pools(poolId);
        assertGt(ethBefore, 1 ether, "the known pool holds real depth");

        uint256 before = _bal(ZAMM_TOKEN);
        uint256 got = wired.acquireV4{ value: DEMO }(ZAMM_TOKEN, 1, UNI_FEE, UNI_TICK);
        assertGt(got, 0, "the Uni entry bought ZAMM");
        assertEq(_bal(ZAMM_TOKEN) - before, got, "the coin payout is the ERC-20 balance that arrived");
        (uint112 ethAfter, uint112 zammAfter) = IZammV0Pools(ZAMM_V0).pools(poolId);
        assertEq(ethAfter - ethBefore, DEMO, "the ETH went into the known pool");
        assertEq(zammBefore - zammAfter, got, "and the ZAMM came out of it");

        before = _bal(ZAMM_TOKEN);
        got = wired.acquireVZ{ value: DEMO }(ZAMM_TOKEN, 1, 30);
        assertEq(_bal(ZAMM_TOKEN) - before, got, "the ZAMM entry bought ZAMM");
        (uint112 ethAgain,) = IZammV0Pools(ZAMM_V0).pools(poolId);
        assertEq(ethAgain - ethAfter, DEMO, "through the same pool");
        assertEq(address(wired).balance, restingBefore, "no ETH rests in the acquirer");
        console2.log("ZAMM 0.05 ETH via known venue (ZAMM entry, second buy):", got);
    }

    /// @notice Evidence for `QUOTE_GAS`: the gas each of the fourteen sweep candidates spends on a
    ///         0.05 ETH CULT quote, uncapped. Every healthy candidate must fit under the cap, and the
    ///         broken V4 1% candidate must fail within it rather than by consuming it.
    function test_quoteGas_fitsTheCap() public view {
        uint256 cap = acquirer.QUOTE_GAS();
        uint256 dearestHealthy;
        uint256 dearestFailed;
        bytes[14] memory calls;
        string[14] memory names = [
            "V2",
            "SUSHI",
            "ZAMM 1",
            "V3 100",
            "V4 100",
            "ZAMM 5",
            "V3 500",
            "V4 500",
            "ZAMM 30",
            "V3 3000",
            "V4 3000",
            "ZAMM 100",
            "V3 10000",
            "V4 10000"
        ];
        calls[0] = abi.encodeCall(IVenueQuoter.quoteV2, (false, address(0), CULT, DEMO, false));
        calls[1] = abi.encodeCall(IVenueQuoter.quoteV2, (false, address(0), CULT, DEMO, true));
        uint16[4] memory tiers = [uint16(1), 5, 30, 100];
        int24[4] memory spacing = [int24(1), 10, 60, 200];
        for (uint256 i; i < 4; ++i) {
            calls[2 + 3 * i] = abi.encodeCall(IVenueQuoter.quoteZAMM, (false, tiers[i], address(0), CULT, 0, 0, DEMO));
            calls[3 + 3 * i] =
                abi.encodeCall(IVenueQuoter.quoteV3, (false, address(0), CULT, uint24(tiers[i]) * 100, DEMO));
            calls[4 + 3 * i] = abi.encodeCall(
                IVenueQuoter.quoteV4, (false, address(0), CULT, uint24(tiers[i]) * 100, spacing[i], address(0), DEMO)
            );
        }
        for (uint256 i; i < 14; ++i) {
            uint256 g = gasleft();
            (bool ok, bytes memory r) = MainnetAddresses.ZQUOTER.staticcall{ gas: 20_000_000 }(calls[i]);
            uint256 used = g - gasleft();
            uint256 out;
            if (ok && r.length >= 64) (, out) = abi.decode(r, (uint256, uint256));
            console2.log(names[i], ok ? "ok" : "REVERT", used, out);
            if (ok && out > 0) {
                if (used > dearestHealthy) dearestHealthy = used;
            } else if (used > dearestFailed) {
                dearestFailed = used;
            }
        }
        console2.log("dearest healthy / dearest failed / cap", dearestHealthy, dearestFailed, cap);
        assertLt(dearestHealthy, cap, "every healthy CULT candidate quotes inside QUOTE_GAS");
        assertLt(dearestFailed, cap, "the broken candidate fails inside QUOTE_GAS, not by consuming it");
    }

    /// @notice What the acquirer does today for the rest of the launch roster, recorded rather than
    ///         asserted per venue: pool state moves, and a token whose aggregate quote works never
    ///         reaches the sweep. Each must acquire at a 0.05 ETH demo size.
    function test_roster_survey() public {
        address[4] memory tokens = [SPX6900, MOG, MS2, ZAMM_TOKEN];
        string[4] memory names = ["SPX6900", "MOG", "MS2", "ZAMM"];
        for (uint256 i; i < 4; ++i) {
            bool agg = _aggregateOk(tokens[i], DEMO);
            uint256 before = _bal(tokens[i]);
            try acquirer.acquireV4{ value: DEMO }(tokens[i], 1, UNI_FEE, UNI_TICK) returns (uint256) {
                console2.log(
                    names[i],
                    agg ? "aggregate ok, received" : "aggregate REVERTS, sweep received",
                    _bal(tokens[i]) - before
                );
            } catch {
                console2.log(
                    names[i], agg ? "aggregate ok, acquisition REVERTED" : "aggregate REVERTS, acquisition REVERTED"
                );
            }
        }
    }
}

interface IZammV0Pools {
    function pools(uint256 poolId) external view returns (uint112 reserve0, uint112 reserve1);
}

interface IERC20Bal {
    function balanceOf(address) external view returns (uint256);
}

/// @dev `DeployMainnet`'s known venues, exactly as `DeployCore` hands them to the `RouteAcquirer`.
contract MainnetKnownVenues is DeployMainnet {
    function knownVenues() external pure returns (RouteAcquirer.KnownVenue[] memory) {
        return _knownVenues(_mainnetConfig());
    }
}
