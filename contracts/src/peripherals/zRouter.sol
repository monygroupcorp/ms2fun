// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Deploy-time binding of every chain-specific address the router routes through.
/// @dev    Any member left at `address(0)` marks that venue as absent on the target network. The
///         corresponding leg then reverts — either through the high-level call's own extcodesize
///         check, or through an explicit `LegUnavailable()` guard where the leg reaches the address
///         with raw assembly that would otherwise succeed against a codeless target.
struct ChainConfig {
    address weth;
    address v4PoolManager;
    address v3Factory;
    bytes32 v3PoolInitCodeHash;
    address v2Factory;
    bytes32 v2PoolInitCodeHash;
    address sushiFactory;
    bytes32 sushiPoolInitCodeHash;
    address zamm;
    address zamm0;
    address steth;
    address wsteth;
    address dai;
    address permit2;
    address nameNft;
}

/// @notice The canonical Ethereum mainnet binding set.
function mainnetChainConfig() pure returns (ChainConfig memory c) {
    c.weth = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    c.v4PoolManager = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    c.v3Factory = 0x1F98431c8aD98523631AE4a59f267346ea31F984;
    c.v3PoolInitCodeHash = 0xe34f199b19b2b4f47f68442619d555527d244f78a3297ea89325f843f87b8b54;
    c.v2Factory = 0x5C69bEe701ef814a2B6a3EDD4B1652CB9cc5aA6f;
    c.v2PoolInitCodeHash = 0x96e8ac4277198ff8b6f785478aa9a39f403cb768dd02cbee326c3e7da348845f;
    c.sushiFactory = 0xC0AEe478e3658e2610c5F7A4A2E1777cE9e4f2Ac;
    c.sushiPoolInitCodeHash = 0xe18a34eb0e04b04f7a0ac29a6e80748dca96319b42c54d679cb821dca90c6303;
    c.zamm = 0x000000000000040470635EB91b7CE4D132D616eD;
    c.zamm0 = 0x00000000000008882D72EfA6cCE4B6a40b24C860;
    c.steth = 0xae7ab96520DE3A18E5e111B5EaAb095312D7fE84;
    c.wsteth = 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0;
    c.dai = 0x6B175474E89094C44Da98b954EedeAC495271d0F;
    c.permit2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    c.nameNft = 0x0000000000696760E15f265e828DB644A0c242EB;
}

