// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";
import { zRouter, ChainConfig, PoolKey } from "../../src/peripherals/zRouter.sol";

/// @dev A snwap executor that keeps whatever ETH it is sent.
contract EthSinkExecutor {
    fallback() external payable { }
}

/// @dev stETH as far as the Lido legs touch it, at a 1:1 share rate.
contract StubStETH {
    mapping(address => uint256) public sharesOf;

    function submit(address) external payable returns (uint256) {
        sharesOf[msg.sender] += msg.value;
        return msg.value;
    }

    receive() external payable {
        sharesOf[msg.sender] += msg.value;
    }

    function transferShares(address to, uint256 shares) external returns (uint256) {
        sharesOf[msg.sender] -= shares;
        sharesOf[to] += shares;
        return shares;
    }

    function getTotalShares() external pure returns (uint256) {
        return 1 ether;
    }

    function getTotalPooledEther() external pure returns (uint256) {
        return 1 ether;
    }

    function approve(address, uint256) external pure returns (bool) {
        return true;
    }
}

/// @dev wstETH as far as the Lido legs touch it: ETH sent to it is wrapped 1:1 for the sender.
contract StubWstETH {
    mapping(address => uint256) public balanceOf;

    receive() external payable {
        balanceOf[msg.sender] += msg.value;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @dev A zAMM whose `addLiquidity` takes at most `take` of the ETH it is sent and refunds the rest,
///      as the real pool refunds what the pool ratio does not use.
contract StubZAMMLiquidity {
    uint256 public take = type(uint256).max;

    function setTake(uint256 take_) external {
        take = take_;
    }

    function addLiquidity(PoolKey calldata, uint256, uint256 amount1Desired, uint256, uint256, address, uint256)
        external
        payable
        returns (uint256 amount0, uint256 amount1, uint256 liquidity)
    {
        amount0 = msg.value < take ? msg.value : take;
        if (msg.value > amount0) {
            (bool ok,) = msg.sender.call{ value: msg.value - amount0 }("");
            require(ok, "refund");
        }
        return (amount0, amount1Desired, 1);
    }
}

/**
 * @title ZRouterMsgValueReuse
 * @notice Inside a `multicall` every leg is a `delegatecall` that sees the same `msg.value`. The swap
 *         legs already bound what they spend by the ETH this transaction brought; `snwap`,
 *         `snwapMulti`, the four Lido legs and `addLiquidity` with an ETH token0 did not. Each sent
 *         `msg.value` (or, for `addLiquidity`, `amount0Desired`) out of the router's balance on every
 *         hop, so one payment funded two legs and the second was paid out of ETH an earlier
 *         transaction left resting here. A leg that spent a deposited payment also left the deposit's
 *         ETH credit standing, sweepable a second time out of the resting balance.
 *
 *         Defended: each of these legs now spends only the balance less the resting baseline, and the
 *         ETH credit that wei backed is spent with it.
 *
 * @dev    Scope: this is `src/peripherals/zRouter.sol`, the vendored fork deployed only on testnets.
 *         Mainnet uses the canonical zRouter singleton, which carries none of this accounting.
 *
 *         Every test runs isolated, so transient state clears between transactions as it does on chain.
 *
 * forge-config: default.isolate = true
 * forge-config: ci.isolate = true
 */
contract ZRouterMsgValueReuseTest is Test {
    StubStETH internal steth;
    StubWstETH internal wsteth;
    StubZAMMLiquidity internal zamm;
    EthSinkExecutor internal sink;
    zRouter internal router;

    address internal owner = address(uint160(0x0FF1CE));
    address internal caller = address(uint160(0xBAD1));
    address internal token1 = address(uint160(0x7011));

    uint256 internal constant RESTING = 5 ether;

    function setUp() public {
        steth = new StubStETH();
        wsteth = new StubWstETH();
        zamm = new StubZAMMLiquidity();
        sink = new EthSinkExecutor();

        ChainConfig memory c;
        c.weth = address(uint160(0x3E7)); // bound but unused: none of these legs wraps
        c.steth = address(steth);
        c.wsteth = address(wsteth);
        c.zamm = address(zamm);
        router = new zRouter(c, owner);

        // ETH an earlier transaction left behind.
        vm.deal(address(router), RESTING);
        vm.deal(caller, 10 ether);
    }

    function _run(bytes[] memory calls, uint256 value) internal {
        vm.prank(caller);
        router.multicall{ value: value }(calls);
    }

    function _expectRevert(bytes[] memory calls, uint256 value, bytes4 err) internal {
        vm.prank(caller);
        vm.expectRevert(err);
        router.multicall{ value: value }(calls);
        assertEq(address(router).balance, RESTING, "the resting ETH stayed where it was");
    }

    function _twice(bytes memory leg) internal pure returns (bytes[] memory calls) {
        calls = new bytes[](2);
        (calls[0], calls[1]) = (leg, leg);
    }

    // ── snwap ───────────────────────────────────────────────────────────────────────────────────

    function _snwap() internal view returns (bytes memory) {
        return abi.encodeCall(zRouter.snwap, (address(0), 0, caller, address(0), 0, address(sink), ""));
    }

    function _snwapMulti() internal view returns (bytes memory) {
        return abi.encodeCall(
            zRouter.snwapMulti, (address(0), 0, caller, new address[](0), new uint256[](0), address(sink), "")
        );
    }

    function test_Defended_TwoSnwapLegsCannotShareOnePayment() public {
        _expectRevert(_twice(_snwap()), 1 ether, zRouter.InvalidMsgVal.selector);
    }

    function test_Defended_TwoSnwapMultiLegsCannotShareOnePayment() public {
        _expectRevert(_twice(_snwapMulti()), 1 ether, zRouter.InvalidMsgVal.selector);
    }

    /// The payment the snwap forwarded was deposited first; its ETH credit goes with it.
    function test_Defended_SnwapSpendsTheDepositCreditItForwards() public {
        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeCall(zRouter.deposit, (address(0), 0, 1 ether));
        calls[1] = _snwap();
        calls[2] = abi.encodeCall(zRouter.sweep, (address(0), 0, 1 ether, caller));
        _expectRevert(calls, 1 ether, zRouter.Unauthorized.selector);
    }

    function test_OnePaidSnwapStillForwardsThePayment() public {
        bytes[] memory calls = new bytes[](1);
        calls[0] = _snwap();
        _run(calls, 1 ether);
        assertEq(address(sink).balance, 1 ether, "the executor got the payment");
        assertEq(address(router).balance, RESTING, "and none of the resting ETH");

        vm.prank(caller);
        router.snwap{ value: 1 ether }(address(0), 0, caller, address(0), 0, address(sink), "");
        assertEq(address(sink).balance, 2 ether, "a direct call forwards its payment too");
    }

    // ── Lido ────────────────────────────────────────────────────────────────────────────────────

    function test_Defended_TwoExactETHToSTETHLegsCannotShareOnePayment() public {
        _expectRevert(
            _twice(abi.encodeCall(zRouter.exactETHToSTETH, (caller))), 1 ether, zRouter.InvalidMsgVal.selector
        );
    }

    function test_Defended_TwoExactETHToWSTETHLegsCannotShareOnePayment() public {
        _expectRevert(
            _twice(abi.encodeCall(zRouter.exactETHToWSTETH, (caller))), 1 ether, zRouter.InvalidMsgVal.selector
        );
    }

    function test_Defended_TwoEthToExactSTETHLegsCannotShareOnePayment() public {
        _expectRevert(
            _twice(abi.encodeCall(zRouter.ethToExactSTETH, (caller, 0.5 ether))),
            1 ether,
            zRouter.InvalidMsgVal.selector
        );
    }

    function test_Defended_TwoEthToExactWSTETHLegsCannotShareOnePayment() public {
        _expectRevert(
            _twice(abi.encodeCall(zRouter.ethToExactWSTETH, (caller, 0.5 ether))),
            1 ether,
            zRouter.InvalidMsgVal.selector
        );
    }

    /// A deposited payment staked by a Lido leg cannot also be swept back as ETH.
    function test_Defended_LidoLegSpendsTheDepositCreditItStakes() public {
        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeCall(zRouter.deposit, (address(0), 0, 1 ether));
        calls[1] = abi.encodeCall(zRouter.exactETHToSTETH, (caller));
        calls[2] = abi.encodeCall(zRouter.sweep, (address(0), 0, 1 ether, caller));
        _expectRevert(calls, 1 ether, zRouter.Unauthorized.selector);
    }

    function test_OnePaidLidoLegStillStakesThePayment() public {
        vm.startPrank(caller);
        router.exactETHToSTETH{ value: 1 ether }(caller);
        router.exactETHToWSTETH{ value: 1 ether }(caller);
        router.ethToExactSTETH{ value: 1 ether }(caller, 0.5 ether);
        router.ethToExactWSTETH{ value: 1 ether }(caller, 0.5 ether);
        vm.stopPrank();

        assertEq(steth.sharesOf(caller), 1.5 ether, "stETH legs staked the payments");
        assertEq(wsteth.balanceOf(caller), 1.5 ether, "wstETH legs wrapped the payments");
        assertEq(caller.balance, 7 ether, "the exact-out legs refunded their change");
        assertEq(address(router).balance, RESTING, "and none of the resting ETH moved");
    }

    // ── addLiquidity ────────────────────────────────────────────────────────────────────────────

    /// @dev No token1 is asked for: these legs test the ETH side, and `token1` is a placeholder with no code.
    function _addLiquidity(uint256 amount0) internal view returns (bytes memory) {
        PoolKey memory key = PoolKey(0, 0, address(0), token1, 30);
        return abi.encodeCall(zRouter.addLiquidity, (key, amount0, 0, 0, 0, caller, block.timestamp));
    }

    function test_Defended_ZeroValueAddLiquidityCannotSpendTheRestingBalance() public {
        bytes[] memory calls = new bytes[](1);
        calls[0] = _addLiquidity(1 ether);
        _expectRevert(calls, 0, zRouter.InvalidMsgVal.selector);

        vm.prank(caller);
        vm.expectRevert(zRouter.InvalidMsgVal.selector);
        router.addLiquidity(PoolKey(0, 0, address(0), token1, 30), 1 ether, 0, 0, 0, caller, block.timestamp);
    }

    function test_Defended_TwoAddLiquidityLegsCannotShareOnePayment() public {
        _expectRevert(_twice(_addLiquidity(1 ether)), 1 ether, zRouter.InvalidMsgVal.selector);
    }

    function test_Defended_AddLiquiditySpendsTheDepositCreditItFunds() public {
        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeCall(zRouter.deposit, (address(0), 0, 1 ether));
        calls[1] = _addLiquidity(1 ether);
        calls[2] = abi.encodeCall(zRouter.sweep, (address(0), 0, 1 ether, caller));
        _expectRevert(calls, 1 ether, zRouter.Unauthorized.selector);
    }

    /// The chained shape the leg is documented for: deposit, add liquidity, sweep zAMM's refund back.
    function test_DepositThenAddLiquidityStillSweepsTheRefund() public {
        zamm.setTake(0.4 ether);
        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeCall(zRouter.deposit, (address(0), 0, 1 ether));
        calls[1] = _addLiquidity(1 ether);
        calls[2] = abi.encodeCall(zRouter.sweep, (address(0), 0, 0.6 ether, caller));
        _run(calls, 1 ether);

        assertEq(address(zamm).balance, 0.4 ether, "the pool took its share of the payment");
        assertEq(caller.balance, 9.6 ether, "the caller swept the refund back");
        assertEq(address(router).balance, RESTING, "and none of the resting ETH moved");
    }

    function test_OnePaidAddLiquidityStillFundsThePool() public {
        vm.prank(caller);
        router.addLiquidity{ value: 1 ether }(
            PoolKey(0, 0, address(0), token1, 30), 1 ether, 0, 0, 0, caller, block.timestamp
        );
        assertEq(address(zamm).balance, 1 ether, "the pool got the payment");
        assertEq(address(router).balance, RESTING, "and none of the resting ETH");
    }
}
