// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title SepoliaRouteQuoter
/// @notice The on-chain best-route quoter for the Sepolia showcase: the address `cfg.zQuoter`
///         carries on this network, which makes `RouteAcquirer._tryBestRoute` a live path here.
///
///         Sepolia has no canonical quoter to point at, and the vendored upstream sources cannot
///         stand in: `lib/zRouter/base/zQuoter.sol` forwards every call to a hardcoded Base-chain
///         address, and all vendored variants pragma above this tree's `solc = "0.8.28"`. The
///         Anvil fork brings its own quoter the same way (`AnvilFixedRouteQuoter`).
///
///         This is a route table, not a price oracle and not a search. It answers ETH -> token with
///         the venue the seed has put depth into, and compares no venues.
///
///         The table is keyed by (acquirer, token): `getQuotes` reads `msg.sender`, which is the
///         `RouteAcquirer` a vault calls through. One row per token serves every vault family on that
///         acquirer, as the canonical quoter's answer does on mainnet: acquiring a token does not
///         depend on the venue a vault LPs into, and each vault floors the result against its own
///         price authority. An acquirer rotated in starts with an empty table.
///
///         `amountOut` is a flag, not a price. `RouteAcquirer` reads it only as a non-zero
///         "route exists" test; the bound the swap executes against is the vault's own
///         oracle-derived floor, which this contract cannot influence.
///
///         An unregistered (acquirer, token) pair is answered with an empty route, which
///         `RouteAcquirer` reads as "no viable route" and degrades to the vault's own fixed
///         leg. Such a vault behaves exactly as with no quoter wired.
contract SepoliaRouteQuoter {
    /// @dev Mirrors the upstream nine-member `zQuoter.AMM` that `RouteAcquirer` decodes against.
    ///      The last four are declared so the ABI this contract presents is the ABI the acquirer
    ///      expects, and so a widening upstream is visible here; they are refused as route sources.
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

    /// @notice One row: the venue an acquirer buys a single token on.
    /// @dev `set` is stored because every other field has a legitimate zero: `UNI_V2` is source 0
    ///      and a ZAMM pool may run `feeOrHook == 0`. Absence routes each vault to its own fixed leg,
    ///      so it must be distinguishable from a zeroed row.
    struct Route {
        AMM source;
        uint256 feeOrHook;
        bool set;
    }

    error NotOperator();
    error InvalidRoute();

    event RouteSet(address indexed acquirer, address indexed token, AMM source, uint256 feeOrHook);
    event RouteCleared(address indexed acquirer, address indexed token);
    event OperatorTransferred(address indexed from, address indexed to);

    /// @notice The only account that may write the table. Starts as the deployer and moves with
    ///         `setOperator`.
    /// @dev Not `immutable`: `MigrateOwnership` leaves no capability on the deployer EOA, so the
    ///      operator must be transferable to governance.
    address public operator;

    /// @notice acquirer -> tokenOut -> the route that acquirer buys that token through.
    mapping(address => mapping(address => Route)) public routeOf;

    constructor(address _operator) {
        operator = _operator;
    }

    /// @notice Register the venue `acquirer` buys `token` through.
    /// @dev Called by the seed once the pool it names has depth. Register the pool the depth went
    ///      into: a venue with no depth points converts at an empty pool, where the vault's oracle
    ///      floor refuses them.
    ///
    ///      `RouteAcquirer` dispatches to `swapV2/V3/V4/VZ` only. The four upstream members this
    ///      contract quotes but cannot execute are refused, since a stored row for one would only
    ///      degrade to the fallback and mislead a reader.
    /// @param feeOrHook The source's second word as `RouteAcquirer` will use it: V3/V4 fee in the
    ///        quoter ABI's BPS units (30 -> the fee-3000 / spacing-60 pool), the full ZAMM `feeOrHook`
    ///        word for `ZAMM`, and unused — so required zero — for the two V2 legs.
    function setRoute(address acquirer, address token, AMM source, uint256 feeOrHook) external {
        if (msg.sender != operator) revert NotOperator();
        if (acquirer == address(0) || token == address(0)) revert InvalidRoute();
        if (uint256(source) > uint256(AMM.UNI_V4)) revert InvalidRoute(); // no typed leg
        // The acquirer casts a V3/V4 fee to `uint24(feeOrHook * 100)` and `uint16(feeOrHook)`;
        // anything wider is refused there as a truncation risk, so refuse it at the source rather
        // than store a route that silently degrades every convert to the fallback.
        if ((source == AMM.UNI_V4 || source == AMM.UNI_V3) && feeOrHook > type(uint16).max) {
            revert InvalidRoute();
        }
        // `swapV2` carries no fee word at all (the factory is chosen by the deadline sentinel), so a
        // fee stored against one would be a number nothing reads.
        if ((source == AMM.UNI_V2 || source == AMM.SUSHI) && feeOrHook != 0) revert InvalidRoute();

        routeOf[acquirer][token] = Route({ source: source, feeOrHook: feeOrHook, set: true });
        emit RouteSet(acquirer, token, source, feeOrHook);
    }

    /// @notice Drop a row, returning every vault on that acquirer to its own fixed-pool leg for that token.
    function clearRoute(address acquirer, address token) external {
        if (msg.sender != operator) revert NotOperator();
        delete routeOf[acquirer][token];
        emit RouteCleared(acquirer, token);
    }

    /// @notice Hand the table's write permission to another account, the governance Timelock at the
    ///         ownership handover.
    /// @dev Single-step, unlike the two-step `SafeOwnableUUPS` handover: the table is rebuildable
    ///      and a missing row degrades to the vault's fixed-pool leg, so a mis-sent operator costs
    ///      at most a quoter redeployed and a new acquirer built on it and rotated in. The zero address is
    ///      refused because it would freeze the table permanently with every existing row live.
    function setOperator(address newOperator) external {
        if (msg.sender != operator) revert NotOperator();
        if (newOperator == address(0)) revert InvalidRoute();
        emit OperatorTransferred(operator, newOperator);
        operator = newOperator;
    }

    /// @notice The `zQuoter.getQuotes` surface `RouteAcquirer` calls.
    /// @dev Native ETH in only (`tokenIn == address(0)`), which is the only shape the acquirer asks.
    ///      `msg.sender` is the acquirer.
    function getQuotes(bool, address tokenIn, address tokenOut, uint256 swapAmount)
        external
        view
        returns (Quote memory best, Quote[] memory quotes)
    {
        Route memory route = routeOf[msg.sender][tokenOut];
        if (!route.set || tokenIn != address(0) || swapAmount == 0) {
            return (best, new Quote[](0));
        }
        best = Quote({ source: route.source, feeBps: route.feeOrHook, amountIn: swapAmount, amountOut: 1 });
        quotes = new Quote[](1);
        quotes[0] = best;
    }
}