/// @dev uniV2 / uniV3 / uniV4 / zAMM
///      multi-amm multi-call router
///      optimized with simple abi.
///      Includes trusted routers,
///      and a Curve AMM swapper,
///      as well as Lido staker,
///      and generic executor.
///
/// @dev Every chain-specific address the router routes through is bound at deploy time through
///      `ChainConfig` and held as an immutable, so one source deploys to any network.
///      `mainnetChainConfig()` carries the canonical mainnet set. A venue that does not exist on the
///      target network is bound to `address(0)`; its leg then reverts instead of routing anywhere.
contract zRouter {
    error BadSwap();
    error Expired();
    error Slippage();
    error InvalidId();
    error Unauthorized();
    error InvalidMsgVal();
    error SwapExactInFail();
    error SwapExactOutFail();
    error ETHTransferFailed();
    error SnwapSlippage(address token, uint256 received, uint256 minimum);

    /// @dev A leg whose chain binding is `address(0)` on this deployment's network.
    error LegUnavailable();

    SafeExecutor public immutable safeExecutor;

    // ** CHAIN BINDINGS (see `ChainConfig`) ────────────────────────────────

    address public immutable WETH;
    address public immutable V4_POOL_MANAGER;
    address public immutable V3_FACTORY;
    bytes32 public immutable V3_POOL_INIT_CODE_HASH;
    address public immutable V2_FACTORY;
    bytes32 public immutable V2_POOL_INIT_CODE_HASH;
    address public immutable SUSHI_FACTORY;
    bytes32 public immutable SUSHI_POOL_INIT_CODE_HASH;
    address public immutable ZAMM;
    address public immutable ZAMM_0;
    address public immutable STETH;
    address public immutable WSTETH;
    address public immutable DAI;
    address public immutable PERMIT2;
    address public immutable NAME_NFT;

    modifier checkDeadline(uint256 deadline) {
        require(block.timestamp <= deadline, Expired());
        _;
    }

    event OwnershipTransferred(address indexed from, address indexed to);

    constructor(ChainConfig memory c, address owner_) payable {
        // WETH is read through low-level calls that ignore a codeless target, so a zero binding would
        // burn ETH rather than revert. It is the one binding this router cannot be deployed without.
        require(c.weth != address(0), LegUnavailable());

        // Ownership is an explicit constructor input, not `tx.origin`, which names whichever EOA
        // broadcast (a relay, multisig executor or bundler) rather than the intended owner.
        require(owner_ != address(0), Unauthorized());

        WETH = c.weth;
        V4_POOL_MANAGER = c.v4PoolManager;
        V3_FACTORY = c.v3Factory;
        V3_POOL_INIT_CODE_HASH = c.v3PoolInitCodeHash;
        V2_FACTORY = c.v2Factory;
        V2_POOL_INIT_CODE_HASH = c.v2PoolInitCodeHash;
        SUSHI_FACTORY = c.sushiFactory;
        SUSHI_POOL_INIT_CODE_HASH = c.sushiPoolInitCodeHash;
        ZAMM = c.zamm;
        ZAMM_0 = c.zamm0;
        STETH = c.steth;
        WSTETH = c.wsteth;
        DAI = c.dai;
        PERMIT2 = c.permit2;
        NAME_NFT = c.nameNft;

        safeExecutor = new SafeExecutor();
        if (c.steth.code.length > 0) safeApprove(c.steth, c.wsteth, type(uint256).max); // lido
        emit OwnershipTransferred(address(0), _owner = owner_);
    }

    function swapV2(
        address to,
        bool exactOut,
        address tokenIn,
        address tokenOut,
        uint256 swapAmount,
        uint256 amountLimit,
        uint256 deadline
    ) public payable checkDeadline(deadline) returns (uint256 amountIn, uint256 amountOut) {
        bool ethIn = tokenIn == address(0);
        bool ethOut = tokenOut == address(0);

        if (ethIn) tokenIn = WETH;
        if (ethOut) tokenOut = WETH;

        bool sushiSwap;
        unchecked {
            if (deadline == type(uint256).max) {
                (sushiSwap, deadline) = (true, block.timestamp + 30 minutes);
            }
        }

        (address pool, bool zeroForOne) = _v2PoolFor(tokenIn, tokenOut, sushiSwap);
        (uint112 r0, uint112 r1,) = IV2Pool(pool).getReserves();
        (uint256 resIn, uint256 resOut) = zeroForOne ? (r0, r1) : (r1, r0);

        unchecked {
            if (exactOut) {
                amountOut = swapAmount; // target
                uint256 n = resIn * amountOut * 1000;
                uint256 d = (resOut - amountOut) * 997;
                amountIn = (n + d - 1) / d; // ceil-div
                require(amountLimit == 0 || amountIn <= amountLimit, Slippage());
            } else {
                if (swapAmount == 0) {
                    amountIn = ethIn ? msg.value : balanceOf(tokenIn);
                    if (amountIn == 0) revert BadSwap();
                } else {
                    amountIn = swapAmount;
                }
                amountOut = (amountIn * 997 * resOut) / (resIn * 1000 + amountIn * 997);
                require(amountLimit == 0 || amountOut >= amountLimit, Slippage());
            }
            if (!_useTransientBalance(pool, tokenIn, 0, amountIn)) {
                if (_useTransientBalance(address(this), tokenIn, 0, amountIn)) {
                    safeTransfer(tokenIn, pool, amountIn);
                } else if (ethIn) {
                    _spendArrivedEth(amountIn);
                    wrapETH(WETH, pool, amountIn);
                    if (to != address(this)) {
                        uint256 change = _uncreditedEth();
                        if (change != 0) _safeTransferETH(msg.sender, change);
                    }
                } else {
                    safeTransferFrom(tokenIn, msg.sender, pool, amountIn);
                }
            }
        }

        if (zeroForOne) {
            IV2Pool(pool).swap(0, amountOut, ethOut ? address(this) : to, "");
        } else {
            IV2Pool(pool).swap(amountOut, 0, ethOut ? address(this) : to, "");
        }

        if (ethOut) {
            unwrapETH(WETH, amountOut);
            _safeTransferETH(to, amountOut);
        } else {
            depositFor(tokenOut, 0, amountOut, to); // marks output target
        }
    }

    function swapV3(
        address to,
        bool exactOut,
        uint24 swapFee,
        address tokenIn,
        address tokenOut,
        uint256 swapAmount,
        uint256 amountLimit,
        uint256 deadline
    ) public payable checkDeadline(deadline) returns (uint256 amountIn, uint256 amountOut) {
        bool ethIn = tokenIn == address(0);
        bool ethOut = tokenOut == address(0);

        if (ethIn) tokenIn = WETH;
        if (ethOut) tokenOut = WETH;

        (address pool, bool zeroForOne) = _v3PoolFor(tokenIn, tokenOut, swapFee);
        uint160 sqrtPriceLimitX96 = zeroForOne ? MIN_SQRT_RATIO_PLUS_ONE : MAX_SQRT_RATIO_MINUS_ONE;

        // The callback's funding and the refund at the end of this leg are measured against what was
        // here first; see {_restingEth}. Drawn before the callback settles, because the callback pays
        // the pool out of the router's ETH balance and would otherwise be inside its own baseline.
        _restingEth();

        unchecked {
            if (!exactOut && swapAmount == 0) {
                swapAmount = ethIn ? msg.value : balanceOf(tokenIn);
                if (swapAmount == 0) revert BadSwap();
            }
            (int256 a0, int256 a1) = IV3Pool(pool)
                .swap(
                    ethOut ? address(this) : to,
                    zeroForOne,
                    exactOut ? -(int256(swapAmount)) : int256(swapAmount),
                    sqrtPriceLimitX96,
                    abi.encodePacked(ethIn, ethOut, msg.sender, tokenIn, tokenOut, to, swapFee)
                );

            if (amountLimit != 0) {
                if (exactOut) require(uint256(zeroForOne ? a0 : a1) <= amountLimit, Slippage());
                else require(uint256(-(zeroForOne ? a1 : a0)) >= amountLimit, Slippage());
            }

            // ── return values ────────────────────────────────
            // ── translate pool deltas to user-facing amounts ─
            (int256 dIn, int256 dOut) = zeroForOne ? (a0, a1) : (a1, a0);
            amountIn = dIn >= 0 ? uint256(dIn) : uint256(-dIn);
            amountOut = dOut <= 0 ? uint256(-dOut) : uint256(dOut);

            // ETH input refund: only this leg's own change, never the resting balance.
            if (ethIn) {
                if ((swapAmount = _uncreditedEth()) != 0 && to != address(this)) {
                    _safeTransferETH(msg.sender, swapAmount);
                }
            }
            // Handle output tracking for chaining (must always run when !ethOut)
            if (!ethOut) {
                depositFor(tokenOut, 0, amountOut, to);
            }
        }
    }

    /// @dev `uniswapV3SwapCallback`.
    fallback() external payable {
        assembly ("memory-safe") {
            if gt(tload(0x00), 0) { revert(0, 0) }
        }
        unchecked {
            int256 amount0Delta;
            int256 amount1Delta;
            bool ethIn;
            bool ethOut;
            address payer;
            address tokenIn;
            address tokenOut;
            address to;
            uint24 swapFee;
            assembly ("memory-safe") {
                amount0Delta := calldataload(0x4)
                amount1Delta := calldataload(0x24)
                ethIn := byte(0, calldataload(0x84))
                ethOut := byte(0, calldataload(add(0x84, 1)))
                payer := shr(96, calldataload(add(0x84, 2)))
                tokenIn := shr(96, calldataload(add(0x84, 22)))
                tokenOut := shr(96, calldataload(add(0x84, 42)))
                to := shr(96, calldataload(add(0x84, 62)))
                swapFee := and(shr(232, calldataload(add(0x84, 82))), 0xFFFFFF)
            }
            require(amount0Delta != 0 || amount1Delta != 0, BadSwap());
            (address pool, bool zeroForOne) = _v3PoolFor(tokenIn, tokenOut, swapFee);
            require(msg.sender == pool, Unauthorized());
            uint256 amountRequired = uint256(zeroForOne ? amount0Delta : amount1Delta);

            if (_useTransientBalance(address(this), tokenIn, 0, amountRequired)) {
                safeTransfer(tokenIn, pool, amountRequired);
            } else if (ethIn) {
                _spendArrivedEth(amountRequired);
                wrapETH(WETH, pool, amountRequired);
            } else {
                safeTransferFrom(tokenIn, payer, pool, amountRequired);
            }
            if (ethOut) {
                uint256 amountOut = uint256(-(zeroForOne ? amount1Delta : amount0Delta));
                unwrapETH(WETH, amountOut);
                _safeTransferETH(to, amountOut);
            }
        }
    }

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
    ) public payable checkDeadline(deadline) returns (uint256 amountIn, uint256 amountOut) {
        if (!exactOut && swapAmount == 0) {
            swapAmount = tokenIn == address(0) ? msg.value : balanceOf(tokenIn);
            if (swapAmount == 0) revert BadSwap();
        }
        // The input is funded and the refund made inside the callback, where `msg.sender` is the
        // PoolManager and `msg.value` is zero, so the baseline is drawn here; see {_restingEth}.
        _restingEth();
        (amountIn, amountOut) = abi.decode(
            IV4PoolManager(V4_POOL_MANAGER)
                .unlock(
                    abi.encode(msg.sender, to, exactOut, swapFee, tickSpace, tokenIn, tokenOut, swapAmount, amountLimit)
                ),
            (uint256, uint256)
        );
        depositFor(tokenOut, 0, amountOut, to); // marks output target
    }

    /// @dev Handle V4 PoolManager swap callback - hookless default.
    function unlockCallback(bytes calldata callbackData) public payable returns (bytes memory result) {
        require(msg.sender == V4_POOL_MANAGER, Unauthorized());

        assembly ("memory-safe") {
            if gt(tload(0x00), 0) { revert(0, 0) }
        }

        (
            address payer,
            address to,
            bool exactOut,
            uint24 swapFee,
            int24 tickSpace,
            address tokenIn,
            address tokenOut,
            uint256 swapAmount,
            uint256 amountLimit
        ) = abi.decode(callbackData, (address, address, bool, uint24, int24, address, address, uint256, uint256));

        bool zeroForOne = tokenIn < tokenOut;
        bool ethIn = tokenIn == address(0);

        V4PoolKey memory key = V4PoolKey(
            zeroForOne ? tokenIn : tokenOut, zeroForOne ? tokenOut : tokenIn, swapFee, tickSpace, address(0)
        );

        unchecked {
            int256 delta = _swap(swapAmount, key, zeroForOne, exactOut);
            uint256 takeAmount = zeroForOne
                ? (!exactOut ? uint256(uint128(delta.amount1())) : uint256(uint128(-delta.amount0())))
                : (!exactOut ? uint256(uint128(delta.amount0())) : uint256(uint128(-delta.amount1())));

            IV4PoolManager(msg.sender).sync(tokenIn);
            uint256 amountIn = !exactOut ? swapAmount : takeAmount;

            if (ethIn) {
                _spendArrivedEth(amountIn);
            } else if (_useTransientBalance(address(this), tokenIn, 0, amountIn)) {
                safeTransfer(
                    tokenIn,
                    msg.sender, // V4_POOL_MANAGER
                    amountIn
                );
            } else {
                safeTransferFrom(
                    tokenIn,
                    payer,
                    msg.sender, // V4_POOL_MANAGER
                    amountIn
                );
            }

            uint256 amountOut = !exactOut ? takeAmount : swapAmount;
            if (amountLimit != 0 && (exactOut ? takeAmount > amountLimit : amountOut < amountLimit)) {
                revert Slippage();
            }

            IV4PoolManager(msg.sender).settle{ value: ethIn ? (exactOut ? takeAmount : swapAmount) : 0 }();
            IV4PoolManager(msg.sender).take(tokenOut, to, amountOut);

            result = abi.encode(amountIn, amountOut);

            if (ethIn) {
                // This leg's change, not the router's resting balance; `payer` is whoever called `swapV4`.
                uint256 ethRefund = _uncreditedEth();
                if (ethRefund != 0 && to != address(this)) {
                    _safeTransferETH(payer, ethRefund);
                }
            }
        }
    }

    function _swap(uint256 swapAmount, V4PoolKey memory key, bool zeroForOne, bool exactOut)
        internal
        returns (int256 delta)
    {
        unchecked {
            delta = IV4PoolManager(msg.sender)
                .swap(
                    key,
                    V4SwapParams(
                        zeroForOne,
                        exactOut ? int256(swapAmount) : -int256(swapAmount),
                        zeroForOne ? MIN_SQRT_RATIO_PLUS_ONE : MAX_SQRT_RATIO_MINUS_ONE
                    ),
                    ""
                );
        }
    }

    /// @dev Pull in full and refund excess against zAMM.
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
    ) public payable checkDeadline(deadline) returns (uint256 amountIn, uint256 amountOut) {
        (address token0, address token1, bool zeroForOne) = _sortTokens(tokenIn, tokenOut);
        (uint256 id0, uint256 id1) = tokenIn == token0 ? (idIn, idOut) : (idOut, idIn);
        PoolKey memory key = PoolKey(id0, id1, token0, token1, feeOrHook);

        bool ethIn = tokenIn == address(0);
        if (!exactOut && swapAmount == 0) {
            if (ethIn) {
                swapAmount = msg.value;
            } else if (idIn == 0) {
                swapAmount = balanceOf(tokenIn);
            } else {
                swapAmount = IERC6909(tokenIn).balanceOf(address(this), idIn);
            }
            if (swapAmount == 0) revert BadSwap();
        }
        if (ethIn) {
            _spendArrivedEth(!exactOut ? swapAmount : amountLimit);
        } else if (!_useTransientBalance(address(this), tokenIn, idIn, !exactOut ? swapAmount : amountLimit)) {
            if (idIn == 0) {
                safeTransferFrom(tokenIn, msg.sender, address(this), !exactOut ? swapAmount : amountLimit);
            } else {
                IERC6909(tokenIn).transferFrom(msg.sender, address(this), idIn, !exactOut ? swapAmount : amountLimit);
            }
        }

        address dst = deadline != type(uint256).max ? ZAMM : ZAMM_0; // support hookless zAMM
        // The venue is reached with a low-level `call`, which succeeds against a codeless address:
        // guard explicitly so an unbound zAMM on this network reverts here rather than downstream.
        require(dst != address(0), LegUnavailable());
        unchecked {
            if (dst == ZAMM_0) {
                key.feeOrHook = uint256(uint96(key.feeOrHook));
                deadline = block.timestamp + 30 minutes;
            }
        }

        uint256 swapResult;
        if (!exactOut) {
            bytes4 sel = (dst == ZAMM) ? bytes4(0x3c5eec50) : bytes4(0x7466fde7);
            bytes memory callData = abi.encodeWithSelector(sel, key, swapAmount, amountLimit, zeroForOne, to, deadline);
            (bool ok, bytes memory ret) = dst.call{ value: ethIn ? swapAmount : 0 }(callData);
            require(ok, SwapExactInFail());
            swapResult = abi.decode(ret, (uint256));
        } else {
            bytes4 sel = (dst == ZAMM) ? bytes4(0x38c3f8db) : bytes4(0xd4ff3f0e);
            bytes memory callData = abi.encodeWithSelector(sel, key, swapAmount, amountLimit, zeroForOne, to, deadline);
            (bool ok, bytes memory ret) = dst.call{ value: ethIn ? amountLimit : 0 }(callData);
            require(ok, SwapExactOutFail());
            swapResult = abi.decode(ret, (uint256));
        }

        // ── return values ────────────────────────────────
        (amountIn, amountOut) = exactOut ? (swapResult, swapAmount) : (swapAmount, swapResult);

        if (exactOut && to != address(this)) {
            // The leg's own change, from the leg's own arithmetic: an exact-out hop takes `amountLimit`
            // in and the venue consumes `amountIn`, so `amountLimit - amountIn` is owed back however the
            // input arrived (`msg.value`, a `transferFrom`, or a credit staged earlier in a multicall).
            // A balance read could hand back the router's resting balance as "change"; arithmetic cannot
            // reach past what the hop took in.
            uint256 refund;
            unchecked {
                refund = amountLimit > amountIn ? amountLimit - amountIn : 0;
            }
            if (ethIn) {
                if (refund != 0) _safeTransferETH(msg.sender, refund);
            } else if (idIn == 0) {
                if (refund != 0) safeTransfer(tokenIn, msg.sender, refund);
            } else {
                if (refund != 0) IERC6909(tokenIn).transfer(msg.sender, idIn, refund);
            }
        } else {
            depositFor(tokenOut, idOut, amountOut, to); // marks output target
        }
    }

    function swapCurve(
        address to,
        bool exactOut,
        address[11] calldata route,
        uint256[4][5] calldata swapParams, // [i, j, swap_type, pool_type]
        address[5] calldata basePools, // for meta pools (only used by type=2 get_dx)
        uint256 swapAmount,
        uint256 amountLimit,
        uint256 deadline
    ) public payable checkDeadline(deadline) returns (uint256 amountIn, uint256 amountOut) {
        // ---- resolve last hop & output token ----
        address inputToken = route[0];
        address outputToken;
        uint256 lastIdx;
        unchecked {
            for (uint256 i; i < 5; ++i) {
                address pool = route[i * 2 + 1];
                if (pool == address(0)) break;
                outputToken = route[(i + 1) * 2];
                lastIdx = i;
            }
        }
        bool ethIn = _isETH(inputToken);
        // Baselines for the leftover-input refund at the bottom: what was here before this leg pulled
        // or wrapped anything. Both sides are needed on the ETH path, because the pre-fund below wraps
        // the input and the route can hand dust back as either.
        _restingEth();
        uint256 restingIn = ethIn ? balanceOf(WETH) : balanceOf(inputToken);

        // ---- compute working amount ----
        uint256 amount = swapAmount;
        if (exactOut) {
            // backward pass: Curve-style get_dx to find required input:
            unchecked {
                for (uint256 k = lastIdx + 1; k != 0;) {
                    uint256 i = --k;
                    address pool = route[i * 2 + 1];
                    uint256[4] memory p = swapParams[i]; // [i, j, swap_type, pool_type]
                    uint256 st = p[2];
                    uint256 pt = p[3];

                    // Every Curve quote below rounds DOWN, so the input it names buys one wei less than
                    // the leg asked for and the forward pass would revert Slippage(). The `+ 1` is the
                    // rounding buffer that keeps an exact-out route executable.
                    if (st == 8) {
                        // ETH<->WETH is 1:1
                    } else if (st == 1) {
                        if (pt == 10) {
                            int128 pi = int128(int256(p[0]));
                            int128 pj = int128(int256(p[1]));
                            amount = IStableNgPool(pool).get_dx(pi, pj, amount) + 1;
                        } else {
                            amount = ICryptoNgPool(pool).get_dx(p[0], p[1], amount) + 1;
                        }
                    } else if (st == 2) {
                        int128 pi = int128(int256(p[0]));
                        int128 pj = int128(int256(p[1]));
                        if (pi > 0 && pj > 0) {
                            amount = IStableNgPool(basePools[i]).get_dx(pi - 1, pj - 1, amount) + 1;
                        } else {
                            amount = IStableNgMetaPool(pool).get_dx_underlying(pi, pj, amount) + 1;
                        }
                    } else if (st == 4) {
                        // inverse of add_liquidity (approx):
                        amount =
                            ((pt == 10)
                                        ? IStableNgPool(pool).calc_withdraw_one_coin(amount, int128(int256(p[0])))
                                        : ICryptoNgPool(pool).calc_withdraw_one_coin(amount, p[0])) + 1;
                    } else if (st == 6) {
                        if (pt == 10) {
                            uint256[8] memory a;
                            a[p[1]] = amount;
                            amount = IStableNgPool(pool).calc_token_amount(a, false) + 1;
                        } else if (pt == 20) {
                            uint256[2] memory a2;
                            a2[p[1]] = amount;
                            amount = ITwoCryptoNgPool(pool).calc_token_amount(a2, false) + 1;
                        } else if (pt == 30) {
                            uint256[3] memory a3;
                            a3[p[1]] = amount;
                            amount = ITriCryptoNgPool(pool).calc_token_amount(a3, false) + 1;
                        } else {
                            revert BadSwap();
                        }
                    } else {
                        revert BadSwap();
                    }
                }
            }
            amountIn = amount;
            if (amountLimit != 0 && amountIn > amountLimit) revert Slippage();
        } else {
            // exact-in flow:
            if (swapAmount == 0) {
                amountIn = ethIn ? msg.value : balanceOf(inputToken);
                if (amountIn == 0) revert BadSwap();
            } else {
                amountIn = swapAmount;
                if (ethIn && msg.value != amountIn) revert InvalidMsgVal();
            }
        }

        // ---- pre-fund router (Curve pools pull via transferFrom(router)) ----
        address firstToken = ethIn ? WETH : inputToken;

        {
            uint256 need = amountIn;
            if (!_useTransientBalance(address(this), firstToken, 0, need)) {
                if (ethIn) {
                    if (msg.value < need) revert InvalidMsgVal();
                    _wrapArrived(need); // wrap exactly what we need as WETH
                } else {
                    safeTransferFrom(firstToken, msg.sender, address(this), need);
                }
            }
        }

        // The router's credit of the output before the route runs: a pool is whatever address the
        // route names, and one that re-enters `deposit` credits its own payment, which the chaining
        // credit below must not count again.
        uint256 outputCredit = _transientBalance(_isETH(outputToken) ? address(0) : outputToken, 0);

        // ---- execute the route (forward pass) ----
        address curIn = inputToken;
        amount = amountIn; // start with dx

        unchecked {
            for (uint256 i; i <= lastIdx; ++i) {
                address pool = route[i * 2 + 1];
                address nextToken = route[(i + 1) * 2];
                uint256[4] memory p = swapParams[i]; // [i, j, swap_type, pool_type]
                uint256 st = p[2];
                uint256 pt = p[3];

                if (st == 8) {
                    if (_isETH(curIn) && nextToken == WETH) {
                        // if first hop, we already wrapped in pre-fund; otherwise wrap what we just got:
                        if (i != 0) {
                            if (address(this).balance < amount) revert BadSwap();
                            _wrapArrived(amount);
                        }
                        curIn = WETH;
                    } else if (curIn == WETH && _isETH(nextToken)) {
                        unwrapETH(WETH, amount);
                        curIn = address(0); // normalize to 0x00 internally
                    } else {
                        revert BadSwap();
                    }
                    continue;
                }

                // The pool is whatever address the route names, so it is approved for this hop's input
                // and no more, and the approval is cleared after the hop: a standing allowance would let
                // that address pull every later balance of the token resting here.
                address inToken = _isETH(curIn) ? WETH : curIn;
                if (allowance(inToken, address(this), pool) != 0) safeApprove(inToken, pool, 0);
                safeApprove(inToken, pool, amount);

                // track output balance before hop
                uint256 outBalBefore = _isETH(nextToken) ? address(this).balance : balanceOf(nextToken);

                // perform hop:
                if (st == 1) {
                    if (pt == 10) {
                        IStableNgPool(pool).exchange(int128(int256(p[0])), int128(int256(p[1])), amount, 0);
                    } else {
                        ICryptoNgPool(pool).exchange(p[0], p[1], amount, 0);
                    }
                } else if (st == 2) {
                    IStableNgMetaPool(pool).exchange_underlying(int128(int256(p[0])), int128(int256(p[1])), amount, 0);
                } else if (st == 4) {
                    if (pt == 10) {
                        uint256[8] memory a;
                        a[p[0]] = amount;
                        IStableNgPool(pool).add_liquidity(a, 0);
                    } else if (pt == 20) {
                        uint256[2] memory a2;
                        a2[p[0]] = amount;
                        ITwoCryptoNgPool(pool).add_liquidity(a2, 0);
                    } else if (pt == 30) {
                        uint256[3] memory a3;
                        a3[p[0]] = amount;
                        ITriCryptoNgPool(pool).add_liquidity(a3, 0);
                    } else {
                        revert BadSwap();
                    }
                } else if (st == 6) {
                    if (pt == 10) {
                        IStableNgPool(pool).remove_liquidity_one_coin(amount, int128(int256(p[1])), 0);
                    } else {
                        ICryptoNgPool(pool).remove_liquidity_one_coin(amount, p[1], 0);
                    }
                } else {
                    revert BadSwap();
                }

                if (allowance(inToken, address(this), pool) != 0) safeApprove(inToken, pool, 0);

                // compute output of hop:
                uint256 outBalAfter = _isETH(nextToken) ? address(this).balance : balanceOf(nextToken);
                if (outBalAfter <= outBalBefore) revert BadSwap();
                amount = outBalAfter - outBalBefore; // next hop input
                curIn = nextToken;
            }
        }

        // ---- finalize & slippage ----
        if (!exactOut) {
            amountOut = amount;
            if (amountLimit != 0 && amountOut < amountLimit) revert Slippage();
        } else {
            // actual produced amount is `amount`; must be >= desired swapAmount:
            if (amount < swapAmount) revert Slippage();
            amountOut = swapAmount; // user-facing target
        }

        // ---- deliver final output to `to` and refund surplus output (exactOut) ----
        if (!exactOut) {
            // deliver full amount for exact-in:
            if (to == address(this)) {
                _creditArrival(_isETH(outputToken) ? address(0) : outputToken, amount, outputCredit); // chaining
            } else if (_isETH(outputToken)) {
                _safeTransferETH(to, amount);
            } else {
                safeTransfer(outputToken, to, amount);
            }
        } else {
            // send only swapAmount to `to`; refund surplus to msg.sender:
            uint256 surplus = amount - swapAmount;
            if (_isETH(outputToken)) {
                // pay receiver
                if (to == address(this)) _creditArrival(address(0), swapAmount, outputCredit);
                else _safeTransferETH(to, swapAmount);
                // refund any extra output
                if (surplus != 0) _safeTransferETH(msg.sender, surplus);
            } else {
                if (to == address(this)) {
                    // chaining: only mark the requested target amount
                    _creditArrival(outputToken, swapAmount, outputCredit);
                } else {
                    safeTransfer(outputToken, to, swapAmount);
                }
                if (surplus != 0) safeTransfer(outputToken, msg.sender, surplus);
            }
        }

        // ---- leftover input refund (exactOut only, not chaining) ----
        if (exactOut && to != address(this)) {
            // This leg's change over the baseline taken at the top; the resting balance is not the
            // caller's to be given back.
            if (ethIn) {
                // refund any ETH dust first:
                uint256 e = _uncreditedEth();
                if (e != 0) _safeTransferETH(msg.sender, e);

                // refund any *WETH* dust created by positive slippage:
                uint256 w = _changeOver(restingIn, WETH);
                if (w != 0) {
                    unwrapETH(WETH, w);
                    _safeTransferETH(msg.sender, w);
                }
            } else {
                // non-ETH inputs already use `firstToken`:
                uint256 refund = _changeOver(restingIn, firstToken);
                if (refund != 0) safeTransfer(firstToken, msg.sender, refund);
            }
        }
    }

    function _isETH(address a) internal pure returns (bool r) {
        assembly { r := or(iszero(a), eq(a, CURVE_ETH)) }
    }

    /// @dev To be called for zAMM following deposit() or other swaps in sequence.
    function addLiquidity(
        PoolKey calldata poolKey,
        uint256 amount0Desired,
        uint256 amount1Desired,
        uint256 amount0Min,
        uint256 amount1Min,
        address to,
        uint256 deadline
    ) public payable returns (uint256 amount0, uint256 amount1, uint256 liquidity) {
        bool ethIn = (poolKey.token0 == address(0));
        // The ETH side is paid out of the router's balance, so it must be ETH this transaction brought:
        // unspent `msg.value` or the router's ETH credit, never what an earlier transaction left here.
        uint256 before;
        if (ethIn) {
            _spendArrivedEth(amount0Desired);
            before = address(this).balance;
        }
        // zAMM pulls each token side from the router under its standing allowance, so a side left
        // unfunded would be paid out of whatever an earlier transaction left resting here.
        uint256 held0 = ethIn ? 0 : _fundLiquiditySide(poolKey.token0, poolKey.id0, amount0Desired);
        uint256 held1 = _fundLiquiditySide(poolKey.token1, poolKey.id1, amount1Desired);
        (amount0, amount1, liquidity) = IZAMM(ZAMM).addLiquidity{ value: ethIn ? amount0Desired : 0 }(
            poolKey, amount0Desired, amount1Desired, amount0Min, amount1Min, to, deadline
        );
        // zAMM refunds what the pool did not take; it is still this transaction's, so credit it back.
        if (ethIn) {
            unchecked {
                uint256 refund = address(this).balance + amount0Desired - before;
                if (refund != 0) depositFor(address(0), 0, refund, address(this));
            }
        } else {
            _refundLiquiditySide(poolKey.token0, poolKey.id0, amount0Desired, held0);
        }
        _refundLiquiditySide(poolKey.token1, poolKey.id1, amount1Desired, held1);
    }

    /// @dev Put `amount` of a token side in the router for zAMM to pull: spent from the router's credit
    ///      of it when this transaction staged one, otherwise pulled from the caller. Returns the
    ///      router's balance of the side once funded, the line the refund is measured from.
    function _fundLiquiditySide(address token, uint256 id, uint256 amount) internal returns (uint256) {
        if (!_useTransientBalance(address(this), token, id, amount)) {
            if (id == 0) safeTransferFrom(token, msg.sender, address(this), amount);
            else IERC6909(token).transferFrom(msg.sender, address(this), id, amount);
        }
        return id == 0 ? balanceOf(token) : IERC6909(token).balanceOf(address(this), id);
    }

    /// @dev Hand back the part of a funded side zAMM did not take. The pool takes what its ratio
    ///      uses, never more than was funded; a pull past that would reach the resting balance.
    function _refundLiquiditySide(address token, uint256 id, uint256 funded, uint256 held) internal {
        uint256 left = id == 0 ? balanceOf(token) : IERC6909(token).balanceOf(address(this), id);
        require(held - left <= funded, Unauthorized());
        unchecked {
            uint256 refund = funded - (held - left);
            if (refund == 0) return;
            if (id == 0) safeTransfer(token, msg.sender, refund);
            else IERC6909(token).transfer(msg.sender, id, refund);
        }
    }

    function ensureAllowance(address token, bool is6909, address to) public payable onlyOwner {
        if (is6909) IERC6909(token).setOperator(to, true);
        else safeApprove(token, to, type(uint256).max);
    }

    // ** PERMIT HELPERS

    function permit(address token, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s) public payable {
        IERC2612(token).permit(msg.sender, address(this), value, deadline, v, r, s);
    }

    function permitDAI(uint256 nonce, uint256 expiry, uint8 v, bytes32 r, bytes32 s) public payable {
        IDAIPermit(DAI).permit(msg.sender, address(this), nonce, expiry, true, v, r, s);
    }

    function permit2TransferFrom(
        address token,
        uint256 amount,
        uint256 nonce,
        uint256 deadline,
        bytes calldata signature
    ) public payable {
        IPermit2(PERMIT2)
            .permitTransferFrom(
                IPermit2.PermitTransferFrom({
                    permitted: IPermit2.TokenPermissions({ token: token, amount: amount }),
                    nonce: nonce,
                    deadline: deadline
                }),
                IPermit2.SignatureTransferDetails({ to: address(this), requestedAmount: amount }),
                msg.sender,
                signature
            );
        depositFor(token, 0, amount, address(this));
    }

    function permit2BatchTransferFrom(
        IPermit2.TokenPermissions[] calldata permitted,
        uint256 nonce,
        uint256 deadline,
        bytes calldata signature
    ) public payable {
        uint256 len = permitted.length;
        IPermit2.SignatureTransferDetails[] memory details = new IPermit2.SignatureTransferDetails[](len);

        for (uint256 i; i != len; ++i) {
            details[i] = IPermit2.SignatureTransferDetails({ to: address(this), requestedAmount: permitted[i].amount });
        }

        IPermit2(PERMIT2)
            .permitBatchTransferFrom(
                IPermit2.PermitBatchTransferFrom({ permitted: permitted, nonce: nonce, deadline: deadline }),
                details,
                msg.sender,
                signature
            );

        for (uint256 i; i != len; ++i) {
            depositFor(permitted[i].token, 0, permitted[i].amount, address(this));
        }
    }

    // ** MULTISWAP HELPER

    function multicall(bytes[] calldata data) public payable returns (bytes[] memory results) {
        // Ahead of the loop: the sub-calls are `delegatecall`s that each see the original `msg.value`,
        // so the resting-ETH line is drawn while the balance still holds all of it.
        _restingEth();
        results = new bytes[](data.length);
        for (uint256 i; i != data.length; ++i) {
            (bool ok, bytes memory result) = address(this).delegatecall(data[i]);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(result, 0x20), mload(result))
                }
            }
            results[i] = result;
        }
    }

    // ** TRANSIENT STORAGE

    function deposit(address token, uint256 id, uint256 amount) public payable {
        // A native deposit must be paid for, or the `msg.value == 0` path would credit an `amount` of
        // ETH nobody sent, spendable out of the router's own balance. A zero-value, zero-amount native
        // call is legal and credits nothing, which the multicall no-op shapes rely on.
        if (token == address(0)) require(msg.value == amount, InvalidMsgVal());
        // Drawn before the WETH branch below wraps anything, so the baseline still holds all of
        // `msg.value`; see {_requireEthBacked} at the end.
        uint256 restingEth = msg.value != 0 ? _restingEth() : 0;
        if (msg.value != 0) {
            require(id == 0, InvalidId());
            if (token == WETH) {
                require(msg.value == amount, InvalidMsgVal());
                _safeTransferETH(WETH, amount); // wrap to WETH
            } else {
                require(msg.value == (token == address(0) ? amount : 0), InvalidMsgVal());
            }
        }
        if (token != address(0) && msg.value == 0) {
            if (id == 0) safeTransferFrom(token, msg.sender, address(this), amount);
            else IERC6909(token).transferFrom(msg.sender, address(this), id, amount);
        }
        depositFor(token, id, amount, address(this)); // transient storage tracker
        // Inside a `multicall` every leg sees the same `msg.value`, so a second paid deposit would
        // credit (or, for WETH, wrap) the same wei again out of what an earlier transaction left here.
        if (msg.value != 0) _requireEthBacked(restingEth);
    }

    /// @dev Transient slot holding this transaction's resting-ETH baseline, stored offset by one so a
    ///      genuine baseline of zero is still distinguishable from "nothing recorded yet".
    ///      `keccak256("zRouter.restingEth.v1") - 1`, so it cannot land on slot 0 (the reentrancy flag)
    ///      nor on a `_useTransientBalance` slot, which are hashes of a three-word credit key.
    uint256 private constant _RESTING_ETH_SLOT = 0xfb9ac048ee8062dc38eb2edfbb186eddeabb869d768997f90835358990c1e2c8;

    /// @dev The ETH that was already sitting here before this transaction put anything in; the line a
    ///      leg's refund is measured against.
    ///
    ///      Recorded once and reused, because `multicall` reaches the legs by `delegatecall` and every
    ///      sub-call sees the original `msg.value`. Recomputing `balance - msg.value` per leg would
    ///      subtract the same wei once per hop, reading a chained multicall's own staged ETH as resting
    ///      and underflowing once an earlier hop has spent below `msg.value`. Transient storage clears
    ///      at the end of the transaction, which is exactly the baseline's lifetime.
    ///
    ///      Every entry point that can spend ETH records it before spending, `multicall` ahead of its
    ///      loop, so the first writer sees a balance that still holds the whole of `msg.value`. The
    ///      clamp covers a caller that does not.
    function _restingEth() internal returns (uint256 resting) {
        assembly ("memory-safe") {
            resting := tload(_RESTING_ETH_SLOT)
        }
        if (resting != 0) {
            unchecked {
                return resting - 1;
            }
        }
        uint256 bal = address(this).balance;
        unchecked {
            resting = bal > msg.value ? bal - msg.value : 0;
        }
        assembly ("memory-safe") {
            tstore(_RESTING_ETH_SLOT, add(resting, 1))
        }
    }

    /// @dev What a leg has left over: the balance now, less the baseline taken before the leg took
    ///      anything. Clamped at zero because a leg that spent part of the resting balance (a wrap draws
    ///      on the router's whole ETH balance, not on `msg.value` alone) lands below its own baseline,
    ///      and that is a debt to the router, never change owed to the caller.
    ///
    ///      Paired with {_restingEth}. `_requireOwnBalance` stops a caller moving a balance that is not
    ///      theirs; this stops a leg handing one back as change. The router's resting balance belongs to
    ///      nobody who asks.
    function _changeOver(uint256 resting, address token) internal view returns (uint256) {
        uint256 held = token == address(0) ? address(this).balance : balanceOf(token);
        unchecked {
            return held > resting ? held - resting : 0;
        }
    }

    /// @dev The authentication the value-moving hatches share: a caller may move the router's balance
    ///      only to the extent this transaction credited it to the router, and the owner may move it
    ///      regardless.
    ///
    ///      The credit is the router's own model of whose money is here: `depositFor` writes it on every
    ///      deposit and on every leg that ships its output back to the router, and every swap leg spends
    ///      against it. Transient storage is cleared at the end of the transaction, so the credit only
    ///      describes money that arrived in the same transaction as the call spending it.
    ///
    ///      The owner branch does not consume credit: it is the recovery path for a balance no credit
    ///      describes (a donation, a rebase, a token sent here by mistake).
    function _requireOwnBalance(address token, uint256 id, uint256 amount) internal {
        if (msg.sender == _owner) return;
        require(_useTransientBalance(address(this), token, id, amount), Unauthorized());
    }

    /// @dev The router's own credit of `token` (`id` for ERC-6909) in this transaction.
    function _transientBalance(address token, uint256 id) internal view returns (uint256 bal) {
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(0x00, address())
            mstore(0x20, token)
            mstore(0x40, id)
            bal := tload(keccak256(0x00, 0x60))
            mstore(0x40, m)
        }
    }

    /// @dev Every ETH credit the router holds must be ETH this transaction brought: the balance has to
    ///      cover the resting baseline plus the outstanding credit. A credit past that line would be
    ///      spendable out of what an earlier transaction left here.
    function _requireEthBacked(uint256 resting) internal view {
        require(address(this).balance >= resting + _transientBalance(address(0), 0), InvalidMsgVal());
    }

    function _useTransientBalance(address user, address token, uint256 id, uint256 amount)
        internal
        returns (bool credited)
    {
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(0x00, user)
            mstore(0x20, token)
            mstore(0x40, id)
            let slot := keccak256(0x00, 0x60)
            let bal := tload(slot)
            if iszero(lt(bal, amount)) {
                tstore(slot, sub(bal, amount))
                credited := 1
            }
            mstore(0x40, m)
        }
    }

    function _safeTransferETH(address to, uint256 amount) internal {
        if (to == address(this)) {
            depositFor(address(0), 0, amount, to);
            return;
        }
        assembly ("memory-safe") {
            if iszero(call(gas(), to, amount, codesize(), 0x00, codesize(), 0x00)) {
                mstore(0x00, 0xb12d13eb)
                revert(0x1c, 0x04)
            }
        }
    }

    // ** RECEIVER & SWEEPER

    receive() external payable { }

    /// @notice Move the router's own resting balance of `token` (`id` for ERC-6909) to `to`.
    /// @dev `sweep` sends the router's balance, not the caller's, to an address the caller picks.
    ///      `_requireOwnBalance` gates it: the caller may sweep what this transaction credited to the
    ///      router, and the owner may sweep anything, which keeps a stray donation recoverable.
    function sweep(address token, uint256 id, uint256 amount, address to) public payable {
        if (token == address(0)) {
            uint256 amt = amount == 0 ? address(this).balance : amount;
            _requireOwnBalance(address(0), 0, amt);
            _safeTransferETH(to, amt);
        } else if (id == 0) {
            uint256 amt = amount == 0 ? balanceOf(token) : amount;
            _requireOwnBalance(token, 0, amt);
            safeTransfer(token, to, amt);
        } else {
            uint256 amt = amount == 0 ? IERC6909(token).balanceOf(address(this), id) : amount;
            _requireOwnBalance(token, id, amt);
            IERC6909(token).transfer(to, id, amt);
        }
    }

    // ** WETH HELPERS

    /// @notice Wrap ETH this transaction brought into the router; `amount == 0` wraps all of it.
    /// @dev The WETH credit this mints is spendable by `sweep`; see {_wrapArrived} for the bound.
    function wrap(uint256 amount) public payable {
        depositFor(WETH, 0, _wrapArrived(amount), address(this));
    }

    /// @dev Wrap `amount` (all of it when zero) of the ETH this transaction brought, and return it.
    ///      Bounded by the balance less the resting baseline, never the whole balance, or wrapping ETH an
    ///      earlier transaction left here would hand it to whoever asks. ETH credit the wrapped wei
    ///      backed is spent with it, so the same wei cannot be swept once as WETH and again as ETH.
    ///      Mints no WETH credit: `wrap` does, while `swapCurve` wraps WETH its route spends at once.
    function _wrapArrived(uint256 amount) internal returns (uint256) {
        uint256 arrived = _changeOver(_restingEth(), address(0));
        if (amount == 0) amount = arrived;
        require(amount <= arrived, Unauthorized());
        _spendArrivedEth(amount);
        _safeTransferETH(WETH, amount);
        return amount;
    }

    /// @dev ETH above the resting baseline that no credit claims: the part of `msg.value` this
    ///      transaction has not spent, which is the change an ETH-input leg owes its caller. Credited ETH
    ///      is not change; paying it out would leave the credit standing on the resting balance.
    function _uncreditedEth() internal returns (uint256) {
        return _changeOver(_restingEth() + _transientBalance(address(0), 0), address(0));
    }

    /// @dev Account for a leg about to send `amount` of ETH out of the router (to an executor, to
    ///      Lido, to zAMM). Inside a `multicall` every leg sees the same `msg.value`, so a leg that
    ///      spends `msg.value` as if it were fresh would, on the second hop, spend what an earlier
    ///      transaction left here. The leg may spend only what this transaction brought and has not
    ///      spent, the balance less the resting baseline; ETH credit the spent wei backed goes with it.
    function _spendArrivedEth(uint256 amount) internal {
        uint256 arrived = _changeOver(_restingEth(), address(0));
        require(amount <= arrived, InvalidMsgVal());
        unchecked {
            _capEthCredit(arrived - amount);
        }
    }

    /// @dev Spend the router's ETH credit down to `left`, the ETH this transaction still holds, so no
    ///      credit outlives the wei that backed it.
    function _capEthCredit(uint256 left) internal {
        uint256 credit = _transientBalance(address(0), 0);
        unchecked {
            if (credit > left) _useTransientBalance(address(this), address(0), 0, credit - left);
        }
    }

    /// @notice Unwrap WETH this transaction credited to the router; `amount == 0` unwraps all of it.
    /// @dev Gated like `sweep`, or a resting WETH balance would come out as ETH above the baseline,
    ///      where `wrap` reads it as this transaction's own. The ETH that actually arrives is credited,
    ///      so it can be swept or spent by a later leg.
    function unwrap(uint256 amount) public payable {
        if (amount == 0) amount = msg.sender == _owner ? balanceOf(WETH) : _transientBalance(WETH, 0);
        _requireOwnBalance(WETH, 0, amount);
        uint256 before = address(this).balance;
        unwrapETH(WETH, amount);
        depositFor(address(0), 0, address(this).balance - before, address(this));
    }

    // ** POOL HELPERS

    function _v2PoolFor(address tokenA, address tokenB, bool sushi)
        internal
        view
        returns (address v2pool, bool zeroForOne)
    {
        unchecked {
            (address token0, address token1, bool zF1) = _sortTokens(tokenA, tokenB);
            zeroForOne = zF1;
            v2pool = address(
                uint160(
                    uint256(
                        keccak256(
                            abi.encodePacked(
                                hex"ff",
                                !sushi ? V2_FACTORY : SUSHI_FACTORY,
                                keccak256(abi.encodePacked(token0, token1)),
                                !sushi ? V2_POOL_INIT_CODE_HASH : SUSHI_POOL_INIT_CODE_HASH
                            )
                        )
                    )
                )
            );
        }
    }

    function _v3PoolFor(address tokenA, address tokenB, uint24 fee)
        internal
        view
        returns (address v3pool, bool zeroForOne)
    {
        (address token0, address token1, bool zF1) = _sortTokens(tokenA, tokenB);
        zeroForOne = zF1;
        v3pool = _computeV3pool(token0, token1, fee);
    }

    function _computeV3pool(address token0, address token1, uint24 fee) internal view returns (address v3pool) {
        bytes32 salt = _hash(token0, token1, fee);
        address factory = V3_FACTORY;
        bytes32 initCodeHash = V3_POOL_INIT_CODE_HASH;
        assembly ("memory-safe") {
            mstore8(0x00, 0xff)
            mstore(0x35, initCodeHash)
            mstore(0x01, shl(96, factory))
            mstore(0x15, salt)
            v3pool := keccak256(0x00, 0x55)
            mstore(0x35, 0)
        }
    }

    function _hash(address value0, address value1, uint24 value2) internal pure returns (bytes32 result) {
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(m, value0)
            mstore(add(m, 0x20), value1)
            mstore(add(m, 0x40), value2)
            result := keccak256(m, 0x60)
        }
    }

    function _sortTokens(address tokenA, address tokenB)
        internal
        pure
        returns (address token0, address token1, bool zeroForOne)
    {
        (token0, token1) = (zeroForOne = tokenA < tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);
    }

    // EXECUTE EXTENSIONS

    address _owner;

    /// @notice The address that passes `onlyOwner` — the sweep capability and the trusted-target map.
    /// @dev    Public so an ownership handover can be verified by reading the owner back, rather than by
    ///         replaying `OwnershipTransferred` logs or reading storage by slot.
    function owner() public view returns (address) {
        return _owner;
    }

    modifier onlyOwner() {
        require(msg.sender == _owner, Unauthorized());
        _;
    }

    mapping(address target => bool) _isTrustedForCall;

    function trust(address target, bool ok) public payable onlyOwner {
        _isTrustedForCall[target] = ok;
    }

    function transferOwnership(address owner) public payable onlyOwner {
        emit OwnershipTransferred(msg.sender, _owner = owner);
    }

    /// @notice Call `target` with `value` of the router's ETH and arbitrary calldata.
    /// @dev Owner only, and only to a target in the trusted map. `trust()` is the map's one writer and
    ///      nothing in this repository calls it, so as deployed the map is empty and this function is
    ///      inert. `onlyOwner` means the owner chooses when as well as which, so a `trust()` call does
    ///      not open an arbitrary-call surface to every caller.
    function execute(address target, uint256 value, bytes calldata data)
        public
        payable
        onlyOwner
        returns (bytes memory result)
    {
        require(_isTrustedForCall[target], Unauthorized());
        assembly ("memory-safe") {
            tstore(0x00, 1) // lock callback (V3/V4)
            result := mload(0x40)
            calldatacopy(result, data.offset, data.length)
            if iszero(call(gas(), target, value, result, data.length, codesize(), 0x00)) {
                returndatacopy(result, 0x00, returndatasize())
                revert(result, returndatasize())
            }
            mstore(result, returndatasize())
            let o := add(result, 0x20)
            returndatacopy(o, 0x00, returndatasize())
            mstore(0x40, add(o, returndatasize()))
            tstore(0x00, 0) // unlock callback
        }
    }

    // SNWAP - GENERIC EXECUTOR ****

    function snwap(
        address tokenIn,
        uint256 amountIn,
        address recipient,
        address tokenOut,
        uint256 amountOutMin,
        address executor,
        bytes calldata executorData
    ) public payable returns (uint256 amountOut) {
        uint256 initialBalance = tokenOut == address(0) ? recipient.balance : balanceOfAccount(tokenOut, recipient);
        uint256 initialCredit = _transientBalance(tokenOut, 0);

        if (tokenIn != address(0)) {
            if (amountIn != 0) {
                safeTransferFrom(tokenIn, msg.sender, executor, amountIn);
            } else {
                // `amountIn == 0` sends the executor what is already here, the router's own balance
                // and not the caller's. The pull-from-sender branch above needs no guard: it moves the
                // caller's tokens under the caller's own allowance.
                unchecked {
                    uint256 bal = balanceOf(tokenIn);
                    if (bal > 1) {
                        _requireOwnBalance(tokenIn, 0, bal - 1);
                        safeTransfer(tokenIn, executor, bal - 1);
                    }
                }
            }
        }

        // Every snwap leg in a multicall sees the same `msg.value`; forward it only while unspent.
        if (msg.value != 0) _spendArrivedEth(msg.value);
        safeExecutor.execute{ value: msg.value }(executor, executorData);

        uint256 finalBalance = tokenOut == address(0) ? recipient.balance : balanceOfAccount(tokenOut, recipient);
        amountOut = finalBalance - initialBalance;
        if (amountOut < amountOutMin) revert SnwapSlippage(tokenOut, amountOut, amountOutMin);
        if (recipient == address(this)) _creditArrival(tokenOut, amountOut, initialCredit);
    }

    /// @dev Credit the part of an `arrived` balance gain that is not credited already. The executor
    ///      may re-enter the router (a `deposit`, a leg shipping its output here), and those calls
    ///      credit what they bring themselves; counting the same arrival again would mint a credit
    ///      spendable out of the router's resting balance.
    function _creditArrival(address token, uint256 arrived, uint256 creditBefore) internal {
        uint256 creditNow = _transientBalance(token, 0);
        unchecked {
            uint256 gained = creditNow > creditBefore ? creditNow - creditBefore : 0;
            if (arrived > gained) depositFor(token, 0, arrived - gained, address(this));
        }
    }

    function snwapMulti(
        address tokenIn,
        uint256 amountIn,
        address recipient,
        address[] calldata tokensOut,
        uint256[] calldata amountsOutMin,
        address executor,
        bytes calldata executorData
    ) public payable returns (uint256[] memory amountsOut) {
        uint256 len = tokensOut.length;
        uint256[] memory initBals = new uint256[](len);
        uint256[] memory initCredits = new uint256[](len);
        for (uint256 i; i != len; ++i) {
            initBals[i] = tokensOut[i] == address(0) ? recipient.balance : balanceOfAccount(tokensOut[i], recipient);
            initCredits[i] = _transientBalance(tokensOut[i], 0);
        }

        if (tokenIn != address(0)) {
            if (amountIn != 0) {
                safeTransferFrom(tokenIn, msg.sender, executor, amountIn);
            } else {
                // `amountIn == 0` sends the executor what is already here, the router's own balance
                // and not the caller's. The pull-from-sender branch above needs no guard: it moves the
                // caller's tokens under the caller's own allowance.
                unchecked {
                    uint256 bal = balanceOf(tokenIn);
                    if (bal > 1) {
                        _requireOwnBalance(tokenIn, 0, bal - 1);
                        safeTransfer(tokenIn, executor, bal - 1);
                    }
                }
            }
        }

        // Every snwap leg in a multicall sees the same `msg.value`; forward it only while unspent.
        if (msg.value != 0) _spendArrivedEth(msg.value);
        safeExecutor.execute{ value: msg.value }(executor, executorData);

        amountsOut = new uint256[](len);
        for (uint256 i; i != len; ++i) {
            uint256 finalBal =
                tokensOut[i] == address(0) ? recipient.balance : balanceOfAccount(tokensOut[i], recipient);
            amountsOut[i] = finalBal - initBals[i];
            if (amountsOut[i] < amountsOutMin[i]) {
                revert SnwapSlippage(tokensOut[i], amountsOut[i], amountsOutMin[i]);
            }
            // Read against the credit as it stands now, so a token listed twice is credited once.
            if (recipient == address(this)) _creditArrival(tokensOut[i], amountsOut[i], initCredits[i]);
        }
    }

    // LIDO STAKING ****

    // **** EXACT ETH IN - MAX TOKEN OUT
    // note: If user doesn't care about `to` then just send ETH to STETH or WSTETH

    function exactETHToSTETH(address to) public payable returns (uint256 shares) {
        // Lido is reached with raw `call`, which succeeds against a codeless address: the leg needs
        // an explicit guard on a network where it is unbound, or the ETH would be sent to `address(0)`.
        address steth = STETH;
        require(steth != address(0), LegUnavailable());
        // Every Lido leg in a multicall sees the same `msg.value`; stake it only while unspent.
        _spendArrivedEth(msg.value);
        assembly ("memory-safe") {
            // submit(address referral) -> returns shares
            mstore(0x00, 0xa1903eab000000000000000000000000)
            if iszero(call(gas(), steth, callvalue(), 0x10, 0x24, 0x00, 0x20)) {
                revert(0x00, 0x00)
            }
            shares := mload(0x00)
            // transferShares(address to, uint256 shares)
            mstore(0x00, 0x8fcb4e5b000000000000000000000000)
            mstore(0x14, to)
            mstore(0x34, shares)
            if iszero(call(gas(), steth, 0, 0x10, 0x44, codesize(), 0x00)) {
                revert(0x00, 0x00)
            }
            mstore(0x34, 0)
        }
    }

    function exactETHToWSTETH(address to) public payable returns (uint256 wstOut) {
        address wsteth = WSTETH;
        require(wsteth != address(0), LegUnavailable());
        _spendArrivedEth(msg.value);
        assembly ("memory-safe") {
            // balanceOf(address) before the wrap, so wstETH already resting here is not sent on
            mstore(0x14, address())
            mstore(0x00, 0x70a08231000000000000000000000000)
            if iszero(staticcall(gas(), wsteth, 0x10, 0x24, 0x00, 0x20)) {
                revert(0x00, 0x00)
            }
            let before := mload(0x00)
            // Send ETH to WSTETH (triggers receive() which auto-wraps)
            if iszero(call(gas(), wsteth, callvalue(), codesize(), 0x00, codesize(), 0x00)) {
                revert(0x00, 0x00)
            }
            // balanceOf(address) after the wrap; the difference is what this leg produced
            mstore(0x14, address())
            mstore(0x00, 0x70a08231000000000000000000000000)
            if iszero(staticcall(gas(), wsteth, 0x10, 0x24, 0x00, 0x20)) {
                revert(0x00, 0x00)
            }
            wstOut := sub(mload(0x00), before)
            // transfer(address to, uint256 amount)
            mstore(0x00, 0xa9059cbb000000000000000000000000)
            mstore(0x14, to)
            mstore(0x34, wstOut)
            if iszero(call(gas(), wsteth, 0, 0x10, 0x44, codesize(), 0x00)) {
                revert(0x00, 0x00)
            }
            mstore(0x34, 0)
        }
    }

    // **** EXACT TOKEN OUT - REFUND EXCESS ETH IN

    function ethToExactSTETH(address to, uint256 exactOut) public payable {
        address steth = STETH;
        require(steth != address(0), LegUnavailable());
        // Stakes part of `msg.value` and refunds the rest: all of it leaves the router.
        _spendArrivedEth(msg.value);
        assembly ("memory-safe") {
            // getSharesByPooledEth(1e18) to get share rate
            mstore(0x00, 0xd5002f2e000000000000000000000000)
            if iszero(staticcall(gas(), steth, 0x10, 0x04, 0x00, 0x20)) {
                revert(0x00, 0x00)
            }
            let S := mload(0x00)
            // getTotalPooledEther()
            mstore(0x00, 0x37cfdaca000000000000000000000000)
            if iszero(staticcall(gas(), steth, 0x10, 0x04, 0x00, 0x20)) {
                revert(0x00, 0x00)
            }
            let T := mload(0x00)
            let z := mul(exactOut, S)
            let sharesNeeded := add(iszero(iszero(mod(z, T))), div(z, T))
            z := mul(sharesNeeded, T)
            let ethIn := add(iszero(iszero(mod(z, S))), div(z, S))
            if gt(ethIn, callvalue()) { revert(0x00, 0x00) }
            // submit() to stake ETH
            if iszero(call(gas(), steth, ethIn, codesize(), 0x00, codesize(), 0x00)) {
                revert(0x00, 0x00)
            }
            // transferShares(address to, uint256 shares)
            mstore(0x00, 0x8fcb4e5b000000000000000000000000)
            mstore(0x14, to)
            mstore(0x34, sharesNeeded)
            if iszero(call(gas(), steth, 0, 0x10, 0x44, codesize(), 0x00)) {
                revert(0x00, 0x00)
            }
            mstore(0x34, 0)
            // Refund excess ETH
            if gt(callvalue(), ethIn) {
                if iszero(call(gas(), caller(), sub(callvalue(), ethIn), codesize(), 0x00, codesize(), 0x00)) {
                    // ETHTransferFailed selector: 0xb12d13eb
                    mstore(0x00, 0xb12d13eb)
                    revert(0x1c, 0x04)
                }
            }
        }
    }

    function ethToExactWSTETH(address to, uint256 exactOut) public payable {
        (address steth, address wsteth) = (STETH, WSTETH);
        require(steth != address(0) && wsteth != address(0), LegUnavailable());
        _spendArrivedEth(msg.value);
        assembly ("memory-safe") {
            // getSharesByPooledEth(1e18) to get share rate
            mstore(0x00, 0xd5002f2e000000000000000000000000)
            if iszero(staticcall(gas(), steth, 0x10, 0x04, 0x00, 0x20)) {
                revert(0x00, 0x00)
            }
            let S := mload(0x00)
            // getTotalPooledEther()
            mstore(0x00, 0x37cfdaca000000000000000000000000)
            if iszero(staticcall(gas(), steth, 0x10, 0x04, 0x00, 0x20)) {
                revert(0x00, 0x00)
            }
            let ethIn := mul(exactOut, mload(0x00))
            ethIn := add(iszero(iszero(mod(ethIn, S))), div(ethIn, S))
            if gt(ethIn, callvalue()) { revert(0x00, 0x00) }
            // Send ETH to WSTETH (triggers receive() which auto-wraps)
            if iszero(call(gas(), wsteth, ethIn, codesize(), 0x00, codesize(), 0x00)) {
                revert(0x00, 0x00)
            }
            // transfer(address to, uint256 amount)
            mstore(0x00, 0xa9059cbb000000000000000000000000)
            mstore(0x14, to)
            mstore(0x34, exactOut)
            if iszero(call(gas(), wsteth, 0, 0x10, 0x44, codesize(), 0x00)) {
                revert(0x00, 0x00)
            }
            mstore(0x34, 0)
            // Refund excess ETH
            if gt(callvalue(), ethIn) {
                if iszero(call(gas(), caller(), sub(callvalue(), ethIn), codesize(), 0x00, codesize(), 0x00)) {
                    // ETHTransferFailed selector: 0xb12d13eb
                    mstore(0x00, 0xb12d13eb)
                    revert(0x1c, 0x04)
                }
            }
        }
    }

    // NameNFT - REVEAL NAME ****

    function onERC721Received(address, address, uint256, bytes calldata) public pure returns (bytes4) {
        return this.onERC721Received.selector;
    }

    /// @notice Reveal and register a .wei name after commitment.
    /// @dev User must first commit on NameNFT using `makeCommitment(label, routerAddress, derivedSecret)`.
    ///      The derived secret is `keccak256(abi.encode(innerSecret, to))`, binding the commitment
    ///      to the intended recipient. This prevents mempool front-running of the reveal tx.
    ///      Chain with swap via multicall for atomic swap-to-reveal. Excess ETH stays in the router
    ///      for sweep, which is authenticated the same way: the transaction that put the ETH here is
    ///      the one that may take it back.
    function revealName(string calldata label, bytes32 innerSecret, address to)
        public
        payable
        returns (uint256 tokenId)
    {
        bytes32 secret = keccak256(abi.encode(innerSecret, to));
        uint256 val = address(this).balance;
        // Requiring the credit makes the "chain with swap via multicall" pattern above the only way in:
        // the ETH spent is the ETH this transaction put here.
        _requireOwnBalance(address(0), 0, val);
        tokenId = INameNFT(NAME_NFT).reveal{ value: val }(label, secret);
        INameNFT(NAME_NFT).transferFrom(address(this), to, tokenId);
    }
}

