// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice Best-route quote surface of zQuoter (`getQuotes`), used for its selector; `RouteAcquirer`
/// decodes the reply by hand.
///
/// @dev Note:
/// - `AMM` mirrors mainnet `zQuoter.AMM` in names and order, and MUST NOT be reused on another chain:
///   Base's quoter puts AERO at index 1, where this enum reads SUSHI.
/// - Only the first five members have a typed leg in `RouteAcquirer`; the rest fall back.
interface IBestRouteQuoter {
    enum AMM {
        UNI_V2,
        SUSHI,
        ZAMM,
        UNI_V3,
        UNI_V4,
        CURVE,
        LIDO,
        WETH_WRAP,
        V4_HOOKED
    }

    struct Quote {
        AMM source;
        uint256 feeBps;
        uint256 amountIn;
        uint256 amountOut;
    }

    function getQuotes(bool exactOut, address tokenIn, address tokenOut, uint256 swapAmount)
        external
        view
        returns (Quote memory best, Quote[] memory quotes);
}

/// @notice The typed zRouter legs. Excludes `snwap`/`snwapMulti`, which run arbitrary calldata on an
/// arbitrary executor, a drain surface.
interface IBestRouteRouter {
    function swapV2(
        address to,
        bool exactOut,
        address tokenIn,
        address tokenOut,
        uint256 swapAmount,
        uint256 amountLimit,
        uint256 deadline
    ) external payable returns (uint256 amountIn, uint256 amountOut);

    function swapV3(
        address to,
        bool exactOut,
        uint24 swapFee,
        address tokenIn,
        address tokenOut,
        uint256 swapAmount,
        uint256 amountLimit,
        uint256 deadline
    ) external payable returns (uint256 amountIn, uint256 amountOut);

    function swapV4(
        address to,
        bool exactOut,
        uint24 swapFee,
        int24 tickSpace,
        address tokenIn,
        address tokenOut,
        uint256 swapAmount,
        uint256 amountLimit,
        uint256 deadline
    ) external payable returns (uint256 amountIn, uint256 amountOut);

    function swapVZ(
        address to,
        bool exactOut,
        uint256 feeOrHook,
        address tokenIn,
        address tokenOut,
        uint256 idIn,
        uint256 idOut,
        uint256 swapAmount,
        uint256 amountLimit,
        uint256 deadline
    ) external payable returns (uint256 amountIn, uint256 amountOut);
}

/// @notice The acquisition leg an alignment vault calls to turn ETH into its alignment token.
///
/// @dev Note:
/// - An implementation buys `tokenOut` with ALL of `msg.value` and delivers it to `msg.sender`.
/// - The vault trusts neither the return value nor the implementation: it checks its own token delta
///   against `minOut` and its own ETH balance against the exact spend.
interface IRouteAcquirer {
    /// @dev Buys at least `minOut` of `tokenOut` with `msg.value` for the caller and returns what the router
    /// reports. Fixed fallback: `swapV4` on (`fallbackFee`, `fallbackTickSpacing`), deadline
    /// `type(uint256).max`.
    function acquireV4(address tokenOut, uint256 minOut, uint24 fallbackFee, int24 fallbackTickSpacing)
        external
        payable
        returns (uint256 received);

    /// @dev As {acquireV4}, with fixed fallback `swapVZ` on `fallbackFeeOrHook`, deadline
    /// `block.timestamp + 15 minutes`.
    function acquireVZ(address tokenOut, uint256 minOut, uint256 fallbackFeeOrHook)
        external
        payable
        returns (uint256 received);
}

/// @notice Per-venue quote surface of zQuoter, each returning `(amountIn, amountOut)`. Called only through
/// hand-decoded, gas-capped `staticcall`s.
interface IVenueQuoter {
    function quoteV2(bool exactOut, address tokenIn, address tokenOut, uint256 swapAmount, bool sushi)
        external
        view
        returns (uint256 amountIn, uint256 amountOut);

    function quoteV3(bool exactOut, address tokenIn, address tokenOut, uint24 fee, uint256 swapAmount)
        external
        view
        returns (uint256 amountIn, uint256 amountOut);

