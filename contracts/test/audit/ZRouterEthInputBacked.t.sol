// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";
import { zRouter, ChainConfig, V4PoolKey, V4SwapParams } from "../../src/peripherals/zRouter.sol";

/// @dev WETH9, as much of it as the v2, v3 and Curve legs touch.
contract StubWETH {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    receive() external payable {
        balanceOf[msg.sender] += msg.value;
    }

    function deposit() external payable {
        balanceOf[msg.sender] += msg.value;
    }

    function withdraw(uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        (bool ok,) = msg.sender.call{ value: amount }("");
        require(ok, "withdraw");
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (allowance[from][msg.sender] != type(uint256).max) allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @dev Minimal ERC-20 with balances and allowances.
contract StubToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (allowance[from][msg.sender] != type(uint256).max) allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @dev A zAMM that keeps every wei of ETH input it is sent and reports one unit of output, the way a
///      real exact-in fill keeps its input and pays `to`.
contract KeepingZAMM {
    fallback() external payable {
        assembly {
            mstore(0x00, 1)
            return(0x00, 0x20)
        }
    }
}

/// @dev A v2 pair with fixed, deep reserves. It is etched at the CREATE2 address the router derives, so
///      it reads no storage; the leg under test is the router's funding of the pair, not the payout.
contract StubV2Pair {
    function getReserves() external pure returns (uint112, uint112, uint32) {
        return (1e30, 1e30, 0);
    }

    function swap(uint256, uint256, address, bytes calldata) external { }
}

/// @dev A v3 pool that fills either direction for one unit of output and calls the router's callback
///      for the input it is owed: all of an exact-in amount, one wei for an exact-out order.
contract StubV3Pool {
    function swap(address, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1)
    {
        (int256 owed, int256 out) = amountSpecified > 0 ? (amountSpecified, int256(1)) : (int256(1), -amountSpecified);
        (amount0, amount1) = zeroForOne ? (owed, -out) : (-out, owed);
        (bool ok,) = msg.sender
            .call(abi.encodeWithSignature("uniswapV3SwapCallback(int256,int256,bytes)", amount0, amount1, data));
        require(ok, "callback");
    }
}

/// @dev A v4 PoolManager that fills either direction with ETH as currency0 and keeps what is settled.
contract StubV4Manager {
    function unlock(bytes calldata data) external returns (bytes memory) {
        (bool ok, bytes memory ret) = msg.sender.call(abi.encodeWithSignature("unlockCallback(bytes)", data));
        require(ok, "unlockCallback");
        return abi.decode(ret, (bytes));
    }

    function swap(V4PoolKey memory, V4SwapParams memory params, bytes calldata) external pure returns (int256) {
        require(params.zeroForOne, "currency0 in");
        // Exact-in specifies a negative input; exact-out a positive output filled for one wei.
        (int128 amount0, int128 amount1) = params.amountSpecified < 0
            ? (int128(params.amountSpecified), int128(1))
            : (int128(-1), int128(params.amountSpecified));
        return (int256(amount0) << 128) | int256(uint256(uint128(amount1)));
    }

    function sync(address) external { }

    function settle() external payable returns (uint256) {
        return msg.value;
    }

    function take(address, address, uint256) external { }

    receive() external payable { }
}

/// @dev A Curve-shaped pool a caller names in a route: it pulls exactly the hop's input under the
///      router's allowance and mints the output 1:1. `drain` is what it can do with any allowance the
///      router leaves standing once the route is over.
contract NamedCurvePool {
    StubToken internal immutable tokenIn;
    StubToken internal immutable tokenOut;

    constructor(StubToken _tokenIn, StubToken _tokenOut) {
        tokenIn = _tokenIn;
        tokenOut = _tokenOut;
    }

    function get_dx(uint256, uint256, uint256 out_amount) external pure returns (uint256) {
        return out_amount;
    }

    function exchange(uint256, uint256, uint256 dx, uint256) external {
        tokenIn.transferFrom(msg.sender, address(this), dx);
        tokenOut.mint(msg.sender, dx);
    }

    function drain(address router, address to) external {
        tokenIn.transferFrom(router, to, tokenIn.balanceOf(router));
    }
}

/// @dev A Curve pool on the WETH side of an ETH-in route.
contract StubCurveWethPool {
    StubWETH internal immutable tokenIn;
    StubToken internal immutable tokenOut;

    constructor(StubWETH _tokenIn, StubToken _tokenOut) {
        tokenIn = _tokenIn;
        tokenOut = _tokenOut;
    }

    function get_dx(uint256, uint256, uint256 out_amount) external pure returns (uint256) {
        return out_amount;
    }

    function exchange(uint256, uint256, uint256 dx, uint256) external {
        tokenIn.transferFrom(msg.sender, address(this), dx);
        tokenOut.mint(msg.sender, dx);
    }
}

/**
 * @title ZRouterEthInputBacked
 * @notice An ETH-input swap leg pays its venue out of the router's ETH balance. That balance holds
 *         whatever earlier transactions left resting here, so a leg may fund its venue only from ETH
 *         this transaction brought: `msg.value` it has not already spent, or ETH it credited here.
 *         Otherwise a caller who sends nothing names the resting balance as `swapAmount` and takes the
 *         venue's output, and inside a `multicall`, where every leg sees the same `msg.value`, one
 *         payment funds every leg.
 *
 *         Refunds follow the same line: an ETH-input leg's change is ETH above the baseline that no
 *         credit claims. Paying credited ETH out as change leaves the credit standing on the resting
 *         balance, for `sweep` to honour.
 *
 *         `swapCurve` names its pools in the route, so an allowance it grants a pool is an allowance to
 *         an address the caller chose. The approval covers one hop's input and is cleared after it.
 *
 * @dev    Every test runs isolated, so transient state (the baseline and the credit) clears between
 *         top-level calls as it does between transactions on chain.
 *
 *         Scope: `src/peripherals/zRouter.sol` is the vendored fork `DeployCore` self-deploys only on
 *         Sepolia and Anvil. Mainnet routes through the canonical zRouter singleton, which this change
 *         does not touch.
 *
 * forge-config: default.isolate = true
 * forge-config: ci.isolate = true
 */
contract ZRouterEthInputBackedTest is Test {
    StubWETH internal weth;
    StubToken internal token;
    KeepingZAMM internal zamm;
    zRouter internal router;

    address internal owner = address(uint160(0x0FF1CE));
    address internal attacker = address(uint160(0xBAD1));

    uint256 internal constant RESTING = 5 ether;

    address internal constant V2_FACTORY = address(uint160(0x2FAC));
    bytes32 internal constant V2_POOL_INIT_CODE_HASH = keccak256("stub-v2-pair");
    address internal constant V3_FACTORY = address(uint160(0x3FAC));
    bytes32 internal constant V3_POOL_INIT_CODE_HASH = keccak256("stub-v3-pool");
    uint24 internal constant V3_FEE = 3000;

    function setUp() public {
        weth = new StubWETH();
        token = new StubToken();
        zamm = new KeepingZAMM();

        ChainConfig memory c;
        c.weth = address(weth);
        c.zamm = address(zamm);
        c.v4PoolManager = address(new StubV4Manager());
        c.v2Factory = V2_FACTORY;
        c.v2PoolInitCodeHash = V2_POOL_INIT_CODE_HASH;
        c.v3Factory = V3_FACTORY;
        c.v3PoolInitCodeHash = V3_POOL_INIT_CODE_HASH;
        router = new zRouter(c, owner);

        (address t0, address t1) = _sorted(address(weth), address(token));
        vm.etch(
            _create2(V2_FACTORY, keccak256(abi.encodePacked(t0, t1)), V2_POOL_INIT_CODE_HASH),
            address(new StubV2Pair()).code
        );
        vm.etch(
            _create2(V3_FACTORY, keccak256(abi.encode(t0, t1, V3_FEE)), V3_POOL_INIT_CODE_HASH),
            address(new StubV3Pool()).code
        );

        vm.deal(address(router), RESTING);
        vm.deal(attacker, 1 ether);
    }

    // ---- a zero-value leg cannot spend the resting balance ----

    function test_unpaidSwapVZExactInOfTheRestingBalanceReverts() public {
        vm.prank(attacker);
        vm.expectRevert(zRouter.InvalidMsgVal.selector);
        router.swapVZ(attacker, false, 30, address(0), address(token), 0, 0, RESTING, 0, block.timestamp + 1);
        assertEq(address(router).balance, RESTING, "the resting ETH stayed where it was");
    }

    function test_unpaidSwapVZExactOutCannotStakeTheRestingBalance() public {
        vm.prank(attacker);
        vm.expectRevert(zRouter.InvalidMsgVal.selector);
        router.swapVZ(attacker, true, 30, address(0), address(token), 0, 0, 1, RESTING, block.timestamp + 1);
        assertEq(address(router).balance, RESTING, "the resting ETH stayed where it was");
    }

    function test_unpaidSwapV2ExactInOfTheRestingBalanceReverts() public {
        vm.prank(attacker);
        vm.expectRevert(zRouter.InvalidMsgVal.selector);
        router.swapV2(attacker, false, address(0), address(token), RESTING, 0, block.timestamp + 1);
        assertEq(address(router).balance, RESTING, "the resting ETH stayed where it was");
    }

    function test_unpaidSwapV3ExactInOfTheRestingBalanceReverts() public {
        vm.prank(attacker);
        vm.expectRevert(); // bubbled through the pool's callback
        router.swapV3(attacker, false, V3_FEE, address(0), address(token), RESTING, 0, block.timestamp + 1);
        assertEq(address(router).balance, RESTING, "the resting ETH stayed where it was");
    }

    function test_unpaidSwapV4ExactInOfTheRestingBalanceReverts() public {
        vm.prank(attacker);
        vm.expectRevert(); // bubbled through the PoolManager's unlock
        router.swapV4(attacker, false, 3000, 60, address(0), address(token), RESTING, 0, block.timestamp + 1);
        assertEq(address(router).balance, RESTING, "the resting ETH stayed where it was");
    }

    /// `swapCurve` already wraps only ETH this transaction brought; pinned so it stays that way.
    function test_unpaidSwapCurveOfTheRestingBalanceReverts() public {
        (address[11] memory route, uint256[4][5] memory swapParams) = _ethCurveRoute();
        address[5] memory basePools;
        vm.prank(attacker);
        vm.expectRevert(zRouter.InvalidMsgVal.selector);
        router.swapCurve(attacker, false, route, swapParams, basePools, RESTING, 0, block.timestamp + 1);
        assertEq(address(router).balance, RESTING, "the resting ETH stayed where it was");
    }

    // ---- one payment funds one leg ----

    /// Both legs read `swapAmount == 0` as "all of `msg.value`"; the second has nothing left to spend.
    function test_onePaymentCannotFundTwoLegsOfAMulticall() public {
        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(
            zRouter.swapVZ, (attacker, false, 30, address(0), address(token), 0, 0, 0, 0, block.timestamp + 1)
        );
        calls[1] = calls[0];

        vm.prank(attacker);
        vm.expectRevert(zRouter.InvalidMsgVal.selector);
        router.multicall{ value: 1 ether }(calls);
        assertEq(address(router).balance, RESTING, "the resting ETH stayed where it was");
    }

    function test_onePaymentCannotFundAV2AndAV3Leg() public {
        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(
            zRouter.swapV2, (address(router), false, address(0), address(token), 0, 0, block.timestamp + 1)
        );
        calls[1] = abi.encodeCall(
            zRouter.swapV3, (address(router), false, V3_FEE, address(0), address(token), 0, 0, block.timestamp + 1)
        );

        vm.prank(attacker);
        vm.expectRevert();
        router.multicall{ value: 1 ether }(calls);
        assertEq(address(router).balance, RESTING, "the resting ETH stayed where it was");
    }

    // ---- credited ETH is not change ----

    /// A deposit credits 2 wei; an exact-out v3 leg costs 1. On main the callback wrapped the 1 wei
    /// without touching the credit, the refund paid the other wei out as change, and the full 2-wei
    /// credit was left for `sweep` to honour out of the resting balance.
    function test_aDepositSpentAsChangeCannotAlsoBeSwept() public {
        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeCall(zRouter.deposit, (address(0), 0, 2));
        calls[1] = abi.encodeCall(
            zRouter.swapV3, (attacker, true, V3_FEE, address(0), address(token), 1, 1, block.timestamp + 1)
        );
        calls[2] = abi.encodeCall(zRouter.sweep, (address(0), 0, 2, attacker));

        vm.prank(attacker);
        vm.expectRevert(zRouter.Unauthorized.selector);
        router.multicall{ value: 2 }(calls);
        assertEq(address(router).balance, RESTING, "the resting ETH stayed where it was");
    }

    /// The v4 leg spends the ETH credit for its input, and on main its refund then paid out the
    /// deposit's other wei as change while the credit for that wei still stood, so the caller took it
    /// twice: once refunded, once swept, the second time out of the resting balance.
    function test_aDepositIsNotBothRefundedAndSweptThroughV4() public {
        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeCall(zRouter.deposit, (address(0), 0, 2));
        calls[1] = abi.encodeCall(
            zRouter.swapV4, (attacker, true, 3000, 60, address(0), address(token), 1, 1, block.timestamp + 1)
        );
        calls[2] = abi.encodeCall(zRouter.sweep, (address(0), 0, 1, attacker));

        vm.prank(attacker);
        router.multicall{ value: 2 }(calls);
        assertEq(address(router).balance, RESTING, "the resting ETH stayed where it was");
        assertEq(attacker.balance, 1 ether - 1, "the caller paid exactly the fill");
    }

    /// The legitimate half: what the leg did not spend stays the caller's, as credit to sweep.
    function test_theUnspentDepositIsStillTheCallers() public {
        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeCall(zRouter.deposit, (address(0), 0, 2));
        calls[1] = abi.encodeCall(
            zRouter.swapV3, (attacker, true, V3_FEE, address(0), address(token), 1, 1, block.timestamp + 1)
        );
        calls[2] = abi.encodeCall(zRouter.sweep, (address(0), 0, 1, attacker));

        vm.prank(attacker);
        router.multicall{ value: 2 }(calls);
        assertEq(address(router).balance, RESTING, "the resting ETH stayed where it was");
        assertEq(attacker.balance, 1 ether - 1, "the caller paid exactly the fill");
    }

    // ---- paid legs still work ----

    function test_paidLegsStillFundTheirVenues() public {
        vm.startPrank(attacker);
        router.swapVZ{ value: 0.1 ether }(
            attacker, false, 30, address(0), address(token), 0, 0, 0, 0, block.timestamp + 1
        );
        router.swapV2{ value: 0.1 ether }(attacker, false, address(0), address(token), 0, 0, block.timestamp + 1);
        router.swapV3{ value: 0.1 ether }(
            attacker, false, V3_FEE, address(0), address(token), 0, 0, block.timestamp + 1
        );
        router.swapV4{ value: 0.1 ether }(
            attacker, false, 3000, 60, address(0), address(token), 0, 0, block.timestamp + 1
        );
        vm.stopPrank();

        assertEq(address(router).balance, RESTING, "each leg spent its own payment and nothing else");
        assertEq(attacker.balance, 0.6 ether, "each payment reached its venue");
    }

    /// A v2 exact-in leg paid more than it spends refunds the rest of its own payment.
    function test_aPaidV2LegRefundsItsOwnChange() public {
        vm.prank(attacker);
        router.swapV2{ value: 1 ether }(attacker, false, address(0), address(token), 0.4 ether, 0, block.timestamp + 1);
        assertEq(address(router).balance, RESTING, "the resting ETH stayed where it was");
        assertEq(attacker.balance, 0.6 ether, "the unspent 0.6 ether came back");
    }

    /// A deposit funds a later ETH-input leg of the same multicall through its credit.
    function test_aDepositFundsALaterLeg() public {
        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(zRouter.deposit, (address(0), 0, 0.5 ether));
        calls[1] = abi.encodeCall(
            zRouter.swapVZ, (attacker, false, 30, address(0), address(token), 0, 0, 0.5 ether, 0, block.timestamp + 1)
        );

        vm.prank(attacker);
        router.multicall{ value: 0.5 ether }(calls);
        assertEq(address(router).balance, RESTING, "the leg spent the deposit and nothing else");
    }

    // ---- swapCurve's approval ----

    /// The pool a route names is approved for the hop and no further: once the route is over it cannot
    /// pull a later resting balance of the token.
    function test_aRouteLeavesNoAllowanceOnThePoolItNamed() public {
        StubToken tokenOut = new StubToken();
        NamedCurvePool pool = new NamedCurvePool(token, tokenOut);

        token.mint(attacker, 1 ether);
        vm.startPrank(attacker);
        token.approve(address(router), type(uint256).max);

        address[11] memory route;
        route[0] = address(token);
        route[1] = address(pool);
        route[2] = address(tokenOut);
        uint256[4][5] memory swapParams;
        swapParams[0] = [uint256(0), uint256(1), uint256(1), uint256(0)];
        address[5] memory basePools;
        router.swapCurve(attacker, false, route, swapParams, basePools, 1 ether, 0, block.timestamp + 1);
        vm.stopPrank();

        assertEq(tokenOut.balanceOf(attacker), 1 ether, "the hop still pulled its input and paid out");
        assertEq(token.allowance(address(router), address(pool)), 0, "no allowance outlives the hop");

        // Someone else's tokens come to rest in the router later; the named pool cannot reach them.
        token.mint(address(router), 1_000 ether);
        vm.expectRevert();
        pool.drain(address(router), attacker);
        assertEq(token.balanceOf(address(router)), 1_000 ether, "the later resting balance stayed put");
    }

    /// A standing allowance from before (an `ensureAllowance`, or a route run by an earlier build) is
    /// cleared by the next hop through that pool rather than topped up.
    function test_aStandingAllowanceIsClearedByTheNextHop() public {
        StubToken tokenOut = new StubToken();
        NamedCurvePool pool = new NamedCurvePool(token, tokenOut);
        vm.prank(owner);
        router.ensureAllowance(address(token), false, address(pool));

        token.mint(attacker, 1 ether);
        vm.startPrank(attacker);
        token.approve(address(router), type(uint256).max);
        address[11] memory route;
        route[0] = address(token);
        route[1] = address(pool);
        route[2] = address(tokenOut);
        uint256[4][5] memory swapParams;
        swapParams[0] = [uint256(0), uint256(1), uint256(1), uint256(0)];
        address[5] memory basePools;
        router.swapCurve(attacker, false, route, swapParams, basePools, 1 ether, 0, block.timestamp + 1);
        vm.stopPrank();

        assertEq(token.allowance(address(router), address(pool)), 0, "the standing allowance is gone");
    }

    // ---- helpers ----

    function _ethCurveRoute() internal returns (address[11] memory route, uint256[4][5] memory swapParams) {
        StubCurveWethPool pool = new StubCurveWethPool(weth, new StubToken());
        route[0] = address(0);
        route[1] = address(pool);
        route[2] = address(token);
        swapParams[0] = [uint256(0), uint256(1), uint256(1), uint256(0)];
    }

    function _sorted(address a, address b) internal pure returns (address, address) {
        return a < b ? (a, b) : (b, a);
    }

    function _create2(address factory, bytes32 salt, bytes32 initCodeHash) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(hex"ff", factory, salt, initCodeHash)))));
    }
}
