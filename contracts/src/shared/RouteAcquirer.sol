// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice On-chain best-route quote surface (zQuoter.getQuotes). Enum order MUST match the
///         upstream quoter's `AMM` for the source word to mean what we think it means; the names
///         and order here are the nine-member mainnet `zQuoter.AMM`, of which only the first five
///         are single-hop AMM sources `RouteAcquirer` knows how to execute. The other four are quoted
///         but deliberately unmapped, and degrade to the calling vault's fixed-pool fallback — no route is
///         ever dispatched through the generic `snwap`/`snwapMulti` executor (arbitrary-target +
///         arbitrary-calldata = drain surface).
///
///         Mirroring an upstream enum is not enough on its own, so `RouteAcquirer` range-checks the
///         source word before it becomes an `AMM`: upstream ships new immutable versions rather than
///         editing in place, so an unseen member is routine and must not revert an acquisition.
///
///         The declared return type below is the shape documentation and the selector source. It is
///         NOT what the reply is decoded through — `RouteAcquirer` decodes the head by hand.
///
///         THESE NAMES ARE MAINNET'S AND ARE NOT PORTABLE ACROSS CHAINS. Base's quoter is not merely
///         a differently-sized `AMM` — it puts AERO at index 1, where this enum reads SUSHI, so a
///         Base deployment must re-derive the mapping rather than reuse it. The range check keeps an
///         unknown index safe; it cannot keep a *reused* index honest.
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

/// @notice Typed zRouter legs only. Deliberately excludes `snwap`/`snwapMulti`: those send tokens to
///         an arbitrary executor and run arbitrary calldata (LiFi/Transit-class drain surface). The
///         acquirer maps a quoted source to exactly one of these, so it never widens the call surface.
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

/// @notice The acquisition leg an alignment vault calls to turn ETH into its alignment token. A vault
///         holds the address of one of these, and its factory owner can point it at another, so a
///         routing defect is repaired by deploying a new acquirer and rotating, never by new vaults.
///
///         An implementation buys `tokenOut` with ALL of `msg.value` and delivers it to `msg.sender`.
///         The vault does not trust the return value or the implementation: it measures its own token
///         delta against `minOut` and its own ETH balance against the exact spend.
interface IRouteAcquirer {
    /// @notice Uni-family acquisition. Fixed fallback: `swapV4` on (`fallbackFee`,
    ///         `fallbackTickSpacing`) with deadline `type(uint256).max`.
    /// @param tokenOut Alignment token to buy (ETH in is `address(0)`).
    /// @param minOut Oracle-floored minimum token out; enforced as the router `amountLimit`.
    /// @return received Tokens the router reports delivering to `msg.sender`.
    function acquireV4(address tokenOut, uint256 minOut, uint24 fallbackFee, int24 fallbackTickSpacing)
        external
        payable
        returns (uint256 received);

    /// @notice ZAMM-family acquisition. Fixed fallback: `swapVZ` on `fallbackFeeOrHook` with deadline
    ///         `block.timestamp + 15 minutes`.
    function acquireVZ(address tokenOut, uint256 minOut, uint256 fallbackFeeOrHook)
        external
        payable
        returns (uint256 received);
}