    function quoteV4(
        bool exactOut,
        address tokenIn,
        address tokenOut,
        uint24 fee,
        int24 tickSpacing,
        address hooks,
        uint256 swapAmount
    ) external view returns (uint256 amountIn, uint256 amountOut);

    function quoteZAMM(
        bool exactOut,
        uint256 feeOrHook,
        address tokenIn,
        address tokenOut,
        uint256 idIn,
        uint256 idOut,
        uint256 swapAmount
    ) external view returns (uint256 amountIn, uint256 amountOut);
}

/// @title RouteAcquirer
/// @notice ETH -> alignment-token acquisition shared by the alignment vaults: it picks the deepest
/// single-hop pool and buys through the matching typed zRouter leg, sending the tokens to the vault.
///
/// @dev Note:
/// - Ownerless and fixed at construction; the only storage is the known-venue table. It holds no ETH
///   between calls, and a router refund reverts the acquisition. A vault is repointed to a new one.
/// - Route selection, in order:
///   1. `zQuoter.getQuotes`. A mapped best route executes; an unusable reply, or a route short of
///      `minOut` for a token with a known venue, goes to step 2.
///   2. The token's known venue: a native-ETH pool the quoter does not search.
///   3. Only when the aggregate call failed: a sweep of the fourteen single-hop candidates
///      `getQuotes` walks, each gas-capped. The deepest executes if it reaches `minOut`.
///   4. The calling vault's fixed fallback leg.
/// - Only typed legs are dispatched; nothing goes through `snwap`/`snwapMulti`.
/// - `minOut` is the router `amountLimit` on every leg, so a chosen route that cannot meet it reverts.
contract RouteAcquirer is IRouteAcquirer {
    /// @dev Where a known venue's pool lives. `ZAMM` and `ZAMM_V0` are the two ZAMM deployments `swapVZ`
    /// reaches: the current one by a normal deadline, the hookless original by a `type(uint256).max` one.
    enum VenueKind {
        NONE,
        UNI_V4,
        ZAMM,
        ZAMM_V0
    }

    /// @dev A native-ETH pool this acquirer buys a token through when no quoted route applies.
    /// `UNI_V4`: a hookless pool; `feeOrHook` is the LP fee, `tickSpacing` its spacing, `coin`/`coinId` zero.
    /// `ZAMM`/`ZAMM_V0`: `feeOrHook` is the pool's word, `tickSpacing` zero, and `coin`/`coinId` the pool's
    /// token1 key: zero for the token's own ERC-20, or the ERC-6909 contract and id a coin is pooled under.
    struct Venue {
        VenueKind kind;
        uint256 feeOrHook;
        int24 tickSpacing;
        address coin;
        uint256 coinId;
    }

    /// @dev A token and its venue.
    struct KnownVenue {
        address token;
        Venue venue;
    }

    error InvalidAddress();
    error InvalidVenue();

    /// @dev zRouter whose typed legs execute every acquisition.
    address public immutable zRouter;
    /// @dev zQuoter for best-route selection; `address(0)` = the fixed fallback only.
    address public immutable zQuoter;

    /// @dev Gas given to each per-venue quote in the sweep; a candidate that needs more scores zero.
    ///
    /// Note: More than twice the dearest healthy mainnet quote, and bounds the sweep at 14M gas
    /// (`test_quoteGas_fitsTheCap`).
    uint256 public constant QUOTE_GAS = 1_000_000;

    /// @dev token -> its known venue; `kind == NONE` means none.
    mapping(address => Venue) public knownVenueOf;

    /// @dev Stores one venue per token of `knownVenues`; reverts {InvalidVenue} on a duplicate or malformed
    /// one. A V4 pool takes an LP fee in (0, 1_000_000] and a tick spacing in [1, 32767], the bounds
    /// `PoolManager.initialize` accepts; a ZAMM pool takes no tick spacing, and a coin id only with its issuer.
    constructor(address _zRouter, address _zQuoter, KnownVenue[] memory knownVenues) {
        if (_zRouter == address(0)) revert InvalidAddress();
        zRouter = _zRouter;
        zQuoter = _zQuoter;

        for (uint256 i; i < knownVenues.length; ++i) {
            KnownVenue memory k = knownVenues[i];
            Venue memory v = k.venue;
            if (k.token == address(0) || knownVenueOf[k.token].kind != VenueKind.NONE) revert InvalidVenue();
            if (v.kind == VenueKind.UNI_V4) {
                if (
                    v.feeOrHook == 0 || v.feeOrHook > 1_000_000 || v.tickSpacing < 1 || v.tickSpacing > type(int16).max
                        || v.coin != address(0) || v.coinId != 0
                ) revert InvalidVenue();
            } else if (v.kind == VenueKind.ZAMM || v.kind == VenueKind.ZAMM_V0) {
                if (v.tickSpacing != 0 || (v.coin == address(0) && v.coinId != 0)) revert InvalidVenue();
            } else {
                revert InvalidVenue();
            }
            knownVenueOf[k.token] = v;
        }
    }

    /// @inheritdoc IRouteAcquirer
    function acquireV4(address tokenOut, uint256 minOut, uint24 fallbackFee, int24 fallbackTickSpacing)
        external
        payable
        returns (uint256 received)
    {
        (bool ok, uint256 out) = _tryBestRoute(tokenOut, msg.value, minOut);
        if (ok) return out;

        (, received) = IBestRouteRouter(zRouter).swapV4{ value: msg.value }(
            msg.sender,
            false,
            fallbackFee,
            fallbackTickSpacing,
            address(0),
            tokenOut,
            msg.value,
            minOut,
            type(uint256).max
        );
    }

    /// @inheritdoc IRouteAcquirer
    function acquireVZ(address tokenOut, uint256 minOut, uint256 fallbackFeeOrHook)
        external
        payable
        returns (uint256 received)
    {
        (bool ok, uint256 out) = _tryBestRoute(tokenOut, msg.value, minOut);
        if (ok) return out;

        (, received) = IBestRouteRouter(zRouter).swapVZ{ value: msg.value }(
            msg.sender,
            false,
            fallbackFeeOrHook,
            address(0),
            tokenOut,
            0,
            0,
            msg.value,
            minOut,
            block.timestamp + 15 minutes
        );
    }

    /// @dev Steps 1 to 3. Returns `(false, 0)` to send the caller to its fixed fallback.
    ///
    /// Note: A `staticcall` with a hand decode, not `try`, because `try` does not catch a failure to decode
    /// the reply; nothing the quoter returns can revert here. A swap revert, such as a `minOut` breach,
    /// still reverts the acquisition.
    function _tryBestRoute(address tokenOut, uint256 ethAmount, uint256 minOut)
        private
        returns (bool ok, uint256 amountReceived)
    {
        bool aggregateFailed;
        if (zQuoter != address(0)) {
            (bool called, bytes memory reply) = zQuoter.staticcall(
                abi.encodeCall(IBestRouteQuoter.getQuotes, (false, address(0), tokenOut, ethAmount))
            );

            // `(Quote best, Quote[] quotes)`: `best` is the head's first four words and the fifth is the
            // offset to `quotes`, which is never read. Requiring the whole head rejects an empty or
            // truncated reply.
            if (!called || reply.length < 0xa0) {
                aggregateFailed = true;
            } else {
                (uint256 rawSource, uint256 feeBps,, uint256 amountOut) =
                    abi.decode(reply, (uint256, uint256, uint256, uint256));
                // `amountOut == 0` is no route, and an `AMM` member newer than this enum is skipped, not
                // reverted on. A route under the floor yields to a known venue the quoter cannot see;
                // with none, it executes and the floor reverts it.
                if (
                    amountOut != 0 && rawSource <= uint256(type(IBestRouteQuoter.AMM).max)
                        && (amountOut >= minOut || knownVenueOf[tokenOut].kind == VenueKind.NONE)
                ) {
                    (ok, amountReceived) =
                        _dispatch(IBestRouteQuoter.AMM(rawSource), feeBps, tokenOut, ethAmount, minOut);
                    if (ok) return (ok, amountReceived);
                }
            }
        }

        Venue memory known = knownVenueOf[tokenOut];
        if (known.kind != VenueKind.NONE) return (true, _swapKnownVenue(known, tokenOut, ethAmount, minOut));
        if (aggregateFailed) return _sweep(tokenOut, ethAmount, minOut);
        return (false, 0);
    }

    /// @dev Step 3: quotes each candidate `zQuoterBase.getQuotes` walks (Uniswap V2, Sushi, and ZAMM, V3
    /// and hookless V4 at 1/5/30/100 bps) on its own and executes the deepest. A failed quote scores zero.
    function _sweep(address tokenOut, uint256 ethAmount, uint256 minOut)
        private
        returns (bool ok, uint256 amountReceived)
    {
        IBestRouteQuoter.AMM bestSource;
        uint256 bestFeeBps;
        uint256 bestOut;
        uint256 out;

        out = _quote(abi.encodeCall(IVenueQuoter.quoteV2, (false, address(0), tokenOut, ethAmount, false)));
        if (out > bestOut) (bestSource, bestFeeBps, bestOut) = (IBestRouteQuoter.AMM.UNI_V2, 30, out);
        out = _quote(abi.encodeCall(IVenueQuoter.quoteV2, (false, address(0), tokenOut, ethAmount, true)));
        if (out > bestOut) (bestSource, bestFeeBps, bestOut) = (IBestRouteQuoter.AMM.SUSHI, 30, out);

        uint16[4] memory tiers = [uint16(1), 5, 30, 100];
        for (uint256 i; i < 4; ++i) {
            uint256 bps = tiers[i];
            out = _quote(abi.encodeCall(IVenueQuoter.quoteZAMM, (false, bps, address(0), tokenOut, 0, 0, ethAmount)));
            if (out > bestOut) (bestSource, bestFeeBps, bestOut) = (IBestRouteQuoter.AMM.ZAMM, bps, out);
            out = _quote(
                abi.encodeCall(IVenueQuoter.quoteV3, (false, address(0), tokenOut, uint24(bps * 100), ethAmount))
            );
            if (out > bestOut) (bestSource, bestFeeBps, bestOut) = (IBestRouteQuoter.AMM.UNI_V3, bps, out);
            out = _quote(
                abi.encodeCall(
                    IVenueQuoter.quoteV4,
                    (
                        false,
                        address(0),
                        tokenOut,
                        uint24(bps * 100),
                        _spacingFromBps(uint16(bps)),
                        address(0),
                        ethAmount
                    )
                )
            );
            if (out > bestOut) (bestSource, bestFeeBps, bestOut) = (IBestRouteQuoter.AMM.UNI_V4, bps, out);
        }

        // Nothing reaches the floor: the fixed leg gets its chance rather than a doomed swap.
        if (bestOut == 0 || bestOut < minOut) return (false, 0);
        return _dispatch(bestSource, bestFeeBps, tokenOut, ethAmount, minOut);
    }

    /// @dev One gas-capped per-venue quote. Returns the reply's `amountOut`, or 0 for anything else.
    function _quote(bytes memory data) private view returns (uint256 amountOut) {
        (bool called, bytes memory reply) = zQuoter.staticcall{ gas: QUOTE_GAS }(data);
        if (!called || reply.length < 0x40) return 0;
        (, amountOut) = abi.decode(reply, (uint256, uint256));
    }

    /// @dev Executes `source` through its typed zRouter leg with `minOut` as the `amountLimit` and the
    /// tokens sent to `msg.sender`. Returns `(false, 0)` for a source or fee with no safe leg.
    function _dispatch(IBestRouteQuoter.AMM source, uint256 feeBps, address tokenOut, uint256 ethAmount, uint256 minOut)
        private
        returns (bool ok, uint256 amountReceived)
    {
        if (source == IBestRouteQuoter.AMM.UNI_V4) {
            // The two casts below truncate differently above `type(uint16).max`, so a larger fee
            // would pair one pool's fee with another's spacing; the real tiers are far below it.
            if (feeBps > type(uint16).max) return (false, 0);
            // 1/5/30/100 bps -> 100/500/3000/10000 pips
            amountReceived = _swapV4(uint24(feeBps * 100), _spacingFromBps(uint16(feeBps)), tokenOut, ethAmount, minOut);
        } else if (source == IBestRouteQuoter.AMM.ZAMM) {
            (, amountReceived) = IBestRouteRouter(zRouter).swapVZ{ value: ethAmount }(
                msg.sender,
                false,
                feeBps, // ZAMM feeOrHook — a full uint256 (may encode a hook address), NOT a bps
                address(0),
                tokenOut,
                0,
                0,
                ethAmount,
                minOut,
                block.timestamp // != type(uint256).max -> hooked ZAMM (matches the vault's fixed leg)
            );
        } else if (source == IBestRouteQuoter.AMM.UNI_V3) {
            if (feeBps > type(uint16).max) return (false, 0); // see the UNI_V4 note on the cast
            (, amountReceived) = IBestRouteRouter(zRouter).swapV3{ value: ethAmount }(
                msg.sender,
                false,
                uint24(feeBps * 100), // bps -> v3 fee units
                address(0),
                tokenOut,
                ethAmount,
                minOut,
                block.timestamp
            );
        } else if (source == IBestRouteQuoter.AMM.UNI_V2) {
            (, amountReceived) = IBestRouteRouter(zRouter).swapV2{ value: ethAmount }(
                msg.sender,
                false,
                address(0),
                tokenOut,
                ethAmount,
                minOut,
                block.timestamp // normal deadline -> Uniswap V2 factory
            );
        } else if (source == IBestRouteQuoter.AMM.SUSHI) {
            (, amountReceived) = IBestRouteRouter(zRouter).swapV2{ value: ethAmount }(
                msg.sender,
                false,
                address(0),
                tokenOut,
                ethAmount,
                minOut,
                type(uint256).max // sentinel -> SushiSwap factory (zRouter.swapV2 convention)
            );
        } else {
            // CURVE / LIDO / WETH_WRAP / V4_HOOKED: quoted by upstream, no typed leg here.
            return (false, 0);
        }

        return (true, amountReceived);
    }

    /// @dev Swaps through known venue `v`, delivered to `msg.sender`. A ZAMM pool keyed by a coin id pays
    /// out that id, which the vault sees as its ERC-20 balance when the coin shares that ledger.
    function _swapKnownVenue(Venue memory v, address tokenOut, uint256 ethAmount, uint256 minOut)
        private
        returns (uint256 amountReceived)
    {
        if (v.kind == VenueKind.UNI_V4) {
            return _swapV4(uint24(v.feeOrHook), v.tickSpacing, tokenOut, ethAmount, minOut);
        }
        (, amountReceived) = IBestRouteRouter(zRouter).swapVZ{ value: ethAmount }(
            msg.sender,
            false,
            v.feeOrHook,
            address(0),
            v.coin == address(0) ? tokenOut : v.coin,
            0,
            v.coinId,
            ethAmount,
            minOut,
            v.kind == VenueKind.ZAMM_V0 ? type(uint256).max : block.timestamp // sentinel selects ZAMM V0
        );
    }

    /// @dev Hookless V4 swap of `ethAmount` native ETH into `tokenOut`, delivered to `msg.sender`.
    function _swapV4(uint24 fee, int24 tickSpacing, address tokenOut, uint256 ethAmount, uint256 minOut)
        private
        returns (uint256 amountReceived)
    {
        (, amountReceived) = IBestRouteRouter(zRouter).swapV4{ value: ethAmount }(
            msg.sender, false, fee, tickSpacing, address(0), tokenOut, ethAmount, minOut, block.timestamp
        );
    }

    /// @dev Returns the V4 tick spacing `zQuoterBase._spacingFromBps` pairs with `bps` (1/5/30/100 ->
    /// 1/10/60/200), so the executed pool matches the quote.
    function _spacingFromBps(uint16 bps) private pure returns (int24) {
        if (bps == 1) return 1;
        if (bps == 5) return 10;
        if (bps == 30) return 60;
        if (bps == 100) return 200;
        return int24(uint24(bps));
    }
}