// NameNFT helpers:

interface INameNFT {
    function reveal(string calldata label, bytes32 secret) external payable returns (uint256 tokenId);
    function transferFrom(address from, address to, uint256 tokenId) external;
}

// Lido helpers:

// Uniswap helpers:

// ** SushiSwap:

interface IV2Pool {
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
    function getReserves() external view returns (uint112 reserve0, uint112 reserve1, uint32);
}

uint160 constant MIN_SQRT_RATIO_PLUS_ONE = 4295128740;
uint160 constant MAX_SQRT_RATIO_MINUS_ONE = 1461446703485210103287273052203988822378723970341;

interface IV3Pool {
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
}

struct V4PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct V4SwapParams {
    bool zeroForOne;
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

interface IV4PoolManager {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(V4PoolKey memory key, V4SwapParams memory params, bytes calldata hookData)
        external
        returns (int256 swapDelta);
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
    function take(address currency, address to, uint256 amount) external;
}

using BalanceDeltaLibrary for int256;

library BalanceDeltaLibrary {
    function amount0(int256 balanceDelta) internal pure returns (int128 _amount0) {
        assembly ("memory-safe") {
            _amount0 := sar(128, balanceDelta)
        }
    }

    function amount1(int256 balanceDelta) internal pure returns (int128 _amount1) {
        assembly ("memory-safe") {
            _amount1 := signextend(15, balanceDelta)
        }
    }
}

// zAMM helpers:

struct PoolKey {
    uint256 id0;
    uint256 id1;
    address token0;
    address token1;
    uint256 feeOrHook;
}

interface IZAMM {
    function addLiquidity(
        PoolKey calldata poolKey,
        uint256 amount0Desired,
        uint256 amount1Desired,
        uint256 amount0Min,
        uint256 amount1Min,
        address to,
        uint256 deadline
    ) external payable returns (uint256 amount0, uint256 amount1, uint256 liquidity);
}

// Curve helpers:

address constant CURVE_ETH = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

interface IStableNgPool {
    function get_dx(int128 i, int128 j, uint256 out_amount) external view returns (uint256);
    function exchange(int128 i, int128 j, uint256 dx, uint256 min_dy) external;
    function calc_token_amount(uint256[8] calldata _amounts, bool _is_deposit) external view returns (uint256);
    function add_liquidity(uint256[8] calldata _amounts, uint256 _min_mint_amount) external returns (uint256);
    function calc_withdraw_one_coin(uint256 token_amount, int128 i) external view returns (uint256);
    function remove_liquidity_one_coin(uint256 token_amount, int128 i, uint256 min_amount) external;
}

interface IStableNgMetaPool {
    function get_dx_underlying(int128 i, int128 j, uint256 amount) external view returns (uint256);
    function exchange_underlying(int128 i, int128 j, uint256 dx, uint256 min_dy) external;
}

interface ICryptoNgPool {
    function get_dx(uint256 i, uint256 j, uint256 out_amount) external view returns (uint256);
    function exchange(uint256 i, uint256 j, uint256 dx, uint256 min_dy) external;
    function calc_withdraw_one_coin(uint256 token_amount, uint256 i) external view returns (uint256);
    function remove_liquidity_one_coin(uint256 token_amount, uint256 i, uint256 min_amount) external;
}

interface ITwoCryptoNgPool {
    function calc_token_amount(uint256[2] calldata amounts, bool is_deposit) external view returns (uint256);
    function add_liquidity(uint256[2] calldata amounts, uint256 min_mint_amount) external returns (uint256);
}

interface ITriCryptoNgPool {
    function calc_token_amount(uint256[3] calldata amounts, bool is_deposit) external view returns (uint256);
    function add_liquidity(uint256[3] calldata amounts, uint256 min_mint_amount) external returns (uint256);
}

// Solady safe transfer helpers:

error TransferFailed();

function safeTransfer(address token, address to, uint256 amount) {
    assembly ("memory-safe") {
        mstore(0x14, to)
        mstore(0x34, amount)
        mstore(0x00, 0xa9059cbb000000000000000000000000)
        let success := call(gas(), token, 0, 0x10, 0x44, 0x00, 0x20)
        if iszero(and(eq(mload(0x00), 1), success)) {
            if iszero(lt(or(iszero(extcodesize(token)), returndatasize()), success)) {
                mstore(0x00, 0x90b8ec18)
                revert(0x1c, 0x04)
            }
        }
        mstore(0x34, 0)
    }
}

error TransferFromFailed();

function safeTransferFrom(address token, address from, address to, uint256 amount) {
    assembly ("memory-safe") {
        let m := mload(0x40)
        mstore(0x60, amount)
        mstore(0x40, to)
        mstore(0x2c, shl(96, from))
        mstore(0x0c, 0x23b872dd000000000000000000000000)
        let success := call(gas(), token, 0, 0x1c, 0x64, 0x00, 0x20)
        if iszero(and(eq(mload(0x00), 1), success)) {
            if iszero(lt(or(iszero(extcodesize(token)), returndatasize()), success)) {
                mstore(0x00, 0x7939f424)
                revert(0x1c, 0x04)
            }
        }
        mstore(0x60, 0)
        mstore(0x40, m)
    }
}

error ApproveFailed();

function safeApprove(address token, address to, uint256 amount) {
    assembly ("memory-safe") {
        mstore(0x14, to)
        mstore(0x34, amount)
        mstore(0x00, 0x095ea7b3000000000000000000000000)
        let success := call(gas(), token, 0, 0x10, 0x44, 0x00, 0x20)
        if iszero(and(eq(mload(0x00), 1), success)) {
            if iszero(lt(or(iszero(extcodesize(token)), returndatasize()), success)) {
                mstore(0x00, 0x3e3f8f73)
                revert(0x1c, 0x04)
            }
        }
        mstore(0x34, 0)
    }
}

function balanceOf(address token) view returns (uint256 amount) {
    assembly ("memory-safe") {
        mstore(0x14, address())
        mstore(0x00, 0x70a08231000000000000000000000000)
        amount := mul(mload(0x20), and(gt(returndatasize(), 0x1f), staticcall(gas(), token, 0x10, 0x24, 0x20, 0x20)))
    }
}

function allowance(address token, address owner, address spender) view returns (uint256 amount) {
    assembly ("memory-safe") {
        let m := mload(0x40)
        mstore(0x40, spender)
        mstore(0x2c, shl(96, owner))
        mstore(0x0c, 0xdd62ed3e000000000000000000000000)
        amount := mul(mload(0x20), and(gt(returndatasize(), 0x1f), staticcall(gas(), token, 0x1c, 0x44, 0x20, 0x20)))
        mstore(0x40, m)
    }
}

function balanceOfAccount(address token, address account) view returns (uint256 amount) {
    assembly ("memory-safe") {
        mstore(0x14, account)
        mstore(0x00, 0x70a08231000000000000000000000000)
        amount := mul(mload(0x20), and(gt(returndatasize(), 0x1f), staticcall(gas(), token, 0x10, 0x24, 0x20, 0x20)))
    }
}

// ** ERC6909

interface IERC6909 {
    function setOperator(address spender, bool approved) external returns (bool);
    function balanceOf(address owner, uint256 id) external view returns (uint256 amount);
    function transfer(address receiver, uint256 id, uint256 amount) external returns (bool);
    function transferFrom(address sender, address receiver, uint256 id, uint256 amount) external returns (bool);
}

// Low-level WETH helpers - the WETH binding is threaded in from the caller's chain config:

function wrapETH(address weth, address pool, uint256 amount) {
    assembly ("memory-safe") {
        pop(call(gas(), weth, amount, codesize(), 0x00, codesize(), 0x00))
        mstore(0x14, pool)
        mstore(0x34, amount)
        mstore(0x00, 0xa9059cbb000000000000000000000000)
        pop(call(gas(), weth, 0, 0x10, 0x44, codesize(), 0x00))
        mstore(0x34, 0)
    }
}

function unwrapETH(address weth, uint256 amount) {
    assembly ("memory-safe") {
        mstore(0x00, 0x2e1a7d4d)
        mstore(0x20, amount)
        pop(call(gas(), weth, 0, 0x1c, 0x24, codesize(), 0x00))
    }
}

// ** TRANSIENT DEPOSIT

function depositFor(address token, uint256 id, uint256 amount, address _for) {
    assembly ("memory-safe") {
        let m := mload(0x40)
        mstore(0x00, _for)
        mstore(0x20, token)
        mstore(0x40, id)
        let slot := keccak256(0x00, 0x60)
        tstore(slot, add(tload(slot), amount))
        mstore(0x40, m)
    }
}

// ** PERMIT HELPERS

interface IERC2612 {
    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external;
}

interface IDAIPermit {
    function permit(
        address holder,
        address spender,
        uint256 nonce,
        uint256 expiry,
        bool allowed,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;
}

interface IPermit2 {
    struct TokenPermissions {
        address token;
        uint256 amount;
    }

