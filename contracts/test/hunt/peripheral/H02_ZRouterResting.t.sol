// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";
import { zRouter, ChainConfig } from "../../../src/peripherals/zRouter.sol";

/// @dev WETH9 as far as these legs touch it: `wrap` moves ETH to it through a raw value call with
///      empty calldata, `unwrap` calls `withdraw`, and `sweep` ERC-20-transfers the balance out.
contract StubWETH {
    mapping(address => uint256) public balanceOf;

    receive() external payable {
        balanceOf[msg.sender] += msg.value;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function withdraw(uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        (bool ok,) = msg.sender.call{ value: amount }("");
        require(ok, "withdraw");
    }
}

/// @dev Minimal ERC-20: the swap output leg of the victim's chained swap.
contract StubToken {
    function transfer(address, uint256) external pure returns (bool) {
        return true;
    }
}

/// @dev An ERC-20 with balances, for the snwap legs whose credit is a measured balance change.
contract StubERC20 {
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
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @dev A snwap executor: pays its tokens in either straight to the router, or through the router's
///      own `deposit`, which credits them itself.
contract StubExecutor {
    function send(StubERC20 token, address router, uint256 amount) external {
        token.transfer(router, amount);
    }

    function depositInto(StubERC20 token, zRouter router, uint256 amount) external {
        token.approve(address(router), amount);
        router.deposit(address(token), 0, amount);
    }
}

/// @dev A Curve "pool" the caller names in the route: its `exchange` keeps the input and pays the
///      output in through the router's own `deposit`, which credits it there.
contract ReentrantCurvePool {
    StubERC20 internal immutable out;

    constructor(StubERC20 out_) {
        out = out_;
    }

    function exchange(int128, int128, uint256 amount, uint256) external returns (uint256) {
        out.approve(msg.sender, amount);
        zRouter(payable(msg.sender)).deposit(address(out), 0, amount);
        return amount;
    }
}

/// @dev A zAMM that consumes exactly 1 wei of input and reports that as its amountIn, so an exact-out
///      leg paid 1 ETH leaves 1 ether - 1 wei sitting in the router.
contract StubZAMM {
    uint256 internal constant COST = 1 wei;

    fallback() external payable {
        if (msg.value > COST) {
            (bool ok,) = msg.sender.call{ value: msg.value - COST }("");
            require(ok, "refund");
        }
        assembly {
            mstore(0x00, COST)
            return(0x00, 0x20)
        }
    }

    receive() external payable { }
}

/**
 * @title H02_ZRouterResting
 * @notice Claim: value a victim leaves resting in `zRouter` at the end of their own transaction — an
 *         exact-out overpayment with `to == address(this)`, which is how a multicall chains one leg's
 *         output into the next and what strands change when the chain stops early, or a deposit not
 *         fully spent — can be taken by a DIFFERENT caller in a LATER transaction.
 *
 *         The route was `wrap(0)`: it moved the router's ENTIRE ETH balance into WETH and credited that
 *         amount to the router's transient credit, which `sweep(WETH, ...)` then honoured. Defended:
 *         `wrap` now wraps only what this transaction brought, the balance less the resting baseline,
 *         and a named amount past that line is refused.
 *
 *         The same walk over the other credit sites found three more ways to mint a credit no wei of
 *         this transaction backs, each pinned below as defended:
 *         - `deposit` inside a `multicall`: every leg sees the same `msg.value`, so two paid deposits
 *           credited (or, for WETH, wrapped) one payment twice.
 *         - `deposit` then `wrap`: the wrap minted a WETH credit but left the ETH credit standing, so
 *           the same wei could be swept once as WETH and again as ETH.
 *         - `unwrap`: ungated, it turned a resting WETH balance into ETH above the baseline, where
 *           `wrap` read it as this transaction's own.
 *         - `snwap` / `snwapMulti` with `recipient == address(this)`: the output credit is the router's
 *           balance change across the executor call, and an executor that re-enters `deposit` had
 *           that arrival credited twice, once by `deposit` and once by the snwap leg. `snwapMulti`
 *           did the same for a token listed twice in `tokensOut`.
 *
 * @dev    Every test here runs isolated: each top-level call is its own transaction, so transient
 *         storage (the credit and the baseline) clears between the victim and the attacker as it does
 *         on chain. Without isolation the attacker would inherit the victim's baseline.
 *
 *         Scope: this is `src/peripherals/zRouter.sol`, the vendored fork `DeployCore` self-deploys only
 *         on Sepolia and Anvil. Mainnet uses the canonical zRouter singleton, whose `sweep` carries no
 *         credit check at all; resting value there is first-come-first-served by design.
 *
 * forge-config: default.isolate = true
 * forge-config: ci.isolate = true
 */
contract H02ZRouterRestingTest is Test {
    StubWETH internal weth;
    StubToken internal tokenOut;
    StubZAMM internal zamm;
    zRouter internal router;

    address internal owner = address(uint160(0x0FF1CE));
    address internal victim = address(uint160(0x1234));
    address internal attacker = address(uint160(0xBAD1));

    uint256 internal constant STRANDED = 1 ether - 1 wei;

    function setUp() public {
        weth = new StubWETH();
        tokenOut = new StubToken();
        zamm = new StubZAMM();

        ChainConfig memory c;
        c.weth = address(weth);
        c.zamm = address(zamm);
        router = new zRouter(c, owner);
    }

    /// The victim's own transaction: an exact-out swapVZ into the router itself, paid 1 ether for a
    /// 1 wei fill. `to == address(this)` is the chaining shape; here nothing consumes the credit.
    function _strandChange() internal {
        vm.deal(victim, 1 ether);
        vm.prank(victim);
        router.swapVZ{ value: 1 ether }({
            to: address(router),
            exactOut: true,
            feeOrHook: 30,
            tokenIn: address(0),
            tokenOut: address(tokenOut),
            idIn: 0,
            idOut: 0,
            swapAmount: 1,
            amountLimit: 1 ether,
            deadline: block.timestamp + 1
        });
        assertEq(address(router).balance, STRANDED, "the victim's change rests in the router");
    }

    /// THE CLAIM, DEFENDED. A later caller who sent nothing calls `wrap(0)` then `sweep`s the wrapped
    /// token. `wrap(0)` now wraps only what this transaction brought, which is nothing, so the sweep
    /// finds no credit.
    function test_Defended_StrandedChangeCannotBeWrappedAndSwept() public {
        _strandChange();

        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(zRouter.wrap, (0));
        calls[1] = abi.encodeCall(zRouter.sweep, (address(weth), 0, STRANDED, attacker));

        vm.prank(attacker);
        vm.expectRevert(zRouter.Unauthorized.selector);
        router.multicall(calls);

        assertEq(address(router).balance, STRANDED, "the victim's change stayed where it was");
        assertEq(weth.balanceOf(attacker), 0, "and the attacker took none of it");
    }

    /// Naming the amount instead of passing zero is refused at the wrap itself.
    function test_Defended_WrapOfANamedRestingAmountIsRefused() public {
        _strandChange();

        vm.prank(attacker);
        vm.expectRevert(zRouter.Unauthorized.selector);
        router.wrap(STRANDED);
    }

    /// The other stranded-value shape: a `deposit` not fully used. The victim deposits 1 ETH and sweeps
    /// only half back; the other half rests, and a later caller cannot wrap it out.
    function test_Defended_HalfUsedDepositCannotBeTaken() public {
        vm.deal(victim, 1 ether);
        bytes[] memory setup = new bytes[](2);
        setup[0] = abi.encodeCall(zRouter.deposit, (address(0), 0, 1 ether));
        setup[1] = abi.encodeCall(zRouter.sweep, (address(0), 0, 0.5 ether, victim));

        vm.prank(victim);
        router.multicall{ value: 1 ether }(setup);

        assertEq(address(router).balance, 0.5 ether, "half the deposit was left behind");

        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(zRouter.wrap, (0));
        calls[1] = abi.encodeCall(zRouter.sweep, (address(weth), 0, 0.5 ether, attacker));

        vm.prank(attacker);
        vm.expectRevert(zRouter.Unauthorized.selector);
        router.multicall(calls);

        assertEq(address(router).balance, 0.5 ether, "the remainder stayed where it was");
    }

    /// The honest shape still works with value resting beside it: a caller who pays 1 ETH wraps and
    /// sweeps exactly their own 1 ETH, and the resting change is untouched.
    function test_PaidWrapStillSweepsTheCallersOwnEth() public {
        _strandChange();

        vm.deal(attacker, 1 ether);
        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(zRouter.wrap, (0));
        calls[1] = abi.encodeCall(zRouter.sweep, (address(weth), 0, 1 ether, attacker));

        vm.prank(attacker);
        router.multicall{ value: 1 ether }(calls);

        assertEq(weth.balanceOf(attacker), 1 ether, "the caller wrapped their own payment");
        assertEq(address(router).balance, STRANDED, "and nothing that was resting");
    }

    /// One wei past the caller's own payment is somebody else's.
    function test_Defended_PaidWrapCannotReachOneWeiPastThePayment() public {
        _strandChange();

        vm.deal(attacker, 1 ether);
        vm.prank(attacker);
        vm.expectRevert(zRouter.Unauthorized.selector);
        router.wrap{ value: 1 ether }(1 ether + 1);
    }

    /// Non-vacuity: the same sequence on an empty router is refused too.
    function test_Defended_SameSequenceOnAnEmptyRouterIsRefused() public {
        assertEq(address(router).balance, 0, "nothing rests in the router");

        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(zRouter.wrap, (0));
        calls[1] = abi.encodeCall(zRouter.sweep, (address(weth), 0, type(uint256).max, attacker));

        vm.prank(attacker);
        vm.expectRevert(zRouter.Unauthorized.selector);
        router.multicall(calls);
    }

    // ── the other credit sites ──────────────────────────────────────────────────────────────────

    /// `deposit` twice in one multicall: both legs see the same `msg.value`, so the second credited a
    /// payment already credited, spendable out of the resting balance.
    function test_Defended_OnePaymentCannotBeDepositedTwice() public {
        _strandChange();

        vm.deal(attacker, 1 ether);
        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeCall(zRouter.deposit, (address(0), 0, 1 ether));
        calls[1] = abi.encodeCall(zRouter.deposit, (address(0), 0, 1 ether));
        calls[2] = abi.encodeCall(zRouter.sweep, (address(0), 0, 1.5 ether, attacker));

        vm.prank(attacker);
        vm.expectRevert(zRouter.InvalidMsgVal.selector);
        router.multicall{ value: 1 ether }(calls);

        assertEq(address(router).balance, STRANDED, "the resting change stayed where it was");
    }

    /// The WETH branch of the same shape: the second paid deposit wrapped resting ETH, not the payment.
    function test_Defended_OnePaymentCannotBeWrappedTwiceThroughDeposit() public {
        _strandChange();

        vm.deal(attacker, 1 ether);
        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(zRouter.deposit, (address(weth), 0, STRANDED));
        calls[1] = abi.encodeCall(zRouter.deposit, (address(weth), 0, STRANDED));

        vm.prank(attacker);
        vm.expectRevert(zRouter.InvalidMsgVal.selector);
        router.multicall{ value: STRANDED }(calls);

        assertEq(address(router).balance, STRANDED, "the resting change stayed where it was");
    }

    /// `deposit` then `wrap`: one paid wei must not back both a WETH credit and an ETH credit.
    function test_Defended_WrappedDepositCannotAlsoBeSweptAsEth() public {
        _strandChange();

        vm.deal(attacker, 0.5 ether);
        bytes[] memory calls = new bytes[](4);
        calls[0] = abi.encodeCall(zRouter.deposit, (address(0), 0, 0.5 ether));
        calls[1] = abi.encodeCall(zRouter.wrap, (0.5 ether));
        calls[2] = abi.encodeCall(zRouter.sweep, (address(weth), 0, 0.5 ether, attacker));
        calls[3] = abi.encodeCall(zRouter.sweep, (address(0), 0, 0.5 ether, attacker));

        vm.prank(attacker);
        vm.expectRevert(zRouter.Unauthorized.selector);
        router.multicall{ value: 0.5 ether }(calls);

        assertEq(address(router).balance, STRANDED, "the resting change stayed where it was");
    }

    /// The honest half of the shape above: deposit, wrap, sweep the WETH.
    function test_DepositThenWrapStillSweepsTheWeth() public {
        _strandChange();

        vm.deal(attacker, 0.5 ether);
        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeCall(zRouter.deposit, (address(0), 0, 0.5 ether));
        calls[1] = abi.encodeCall(zRouter.wrap, (0));
        calls[2] = abi.encodeCall(zRouter.sweep, (address(weth), 0, 0.5 ether, attacker));

        vm.prank(attacker);
        router.multicall{ value: 0.5 ether }(calls);

        assertEq(weth.balanceOf(attacker), 0.5 ether, "the depositor wrapped their own ETH");
        assertEq(address(router).balance, STRANDED, "and nothing that was resting");
    }

    /// `unwrap(0)` of a resting WETH balance put ETH above the baseline, where `wrap(0)` credited it.
    function test_Defended_RestingWethCannotBeUnwrappedAndRewrapped() public {
        vm.deal(address(this), 3 ether);
        (bool ok,) = address(weth).call{ value: 3 ether }("");
        assertTrue(ok);
        weth.transfer(address(router), 3 ether);

        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeCall(zRouter.unwrap, (3 ether));
        calls[1] = abi.encodeCall(zRouter.wrap, (0));
        calls[2] = abi.encodeCall(zRouter.sweep, (address(weth), 0, 3 ether, attacker));

        vm.prank(attacker);
        vm.expectRevert(zRouter.Unauthorized.selector);
        router.multicall(calls);

        // `unwrap(0)` reads the caller's own WETH credit, which is none, so it moves nothing.
        vm.prank(attacker);
        router.unwrap(0);
        assertEq(weth.balanceOf(address(router)), 3 ether, "the resting WETH stayed where it was");
    }

    /// The honest unwrap: WETH this transaction deposited comes out as ETH the caller can sweep.
    function test_UnwrapOfTheCallersOwnWethSweepsAsEth() public {
        vm.deal(attacker, 1 ether);
        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeCall(zRouter.deposit, (address(weth), 0, 1 ether));
        calls[1] = abi.encodeCall(zRouter.unwrap, (0));
        calls[2] = abi.encodeCall(zRouter.sweep, (address(0), 0, 1 ether, attacker));

        vm.prank(attacker);
        router.multicall{ value: 1 ether }(calls);

        assertEq(attacker.balance, 1 ether, "the caller got their own ETH back");
        assertEq(weth.balanceOf(address(router)), 0, "and the router holds none of it");
    }

    /// The owner keeps the recovery path for a stray WETH balance.
    function test_TheOwnerCanStillUnwrapAStrayWethBalance() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(weth).call{ value: 1 ether }("");
        assertTrue(ok);
        weth.transfer(address(router), 1 ether);

        vm.prank(owner);
        router.unwrap(0);
        assertEq(address(router).balance, 1 ether, "the owner unwrapped the stray balance");
    }

    // ── snwap's measured output credit ──────────────────────────────────────────────────────────

    function _restingToken() internal returns (StubERC20 token, StubExecutor executor) {
        token = new StubERC20();
        executor = new StubExecutor();
        token.mint(address(router), 5 ether); // resting, left by an earlier transaction
        token.mint(address(executor), 1 ether); // the caller's own, paid in through the executor
    }

    /// An executor that pays 1 token in through `deposit` must not leave the router crediting 2.
    function test_Defended_SnwapDoesNotRecreditAReentrantDeposit() public {
        (StubERC20 token, StubExecutor executor) = _restingToken();

        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(
            zRouter.snwap,
            (
                address(0),
                0,
                address(router),
                address(token),
                0,
                address(executor),
                abi.encodeCall(StubExecutor.depositInto, (token, router, 1 ether))
            )
        );
        calls[1] = abi.encodeCall(zRouter.sweep, (address(token), 0, 2 ether, attacker));

        vm.prank(attacker);
        vm.expectRevert(zRouter.Unauthorized.selector);
        router.multicall(calls);

        assertEq(token.balanceOf(attacker), 0, "the attacker took none of the resting tokens");
    }

    /// The same arrival listed twice in `snwapMulti`'s `tokensOut` is credited once.
    function test_Defended_SnwapMultiCreditsATokenListedTwiceOnce() public {
        (StubERC20 token, StubExecutor executor) = _restingToken();

        address[] memory tokensOut = new address[](2);
        tokensOut[0] = address(token);
        tokensOut[1] = address(token);
        uint256[] memory amountsOutMin = new uint256[](2);

        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(
            zRouter.snwapMulti,
            (
                address(0),
                0,
                address(router),
                tokensOut,
                amountsOutMin,
                address(executor),
                abi.encodeCall(StubExecutor.send, (token, address(router), 1 ether))
            )
        );
        calls[1] = abi.encodeCall(zRouter.sweep, (address(token), 0, 2 ether, attacker));

        vm.prank(attacker);
        vm.expectRevert(zRouter.Unauthorized.selector);
        router.multicall(calls);
    }

    /// The honest snwap: what the executor delivers to the router is credited once and sweepable.
    function test_SnwapStillCreditsWhatTheExecutorDelivers() public {
        (StubERC20 token, StubExecutor executor) = _restingToken();

        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(
            zRouter.snwap,
            (
                address(0),
                0,
                address(router),
                address(token),
                1 ether,
                address(executor),
                abi.encodeCall(StubExecutor.send, (token, address(router), 1 ether))
            )
        );
        calls[1] = abi.encodeCall(zRouter.sweep, (address(token), 0, 1 ether, attacker));

        vm.prank(attacker);
        router.multicall(calls);

        assertEq(token.balanceOf(attacker), 1 ether, "the caller swept what the executor delivered");
        assertEq(token.balanceOf(address(router)), 5 ether, "and nothing that was resting");
    }

    /// A snwap that delivers nothing mints no credit, so chaining it into `wrap(0)` and a sweep
    /// still finds none.
    function test_Defended_EmptySnwapThenWrapCannotTakeRestingEth() public {
        _strandChange();

        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeCall(
            zRouter.snwap, (address(0), 0, address(router), address(0), 0, attacker, abi.encodeWithSignature("hold()"))
        );
        calls[1] = abi.encodeCall(zRouter.wrap, (0));
        calls[2] = abi.encodeCall(zRouter.sweep, (address(weth), 0, STRANDED, attacker));

        vm.prank(attacker);
        vm.expectRevert(zRouter.Unauthorized.selector);
        router.multicall(calls);

        assertEq(address(router).balance, STRANDED, "the victim's change stayed where it was");
    }

    // ── swapCurve's pre-fund wrap ───────────────────────────────────────────────────────────────

    function _restingWeth(uint256 amount) internal {
        vm.deal(address(this), amount);
        (bool ok,) = address(weth).call{ value: amount }("");
        assertTrue(ok);
        weth.transfer(address(router), amount);
    }

    /// The pre-fund wrap used to credit WETH the route then spent, on top of the chaining credit for
    /// the output: one paid ETH backed two WETH of credit, the second swept out of resting WETH.
    function test_Defended_CurvePrefundWrapLeavesNoCreditBehind() public {
        _restingWeth(5 ether);

        address[11] memory route;
        route[0] = address(0);
        route[1] = address(1);
        route[2] = address(weth);
        uint256[4][5] memory swapParams;
        swapParams[0][2] = 8;
        address[5] memory basePools;

        vm.deal(attacker, 1 ether);
        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(
            zRouter.swapCurve, (address(router), false, route, swapParams, basePools, 1 ether, 0, type(uint256).max - 1)
        );
        calls[1] = abi.encodeCall(zRouter.sweep, (address(weth), 0, 2 ether, attacker));

        vm.prank(attacker);
        vm.expectRevert(zRouter.Unauthorized.selector);
        router.multicall{ value: 1 ether }(calls);

        // The honest amount still chains through.
        calls[1] = abi.encodeCall(zRouter.sweep, (address(weth), 0, 1 ether, attacker));
        vm.prank(attacker);
        router.multicall{ value: 1 ether }(calls);
        assertEq(weth.balanceOf(attacker), 1 ether, "the caller swept their own wrapped ETH");
        assertEq(weth.balanceOf(address(router)), 5 ether, "and none of the resting WETH");
    }

    /// A route hop whose pool pays its output in through `deposit` had the arrival credited by
    /// `deposit` and again by the chaining credit: one token in, two of credit out.
    function test_Defended_CurveChainingDoesNotRecreditAReentrantDeposit() public {
        StubERC20 tokenIn = new StubERC20();
        StubERC20 out = new StubERC20();
        ReentrantCurvePool pool = new ReentrantCurvePool(out);
        out.mint(address(router), 5 ether); // resting
        out.mint(address(pool), 1 ether);
        tokenIn.mint(attacker, 1 ether);

        address[11] memory route;
        route[0] = address(tokenIn);
        route[1] = address(pool);
        route[2] = address(out);
        uint256[4][5] memory swapParams;
        swapParams[0] = [uint256(0), 1, 1, 10]; // exchange on a stable-ng pool
        address[5] memory basePools;

        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(
            zRouter.swapCurve, (address(router), false, route, swapParams, basePools, 1 ether, 0, type(uint256).max - 1)
        );
        calls[1] = abi.encodeCall(zRouter.sweep, (address(out), 0, 2 ether, attacker));

        vm.startPrank(attacker);
        tokenIn.approve(address(router), 1 ether);
        vm.expectRevert(zRouter.Unauthorized.selector);
        router.multicall(calls);
        vm.stopPrank();

        assertEq(out.balanceOf(attacker), 0, "the attacker took none of the resting tokens");
    }
}