/// @notice Per-venue quote surface of the canonical zQuoter. Each returns `(amountIn, amountOut)`.
///         Called only through hand-decoded, gas-capped `staticcall`s; never through these types.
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
/// @notice ETH -> alignment-token acquisition for the alignment vaults, deployed once and shared by
///         both vault families. Picks the deepest single-hop pool and dispatches to the matching
///         TYPED zRouter leg (`swapV2/V3/V4/VZ`), with the tokens sent straight to the calling vault.
/// @dev Ownerless and fixed at construction: no admin, no `receive()`, and the only storage is the
///      known-venue table its constructor writes. It forwards exactly `msg.value` and holds nothing
///      between calls; a router refund of ETH reverts the acquisition rather than resting here. To
///      change behaviour, deploy a new one and rotate the vaults to it.
///
///      Route selection, in order:
///        1. `zQuoter.getQuotes` through a hand-decoded `staticcall`, the source word range-checked
///           before it becomes an `AMM`. A mapped best route executes; anything the reply cannot
///           support (empty route, unmapped or unknown source, oversized fee), or a route short of
///           `minOut` for a token that has a known venue, goes to step 2.
///        2. The token's known venue, if this acquirer was built with one: a native-ETH pool the
///           quoter does not search, on a V4 fee or tick spacing outside its tiers, or on ZAMM under a
///           fee or a coin key it does not try, so neither the aggregate nor the sweep can find it.
///        3. Only when the aggregate call FAILED (reverts, or answers short of a full head): a sweep
///           of the same fourteen single-hop candidates `getQuotes` walks, each in its own
///           `staticcall{gas: QUOTE_GAS}`, so one broken pool cannot take the others down with it.
///           The deepest executes, if it reaches `minOut`; otherwise step 4.
///        4. The calling vault's fixed fallback leg, with the parameters and deadlines it passes.
///
///      TYPED dispatch only. A source with no typed leg is "no usable route"; nothing is ever routed
///      through the generic `snwap`/`snwapMulti` executor (arbitrary target + arbitrary calldata).
///
///      `minOut` is enforced as the router `amountLimit` on every leg, so a chosen route that cannot
///      meet it reverts; a best route is never silently re-routed to the fixed leg. The one
///      exception is a known venue, which a quoted route short of `minOut` yields to.
contract RouteAcquirer is IRouteAcquirer {
    /// @notice Where a known venue's pool lives.
    /// @dev `ZAMM` and `ZAMM_V0` are the two ZAMM deployments zRouter's `swapVZ` reaches: the current
    ///      one by a normal deadline, the original hookless one by the `type(uint256).max` sentinel.
    enum VenueKind {
        NONE,
        UNI_V4,
        ZAMM,
        ZAMM_V0
    }

    /// @notice A native-ETH pool this acquirer buys a token through when no quoted route applies.
    /// @dev `UNI_V4`: a hookless pool; `feeOrHook` is the LP fee and `tickSpacing` its spacing, and
    ///      `coin`/`coinId` are zero. `ZAMM`/`ZAMM_V0`: `feeOrHook` is the pool's word, `tickSpacing`
    ///      is zero, and `coin`/`coinId` are the pool's token1 key: zero for the token's own ERC-20,
    ///      or the ERC-6909 contract and id a coin is pooled under.
    struct Venue {
        VenueKind kind;
        uint256 feeOrHook;
        int24 tickSpacing;
        address coin;
        uint256 coinId;
    }

    /// @notice A token and its venue.
    struct KnownVenue {
        address token;
        Venue venue;
    }

    error InvalidAddress();
    error InvalidVenue();

    /// @notice zRouter whose typed legs execute every acquisition.
    address public immutable zRouter;
    /// @notice zQuoter for best-route selection; `address(0)` = the fixed fallback only.
    address public immutable zQuoter;

    /// @notice Gas given to each per-venue quote in the sweep.
    /// @dev `RouteAcquirerFork.t.sol` (`test_quoteGas_fitsTheCap`) measures every candidate of a
    ///      0.05 ETH ETH->CULT quote against the canonical mainnet zQuoter and requires each healthy
    ///      one to fit under this cap, and the broken V4 1% candidate to fail inside it rather than by
    ///      consuming it. Measured there: the dearest healthy candidate, V3 0.3%, spends about 426k;
    ///      the broken V4 1% candidate reverts after about 17k. The cap leaves the dearest healthy
    ///      quote more than twice its measured cost. A candidate that would need more scores zero.
    ///      Fourteen candidates bound the sweep at 14M gas in the worst case, and the sweep runs only
    ///      when the aggregate has failed.
    uint256 public constant QUOTE_GAS = 1_000_000;

    /// @notice token -> its known venue; `kind == NONE` means none.
    mapping(address => Venue) public knownVenueOf;

    /// @param knownVenues One venue per token. A V4 pool takes an LP fee in (0, 1_000_000] and a tick
    ///        spacing in [1, 32767], the bounds `PoolManager.initialize` accepts. A ZAMM pool takes no
    ///        tick spacing, and a coin id only alongside the contract that issues it.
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
    ///      The aggregate read is a `staticcall` with a hand decode, not `try`/`catch`: a Solidity
    ///      `try` does NOT catch a failure to decode the REPLY, which runs in this frame after the
    ///      callee has returned. The reply is taken as raw bytes and the source word range-checked,
    ///      so nothing the quoter returns can revert here.
    ///
    ///      The typed swap is deliberately outside every guarded region, so a swap revert — notably a
    ///      `received < minOut` breach on the chosen route — propagates and reverts the acquisition.
    function _tryBestRoute(address tokenOut, uint256 ethAmount, uint256 minOut)
        private
        returns (bool ok, uint256 amountReceived)
    {
        bool aggregateFailed;
        if (zQuoter != address(0)) {
            (bool called, bytes memory reply) = zQuoter.staticcall(
                abi.encodeCall(IBestRouteQuoter.getQuotes, (false, address(0), tokenOut, ethAmount))
            );

            // `(Quote best, Quote[] quotes)`: `Quote` is four static words, so `best` is inlined in
            // the head and the fifth word is the offset to `quotes`. Requiring the whole head rejects
            // a reply from an address with no code (empty returndata) and any other truncated answer.
            // `quotes` is deliberately left undecoded — it is never read, and not decoding it is one
            // less surface.
            if (!called || reply.length < 0xa0) {
                aggregateFailed = true;
            } else {
                (uint256 rawSource, uint256 feeBps,, uint256 amountOut) =
                    abi.decode(reply, (uint256, uint256, uint256, uint256));
                // `amountOut == 0` is "no viable route". An unknown member is skipped too: upstream
                // ships new immutable versions rather than editing in place, so an unseen member is
                // routine and must not revert an acquisition.
                // A route under the floor yields to the token's known venue: that pool is one the
                // quoter cannot see, so any shallow pool it can see would otherwise outrank it and
                // revert every buy. With no known venue the route still executes and the floor
                // reverts it, rather than the fixed leg being swapped through silently.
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

    /// @dev Step 2: quote each single-hop candidate on its own and execute the deepest. The candidate
    ///      set is the one `zQuoterBase.getQuotes` walks: Uniswap V2 and Sushi, ZAMM at fee 1/5/30/100,
    ///      V3 at 100/500/3000/10000, and hookless V4 at (100,1)/(500,10)/(3000,60)/(10000,200). Every
    ///      quote fee is expressed back in bps, the unit `_dispatch` takes from the aggregate reply.
    ///      A reverted, out-of-gas or short reply scores zero.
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

    /// @dev Execute `source` through its typed zRouter leg with `minOut` as the `amountLimit` and the
    ///      tokens sent to `msg.sender`. `(false, 0)` for a source or fee there is no safe leg for.
    function _dispatch(IBestRouteQuoter.AMM source, uint256 feeBps, address tokenOut, uint256 ethAmount, uint256 minOut)
        private
        returns (bool ok, uint256 amountReceived)
    {
        if (source == IBestRouteQuoter.AMM.UNI_V4) {
            // Both casts below are lossy above `type(uint16).max`, and they truncate DIFFERENTLY —
            // a fee that overflowed would pick one pool for the swap and a tick spacing derived from
            // another number entirely. Refuse rather than swap through whatever that lands on. The
            // real tiers are 1/5/30/100 bps, so this rejects nothing a working quoter reports.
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

    /// @dev Swap through a known venue, delivered to `msg.sender`. A ZAMM pool keyed by a coin id pays
    ///      out that id; for a coin whose ERC-20 reads its balance from the same ledger, the ERC-20
    ///      balance is what rises, and the vault's token-delta check is made against it.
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

    /// @dev Recover the V4 tick spacing paired with a fee-in-bps by `zQuoterBase` (1/5/30/100 bps ->
    ///      1/10/60/200), mirroring `zQuoterBase._spacingFromBps` so the executed pool matches quote.
    function _spacingFromBps(uint16 bps) private pure returns (int24) {
        if (bps == 1) return 1;
        if (bps == 5) return 10;
        if (bps == 30) return 60;
        if (bps == 100) return 200;
        return int24(uint24(bps));
    }
}
