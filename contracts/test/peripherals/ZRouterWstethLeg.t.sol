// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";
import { zRouter, ChainConfig } from "../../src/peripherals/zRouter.sol";

/// @dev wstETH's `receive()` stakes the ETH and mints the wrapped amount to the sender. The stub mints
///      at a rate other than 1:1 so a leg that reports the wrong amount cannot pass by coincidence.
contract StubWsteth {
    uint256 public constant RATE_NUM = 85;
    uint256 public constant RATE_DEN = 100;

    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    receive() external payable {
        balanceOf[msg.sender] += msg.value * RATE_NUM / RATE_DEN;
    }
}

/// @notice `exactETHToWSTETH` wraps `msg.value` and forwards the result. It used to read the router's
///         whole wstETH balance after the wrap and send all of it, so any wstETH already resting in
///         the router — a previous leg's output awaiting the next step, or a stray transfer — went to
///         the caller's `to` along with what the caller actually paid for.
contract ZRouterWstethLegTest is Test {
    StubWsteth internal wsteth;
    zRouter internal router;

    address internal user = address(uint160(0xBEEF));

    function setUp() public {
        wsteth = new StubWsteth();
        ChainConfig memory c;
        c.weth = address(uint160(0xAAA1));
        c.wsteth = address(wsteth);
        router = new zRouter(c, address(this));
        vm.deal(user, 10 ether);
    }

    function test_sendsOnlyWhatItsOwnWrapProduced() public {
        uint256 resting = 5 ether;
        wsteth.mint(address(router), resting);
        uint256 wrapped = 1 ether * wsteth.RATE_NUM() / wsteth.RATE_DEN();

        vm.prank(user);
        uint256 wstOut = router.exactETHToWSTETH{ value: 1 ether }(user);

        assertEq(wstOut, wrapped, "reported output is the wrap alone");
        assertEq(wsteth.balanceOf(user), wrapped, "recipient gets the wrap alone");
        assertEq(wsteth.balanceOf(address(router)), resting, "resting wstETH stays in the router");
    }

    function test_withNothingRestingTheWholeWrapIsSent() public {
        uint256 wrapped = 1 ether * wsteth.RATE_NUM() / wsteth.RATE_DEN();

        vm.prank(user);
        uint256 wstOut = router.exactETHToWSTETH{ value: 1 ether }(user);

        assertEq(wstOut, wrapped, "reported output");
        assertEq(wsteth.balanceOf(user), wrapped, "recipient");
        assertEq(wsteth.balanceOf(address(router)), 0, "router keeps nothing");
    }
}