    struct PermitTransferFrom {
        TokenPermissions permitted;
        uint256 nonce;
        uint256 deadline;
    }

    struct PermitBatchTransferFrom {
        TokenPermissions[] permitted;
        uint256 nonce;
        uint256 deadline;
    }

    struct SignatureTransferDetails {
        address to;
        uint256 requestedAmount;
    }

    function permitTransferFrom(
        PermitTransferFrom calldata permit,
        SignatureTransferDetails calldata transferDetails,
        address owner,
        bytes calldata signature
    ) external;

    function permitBatchTransferFrom(
        PermitBatchTransferFrom calldata permit,
        SignatureTransferDetails[] calldata transferDetails,
        address owner,
        bytes calldata signature
    ) external;
}

// ** SNWAP HELPERS

// modified from 0xAC4c6e212A361c968F1725b4d055b47E63F80b75 - sushi yum

/// @dev SafeExecutor - has no token approvals, safe for arbitrary external calls
contract SafeExecutor {
    function execute(address target, bytes calldata data) public payable {
        assembly ("memory-safe") {
            let m := mload(0x40)
            calldatacopy(m, data.offset, data.length)
            if iszero(call(gas(), target, callvalue(), m, data.length, codesize(), 0x00)) {
                returndatacopy(m, 0x00, returndatasize())
                revert(m, returndatasize())
            }
        }
    }
}
